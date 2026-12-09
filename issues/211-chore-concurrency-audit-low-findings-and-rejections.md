# 211 (chore): concurrency 監査の low の発見・未確認の懸念・外した候補の記録

起票日: 2026-12-05

## 概要

concurrency 監査 (2026-12-05。forge Minimum+。swift-language-expert・architecture-reviewer・swiftui-test-expert の 3 体 + クロスレビュー) のうち、単独の issue にしなかったものの記録。次の監査が同じ候補を出し直さないように、外した理由と、再提起に要る証拠を書く。

全数: 統合の出力は high 1・medium 5・low 5・外した候補 3・意見が割れた点 3。

| 統合の出力 | 行き先 |
|---|---|
| high-1 (lease ID の衝突) | [207](done/207-bug-operation-lease-id-collides-across-reconnect-and-traps.md) |
| medium-1 (session の close の窓)・medium-3 (閉じる過程の 2 状態) | [208](done/208-bug-concurrent-session-close-returns-before-cleanup-finishes.md) |
| medium-2 (withFileLock) | [209](done/209-bug-with-file-lock-returns-success-after-session-closed-during-body.md) |
| medium-4 (tree の close の窓) | [210](done/210-bug-second-tree-close-fails-during-cleanup-intent-preparation.md) |
| medium-5 (precondition の trap) | 207 の対応方針 3 |
| low-1・low-3・low-4 | この issue の記録 1〜3 |
| low-2 (回帰テストの同期点) | 207・208 の対応方針 1 |
| low-5 (networkNameDeleted) | [139](done/139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md) に追記 |
| 意見が割れた点 3 つ (207・208・209 の直し方) | 各 issue の対応方針の表 (ユーザー判断) |

実行で再現した発見は 1 つも無い (どれもコードの読み合わせ)。監査は build・test を回していない。

## 記録

### 1. credit の fast path が、列で待つ waiter より先に credit を取る (飢餓は未確認)

- 該当: `Sources/SMBee/SMB2Header.swift` の `SMB2CreditWindowFastState.tryReserve` (guard は `!servicingWaiters` を見るが `waitersPending` を見ない) と、`SMB2CreditWindow.reserveCredits` の `if !preserveWaiterFIFO || waiters.isEmpty` (待てる呼び出しは `preserveWaiterFIFO` が false なので、waiter が居ても fast path を試す)。nonisolated の `reserveIfAvailable` (3 つ)・`reserveUpToIfAvailable`・`reserveUpToIfAvailableWithBalance` も `tryReserve` を通るので同じで、`SMBClient.swift` の送信の経路はまずこちらを使う (反証レビューの報告)
- 起きること: available が 1 以上あり、waiter が列に居て、drain が走っていない (`servicingWaiters` が false) 間に来た新しい予約は、列に入らずに credit を取る
- [done/012](done/012-credit-window-followups.md) と [done/068](done/068-perf-credit-fifo-head-of-line-blocking.md) は、waiter の列を FIFO にする理由を「大きい request の飢餓を防ぐため」と決めている。fast path についてはどちらにも書かれていない (grep で 0 件)。fast path は [done/106](done/106-feat-unsent-request-retirement-primitive.md) の作業で性能のために入った経路なので (反証レビューの報告)、意図かを確かめるなら 106 を読む
- 単独の issue にしなかった理由: 飢餓が起きる条件を示せていない。`servicingWaiters` が立つのは grant の drain の間 (同じ同期の区間) だけで、drain の後も先頭の waiter の charge を満たせなければ fast path はすぐ空く。先に取れる窓は「先頭を満たさない grant が来るたび」に開く (反証レビューで直した。最初の本文は「grant が来ると fast path は止まる」と書いていた)。先頭がどれだけ待たされるかはサーバの grant の出し方で決まり、測っていない
- 再提起に要る証拠: charge の大きい waiter を止めた状態で、charge 1 の予約を繰り返すと先頭の waiter が満たされないことを、回数で示すテスト。`SMBWireDiagnosticsTests.testCreditWindowPreservesFIFOHeadOfLineBlocking` が同じ状態 (grant の後に balance 1・waiter の charge 5) を作っているので、そこに charge 1 の予約を足せば、列を通らずに取ることは示せる (反証レビューの報告。飢餓の証拠にはならない)。直すなら `tryReserve` で `waitersPending` も見る形だが、fast path は性能の経路なので `SMBeePerformanceRegressionTests` と CI の Performance で前後を測ってから採る。意図どおりなら、`resumeReadyWaiters` の FIFO の説明のコメントに fast path の扱いを書き足す

### 2. close() が、取り消した keepalive の Task の終わりを待ち続ける可能性 (未確認)

- 該当: `Sources/SMBee/SMBClientSession.swift` の `performClose` (`await keepAliveTask?.value`)
- 1 体が懸念として挙げ、別の 1 体は「取り消された要求は呼び出し側へすぐ CancellationError を返し、wire の drain には期限があるので起きない」と結論した。決着していない
- 再提起に要る証拠: 応答しない fake の transport で `startKeepAlive` → `close()` を呼び、`close()` が上限つきで戻らないことを示すテスト
- 関連: [172](172-bug-keepalive-task-outlives-dropped-client-session.md) (keepalive の Task の寿命)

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
- 207・208・209・210 で解消 (2026-12-09): high-1 (lease ID の衝突)・medium-1 / medium-3 (session の close の窓)・medium-2 (withFileLock)・medium-4 (tree の close の窓)。どれも done へ移した
