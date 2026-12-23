# 0337 (refactor): 転送の要求の所有権の遷移を `SMBSessionTransfer` へ移す (0326 の候補 8)

起票日: 2026-12-23

> 順番: 候補 4 ([0333](0333-refactor-extract-response-validator.md)) の次。先に要るのは、[121](121-refactor-smbsession-state-collaborators.md) の候補 3 の S5。[0326](0326-refactor-extract-domains-from-large-types.md) の「子 issue」に、全体の順を書いた。

## 概要

転送の要求の所有を変える関数 (`transitionTransferRequest` と補助 5 つ。起票時の `4c9b3dd` で 589 行、候補 7 の後の `9182333` で 581 行) を、`SMBSession` から転送の型 `SMBSessionTransfer` ([0336](done/0336-refactor-share-transfer-state-between-read-and-write.md)) へ移す。
親は [0326](0326-refactor-extract-domains-from-large-types.md)。型の大きさの計測・候補を選んだ理由・共通の進め方と受け入れ条件は、親に書いてある。

- READ / WRITE の経路: chunk ごとに 16 回
- 危険: 高

## 決めること

S5 の後のコードを読んで決める。

- どこまで、どの型へ移すか。上の「全部を `SMBSessionTransfer` へ移す」は、起票時の案。121 の候補 3 の設計は、全部は出せないと見ている
  - record だけを書く 4 つの event (`.wireStatusPending`・`.wireFinalAccepted`・`.callerTerminal`・`.precommitRejected`) は、要求の表 (121 の S5 で作る `SMBWireRequestTable`) へ移せる
  - 残りの 31 個は、owner か window にも触る。そのうち `.retireUnsent` と `.admissionRefusal` は `retireUnsentTransferRequestInTransition` を呼ぶ。この関数は、送信待ちの列 (`queuedPostAuthRequests`) から要求を外し、返金を `transferRetirementRefundWorklist` に積む。後片付けの記録 (`retirementLedger`) に触る event は無い
  - どちらの形でも、遷移の入口は `transitionTransferRequest` の 1 つのまま保つ。表へ移すのは record を書く中身だけで、呼ぶのは遷移の中からに限る (理由は次の節の「決まっていること」)
- S7 の前に行うか、後に行うか。設計は、4 つの event を S5 の後に移し、残りを S7 の後に見直すとしている

## 121 の候補 3 が先に要る理由

`transitionTransferRequest` と補助 5 つは、要求の record・owner (`SMBTransferRequestOwner`)・window (`SMBTransferWindow`) を組で書き換える。全部が同期で、await が無い。
owner の property を書くのは、このうち 4 つの関数だけ。この規則はソースの字面を読むテスト (`testSourceShapeTransferOwnershipWritesStayInsideCanonicalTransition`) で確かめている。
型へ移せば、owner の側はコンパイラが守れる。record の側は守れない。遷移が書く record の property 13 個のうち 12 個を、遷移の外の関数も書いているため。record の持ち主を変えるのは 121 の候補 3。

- 決まっていること: 106 の設計 (2026-10-12 にユーザーが承認) は、所有の変更を `transitionTransferRequest` に集めると決めている。型へ移しても、遷移の入口は 1 つのまま保つ
- 遷移の途中で呼ぶ actor の処理: 待ち手を起こす (`signalTransferWindowOwnerChange`)・送信待ちの列から外す・返金を積む・record の回収を試みる (`reclaimActivePostAuthRequestRecordIfEligible`)。型へ移すなら、遷移の後へ回せるかを確かめる。読んだ範囲では、この結果を後の行が読む所は無い (動かしては確かめていない)
- 遷移が読む actor の値: 断りの遷移 (`.admissionRefusal`・`.admissionRefusalPreparation`) は `cleanupTimeout` を読む。テスト用の hook は遷移の途中の状態を 18 か所で写す
- 遷移の後へ回せないもの: 始めの遷移 (`.beginPreparing`) は `sessionId` と `security` を読み、record を `activePostAuthRequestRecords` に登録する。終端の遷移 (`.terminalJoin`) は `normalizeActiveRequestRecordAtTerminalJoin` を呼び、`wireFailure` を読んで `treeCreditPreparations` から消す。この正規化の結果を、直後の `closeTransferRetirementReceiptIfReady` が読むので、遷移の後へは回せない。正規化の関数は、transport を閉じる処理からも転送でない要求に対して呼ばれる
- 性能: 106 の計測 (2026-10-14) では、READ の 1 chunk がこの遷移を 16 回通る。その後の変更の後は数え直していない。この関数を入れた commit (`2d3923c`) で、read の throughput は 8.5% 下がり、user CPU は 12.0% 増えた。106 は原因を、遷移ごとの排他アクセスの検査・ARC・enum の payload と読んでいる
- 未計測: 結果を戻り値で返す形は、この費用を増やしうる。遷移ごとのメソッドに分ければ enum の payload の分は減る可能性があるが、入口を 1 つにする 106 の決定を変えることになる

## 同じ commit で直す検査

関数を移すと、落ちるか、何も見ないまま通るようになる検査がある。扱い方は [0326](0326-refactor-extract-domains-from-large-types.md) の「進め方」に書いた。

| 検査 | 読んでいるもの |
|---|---|
| `testSourceShapeTransferOwnershipWritesStayInsideCanonicalTransition`・`testSourceShapeTransferNoTicketCloseUsesCanonicalSynchronousTransition`・`testSourceShapeTreeAdapterAndUnsentReceiptShareTheCanonicalTransition`・`SMBTransferM4Tests.testNoTicketCloseDoesNotCreateReceiptOrStartRetirementPump`・`testActiveRecordRemovalUsesReclaimerAndTerminalJoinNormalization`・`testSourceShapeOnlyJoiningTerminalizersEndTheSessionWithoutJoin` | 遷移の関数と、終端の正規化の関数の名前と本文 |

## 受け入れ条件

[0326](0326-refactor-extract-domains-from-large-types.md) の「受け入れ条件」にある共通の 3 つと、次の条件を当てる。

- [ ] owner の書き込みも移すと決めたときは、owner の property を、製品のコードではファイルの外から書けない。`SMBTransferWindowTests.testTransferRetirementReceiptWaitsForSlotReleaseOwnersAndTheReleasedSlot` は property を直接書いて組み合わせを作るので、作り方だけを直す
- [ ] 着手の前に、許す性能の低下の幅をここに数字で書き、着手前の master と比べて収まっている。CI の gate (throughput −15%・user CPU +25%) は広く、`2d3923c` の低下も通したので、この判定には使わない

## この後に続けられるもの

転送の step (`stepWriteTransfer`・`commitWriteTransferRequest`・`admitReadTransferRequest`・`stepReadTransfer`) は、状態の更新と await が交互に並ぶ。
この候補と S7 の後なら、step を「同期の決定」と「await する処理」に分けられる。行うのは、転送に機能を足すとき (121 の「transfer の engine を collaborator にできるか」)。

## 関連

- [121](121-refactor-smbsession-state-collaborators.md): 候補 3 の本体が、record の持ち主を変える
- [106](done/106-feat-unsent-request-retirement-primitive.md): 転送の遷移の性能の記録
