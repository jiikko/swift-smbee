# 201 (design): 最後の SESSION_SETUP 応答を検証し、保護の段階を接続の時点で 1 回決める (164・165 の残り)

起票日: 2026-12-05
関連: [164](164-security-smb311-credentialed-connect-accepts-guest-or-null-session.md), [165](165-security-signed-session-accepts-unsigned-response-without-signing-required.md), [121](../pending/121-refactor-smbsession-state-collaborators.md), [done/117](117-feat-aes256-cipher-negotiation.md), [169](169-chore-security-audit-low-findings-and-rejections.md)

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
- [121](../pending/121-refactor-smbsession-state-collaborators.md) (SMBSession の状態の分割) と範囲が重なるので、順番を決めてから始める。着手前に「段階 × 読み手」の表を作る

## 3. `SMBCredential.isAnonymous` が public な `var`

`Sources/SMBee/NTLM.swift` の `SMBCredential.isAnonymous` は public な `var` で、ユーザー名とパスワードのある値に true を立てると、
`NTLM.makeType3` が `makeAnonymousType3` を使うので資格情報は送られず、匿名ログオンになる。connect は `credential.isAnonymous` の枝を通るので、
164 の断りに掛からない (`negotiatedSecurity().isAnonymous` は true を返す)。立てられるのは呼び出し側だけで、ネットワークの攻撃者ではない (red team の P3)。
`public private(set)` にするかは公開 API の変更なので判断が要る。

## 進捗

- [x] §1 (2026-12-09、be6a9ab「fix(session): 3.1.1 は最後の SESSION_SETUP の応答に SIGNED を求め、SigningRequired なら署名も確かめる」):
  `SMBSession.verifyFinalSessionSetupResponse`。164 の guest / null の断りの後で、3.1.1 だけ SIGNED を求め、SigningRequired のときだけ MAC を照合する。
  AES-256 の cipher では MAC だけ飛ばす (L が Windows で未確認。SIGNED は確かめる)。変異 6 本 (SIGNED の検査・順序・SigningRequired の条件・AES-256 の例外を外す / SIGNED の前へ動かす・MAC の照合) が全部赤
  - E2E (Linux container、Samba): smb311-signing-required・smb311-encrypted-required・smb311-aes256-encrypted・smb311-cmac-signing・smb302-encrypted-required・guest が緑。
    smb311-signing-optional (signing auto) も `SMBSessionProtectionE2ETests` 3 本が緑で、Samba は署名を求めないときもこの応答に SIGNED を立てる。
    signing-required では MAC の照合が Samba で通った (AES-128 と cipher なし)。Windows・macOS SMBX は測っていない
  - 匿名・guest の扱いは測らずに決めた: 匿名は鍵が無く照合の前に返り、SIGNED の印だけを見ても中間者が立てられるので守りにならない。資格情報つきの guest / null は 164 が先に断る
  - 反証レビュー (opus、2026-12-09): P1 なし
    - P2 (確かめた): 実サーバが SIGNED を立てるかは unit で分からない → 上の E2E で Samba の 7 プロファイルを通した
    - P3 (直した): AES-256 の例外を SIGNED の検査の前へ動かす変異が緑だった → AES-256 で SIGNED が無い応答を断るテストを足した (その変異で赤)
    - P3 (直した): 3.0.x を確かめない理由のコメントが、ENCRYPT_DATA を消すと VALIDATE_NEGOTIATE が平文で送られる例外を落としていた。`installSessionKeys` のコメントと docs/smb-protocol.md の AES-256 の段落が「cipher があれば照合しない」のままだった
    - P3 (記録): SIGNED が無いと `protocolError`、MAC が合わないと応答ごとの検査と同じ `SMBCodecError.invalidValue("SMB signature verification failed")` で、呼び出し側は接続時の改ざんと区別できない。どちらも再試行されないので直していない
    - 壊せなかったもの: MAC を計算するバイト列 (受け取ったフレームそのまま)・鍵 (最後の要求までの preauth hash)・署名の algorithm・SESSION_SETUP を組む経路が connect の 2 か所だけであること・dialect / SIGNING_REQUIRED / cipher を偽る回避 (preauth hash に入るので鍵がずれる)
- [x] §2 の安い 3 つ (2026-12-10): `demuxedWireTransaction` の `responseProtectionPolicy` の省略時の値を外した (NEGOTIATE・SESSION_SETUP は
  `unsignedWireTransaction` が `.sessionDefault` を明示する)。`enqueuePostAuthRequest` の policy と transfer の ticket を `SMBPostAuthEnqueueTarget`
  (`.request(policy)` / `.transfer(ticket)`) 1 つにし、読まれない `SMBQueuedPostAuthRequest.responseProtectionPolicy` と、transfer が渡して誰も読まない policy を消した。
  connect の判定を `SMBSessionSetupOutcome` (anonymous / mappedToGuestOrNull / keyed) にし、`requireEncryptionKeyIfDemanded` の呼び出しを 3 か所から 1 か所にした
  (順は前と同じ: 暗号の方針の断り → guest / null の断り)。その呼び出しを keyed の枝だけに移す変異で 2 本が赤 (`testRequireEncryptionRejectsEveryPlaintextOutcome`・`testAnonymousSessionSetupEncryptDataFailsClosed`)。
  匿名で暗号の方針に断られたとき、資格情報を手放すのが deinit まで遅れる (匿名なので秘密は無い)
- [x] §3 (2026-12-10): connect の入口で、`isAnonymous` が true で username・password・NT hash のどれかを持つ資格情報を、何も送る前に断る
  (`SMBCodecError.invalidValue`)。`.anonymous` に名前を足す向き・資格情報に印を立てる向きの 4 通りをテストし、断りを外す変異で赤。docs/api-stability.md の Breaking changes に行を足した
- [x] §2・§3 の反証レビュー (opus、2026-12-10): P1・P2 なし。断りの順と error の型・鍵を入れる結果・transfer と request の振り分け・各呼び出し元の policy・正当な経路 (CLI・API・再接続・provider) が新しい断りに当たる場面は壊せなかった
  - P3 (直した): 匿名で暗号の方針に断られたとき資格情報を手放すのが遅れていた → 認証の結果を決めた直後に、どの結果でも手放す
  - P3 (直した): 入口の断りが domain を見ず、`.anonymous` に domain を足すと NEGOTIATE (Type1) に平文で載った → domain も断る (外す変異で赤)
  - E2E (Samba): smb311-signing-required・smb302-encrypted-required・guest が緑 (9fe50b0)
- [x] rule-harvest の代わりに機械で止めた: release でだけ走る計測のテストの script が client の要求の並びに追従しないこと (202 の反証の P1) を、
  `SMBeeResourcePerformanceTests.testResourceScriptsMatchTheClientRequestSequence` が debug でも 1 回流して止める (read の CREATE から大きさを外す変異で赤)

## 決定 (2026-12-09、opus の反証 1 体の後)

- §2: 安く閉じられる 3 つを今やる: `demuxedWireTransaction` の `responseProtectionPolicy` から `.sessionDefault` の省略時の値を外す
  (呼び出し元 4 か所が policy を書き忘れると compile が止める)、書かれるだけで読まれない `SMBQueuedPostAuthRequest.responseProtectionPolicy` を消す、
  connect の匿名・guest / null・鍵ありの判定を 1 つの関数にまとめる。record の policy を表の操作に寄せる作業と接続前の枝の制限
  (テストの `SMBSession(signingKey:)` を最大 150 前後直す) は、121 の候補 3 か、送信の経路・transfer の engine に機能を足すときに回す
  - 反証が確かめた今の状態: 要求を誤った policy で登録する production の経路は無い (非転送は `enqueuePostAuthRequest` が record に、
    転送は `transitionTransferRequest(.beginPreparing)` が `security.responseProtectionPolicy` を入れ、鍵が変わるのは connect の中だけ)
- §3: `public private(set)` にしない。0.1 の source 互換 (docs/api-stability.md) に掛かり、`.anonymous` に username を足す逆向きは塞げない。
  connect の入口で、匿名の印と username・password・NT hash が同時にある資格情報を断る (API は変えない)。資格情報の表し方の作り直しは
  [063](../pending/063-api-credential-password-deprecation.md) に任せる

## 完了 (2026-12-10)

§1 (3.1.1 の最後の SESSION_SETUP の応答に SIGNED を求め、SigningRequired なら署名を確かめる)・§2 の安い 3 つ・§3 (匿名の印と名前・秘密・domain を併せ持つ資格情報を断る) を入れた。
残りの §2 (record の policy を表の操作へ寄せる・接続前の枝の制限) は 121 の候補 3 へ移した。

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
