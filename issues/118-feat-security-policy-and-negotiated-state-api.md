# 118 feat: 暗号化を必須にする指定と、session が交渉した結果 (dialect・署名・暗号化) を読む公開 API が無い

起票日: 2026-12-03
反証レビュー: 2026-12-03 に opus のサブエージェントで実施。起票時の「暗号化するかはサーバーが決め、クライアントは従うだけ」は
誤りだったので、概要を書き直した

## 今の挙動（2026-12-03 にコードで確認）

SMBee は、サーバーが暗号化に対応していれば、認証の後の通信を原則すべて暗号化する。`SMBClient.connect()` は 3.0.x なら
`supportsEncryption`（`SMB2_GLOBAL_CAP_ENCRYPTION`）、3.1.1 なら cipher が AES-128-GCM のときに `encryptionKey` を作り、
`sendSigned` は `encryptionKey != nil` なら常に transform で包む（唯一の例外は 3.0.x の `validateNegotiateAfterTreeConnect` で、
session/share が暗号化を要求しない場合は署名付き平文で送り、応答も署名検証する）。MS-SMB2 3.2.4.1.8 が MUST とするのは EncryptData が TRUE の
場合だけで、それ以外の暗号化を禁じる文は無く、3.2.5.3.1 は guest / null 以外の session に暗号化の鍵を作ると定めている。また
3.3.4.1.4 により `Request.IsEncrypted == TRUE` のリクエストに対する応答はサーバー側も暗号化が必須となる（ただし現 E2E に
`smb encrypt = desired` 相当の profile は無いため、その経路の自動確認は未実施）。

平文になるのは次のときだけ:
- サーバーが暗号化に対応していない（3.0.x で CAP_ENCRYPTION 無し、3.1.1 で cipher 無し・0。0 で落ちる不具合は 116）
- guest / null の session（鍵を作らずに続ける）、匿名

このとき、呼び出し側は平文で繋がったことを知る手段が無く、止める指定も無い。

## 足りないもの

1. **暗号化を必須にする指定**: `SMBClient.connect`（`credential:` / `credentialProvider:` の両オーバーロード）に無い。
   あわせて `SMBee.connect`、`SMBClient.connectFollowingDFS` / `SMBee.connectFollowingDFS`、および `SMBClientSession` の
   `ReconnectInfo` / `performReconnect`（再接続時にポリシーを維持・再検証しないと平文や旧 dialect へ落ち得る）にも同じ指定の伝播が必要。
   今は session が暗号化を要求したときだけ失敗する（`requireEncryptionKeyIfSessionDemandsEncryption`）
2. **session の交渉結果を読む口**: `SMBClientSession` / `SMBClientTreeSession` の公開メンバーに無い。
   公開の `SMBProbe.probe(host:port:makeTransport:)` は NEGOTIATE の結果（`SMBProbeResult`）を返すが、別の接続での結果で、
   probe は 2.0.2 / 2.1 も提示するので connect と dialect が食い違いうる。`supportsEncryption` は cipher=0 を誤判定する（116）。
   また `SMBClientSession` は再接続で裏の `SMBSession` が差し替わり得るため、現在接続中セッションの交渉状態を返す設計にする必要がある

アプリ（obaket）から見ると「この接続は暗号化されているか」を画面に出せず、平文の接続を拒めない。

## 対応方針（案）

- `requireEncryption`: 鍵が無いまま成功させない。guest / null / 匿名の経路でも判定する
- `minimumDialect`: connect は既に 3.0 以上を強制している（`authenticatedDialects`）。下限を 3.1.1（や 3.0.2）にできる指定と、
  その際に `NEGOTIATE` で送る `offeredDialects` も絞るかを決める
- **署名・guest フォールバックの扱い（要検討）**: 現行 `connect()` は 3.0.x で `isGuestOrNull` を拒否しているが、
  **3.1.1 では `isGuestOrNull` を拒否せず通している**。匿名および 3.1.1 の guest/null セッションでは `signingKey` も `nil` になり、
  `sendSigned` は署名なしで送信し、`verifySigned` も署名検証をスキップする。したがって「暗号化しない接続でも必ず署名される」は
  3.1.1 では成り立たないため、`requireEncryption` を使わない接続向けに guest フォールバック拒否 / `requireSigning` を設けるか、
  少なくとも交渉結果に `isSigned` / `isGuestOrNull` を出す設計にする
- 公開する状態は `encryptionKey` の有無・`signingKey` の有無・`signingAlgorithm`・`encryptionAlgorithm`・dialect・guest / 匿名かから作る（share の flag から作ると誤る）
- 入口の整理: `SMBClient.connect`（両オーバーロード）・`SMBee.connect`（両オーバーロード）・DFS（`connectFollowingDFS`）・`ReconnectInfo` への伝播と、
  ワンショット API（`list` / `download` / `upload` 等）にも渡すかを決める（`docs/api-stability.md` のオーバーロード解決互換性に注意）
- 指定と状態が食い違ったときのエラーを `SMBError` に足す。指定しなければ今と同じ挙動

## 文書のずれ

`docs/smb-protocol.md` の「session または share が暗号化を要求する場合は…transform で包む」は、上の挙動（対応していれば常に包む）と
食い違う。この issue か 116 で直す。

## 関連ファイル

- `Sources/SMBee/SMBClient.swift` — `SMBClient.connect`、`connect()`、`sendSigned`、`verifySigned`、`requireEncryptionKeyIfDemanded`（旧 `requireEncryptionKeyIfSessionDemandsEncryption`）、`SMBClientSession`、`ReconnectInfo`、`connectFollowingDFS`
- `Sources/SMBee/SMBee.swift` — `SMBee.connect`、`connectFollowingDFS`
- `Sources/SMBee/SMBProbe.swift` — `SMBProbe.probe`
- `Sources/SMBee/SMBNegotiate.swift` — `SMBProbeResult`
- `docs/api-stability.md`
- `docs/smb-protocol.md`

## 出典

外部の点検リスト（116 と同じ）の「セキュリティポリシーの明示指定と交渉結果の公開」の項。

## 進捗

- [x] 実装（2026-12-04）
  - 公開型を `Sources/SMBee/SMBSecurityPolicy.swift` に足した: `SMBDialect`（smb300 / smb302 / smb311、順序つき）、
    `SMBSecurityPolicy`（`requireEncryption`・`minimumDialect`。何も渡さないと今と同じ挙動）、`SMBNegotiatedSecurity`
    （dialect・`signing`・`encryption`・`isGuest`・`isNull`・`isAnonymous`。`isSigned` / `isEncrypted` は鍵の有無から作る）。
    `SMBSessionSigningAlgorithm` / `SMBSessionEncryptionAlgorithm` を public にした（case だけ。wire の値などは internal のまま）
  - 判定は `SMBSession.connect()` の 1 か所: NEGOTIATE で提示する dialect を `minimumDialect` 以上に絞り、それより下を選んだ応答は
    `SMBError.securityPolicyNotMet`。認証の後の 3 つの出口（匿名・guest / null・通常）で `requireEncryptionKeyIfDemanded` が
    鍵の無い session を同じ error にする。どれも TREE_CONNECT の前に止まり、`connectSession` が transport を閉じる
  - 伝播: `SMBClient.connect`（両オーバーロード）・`SMBee.connect`（両オーバーロード）・`connectFollowingDFS`（両方）・
    `SMBClient.dfsReferral(credential:)`・`ReconnectInfo`（`performReconnect` が新しい `SMBSession` に渡す）。DFS の referral の
    キャッシュの鍵にポリシーを入れた（弱いポリシーで引いた referral を強いポリシーの問い合わせに返さない）
  - 3.0.x の VALIDATE_NEGOTIATE は、`requireEncryption` のときも transform で包む（今までは session / share が要求したときだけ）
  - 読む口: `SMBClientSession.negotiatedSecurity()`。今の `SMBSession` から作るので、再接続の後は新しい接続の値を返す
  - `SMBError.securityPolicyNotMet(String)` を足した（smbcli の終了コードは other）
- [x] 文書: `docs/smb-protocol.md`（VALIDATE_NEGOTIATE の文と 3.1.1 の交渉の節）、DocC の `SessionsAndTrees`・`ErrorsAndCancellation`
- スコープの外（決めたこと）
  - ワンショットの静的 API（`list` / `download` / `upload` など `withSession` を通る 18 か所と、`listShares`・`lookupSIDs`）には
    ポリシーを渡さない。`docs/api-stability.md` のオーバーロード解決への影響が大きく、暗号化が要る呼び出し側は session を使えばよい。
    DocC にそう書いた
  - `requireSigning`（guest への落ち込みを拒む指定）は足していない。`negotiatedSecurity()` の `isSigned` / `isGuest` で呼び出し側が判定できる
  - `SMBClientTreeSession` には読む口を足していない（親の `SMBClientSession` から読める）
- 確かめた前提
  - 3.1.1 の最後の SESSION_SETUP の応答の署名は検証していない（`connect()` は `foldResponse: false` で受けて status と flags だけを見る）。
    暗号化を必須にしたときの安全性には関わらない（以降の要求は全部 AEAD で守られる）が、guest のフラグの改ざんは 3.1.1 では
    preauth hash に入らない応答なので検知しない。別の issue にするかは未決
- 未確認
  - 3.0.x で暗号化に対応しているが必須にしていないサーバー（Samba の `smb encrypt = desired`）に `requireEncryption` を付けたとき、
    VALIDATE_NEGOTIATE を transform で包んで送る経路は実サーバーで通していない（その profile が無い）
- [x] unit（Linux コンテナの swift 6.2、`swift test --skip SMBeeE2ETests`: 922 件・27 skip（E2E）・失敗 0）
  - `SMBNegotiateValidationTests`: 鍵の無い 8 つの出口（3.1.1 の cipher 無し・cipher 0・guest・null・匿名、3.0.2 の CAP 無し・guest・
    ENCRYPT_DATA なのに CAP 無し）がどれも `securityPolicyNotMet` で TREE_CONNECT を送らないこと、暗号化した session が通って
    `negotiatedSecurity()` に出ること（閉じた後は nil）、`minimumDialect` ごとの提示の一覧と下の dialect の拒否、guest の報告、
    再接続（`ReconnectInfo` を直接作るもの・`SMBClient.connect` から渡るもの）、要求しないサーバーでも VALIDATE_NEGOTIATE を包むこと
  - 変異で赤を確認（どれも元に戻したことを cmp で確認）: 暗号化の検査を外す・提示の絞り込みを外す・選ばれた dialect の下限の検査を外す・
    再接続でポリシーを渡さない・guest の `signing` を鍵の有無に依らず出す（ここまで 1 回目）／VALIDATE_NEGOTIATE の `requireEncryption ||` を外す・
    `connectSession` が `ReconnectInfo` に空のポリシーを入れる・guest の経路でポリシーを先に見ない・閉じた後も状態を返す（2 回目）
- [x] E2E: `testSMB311CMACSigningOnTheWire`（暗号化しないサーバーを `requireEncryption` が拒む・`negotiatedSecurity()` の署名）と
  `testSMB311CCMEncryptionRoundTrip`（`requireEncryption` + `minimumDialect: .smb311` で通る）に足した。CI で判定する

## 反証レビュー（2026-12-04、opus のサブエージェント・read-only）

P1 は 0 件（`requireEncryption` と `minimumDialect` を production の connect の経路で抜ける方法は見つからなかった）。P2 が 2 件、P3 が 6 件。対応 7 件・記録 1 件。

- P2-1（対応）: ポリシーで VALIDATE_NEGOTIATE を包む経路にテストが無かった → `runTreeConnect` に `sessionDemandsEncryption` と
  `securityPolicy` を足し、ENCRYPT_DATA の無い session でも包むことを見るテストを足した
- P2-2（対応）: 再接続のテストが `ReconnectInfo` を手で作っていて、`connectSession` からの受け渡しを見ていなかった →
  `SMBClient.connect` から入って 2 本目の transport で拒まれるテストを足した
- P3-1（一部対応・記録）: `SMBee.connect`・`connectFollowingDFS`・`dfsReferral(credential:)` でポリシーを落とす変異を捕まえる unit が無い。
  DFS の内部の受け渡し（`resolveDFSPath`・`SMBDfsReferralCache.Key`）は P3-2 で引数を省略できなくしてコンパイラに守らせ、
  キャッシュの鍵がポリシーで分かれることを `SMBeeTests` の鍵のテストに足した。公開の入口の 4 つ（`SMBee.connect` 2 つ・`connectFollowingDFS` 2 つ）が
  ポリシーを次へ渡すことは unit で見ていない（`SMBee.connect` の credential のオーバーロードは E2E が通る）
- P3-2（対応）: 内部の受け渡しで省略すると空のポリシーになる引数 → `resolveDFSPath` と `SMBDfsReferralCache.Key.init` は省略できなくした。
  `SMBSession.init` は省略できるまま（テストの 100 を超える構築が使う。セッションを返す production の 2 か所 `connectSession`・`performReconnect` は渡す。
  ワンショットの経路は上のとおりスコープ外で、空のポリシーが意図どおり）
- P3-3（対応）: ポリシーの下の拒否の一部が `protocolError` だった → `requireEncryptionKeyIfDemanded` でポリシーを先に見て、
  guest / null の経路では 3.0.x の guest の拒否より前に呼ぶようにした。2.x を選んだ応答は指定に関わらず `protocolError` のままで、文書にそう書いた
- P3-4（対応）: transport が閉じた後も `negotiatedSecurity()` が古い接続の値を返した → 閉じた後は nil にし、`SMBClientSession` は `connectionLost` を投げる。
  再接続の途中に読むと同じく `connectionLost` になる（待たない）
- P3-5（対応）: 暗号化した session でも `isSigned` が true だった → `isSigned` を「署名の鍵があって cipher が無い」にした。`signing` は鍵の種類のまま出す
- P3-6（記録・文書）: 公開した enum と `SMBNegotiatedSecurity` は 0.x の間に case・項目が増えうる → `docs/api-stability.md` にそう書いた

