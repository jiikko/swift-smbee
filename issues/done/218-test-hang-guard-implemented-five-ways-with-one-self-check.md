# 218 (test): hang guard のうち 4 つが smbIssue102AwaitWithTimeout に寄っておらず、自己検査の外にある

起票日: 2026-12-05

## 概要

`docs/testing.md` は、テストの hang guard (止まった待ちを上限で赤にする helper) を `smbIssue102AwaitWithTimeout` に寄せると決めている。[013](../013-linux-ci-intermittent-hang.md) の作業で 4 つの包み (`withHangGuard` 2 つと E2E 用の 2 つ) は 1 行の委譲になったが、自前の実装のまま残っているものが 4 つある。
「取り消しに応じない操作でも上限で戻る」ことを自己検査している (`SMBTestTimeoutHelperTests`) のは `smbIssue102AwaitWithTimeout` だけなので、残りの 4 つが戻らない作りに退行しても検査は落ちない。

test-helpers 監査 (2026-12-05。forge Minimum+) の発見。重さは low: 今の 5 つの実装はどれも上限で戻る作りで (反証レビューが 1 つずつ読んだ)、退行しても suite は止まり続けず、テストごとの見張りが 120 秒で終わらせる。失うのは、数秒で出るラベルつきの赤。

013 が既に記録している事実 (自己検査が 1 つだけを試すこと・`waitForOutboundFrameCount` の sleeper) と重なる。この issue は、残りの寄せを作業として切り出したもの。

## 詳細

### 自前の実装のまま残っている 4 つ

| 実装 | 置き場 |
|---|---|
| `SMBeeTestHelpers.awaitWithTimeout` | `SMBeeTestSupport.swift` |
| private の `awaitWithTimeout` | `SMBWireDiagnosticsTests.swift` |
| `awaitWithDeadlineHangGuard` (free function) | `SMBOperationDeadlineTests.swift` |
| `SMBValidationHangGuard.run` | `SMBValidateNegotiateScriptTransport.swift` |

正本の `smbIssue102AwaitWithTimeout` は `SMBClientCloseReconnectTestSupport.swift` (出現は 483、うち定義が 1、17 ファイル)。委譲済みの 4 つは、`SMBIdleReceiveTimeoutTests`・`SMBUnsentRequestActivationTests` の `withHangGuard` と、`SMBeeE2ETests` の `awaitWithTimeout`・`SMBeeSharedSessionRangedReadE2ETests` の `sharedSessionAwaitWithTimeout`。

### 実装どうしの差 (反証レビューが読んだ)

- 5 つとも、結果を 1 回だけ resume し、操作の Task を置いて戻る作り。task group の終わりを待つものは無い。`awaitWithDeadlineHangGuard` が待つ guard の Task は sleep しか await しないので、cancel ですぐ終わる
- 取り消しと timeout の順が違う: `smbIssue102AwaitWithTimeout` は timeout の error で resume してから操作を cancel する。残りの 4 つは、先に操作を cancel してから timeout で resume する。後者では、取り消しに応じる操作が先に `CancellationError` で resume しうるので、ラベルつきの timeout の文が出ないことがある
- 時間の引数が Double の秒と `Duration` で混ざる。timeout の error の型が別々

### 発火条件

残りの 4 つのどれかを、task group の終わりを待つ作り (または操作の Task の終わりを待つ作り) に書き換える退行。`SMBTestTimeoutHelperTests.testAwaitWithTimeoutReturnsWhileTheOperationIgnoresCancellation` が呼ぶのは `smbIssue102AwaitWithTimeout` だけなので緑のまま。
その helper を使うテストが止まったとき、ラベルつきの 3〜5 秒の赤にならず、`SMBeeTestCase.invokeTest()` の `SMBTestHangWatchdog` (単体 120 秒・Samba を使うクラス 600 秒) がテスト名とスタックを出して process を終える。

### 関連する小さい件: waitForOutboundFrameCount

`SMBeeTestHelpers.waitForOutboundFrameCount` (`SMBeeTestSupport.swift`) は、名前を付けて作った `ManualSMBSleeper` を内側の待ちに渡すが、進める呼び出しが無いので、内側の 1 秒の timeout は発火しない (013 が記録済み。lint の `no_unfired_manual_sleeper_timeout` は、その場で作って `.sleep` を呼ぶ形だけを落とし、名前を付けた形は通す)。外側の `awaitWithTimeout` があるので止まらない。
同じ関数のラベル `"outbound frame count (expectedCount)"` は、値が補間されていない (`\(expectedCount)` の書き損じ。反証レビューが見つけた)。

## 対応方針

1. 残りの 4 つを、署名を残したまま `smbIssue102AwaitWithTimeout` への委譲にする (呼び出し側は変えない)。委譲にすれば、取り消しと timeout の順も正本に揃う
2. 委譲にする前に決めること: timeout の error の型を 1 つにするか (するなら、型を名指しする catch を同じ commit で直す)。時間の引数をどちらに揃えるか。`awaitWithDeadlineHangGuard` が guard の Task を待つ理由を、入れた commit の diff で読む
3. 委譲にした後、正本を task group の作りに戻す変異で `SMBTestTimeoutHelperTests` が赤になることを見る (013 の変異の表の H5 と同じ)
4. `waitForOutboundFrameCount`: 内側の sleeper に `{ try await Task.sleep(for: $0) }` を渡す形に直し、ラベルの補間を直す
5. 名前から issue の番号 (`smbIssue102…`) を外すなら、別の commit にする

`Sources/SMBee` は変えないので smoke は不要。`make test` を回す。

## 関連

- [013-linux-ci-intermittent-hang.md](../013-linux-ci-intermittent-hang.md): 寄せの決定と、自己検査が 1 つだけを試すことの記録。待ちの上限の方針もそちら
- `docs/testing.md` の hang guard の段落
- [220-chore-test-helpers-audit-low-findings-and-rejections.md](../220-chore-test-helpers-audit-low-findings-and-rejections.md)

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

P1 3 件を反映した: 「suite が CI の job の上限まで止まる」は誤り (テストごとの見張りがある)、今は戻らない実装は無い、`withHangGuard` 2 つと E2E の 2 つは既に委譲。題と重さを直し、013 と `docs/testing.md` の既存の決定を引いた。崩せなかった主張: 自己検査が `smbIssue102AwaitWithTimeout` だけを試すこと、取り消しと timeout の順の差。

## 進捗

- [x] 4 つを委譲にする (2026-12-12): `SMBeeTestHelpers.awaitWithTimeout`・`SMBWireDiagnosticsTests` の private の `awaitWithTimeout`・`awaitWithDeadlineHangGuard`・`SMBValidationHangGuard.run` は、
  署名を残したまま `smbIssue102AwaitWithTimeout` を呼ぶ 1 行になった。取り消しと timeout の順も正本に揃った (timeout の error で resume してから操作を cancel する)
  - timeout の error の型は `SMBIssue102WaitTimeout` の 1 つにした。`SMBTestTimeoutError`・`SMBValidationHangGuardTimeout`・`SMBWireDiagnosticsTimeout` と、各自の resume-once の箱 (`ResumeOnceBox` ほか 3 つ) を消した。
    型を名指しする catch は同じ commit で直した (`SMBAsyncResponseTests` の 4 か所・`POSIXSocketTransportConnectAndSendTests` の 1 か所・`SMBOperationDeadlineTests` の drain の 1 か所)。
    `POSIXSocketTransportConnectAndSendTests.waitUntilBlockedInLiveSyscall` (hang guard ではない polling) が投げていた `SMBTestTimeoutError` も同じ型にした。`SMBDeadlineHangGuardError` は hang guard の外の 2 か所 (「timer が登録されなかった」など) が使うので残した
  - 時間の引数は各 helper の署名のまま (`SMBeeTestHelpers.awaitWithTimeout` は Double の秒を `.seconds(_:)` で渡す)
  - `awaitWithDeadlineHangGuard` が guard の Task の終わりを待っていた理由は、入れた commit (cdc2c48、issue 102 #18) の message にも diff のコメントにも無かった。guard の Task は sleep しか await しないので、待たずに戻しても結果は変わらない
- [x] 変異で自己検査の赤を見る (2026-12-12): 正本を `withThrowingTaskGroup` の形に戻すと、`SMBTestTimeoutHelperTests.testAwaitWithTimeoutReturnsWhileTheOperationIgnoresCancellation` が
  10 秒の expectation の時間切れで赤 (Linux の container)。今は 5 つ全部が正本を通るので、この自己検査が全部の hang guard を見る
- [x] waitForOutboundFrameCount を直す (2026-12-12): 内側の待ちに `{ try await Task.sleep(for: $0) }` を渡す。内側の上限は外側の 5 秒の guard より長い 10 秒にした
  (1 秒のままだと、発火しなかった前と比べて上限が縮み、負荷の日に内側が先に落ちる)。外側のラベルつきの赤が先に出て、内側は取り消しが届かないときの後片付けだけを担う。
  ラベルの補間は起票の後に直っていた (今のコードは `\(expectedCount)`)
- 検証: Linux の container で `swift test --skip SMBeeE2ETests` が 1315 本・skip 34・failure 0。`TOOLCHAIN_DIR=/Library/Developer/CommandLineTools make lint` が 0 件。`Sources` は変えていないので smoke は不要
- しなかったこと: 対応方針 5 (名前から issue の番号を外す) は任意なので行っていない。`smbIssue102AwaitWithTimeout` の出現は 480 を超え、名前を変えるだけの commit になる
- 反証レビュー (2026-12-12、opus の read-only サブエージェント 1 体。commit「残りの 4 つの hang guard を smbIssue102AwaitWithTimeout への委譲にし…」を対象): 発火条件のある退行は 0 件
  - 採った未確認リスク: `SMBNegotiateValidationTests` の `SMBValidationHangGuard.run` を受ける catch が時間切れも「error がある」と数え、`XCTAssertNotNil(run.error)` が hang でも通った (寄せの前からある穴)。
    時間切れだけを先の catch で `XCTFail` にした
  - 記録だけ: deadline のテストの時間切れの経路で、呼び出し元が先に戻り待ちの登録が少しの間残る。`SMBDeadlineTestEvent.reset` が残った登録を CancellationError で resume し、後から来る cancel は何もしないので害は無く、通るのは既に XCTFail したテストの後片付けだけ
  - 攻めて壊せなかったもの: 消した型の catch の移し漏れ (6 か所とも移っている)・cancel と timeout の順で結果が変わるテスト (hang guard は `task.value` を包むだけで、guard の cancel は中の Task に届かない)・手動の時計の呼び出し回数への干渉・時間の単位・`waitForOutboundFrameCount` の待ちの登録の後片付け・Darwin でだけのコンパイル
