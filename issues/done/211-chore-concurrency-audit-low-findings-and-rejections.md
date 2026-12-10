# 211 (chore): concurrency 監査の low の発見・未確認の懸念・外した候補の記録

起票日: 2026-12-05

## 概要

concurrency 監査 (2026-12-05。forge Minimum+。swift-language-expert・architecture-reviewer・swiftui-test-expert の 3 体 + クロスレビュー) のうち、単独の issue にしなかったものの記録。次の監査が同じ候補を出し直さないように、外した理由と、再提起に要る証拠を書く。

全数: 統合の出力は high 1・medium 5・low 5・外した候補 3・意見が割れた点 3。

| 統合の出力 | 行き先 |
|---|---|
| high-1 (lease ID の衝突) | [207](207-bug-operation-lease-id-collides-across-reconnect-and-traps.md) |
| medium-1 (session の close の窓)・medium-3 (閉じる過程の 2 状態) | [208](208-bug-concurrent-session-close-returns-before-cleanup-finishes.md) |
| medium-2 (withFileLock) | [209](209-bug-with-file-lock-returns-success-after-session-closed-during-body.md) |
| medium-4 (tree の close の窓) | [210](210-bug-second-tree-close-fails-during-cleanup-intent-preparation.md) |
| medium-5 (precondition の trap) | 207 の対応方針 3 |
| low-1・low-3・low-4 | この issue の記録 1〜3 |
| low-2 (回帰テストの同期点) | 207・208 の対応方針 1 |
| low-5 (networkNameDeleted) | [139](139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md) に追記 |
| 意見が割れた点 3 つ (207・208・209 の直し方) | 各 issue の対応方針の表 (ユーザー判断) |

実行で再現した発見は 1 つも無い (どれもコードの読み合わせ)。監査は build・test を回していない。

## 記録

### 1. credit の fast path が、列で待つ waiter より先に credit を取る (飢餓は未確認)

- 該当: `Sources/SMBee/SMB2Header.swift` の `SMB2CreditWindowFastState.tryReserve` (guard は `!servicingWaiters` を見るが `waitersPending` を見ない) と、`SMB2CreditWindow.reserveCredits` の `if !preserveWaiterFIFO || waiters.isEmpty` (待てる呼び出しは `preserveWaiterFIFO` が false なので、waiter が居ても fast path を試す)。nonisolated の `reserveIfAvailable` (3 つ)・`reserveUpToIfAvailable`・`reserveUpToIfAvailableWithBalance` も `tryReserve` を通るので同じで、`SMBClient.swift` の送信の経路はまずこちらを使う (反証レビューの報告)
- 起きること: available が 1 以上あり、waiter が列に居て、drain が走っていない (`servicingWaiters` が false) 間に来た新しい予約は、列に入らずに credit を取る
- [done/012](012-credit-window-followups.md) と [done/068](068-perf-credit-fifo-head-of-line-blocking.md) は、waiter の列を FIFO にする理由を「大きい request の飢餓を防ぐため」と決めている。fast path についてはどちらにも書かれていない (grep で 0 件)。fast path は [done/106](106-feat-unsent-request-retirement-primitive.md) の作業で性能のために入った経路なので (反証レビューの報告)、意図かを確かめるなら 106 を読む
- 単独の issue にしなかった理由: 飢餓が起きる条件を示せていない。`servicingWaiters` が立つのは grant の drain の間 (同じ同期の区間) だけで、drain の後も先頭の waiter の charge を満たせなければ fast path はすぐ空く。先に取れる窓は「先頭を満たさない grant が来るたび」に開く (反証レビューで直した。最初の本文は「grant が来ると fast path は止まる」と書いていた)。先頭がどれだけ待たされるかはサーバの grant の出し方で決まり、測っていない
- 再提起に要る証拠: charge の大きい waiter を止めた状態で、charge 1 の予約を繰り返すと先頭の waiter が満たされないことを、回数で示すテスト。`SMBWireDiagnosticsTests.testCreditWindowPreservesFIFOHeadOfLineBlocking` が同じ状態 (grant の後に balance 1・waiter の charge 5) を作っているので、そこに charge 1 の予約を足せば、列を通らずに取ることは示せる (反証レビューの報告。飢餓の証拠にはならない)。直すなら `tryReserve` で `waitersPending` も見る形だが、fast path は性能の経路なので `SMBeePerformanceRegressionTests` と CI の Performance で前後を測ってから採る。意図どおりなら、`resumeReadyWaiters` の FIFO の説明のコメントに fast path の扱いを書き足す

### 2. close() が、取り消した keepalive の Task の終わりを待ち続ける可能性 (未確認)

- 該当: `Sources/SMBee/SMBClientSession.swift` の `performClose` (`await keepAliveTask?.value`)
- 1 体が懸念として挙げ、別の 1 体は「取り消された要求は呼び出し側へすぐ CancellationError を返し、wire の drain には期限があるので起きない」と結論した。決着していない
- 再提起に要る証拠: 応答しない fake の transport で `startKeepAlive` → `close()` を呼び、`close()` が上限つきで戻らないことを示すテスト
- 関連: [172](../172-bug-keepalive-task-outlives-dropped-client-session.md) (keepalive の Task の寿命)

### 3. SMBOperationLeaseHarness.waitForBarrier の blocked の判定が await をまたぐ (未確認)

- 該当: `Sources/SMBee/SMBCleanupPreparation.swift` の `SMBOperationLeaseHarness.waitForBarrier`
- 1 体だけの指摘で、起票した側も証拠が足りないと書いている。lease を持たずに barrier を始める経路は `prepareTreeCleanupIntent` 自身のほかに見つかっていない
- 再提起に要る証拠: harness の単体テストで、`beginClose` の後に `beginBarrier` を呼ぶ順序を作り、判定が誤ることを示す

## 外した候補

1. **207 の付記「落ちない場合でも、`hasActiveLease` が別の session の同じ ID の lease を取り違える」**: 同じ ID が同時に生きると、取り違えより先に `precondition` で落ちる。残るのは、古い lease が終わった後に、古い ancestry を持つ非構造の Task が残っていて、新しい session が同じ ID の lease を持っている間 (207 の発火条件の節に書いた)。207 の本体とは分け、独立の発見に数えない。再提起に要るのは、その間に `hasActiveLease` が true を返して `close()` の分岐が変わる順序の再現
2. **208 の理由づけ「`SMBSession` が自前の executor を持つので窓ができる」**: 窓の原因は actor の再入で、executor の種類は関係しない。窓そのものは 208 に残し、理由だけ直した
3. **既存の issue と重なる候補**: 3 体とも新しい発見に数えず、番号だけを記録した (132・139・148・149・160・172・174・186・188・189・131)。どれも再提起の条件を満たす新しい証拠は無い

## 攻めたが見つからなかった範囲・読んでいない範囲

- `Sources/SMBee/SMBClient.swift` (約 1.1 万行) の大半は読んでいない。3 体が読んだのは、close・tree の cleanup・lease・credit に関わる部分。transfer (read / write の並行)・再送・CANCEL の経路の並行性は、この監査では見ていない
- K2 (排他の持ち主の寿命) は 209 の 1 件。K3 (戻らない・諦めない状態) は記録 1・2 の未確認の 2 件だけで、確かな発見は無い
- 取り消された post-auth の要求が呼び出し側へすぐ戻ること、wire の drain に期限があることは、1 体が読んで確かめた (記録 2 の反対側の根拠)

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

直した記述: 記録 1 の fast path が空く時点、nonisolated の入口、fast path が入った issue (106)、外した候補 1 の「短い間」。崩せなかった主張: `tryReserve` の guard、`preserveWaiterFIFO` の向き、対応表の件数、記録 3 の経路の数。

## 進捗

- [x] 記録 (2026-12-05)
- 139 で継続 (2026-12-06): low-5 (`networkNameDeleted` を再接続の理由に数える) は 139 では変えず、189 で backoff と組で決める
### 2026-12-10 の読み直し (記録 1〜3)

- 記録 2: 「再提起に要る証拠」のテストは既にある。`SMBClientSessionTests.testClientSessionCloseSkipsGracefulTeardownWhenKeepAliveEchoNeverDrains` は、ECHO に応答しない fake で keepalive の ECHO を送らせてから `close()` を呼び、上限つきで戻ることを見る。
  `performClose` は `await keepAliveTask?.value` の後で cancelled request の drain を登録するので、このテストが「close registers the cancelled request drain」まで進むこと自体が、取り消した keepalive の Task が終わった証拠になる
  変異で確かめた (2026-12-10、Linux): keepalive の `session.echo()` を取り消しの届かない `Task { ... }.value` に包むと、このテストと `testClientSessionCloseWaitsForInFlightKeepAliveEcho` の 2 本が、その待ちの 5 秒の上限で赤になる。戻すと 2 本とも緑。懸念は今の実装では起きないと判断して閉じる
- 記録 3: 2 つの向きに分けて読んだ。
  - await の間に lease が外れて起こされない待ちになる向きは起きない。待ちに入る遷移 (`transitionOperationLifecycle(.waitForBarrier)`) が actor の中で同期に `isBlocked` を読み直し、blocked でなければすぐ resume する
  - 待つべきなのに待たない向き (await の間に新しい lease・barrier が入る) は、lease については起きない。`beginClose` は worker を起こす前に同期で `closing.insert(owner)` し、lease の受け付けは `isAdmissionStopped` で断る。
    barrier の開始 (`beginBarrier`) は closing を見ないが、barrier を張るのは `SMBSession.prepareTreeCleanupIntent` の 3 か所だけで、close はそれを `beginClose` より先に同じ Task で済ませる。残るのは、close の評価の await の間に別の `prepareTreeCleanupIntent` が、最初の準備では対象でなかった request に barrier を張る順序だけ (示せていない)
- 記録 1: fast path を通るのは待てる予約 (`reserveCredits` は `preserveWaiterFIFO: !waitIfUnavailable`) と nonisolated の `reserveIfAvailable(charge:)` などで、どれも `waitersPending` を見ない。
  `preserveWaiterFIFO` を入れた commit (issue 102 #14 #15 の M1) は「待たない予約は FIFO の先頭を追い越さない」と書くが、待てる予約の扱いは書いていない
- 記録 1 の判断 (2026-12-10、opus の反証レビュー 1 体を通した): **今の形を残し、理由を `SMB2CreditWindow.resumeReadyWaiters` のコメントに書いた**。
  - 追い越しが取るのは drain の残りだけ。waiter が居る間の grant は `grantSynchronously` が `waitersPending` で断り、`grantFromActor` が同じ lock の中で `servicingWaiters` を立てるので、先頭が先に取る
  - 新しい予約も列に並ばせる案 (`tryReserve` に `!waitersPending`) は採らない。固定の charge で待つ先頭 (`SMBClient.reserveCredit` は packet の CreditCharge を `minimumCharge` にする。QUERY_DIRECTORY は先に読んだ残高で大きさを決める) を残高が満たせず、
    送信中なのが置いたままの要求 (CHANGE_NOTIFY) だけで、サーバが grant を絞ると、後ろの予約も全部止まり session 全体が止まる。今の形の最悪は、その先頭の飢餓に留まる
  - 飢餓が起きるには、サーバが credit の総数を固定の上限に抑え、先頭の最小が 2 以上で、小さい要求が上限 − 最小 を超えて送信中であり続けることが要る。1 credit で受ける `reserveUpTo` の READ / WRITE は飢えない
  - 再提起に要る証拠: Windows・NAS (または `smb2 max credits` を小さくした Samba) で、固定の charge の要求の `credit_wait` が長く、他の通信が進み続ける trace。そのときの直し方は列を止めることではなく、固定の charge の先頭を作らない (QUERY_DIRECTORY も READ / WRITE と同じく予約した量に大きさを合わせる) 方
  - 同じレビューの付記 (直していない): 待たない予約の取り消しで refund する 2 か所 (`reserveIfAvailable(charge:treeIdentity:requestIdentity:cancellationToken:)` と `reserveCredits` の fast path) は、`refund` が `servicingWaiters` を立てた後に drain を閉じない。
    waiter が居る間は次の actor の drain まで fast path が止まるが、次の `resumeReadyWaiters` の `endWaiterDrain` で戻る。drain の外では waiter が居れば残高は先頭の最小より小さいので、起こし損ねにはならない (レビューの読み。実行では確かめていない)
- 207・208・209・210 で解消 (2026-12-09): high-1 (lease ID の衝突)・medium-1 / medium-3 (session の close の窓)・medium-2 (withFileLock)・medium-4 (tree の close の窓)。どれも done へ移した
- 2026-12-10: 記録 1〜3 を上の「読み直し」で決着した (記録 1 は今の形を残してコメントに理由を書き、記録 2 は既存のテストと変異で退け、記録 3 は残る順序を再提起の条件として残す)。この issue を閉じる
