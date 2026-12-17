# 297 (bug): TREE_CONNECT が成功した後に暗号化の鍵が無いことで断ると、サーバの tree を切らずに残す

起票日: 2026-12-18

## 概要

`SMBSession.treeConnect(share:)` (SMBClient.swift) は、TREE_CONNECT の応答が成功して TreeId を受け取った後に、手元の検査で断ることがある。
具体的には `if result.encryptionRequired, !security.hasEncryptionKey { throw SMBError.protocolError(...) }` で、share は暗号化を要求するのに session に暗号化の鍵が無い場合。
このとき TREE_DISCONNECT を送らないので、サーバでは tree が接続されたまま残る。手元の `retirementLedger.treeIdentityByTreeId` の entry も残る。
288 の G4 (resource-leaks) で、3 体の検出 (SMBClient.swift・大きいファイル 9 本・残りの 25 本の担当) がそれぞれ見つけた。

## 詳細

**残るかどうかは呼び出し元で決まる。**

- 残らない呼び出し元。いずれも失敗の後に transport を閉じるので、サーバの tree も接続と一緒に消える。
  - one-shot の `withSession`・`connectSession` (SMBClientAPI.swift)
  - reconnect の `performReconnect` (SMBClientSession.swift)
- 残る呼び出し元。
  - 長く使う `SMBClientSession` の `withTree(share:)` と、その上に乗る `listShares()`・`dfsReferral(share:path:)`。session は生きたまま残る。
  - 同じ share に繰り返すと、1 回ごとにサーバの tree が 1 つ、手元の entry が 1 つ増える。接続が続く間は残る。消えるのは `close()`、reconnect が古い session を閉じたとき、keepalive の失敗で閉じたとき。
  - 呼び出し元には error が返るが、tree が残ったことはどこにも出ない。warn も無い。

**この断りに届く session は 2 種類だけ。**

- `.anonymous` の資格情報の session。`SMBSecurityPolicy` は `requireEncryption` を指定しないと false になり、匿名の session は VALIDATE_NEGOTIATE も飛ばす。
- 鍵を持つ 3.1.1 の session で、サーバと共通の cipher が無いもの (`installSessionKeys` の `serverSupportsEncryption`)。

届かないものは次のとおり。

- guest / null に割り当てられた session。SESSION_SETUP で `mappedToGuestOrNull` として断る (issue 164)。
- 鍵を持つ 3.0 / 3.0.2 の session で、サーバが暗号化を提供しないもの。この断りより前に `validateNegotiateAfterTreeConnect` が "requires unavailable SMB encryption" で落ち、transport を閉じる。

**サーバ側の条件。**

その session に対して、サーバが SMB2_SHAREFLAG_ENCRYPT_DATA を立てて TREE_CONNECT を成功させる必要がある。MS-SMB2 3.3.5.7 の RejectUnencryptedAccess が FALSE の share がこれに当たると読んでいるが、条文とは照合していない。実サーバで再現していない。
今のところ、この断りを確かめる unit テストは 1 本も無い。

**既存の決定。**

153 (waiting) の P3 と `treeConnect` のコメントは、「暗号化の検査で落ちると TreeId が手元の map に登録されたまま残る。本番に map を列挙する読み手が無いので受け入れた」と決めている。
受け入れたのは手元の map の残留だけで、サーバの tree が残ることには触れていない。

**`withTree` のほかの guard について (反証レビューで外した)。**

- `isClosed && closeSetupDeadlineExpired`: 外した。この guard が真になるのは `closeTreeSetupDeadlineDidFire` が setup 中の session の transport を閉じた後なので、tree は残らない。
- `setupSession.treeIdentity(treeId:) == nil`: 外した。`treeConnect` は直前に登録しているので、本番で nil になる経路が見つからない。

## 対応方針 (未決。判断が要る)

- 検査を `registerTreeIdentity` の前へ動かしても直らない。サーバの tree は TREE_CONNECT が成功した時点でできている。
- サーバの tree を切る経路は次の 3 つが候補になる。
  - (a) `treeDisconnect(treeId:)`: TREE_DISCONNECT だけを送る。cleanup の期限も ledger の退役も付かない。
    - `disconnect(treeId:)` は使えない。LOGOFF と transport の close まで行うので、長く使う session が終わってしまう。
  - (b) tree の cleanup intent (`prepareTreeCleanupIntent` → `performTreeCleanup`) を treeConnect の中から通す。ledger も退役する。facade の登録が要る。
  - (c) `treeConnect` は鍵の判定を返すだけにする。`withTree` が child を作り、本番の退役の経路 `SMBClientTreeSession.closeReporting` (269) で切ってから throw する。
- 回帰テストの案:
  - `InMemoryTransport` の偽サーバで、`.anonymous` の session を作る。署名の鍵が無いので、TREE_DISCONNECT は署名なしで出る。
  - TREE_CONNECT の応答の ShareFlags に `SMBTreeConnectConstants.shareFlagEncryptData` を立てる。
  - `SMBClientSession.withTree(share:)` が `protocolError` を投げた後に、送った frame に TREE_DISCONNECT が 1 本あることを assert する。今は 0 本。

## 関連

153 (waiting。TreeId の登録の順と残留の受け入れ)・164 (guest / null の断り)・269 (tree の退役の経路)・288 (監査の記録。G4)

## 進捗

- [x] 切り方を決める: (c)。`SMBSession.connectTree(share:)` が断りを TreeId と一緒に値 (`SMBConnectedTree`) で返し、`withTree` が child を作ってから
  本番の退役の経路 (`closeChild` → `SMBClientTreeSession.closeReporting`) で切って投げる。`treeConnect(share:)` は今までどおり投げる (one-shot と reconnect は transport を閉じる)
- [x] 直してテストを書き、変異で red を確かめる
  - commit「fix: withTree が暗号化の鍵の無さで断った tree を、サーバで切ってから投げる (issue 297)」
  - commit「test: 断った tree の TREE_DISCONNECT が失敗したら警告し、断りを投げることを固める (issue 297)」
  - テスト `testTreeConnectRefusedForMissingEncryptionKeyDisconnectsTheServerTree`: 断りを child を作る前に投げる変異で red (TREE_DISCONNECT が来ない)
  - テスト `testRefusedTreeWhoseDisconnectFailsWarnsAndStillThrowsTheRefusal`: `warnTreeCleanupFailure` を外す変異で red (警告が `[]`)
  - 確かめたこと: macOS の swift build rc=0、make lint rc=0、Linux の unit 1388 件 失敗 0 (2 本目を足す前)、足した後の 2 本は Linux で緑

## 敵対的レビュー (opus) の結果

- 壊せなかった: close・reconnect との競合 (close が勝てば親の close が child を退役させ、`connectionLost` を投げる。lease の取れない分岐と同じ)、
  `treeConnect(share:)` のほかの呼び出し元 (失敗で transport を閉じるのは前と同じ)
- 届く範囲の訂正: 3.0 / 3.0.2 の鍵の無い認証済みの session は、この断りより前に `validateNegotiateAfterTreeConnect` が落ちる (本文の「届かないもの」のとおり)。
  新しい枝に届くのは匿名の session (3.x のどれでも) と、3.1.1 の共通の cipher の無い session
- P3 (直した): 警告の経路にテストが無かった → 2 本目のテストを足した
- P2 (採らない・未確認のリスクとして記録): MS-SMB2 3.3.5.2.11 で、RejectUnencryptedAccess が TRUE のサーバ (Windows) は、暗号化していない
  TREE_DISCONNECT を ACCESS_DENIED で断るかもしれない。そのときは呼ぶたびに `tree_cleanup_failed` の警告が出て、ledger の entry とサーバの tree は残る。
  採らない理由: 残るのは前と同じで、前はそれが見えなかった。警告は残ったことを正しく知らせる (warn-log の規範)。
  再提起するなら、条文と、Windows のサーバで匿名の session を ENCRYPT_DATA の share に繋いだときの TREE_DISCONNECT の status を添えること
