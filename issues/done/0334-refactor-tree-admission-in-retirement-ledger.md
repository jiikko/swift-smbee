# 0334 (refactor): tree が要求を受けるかの判定を `SMBResourceRetirementLedger` へ移す (0326 の候補 5)

起票日: 2026-12-23

## 概要

後片付けを始めた tree に新しい要求を出さないための判定を、その状態を持つ型のメソッドにした (2026-12-24)。
親は [0326](../0326-refactor-extract-domains-from-large-types.md)。型の大きさの計測・候補を選んだ理由・共通の進め方と受け入れ条件は、親に書いてある。

## 案

「いまの形」は、変える前のコードを指す。

いまの形: 「この tree に新しい要求を出してよいか」を、`validateTreeAdmission` が `retirementLedger.treeLifecycle` の中身を直接読んで決める。
FileId の側は 293 の A で `SMBResourceRetirementLedger.hasUnresolvedClose` に移してある。

出すと、隔離した tree の規則も、その状態を持つ型の中で読める。

- 出すもの: tree の identity と、後片付けの持ち主を受けて、出してよいかを答える ledger のメソッド。書き換えを伴わない
- actor に残すもの: TreeId から identity を引くこと (`connectedTreeIdentity` は、テスト用の設定のときだけ ledger に登録する)、packet の中の FileId の位置、error の組み立て、断った後の処理
- 保つこと: tree を名指ししない command は、TreeId から identity を引く前に通す。転送の FileId が 16 byte かどうかの検査は、tree の検査より先
- 危険: 低。要求ごとに走る

## 同じ commit で直す検査

関数を移すと、落ちるか、何も見ないまま通るようになる検査がある。扱い方は [0326](../0326-refactor-extract-domains-from-large-types.md) の「進め方」に書いた。

| 検査 | 読んでいるもの |
|---|---|
| `testSourceShapeCleanupLedgerIsMutatedOnlyThroughTransitionFunction`・`testSourceShapeTreeCleanupStatesStayInsideOwnerTransitions` | ledger への書き込み。判定が読むだけなら変更は要らない見込み |

## 受け入れ条件

[0326](../0326-refactor-extract-domains-from-large-types.md) の「受け入れ条件」にある共通の 3 つと、次の条件を当てる。

- [x] `SMBSession` が `retirementLedger.treeLifecycle` の中身を、受け入れの判定のために直接読まない

## 実装の記録 (2026-12-23)

後片付けを始めた tree は、その tree 自身の TREE_DISCONNECT のほかは要求を受けない。この判定を `SMBResourceRetirementLedger` のメソッド 2 つにした。

- `hasBegunCleanup(of:)`: tree の後片付けを始めたか。新しい要求・credit の予約・操作の開始・2 回目の後片付けを断る所と、断りの error に要求の名前を付け直す所が使う
- `admitsTreeDisconnect(of:owner:)`: 後片付けの TREE_DISCONNECT を送ってよいか

起票時の「いまの形」は、`validateTreeAdmission` だけを挙げていた。実際は 6 つの関数の 10 か所が `treeLifecycle` を読んでいたので、全部をこの 2 つに替えた。
`treeLifecycle` は private にした。`SMBSession` から読むと build が落ちる。error の選び方・判定の順・断った後の処理は変えていない。

行う時期は「tree を閉じる間の要求の断り方を次に変えるとき」としていた。着手の条件が無く危険も低いので、候補 10 の後に続けて行った。

### わざと壊して確かめた結果

2 つのメソッドを 5 通り、期限切れの遷移 (`retireTreeCleanupUnsentForDeadline`) を 1 通り、呼ぶ側の 10 か所を 1 つずつ壊し、そのたびに全部のテストを回した。

- メソッドと遷移の 6 通りは、どれもテストが落ちた。TREE_DISCONNECT を送れる要求を広げた 2 通りで落ちるのは、足した `testOnlyTheRequestThatQuarantinedATreeMayDisconnectItAndOnlyUntilTheServerAnswers` だけ
- 呼ぶ側の 10 か所のうち、前からあるテストが落ちたのは 2 か所だった
  - `validateTreeAdmission` の、新しい要求を断る所
  - `enqueuePostAuthRequest` の catch の、error に要求の名前を付け直す所。credit を待つ間に tree が閉じられた要求の error が、別の名前か `CancellationError` になる。
    `testTreeQuarantineCancelsOnlyItsProductionCreditWaiter`・`testOrdinaryRequestWhoseGrantTreeQuarantineCancelsBeforeAcceptanceIsRefusedAsTreeUnavailable`
- 外すと結果が変わる 2 か所には、テストを足した。足した後は落ちる
  - `acquireOperationLease`: tree を閉じ始めたのと同時に始めた操作の error に、頼んだ操作の名前が入る。断らないと、その操作が最初に送る command の名前になる。
    `testAnOperationOnATreeInCleanupIsRefusedUnderTheNameTheCallerAskedFor`
  - `prepareTreeCleanupIntent`: サーバに断られた TREE_DISCONNECT を、もう一度は送らない。`SMBClientTreeSession` は閉じた結果を覚えていて頼み直さないので、今の製品からここへは来ない。
    `testATreeWhoseDisconnectTheServerRefusedIsNotDisconnectedAgain`

残る 6 か所は、外してもテストが落ちない。どれも前からあった断りで、理由はコードを読んで確かめた。

- `validateTreeAdmission` の `admitsTreeDisconnect`: 同じ tree の 2 つ目の TREE_DISCONNECT は、`prepareTreeCleanupIntent` が先に断る。
  credit か送信の順番を待つ間に期限が切れた TREE_DISCONNECT は、送る前に期限を見る所が断る
- `reserveVariableCredit` と `reserveTransferCredit` の、credit の待ちが失敗した所: 後片付けを始めると、その tree の待ちを取り消す。手前の `isCancelled` が先に真になる。
  error の種類が変わるのは、短い間に別の理由で失敗したときだけ。待つ予約では、後片付けを始めてから待ちを取り消すまでの間。待たない予約 (`waitIfUnavailable` が false) では、頼んでから返るまでの間
- `reserveVariableCredit` の、待ちが成功した所: 外しても、次の `enqueuePostAuthRequest` が同じ error で断り、credit も返す
- `reserveVariableCredit` の、待たずに credit を取った所: 直前の `validateTreeAdmission` からここまでに待ちが無い
- `reserveTransferCredit` の、待ちが成功した所: 転送の `admissionRefusal` は、後片付けを始めるのと同じ turn で入る。直前の行がそれを見て断る

### 検査

- unit: Linux の container で 1,568 本が通った (skip 66)。テストを変える前に製品のコードだけを変えて回した 1,565 本では、1 本だけ落ちた。[013](../013-linux-ci-intermittent-hang.md) の時々落ちるテストで、原因は別の commit で直した
- E2E: container Samba の `smb302-encrypted-required` と `smb311-signing-required` が通った
- macOS: `make lint`・lint の規則の自己テスト・debug と release の build が通った。`unused_declaration` は Linux の container で 0 件
- 命令の数 (64 KiB あたり): 揺れより大きい差は無い。Linux は 1 つ前の commit と比べて READ +0.009%・WRITE +0.004%。
  macOS は 2 回 build して 30 回ずつ交互に測り、中央値の差は READ −0.07% と −0.01%、WRITE −0.09% と −0.07%。初めの 5 回ずつの計測で WRITE に出ていた +0.2% ほどの差は、揺れだった

CI: [Test](https://github.com/jiikko/swift-smbee/actions/runs/51366686001)・[E2E](https://github.com/jiikko/swift-smbee/actions/runs/51366686695)・[Performance](https://github.com/jiikko/swift-smbee/actions/runs/51366686738) の全部の job が通った。macOS の 3 つの job も、どれも 1,560 本を回して失敗 0。

Performance は、前の master (`9182333`) と 20 組ずつ比べた。4 つの差はどれも、コードが同じ run でも出る幅の中。
差は組ごとの比の平均で、かっこの中は 95% 信頼区間と、Holm で補正した p。

| 測ったもの | 前の中央値 | 今の中央値 | 差 | コードが同じ 16 本の幅 |
|---|---|---|---|---|
| 読み取りの速さ | 579.5 MiB/s | 583.5 MiB/s | +0.89% (−0.55〜+2.52、p=1) | ±3.45% |
| 読み取りの user CPU | 482.2 ms | 478.8 ms | −1.15% (−2.70〜+0.31、p=1) | ±3.74% |
| 書き込みの速さ | 336.3 MiB/s | 336.0 MiB/s | −0.70% (−2.01〜+0.60、p=1) | ±2.43% |
| 書き込みの user CPU | 215.1 ms | 216.2 ms | +0.76% (−1.04〜+2.58、p=1) | ±4.29% |

### レビュー

opus のサブエージェント 1 体に、誤りだという前提で読ませた。P1 は 0 件、P2 は 4 件、P3 は 9 件。10 か所とも前の実装と同じ結果になり、動きは壊せなかった。
P2 はどれも、コメントと記録の誤りだった。

- 「外しても落ちない」と書いていた 1 か所は、壊し方の誤りだった。`enqueuePostAuthRequest` の catch の名前の付け直しを、「いつも行う」形に壊していた。「行わない」形に壊すと、前からあるテストが 2 本落ちる
- コメントに、切断が成功した tree は忘れると書いていた。期限の後に成功の応答が来た tree は、忘れずに断り続ける (前からの動き)
- TREE_DISCONNECT は必ず `admitsTreeDisconnect` を通ると読める書き方だった。session を閉じるときのものは、後片付けを始めずに普通の要求として送る
- 293・121 とこの文書に、古くなる行があった
