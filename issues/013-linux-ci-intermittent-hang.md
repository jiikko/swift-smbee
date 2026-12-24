# Linux CI の間欠ハング（demux/credit window 導入後）

- 種別: bug (CI blocker, 間欠)
- 発見: 2026-07-03。codex レビューは usage limit のため未実施 (要: 後日 codex-review)

## 観測事実

- master `Add SMB2 multi-flight response demux` (08dbcd6) の Test run 28601793534:
  `linux-build-test` が **10 分 timeout**（54 test case 開始後に無出力）、`code-coverage` も
  **15 分 timeout**。それ以前 (2026-07-02 04:51, 28566256583) は green。
- feature/smbclient-backlog run 28604385922: `linux-build-test` は完走したが
  `testClientSessionKeepAliveSendsPeriodicEchoUntilClose` が fail（期待 [echo, treeDisconnect,
  logoff] に **SMB2 CANCEL (12) が混入**）。`code-coverage` は同 run でも 15 分 timeout。
- macOS ローカルでは unit 5 連続 green（2026-07-03 実測）。Linux 固有・timing 依存。

## 分かっているメカニズム（部分）

- `close()` が keepalive task を cancel すると、in-flight ECHO transaction の
  cancellation handler が SMB2 CANCEL を送る（仕様通り）。CANCEL は messageId を 1 消費する
  ため、**それ以降の request の messageId が fixture (`InMemoryTransport` の pre-queued
  response の messageId) とずれる**。keyed demux では応答が orphan 化し、テストは
  接続 close (`receive` 空→ `connectionClosed` → failAll) まで進んで flake / 最悪ケースで
  応答待ちの直列化が乱れる。
- keepalive テスト自体の flake は 2026-07-03 に許容化済み（CANCEL を除外して assert）。
- hang の直接原因は未特定。候補: cancel 混入時の fixture messageId ずれで continuation が
  resume されない経路が残っている / `SMB2CreditWindow.reserve` 待ちが grant の来ない状態で
  永久 block（cancellation 非対応の待ち）。

## 追加観測 (2026-07-03)

- run 28605761487 では **macOS `build-test` も hang** (Build complete! 以降テスト出力ゼロで
  10 分 timeout、orphan に xctest + swift-package)。Linux 限定ではない。
- ローカル `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` での hang 再現は **別問題**
  (swift-test driver の build フェーズ / SwiftLint plugin × llbuild lane が semaphore 待ちで
  deadlock) であり、CI の「build 完了後・テスト出力ゼロ」hang とは一致しない。
- 対応 (観測強化): test.yml の macOS job は 480s で self-timeout して hung xctest を
  `sample` で stack dump、Linux job は `stdbuf -oL` で最後に開始した test 名が残るようにした。
  次に hang した run のログで真因を特定する。

## 次の観測手段（instrument-before-second-fix）

- CI (Linux) で `swift test --parallel` ではなく verbose + 各 test の timeout を付け、
  hang するテスト名を特定する（`SMBTestTimeoutError` の仕組みを session await 系の
  全テストに広げる）。
- ✅ 2026-07-03: `SMB2CreditWindow.reserve` の Task cancellation 対応を実装（waiter 除去 +
  CancellationError throw、unit coverage あり）。hang 再発時はこの経路を容疑から除外できる。

## 関連

- `issues/012-credit-window-followups.md`（credit window の設計残件）
- `issues/done/007-*`（過去の CI 10 分 hang → awaitWithTimeout 導入の経緯）

## 全数勘定 (2026-09-08) — アーカイブログから確定した事実

**新しい CI run を 1 回も回さずに、GHA のアーカイブログから全数を洗った**
（グローバルルール `instrument-before-second-fix.md`「CI でしか出ない不具合は、新しい run を
取る前に既存の失敗 run のログを全部取る」）。retention は 90 日で、対象は経過 67〜69 日だった。
**ログは手元に落としてあるので、以降 retention の期限は無い**（`tmp/` は gitignore なので
本表が保全の実体）。

### hang クラスの job は 8 件。すべて 2026-07-01〜07-02 に集中している

判定基準は「失敗 job の実行時間が step timeout (10 分 / 15 分) に達している」。

| run | job | 最後に started して結果が出ていないテスト | 無出力 |
|---|---|---|---:|
| 28608702243 | code-coverage | `testChangeNotifyCancellationSendsSMB2Cancel` | 786.8s |
| 28604385922 | code-coverage | `testChangeNotifyCancellationSendsSMB2Cancel` | 801.3s |
| 28605761487 | code-coverage | `testChangeNotifyCancellationSendsSMB2Cancel` | 791.1s |
| 28601793534 | code-coverage | `testChangeNotifyEventConvenienceProperties` | 791.7s |
| 28601793534 | linux-build-test | `testChangeNotifyEventConvenienceProperties` | 585.7s |
| 28491898150 | linux-build-test / Swift 6.0 | **テスト行なし**（`Build complete!` の後ゼロ） | 596.9s |
| 28494248126 | linux-build-test / Swift 6.0 | **テスト行なし** | 597.0s |
| 28605761487 | **build-test (macOS)** | **テスト行なし** | 583.6s |

### ここから言えること / 言えないこと

- **単一の停止点は無い**。3 群（cancellation テスト 3 / convenience テスト 2 / テスト行なし 3）に割れる。
- 🚨 **「最後に出た行 = hang 点」とは言えない**。対象 8 job はいずれも `stdbuf` を通しておらず
  （観測強化は 2026-07-03 に入れた）、後続テストの出力がバッファに残った可能性を排除できない。
  確定して言えるのは「その行が最後に現れ、timeout まで結果行が現れなかった」までで、
  幅は **583.6〜801.3 秒**ある。
- **「テスト行なし」の 3 件は別の形**。`Build complete!` の後にテストケース行が 1 つも出ない。
  本 issue が既に記録している「swift-test driver の build フェーズ / SwiftLint plugin × llbuild の
  semaphore deadlock」と同じ形の可能性がある（未確認）。macOS の `build-test` もこの群。
  → 2026-12-04 に訂正: Linux の 2 件は別の形ではなく、テストの実行中の止まりが stdout のバッファで見えなかったもの。macOS の 1 件は未特定。下の節「テスト出力ゼロの正体」を見る

### 2 つの仮説はどちらも支持されなかった

- **issue 010 の主仮説 A**（`testConcurrentReadChunksDemuxOutOfOrderResponses` が犯人）:
  run 28601793534 の Linux 2 job は**そのテストに到達していない**（実行はアルファベット順で
  `ChangeNotify…` < `ConcurrentRead…`）。同じ run の macOS job では当該テストが後で実行されて
  **pass している**。
- **「直前の cancellation テストが session をリークさせる」仮説**（2026-09-08 に Claude が立てた）:
  **誤り**。`testChangeNotifyCancellationSendsSMB2Cancel` は `cancel()` の後に
  `STATUS_CANCELLED` 応答を注入し、`awaitWithTimeout` 越しに `task.value` を await して
  `CancellationError` を確認している（`Tests/SMBeeTests/SMBChangeNotifyTests.swift` の同名のテスト）。Task も session も残らない。
  さらに parked な continuation は worker thread を保持しないので、
  「executor を枯渇させて次のテストを止める」機構も成立しない。

### 2026-07-03 以降は再発していない

`Test` workflow の直近 200 run（2026-07-02〜09-08）で、**step timeout に達した失敗 job は 1 件だけ**
（2026-07-29 の `linux-asan`, 970s）。しかもそれは
`SMBWireDiagnosticsTests.testCloseCauseAndVictimSnapshotAreLogged` が**失敗した後**に 13 分無出力
という**別 signature** で、本 issue の「テスト出力ゼロで無言に止まる」とは形が違う。

**ただし非再発は修正の証拠ではない**。2026-07-03 の対応（demux テストの順序非依存化 /
`awaitWithTimeout` の作り直し / credit waiter の cancellation 対応）と 2026-08 の
request timeout 既定化のどれが効いたのか、あるいはタイミングが変わっただけなのかは未確定。

## 派生して見つかった潜在バグ

`ControlledReceiveTransport.receive(maxLength:)`（`Tests/SMBeeTests/SMBeeTestSupport.swift` の test double）は
continuation を `pending` に保存するだけで **cancellation handler を持たない**。最終応答を
注入しないテストを書くと receive continuation が永久 pending になる。既存テストは応答を
注入しているので現状は発火しないが、次にこの double を使う人が踏む。

## 再発の観測 (2026-12-04、手元の Linux container)

- issue 121 の commit 5 を手元で検証したとき、Linux container の `swift test --skip SMBeeE2ETests`（全件）が 22 分無出力になった。
  image は `bin/ci/swift-image`、aarch64、Swift 6.2 系。`stdbuf` を通していなかったので、停止したテストは確定できない。
  最後に出た行は `SMBUnsentRequestActivationTests.testM3CancelledOrdinaryFileIdRequestWaitsForItsWireBeforeClose' passed` の直後で、次のテストの名前の途中で切れていた。
  通った run の順では、次は `testM3CommitBeforeFileCleanupIntentKeepsCommittedReadWireOwner`。止まったのはそれか、それより後のテストになる
- 止める前に container の中で `lldb -p <xctest の pid> --batch -o "thread backtrace all"` を取った。
  thread 1 は `XCTestCase.invokeTest` → `asyncTest` → `awaitUsingExpectation` → `RunLoop.run` の待ち。
  残りの 3 本は libdispatch の idle（`epoll_pwait` が 1 本、semaphore の timedwait が 2 本）で、Swift の task を実行している thread は無かった。
  CPU は 1%。lock や semaphore の奪い合いではなく、**async のテストが、resume されない continuation を待っている**形で、上の「分かっているメカニズム」の 1 つ目の候補と合う
- 同じ木で、`timeout 1500 stdbuf -oL -eL swift test …` にして回し直すと通った（934 件、26 秒）。時間の上限を付けない run は、止まると上限なしに待つ
- 同じ日の CI（c02a08e の Test）でも、Linux で `testWithTreeHasFiniteHardDeadlineWhenRequestTimeoutIsNil` が落ちた後、10 分の時間切れになった（issue 121 の進捗）。
  失敗の後に止まる形で、上の 2026-07-29 の `linux-asan` と同じ signature
- 次に手元で止まったら、`stdbuf -oL` を付けた run の最後の `started` 行で停止テストを確定し、上と同じく lldb でスタックを取る

## 原因の特定 (2026-12-04): 「失敗の後に止まる」形

c02a08e の CI で止まった `testWithTreeHasFiniteHardDeadlineWhenRequestTimeoutIsNil` は、手元の Linux container で再現し、
止まる仕組みと、その前の失敗の仕組みを分けて特定した。手元の作業ファイルは `tmp/issue013-2026-12-04/`（ignore 済み）。

### 止まる仕組み（テストの待ちに上限が無い）

- 失敗の後の `cleanupClock.waitUntilCallCount(atLeast: 2, timeout: .seconds(1), sleeper: { try await ManualSMBSleeper().sleep(for: $0) })` は、
  1 秒の上限を数えるのは **その場で作った `ManualSMBSleeper`** だ。この時計は誰も `fireNext` しないので、上限は来ない
  （`SMBContinuationCountBarrier.waitForCount(_:timeout:sleeper:)` の timeout task は、sleeper が戻るまで何もしない）
- 待っている 2 回目の sleep（hard deadline の 60 秒。`ManualSMBSleeper` の上の時間で、実時間ではない）は、`withTree` が soft timeout で返る経路でしか呼ばれない。
  `connectionClosed` で返ると呼ばれず、待ちは run の外の時間切れ（CI では 10 分の step timeout）まで続く
- 同じ書き方（`sleeper: { try await ManualSMBSleeper().sleep(for: $0) }`）は Tests に 53 か所。
  呼び出しを直接囲む文が壁時計の guard（`smbIssue102AwaitWithTimeout`・`awaitWithTimeout`・`withHangGuard`）でないものは 17 か所で、
  どれも囲む文が test の関数そのものだった（3 ファイル: `SMBClientCloseReconnectRaceTests` 6・`SMBSessionReaderLifecycleTests` 5・`SMBWireDiagnosticsTests` 6）。
  この 17 か所は、待つ呼び出しが来なければ失敗として終わらず、止まり続ける。guard の中の 36 か所は、guard の時間切れで赤になる

### 失敗の仕組み（送信の完了の記録より先に soft deadline を起こす競合）

- 観測: 失敗した回の wire log（対象のテストにだけ `SMBPerfLog.testSink` を付けた copy で取った）では、
  TREE_DISCONNECT の `sender_frame` の直後に
  `close_transport cause=cleanup_deadline_at_or_after_fixed_boundary error=timedOut` が出ていた。
  sleep は 5 秒の 1 回だけ（`requestedDurations == [5 秒]`）で、`fireNext` は soft deadline の timer を正しく起こしている
- 仕組み: `SMBCleanupDeadlines.disposition` は、送信の完了（`record.fullSendCompletedAt`）が soft deadline より前に
  記録されていないと、`eventTime >= softAt` で `.terminal` を返し、`applyCleanupDeadlineEvent` が session を終わらせる。
  テストは `transport.waitForCommand(SMB2Commands.treeDisconnect)` で待つが、これは transport の `send` の中で解ける。
  session が `send` から戻って `recordCleanupFullSendCompletion` を呼ぶ前にテストが `fireNext` すると、この経路に入る。
  `fireNext` は `ManualSMBSleeper` の時刻をその場で soft deadline まで進めるので、後から記録される `fullSendCompletedAt`（`sessionTime.now()`）は
  soft deadline と同じ時刻になり、「soft より前」の条件（`fullSendCompletedAt < softAt`）を満たさない
- 決定的な確認: copy の `SMBSession` の送信の処理で、`transport.send` が戻ってから `recordCleanupFullSendCompletion` を呼ぶまでの間に、
  cleanup の締め切りを持つ request だけ 50ms 待たせた。対象のテストは 1 回目で同じ `cleanup_deadline_at_or_after_fixed_boundary` の close に入り、
  上の待ちで止まった（60 秒の時間切れ）。CLOSE の同じ形のテスト（下）も 3 回とも赤になった
- 呼び出し元に届く error は、自然な失敗では `connectionClosed`、50ms の確認では `timedOut` だった。
  session を終わらせる error は `timedOut` で、どちらが先に届くかは順序で変わると見ている（推測。順序は確かめていない）
  → 2026-12-24: 順序で変わることを [0340](done/0340-bug-cleanup-request-past-its-deadline-gets-connection-closed.md) で確かめた。送信の完了が期限のタイマーより先に届くと `connectionClosed` になる不具合で、直した後はどちらの順でも `timedOut` になる
- production の判定は意図どおりと見ている（推測）: soft deadline の時点で送信の完了を session が記録していなければ、
  wire の状態が分からないとして session を終わらせる。テストが「transport が受け取った」を「session が送信を記録した」の代わりに使っているのが問題
- 同じ競合を持つテストがもう 1 本ある。`SMBClientCloseReconnectRaceTests.testTreeWireBarrierWaitsUntilFinalCreditGrantAcknowledgement` は、
  `transport.waitForCommand(SMB2Commands.close)` の後に `fireNext` し、CPU を 2 にした container の 600 回のうち 1 回 `connectionClosed` で落ちた。
  こちらは待ちが `smbIssue102AwaitWithTimeout` の中にあるので、止まらずに赤になる

### 再現の数

| 条件 | 回数 | 対象のテストの失敗 |
|---|---|---|
| 対象のテストだけ、CPU 8 | 150 | 0（通った回の log を消したので、毎回走ったことは未確認） |
| クラス全体、CPU 8 | 60 | 1（:352 の `connectionClosed` の後、手元の run に付けた `timeout 60` まで停止） |
| クラス全体、CPU 8、`SMBEE_PERF=1 SMBEE_TRACE_WIRE=1` | 120 | 0 |
| クラス全体、CPU 8、対象のテストにだけ sink | 300 | 0 |
| クラス全体、CPU 2 の container を 3 つ同時 | 600 | 1（wire log を取得）。別に CLOSE のテストが 1 |

### この節で説明できていないもの

- 2026-07 の「テスト出力ゼロで止まる」形（この節は「失敗の後に止まる」形だけを説明する。ゼロの形は下の節「テスト出力ゼロの正体」）

### `SMBUnsentRequestActivationTests` の止まり: `withHangGuard` が上限として働いていなかった

- 2026-12-04 に手元の全件 run が `SMBUnsentRequestActivationTests` の `testM3CancelledOrdinaryFileIdRequestWaitsForItsWireBeforeClose` の後で止まった（上の「再発の観測」）。
  このクラスの待ちは `withHangGuard`（3 秒）で包まれているが、`withHangGuard` は task group で書かれていた。
  task group は、時間切れの子が error を投げても、抜ける前に全部の子の終わりを待つ。取り消しに応じない待ち（`Task.value`・continuation）を包むと、時間切れの後も戻らない。
  同じ作りは `SMBIdleReceiveTimeoutTests.withHangGuard` と E2E の 2 つ（`SMBeeE2ETests` の `awaitWithTimeout`・`SMBeeSharedSessionRangedReadE2ETests` の `sharedSessionAwaitWithTimeout`）にもあった。
  `SMBeeTestSupport.awaitWithTimeout` には issue 010 のときにこの穴のコメントがあり、そちらは task group を使っていなかった
- 観測: cleanup の送信の完了の記録を 10ms 遅らせる変異を当てた全件 run（下の A）が、`testM3CancelledFileIdUseWaitsForFinalCreditGrantAckBeforeClose` の `started` の後で 25 分の上限まで止まった。
  このテストは `harness.watch.value`（別の task の終わり）を `withHangGuard` で待つ。どの待ちで止まったかは確定していない（`withHangGuard` が失敗を出さなかったので、ラベルが残らない）
- 推測: 12-04 の手元の止まりも、この作りで `withHangGuard` の時間切れが失敗にならず、止まり続けた形と見ている。根拠は弱い。
  手元の止まりは `testM3CommitBeforeFileCleanupIntentKeepsCommittedReadWireOwner` かそれより後のテストで起き（上の「再発の観測」）、A で止まったテストとは別のテストの可能性がある
- A2 が全件緑だったのは、止まりが再現しなかったことしか示さない。止まりは A の 1 回だけで、`withHangGuard` を寄せ直したことが止まりを防いだ証拠は無い。
  直したのは「時間切れの後も戻らない」穴だけで、待ちが終わらない原因そのものは分かっていない。次に同じ待ちが終わらなければ、全件 run は止まらず、ラベルつきの赤で終わる

### 直し方（2026-12-04 に実装）

1. 競合: soft deadline を起こすテストは、`transport.waitForCommand` ではなく、session が送信の完了を記録したこと
   （`setCleanupFullSendBoundaryHookForTesting` の hook が呼ばれたこと）を待ってから `fireNext` する。
   同じ形のテストを洗い出す（`waitForCommand` の後に `fireNext` し、hook で境目を待っていないもの）。
   hook は `recordCleanupFullSendCompletion` が記録したとき（sender loop を使い、cleanup の締め切りと active record を持つ request）だけ呼ばれる。
   hook の枠は session に 1 つで、別の目的で hook を使うテスト（`SMBClientCloseReconnectRaceTests` に 2 本、`SMBUnsentRequestActivationTests` に 5 本）とは同じテストの中で共有できない
2. 上限: guard の外の 17 か所の上限の来ない待ちを、壁時計の上限（hang guard）を持つ待ちに置き換える。待つ呼び出しが来なければ、止まらず赤で終わる

次のものを実装した。

- 候補 1: hook の代わりに、session の testing count（`SMBSession.waitForCleanupFullSendCompletionCountForTesting(atLeast:)`。`recordCleanupFullSendCompletion` が記録するたびに増える）を足した。
  hook の枠を別の目的のテストと奪い合わないため。soft deadline を起こす前にこれを待つのは、送信を変異で遅らせた全件 run で race に依存して落ちた 2 本
  （`testWithTreeHasFiniteHardDeadlineWhenRequestTimeoutIsNil`・`testTreeWireBarrierWaitsUntilFinalCreditGrantAcknowledgement`）。
  ほかに `transport.waitForCommand` の後に `fireNext` するテストは、この変異の run で落ちなかった（変異の遅れで落ちる形だけを数えたので、別の順序で落ちるものは数えていない）
- 候補 2: 上限の来ない時計で数える 53 か所（guard の外の 17 か所を含む）を全部、壁時計の上限（60 秒）を持つ
  `ManualSMBSleeper.waitUntilCallCount(atLeast:)`・`RequestTimeoutSleeperGate.waitUntilCallCount(atLeast:)`・`waitForCount(_:)` に置き換えた。
  `.swiftlint.yml` の `no_unfired_manual_sleeper_timeout` が、その場で作った `ManualSMBSleeper().sleep` を Tests で落とす（名前を付けて作り、誰も起こさない時計は検出しない）
- `withHangGuard` の 2 つと E2E の 2 つを、子の task を置いて戻る `smbIssue102AwaitWithTimeout` に寄せた。
  `SMBTestTimeoutHelperTests` が、取り消しに応じない待ちを包んでも時間切れで戻ることを固定する。
  `SMBReadPipelineTests` の task group（close と timer の再予約のどちらが先かを競わせるもの）は `smbIssue102AwaitWithTimeout` の内側にあるので、対象から外した
- E2E の cancel-storm（`SMBeeSharedSessionRangedReadE2ETests` の取り消した read の後始末を待つ所）は、時間切れを `try?` で握っていた。
  task group の作りでは止まって CI の時間切れで見えていたので、寄せた後は時間切れだけを失敗として投げる

反証レビュー（2026-12-04。issue の事実の反証を sonnet、差分を壊しにいくのを opus が、どちらも読み取りのみで行った）で、上の 2 つの直しのほかに出たものは次のとおり。

- 残した（この変更の外）: 上限の無い待ちは、ほかの形でも残る。包まずに書いた `await x.waitXxxForTesting(...)`（約 33 件）と `await task.value`（約 48 件）。
  名前を付けて誰も起こさない sleeper もあるが、見た範囲では壁時計の包みの中か、操作の中の門で、テストの main は止まらない（件数はレビュワーの grep で、数え直していない）。
  どれも、待つものが来なければ CI の job の時間切れまで止まる（下の「テストごとの見張り」で、1 本のテストの上限を付けた）。
  lint の `no_unfired_manual_sleeper_timeout` はこれらを検出しない
- 記録: 60 秒の上限が投げる `SMBContinuationWaitTimedOut` は、わざと時間切れを起こすテストが `catch is` で期待する型と同じ
  （`SMBSessionReaderLifecycleTests`・`SMBClientCloseReconnectRaceTests`）。今は書き換えた待ちがその do の中に無いが、入ると「呼ばれなかった」が期待どおりの時間切れとして緑になる
- 記録: `SMBTestTimeoutHelperTests` は `smbIssue102AwaitWithTimeout` だけを試す。4 つの包みが task group の作りへ戻っても緑のまま（包みは 1 行の委譲）
  → 218 (2026-12-12): 自前の実装のまま残っていた 4 つ (`SMBeeTestHelpers.awaitWithTimeout` ほか) も 1 行の委譲にし、timeout の error の型を `SMBIssue102WaitTimeout` の 1 つにした。8 つの包みは全部この自己検査が見る正本を通る
- 記録: `waitForCleanupFullSendCompletionCountForTesting` は、session が wire で失敗すると記録の無いまま戻る（testing count の待ちの共通の作り）。
  数は session の中で積み上がるので、先に cleanup の要求を出したテストは前の数に 1 を足して待つ（関数の doc に書いた）
- 却下: 「Linux の XCTest で `fulfillment(of:)` と `XCTestExpectation` の捕まえ方が compile error になりうる」。H4・H5 の run が Linux container でビルドして走らせた

検証（Linux container、`timeout 1500 stdbuf -oL -eL swift test --skip SMBeeE2ETests`。cleanup の送信の完了の記録を 10ms 遅らせるのが「変異」）。

| run | 条件 | 結果 |
|---|---|---|
| B | 変異なし、候補 1・2 | 934 件、失敗 0 |
| C | 変異あり、候補 1 の 2 つの待ちを外す | 934 件、失敗 2（上の 2 本。`SMBContinuationWaitTimedOut`・`Timed out waiting for the File CLOSE hard drain timer is registered` で、止まらずに赤） |
| A | 変異あり、候補 1・2（`withHangGuard` は task group のまま） | 上の 2 本は緑。`testM3CancelledFileIdUseWaitsForFinalCreditGrantAckBeforeClose` で 25 分止まった |
| A2 | 変異あり、候補 1・2、`withHangGuard` を寄せた後 | 934 件、失敗 0 |
| B2 | 変異なし、候補 1・2、`withHangGuard` を寄せた後 | 934 件、失敗 0 |
| H5 | `smbIssue102AwaitWithTimeout` を task group の作りに戻す | `SMBTestTimeoutHelperTests` が赤（外側の 10 秒の expectation が時間切れ）。戻さない H4 は緑 |

### 残りの上限の無い待ち: テストごとの見張り（2026-12-04）

上の「残した」で挙げた包みの無い待ちを、`tmp` の走査スクリプトで数え直した。壁時計の包みの外に `await task.value` が 138 件、
`await …wait…(…)` が 341 件、合わせて 479 件ある（字句の走査で、包みの内側かの判定は近似）。1 件ずつ包むのはやめ、
**テストごとの見張り**にした（ユーザー決定 2026-12-04。比べた案は、1 件ずつ包む・待ちの helper に上限を入れる・見張り）。

- `Tests/SMBeeTests/SMBeeTestCase.swift`: `SMBeeTestCase.invokeTest()` が `SMBTestHangWatchdog` を張る。上限は単体 120 秒、
  Samba を使う 11 クラスは `serverBackedHangWatchdogLimit` の 600 秒。超えると、テスト名と全 thread のスタック
  （macOS は `sample`、Linux は `lldb`）を stderr に出して `fatalError` で終える。既存の 81 クラスを継承に変えた。
  `.swiftlint.yml` の `no_direct_xctestcase_subclass` が、Tests で `XCTestCase` を直接継承するクラスを落とす
- `SMBEE_TEST_HANG_WATCHDOG=off` で見張りを外せる（デバッガでテストを止めるとき）
- 120 秒の根拠: 待ちの backstop（60 秒）より長く、ラベルつきの red が先に出る。CI のテスト 1 本の最長は Linux 6.06 秒・ASan 10.2 秒・TSan 8.4 秒
- 600 秒の根拠: 見張りはテスト 1 本ごとに張り直し、job 全体の経過時間は見ない。Samba を使う job の時間切れは e2e が 20 分、
  samba-compat・wire-stress が 30 分。止まりが job の開始から 10 分（30 分の job は 20 分）までに始まれば、job の時間切れより先にテスト名つきで終わる。
  それより後に始まった止まりは、job の時間切れが先に来る

反証レビュー（2026-12-04、opus、読み取りのみ）の指摘と扱い。

- 直した（High）: network performance のハーネスは `SMBeeNetworkPerformanceE2ETests`。
  `bin/ci/network-performance-study-arm` がこのファイルを古い commit の worktree へ写して比べる。そこには `SMBeeTestCase` が無いので、継承に変えると比べられなくなる。
  このファイルだけ `XCTestCase` の直接の継承に戻し、lint の対象から外した（見張りを持たず、job の時間切れで止まる）
- 直した: macOS の CI のテストの step は 480 秒（TSan は 840 秒）で `sample` を取る（Linux の job には `sample` の step が無い）。
  見張りが先に process を終えるので、この `sample` は走らない。見張り自身がスタックを出す
- 直した: 見張るのは `invokeTest()`（setUp・テスト・tearDown）の間だけ。最初のテストの前、
  suite の列挙、最後のテストの後、`swift run smbcli` は対象外。docs/testing.md とクラスの doc にそう書いた
- 直した: デバッガで止めると見張りが落とすので、環境変数で外せるようにした
- 直した: 見張りの配線（`invokeTest()` が `name` とクラスの上限で張ること）を `SMBHangWatchdogWiringTests` で固定した
- 記録（未確認）: 見張りは `DispatchQueue.global()` で動く。global queue の thread が全部止まっていると、見張りも動かない
- 記録: lint の正規表現は `class X<T>: XCTestCase`・`XCTest.XCTestCase`・typealias 経由の継承を検出しない（今は Tests に無い）
- 記録: macOS での見張りの発火とスタックの出力は手元で試していない（XCTest の無い Command Line Tools のため）。CI の macOS の run で通るのはテストの緑まで

検証（Linux container）。

| run | 条件 | 結果 |
|---|---|---|
| B5 | 全件（E2E を除く） | 937 件、失敗 0 |
| W1 | 止まるテスト（上限 5 秒）を足して単独で | 5 秒で `SMBee test hang watchdog: SMBHangProbeTests.testNeverFinishes did not finish within 5.0 seconds` を出し、signal 5 で終わった |
| W2 | W1 から見張りを外す | 60 秒の `timeout` で rc=124（テスト名は出ない） |
| M1 | `cancel()` を何もしない形にする | `testCancelledHangWatchdogDoesNotExpire` だけが赤 |
| M2 | 時間切れを予約しない形にする | `testHangWatchdogReportsTheLabelAfterItsLimit` だけが赤 |
| B6 | レビューの指摘を直した後の全件（E2E を除く） | 938 件、失敗 0 |
| W3 | W1 と同じ（スタックの出力を足した後） | テスト名の後に lldb の全 thread のスタック（86 フレーム。見張りの `terminate` を含む）、続いて Fatal error |
| M3 | `invokeTest()` が基底クラスの上限で張る | `SMBHangWatchdogWiringTests` だけが赤（120 秒 ≠ 321 秒） |
| M4 | 張ったものを記録しない | `SMBHangWatchdogWiringTests` だけが赤（nil） |

## テスト出力ゼロの正体（2026-12-04）

全数勘定の「テスト行なし」3 件のうち、Linux の 2 件は最初のテストの前で止まったのではない。
**テストの実行中に止まり、XCTest が stdout に書いた行がバッファに残ったまま process が殺された**。
2026-07-03 に `stdbuf` を入れる前の job は、どれも stdout をバッファしていた。macOS の 1 件は、同じ形だと見ているが特定していない。

- XCTest の stdout は、ファイル・パイプへ出すとブロック単位でバッファされる。書き出しの単位は経路で違う。
  - Linux（ファイルへ出す）: SMBee の全件の log は、SwiftPM の見出し 21 バイトを除くと 225,280 バイト（4,096 × 55）で行の途中から切れた。
    この経路では 4 KiB ずつ書き出されている。continuation を持ったまま待つテストを足して `stdbuf` 無しで回したもので、止まったテストとその前の 15 本の行が出なかった
  - Linux（小さなパッケージ）: テスト 80 本と止まるテスト 1 本を `timeout 60 swift test > log` で回した。
    swift:6.0-noble と今の image のどちらも、log は 8,213 バイト（見出しと 8,192 バイト）で行の途中から切れ、止まったテストの行は出なかった
  - 例外: SMBee の全件で、continuation を捨てて待つテストを止めたときは、止まったテストの行まで出た。小さなパッケージで同じ形にしても 8,213 バイトで切れたので、
    何が書き出させたかは分かっていない。本物の止まりは continuation を持ったまま待つので、持つ形の結果を採る
  - macOS（パイプへ出す）: 12-04 の CI（ccb3979）の macos-tsan の log を見た。`Test Case` / `Test Suite` の行は、秒ごとにまとめると約 16 KiB の塊で届いていた
    （13 秒分。うち 3 つは 27〜32 KiB）。1 秒に何回書き出したかは log から分からないので、16 KiB は目安
- Linux の 2 件（28491898150 = ee6fb81、28494248126 = 0399753）は、issue 007 の修正 6e83112 より前の commit。
  ee6fb81 を swift:6.0-noble・`--cpus 2` で、`stdbuf` 無しに 8 回回すと 3 回止まった。**3 回ともテストの行が 0 本**（log は 274 バイトで見出しだけ）だった。
  - 007 の主犯 `testConcurrentReadChunksSerializeWireTransactions` だけを `--skip` で外して 8 回回すと、1 回も止まらなかった。
    007 はこのテストを `--filter` で単独に回して 15 回中 7 回止まっている。回数は少ないが、止まったのはこのテストの中と読める
  - このテストは、通った run の出力で 3,259 バイト目に始まる。最初の 4 KiB を書き出す前の位置で止まる
  - 同じ commit を `stdbuf -oL` で 8 回回すと止まらなかった（行バッファで間合いが変わるのか、回数が少なくて偶然かは分からない）
- macOS の 1 件（28605761487 = 54b0251）は、issue 010 の修正 889e079 より前の commit。macOS の job がどのテストで止まったかは分からない。
  同じ run の Linux の code-coverage job は `testChangeNotifyCancellationSendsSMB2Cancel` で止まっていた。
  macOS も同じテストで止まったと仮定すると、54b0251 のテストをクラス名の順に並べた見積もりで、このテストは出力の約 11〜12 KiB 目にあたり、16 KiB の塊より手前になる。
  仮定と見積もりで、macOS では再現していない
- 全数勘定の残りの 5 件の「最後に出た行」も、バッファの分だけ本当の停止点より前の行でありうる。Linux の 5 件は、どれもおよそ 54 本目で切れていて、書き出しの境目と読める

今の CI での見え方:

- `linux-build-test` は `stdbuf -oL -eL` を通すので、行は止まった所まで出る
- `linux-asan`・`code-coverage`・macOS の job は stdout がバッファされたままで、最後の数 KiB〜16 KiB が出ない。
  ただし `SMBeeTestCase` の見張りは stderr（バッファされない）にテスト名と全 thread のスタックを出すので、止まったテストは分かる
- 見張りの文が出ずにテストの行も途中で切れていたら、`invokeTest()` の外（最初のテストの前・最後のテストの後）で止まったと読める

## `SMBUnsentRequestActivationTests` の待ちが終わらない原因（2026-12-04）

テストの部品の待ちが、取り消し済みの task から呼ばれると登録だけ残して戻らなかった。この止まりはテストの部品の中で閉じていて、production のコードは関わらない。

- 仕組み: `withTaskCancellationHandler` は、task が既に取り消されていると `onCancel` を本体より先に走らせる。
  `SMBActivationEventTransport.waitForSendCount` などは `onCancel` で待ち手を外す作りだが、その時点ではまだ登録が無いので何も外さない。
  その後に本体が待ち手を登録し、誰も resume しない
- 踏む場所: `startM3CancelledWatch`（M3 の 5 本のテストが使う準備の関数）の `prematureCloseObserver`。
  task を作った直後に `cancel()` するので、task が走り出す前に取り消しが届くと `waitForSendCount(3)` が残る。
  3 件目の送信（CLOSE）は準備の関数が戻った後にしか起きないので、`"... premature CLOSE observer exits"` の待ちが終わらない
- 再現: 1 CPU のコンテナでクラスだけを 200 回回すと、送信の完了の記録をわざと 10ms 遅らせた run で 1 回
  （`testM3WatchCancellationWaitsForChangeNotifyWireBeforeClose`、`Timed out waiting for CHANGE_NOTIFY premature CLOSE observer exits`）。
  4 CPU では遅らせた run と遅らせない run を合わせて 63 回で 0 回。1 CPU で出やすいと見ているのは、observer の task が走り出す前に `cancel()` が届きやすいからで、回数の差は統計の根拠になるほど多くない（推測）。
  10ms の遅れは止まりの仕組みに関わらない（`waitForSendCount` は送信の完了の記録を見ない）。遅らせない 1 CPU の 200 回では止まりは出ていない
- 前の観測との関係: run A は `testM3CancelledFileIdUseWaitsForFinalCreditGrantAckBeforeClose`（準備の関数を使う）の `started` の後で 25 分止まった。
  当時の `withHangGuard` は時間切れで戻らなかったので、同じ止まりが 25 分の止まりとして出たと見ている。止まった待ちのラベルが残っていないので、確定はしていない。
  12-04 の手元の止まりは、止まったテストが決まっていない（「再発の観測」の節。候補は `testM3CommitBeforeFileCleanupIntentKeepsCommittedReadWireOwner` かそれより後）。
  後の候補に準備の関数を使うテスト（`testM3LedgerLimitTerminationReleasesCancelledFileIdUseWaiter`・`testM3Watch…` の 2 本）が入る、というところまでしか言えない
- 直し方: 待ち手を登録する lock の中で `Task.isCancelled` を見て、取り消し済みならすぐ返す
  （`SMBActivationRace.wait`・`SMBActivationTestClock.waitForSleepCount`・`SMBActivationEventTransport.waitForSendCount` / `waitForCloseCount`）。
  repo のほかのテストの部品（`SMBContinuationCountBarrier.waitForCount` など）は既にこの形だった。
  `testFixtureWaitsStartedInAnAlreadyCancelledTaskReturn` が 4 つを取り消し済みの task から呼び、どれか 1 つの検査を外すとその待ちの名前で赤になる（4 本とも確認）。
  続けて、lock の外で `Task.checkCancellation()` を見てから登録していた `SMBActivationTestClock.sleep(for:)`・`SMBActivationEventTransport.send` / `receive` も、
  確認から登録までの間に取り消しが来ると残るので、lock の中で見る形にした（同じテストに 3 つを足し、検査を外すと 3 本ともその名前で赤になることを確認）。
  見る順序はそれぞれ元の順序のまま（正本は `docs/testing.md` のテストの部品の待ちの段落）
- 直さなかったもの: `SMBActivationEvent.wait` も同じ作りで、取り消し済みの task から呼ぶと取り消しでは戻らず `signal()` を待つ。credit grant のフックの中のテストがこの挙動に頼っている。
  取り消し済みならすぐ返す形にすると、クラスの 18 件の検査が落ちた。observer の待ちには使われていないので、そのままにした
- 同じ作りの監査: `withTaskCancellationHandler` の 67 か所を読んだ（サブエージェントが読み、RACE の候補は自分で読み直した）。
  ほかのテストの部品は全部、lock の中の確認か、取り消しを覚えておく旗で閉じていた。
  production で候補になったのは `NWConnectionTransport.connect` だけで、`start()` の前に `cancel()` が来たとき、後から付けた `stateUpdateHandler` に
  `.cancelled` が届くかは Network.framework 次第になる。macOS 27.0.1 で `cancel()` → ハンドラを付ける → `start()` を 1 回測り、`.cancelled` が届いた（ほかの OS バージョンは未実測）
  - 2026-12-09: macos-tsan (`macos-26`) でこの connect の取り消しのテストが 5 秒の待ちを超えた。[256](done/256-test-nwconnection-connect-cancellation-times-out-under-tsan.md) で継続

### 同じ run で出た別の赤: following の記録を ack の前に数えていた

- 遅らせない 1 CPU の 200 回で 2 回、`testFinalDrainReleasesTimerBeforeCreditGrantAckAndReapsRecordAfterAck` が
  `XCTAssertEqual failed: ("1") is not equal to ("0") - the following request record is reaped after its final response` で落ちた
- following の記録は、その final の credit grant の ack（`acknowledgeFinalCreditGrant`。`header.credits` は常に入る）の後で回収される。
  ack は caller が戻った後に来ることがある。テストは original の記録には回収の通知（`reapedRecords`）を待っていたが、following の記録には待たずに数を読んでいた
- 直し方: following の回収の通知を待ってから数を読む。待ちの順序の直しなので、実装を壊して必ず赤にする手が無い

### 直した後の run

- 1 CPU のコンテナでクラスだけを 200 回（10ms の遅れは入れない）: 200 回とも 62 件が緑。止まりも following の記録の赤も 0 回。
  直す前の同じ条件では following の記録の赤が 2 回だった。止まりは直す前のこの条件で 0 回だったので、止まりの直しの確かめは上の取り消し済みの task から呼ぶテストが担う

## 状態: open（2026-12-04 に waiting から戻した）

「失敗の後に止まる」形は、上の「原因の特定」で仕組みが分かり、直し方の候補 1・2 を入れ、`withHangGuard` を寄せ直した（2026-12-04）。
`SMBUnsentRequestActivationTests` の待ちが終わらない形は、テストの部品の待ちの取り消しの扱いで説明が付き、直した（上の節）。
2026-07 の「テスト出力ゼロで止まる」形のうち Linux の 2 件は、007 の主犯のテストの中の止まりがバッファで見えなかったもの（上の節）。
macOS の 1 件（54b0251）は、010 の修正より前の commit で起きたことまでしか分からず、どのテストかは特定していない。

- `SMBUnsentRequestActivationTests` の待ちが終わらない原因は、テストの部品の待ちの取り消しの扱いだった（上の節。2026-12-04 に直した）。
  run A の止まりがこれだったかは確定していない。次に止まったら、見張りが出すテスト名とスタックから始める
- issue 010 §修正方針 1（session 所有の single reader）は、hang の原因が何であれ**構造上のデッドロック B を取り除く**ので、再現を待たずに着手できる

（2026-09-08 に waiting へ移したときの記述は git の履歴にある）

## 2026-12-06: `SMBSessionReaderLifecycleTests` の 1 回だけの失敗 (止まりではない)

- CI の macos-tsan (05f56bb、issue 187): `testNextSendCanRestartReaderBeforeThePreviousTaskReturns` が 1 回落ち、同じ commit の再実行で通った
- Linux container の全体のテスト (90ffe67、issue 139): `testSessionReaderStartsAfterEachFullSendAndStopsWhenNoResponseIsOutstanding` が 1 回落ち、再実行で通った
- 2026-12-18: CI の code-coverage の job (run 50242621973、5d251cc) で同じテストが「Timed out waiting for reader starts after full …」で 1 回落ちた (5.0 秒)。
  その commit の変更 (issue 311、NEGOTIATE の署名の一覧) はこのテストの経路を通らない。落ちた job を再実行した
- どちらの変更も reader の起動・停止の経路を触っていない。止まり (hang) ではなく assert の失敗。3 回目が出たら、落ちた assert とその時点の reader の状態を見てから別の issue に切り出す

- 2026-12-11 (174): `POSIXSocketTransport` の受信は協調プールのスレッドを blocking の `recv` で占めていた (CPU 数の本数で他の Task が止まることを再現)。
  受信と接続を `DispatchQueue` へ移した。この hang との関係は未確認 (hang した run のテストが POSIX の transport を使っていたかは見ていない)

- 2026-12-11 (3 回目): CI の linux-asan (fdfae6a、issue 186 記録 9。消したのは本番が呼ばない `SMB2CreditWindow.reset` と AES-CMAC の compile されない `#else` で、reader の経路は触っていない) で
  `testNextSendCanRestartReaderBeforeThePreviousTaskReturns` が落ちた (run 48785510259)。止まりではなく `awaitWithTimeout` の時間切れで、落ちた待ちは
  「second send completes and wakes a replacement reader」(`transport.releaseBlockedSend()` の後に `waitForRequestSentCountForTesting(atLeast: 2)` が 5 秒で 2 に届かない)。
  前の 2 回の別の test・別の段とは違い、送信の完了を待つ段。その時点の reader の状態はログに出ていない (ASan の job は stdout の最後がバッファで欠けることがある)。
  失敗した job だけを再実行した。切り出すには、時間切れのときに reader の状態 (`receiveLoopRunningForTesting`・`readerTaskCountForTesting`・送信の試行の回数) をメッセージに出す観測が先に要る

- 2026-12-23: この節の 2 本が落ちる原因を見つけて直した。手元の Linux container の全体のテストで `testSessionReaderStartsAfterEachFullSendAndStopsWhenNoResponseIsOutstanding` (2026-12-24 に `testSessionReaderStartsWithEachRequestAndStopsWhenNoResponseIsOutstanding` へ改名) が
  また落ちた。このテストでは 3 回目で、切れた待ちは「reader starts after full-send」。待ちの手順を読み直した。別の issue には切り出していない。
  - 原因はテスト用の `ControlledReceiveTransport` にあった。`send` は、送信の試行を数えて待ち手を起こした後で、止める送信を `blockedSends` に入れていた。
    その間にテストが `releaseBlockedSend()` を呼ぶと、放す送信がまだ無い。送信は止まったままになり、次の待ちが 5 秒で切れる
  - 確かめ方: この 2 つの間に 0.1 秒の待ちを入れると、`SMBSessionReaderLifecycleTests` と `SMBCancellationCorrelationTests` の 42 本のうち、この 2 本だけが落ちた。
    切れた待ちの名前は、上の 2026-12-11 と 2026-12-18 の記録と同じ。2026-12-06 の 2 回は、名前の記録が無い
  - 直し: 試行を数える所を、送信を `blockedSends` に入れるのと同じ lock の中へ移した。
    直した後は、同じ所に待ちを入れて `SMBRequestTimeoutTests` と `SMBeePendingResponseStateTests` も加えた 58 本を 3 回動かし、1 本も落ちなかった。
    待ちを入れない形でも、全部のテスト 1,565 本と、この 58 本の 3 回が通った
  - 同じ形の `BlockingSendTransport` と `M2BlockingSendTransport` も直した。今のテストは放す前に session の答えを待つので、直す前に待ちを入れても落ちない。後で足すテストのための直し。
    `M2BlockingSendTransport` に入れた待ちは 10 ミリ秒。0.1 秒では、送信の始まりを 50 ミリ秒ほどで諦める `testClosingCancelsBlockedSendOwnedByCancelledTombstone` が落ちた
  - ほかの部品も、opus のサブエージェントに読ませた。同じ順が残るのは 2 つで、どちらも直していない
    - `CommandAwareCloseTimeoutTransport` の `waitUntilSent`: 応答を溜める前に合図する。使うテストは、放す前に session を待つか専用の合図を待つ。
      `testBestEffortCloseTimeoutAllowsReadToDrainAndClearsLedger` などが落ちたら、まずここを疑う
    - `POSIXLoopbackServer`: `accept` が戻る前に `close()` が来ると、descriptor と thread が process の終わりまで残る。`close()` で放されるのを待つテストは無い
  - 製品のコードの reader の起動・停止は変えていない。上の 2026-12-11 の行が要ると書いた観測 (時間切れのときの reader の状態) は足していない
