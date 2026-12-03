# 118 feat: 接続のセキュリティ方針を指定する口と、交渉した結果 (dialect・署名・暗号化) を読む口が無い

起票日: 2026-12-03
反証レビュー: 未実施（5h 枠の都合でリセット後に回す）

## 概要

`SMBClient.connect(host:port:share:credential:timeout:requestTimeout:makeTransport:)` には、
暗号化を必須にする・最低の dialect を決める、といった指定が無い。暗号化するかはサーバーが決め（share / session の
encrypt フラグ）、クライアントは従うだけ。また `SMBClientSession` の公開 API に、交渉した dialect・署名の有無と
アルゴリズム・暗号化の有無と cipher を返すものが無い（CLI の probe 出力 `SMBCLIOutput` は NEGOTIATE の結果を出すが、
認証後の session の状態ではない）。

アプリ（obaket）から見ると:
- 「この接続は暗号化されているか」を画面に出せない
- 暗号化しないサーバーへ知らずに平文で繋ぐのを止められない

## 対応方針（案）

- 接続の指定に `requireEncryption`（サーバーが暗号化しないなら、暗号化を要求するか接続を失敗させる）を足す。
  `minimumDialect` / `requireSigning` は要否を決めてから
- `SMBClientSession` に交渉した結果を返す値型を足す（dialect / signing algorithm / cipher / 暗号化が session か share か / guest・anonymous か）
- 指定と状態が食い違ったときのエラーを `SMBError` に足す
- 既存の挙動（指定しなければ今と同じ）は変えない

## 決めること

- 3.0.2 でサーバーが暗号化を要求しないとき、クライアントから暗号化を始めてよいか（MS-SMB2 上の可否を確認する）
- 公開する型の名前と、CLI の出力にも出すか

## 関連ファイル

- `Sources/SMBee/SMBClient.swift` — `SMBClient.connect`、`SMBClientSession`、`requireEncryptionKeyIfSessionDemandsEncryption`
- `Sources/SMBee/SMBCLIOutput.swift`

## 出典

外部の点検リスト（116 と同じ）の「セキュリティポリシーの明示指定と交渉結果の公開」の項。
