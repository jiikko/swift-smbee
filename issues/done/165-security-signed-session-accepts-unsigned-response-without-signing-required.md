# 165 security: 署名の鍵がある session が、サーバが SIGNING_REQUIRED を立てていないと無署名の応答を受け入れる

起票日: 2026-12-05
関連: [164](164-security-smb311-credentialed-connect-accepts-guest-or-null-session.md), [done/021](021-security-signed-session-accepts-unsigned-responses.md), [done/118](118-feat-security-policy-and-negotiated-state-api.md), [121](../pending/121-refactor-smbsession-state-collaborators.md), [169](169-chore-security-audit-low-findings-and-rejections.md)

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
着手前に「段階 × 読み手」の表を作る。[121](../pending/121-refactor-smbsession-state-collaborators.md) (SMBSession の状態の分割) と範囲が重なるので、順番を決めてから始める。

## テスト

- unit: 署名だけの session (サーバの `SIGNING_REQUIRED` なし) で SIGNED の flag の無い最終応答が失敗すること。interim は通ること。
  `signingRequired` の条件を戻す変異で赤くなること
- 既存の台本 (`InMemoryTransport`) のうち、署名の鍵がある session に無署名の応答を返しているものを先に数える (この変更で赤くなる。台本が実サーバと
  違っていたのか、テストが今の挙動を固定していたのかを 1 本ずつ分ける)
- E2E: 署名を必須にせず暗号化もしない profile は `test/e2e/smb/guest.conf` だけで、匿名の smoke (`testGuestAnonymousSmoke`) にしか使っていない (鍵が無い session)。
  資格情報つきで鍵があり、署名を必須にしない profile (3.0.2 と 3.1.1) を足して全操作が通ることを確かめる
- wire の挙動を変えるので `make test` → `bin/e2e/container-samba.sh` → `make smoke` が要る

## 進捗 (2026-12-05)

- [x] 方針 1: `SMBSessionSecurityContext.responseProtectionPolicy` は署名の鍵があれば `.signatureOrAEADRequired` を返し、
  `SMBSession.validateResponseSlice` は署名して送った要求の最終応答に署名か AEAD を求める (STATUS_PENDING の中間応答は除外のまま)。
  VALIDATE_NEGOTIATE だけに掛けていた検査はこの検査にまとめた。commit「fix(security): 資格情報つきの guest / null を全 dialect で断り、署名した要求の応答に署名を求める (issue 164・165)」
- [x] 署名の鍵がある session に無署名の応答を返していた台本は、実サーバと同じく署名した応答を返すよう `SMBResponseSigningTransport` で包んだ
  (73 か所・12 ファイル。数え方: `git grep 'SMBResponseSigningTransport('`、型を定義するファイルと、新しく足した `testSessionAcceptsSignedResponseToSignedRequestWithoutSigningRequired` の 1 か所を除く)。connect を通る 3.1.1 の perf テスト 3 本は、
  NTLM の鍵と preauth hash から鍵を導く `SMBSessionSetupSigningTransport` で包む。台本の helper は oplock / lease break の通知 (MessageId 0xFFFF…FF)
  には署名しない (実サーバと同じ)
- [x] reject のテスト: readChunk・streamed READ・WRITE の転送・CHANGE_NOTIFY・`SMBClient.connect` の TREE_CONNECT の 5 経路
  (`SMBSessionSetupSecurityTests`)。実装をわざと壊して確かめた: `responseProtectionPolicy` を旧い式に戻す → policy のテストと readChunk の reject が落ちる。
  long-poll の登録の policy を `.sessionDefault` にする → CHANGE_NOTIFY が落ちる。`transitionTransferRequest` の登録の policy → streamed READ と WRITE が落ちる。
  oplock break を捨てる前に無署名の frame を断る → `testUnsolicitedOplockBreakNotificationIsIgnoredByDemux` が落ちる
- [x] perf: resource benchmark の応答に署名を付けた commit「perf(test): resource benchmark の応答に署名を付け、read を 8 MiB × 40 iteration にする (issue 165 の準備)」を
  先に単独で push した (ユーザー決定 2026-12-05: 2 段で push する。その commit の Performance は workload が変わるので gate を飛ばす)
- [x] E2E: smb311-signing-optional (3.1.1) と guest (3.0.2) の Samba 4.19 で、資格情報つきの session の応答が全部署名されることを確かめた
  (list・200 KiB の upload / read・delete・ECHO・存在しないファイルのエラーの status・LOCK / UNLOCK)
- 反証レビュー (opus 3 体): P1 なし。取り込んだもの: 経路ごとの reject のテスト、台本の helper が oplock break にも署名していて「無署名の通知を捨てる」
  挙動の退行を隠していた点、connect を通る reject のテスト、E2E の `required_test` を複数にした点、ECHO・エラー・LOCK の E2E、文書の例外の書き方
- 受け入れたリスク (未実測): 署名を必須にしないサーバーが、鍵を持つ session で署名の無いエラー応答 (STATUS_USER_SESSION_DELETED など) を返すと、
  その要求 1 本ではなく接続全体がこの検査の codec error で閉じ、`watch` の再接続の対象にもならない。Samba の client はいくつかのエラーの status を
  無署名で受けるとされる (ソースは未確認)。署名を必須にするサーバーでは前から同じ挙動。見直す trigger (実サーバの capture) は
  `validateResponseSlice` のコメントと `docs/smb-protocol.md` に書いた
- 未確認: macOS SMBX・Windows・ksmbd の NAS が、署名した要求の応答 (ECHO・CHANGE_NOTIFY の非同期の最終応答・エラーを含む) を全部署名するか
  (Tier 3。実行はユーザーに委ねる)。MS-SMB2 §3.3.4.1.1 の条文は未照合 (docs/smb-protocol.md にもそう書いた。commit
  「perf(test): resource benchmark の応答に署名を付け、read を 8 MiB × 40 iteration にする (issue 165 の準備)」の message は未照合と書かずに引いている)。`close()` は TREE_DISCONNECT / LOGOFF の失敗を握るので、
  その 2 つの応答の署名は E2E でも見えていない
  → 条文は 2026-12-23 に照合した。署名した要求への応答に署名するのは SHOULD で、中間応答は除く (`docs/smb-protocol.md` の「署名した要求への応答」)
- 残り → [201](201-design-verify-final-session-setup-and-settle-protection-tier-once.md): 保護の段階を 1 回決める整理 (上の「構造」節)。
  転送の admit / commit が渡す policy が使われない形もそこに書いた
  → 201 で一部解消 (2026-12-10): connect の判定を `SMBSessionSetupOutcome` に、要求の行き先を `SMBPostAuthEnqueueTarget` にし、省略時の policy を外した。record の policy の寄せと接続前の枝の制限は 121 の候補 3 へ
- 164・165 の進捗と 201 の本文の反証レビュー (opus 1 体・read-only): 指摘 8 件 (P2 2・P3 6) を全部コードで確かめて直した
  (VALIDATE_NEGOTIATE の IOCTL が ENCRYPT_DATA で平文になる例外・使われない policy の正確な経路・`isAnonymous` を立てると匿名ログオンになる・
  包み直した数・§3.3.4.1.1 の未照合)。却下 0
- CI (2026-12-05、commit「fix(security): 資格情報つきの guest / null を全 dialect で断り、署名した要求の応答に署名を求める (issue 164・165)」を含む tip 49b829a):
  `bin/ci/verify-agent-push` が rc=0。Test・E2E・Performance が成功し、resource の regression gate は PASS (同じ runner で 20 組を交互に測り、
  基準は commit「perf(test): resource benchmark の応答に署名を付け、read を 8 MiB × 40 iteration にする (issue 165 の準備)」)。
  read_stream の throughput は今回 565.9 MiB/s・基準 552.9 MiB/s、write_stream は 340.5・336.9 MiB/s で、どちらも揺れの範囲
