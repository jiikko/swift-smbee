# 165 security: 署名の鍵がある session が、サーバが SIGNING_REQUIRED を立てていないと無署名の応答を受け入れる

起票日: 2026-12-05
関連: [164](164-security-smb311-credentialed-connect-accepts-guest-or-null-session.md), [done/021](done/021-security-signed-session-accepts-unsigned-responses.md), [done/118](done/118-feat-security-policy-and-negotiated-state-api.md), [121](121-refactor-smbsession-state-collaborators.md), [169](169-chore-security-audit-low-findings-and-rejections.md)

## 概要

security 監査 (2026-12-05。forge Minimum+) の発見。3 体が一致し、重要度は high 1 / medium 2 に割れた。
署名の鍵があり暗号の鍵が無い session (cipher を合意しなかった 3.x・暗号化を使わないサーバ) では、client は要求に署名して送る。
応答の側は `SMBSession.validateResponseSlice` (`Sources/SMBee/SMBClient.swift`) が

```swift
if !isInterim, security.signingRequired, security.hasSigningKey {
    guard protection == .signature || protection == .authenticatedEncryption else { throw … }
}
```

で確かめる。`security.signingRequired` は NEGOTIATE 応答のサーバの宣言 (`security.signingRequired = result.signingRequired`) なので、
サーバが `SMB2_NEGOTIATE_SIGNING_REQUIRED` を立てていないと、SIGNED の flag の無い最終応答が `SMBSessionSecurityContext.verify` の
`.unprotected` のまま decoder へ渡る。

done/021 の対応方針 2 は「signing key 確立後の平文応答は、**少なくとも署名必須セッションでは** SIGNED flag を必須にする」で、今の実装はその
最小の範囲に当たる。この issue は範囲を「署名して送った要求の最終応答」へ広げる見直しの提案。

## 発火条件

- 署名を必須にしていないサーバ (Samba の `server signing = auto` など) との、暗号化の無い session で、中間者が応答を SIGNED の flag の無い
  別の応答に差し替える。MessageId・command・SessionId・TreeId が合えば受け入れられ、READ の中身・QUERY の結果・status を書き換えられる
  この「書き換え」が成り立つのは、本物のサーバが元から署名を必須にしていないときだけ
- 3.1.1 のなりすまし (反証レビューで書き直した): NEGOTIATE の `SIGNING_REQUIRED` の bit を中間者が落とすと、NEGOTIATE 応答は preauth hash に入るので
  client と本物のサーバの鍵がずれ、本物のサーバへは中継できない。成り立つのは、本物のサーバを使わずに以降の応答を全部自分で作る形で、これは bit を
  落とす必要も無い: `SIGNING_REQUIRED` を立てない偽のサーバが `STATUS_SUCCESS` を返せば、client は鍵を作って署名して送り、無署名の応答を受け入れる
  (164 の経路 A。最後の SESSION_SETUP 応答の署名を検証していないことと組になる)。3.0.x では VALIDATE_NEGOTIATE が止める。
  コードを読んで導いたもので、実行では再現していない
- 影響しない範囲: 暗号の鍵がある session (要求ごとのポリシーが `.encryptedRequest` になり、transform で包まれていない応答を断る)。
  ただし 3.1.1 では、中間者が NEGOTIATE 応答の encryption の context を外すと cipher が合意されず、session は署名だけになってこの issue の範囲に入る
  (最後の SESSION_SETUP を検証しないので client は気づかない)。確実に外れるのは `requireEncryption` を付けた接続だけ

## 既にある仕組み

要求ごとの `SMBResponseProtectionPolicy` (`.sessionDefault` / `.signatureOrAEADRequired` / `.encryptedRequest`) があり、
`.signatureOrAEADRequired` は VALIDATE_NEGOTIATE の要求にだけ使われている。`SMBSessionSecurityContext.responseProtectionPolicy` は
`hasEncryptionKey ? .encryptedRequest : .sessionDefault` を返す。署名の鍵があるときに `.signatureOrAEADRequired` を返す形にすれば、
新しい状態を足さずに範囲を広げられる (`security.signingRequired` の意味は変えない。`sendSigned` の中の `guard security.hasSigningKey` の直前のコメント
「signingRequired was false at NEGOTIATE」など、サーバの宣言として読む箇所が残る)。

## 決定 (2026-12-05 ユーザー)

- 方針 1 (署名して送った要求の最終応答に、署名か AEAD を常に求める) を採る。164 の方針 1 と 1 つの作業で入れる (swift-smbee-ee が担当)

## 判断が要る点

1. **署名して送った要求の最終応答に、署名か AEAD を常に求める** [推奨]。失うもの: 署名した要求に無署名で返すサーバ・NAS があれば、
   今は成功している操作が `SMB response missing required signature` で失敗する。そういう実装があるかは未実測
   (MS-SMB2 3.3.4.1.1 は署名された要求への応答に署名すると定めるはずだが、条文は未照合)
2. `SMBSecurityPolicy` に明示の指定 (`requireSignedResponses`) を足し、指定したときだけ求める。失うもの: 指定しない接続・ワンショットの API・
   `smbcli` は今のまま
3. 今のまま。失うもの: なし。`SMBNegotiatedSecurity.isSigned` の doc (「Requests carry a signature」) は要求の側しか言っていないので、
   「応答の署名を求めるのはサーバが必須と宣言したときだけ」を DocC に書く

1 を採るなら、無署名で届きうる応答を先に実測で挙げる: `STATUS_PENDING` の interim (今も除外)・session の期限切れ (`STATUS_NETWORK_SESSION_EXPIRED`)・`STATUS_USER_SESSION_DELETED`。Samba の 3 profile と、
できれば macOS SMBX / Windows で確かめる (後の 2 つの実行はユーザーに委ねる)。oplock / lease break の通知 (MessageId が 0xFFFFFFFFFFFFFFFF) は
`validateResponseSlice` が署名の検査より前に `.ignored` で捨てているので、この変更の影響を受けない。

## 構造 (164 と同じ作業で)

保護の要求の判断が `connect` の guest / dialect の分岐・`requireEncryptionKeyIfDemanded`・`validateResponseSlice`・
`SMBSessionSecurityContext.verify` に分かれ、`signingRequired: Bool` と鍵の Optional の組で「署名して送るが応答の署名は求めない」状態を
表せる。SESSION_SETUP の完了時に保護の段階 (匿名 / guest / 署名だけ / 暗号) を 1 回決めて値で持ち、送る側と確かめる側がその値だけを読む形に寄せる。
着手前に「段階 × 読み手」の表を作る。[121](121-refactor-smbsession-state-collaborators.md) (SMBSession の状態の分割) と範囲が重なるので、順番を決めてから始める。

## テスト

- unit: 署名だけの session (サーバの `SIGNING_REQUIRED` なし) で SIGNED の flag の無い最終応答が失敗すること。interim は通ること。
  `signingRequired` の条件を戻す変異で赤くなること
- 既存の台本 (`InMemoryTransport`) のうち、署名の鍵がある session に無署名の応答を返しているものを先に数える (この変更で赤くなる。台本が実サーバと
  違っていたのか、テストが今の挙動を固定していたのかを 1 本ずつ分ける)
- E2E: 署名を必須にせず暗号化もしない profile は `test/e2e/smb/guest.conf` だけで、匿名の smoke (`testGuestAnonymousSmoke`) にしか使っていない (鍵が無い session)。
  資格情報つきで鍵があり、署名を必須にしない profile (3.0.2 と 3.1.1) を足して全操作が通ることを確かめる
- wire の挙動を変えるので `make test` → `bin/e2e/container-samba.sh` → `make smoke` が要る
