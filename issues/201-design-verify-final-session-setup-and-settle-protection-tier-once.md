# 201 (design): 最後の SESSION_SETUP 応答を検証し、保護の段階を接続の時点で 1 回決める (164・165 の残り)

起票日: 2026-12-05
関連: [164](done/164-security-smb311-credentialed-connect-accepts-guest-or-null-session.md), [165](done/165-security-signed-session-accepts-unsigned-response-without-signing-required.md), [121](121-refactor-smbsession-state-collaborators.md), [done/117](done/117-feat-aes256-cipher-negotiation.md), [169](169-chore-security-audit-low-findings-and-rejections.md)

## 概要

164・165 (2026-12-05) で、資格情報つきの接続が guest / null になったら dialect に関わらず断ることと、署名して送った要求の最終応答に
署名か AEAD を求めることを入れた。両 issue が「あわせて決める」「構造」として残した点と、その作業の反証レビューと、実装をわざと壊してテストが落ちるかを確かめた作業で見つかった点をここへ移す。

## 1. 最後の SESSION_SETUP 応答の署名を検証するか (判断が要る)

- 今はどの dialect でも最後の SESSION_SETUP 応答の署名を検証しない (`sendPreauthRequest` → `unsignedWireTransaction`、policy は `.sessionDefault`)。
  3.0.x の VALIDATE_NEGOTIATE が確かめるのは NEGOTIATE の値で、SessionFlags は見ない
- 164 の断りの後に残る影響: 中間者が IS_GUEST / IS_NULL を立てると接続が失敗する (DoS)。ENCRYPT_DATA を立てたときに失敗するのは、
  session に暗号の鍵が無いときだけ (`requireEncryptionKeyIfDemanded`)。ENCRYPT_DATA を消しても、`sendSigned` は暗号の鍵がある限り
  暗号化するので、ほかの要求は平文にならない (bypass 観点の red team が確かめた)。例外は 3.0.x の VALIDATE_NEGOTIATE の IOCTL で、
  暗号化するかを ENCRYPT_DATA で決める (`SMBSession.connect` の `encrypt` と `sendValidateNegotiateSigned`) ので、署名だけの平文で送る
  (中身は NEGOTIATE の値)
- MS-SMB2 §3.2.5.3.1 は 3.1.1 の client に最後の応答の署名の検証を求める (red team の指摘。条文の文面は未照合)
- 検証するなら done/117 の「AES-256 を合意したときの署名の鍵の L を 128 にした。Windows との一致は未確認」に当たる。先に Windows Server 2022 以降で
  L を確かめるか、AES-256 のときだけ検証を飛ばす例外を外す条件をコードの直近に書く

## 2. 保護の段階を 1 回決めて値で持つ (165 の「構造」節・164 の connect の判定)

- `connect` の guest / null / 匿名の判定は if が並び、`requireEncryptionKeyIfDemanded` を 3 か所 (匿名・guest / null・鍵あり) で呼ぶ。出口を enum を返す 1 つの判定にまとめる
- 要求ごとの `SMBResponseProtectionPolicy` を、要求を登録する箇所ごとに `security.responseProtectionPolicy` から読んでいる
  (`signedWireTransaction`・`longPollDemuxedWireTransaction`・`transitionTransferRequest(.beginPreparing)`・`admitReadTransferRequest`・
  `commitWriteTransferRequest`。VALIDATE_NEGOTIATE は明示)。読み忘れた箇所は `.sessionDefault` のまま通る
- 165 で実装をわざと壊して確かめたときに見つかった形: 接続済みの session の transfer は `transitionTransferRequest(.beginPreparing)` が作る記録の値を使い、
  `admitReadTransferRequest` / `commitWriteTransferRequest` が `enqueuePostAuthRequest` に渡す値は使われない (`SMBQueuedPostAuthRequest.responseProtectionPolicy`
  に入るだけで、それを読む箇所が無い。sender loop は `activeRecord.responseProtectionPolicy` から `SMBPendingResponse` を作る)。
  その 2 か所を `.sessionDefault` に変えても reject のテストは緑で、`transitionTransferRequest` の 1 か所を変えると READ と WRITE の
  reject のテストが赤になった。`postAuthActive` が false の枝は `enqueuePostAuthRequest` を呼ばず、`registerPendingResponse` へ別の引数で policy を渡す
- テストが接続前の枝を試してしまう形 (165 の作業中に踏んだ。最初に書いた reject のテストは、connect も `installSenderLoopStateForTesting` も通さずに
  `SMBSession(signingKey:)` で session を作ったので、`postAuthActive` が false のまま `registerPendingResponse` の枝を通り、接続済みの経路の退行を見ていなかった)。
  `signingKey:` を渡すのはテストだけで、production の `SMBSession(` の 5 か所 (`SMBClientAPI.swift`・`SMBClientSession.swift`) はどれも渡さない。
  構造で止める案: 接続前の枝 (`signedWireTransaction` の `if postAuthActive` の else) を通れるのを NEGOTIATE と SESSION_SETUP に限り、ほかのコマンドは throw する。
  READ / WRITE の転送の else (`commitWriteTransferRequest`・`admitReadTransferRequest` の `registerPendingResponse`) は production から届かない見込み
  (転送には tree が要り、tree connect は認証の後。呼び出し元を読んだだけで、その枝を壊してテストが落ちるかは確かめていない) なので消す。
  費用: テストの `SMBSession(` は 271 か所・32 ファイルで、`installSenderLoopStateForTesting` は 105 か所。断りを入れると落ちるテストは未計数 (粗い見積もりで最大 150 前後)。
  `installSenderLoopStateForTesting` を兼ねる共通の factory に寄せる。この節の作業と一緒に決める
  (rule-harvest 2026-12-05: この罠を docs/testing.md に書く案は、121・201 で枝が変わると古くなり、テストを書く人が読む場所でもないので却下した。opus 3 体・sonnet 2 体の反証レビューの結論)
- [121](121-refactor-smbsession-state-collaborators.md) (SMBSession の状態の分割) と範囲が重なるので、順番を決めてから始める。着手前に「段階 × 読み手」の表を作る

## 3. `SMBCredential.isAnonymous` が public な `var`

`Sources/SMBee/NTLM.swift` の `SMBCredential.isAnonymous` は public な `var` で、ユーザー名とパスワードのある値に true を立てると、
`NTLM.makeType3` が `makeAnonymousType3` を使うので資格情報は送られず、匿名ログオンになる。connect は `credential.isAnonymous` の枝を通るので、
164 の断りに掛からない (`negotiatedSecurity().isAnonymous` は true を返す)。立てられるのは呼び出し側だけで、ネットワークの攻撃者ではない (red team の P3)。
`public private(set)` にするかは公開 API の変更なので判断が要る。

## 関連ファイル

- `Sources/SMBee/SMBClient.swift`: `SMBSession.connect`・`validateResponseSlice`・`transitionTransferRequest`・`enqueuePostAuthRequest`
- `Sources/SMBee/SMBSessionCrypto.swift`: `responseProtectionPolicy`・`installSessionKeys`
- `Sources/SMBee/NTLM.swift`: `SMBCredential`

## ユーザー決定 (2026-12-06): §1 は (a) 条文どおり

- 3.1.1 では、最後の SESSION_SETUP 応答に SMB2_FLAGS_SIGNED が無ければ error を返す ([MS-SMB2 §3.2.5.3.1](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-smb2/7fd079ca-17e6-4f02-8449-46b606ea289c))。AES-256 のときもこの検査は飛ばさない (鍵に依らない)
- MAC の検証は Session.SigningRequired のときだけ行う ([§3.2.5.1.3](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-smb2/36172e53-ac81-48fb-b2e3-caa3761b9157))
- 匿名・guest の扱いは、samba-compat の guest の job で Samba が最後の応答に署名するかを先に採ってから決める。資格情報つきで IS_GUEST が来たときの検査の順は、164 の判定 (`protocolError` / `securityPolicyNotMet`) を先に置き、error の型を変えない
- 3.0.x は検証しない。理由は「残る影響が DoS だけ」と書く (「VALIDATE_NEGOTIATE がある」は理由にならない: VALIDATE_NEGOTIATE は SessionFlags を見ない)

本文の「MS-SMB2 §3.2.5.3.1 は 3.1.1 の client に最後の応答の署名の検証を求める (条文の文面は未照合)」は、opus の反証レビュー (2026-12-06) が条文と照合して誤りと分かった。条文が求めるのは SIGNED のフラグの検査だけ。
