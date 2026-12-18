# 287 (perf): CI の push から検証が終わるまでを縮める (性能の job の起動と build・macOS の runner の待ち)

起票日: 2026-12-17

## 完了の根拠（2026-12-18）

`3e3a08a`・`f7f94d8` で計測用 image と基準 build の再利用を、`50ba5ee` で strict lint の `build-test` への移設を反映した。
[475cc10 の Performance job](https://github.com/jiikko/swift-smbee/actions/runs/50182716319/job/154761161319) は 19 分 24 秒。
ログの `prebuilt=true` と `Build complete!` 1 回で基準 build の省略を確認し、性能の回帰ゲートも成功した。
[同じ SHA の build-test](https://github.com/jiikko/swift-smbee/actions/runs/50182716119/job/154759532530) は 7 分 52 秒。
strict lint は 11 秒、custom rule の fixture 検査は 10 秒で、どちらも成功した。
この結果は runner 割り当て前の待ち時間や将来の所要を保証しない。実際に後続の `e41ec58` では macOS runner を取得できなかった（下記）。

## 起票時の状況

push 1 回の CI は、Performance の `resource-performance` (18〜28 分) と Test の `SwiftLint analyzer rules` (約 22 分) の長い方で決まる。
性能の job の正味の計測は 40 回 × 11.6 秒 = 7.7 分で、残りは計測ごとのコンテナの準備と前の master の Release build だった。
1 分で終わる SwiftLint (strict) は、macOS の runner を別に 4〜5 分 (混んだ日は 20 分) 待っていた。analyzer は [278](278-perf-ci-run-swiftlint-analyzers-in-one-job.md) で扱う。

ユーザーの依頼 (2026-12-17): 「CI の高速化。job でかかっている時間を可視化するところから」→ 3 点 (性能の job・analyzer・macOS の待ち) を全部やる。

## 実測 (2026-12-17、gh の API の job と step の開始・終了)

push 1 回 (commit 83016794、Test・E2E・Performance が全部成功した run) の job ごと (待ち = job の作成から開始まで):

| job | 待ち | 実行 |
|---|---:|---:|
| Performance `resource-performance` | 0.2 分 | 28.1 分 |
| Test `SwiftLint analyzer rules` (macOS) | 0.1 分 | 22.1 分 |
| Performance `samba-network-performance` | 2.2 分 | 7.4 分 |
| Test `macos-tsan` (macOS) | 0.1 分 | 6.9 分 |
| Test `build-test` (macOS) | 0.1 分 | 6.0 分 |
| Test `SwiftLint (strict)` (macOS) | 5.1 分 | 1.0 分 |
| Test `macos-15` (macOS) | 5.4 分 | 4.2 分 |
| E2E の最長の 1 本 (13 本が並ぶ) | 0.1 分 | 4.0 分 |

混んでいた run (390f6131) では macos-tsan が 23 分、macos-15 が 19 分待った。PR #9 の run では SwiftLint (strict)・build-test・analyzer が
runner を得られず 1 時間 12〜18 分後に取り消された (「not acquired by Runner … capacity constraints」)。
2026-12-18 の e41ec58 でも job `macos-15` が runner を得られず打ち切られ、verify-agent-push が rc=1 になった (job だけ再実行して緑。Test run 50201522697 の attempt 2)。macOS の job を減らした後も、残る macOS の job で同じ止まりが起きる。

`resource-performance` の step `Alternating paired Release resource metrics` の内訳 (run の log の時刻から):

| | 69d6417a (17.7 分) | 83016794 (27.5 分) |
|---|---:|---:|
| Release の build 2 回 (今の commit・前の master) | 141 + 141 秒 | 324 + 322 秒 |
| 計測そのもの (40 回 × 約 11.6 秒) | 7.7 分 | 7.7 分 |
| 1 回ごとの起動 (`docker run` + `apt-get install time` + `swift test` の計画) | 1 回 約 8 秒、4.7 分 | 8.4 分 (差し引き。直接は測っていない) |

- 1 回ごとの起動の内訳 (69d6417a の pair 2): `Measuring pair` から `debconf` の行まで 5.7 秒 (コンテナの起動と apt-get)、`Planning build` まで 2.1 秒
- 前の master の build は、キャッシュの `.build` を写した (`PERF_REFERENCE_BUILD_SEED seeded=true`) 上の差分 build でも、SMBee と SMBeeTests を全部
  compile し直していた (今の commit の build と同じ秒数)。checkout で全部の source の timestamp が変わるため ([234](234-ci-performance-reference-build-ignores-restored-cache.md) と同じ理由)

## 変更

1. 性能の計測の image (commit「ci: 性能の計測の image に time を 1 回だけ入れ…」)
   - `bin/ci/resource-performance-image`: base の Swift image に time を入れた image を job の中で 1 回だけ作る (`docker run` + `docker commit`。registry に触らない)。
     tag は base の文字列の cksum から決める。`run-resource-performance` は今の commit と前の master の両側をその image で測る
   - `resource-performance-container` の `apt-get` の経路は、time の無い image のための予備として残した
   - `.github/workflows/performance.yml`: `.build/performance-build-sha` が前の master の SHA と一致して `.build` を写したときだけ、pair 1 の前の master も
     `--skip-build` にする (`PERFORMANCE_REFERENCE_PREBUILT`)。restore-key の prefix は `.swift-version`・image の digest・`Package.resolved` の hash を
     含むので、写した binary は同じ toolchain と依存で作られている。`docs/performance-resource-baseline.md` の「CI build cost」の
     「写した後も --skip-build にしない」をこの規則に書き換えた
   - 反証レビューの指摘を受けて、飛ばす判定を `bin/ci/performance-build-marker` に移した (commit「ci: 前の master の build を飛ばす判定に build の script の
     hash も入れ…」)。印は commit と build の script (`resource-performance-container`・`run-resource-performance`・`prewarm-swiftpm-artifacts`・`resource-performance-image`) の
     hash の組で、両方が一致したときだけ飛ばす。script を変えた commit では、写した上で差分 build する (両側を同じ設定で測る)。
     今の master のキャッシュの印は commit だけの古い形なので、push の後の最初の run は写すが飛ばさない (`prebuilt=false`)。飛ばす効果が見えるのは 2 回目の run から
   - pair 1 の `/usr/bin/time -v` の値 (process の行) は、build を含む側と含まない側で違う。gate (`compare-resource-performance`) は
     `type == "summary"` の行だけを読むので、判定は変わらない
2. SwiftLint (strict) (commit「ci: SwiftLint (strict) の job を build-test の step にまとめ…」)
   - `test.yml` の job `swiftlint` を消し、2 つの step (`make lint`・`make test-lint-rules`) を `build-test` の末尾に移した。
     `if: !cancelled() && steps.resolve.outcome == 'success'` で、build や test が落ちても lint は走る
   - CLAUDE.md の job 名の参照を直した。repo の中に job 名 `SwiftLint (strict)` を参照する検査は無く、master に branch protection は無い

## 確かめたこと

- `bin/ci/test-performance-scripts` に `test_resource_performance_image` を足した (image があれば docker を呼ばない / 無ければ run・commit・rm の順で作る)。
  実装をわざと壊して 2 回確かめた (mutate-verify): image の有無の判定を外すと `test_resource_performance_image` が赤、`run-resource-performance` が base の image で
  測る形に戻すと `test_run_resource_performance_log_path` が赤。どちらも戻すと緑
- `make lint` (actionlint・check-swift-version-pins・check-workflow-tee-status を含む) が通る
- `test_performance_build_marker` を足した (印が無い / 別の commit / 同じ commit と script / 別の script / 古い形の印)。実装をわざと壊して 2 回確かめた:
  script の hash の照合を外すと赤、commit の一致の判定を外すと赤
- CI では、pair 1 の前の master の側に `Build complete!` が出ないこと・`PERF_REFERENCE_BUILD_SEED seeded=true prebuilt=true` であることを確かめる

## 反証レビュー (fable の read-only 2 体、2026-12-17)

- 性能の job (3e3a08a): P1 なし
  - P2-1 (採った): build の設定を変える commit で、前の master を古い設定の binary のまま測る → 上の `performance-build-marker` で直した
  - P2-2 (採った): 飛ばす判定にテストが無く、commit の照合を外しても緑 → 判定を script に移してテストを足した
  - P3 (記録だけ): `test_resource_performance_image` の docker の stub は何も出力しないので、`docker commit` の出力が tag に混ざる退行を見ない
    (CI では image の名前が 2 行になって `docker run` が落ち、エラーを出さずに通ることはない)。stub は run・commit の失敗も模さない
  - P3 (記録だけ): tag は base の image の文字列から決め、有無しか見ない。GitHub の runner は毎回新しい VM で、古い image が残らない。
    docker を使い回す host で base を pull し直すと、古い image で測りながら metadata は新しい base の digest を書く。その host で回すときに直す
  - P3 (記録だけ。前からある): `.build` を写すと前の run の `resource-performance.log` も付いてくる。log を空にするのはコンテナで、その前に
    計測の step が落ちると、`if: always()` の step が前の run の log を読む。計測の step が赤なので緑にはならない
  - P3 (採った): `resource-performance-image` が docs に無い → `docs/performance-resource-baseline.md` の Process RSS の節に書いた
- lint の移設 (50ba5ee): P1・P2 なし
  - P3 (採った): Makefile と `bin/ci/test-swiftlint-custom-rules` のコメントが job `swiftlint` を指したまま → 直した
  - P3 (受け入れた): `Select an Xcode…` か Resolve が落ちると lint も走らない (以前は別の job で独立に落ちた)。どちらも build-test は赤
  - P3 (受け入れた): lint の失敗が job の末尾 (開始から約 6 分) で出る。以前は 1 分。runner の待ち 4〜20 分が消える分と、
    `verify-agent-push` が workflow 全体を待つことから受け入れた
  - P3 (未確認): test の hang で `swift test` だけを kill した後、孫の process が `.build` の lock を持ち続けると、`make lint` が step の上限 10 分まで待つ。
    job は既に赤。lock を引き継ぐかは確かめていない

## 進捗

- [x] 反証レビュー (fable の read-only 2 体: 性能の job / lint の移設)
- [x] 直した差分 (`performance-build-marker`) の 2 周目の反証レビュー (opus): P1 なし。P2 の 2 件 (テストの期待値が実装と同じ関数の出力で、
  hash を定数にしても緑 / `resource-performance-image` が hash の外) と P3 の 3 件を直した (commit「ci: build の印の hash に計測の image の script も入れ…」)。
  実装をわざと壊して確かめた: hash を定数にすると赤、image の script を hash から外すと赤。
  受け入れた P3: 4 つの script のどこか 1 バイトでも (コメントでも) 変わると、次の run は前の master を build し直す (時間がかかる側に倒れるだけ)
- [x] push の後の CI で、`resource-performance` の step の所要と内訳を前と比べる (見込み: 速かった回の形で 17.7 → 約 10 分、遅かった回の形で 27.5 → 約 14 分。実測は下記の 13.8 分・19.4 分)
- [x] 同じ run で、gate の結果と、前の master の pair 1 に build が無いことを確かめる
- [x] build-test の job の所要と、lint の 2 つの step が走ったことを確かめる

## 関連

- [278](278-perf-ci-run-swiftlint-analyzers-in-one-job.md): analyzer の job (この issue の 3 点のうちの 1 つ。測定はそちらに書く)
- [234](234-ci-performance-reference-build-ignores-restored-cache.md): 前の master の build にキャッシュを写す (この issue が `--skip-build` に進める)
- `docs/agent-performance-verification.md`: 20 ペアの規則 (変えていない)

## push の後の 1 回目の run (2026-12-17、commit e7305ed、Performance run 50069613900・job 154361924559)

- job `resource-performance` 21.1 分 (成功)。前の run は 17.7 分 (69d6417a) と 28.1 分 (83016794)。runner の速さが run ごとに違うので、
  job の所要どうしは比べず、計測 1 回あたりの起動の費用で比べる
- 計測 1 回あたりの起動の費用 = pair 2〜20 の 1 pair の間隔 ÷ 2 − `Executed 13 tests` の所要の中央値 (各 run の 40 回):

  | run | pair の間隔 | テストの中央値 | 起動の費用 / 回 |
  |---|---:|---:|---:|
  | 69d6417a (前) | 37.7 秒 | 11.6 秒 | 7.2 秒 |
  | 83016794 (前) | 48.5 秒 | 14.8 秒 | 9.5 秒 |
  | e7305ed (後) | 37.0 秒 | 14.7 秒 | **3.8 秒** |

  1 回あたり 3.4〜5.7 秒、40 回で 2.3〜3.8 分縮んだ。テストの所要が同じくらいの 83016794 と比べると、pair の間隔は 48.5 → 37.0 秒
- 計測の image は job の中で 1 回だけ作った (pair 1 の最初の `debconf` の行の 1 回だけ)
- 前の master の build は、見込みどおりこの run では飛ばしていない: `PERF_REFERENCE_BUILD_SEED seeded=true prebuilt=false … build_inputs=none->2783370991`
  (キャッシュの印が commit だけの古い形)。build は今の commit 222 秒・前の master 225 秒。飛ばす効果は、この run が書いた印を読む次の run で見る

## 前の master の build を飛ばした run (2026-12-18、先頭 75abe5b、Performance run 50167964715・job 154708824200)

- `PERF_REFERENCE_BUILD_SEED seeded=true prebuilt=true sha=ce2e8de…`。`Build complete!` は今の commit の 1 回 (184 秒) だけで、前の master の pair 1 は build しなかった
- job `resource-performance` **13.8 分** (前は 17.7〜28.1 分)。pair の間隔 28.6 秒・テストの中央値 11.7 秒・起動の費用 2.6 秒 / 回 (前 7.2〜9.5 秒)
- 同じ verify で Test・E2E・Performance が success、gate は PASS
- [x] push の後の CI で、`resource-performance` の step の所要と内訳を前と比べる
- [x] 同じ run で、gate の結果と、前の master の pair 1 に build が無いことを確かめる

## 2 回目 (2026-12-18、先頭 475cc10、Performance run 50182716319・job 154761161319)

- 今回も `prebuilt=true` で、build は今の commit の 1 回だけだった。ただし job は **19.4 分**で、1 回目の 13.8 分より長い
- 長くなった分は runner の速さの差と読む: 今の commit の build 327 秒 (1 回目 184 秒)、テストの中央値 14.9 秒 (同 11.6 秒)、pair の間隔 38.1 秒 (同 28.6 秒)、
  起動の費用 4.1 秒 / 回 (同 2.7 秒)。build もテストも同じ割合で遅いので、この変更の後退ではない。2 回の run だけなので、job の所要は 14〜20 分の幅で見る
- analyzer (同じ verify の Test run 50182716119): job 20.7 分、組ごとに 365・526・456・593・546・501 秒

## 番号の桁 (2026-12-17)

- 採番の道具が 4 桁の `0287` を出し、repo の検査 `bin/ci/test-issue-conventions` (3 桁だけを通す。`issues/README.md` も 3 桁) が Issues の workflow で落ちた。
  ユーザー決定 (2026-12-17): 287 に改名する。検査と README は 3 桁のまま
- コード・docs・workflow のコメントと commit message には「issue 0287」が残っている。走っている verify の run を取り消さないよう、
  `issues/` の外は書き換えていない。その後、コメントと docs の表記は `61aabd2` で「issue 287」に直した
