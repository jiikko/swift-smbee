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

- `Sources/SMBee/SMBClient.swift` — `SMBClient.connect`、`connect()`、`sendSigned`、`verifySigned`、`requireEncryptionKeyIfSessionDemandsEncryption`、`SMBClientSession`、`ReconnectInfo`、`connectFollowingDFS`
- `Sources/SMBee/SMBee.swift` — `SMBee.connect`、`connectFollowingDFS`
- `Sources/SMBee/SMBProbe.swift` — `SMBProbe.probe`
- `Sources/SMBee/SMBNegotiate.swift` — `SMBProbeResult`
- `docs/api-stability.md`
- `docs/smb-protocol.md`

## 出典

外部の点検リスト（116 と同じ）の「セキュリティポリシーの明示指定と交渉結果の公開」の項。
