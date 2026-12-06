# 252 (ci): CI の cancel/teardown stress の step がテスト基盤の自己テストまで 20 回繰り返す

起票日: 2026-12-06

## 概要

`.github/workflows/test.yml` の job build-test の step「Cancel and teardown bounded stress」は
`swift test --skip SMBeeE2ETests --filter 'KeepAlive|Cancel'` を 20 回回す（[done/051](051-ci-cancel-teardown-interleaving-soak.md) で入れた。
狙いは遅い runner でだけ出る製品の cancel × teardown の interleaving）。
filter はテスト名の部分一致なので、テスト基盤そのものを確かめるテストも名前に `Cancel` を含むと選ばれる。
fake と基盤だけを通るテストは製品の interleaving を試さないので、繰り返しても検出は増えず、時間だけが増える。

## 実測（run 47550929616・job build-test・2026-12-05・master 43c2af9）

build-test のログを step の境界（`Run for i in $(seq 1 20)` の行）で切り、後ろの `Test Case ... passed (N seconds)` をクラスとテストごとに足した。

- stress の各回の実行は 107 件（`Executed 107 tests, with 2 tests skipped`。20 回とも同じ）。テストケースの所要の累計は 69.4 秒。
  step の通しはログの時刻で約 111 秒（18:02:30 の開始から最後の `Selected tests passed` の 18:04:21 まで）
- `SMBTest…Tests` で選ばれていたのは 5 件・累計 15.4 秒（テストケースの累計の約 22%、通しの約 14%）
  - `SMBTestTimeoutHelperTests.testCancelledHangWatchdogDoesNotExpire` 11.8 秒（1 回 0.6 秒。0.5 秒間「満了しない」ことを待つ否定の確かめで、繰り返しても同じ 0.5 秒を待つだけ）
  - `SMBTestTimeoutHelperTests.testAwaitWithTimeoutReturnsWhileTheOperationIgnoresCancellation` 3.1 秒
  - `SMBTestTransportTests` の 3 件 計 0.45 秒。このうち `testCancellingBlockedSendDoesNotCancelSharedSessionSendTask`（0.43 秒）は基盤の自己テストではない（下の「反証レビュー」）

ローカルの `make test`（本体の run 1 回）では基盤の自己テストは合計 0.8 秒で、分ける効果は無い。対象は CI の stress の step だけ。

## 対応方針

- 基盤の自己テストのクラス名を `SMBTest…Tests` に揃え、stress の step で `--skip '\.SMBTest[A-Za-z0-9]*Tests/'` として名前の規約で外す。
  クラスを列挙しないので、規約どおりに名付けた基盤のテストは今後も自動で外れる
- 規約から外れていた `SMBHangWatchdogWiringTests` を `SMBTestHangWatchdogWiringTests` に改名する（今は filter に当たらないが、規約を例外の無い形にする）。
  開いている [013](../013-linux-ci-intermittent-hang.md) の、実装をわざと壊して確かめた結果の表には旧名が残る（その時点の記録なので書き換えない）
- 本物の `SMBSession` を通る `testCancellingBlockedSendDoesNotCancelSharedSessionSendTask`（48acbba の issue 062 の修正の回帰テスト。fd605c4 で `SMBTestTransportTests` へ移っていた）は
  `SMBCancellationCorrelationTests` へ移し、stress に残す
- 規約（`SMBTest…Tests` には製品を通るテストを置かない）は `docs/testing.md` の Tier 1 に書く。機械の検査は無い
- 変更後の stress の各回の実行は 107 → 103 件（外れるのは 4 件・累計 15.0 秒）
- 製品のクラスの中に混ざった fixture の確かめ（`SMBUnsentRequestActivationTests.testFixtureWaitsStartedInAnAlreadyCancelledTaskReturn` / `SMBWireDiagnosticsTests.testTestingWaitersReleaseOnCancellationAndTerminalTransitions`。20 回で計 0.04 秒）は動かさない。移す手間に対して所要が小さい

採らなかった案:
- 自己テストを別の test target に移す: target の追加・CI の全 job の配線が要り、15 秒の削減に見合わない
- filter をクラスの列挙に変える: 製品の cancel 系のテストを足したときに stress から漏れる。今の部分一致は取りこぼしが無いことを優先した選び方なので残す

## 反証レビュー（opus のサブエージェント 1 体、2026-12-06）

- P1（採用）: `testCancellingBlockedSendDoesNotCancelSharedSessionSendTask` は本物の `SMBSession` で送信中の echo を取り消し、frame を出さないこと・sendTask を取り消さないこと・同じ messageId の CANCEL・drain 後の echo を確かめる製品の回帰テスト。
  名前で外すと 051 の狙いそのものが stress から抜ける。→ `SMBCancellationCorrelationTests` へ移した。`SMBTest…Tests` の残りに `SMBSession` / client を作るテストが無いことを grep で確かめた
- P2（採用）: 最初の集計は数字入りのクラス名（`SMBTransferM4Tests`）を落とす正規表現で、本体と stress の境界もずれていた。101 件・62.7 秒・約 25% を 107 件・69.4 秒・約 22% に直した（基盤の 15.4 秒は正しかった）
- P3（記録）: 013 の旧名は上のとおり残す。正規表現は将来 `SMBTesting…Tests` のような製品のクラスも外すが、今当たるのは 3 クラスだけ
- 2 周目（直した差分。P1・P2 無し）: 移したテストは本文・helper（`SMBeeTestHelpers`）・型（`BlockingSendTransport`）・クラスの上限と setUp が移動前と同じ。107 → 103 件も一致した。
  P3（記録）: `SMBTestTransportTests` が試す `InMemoryTransport` は `Sources/SMBee/SMBTransport.swift` の公開の型で、docs の「fake transport」は呼び方として正確ではない。
  今このクラスで stress の filter に当たるのは fake の `BlockingReceiveTransport` / `SMBValidateNegotiateScriptTransport` を通る 2 件だけで、カバレッジは減っていない。
  `InMemoryTransport` の cancel 系のテストを足すときは、`SMBTest…Tests` でなく製品のクラスに置く
- 反証できなかった点: `--skip` の照合の形（`SMBeeTests.<Class>/<method>`）・改名の影響（Linux の発見・lint・discovery の検査）・YAML と bash の引用符

## 範囲外

- stress の各回が実行の件数を見ない（filter に当たるテストが 0 件でも、skip が当たりすぎても緑になる）点は [200](../200-chore-false-green-audit-low-findings-and-rejections.md) の記録 3

## 関連ファイル

- `.github/workflows/test.yml` の step「Cancel and teardown bounded stress」
- `Tests/SMBeeTests/SMBTestTimeoutHelperTests.swift`（`SMBTestTimeoutHelperTests` / `SMBTestHangWatchdogWiringTests`）
- `Tests/SMBeeTests/SMBTestTransportTests.swift`
- `Tests/SMBeeTests/SMBCancellationCorrelationTests.swift`（移したテスト）
- `docs/testing.md` の Tier 1

## 進捗

- [x] skip の追加・改名・テストの移動・docs
- [ ] ~~ローカルで stress の 1 回分を流す~~ → できなかった（2026-12-06）。build の SwiftLint plugin が `Loading sourcekitdInProc.framework/Versions/A/sourcekitdInProc failed` で落ちる。
  変更していないファイル（`SMBRequestCodecTests.swift`）に `swiftlint lint --no-cache` を当てても同じように落ちるので、この変更とは関係ない
  （SwiftLint 0.65.0・Command Line Tools 27.0・Xcode なし）。`TOOLCHAIN_DIR=/Library/Developer/CommandLineTools` で lint は通るが、今度はコンパイルが `XCTest` を解決できない
- [x] push 後の CI で確かめた（commit「ci: cancel/teardown の stress の step でテスト基盤の自己テストを繰り返さない (issue 252)」、`bin/ci/verify-agent-push` rc=0、Test の run 47589738388 の job build-test）
  - stress の 20 回すべてで `Executed 103 tests`（各回 2 行で計 40 行）
  - `SMBTest…Tests` の Test Case は 0 件
  - `SMBCancellationCorrelationTests.testCancellingBlockedSendDoesNotCancelSharedSessionSendTask` は 20 回 passed
  - テストケースの所要の累計は 69.4 → 54.9 秒、step の通しは約 111 → 約 100 秒（step の最初の行から最後の `Executed` の行まで）。
    run はそれぞれ 1 回ずつで、runner の揺れを含む
