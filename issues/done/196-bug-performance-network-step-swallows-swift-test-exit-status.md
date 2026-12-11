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
- [done/087](087-refactor-e2e-launcher-runtime-difference.md) (`require-xctest-passed` を入れた issue)

## 進捗

commit「fix(ci): `| tee` を通す step を pipefail で起こし、テストの失敗を tee の終了コードで消さない (issue 196)」で次を入れた。

- [x] step に pipefail を付けた。performance.yml の計測の step に `shell: bash` を付けた。
  同じ形の不具合が wire-stress-e2e.yml の step「Run wire stress test」にもあった。
  `${PIPESTATUS[0]}` は直前の pipe しか守らず、後ろの `if ! grep -F '[wire-stress]' log | tee -a "$GITHUB_STEP_SUMMARY"` は tee の 0 で常に成功する。
  そのため、マーカーが出なくても分岐に入らなかった。
  e2e.yml・samba-compat.yml・wire-stress-e2e.yml の tee の step にも `shell: bash` を付けた。`set +e` は errexit だけを外すので、PIPESTATUS の取り出しはそのまま動く。
  直近の成功した wire-stress の run (46261958645) はマーカーを出しているので、健全な run は新しい分岐で落ちない。
- [x] テストが通った行の確認を step と `bin/ci/verify-agent-performance` に足した (`require-xctest-passed`)。
  `bin/ci/test-agent-verifiers` が verify の確認を pin する (消すと落ちることを確かめた)。
- [x] 静的な検査 `bin/ci/check-workflow-tee-status` と fixture のテスト `bin/ci/test-workflow-tee-status` (21 シナリオ) を足し、test.yml の job `workflow-tee-status` で回す。
  - 対応方針 3 の案から変えた点: script の文面 (`set -o pipefail`・PIPESTATUS) は認めない。認めるのは step か内側の `defaults.run.shell` の bash だけ。
    文面は注釈や別の shell が走る引用の中にもありうるうえ、PIPESTATUS は直前の pipe しか守らない (上の wire-stress の形)。
  - 直す前の 4 つの workflow では 4 つの step を名指しして rc 1、今の repo では 9 ファイル・4 step で rc 0。
  - 検査をわざと壊して確かめた 10 か所: step の shell を無視・外側の defaults を選ぶ・`|&` を見ない・stdbuf を見ない・PIPESTATUS の文面を認める・
    値の注釈を残す・行末の `\` を繋がない・`"bash" in shell` に緩める・decode の失敗を rc 2 にしない・composite action を読まない。どれも狙ったシナリオで落ちる。
- [x] push した CI で走ったことを確かめた (2026-12-05、commit c6cd7c9 の run。`bin/ci/verify-agent-push` rc=0):
  - Test の job「Workflow tee exit status」(run 47481811494) は「check-workflow-tee-status: 21 scenarios passed」と「checked 9 workflow files, 4 steps pipe into tee」を出して成功した。
  - Performance の step「Measure real Samba latency and throughput」(run 47481811471) は `shell: /usr/bin/bash --noprofile --norc -e -o pipefail {0}` で起動し、`require-xctest-passed` が「SMBeeNetworkPerformanceE2ETests.testPersistentSessionReadWriteLatencyAndThroughput: passed once」を出した。verify-agent-performance も同じ行を出した。
- [x] 壊した commit で失敗を確かめた (2026-12-11、ユーザーの指示「196 をやって」で):
  - origin/master (ef5c0c7) から一時ブランチ `tmp/issue196-red` を作り、`SMBeeNetworkPerformanceE2ETests` の read の SHA-256 の assert を `XCTAssertTrue(!readDigestMatches, …)` に反転した commit (b7a35b0) を push した。
    Performance は master への push か手動起動でしか走らないので、`gh workflow run performance.yml --ref tmp/issue196-red -f baseline_runs=2` で起こした (run 48750728368)
  - 結果: assert が 1 回目と 100 回目で落ち (`read SHA-256 mismatch` が 2 行)、計測は最後まで走って `PERF_NETWORK` の要約 2 行と sample 200 行を出した (発火条件 2 の形)。
    `swift test` は「Executed 1 test, with 2 failures」で終わり、step「Measure real Samba latency and throughput」は `shell: /usr/bin/bash --noprofile --norc -e -o pipefail {0}` の下で
    `Process completed with exit code 1` で落ち、job `samba-network-performance` が failure、run が failure になった。直す前の `bash -e {0}` なら tee の 0 で成功していた形
  - 確かめた後に一時ブランチを消した (`git push origin --delete tmp/issue196-red`)
  以前の手元の代わり (下の 2 行) はこのままの記録。
  代わりに step の script を手元で GitHub と同じ起こし方で流した。偽の container の script が失敗を返すと、直す前 (`bash -e`) は rc 0、直した後 (`bash -eo pipefail`) は rc 1。
  XCTSkip の行を出して rc 0 を返すと、直す前は rc 0、直した後は rc 1。passed の行なら両方 rc 0。

### 敵対的レビュー (opus、2026-12-05)

- 1 周目の指摘はすべて採った。
  - PIPESTATUS があると後ろの tee の pipe まで通していた。
  - `|& tee`・`| stdbuf -oL tee`・`| /usr/bin/tee` を見逃していた。
  - 注釈や引用の中の `set -o pipefail` を認めていた。
  - job の defaults が workflow の defaults に勝たなかった。値の後ろの注釈を読めなかった。
  - composite action を読んでいなかった。repo の canary が 1 件以上しか見ていなかった。verify に足した行にテストが無かった。
- 2 周目の指摘で採ったもの: 注釈のシナリオが "pipefail" の語を含み、壊しても落ちなかった。行末の `\` で続く tee を見逃していた。
  `bash -e {0}` も通していた。UTF-8 でないファイルで rc 1 になっていた。rc 0 のシナリオが件数を見ていなかった。composite action の探索にテストが無かった。
- 2 周目の指摘で採らなかったもの (検出しないものとして検査の冒頭に書いた):
  - `| sudo tee`・`| command tee`・`| stdbuf -o L tee` (選択肢と値の間に空白)。
  - `-   name:` (dash の後に空白が 2 つ以上) や `-` だけの行で始まる step。
  - id が `defaults` の job。
  - どれも今の workflow に無く、書いた人が気づける形なので、解析を重くしない。
- 3 周目 (2 周目の直しだけを見る) は P1・P2 なし。P3 は検出しないものとして検査の冒頭に足した。
  - `|` と `tee` の間の注釈の行、`| \tee`・`| "tee"`、別の shell が走る引用の中の `| tee` (`sh -c 'x | tee l'`) は見逃す。
  - `${{ matrix.shell }}` のような式の shell は、bash でも落とす (安全な向き)。
  - `shell: bash -e {0} -o pipefail` は通る (`{0}` の後ろは script の引数で、pipefail は付かない)。作為的な形なので解析を重くしない。
- 崩せなかった主張: e2e・samba-compat・wire-stress の step に pipefail を足しても、健全な run は落ちない。
  pipe の中に `grep -q`・`head` が無く、`set -e` の後に pipe も無い。
  performance の run 47457727284 は passed の行をちょうど 1 回出している。新しい job は test.yml (`paths-ignore` は issues/ だけ) で走り、verify-agent-push が Test の成功を求める。

### 直しても残ること (上の「直しても残ること」に加えて)

- 検査が見るのは `tee` への pipe だけ。ほかのコマンドへの pipe で終了コードが消える形と、`|| true` で捨てる形は対象外。
