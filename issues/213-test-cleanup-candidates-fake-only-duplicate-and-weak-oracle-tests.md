# 213 (test): 消す・書き換える候補のテスト 7 本 (fake だけの検査・重複・assert の無いテスト)

起票日: 2026-12-05

## 概要

test-cleanup 監査 (2026-12-05。forge Minimum+) が挙げた、消す・書き換える・強める候補 6 本と、反証レビューで足した 1 本 (7)。この監査はテストを消していない (候補を挙げただけ)。
**どの候補も変異は当てていない**。消す・書き換える前に、候補ごとの「先に当てる変異」を当て、残るテストが赤になることを見る。赤にならなければ消さない。
消したら、消した中身・理由・失うカバレッジをこの issue の進捗に書く。

## 候補

| # | テスト | 何が問題か | 扱い | 先に当てる変異と、赤になるはずのテスト |
|---|---|---|---|---|
| 1 | `SMBTestTransportTests.testTransportCancellationPropagatesCancellationError` | テスト用の fake `BlockingReceiveTransport` (`SMBeeTestSupport.swift`) だけを検査し、本番のコードを通らない。この fake を使うのはこの 1 本だけ | 下の「1 の扱い」(割れた) | fake の `ReceiveState.cancel` の resume を外す → `ScriptedBlockingReceiveTransport` を使う `SMBeeOperationTimeoutTests` (作るのは 8 か所。うち `testBestEffortCloseTimeoutKeepsTransportOpenWithCleanupTombstone` と `testCloseCreatedHandleTimeoutThrowsWithoutInvalidatingTransport` は transport を閉じないので `cancel` に届かない。残り 6 本が赤になるか、止まって watchdog が拾うかは未確認) |
| 2 | `SMBAsyncResponseTests.testAsyncPendingInterimResponseIsDiscardedBeforeFinalResponse` | interim の応答を捨てるループ (`while try SMB2AsyncInterim.isInterim(…)`) がテストの本文にあり、本番の捨てる処理を通らない。名前の主張が実際の検査より大きい | 書き換え: `isInterim` が async pending で true・sync の final で false を返す 2 つの assert に縮め、名前を合わせる | `isInterim` が常に false を返す → `SMBeeWireCharacterizationTests.testLiveRequestInterimThenFinalResumesOnceAtFinal` と `SMBAsyncResponseTests.testAsyncInterimThenMatchingAsyncFinalCompletes` |
| 3 | `SMBAsyncResponseTests.testCancellationAfterInterimSendsAsyncCancel` | `SMBeeWireCharacterizationTests.testCancelAfterInterimSendsAsyncCancel` と同じ主張。characterization の側は frame の数・TreeId 0・final の前に CancellationError を返すことも見ていて、主張を包む (反証レビューが 2 本を並べて読んだ) | 削除 (古い方の `SMBAsyncResponseTests` 側) | async の CANCEL を sync の形で組む・MessageId をずらす → `SMBeeWireCharacterizationTests.testCancelAfterInterimSendsAsyncCancel` |
| 4 | `SMBCancellationCorrelationTests.testReadCancellationSendsSMB2Cancel` | `SMBeeWireCharacterizationTests.testCancelAfterSendBeforeInterimSendsSyncCancel` と同じ主張 (sync の CANCEL・TreeId 0・AsyncId なし・MessageId の一致) | 削除か書き換え (下の「4 の扱い」) | TreeId を 0 以外にする・AsyncId を付ける・MessageId を取り違える → characterization の該当のテスト |
| 5 | `SMBWritePipelineTests.testTransferRefundPumpUsesOneStructuredTaskGroupCoordinator` の最後の assert | `pumpSource.contains("currently running retirement effects")` は、`Sources/SMBee/SMBClient.swift` のコメントの文字列が在ることだけを見る。コメントを言い換えると落ち、挙動が変わっても落ちない | この assert 1 つだけ外す (`taskCount == 1`・`withTaskGroup`・`group.addTask` の assert は残す) | なし (コメントの文字列の検査なので、本番の挙動の変異では赤にならない)。下の「5 の注意」 |
| 6 | `SMBSessionCopyTests.testSessionCopyDirectorySkipExistingSkipsCollidingFile` | assert が 1 つも無い (`copyDirectory(… skipExisting: true)` が throw しないことだけ)。`skipExisting: true` を使うテストは `Tests/SMBeeTests` でこの 1 本 | 消さずに強める: transport の outbound の command の列を assert に足す | 下の「6 の範囲」 |
| 7 | `SMBClientSessionTests.testClientSessionReadPrefixStopsAfterShortSuccessWhenMaxLengthExceedsFile` | 監査は「このテストだけが捕まえる壊し方がある」として残したが、反証レビューがその壊し方 (`SMBClient.prefixRead` の終わりの判定 `chunk.count < read.requestedLength` を `remaining` との比較に替える) を辿ると、このテストは緑のままで、捕まえるのは `testClientSessionReadPrefixStopsAfterShortSuccessAndReturnsOnEOF` だった (自分では辿り直していない) | 重複の候補。変異で確かめてから決める | 終わりの判定を `remaining` との比較に替える・break を消す → `…AndReturnsOnEOF` と `testClientSessionPrefixStreamStopsAfterShortSuccess`。このテストだけが赤になる変異が 1 つでも見つかれば残す |

件数の母集合: `Tests/SMBeeTests` の 88 ファイル。3 体が読んだ範囲と「残す」と決めたものは [214](214-chore-test-cleanup-audit-kept-tests-and-rejections.md)。

### 1 の扱い (監査で割れた)

- 削除する (2 体): 本番のどの行を変えても結果が変わらない
- 向き先を替えて残す (1 体): fake の中の `ReceiveState` は `ScriptedBlockingReceiveTransport` と共有で、このテストは共有の fake の取り消しの自己検査になっている。fake の自己検査は 214 で「残す」と決めた群 (`SMBValidateNegotiateScriptTransport` のテストなど) と同じ種類なので、テストの向き先を `ScriptedBlockingReceiveTransport` に替え、重複の fake `BlockingReceiveTransport` だけ消す

推奨は後者。先に表の変異を当て、`SMBeeOperationTimeoutTests` が赤になるなら自己検査は重複なので削除でもよい。赤にならないなら残す。
残す場合の注意: 今のテストは Task を作った直後に cancel するので、`receive` の先頭の取り消しの検査で先に投げ、`ReceiveState` を通らないことがある。`receive` が待ちに入った合図を確かめてから cancel する形にする。

### 4 の扱い

監査の 1 体は「reader の receive が始まる前に cancel が届く順序を守りたいなら、その順序を決まった形で作るテストに書き換える」と書いた。反証レビューが `SMBClient.swift` の `cancelPostAuthRequest`・`sendQueuedControl`・`cancelInFlightRequest` を読んだところ、判断に使うのは queue にあるかと `pendingResponses` の `sendPhase`・`asyncId` だけで、reader の状態は読まない。その順序でだけ通る分岐は本番に無いので、扱いは削除。このテストで実際に揺れる順序は send の完了と cancel の前後で、そちらは `testCancelBeforeSendCompletionEmitsNoWireCancelBeforeSendReturns` が決まった形で作っている。

### 5 の注意

外す assert は、`SMBClient.swift` の `startTransferRetirementEffectPumpIfNeeded` のコメント (worker の数を固定にすると独立した後片付けが直列になるので採らない、という理由) が残ることを守っていた。worker を固定の数にする退行は、残す 3 つの assert を通る (task group の中に固定の数の worker を置けば満たす)。独立した refund が並行に走ることを見る挙動のテストは見つかっていない (反証レビューがテスト名で探した範囲。未確認)。assert を外すなら、この退行を機械では捕まえないことを承知で外すか、並行に走ることを回数で見る挙動のテストを先に足す。

### 6 の範囲

- 今のテストは、ファイル単位の skip の分岐 (`SMBSession+Operations.swift` の `copyDirectory` の `catch SMBError.nameCollision where skipExisting`) を外すと赤になる (nameCollision がそのまま投げられる。throw しないことが実質の assert。反証レビューが読んだ)。「assert が無い」は「何も守っていない」ではない
- 守っていないのは、skip したファイルに余計な要求を出さないこと。command の列の assert で固定する
- テストが 1 本も無い分岐: ディレクトリ単位の skip (宛先の root の作成に対する `catch … where skipExisting`。今の fixture は root の CREATE が成功するので届かない) と、facade の `downloadDirectory`・`uploadDirectory` の skip (`SMBClientAPI.swift` の `catch SMBError.nameCollision where skipExisting && !resume` ほか)。強めるなら、この 2 つのテストを足す

## 関連

- [214-chore-test-cleanup-audit-kept-tests-and-rejections.md](214-chore-test-cleanup-audit-kept-tests-and-rejections.md)
- [199-test-sparse-e2e-assertion-holds-without-a-hole.md](done/199-test-sparse-e2e-assertion-holds-without-a-hole.md): 常に成り立つ assert の別の例 (E2E)

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

崩せなかった主張: 2 の loop がテストの本文にあること、3 の重複。直した記述: 1 で赤になるテストの数、4 の扱い (分岐は無いので削除)、5 の assert が守っていたもの、6 が今も赤になる理由と、テストの無い分岐。足した候補: 7。

## 進捗

- [ ] 1: 変異 → 扱いの決定
- [ ] 2: 変異 → 書き換え
- [ ] 3: 変異 → 削除
- [ ] 4: 変異 → 削除
- [ ] 5: 並行に走ることを見るテストを足すかを決める → assert を外す
- [ ] 6: command の列の assert を足す。ディレクトリ単位の skip と facade の skip のテストを足す
- [ ] 7: 変異 → 残すか消すかを決める
- 2026-12-06: 199 は done (sparse の E2E が穴の位置まで確かめる)。この issue の残りは継続
