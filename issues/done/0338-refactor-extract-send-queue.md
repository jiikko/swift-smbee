# 0338 (refactor): 送信待ちの列を型に出す (0326 の候補 9)

起票日: 2026-12-23

> 順番: 先に要った [121](../pending/121-refactor-smbsession-state-collaborators.md) の候補 3 の S7 は済んだ (2026-12-24)。[0326](0326-refactor-extract-domains-from-large-types.md) の「子 issue」に、全体の順を書いた。

## 概要

送信待ちの列を、`SMBSession` から `SMBSendQueue` に出した (2026-12-24)。
出したのは列だけ。列から取り出して送る処理 (`runSenderLoop`) は、途中に await があるので actor に残した。
親は [0326](0326-refactor-extract-domains-from-large-types.md)。型の大きさの計測・候補を選んだ理由・共通の進め方と受け入れ条件は、親に書いてある。

- READ / WRITE の経路: 要求ごと
- 危険: 中

## 121 の候補 3 が先に要った理由

送信の経路が 2 本あった (`usesSenderLoop` の分岐)。列の要素は要求の記録を指す。tree の後片付けは、列から外した要求を失敗させる。転送の要求では、その処理が同じ列の、その転送のほかの要求も外す。

## 設計 (2026-12-24)

### 前の形

列は 2 つある。要求の列と、SMB CANCEL の列。`SMBSession` の 9 つの関数が配列を直接書き換える。

| 操作 | 場所 |
|---|---|
| 入れる | `enqueueRequest` (0341 の後は `admitToQueue`)・`cancelRequest` |
| 取り出す | `runSenderLoop` (CANCEL を先に取る) |
| 要求を途中から外す | `cancelRequest`・`cleanupSoftDeadlineDidFire`・`retireUnsentTransferRequestInTransition`・`prepareTreeCleanupIntent` |
| CANCEL を途中から外す | `applyResponseEffect`・`removePendingResponse` |
| 空にする | `failAllPendingResponses` |

要求の記録 (`SMBWireRequest`) も、列にいることを欄に持つ。要求は `queuedRequestOwned`、CANCEL は `unselectedControlOwned`。送っている CANCEL は `selectedCancelOwned`。
列を触る関数は欄も自分で書く。

### 読んで分かったこと

- `queuedRequestOwned` は要らない。真になるのは `send` が `.notStarted` の間だけで、読む 5 か所は `.notStarted` だけで同じ答えになる。転送の要求では一度も真にならない
- CANCEL の 2 つの欄は同時に真にならない。CANCEL を積むのは、要求 1 つにつき 1 回だけ
- `removePendingResponse` が CANCEL を外す行は何も外さない。最終応答を受けた要求の CANCEL は `applyResponseEffect` が先に外す。応答の期限が来る要求には CANCEL が無い。取り消すと期限のタイマーを止め、送り終えても付けない
- `cancelRequest` の「CANCEL をまだ積んでいない」という条件は、いつも真。2 度目の取り消しは呼び出し元の状態を見て先に断る
- `sendQueuedControl` は、送った後に要求を表から引き直す。CANCEL を送っている間は記録が表に残るので、引き直しは要らない
- 転送の要求は、列に入れる所で断られない。credit を取った後に session・tree・窓を確かめ、そこから列へ入れるまでに待ちが無い。転送の driver が session の executor の上で動くことに頼っている。転送のための分岐と、`sendTransferRequest` の catch が残っている
- credit の余りも出ない。`stepReadTransfer` と `stepWriteTransfer` は、取れた credit から要求の長さを決める。長さに要る credit は、取った credit と同じになる
- loop を抜けた後の列に、要求は残らない (起票時の未確認への答え)。loop が抜けるのは、列が空のときか、session が終わったとき。session の終わりは 2 つの列を空にし、その後に入る要求は断る

### commit の分け方

どれも、送る bytes とエラーを変えない。3 本とも単独で build とテストを通す。

1. 記録の欄を減らす
   - `queuedRequestOwned` を消す
   - CANCEL の 2 つの欄を、1 つの enum (`idle`・`queued`・`sending`) にする。書くのは記録のメソッドだけにする
   - `SMBQueuedControlSend` を消し、CANCEL の列に記録をそのまま積む
   - 上の「何も外さない行」・「いつも真の条件」・「引き直し」を消す
2. 転送の要求の入口を分ける
   - `enqueueRequest` は転送でない要求だけのものにする。転送のための分岐と、`nil` を返す形が無くなる
   - 転送の要求は同期の関数で列へ入れる。`sendTransferRequest` の catch が無くなる
   - 転送では `SMBPreReservedCredit` を作らない。使うのは `readChunk` と `writeChunk` だけになる。`SMBTransferCreditPreparation` は消す
3. 列を `SMBSendQueue` に出す
   - 要求の列と CANCEL の列を持つ struct。actor が 1 つ持つ

`SMBSendQueue` が守る規則:

- CANCEL は待っている要求より先に出る。要求は入れた順に出る
- CANCEL が列にあることと、記録の状態が食い違わない
- tree の後片付けはその tree の要求を全部外す。後片付け自身の TREE_DISCONNECT は残す

送る処理・loop の task・credit の返金・呼び出し元への返事は、actor に残す。

### 2 で外す確認が隠していたもの

`enqueueRequest` は、列へ入れる直前に session と tree をもう 1 度確かめる。転送では、この確認で断ることは無い。
credit を取った後に誰かが await を足すと、断ることがありうる。そのときに確認が無いと何が起きるか。

| await の場所 | その間に起きること | 確認が無いとき |
|---|---|---|
| `.commit` の前 | session が終わる・tree の後片付けが始まる | どちらも窓を止める。止まった窓は `.commit` を断る |
| `.commit` の後 | session が終わる | 要求は引き取られ、転送には失敗が届いている。引き取られた要求を列に入れることになり、debug build では `SMBSendQueue.append` の assert に当たる。release build では、loop が session の終わりを見て送らずに抜ける。packet は列に残り、送信の失敗が列を空にするか、session が解放されるときに消える |
| `.commit` の後 | tree の後片付けが始まる | 要求は引き取られ、credit も返っている。debug build では同じ assert に当たる。release build では、loop が要求の状態を見て飛ばす |

どの場合も、要求は送られず、転送は終わる。`sendTransferRequest` のコメントに、確認と列の間に待ちを入れないことを書いた。

### 採らなかった案

- loop ごと型に出す: 送る処理は署名・暗号・MessageId・要求の表・転送の窓に触る。出すと、その全部を渡すことになる
- 列を持たず、要求の表から次に送るものを探す: 送るたびに表を調べる。表には応答待ちの要求も入っている
- 列だけを出し、1 と 2 をしない: 型の外から記録の欄を書く形が残る。転送とそれ以外の分岐も `enqueueRequest` に残る
- 取り出す関数を 1 つにし、CANCEL か要求かを enum で返す: 64 KiB の READ 1 回の命令が 0.3% 増えた。`takeCancel` と `takeRequest` の 2 つにした

### 検査

関数を移すと、落ちるか、何も見ないまま通るようになる検査がある。扱い方は [0326](0326-refactor-extract-domains-from-large-types.md) の「進め方」に書いた。

| 検査 | 読んでいるもの | 直し方 |
|---|---|---|
| `testSourceShapeTreeAdapterAndUnsentReceiptShareTheCanonicalTransition` | `retireUnsentTransferRequestInTransition` が `queuedRequests` から外す式 | 列の型のメソッドの名前にする |
| `testSourceShapeSenderHotPathHasNoNestedTasksOrGlobalExecutorHops` | `enqueueRequest`・`runSenderLoop`・`sendQueuedControl` の本文 | 分けた関数と、列の型を足す |

転送の 1 回ごとに通るので、commit ごとに命令の数を数える。前の commit より 64 KiB あたり +0.1% を超えたら直す。

## 受け入れ条件

[0326](0326-refactor-extract-domains-from-large-types.md) の「受け入れ条件」にある共通の 3 つに、次を足す。

- [x] 2 つの列と CANCEL の状態を、`SMBSendQueue` と `SMBWireRequest` の外から書けない
- [x] `enqueueRequest` に、転送かどうかの分岐が無い
- [x] 命令の数が前の commit より +0.1% を超えない (どの commit も。Linux と macOS)

## 記録 (2026-12-24)

| commit | 中身 | 製品の動き |
|---|---|---|
| 0338-0 | 転送の要求が credit の窓を広げるように求めることを見るテストを足す | |
| credit のテスト | 送らずに終わった要求が、credit をちょうど 1 回返すことを見るテスト 2 本を足す | |
| 0338-1 | 記録の送信についての 4 つの欄を、CANCEL の状態 1 つにする | 同じ |
| 0338-2 | 転送の要求は、同期の `sendTransferRequest` で列へ入れる | 同じ |
| 0338-3 | 2 つの列を `SMBSendQueue` に出す | 同じ |

- 0338-1 では `originalSendOwned` も消した。`send` が `.committed` であることと同じだった
- `SMBSendQueue` は `SMBWireRequest.swift` に置いた。CANCEL の状態を書く関数を、記録と列の外から呼べなくするため。CANCEL を送り終えたことは、session が列の `endCancel(of:)` で伝える
- 列へ入れる関数は packet を引き取る (`consuming`)。前は呼び出し元も持っていたので、CreditRequest を書き込むときに packet の全体が写されていた
- 列に入れられるのは、呼び出し元が答えを待っていて、まだ送っていない要求だけ。`append` の assert で確かめる
- 共有を閉じる処理は、列の要求がまだ送られていないかを見なくなった。終わった要求は列に無いため。取り消した要求が残らないことは、足した credit のテストが見る
- 列から取り出してから MessageId を付けるまでに、待ちを入れない ([121](../pending/121-refactor-smbsession-state-collaborators.md) の S7 の記録)。`takeRequest` が要求を列から外すので、その間に session が終わると、呼び出し元へ誰も答えない
- `SMBSession` は 8,853 行から 8,720 行になった (0326 の起票時は 11,818 行)

### 変えたテスト

共通の受け入れ条件の「既存のテストが変更なしで通る」から外れるもの。見ることは、どれも変わらない。初めの 5 本は `SMBWireRequestTableTests` にあり、消した欄を直接読み書きしていた。

| テスト | 変えた所 |
|---|---|
| `testARequestIsBeingSentFromItsMessageIdUntilItsSendEnds` | 列にいる・送っている、の欄の代わりに `send` を読む |
| `testARequestThatNeverLeftTheQueueWasNotSubmitted` (前は `…OwnsNoSend`) | 同じ |
| `testTheEndOfTheSessionKeepsTheAnswerOfACallerAndTheSendThatIsStillGoingOn` | CANCEL の 2 つの欄の代わりに、列を通して状態を作る |
| `testTheTerminalJoinSettlesTheWireWorkOfARequest` | 同じ |
| `testWhatIsLeftOfARequestKeepsItsRecordAndItsTree` | 同じ |
| `SMBUnsentRequestActivationTests` で、列にある CANCEL の数を読む所 | テスト用の名前を `queuedControls` から `queuedCancels` に替える |
| 「検査」の節に書いた source-shape の 2 本 | 読む関数と型 |

### 検査

| 検査 | 結果 |
|---|---|
| Linux の全部のテスト (container、commit ごと) | どれも成功。先端は 1,654 本 (skip 66)。足した credit のテストのうち転送の 1 本は、50 回くり返して 50 回とも通った |
| container Samba の E2E (S4 と同じ 2 つ) | 2 本とも通った。macOS で build した `smbcli` でも、同じ 2 つの設定の Samba に対する smoke と転送が通った |
| macOS・`unused_declaration` | lint・規則の自己テスト・debug と release の build が通った。`unused_declaration` は 0 件 |
| 命令の数 (1 つ前の commit との差、READ / WRITE)、0338-1 | Linux −0.29% / −0.26%、macOS −0.41% / −0.12% |
| 同じ、0338-2 | Linux −0.99% / −2.57%、macOS −2.38% / −4.68% |
| 同じ、0338-3 | Linux +0.05% / +0.03%、macOS −0.04% / −0.04%。macOS の値は、反証の指摘を直す前の形で測った。直した所は CANCEL の経路で、転送は通らない |
| 命令の数 (前の push との差、READ / WRITE) | Linux −1.25% / −2.78% |
| CI の 20 組 (前の push との差、READ / WRITE) | 速さ +0.35% / +1.68%、user CPU −0.62% / −2.16%、system CPU −0.23% / −0.42%、メモリ +0.01%。どれも、同じコードの幅の中。run 51538466072 |

わざと 29 通りに壊してテストを回すと、25 通りでテストが落ちた。落ちなかった 4 通りは次のとおり。

- 共有を閉じる処理が止めた要求を、列に残す (1 通り): ふつうは結果が変わらない。送信の loop は、呼び出し元が待っていない要求を捨てる。
  ただ、止めた直後に同じ要求の取り消しが届くと、`cancelRequest` が列で見つけて credit をもう 1 度返す。`removeRequests(of:)` が列から外すことは、型のテストが見ている
- 転送の状態が要求を断ったときに credit を返さない (READ と WRITE で 2 通り): 起きない。直前の確認との間に待ちが無い
- READ が credit を取る間に、先の chunk を渡せるようになったとき、credit を返さない (1 通り): 起こすテストを書けなかった。送信より先に届いた応答は、送信が戻るまで転送へ渡らないので、ふつうは起きない。
  起きるのは、`runSenderLoop` が送り終えた後に `completeReadyOperationBarriers` で待ち、その間に READ の driver が decode を済ませたときだけと読んでいる。0338 より前からある確認で、残した

始めは、送らずに終わる要求の返金を見るテストが 2 か所で足りなかった。

- 転送が credit を取った後に止まるときは、READ の 1 か所しか見ていなかった。テストを足し、ふつうに起きる 5 か所を全部見るようにした
- 列で待つ要求を取り消してから共有を閉じるときは、見ていなかった。取り消した要求を列に残すと、credit を 2 回返す。前は、列にいることを要求の記録の状態でも確かめていたので、残っても 1 回だった。テストを足した

設計の反証は、opus のサブエージェント 1 体に頼んだ。P1 は 0 件、P2 は 2 件、P3 は 13 件。

- P2: 書き換えるテスト 5 本を例外として書いていなかった (上の表)。転送の要求の CreditRequest を見る unit のテストが無かった (0338-0)
- P3 のうち 1 つは、直し方を変えた。引き取られた転送の要求が列に入ると credit を 2 回返す、という場面。今は起きないので、条件は足さず、assert で固定した。
  再提起に要るもの: 引き取られた要求が列に入る順
- 残りの 12 件は採った。設計の文の誤りと、消した条件の理由の書き漏らしが多い

実装の反証も opus のサブエージェント 1 体に頼んだ。P1 は 0 件、P2 は 2 件、P3 は 8 件。

- P2: CANCEL の状態を、列の型の外の `SMBSession` が 1 か所で書いていた。送り終えたことを受ける `SMBSendQueue.endCancel(of:)` を足し、記録のメソッドは同じファイルからしか呼べなくした
- P2: 列に要求が残っても結果は変わらない、という説明が誤っていた。credit を 2 回返す順がある (上の一覧)
- P3 のうち 1 つは、直さず説明を足した。credit のテストは、READ を 2 つ目の確認で止める場合を、時計を見た回数で選ぶ。1 つ目の確認の前で時計を見る回数が増えると、2 つ目の返金を見なくなる。
  どの確認で止まったかは外から見分けられない。再提起に要るもの: 見分ける方法
- 残りの 7 件は採った。コメント・commit message・この issue の文の誤りと、SwiftLint の規則の説明に書いていない見落とし 3 つ。その 1 つは、同じ行の手前に文字列かコメントがある呼び出しで、試すと掛からなかった

次の 2 つは反証でも起こせなかった。同じ指摘が出たら、起きる順を示してもらう。

- 転送の状態が断ったときの返金 (READ と WRITE): 窓が止まっていないのに `SMBTransferWindow.commit` が断るのは、長さ・slot・offset が合わないときだけ。長さは 1 以上になり (`negotiatedChunkSize`)、offset の桁あふれは先に断る (READ は `beginReadTransfer`、WRITE は `smbWriteTransfer`)
- READ が credit を取る間に先の chunk を渡せるようになったときの返金: 起きうるのは、同じ session の別の共有を閉じている間だけ

直した差分だけを、別のサブエージェントにもう 1 度反証させた。P1 と P2 は 0 件、P3 は 2 件で、どちらもこの issue の文の誤り。足したテストが、共有を閉じる処理の走ったことを確かめていない点も直した。
