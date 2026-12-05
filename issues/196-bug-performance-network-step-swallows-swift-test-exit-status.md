# 196 (bug): performance.yml の network 計測の step が swift test の失敗を tee で失う

起票日: 2026-12-05

## 概要

`.github/workflows/performance.yml` の job `samba-network-performance` の step「Measure real Samba latency and throughput」は、
`swift test` の出力を `| tee` に通している。この step には `shell:` の指定も `set -o pipefail` も無いので、step の終了コードは `tee` の終了コードになる。
テストの assert が失敗しても step は成功し、`bin/ci/verify-agent-performance` も成功する。

false-green 監査 (forge Minimum+。2026-12-05) の発見。分類は F3 (exit code の取り違え)。調査の 3 体が独立に同じ箇所を挙げた。

## 詳細

該当: `.github/workflows/performance.yml` の job `samba-network-performance` の step「Measure real Samba latency and throughput」

```yaml
run: |
  mkdir -p .build
  bash test/e2e/run-swift-in-container.sh \
    'swift test -c release --filter SMBeeNetworkPerformanceE2ETests' \
    2>&1 | tee .build/network-performance.log
```

- GitHub Actions は `shell:` を指定しない `run` を `bash -e {0}` で起こす (pipefail は付かない)。`shell: bash` と書いたときだけ `bash --noprofile --norc -eo pipefail {0}` になる。
  run 47359119119 (Performance) のこの step のログにも `shell: /usr/bin/bash -e {0}` と出ている (反証レビューが読んだ)
- この workflow に `defaults:` は無い。同じファイルの他の step (「Prepare previous successful master」など 3 つ) は `set -euo pipefail` を自分で書いている。pipe を含むのに pipefail の無い step は、この 1 つだけ
- container の中は `test/e2e/run-swift-in-container.sh` が `bash -euxo pipefail -c` で起こすので、`swift test` の失敗は `docker run` の終了コードまでは届く。失われるのは外側の `| tee` の所
- 同じ形の `| tee` は `e2e.yml`・`samba-compat.yml`・`wire-stress-e2e.yml` にもあるが、そちらは `set +e` と `${PIPESTATUS[0]}` で終了コードを取り出している

### この検査が名指ししている退行

`SMBeeNetworkPerformanceE2ETests.testPersistentSessionReadWriteLatencyAndThroughput` は、暗号化を必須にした本物の Samba に対して read / write を繰り返し、
大きさと SHA-256 を assert する (`XCTAssertEqual(received.count, sizeBytes)`・`"read SHA-256 mismatch"`・`"write read-back SHA-256 mismatch"`)。
名指ししている退行は、暗号化した read / write の経路でデータが壊れること。

### 発火条件

1. read か write の中身が壊れる退行が入る (大きさは合うが SHA-256 が食い違う、など)
2. XCTAssert は失敗してもテストを止めないので、計測は最後まで走り、`PERF_NETWORK` の要約 2 行と `PERF_NETWORK_SAMPLE` の 100 行ずつが出る
3. `swift test` は 0 以外で終わるが、step は `tee` の 0 で成功する
4. 後ろの step「Publish Samba network metrics to job summary」(`bin/ci/publish-network-performance-summary`) は要約 2 行があれば成功する
5. `bin/ci/verify-agent-performance` は、step の conclusion が success であること・要約が読めること・sample が 100 行ずつあることを見る。どれも満たされるので成功する

テストが throw で止まる失敗 (接続できない など) は、要約の行が出ないので 4 で落ちる。素通りするのは、assert が失敗して計測が走り切る形。

### その退行を当てたら red になるか

未確認。workflow の定義と、ログを読む側のスクリプトを読んだ結果で、壊した実装で run を回してはいない (この Mac では build・test を回せない)。

### 走査した母集合

`.github/workflows/*.yml` の中で `| tee` を含む `run` を `grep -n '| tee'` で数えた: 4 つの workflow に 4 か所 (step summary へ書く `tee -a` の 2 行は除く)。
終了コードを取り出していないのは、この 1 か所。

## 対応方針

1. この step を `shell: bash` にする (pipefail が付く)。`set +e` と `PIPESTATUS` で取り出す形より、付け忘れが起きにくい
2. ログにテストが通った行があることも確かめる (`bin/ci/require-xctest-passed .build/network-performance.log SMBeeNetworkPerformanceE2ETests.testPersistentSessionReadWriteLatencyAndThroughput`)。
   `SMBEE_NETWORK_PERFORMANCE` が container に渡らないと、このテストは XCTSkip で終わり、終了コードは 0 になる (今は要約の行が出ないことで落ちる)。同じ確認を `bin/ci/verify-agent-performance` にも足す
3. 再発を止める: `| tee` を含む `run` があるのに、その step の `shell: bash` も workflow の `defaults.run.shell` も無いものを落とす静的な検査を `bin/ci/test-issue-conventions` と同じ並びの job に足す。
   workflow ごとに `defaults: run: shell: bash` を置けば、既にある `PIPESTATUS` の 3 か所も書かずに済む (置き換えるかは別に決める)
4. 直した後に、テストの期待値を 1 か所壊した commit を別のブランチで push し、この step が失敗することを確かめる

`verify-agent-performance` に「ログに失敗の文言が無いこと」の字面の検索を足す案は採らない (出力にはテストの名前や応答の本文が混ざる。終了コードを伝える方が先)。

### 直しても残ること

read の大きさは毎回確かめる。write の大きさと、read / write の SHA-256 を確かめるのは 1 回目と最後 (100 回目) だけ (`verifyDigest`。理由は直前のコメントにある: 毎回の hash は計測の区間の近くに client の CPU を足す。`docs/performance-resource-baseline.md` にも同じ記述がある)。
2〜99 回目に、大きさを保ったまま中身が壊れる退行は、assert が無いので終了コードを直しても検出できない。意図した間引きなので直す対象にはしないが、検出できる範囲として書いておく。

## テスト

- 対応方針 3 の静的な検査: `| tee` があり shell の指定が無い workflow の fixture で落ちること
- 対応方針 4 の、壊した commit での run

production (`Sources/SMBee`) は変えないので smoke は要らない。workflow を変えるので、push の後に `bin/ci/verify-agent-push <sha>` が要る。

## 関連ファイル

- `.github/workflows/performance.yml`
- `test/e2e/run-swift-in-container.sh`
- `bin/ci/publish-network-performance-summary`・`bin/ci/verify-agent-performance`・`bin/ci/require-xctest-passed`
- `Tests/SMBeeTests/SMBeeNetworkPerformanceE2ETests.swift`
- [done/087](done/087-refactor-e2e-launcher-runtime-difference.md) (`require-xctest-passed` を入れた issue)

## 進捗

- [ ] step に pipefail を付ける
- [ ] テストが通った行の確認を step と verify に足す
- [ ] `| tee` と shell の指定の静的な検査
- [ ] 壊した commit で失敗を確かめる
