# 200 (chore): false-green 監査の low の発見と外した候補の記録

起票日: 2026-12-05

## 概要

false-green 監査 (forge Minimum+。2026-12-05。調査 3 体 + 相互の反証 + 統合) の出力のうち、単独の issue にしなかった low の発見・見解が割れた項・外した候補と、攻めて見つからなかった範囲を残す。
次の監査が同じ候補を出し直さないための記録。

統合の出力は high 2・medium 8・low 7・見解の割れ 4・外した候補 6。下の「外した候補」は 9 項で、統合の 6 項に、low から外した 2 項 (1・2) と記録 1 の仕様の部分 (9) を足したもの。行き先:

| 統合の項 | 行き先 |
|---|---|
| high: performance.yml の network の step の終了コード | [196](done/196-bug-performance-network-step-swallows-swift-test-exit-status.md) (196 で解消。2026-12-11 に壊した commit の run で step が落ちることを確かめた) |
| medium: pipefail が step ごとの書き方に任されている | 196 の対応方針 3 |
| low: network の計測の digest の確認が一部の回だけ | 196 の「直しても残ること」(未確認) |
| high: check-test-discovery のクラスの検査 | [197](done/197-bug-test-discovery-check-sees-one-class-after-smbeetestcase.md) |
| medium: メソッドの数の下限の余り / テストクラスの定義が 2 か所 / macOS の一覧との差を取る案、low: `#else` の枝 | 197 |
| medium: e2e.yml の追加の filter に「通った」の確認が無い | [183](done/183-test-operation-deadline-e2e-class-never-runs.md) に追記 |
| medium: ローカルの smoke の marker | [198](198-test-local-smoke-marker-written-without-proof-tests-ran.md) (ユーザー判断) |
| medium: sparse の E2E の assert、low: smoke-real-server の sparse の段 | [199](done/199-test-sparse-e2e-assertion-holds-without-a-hole.md) |
| medium: compare-resource-performance の skip | 下の記録 1 |
| low: pre-push の git diff の失敗 | 下の記録 2 |
| low: stress の step が実行の件数を見ない | 下の記録 3 |
| low: SMBEE_E2E_LARGE のテスト | 下の「外した候補」1 |
| low: SMBeeNetworkPerformanceE2ETests の直接の継承 | 下の「外した候補」2 |

## 記録 (単独の issue にしなかった発見)

### 記録 1: compare-resource-performance が比較できないときに 0 で終わる (F1。発火は未実測。ユーザー判断)

該当: `bin/ci/compare-resource-performance` の `compare` (`except ComparableError`) と `main` (`except Exception`)、`.github/workflows/performance.yml` の「Prepare previous successful master」

- `--fail-on-regression` を付けても、比較できない (metadata の不一致・JSONL が読めない など) ときは「Regression gate skipped.」と出して 0 で終わる。
  これは [done/056](done/056-ci-perf-history-comparison.md) が「比較不能な場合は `No comparable baseline` と明示する」と決め、`bin/ci/test-performance-scripts` が文言を固定している仕様
- `main` の `except Exception` は、比較のコードそのものの例外 (バグ) も同じ「skipped」にして 0 で終わる。こちらは 056 が挙げた「比較不能」の場合 (初回・fork・artifact の期限切れ・取得の失敗・metadata の不一致) に入らない
- 基準は「前に成功した master の push の run の commit」を API で選ぶ。関門が skip した run も成功なので、次の run の基準に選ばれる。
  性能の退行を含む commit の run が skip で成功すると、その次の commit は退行した commit と比べられ、退行は検出されないまま基準になる
- `bin/ci/verify-agent-performance` は比較を手元でやり直し、`**Performance regression gate: PASS**` の文言を要求するので、エージェントの push の経路では skip は合格にならない。
  素通りするのは、verify を回さない push (人の push・依存の更新の bot) の経路
- 発火条件は未実測: 現在と基準は同じ run の中で同じ runner で測るので、metadata が食い違うのは commit が計測の条件 (`.swift-image-digest` など) を変えたときに限られる見込み。
  過去の run で実際に skip したものがあるかは確かめていない
- 直すなら: (a) 関門が skip した run を基準の候補から外す (b) `except Exception` だけを 0 以外にする。どちらも独立に採れる。(b) は 056 の決定に触れない。
  残すなら、その理由と再提起の条件を `main` の直近のコメントに書く
- 再提起に要る証拠: skip で成功した master の run の ID (`gh run list --workflow performance.yml` と job の summary の「Regression gate skipped.」)

### 記録 2: pre-push が git の失敗を「変更なし」にする (F1。low)

該当: `bin/hooks/pre-push` の `files=$(git diff --name-only ... 2>/dev/null || true)` と `git log ... 2>/dev/null || true`

- `remote_sha` の object が手元に無い (fetch していない remote の先端へ force push する など) と `git diff` は失敗し、`files` は空になる。`Sources/SMBee` を変えた push でも関門を通らずに exit 0 になる
- 同じ箇所の別の 2 点: `git diff --name-only` は rename を検出すると新しいパスだけを出すので、`Sources/SMBee` の外へ移すだけの commit は関門に当たらない (`--no-renames` で旧パスも出る)。
  複数の ref を 1 回で push すると、`Sources/SMBee` に当たった最初の ref で `break` し、marker を確かめるのはその ref だけになる
- どれも発火は限られる (force push・移すだけの commit・複数の ref の push)。master へ直接 push する今の運用では起きにくい。その退行を当てたら red になるかは未確認 (スクリプトを読んだ結果)
- 直すなら: git の終了コードを見て、失敗なら「判定できない」として push を止め、`SMBEE_SKIP_E2E_GATE=1` を案内する。[198](198-test-local-smoke-marker-written-without-proof-tests-ran.md) を直すときに一緒に見る

### 記録 3: test.yml の stress の step が実行の件数を見ない (F2。low。今は発火していない)

該当: `.github/workflows/test.yml` の step「Cancel and teardown bounded stress」(`swift test --skip SMBeeE2ETests --filter 'KeepAlive|Cancel'` を 20 回)

- filter に当たるテストが 0 件でも `swift test` は 0 で終わり、20 回とも成功する。テストの名前を揃えて変える改名で起きる
- 今は run 47359119182 の job build-test で、各回 `Executed 101 tests, with 2 tests skipped` (反証レビューがログで確かめた)
- [252](done/252-ci-stress-step-repeats-harness-self-tests.md) で `--skip '\.SMBTest[A-Za-z0-9]*Tests/'` を足し、各回 `Executed 103 tests` になった (run 47589738388)。skip が当たりすぎても緑になる点も、この記録の直し方 (件数の下限) で見る
- 直すなら: 各回の出力をファイルに落とし、`Executed N tests` の N が下限以上であることを確かめる。同じ workflow の `bin/ci/check-xctest-durations` は 0 件のとき rc=2 で落ちるので、それを通す形でもよい

## 外した候補 (発見に数えなかったもの)

1. **`testReadStreamCountsFileLargerThan4GiB` (`SMBEE_E2E_LARGE=1`) がどの runner でも走らない** — [done/045](done/045-ci-large-file-offset-e2e-is-permanently-skipped.md) が扱い、`docs/coverage.md` の READ の行に、4GiB を超える通しの read は自動化していないこと・CI に戻すかは未定であることが書いてある (原文は英語: "not automated"・"restoring it in CI is undecided")。
   理由つきの skip で、決まっていないことも文書にある。調査の 1 体は 183 と同じ形として low に挙げ、1 体は決定済みとして外した。外した側を採った。
   再提起するなら「CI に戻すか」の判断としてで、検査の欠陥としてではない (4.3 GB を動かす時間の実測を添える)
2. **`SMBeeNetworkPerformanceE2ETests` だけが `XCTestCase` を直接継承する** — `.swiftlint.yml` の `no_direct_xctestcase_subclass` の `excluded` の直前のコメントに理由がある
   (`bin/ci/network-performance-study-arm` がこのファイルを `SMBeeTestCase` の無い古い commit へ写すので、job の時間切れに任せている)。意図した例外
3. **`SMBPathSeparatorE2ETests` が CI のどの workflow でも走らない** — ローカルの `smoke-all` の `smb311-signing-required` が回す。CI に足すかは [183](done/183-test-operation-deadline-e2e-class-never-runs.md) の範囲。
   ローカルで実行された証拠が無い点は [198](198-test-local-smoke-marker-written-without-proof-tests-ran.md)
4. **`SMBeeOperationDeadlineE2ETests` がどの runner にも当たらない** — 183 で起票済み
5. **`SMBeeSharedSessionRangedReadE2ETests` の multiflight が CI で skip される** — テストに理由のコメントがある意図した skip ([done/075](done/075-perf-linux-aes-ccm-pure-swift-throughput.md)・[done/080](done/080-bug-ci-multiflight-connection-closed.md))
6. **`AESCCMBenchmarkTests` と release 専用の `SMBeeResourcePerformanceTests` の skip** — 手で回すベンチと release の build だけのテストで、理由つき。183 でも数えていない
7. **性能の fixture が `createFile` の戻り値を捨てる** — [186](186-chore-dead-code-audit-low-findings-and-rejections.md) の記録 10 が、この監査で扱うとして回してきた項。
   どちらのファイルも、`createFile` の直後に `try FileHandle(forWritingTo:)` がある (`SMBeePerformanceRegressionTests.swift` と、`SMBeeNetworkPerformanceE2ETests.swift` の recorder の初期化)。
   作成に失敗すればそこで throw してテストが落ちるので、「空の入力を測って緑」にはならない。発見に数えない (残るのは compiler の警告だけ)。186 の記録 10 にもこの結論を書いた
8. **Apple container の側を CI の関門にしない** — [done/087](done/087-refactor-e2e-launcher-runtime-difference.md) の決定。marker が push の関門として読まれる点だけを 198 にした
9. **compare-resource-performance の「比較できないなら skip」そのもの** — done/056 の決定。違反に数えうるのは記録 1 の 2 点 (バグの例外も skip になる・skip した run が基準になる) だけ

## 攻めたが見つからなかった範囲

調査の 3 体の報告による。印を付けた 3 項は呼び出し元が読み直し、反証レビューも実物と合うことを確かめた。

- `test/e2e/run-swift-in-container.sh` の中のシェルは `bash -euxo pipefail` (読み直した)。`e2e.yml`・`samba-compat.yml`・`wire-stress-e2e.yml` は `PIPESTATUS` で終了コードを取り出している (読み直した)
- `bin/ci/require-xctest-passed` は「通った 1 回・skip 0 回」を要求し、`e2e.yml` は `required_test` が空なら落ちる (読み直した)
- `bin/ci/verify-agent-push`: issue だけの commit から祖先の run を選ぶ経路、missing / cancelled の扱い、状態の 4 行の要求
- `scripts/check-code-coverage.sh`: profdata・test の binary・数えた行が 0 件、重要なファイルが見つからない、のどれでも落ちる
- `bin/ci/check-xctest-durations`: 0 件のとき rc=2
- `bin/ci/lint-analyze` の module 名の canary、`bin/ci/test-issue-conventions` の件数の canary、`bin/ci/test-performance-scripts` の scenario の件数の固定
- `wire-stress-e2e.yml`: skip の検出・結果の marker・終了コードの 3 つを見る
- `Tests/` の XCTSkip (17 ファイル): CI の unit で skip されたのは `AESCCMBenchmarkTests` の 1 件と release 専用の 4 件。環境に依る skip (POSIX の blackhole への connect・NWListener) は run 47359119182 のログで実行されていた。
  E2E の smb302 の full の skip は guest・LARGE・multiflight の 3 件で、どれも理由つき
- macOS と Linux の unit の job の終了コードの伝わり方 (docker の exec と wait)
- `testProbeNegotiatesExpectedProfile` は未知の profile で XCTFail になる

走査の対象は `bin/ci/`・`bin/e2e/`・`bin/hooks/`・`scripts/`・`Makefile`・`.github/workflows/`・`Tests/` の skip。3 体の「ファイルごとの候補の件数」は統合の出力に残らなかったので、ここには写していない。

## 進捗

- [x] 記録 1 を直すか・残すかを決める (2026-12-11。ユーザー許可 (2026-12-06) によりレビューの上で推奨を採った。opus の反証は「修正して採用」)
  - 採った: (b)。`--fail-on-regression` のとき、`ComparableError` でない例外 (比較のコードのバグ) は `**Performance regression gate: ERROR**` を出し、stderr にも書いて rc 2 で終わる。
    比較できない場合 (056 の skip) と advisory のときは今までどおり 0
  - 反証が見つけた経路: UTF-8 で読めない JSONL (途中で切れた・壊れた artifact) は `UnicodeDecodeError` で `except OSError` を抜け、(b) だけを入れると 056 が skip と決めた場合を赤にする。
    `load` で `ComparableError` にした。inf の `runs` (OverflowError)・`math.log` / `expm1` の範囲外は異常な値でしか起きないので、バグとして赤にする
  - rc 2 の扱い: performance.yml の step に `continue-on-error` も `|| true` も無く、rc 1 と同じく step を落とす。`verify-agent-performance` も `set -e` の下の代入で止まる
  - テスト: `bin/ci/test-performance-scripts` の test_compare_history に、UTF-8 でない JSONL (skip・0) と inf の runs (rc 2・stderr・advisory は 0) を足した。
    変異: rc 2 を 0 に戻す → 赤、`UnicodeDecodeError` を外す → 赤
  - 採らなかった: (a) (関門が skip した run を基準の候補から外す)。基準は同じ run の中で前の commit を測り直したもので、エージェントの push は verify が skip を失敗として扱う。
    workflow_dispatch の `reference_sha` で比べ直せる。skip して成功した master の run は既に 1 件ある (issue 112 の 643c50b。cpu_model が unknown。Sources を変えていない CI の commit なので実害なし)。
    再提起の条件: 643c50b のほかに、Sources を変えた commit の run が skip して成功したとき (run の ID と job の summary の「Regression gate skipped.」を添える)
- [x] 記録 2 (2026-12-11): pre-push は git の失敗を「判定できない」として push を止め (`SMBEE_SKIP_E2E_GATE=1` を案内)、`--no-renames` で移すだけの commit も拾い、
  `Sources/SMBee` を変えた ref を全部確かめる。`bin/ci/test-e2e-launchers` に 5 本。変異: 前の pre-push に戻す → 移す・diff できない・2 つ目の ref の 3 本が赤
- [x] 記録 3 (2026-12-11): stress の step は各回の出力を `$RUNNER_TEMP` のログに落としてから表示し、`bin/ci/require-xctest-executed <log> 100` で `Executed N tests` の最大値が 100 以上かを見る
  (今は 103。run 47589738388)。テストは `bin/ci/test-e2e-launchers` の test_xctest_executed_counts。変異: 下限の比較を外す → 赤。
  「最大値でなく最後の行を取る」変異は緑のまま (XCTest は 'All tests' の集計を最後に出すので、実際の出力では等価)。workflow の配線そのものは push の後の CI の run で確かめる
- [x] high の check-test-discovery のクラスの検査は 197 で解消 (2026-12-05)。medium の残り (メソッドの数の下限の余り・テストクラスの定義が 2 か所・macOS の一覧との差を取る案) と
  low の `#else` の枝は、197 が案 1 (小さく直す) を採ったので残る。197 の「結果」の節に、検査の外に残るものを書いた
- 2026-12-06: 199 は done (sparse の E2E が穴の位置まで確かめる)。この issue の残りは継続

- 2026-12-11: 183 は done。`bin/ci/check-e2e-class-runners` は、どの E2E のクラスにも runner の filter が当たることを検査する (そのクラスが passed になったかは見ない)
