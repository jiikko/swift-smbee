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
  session が `send` から戻って `recordCleanupFullSendCompletion` を呼ぶ前にテストが `fireNext` すると、この経路に入る
- 決定的な確認: copy の `SMBSession` の送信の処理で、`transport.send` が戻ってから `recordCleanupFullSendCompletion` を呼ぶまでの間に、
  cleanup の締め切りを持つ request だけ 50ms 待たせた。対象のテストは 1 回目で同じ `cleanup_deadline_at_or_after_fixed_boundary` の close に入り、
  上の待ちで止まった（60 秒の時間切れ）。CLOSE の同じ形のテスト（下）も 3 回とも赤になった
- 呼び出し元に届く error は、自然な失敗では `connectionClosed`、50ms の確認では `timedOut` だった。
  session を終わらせる error は `timedOut` で、どちらが先に届くかは順序で変わると見ている（推測。順序は確かめていない）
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

- 2026-12-04 に手元の全件 run が `SMBUnsentRequestActivationTests` の `testM3CancelledOrdinaryFileIdRequestWaitsForItsWireBeforeClose` の後で止まった件。
  その近くのテスト（`testM3CommitBeforeFileCleanupIntentKeepsCommittedReadWireOwner` 以降）は上の上限の無い待ちを使っていない。
  同じ仕組みかは分からない
- 2026-07 の「テスト出力ゼロで止まる」形（この節は「失敗の後に止まる」形だけを説明する）

### 直し方の候補（未着手）

1. 競合: soft deadline を起こすテストは、`transport.waitForCommand` ではなく、session が送信の完了を記録したこと
   （`setCleanupFullSendBoundaryHookForTesting` の hook が呼ばれたこと）を待ってから `fireNext` する。
   同じ形のテストを洗い出す（`waitForCommand` の後に `fireNext` し、hook で境目を待っていないもの）。
   hook は `recordCleanupFullSendCompletion` が記録したとき（sender loop を使い、cleanup の締め切りと active record を持つ request）だけ呼ばれる。
   hook の枠は session に 1 つで、別の目的で hook を使うテスト（`SMBClientCloseReconnectRaceTests` に 2 本、`SMBUnsentRequestActivationTests` に 5 本）とは同じテストの中で共有できない
2. 上限: guard の外の 17 か所の上限の来ない待ちを、壁時計の上限（hang guard）を持つ待ちに置き換える。待つ呼び出しが来なければ、止まらず赤で終わる

## 状態: open（2026-12-04 に waiting から戻した）

「失敗の後に止まる」形は、上の「原因の特定」で仕組みが分かり、直し方の候補 1・2 はこちらで着手できるので open に戻した。

- 2026-07 の「テスト出力ゼロで止まる」形は、真因が**未確定**のまま。次に出たら、`stdbuf -oL` を付けた run の最後の `started` 行で停止テストを確定し、
  lldb（macOS なら `sample`）でスタックを取る
- issue 010 §修正方針 1（session 所有の single reader）は、hang の原因が何であれ**構造上のデッドロック B を取り除く**ので、再現を待たずに着手できる

（2026-09-08 に waiting へ移したときの記述は git の履歴にある）
