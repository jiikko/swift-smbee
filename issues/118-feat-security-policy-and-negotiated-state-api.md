# 118 feat: 暗号化を必須にする指定と、session が交渉した結果 (dialect・署名・暗号化) を読む公開 API が無い

起票日: 2026-12-03
反証レビュー: 2026-12-03 に opus のサブエージェントで実施。起票時の「暗号化するかはサーバーが決め、クライアントは従うだけ」は
誤りだったので、概要を書き直した

## 今の挙動（2026-12-03 にコードで確認）

SMBee は、サーバーが暗号化に対応していれば、認証の後の通信を全部暗号化する。`SMBClient.connect()` は 3.0.x なら
`supportsEncryption`（`SMB2_GLOBAL_CAP_ENCRYPTION`）、3.1.1 なら cipher が AES-128-GCM のときに `encryptionKey` を作り、
`sendSigned` は `encryptionKey != nil` なら常に transform で包む。MS-SMB2 3.2.4.1.8 が MUST とするのは EncryptData が TRUE の
場合だけで、それ以外の暗号化を禁じる文は無く、3.2.5.3.1 は guest / null 以外の session に暗号化の鍵を作ると定めている。

平文になるのは次のときだけ:
- サーバーが暗号化に対応していない（3.0.x で CAP_ENCRYPTION 無し、3.1.1 で cipher 無し・0。0 で落ちる不具合は 116）
- guest / null の session（鍵を作らずに続ける）、匿名

このとき、呼び出し側は平文で繋がったことを知る手段が無く、止める指定も無い。

## 足りないもの

1. **暗号化を必須にする指定**: `SMBClient.connect(host:port:share:credential:timeout:requestTimeout:makeTransport:)` に無い。
   今は session が暗号化を要求したときだけ失敗する（`requireEncryptionKeyIfSessionDemandsEncryption`）
2. **session の交渉結果を読む口**: `SMBClientSession` / `SMBClientTreeSession` の公開メンバーに無い。
   公開の `SMBProbe.probe(host:port:makeTransport:)` は NEGOTIATE の結果（`SMBProbeResult`）を返すが、別の接続での結果で、
   probe は 2.0.2 / 2.1 も提示するので connect と dialect が食い違いうる。`supportsEncryption` は cipher=0 を誤判定する（116）

アプリ（obaket）から見ると「この接続は暗号化されているか」を画面に出せず、平文の接続を拒めない。

## 対応方針（案）

- `requireEncryption`: 鍵が無いまま成功させない。guest / null / 匿名の経路でも判定する
- `minimumDialect`: connect は既に 3.0 以上を強制している（`authenticatedDialects`）。下限を 3.1.1 にできる指定だけが論点
- 公開する状態は `encryptionKey` の有無・`signingAlgorithm`・`encryptionAlgorithm`・dialect・guest / 匿名かから作る（share の flag から作ると誤る）
- 3.0.x で暗号化しない session も署名はされるので、要件は秘匿に絞れる
- 指定と状態が食い違ったときのエラーを `SMBError` に足す。指定しなければ今と同じ挙動

## 文書のずれ

`docs/smb-protocol.md` の「session または share が暗号化を要求する場合は…transform で包む」は、上の挙動（対応していれば常に包む）と
食い違う。この issue か 116 で直す。

## 関連ファイル

- `Sources/SMBee/SMBClient.swift` — `SMBClient.connect`、`connect()`、`sendSigned`、`requireEncryptionKeyIfSessionDemandsEncryption`、`SMBClientSession`
- `Sources/SMBee/SMBProbe.swift` — `SMBProbe.probe`
- `Sources/SMBee/SMBNegotiate.swift` — `SMBProbeResult`
- `docs/smb-protocol.md`

## 出典

外部の点検リスト（116 と同じ）の「セキュリティポリシーの明示指定と交渉結果の公開」の項。
