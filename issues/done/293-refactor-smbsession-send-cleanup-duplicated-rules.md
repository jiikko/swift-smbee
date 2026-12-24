# 293 (refactor): SMBSession の送信・cleanup の経路に残る写しを、121 の候補 3 の着手と一緒に寄せる

起票日: 2026-12-17

> 済み (2026-12-24)。最後の C は、121 の候補 3 の S5 の続きで寄せた。
> 2026-12-18 から保留にしていた。送信の経路の record とタイマーの持ち主に触るので、121 の候補 3 に着手するときに再開すると決めていた。

## 概要

288 の監査 (設計系) で、`Sources/SMBee/SMBClient.swift` の `actor SMBSession` に、同じ規則を何か所にも写した箇所が見つかった。
どれも今は不具合を起こしていないが、規則を変えるときに写しの 1 つだけが変わり、compile もテストも止めない形になっている。
送信の経路・応答の照合・cleanup の状態に触るので、121 の候補 3 と一緒に寄せる。
起票したときは、機能を足すときまで待つとしていた。2026-12-24 に、機能を足すのを待たずに 121 の候補 3 を行うと決めた。残りもそこで行う。

## 写しの一覧 (どれも `Sources/SMBee/SMBClient.swift`。行番号は動くので関数名で書く)

| 記号 | 写し | 場所 | 寄せ方 |
|---|---|---|---|
| A | CLOSE が未解決の FileId を台帳 (`cleanupLedger`) で拒む規則と文言 | 判定は `validateFileIdAdmission` の 2 つの overload・`validateTransferFileAdmission`・`beginCleanupAttempt` ("already has an unresolved CLOSE attempt") の 4 か所。`beginFileCleanupIntent` は他の record を拒むための同じ文言を作るだけ | 台帳の問い合わせと error の生成を 1 つにする。overload の片方は cleanup の FileId を bytes で、もう片方は key で受ける |
| B | cleanup のタイマーの選び方 (tree の intent の持ち主なら intent のタイマー) | `registerPendingResponse` と `enqueuePostAuthRequest` | 1 つの関数にし、intent のタイマーが無いときの意味を決める。前者は intent の `timeoutIdentity` か `timeoutTask` が nil なら、`cleanupDeadlines` があるときに新しいタイマーを起こす。後者は intent の値を nil のまま採る。その状態に、製品の呼び出しからは届かない (2026-12-24 に読んで確かめた)。TREE_DISCONNECT を送るのは、intent 1 つに 1 回だけ。送る前に期限が来た tree は、この 2 つの関数より先に通る `validateTreeAdmission` が断る。121 の「タイマーの持ち主を 1 つに」が済めば、この写しは消える |
| C | error を `SMBRequestCallerState` に分ける規則 | enqueue の catch・`runSenderLoop`・`failPendingResponse`・`normalizeActiveRequestRecordAtTerminalJoin`・`failAllPendingResponses`・`failTransferRequest` | `SMBRequestCallerState(classifying:)` を 1 つ置く。今は同じ `treeUnavailable` が拒んだ位置で `.localRefusal` にも `.transportError` にもなる。製品が読むのは `== .pending`・`== .cancelled`・`== .timedOut` と診断だけなので、挙動への影響は無い。名前は初期化 2 つ (`init(failure:)`・`init(failureBeforeCommit:)`) にした |
| D | wire drain の持ち主が deadline に達したら終端にするブロック | `sendQueuedControl`・`wireDrainDeadlineDidFire`・`completeOrdinaryDrainIfReady`・`applyResponseEffect`・`markRequestSent` | 1 つの関数にし、record の更新は `updateActivePostAuthRecord` / `transitionTransferRequest` を通す (今は一部が `activeRecord.wire` を直接書く) |
| E | tree cleanup ledger と tree lifecycle を 2 つ組で遷移させる呼び出し | `performTreeCleanup`・cleanup のタイマーの各所・応答の成功時・`prepareTreeCleanupIntent` | `SMBResourceRetirementLedger` に組の遷移 (begin / retire / success) を足す |
| F | `makeRequestIdentity` と "SMB request sequence exhausted" の guard | 10 か所 (`signedWireTransaction`・`validateNegotiateWireTransaction`・`signedLongPollWireTransaction`・`demuxedWireTransaction`・`readChunkReportingRequestedLength`・`writeChunk`・`prepareTreeCleanupIntent`・`stepWriteTransfer`・`admitReadTransferRequest` など)。header の decode・generation のガード・cancellation handler まで揃っているのは一部だけ (cancellation handler を持つのは `signedWireTransaction`・`validateNegotiateWireTransaction`・`longPollDemuxedWireTransaction` の 3 つ) | identity を作って尽きたら throw する手順を 1 つの関数にする |
| G | 関数の中の局所の写しと、2 つの関数の同じ式 | `reserveVariableCredit` と `reserveTransferCredit` の 3 回ずつの片付け・`runSenderLoop` の停止した転送の 3 回・`applyResponseEffect` の accepted final の保存 2 回 (ここまで関数の中)・`deferReadPayloadDecode` の式 (`completeOrdinaryDrainIfReady` と `markRequestSent` の 2 つの関数) | 関数の中のものは private helper に、2 つの関数の式は 1 つの関数にする |
| H | cleanup の hard grace が `Self.defaultWireDrainGrace` に固定され、init で渡す `wireDrainGrace` は普通の取り消しにしか効かない | `SMBCleanupDeadlines` の production の生成 2 か所 (`prepareTreeCleanupIntent`・`signedWireTransaction`。ほかにテスト用の `parkCleanupPendingForTesting`)・`SMBCleanupPreparation.swift` の引数を渡さないときの値 | cleanup の hard deadline の「最大 60 秒 (requestTimeout で短くなる)」は公開の契約として書かれている (`docs/api-stability.md` の cleanup の節・`SMBee.docc` の SessionsAndTrees と ErrorsAndCancellation)。`wireDrainGrace` に連動させるとこの契約が変わるので、連動させないならその理由をコードに書き、60 秒の値を 1 か所にする。分けた理由の記述は無い。`wireDrainGrace:` を渡すのはテストだけで、production の値は同じ 60 秒 |

## error-handling の監査で足したもの (288 の G3A-01)

- **I. 隔離中の tree の、admission を通った後の request の失敗を、元の error に関わらず `treeUnavailable` に置き換える**。`SMBSession.enqueuePostAuthRequest` の catch は、
  request の tree に `retirementLedger.treeLifecycle` の記録 (TREE_DISCONNECT の隔離・回収の途中) があると、取り消し (`CancellationError`)・wire の喪失
  (`SMBTransportError.connectionClosed` / `socketFailure`)・`timedOut` も `SMBError.treeUnavailable` にし、元の error はログにも出ない。条件に `messageId` が無いので、MID を取った後の request も入る。
  置き換えた後の error で C の caller state を分けるので、取り消しは `.cancelled` でなく `.localRefusal` になる (`== .cancelled` を読むのは `isAwaitingLocalRetirementAck` だけで、診断の値の違いに留まる)。
  065 の 2026-10-12 の追記が決めたのは「隔離した tree への新しい request は MID を取らずに treeUnavailable で断る」ことで、DocC の `ErrorsAndCancellation.md` と api-stability も
  `treeUnavailable` を「refused the request locally」と定義している。断った理由が隔離でない失敗まで置き換えるとは決めていない。
  - 届く経路: `prepareTreeCleanupIntent` は MID を持つ普通の request を待たずに隔離を始める (断るのは転送の record だけ)。公開の `SMBClientTreeSession.close()` か親の `SMBClientSession.close()` を、
    同じ tree の request が unstructured task で飛んでいる間に呼び、その間に接続が切れるか、その request が取り消されるか時間切れになると入る。`withTree` の終わりでは body が戻っているので、構造化された body の request は当たらない
  - 影響: wire の喪失が treeUnavailable になると watch の再接続・`withSession` の再試行の対象から外れる (065 の分類。ただし利用者がその tree を閉じている最中の話)。
    CLI の終了コードは、wire の喪失はどちらも 5 で変わらないが、取り消し (`CancellationError`、Ctrl-C でないもの) は 1 から 5 に変わる (`docs/smbcli-exit-codes.md`)
  - 直し方の注意: credit の待ちの catch (`reserveVariableCredit`・`reserveTransferCredit`) の `cancellationToken.isCancelled` は Task の取り消しではなく、tree の隔離 (`prepareTreeCleanupIntent`) か
    file の退役 (`beginFileCleanupIntent`) が token を取り消したことを指す。`SMB2CreditWindow.reserveUpTo` はその断りを `CancellationError` で投げ、catch が token の状態で `treeUnavailable` に戻している。
    だから「`CancellationError` はそのまま通す」と error の型で分けると、065 の隔離の断りの一部が `CancellationError` に変わる。分けるのは error の型ではなく、admission の断り (token の取り消し・`admissionRefusal`) と、
    admission を通った後の失敗 (Task の取り消し・transport の error) の別。file の退役が token を取り消すと tree が生きていても `treeUnavailable` になる形も、意図かを確かめて一緒に扱う
  - 再現: admission を通った後 (列に並んだ後か MID を取った後) に `close()` で隔離を始め、その後で task を取り消すか transport を落とす。credit の待ちの間に隔離を始める形では、
    隔離が待ちを正しく `treeUnavailable` で止めるので、問題は示せない

## 進捗

- [x] F: commit「refactor: request の identity を作って尽きたら投げる手順を 1 つの関数に寄せる (issue 293)」。`requireRequestIdentity(generation:)` と
  `requestSequenceExhausted` を足し、throw する 8 か所と転送の 2 か所がそれを使う。尽きたときに黙って返す 2 か所 (`makeRequestIdentity` を
  `?`/`return` で受ける) は残した。header の decode・generation のガード・cancellation handler の揃え方は G の残りと一緒に見る
- [x] H: commit「refactor: cleanup の hard grace を 1 つの定数にし、wireDrainGrace に連動させない理由を書く (issue 293)」。`SMBCleanupDeadlines.hardGrace` (60 秒) に寄せ、
  `hardGrace:` の引数と production の 3 か所の `Self.defaultWireDrainGrace` を消した。連動させない理由 (公開の「最大 60 秒」の約束) を定数の doc に書いた
- [x] G の一部 (`reserveVariableCredit` と `reserveTransferCredit` の片付け): commit「refactor: credit の待ちを捨てるときの片付けを 1 つの関数に寄せる (issue 293)」。
  3 行の写し 7 か所を `settleAbandonedCreditPreparation(for:)` に寄せた。**この片付けの barrier の解決 (`completeOperationBarrierIfWireWorkIsComplete` と
  `completeReadyOperationBarriers`) を helper から外しても unit は全部緑だった** (1385 件 失敗 0)。credit の待ちを途中で捨てた request の barrier を、どのテストも見ていない。
  回帰テストを足すかは未決 (lease の close がその request の barrier を待つ形で組むことになる)
  → 足した (2026-12-23)。`testTreeCloseDisconnectsBeforeItsDeadlineWhileAShareListingWaitsForCredit`。2 つの呼び出しのどちらを外しても、このテストだけが落ちる
- [x] G の一部 (`runSenderLoop`): commit「refactor: sender loop が MessageId を取る前に返す request の片付けを 1 つの関数に寄せる (issue 293)」。
  停止した転送の 3 回と、commit の前の失敗の catch の 1 回 (計 4 か所) を `returnSelectedRequestBeforeCommit(_:)` に寄せた
- [x] G の残り: 「refactor: accepted final の保存と deferReadPayloadDecode の式を 1 か所に寄せる (issue 293)」。
  `recordAcceptedFinal(_:asyncId:pendingCount:frame:status:sendPhase:at:)` と `finishAcceptedFinal(of:messageId:frame:status:)`。
  変異で red: 式を常に false にする (1 本)、送信中の早い final の停止を外す (5 本)
- [x] I: commit「fix: 隔離中の tree の request が admission の後に失敗したら、元の error のまま返す (issue 293 I)」と
  「fix: 隔離が credit の token を取り消した通常の request も treeUnavailable で断る (issue 293 I)」。`enqueuePostAuthRequest` の catch が名付け直すのは、
  既に `treeUnavailable` の error と、MessageId を取っておらず credit の token が取り消された request (`refusedByCreditCancellation`) だけ。
  1 本目だけでは、通常の credit の待ち (`reserveCredit`) が隔離の断りを `CancellationError` で返す窓 (token の取り消しから `cancelWaiters` まで) があった (opus の敵対的レビューの P1)。
  テストは送った CREATE の接続の喪失 (SMBTransportError のまま) と、grant を取って受け取る前に隔離した FLUSH (treeUnavailable) の 2 本。どちらも直す前に red。
  - 2 周目の敵対的レビュー (opus): P1・P2 なし。記録だけの P3: 呼び出し元の取り消しで credit の待ちが `CancellationError` を投げ、session へ戻る hop の間に隔離が走ると、
    隔離が token を取り消すので treeUnavailable になる。2390e09 より前と同じ挙動で、原因はどちらも本当なので直さない。上の層が `CancellationError` を時間切れに読み替える形が出たら再評価する。
  - 未確認の前提: catch の時点で `retirementLedger.treeLifecycle[tree]` が残っていること (TREE_DISCONNECT の回収が request の退役の barrier を待つかは辿っていない)。
- [x] A・E: commit「refactor: FileId の未解決の CLOSE の問い合わせと tree の台帳の組の遷移を 1 か所に寄せる (issue 293 A・E)」。
  - A: 台帳の問い合わせを `hasUnresolvedClose(_:)`、断りの error を `SMBSession.fileIdUnresolvedAfterClose` に寄せた (admission の 2 か所・`beginCleanupAttempt`・`beginFileCleanupIntent`)。
    `validateFileIdAdmission` の bytes を受ける overload を消し、唯一の呼び出し元 `demuxedWireTransaction` が key を作ってから key の overload を呼ぶ。
    内部の不変条件の文 ("cleanup CLOSE has no Tree identity" ほか) は、どちらが先に出るかの順が変わりうるが、どのテストも見ておらず利用者には届かない。
    変異で red を確認: `hasUnresolvedClose` を常に false (6 件 red)。
    tree の側の同じ問い合わせは、`hasBegunCleanup(of:)` と `admitsTreeDisconnect(of:owner:)` にした (2026-12-24、0334)。
  - E: `SMBResourceRetirementLedger` に `beginTreeCleanup`・`retireTreeCleanupUnsentForDeadline`・`resolveTreeCleanup` を足し、組の 8 か所 (begin 1・期限で退役 5・最後の応答 2) が使う。遷移の順は前と同じ。
    組でない 3 か所 (`forgetRetired`・`beginDrain`・`registered` の後の lifecycle だけの `retireUnknown`。台帳の側は `applyCleanupDeadlineEvent` が動かす) は残した。
  - **見えていない遷移 (変異が緑)**: `retireTreeCleanupUnsentForDeadline` から lifecycle の `.retireUnknown` を外しても unit は全部緑 (1398 件 失敗 0)。
    `quarantined` と `retiredUnknown` を見分ける読み手は、同じ持ち主の cleanup の request の admission (`validateTreeAdmission`) と診断のスナップショットだけで、期限の後に持ち主は送らない。
    寄せる前から 5 か所とも見えていなかった。テストを足すなら診断のスナップショット (`treeLifecycle` の状態) を期限の後に読む形になる。
    → 足した (2026-12-23)。`testATreeCleanupGivenUpAtItsDeadlineStaysUnresolvedAndEndsTheQuarantine` が、この関数を直接呼び、後片付けの記録と lifecycle の両方を確かめる。
    5 か所の呼び出し元がこの関数を呼ぶことは、確かめていない。診断のスナップショットは `treeLifecycle` を読まない (書いた時点の木でも同じ)
- [x] D: commit「refactor: 取り消した要求の応答を待つタイマーを、要求の記録だけに持たせる (issue 121・293)」(2026-12-24)。5 つの関数は、理由だけを渡して `beginWireDrainTerminalization(cause:)` を呼ぶ。
  record の `wire` を書く文は要らなくなった。接続を終わらせる処理が、同じ turn のうちに、転送以外の全部の record に書く。検査と反証の記録は 121 の「S1 の記録」
- [x] B: commit「refactor: 後片付けの期限を待つタイマーを、要求の番号で引く辞書 1 つにまとめる (issue 121・293)」(2026-12-24)。tree のタイマーは intent を作るときに 1 度だけ起こすので、選ぶ規則が要らなくなった。検査と反証の記録は 121 の「S2 の記録」
- [x] C: commit「refactor: error から要求の記録の値を決める規則を、1 か所に書く (issue 293)」(2026-12-24)。送る前の失敗かどうかで、初期化 2 つに分けた。記録の値だけが変わる要求は、その commit の message に書いた。検査と反証の記録は 121 の「S5 の記録」

## 288 の中で直したもの

- 所有フラグ 4 つの判定と、send の状態から tree の仕事を持ち続けるかの判定を、record の計算プロパティ `ownsSendWork` / `holdsTreeWork` に寄せた (commit「refactor: 入口と SMBSession に写した規則を 1 か所に寄せる (issue 288)」)
- CLOSE の cleanup ledger を始める 4 段 (未解決なら拒む・上限・`.beginAttempt`・`beginFileCleanupIntent`) は `beginCleanupAttempt` に寄せた (同じ commit)
- `treeUnavailable` の operation の名前 ("CREATE" と "CREATE response"、転送の "READ transfer response") を `treeOperationName` / `admissionOperationName` に寄せた (commit「fix: treeUnavailable の operation を拒んだ位置によらず同じ名前にする (issue 288)」)

## 関連

- 121: 候補 3 `SMBWireRequestTable`・transfer の engine。同じ監査の「タイマーの状態の持ち主が 2〜3 ある」と「read / write の transfer engine の 19 組の写し」はそちらに書き足した。写しの方は 0326 の候補 7 で解消した (2026-12-23)
- 153 (waiting): treeId から tree の identity を引き直す件。今の木で引き直しているのは `validateTransferFileAdmission` で、`validateFileIdAdmission` は identity を引数で受ける (153 が `cleanupFileId` を消したと記録している)。A で bytes を受ける overload は消した (2026-12-18)
