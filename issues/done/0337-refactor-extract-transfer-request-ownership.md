# 0337 (refactor): 転送の要求 1 つの状態を変える規則を、`SMBTransferRequest` に出す (0326 の候補 8)

起票日: 2026-12-23

> 順番: 候補 4 ([0333](0333-refactor-extract-response-validator.md)) の次。先に要ったのは、[121](../pending/121-refactor-smbsession-state-collaborators.md) の候補 3 の S5。[0326](0326-refactor-extract-domains-from-large-types.md) の「子 issue」に、全体の順を書いた。
> 起票時の題名は「転送の要求の所有権の遷移を `SMBSessionTransfer` へ移す」。全部をその型へ移す案は採らなかった。

## 概要

READ / WRITE の転送の要求 1 つの状態は、要求の記録 (`SMBWireRequest`)・転送がまだ持っているもの (`SMBTransferRequestOwner`)・window の枠の 3 つに分かれている。
ほとんどの変化は、2 つ以上を組で書き換える。その組は `SMBSession` の `transitionTransferRequest` と補助の関数 6 つに書いてあった (0333 の後で、合わせて 612 行)。
組で書き換える規則を型 `SMBTransferRequest` に出した。session に残したのは、要求を引く所と、変わった後の処理 (266 行)。
親は [0326](0326-refactor-extract-domains-from-large-types.md)。型の大きさの計測・候補を選んだ理由・共通の進め方と受け入れ条件は、親に書いてある。

- READ / WRITE の経路: 1 chunk が遷移を通る回数は、READ が 16 回、WRITE が 14 回。書くデータを利用者の関数から受け取る WRITE は 15 回 (コードを読んで数えた)
- 危険: 高

## 決めたこと (2026-12-24)

### 形

要求の記録と owner への参照を持つ struct `SMBTransferRequest` を作り、状態の変化を 1 つずつメソッドにした。要求の表から引くたびに作る。

| 中身 | 置き場所 |
|---|---|
| 記録・owner・枠を組で書き換える規則 | `SMBTransferRequest` のメソッド |
| ticket・identity・準備中の枠・window から要求を引く所 | 同じファイルの、`SMBWireRequestTable` の extension |
| 遷移の入口 (`transitionTransferRequest`) | actor。event ごとに要求を引き、メソッドを呼び、後の処理をする |
| 後の処理: 記録の回収・待っている転送に知らせる・送信待ちの列から外す・返金を頼む・テスト用の写し | actor |
| 枠だけに触る event と、記録を作る `.beginPreparing` | actor |

- 入口は `transitionTransferRequest` の 1 つのまま保つ ([106](106-feat-unsent-request-retirement-primitive.md) で承認された設計)
- owner の欄を書けるのと `SMBTransferRequest` を作れるのは、`SMBTransferRequest.swift` の中だけ。ほかのファイルで書くとコンパイルが通らない
- 記録の欄は、今までどおりほかの所からも書ける
- 記録の回収は、要求の番号で表から引き直してから行う。表から外した後の記録を渡すと、epoch の持ち主を 2 回返してしまう
- 121 の S7 の前に行った。S7 が変えるのは送信の経路で、遷移の中身は変わらない

採らなかった案:

| 案 | 理由 |
|---|---|
| 遷移の全部を `SMBSessionTransfer` へ移す (起票時の案) | 規則が扱うのは要求 1 つ。転送の型へ移すと、遷移のたびに、要求の表・送信待ちの列・返金の列・session の値を渡すことになる |
| 規則を `SMBTransferRequestOwner` のメソッドにする (設計の反証が推した案) | 記録と owner の両方を書く event が 13 個あった。記録を毎回引数で渡すことになる。owner と struct を 1 つのファイルに置けば、コンパイラが守る範囲は同じ |
| `SMBWireRequest` の extension にする | 転送でない要求にも呼べてしまう。`transferOwner` を取り出す所も毎回要る |
| window に持たせる | 枠の状態は、今は記録も session も無しで試せる。そこに記録への依存が入る |

121 は、要求 1 つを値の型にする案を採らないと決めている。あちらは状態を struct に持ち、chunk ごとに写す案。`SMBTransferRequest` は参照 2 つだけを持ち、状態を写さない。

### 消したもの

型に出す前の commit 2 本で消したもの:

- owner の 18 個の欄のうち 7 つ。ほかの欄から決まるか、値が変わらない
  - 106 の設計は、受け取りの記録 (`SMBRetirementReceipt`) が「タイマーを外したこと」も表すと決めている。その欄 (`retirementTimerAcknowledged`) も消した。送る前の要求にタイマーは無く、いつも `true` だった
- 送る所の無い event 2 つ・ほかと同じ動きの event 1 つ・届かない枝。event は 35 個から 32 個になった

型に出した後の commit 3 本で消したもの:

- いつも同じ結果になる条件と、返金の残りの数。数は 0 か 1 にしかならず、記録の `creditRefundPending` と同じことを表していた
- 結果を決めていない代入と条件 7 つ。規則を 1 行ずつ壊して見つけた

消してよい理由は、commit ごとの message に書いた。

### 許す性能の低下

- 命令の数: 64 KiB あたり +0.1% まで。相手は 0333 の commit と、121 の S2 の前の commit (`65df953`)。READ と WRITE を、Linux と macOS の両方で数える
- CI の 20 組: 121 と同じで、読む速さは −3.45%、書く速さは −2.43% まで。幅の中 (`inside`) の差は、変更のせいとは読まない

## 動きが変わらない理由

前と後を event ごとに突き合わせた。手順が違うのは次の所で、どれも結果は同じ。

- 6 個の event は、枠を変えてから要求を引いていた。今は要求を引いてから枠を変え、引けなければ何も変えない (`.reservationPending`・`.revokePreparing`・`.fullySent`・`.acceptFinal`・`.finishDecode`・`.discardCompleted`)。
  記録が表から外れるのは枠が空いた後だけなので、空いていない枠の要求はいつ引いても同じ。`.beginDelivery` と接続の終わり (`.terminalJoin`) は前と同じで、枠を先に変える
- `.revokePreparing` は、受け取りの記録があるかどうかで分けない。記録がある要求では、書く値が前に書いた値と同じ
  - 例外が 1 つある。テスト用の hook (`transferCreditSnapshotHookForTesting`) が止めている間に file の後片付けが断ると、前は記録が表に残り、今は外れる。この hook は製品に無く、そこには待ちも無い。この順番を通すテストも無い
- `.revokePreparing` から「credit を待っていない」に戻す行を外した。取り消しを送るのは、待ち始める前か待ち終えた後だけ
- `.revokePreparing` は `Bool` を返していたが、読む所が無かった
- 断られた準備 (`.admissionRefusalPreparation`) で、テスト用の写しを 2 回でなく 1 回取る。最後の写しは同じ
- 断られた準備で、枠を空けられないときも回収を試みる。枠が空いていないので何も起きない
- 受け取りの記録を閉じる前に「もう閉じたか」を見ない。2 回閉じても同じ
- 引き取り (`.admissionRefusal`) は、MessageId のある要求では試みずに「もう送った」と答える。前は枠が同じ答えを出していた。
  MessageId が付いてまだ送信が始まっていない要求では答えが変わる。認証の後の要求では、送信の task がその 2 つの間に列を離れないので起きない。認証の前の送り方で転送を送るのはテストだけ
- 送らずに引き取った要求の返金を、いつも始める。返すものが無ければ何もしない。別の後片付けが待っている間に重なると、その返金を始めるのが前より早くなる

## 変えたテスト

0326 の共通の条件は「既存のテストが、検査の読む先を除いて変更なしで通る」。次の所はその例外にした。字面の検査 4 本のほかは、欄や関数を消したか外から書けなくしたので、前の書き方ではコンパイルが通らない。

| テスト | 変えた所 |
|---|---|
| `SMBWireRequestTableTests.testTheRequestOfATransferStaysUntilTheTransferHasLetItGo`・`SMBTransferWindowTests.testTransferRetirementReceiptWaitsForSlotReleaseOwnersAndTheReleasedSlot` | owner の欄を直に書いて組み合わせを作っていた。消して、製品で起きる組み合わせを規則を通して確かめるテスト (`SMBTransferRequestTests`) に置き換えた |
| `SMBTransferM4Tests.testNoTicketCloseDoesNotCreateReceiptOrStartRetirementPump` | session の本文の字面を見る検査。規則が型の中へ移ったので消した。「受け取りの記録を作らない」は `SMBTransferRequestTests` が要求を動かして見る。Task と返金の pump を起こさないことは、次の行の 1 本目が字面で見る |
| `SMBUnsentRequestActivationTests` の字面の検査 3 本 (`testSourceShapeTransferNoTicketCloseUsesCanonicalSynchronousTransition`・`testSourceShapeTreeAdapterAndUnsentReceiptShareTheCanonicalTransition`・`testSourceShapeTransferOwnershipWritesStayInsideCanonicalTransition`) | 読む先と、探す名前を変えた。型の中へ移った規則を見る assert は消し、`SMBTransferRequestTests` が要求を動かして見る。3 本目は、見る規則を「owner の欄を書く所」から「要求を表から引く所」に変えた。書く所はコンパイラが守る |
| `SMBTransferWindowTests.testUnsentSlotReleaseWaitsForRefundAcknowledgementAfterOtherOwnersSettle` | 枠を放す条件の表 (`isReady`) を見ていた。条件が 2 つに減って表を消したので、テストも消した。「返金が済むまで枠を放さない」は、`testTheSlotOfASelectedRequestStaysUntilTheSenderLoopReturnsIt` が要求を動かして見る。受け取りの記録も返金を待つことは、`testAPreparationRefusedDuringItsCreditWaitEndsAfterTheWaitAndTheRefund` が見る |
| `SMBTransferWindowTests` のほかの 3 本 | 消した関数 (`discardCompletedSlot`・`revokePreparingForSourceEOF`) の代わりに、製品が呼ぶ関数を使う |
| `SMBReadPipelineTests`・`SMBWritePipelineTests` | テスト用の写しの、消したか名前を変えた欄だけ。返金の欄 (`retirementRefundsPending` → `creditRefundPending`) の名前を変える前に、手を入れないまま全部通ることを確かめた |

## 確かめたこと

| 検査 | 結果 |
|---|---|
| Linux の全部のテスト (container、commit ごと) | どれも成功。先端は 1,640 本 (skip 66) |
| container Samba の E2E (`smb302-encrypted-required`・`smb311-signing-required`) | 2 本とも通った |
| macOS | `make lint` 0 件、lint の規則の自己テスト、debug と release の build |
| `unused_declaration` | 0 件 |
| 命令の数 (READ / WRITE) | 0333 の後との差は macOS −4.90% / −4.30%、Linux −0.728% / −0.711%。121 の S2 の前との差は macOS −15.73% / −15.04%、Linux −6.645% / −6.825% |
| CI の 20 組 (0333 の後との差、READ / WRITE) | 速さ +0.48% / +0.10%。8 つの値はどれも、同じコードの幅の中。測り直した run 51507120368。push の run 51499772775 は、比べる相手に 12/19 の commit を選んでいた (GitHub の API が古い run の一覧を返した) |

規則を 1 行ずつ、わざと 117 通りに壊した。104 通りはテストが落ちた。1 通りは compiler が異常終了して build できず、確かめられなかった。
残りの 12 通りは次のように直した。直した後のコードを 110 通りに壊すと、確かめられなかった 1 通りも含めて、全部でテストが落ちた。

- 7 通りは、壊した行が結果を決めていなかった。行の方を消した。消してよい理由は commit「転送の要求で、結果を決めていない代入と条件を消す」の message に書いた
- 5 通りは、見るテストが無かった。テストを 3 本足し、2 本に期待値を足した

最後の反証の後に、テストを 2 本直した。その 2 本が見る 20 通りをもう一度壊すと、全部でテストが落ちた。

## 反証の結果

設計と実装を、opus のサブエージェントに分けて頼んだ。依頼は「この主張は誤りだという前提で壊す」。

設計 (1 体): P1 1 件・P2 8 件・P3 7 件。「動きを変えずに出せる」という主張は壊れなかった。

- P1: 断りを読む 5 か所を全部「記録から読む」形にすると、転送でない要求の取り消しが file の断りとして返る。4 か所は記録から読み、1 か所は消した。手前の枝が同じ値を拾う
- P2 は 8 件とも設計を直した
  - 要求を先に引く形へ変わる event と、行き先を決めていなかった処理を書いた
  - 消す欄を 2 つから 7 つへ増やし、送る所の無い event も先に消した
  - テスト用の写しは、後の処理の 1 か所へまとめず、event ごとに置いた。回収の後へ動かすと、写る値が変わる
  - 変えるテストを全部挙げ、性能の目安を 121 と揃えた
  - 「struct を足しても、コンパイラの守る範囲は広がらない」には、推奨 (owner のメソッドにする) でなく代案を採った。struct・owner・表から引く関数を 1 つのファイルに置く。推奨を採らない理由は、上の表に書いた
- P3 の 7 件は、issue の文と、実装するときの注意。6 件はそのとき取り入れた。残りの 1 件 (coverage の下限を置くかを決める) は漏らしていて、最後の反証で見つかった

実装 (2 体、読むだけ): P1・P2 は無し。1 体は型に出した規則、もう 1 体は消したものを受け持ち、それぞれ「結果が変わる順番」を組み立てて前後の木で追った。製品で起きるものは無かった。
P3 は 5 件と 8 件で、テストの道具の 1 件のほかは、どれも commit の文・コメント・issue の書き方。次の 1 つを除いて全部直した。

- 退けた: `testASupplierThatReturnsAfterTheJoinEndsItsPreparation` に、記録の 4 つの状態の期待値を足す。見たい規則 (接続が閉じた後は、要求の記録を書き直さない) を外すと、`testAPreparationRevokedAfterTheSessionEndedKeepsTheFailureOfTheSession` が 4 か所で落ちる

最後の commit と、message・issue の文 (1 体、読むだけ): P1 は無し。結果を決めていないとして消した 7 つについて「消すと結果が変わる順番」を探し、作れなかった。
P2 の 2 件と P3 の 10 件は、文・コメント・テスト・coverage の下限の直しで、全部直した。直した差分をもう 1 度見せると、P3 が 3 件出た。どれも文の誤りで、下の 2 つ目の項目に直した内容を書いた。

- P2: 代わりに見るテストとして書いた名前が違っていた。`SMBTransferRequest.swift` に coverage の下限が無かった (95% を置いた)
- テストで接続を終わらせる順番が、製品と違っていた。製品では、送った要求は接続を閉じる前に接続の失敗を受け取る。列の中の要求は、最初の 1 つが失敗を受け取り、同じ転送の残りは引き取られる。送信の loop が持つ要求は、閉じる前に引き取る。準備中の要求の記録は `.terminalJoin` まで終わらない。テストをこの順番に合わせた。`testARefundThatReportsAfterTheJoinReleasesTheSlot` だけは、製品に無い順番 (送信の loop と返金を待たずに `.terminalJoin` を送る) を、型の規則として試す

## 受け入れ条件

[0326](0326-refactor-extract-domains-from-large-types.md) の「受け入れ条件」にある共通の 3 つと、次の条件を当てた。

- [x] 出した型だけを使うテストがあり、規則を壊すと落ちる (`SMBTransferRequestTests` の 24 本)
- [x] owner の欄を、製品のコードではファイルの外から書けない
- [x] 性能の低下が、「許す性能の低下」の幅を超えない
- [x] `verify-agent-push` の Test / E2E / Performance が成功する

## 残り

読んで見つけたが、変えていないもの。どれも動きには関わらない。

- 記録だけを書く event (`.wireStatusPending`・`.wireFinalAccepted`・`.callerTerminal`・`.precommitRejected`) は、転送でない要求にも同じ書き込みがある。まとめないと決めた (121 の S7)。転送の要求の記録を書く入口を 1 つにするのは 106 の決定で、送信の経路の数とは関係が無い
- `SMBTransferDeliveryState` の 6 つの値のうち、製品が見分けるのは `.pending` と `.active` だけ。残りの 4 つは、どれも「渡し終えた」として扱う
- `enqueueRequest` (121 の S7 で `enqueuePostAuthRequest` から改名) は、送信の列へ入れる前の断りで、転送の要求の credit を返してから throw する。引き取りでもう 1 度返す形になっているが、`.commit` から断る所までに待ちが無いので起きない。
  S7 で読み直しても同じだった。断りの枝ごと外せるかは [0338](0338-refactor-extract-send-queue.md) で決める
- file の後片付けが、credit の予約の途中の要求を断るとき。「済んだ」の知らせが転送を追い越すと、断りの理由を読む時には記録がもう表に無い。止まった理由が、その offset の失敗でなく接続の失敗になる。
  利用者が受け取る error は同じ。公開 API は FileId を使う仕事が終わってから CLOSE を送るので、今は起きないと見ている (CLOSE を送る所の全部は追っていない)
- `SMBTransferRecordReclamation` の条件のうち、「誰も持っていない」と「credit を待っていない」は、枠が空いていればいつも成り立つ。枠を空ける規則を変えたときに回収が早すぎないかを見る条件なので残した

## この後に続けられるもの

転送の step (`stepWriteTransfer`・`commitWriteTransferRequest`・`admitReadTransferRequest`・`stepReadTransfer`) は、状態の更新と await が交互に並ぶ。
この候補と S7 の後なら、step を「同期の決定」と「await する処理」に分けられる。行うのは、転送に機能を足すとき (121 の「transfer の engine を collaborator にできるか」)。

## 関連

- [121](../pending/121-refactor-smbsession-state-collaborators.md): 候補 3 の本体が、記録の持ち主を変えた
- [106](106-feat-unsent-request-retirement-primitive.md): 遷移の入口を 1 つにした設計と、性能の記録
