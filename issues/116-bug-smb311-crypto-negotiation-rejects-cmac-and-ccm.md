# 116 bug: SMB 3.1.1 の NEGOTIATE が、署名の context の無い応答と自分で提示した AES-128-CCM を拒否する

起票日: 2026-12-03
反証レビュー: 2026-12-03 に opus のサブエージェントで実施。指摘を下の本文へ反映した

## 概要

`SMBClient.connect()` は dialect 3.1.1 の NEGOTIATE 応答に対し、署名のアルゴリズムが AES-GMAC で、
cipher が無いか AES-128-GCM であることを要求し、外れたら `unsupported SMB 3.1.1 crypto negotiation` で
接続を失敗させる。一方で送る側と読む側は次のとおりで、両者が食い違っている:

- `SMBNegotiateCodec.encodeEncryptionData` は **AES-128-GCM と AES-128-CCM の 2 つを提示する**。
  サーバーが CCM を選ぶと、自分で提示したものを拒否して接続が落ちる。
- `SMBNegotiateCodec.encodeSigningData` は AES-GMAC だけを提示する。
- `SMBNegotiateCodec.decodeResponse` は SMB2_SIGNING_CAPABILITIES が応答に無いと `signingAlgorithm` を nil のままにする。
  nil は上の guard で拒否される。

- 応答の cipher が 0（共通の cipher が無い。MS-SMB2 3.2.5.2 では正しい応答で、SupportsEncryption を FALSE にする）でも、
  `decodeResponse` は `cipher = 0` を入れ、上の guard が拒否する。`SMBProbeResult.supportsEncryption` も `cipher != nil` なので 0 を「対応」と読む。
  0 を返す実サーバーがあるかは未確認

署名の context を返さないサーバー（署名アルゴリズムの交渉を実装していないサーバー）とは、3.1.1 を選ばれた時点で
接続できない。3.0.2 へ落として繋ぎ直す経路も無い（`authenticatedDialects` は固定で、NEGOTIATE は 1 回だけ）。
テストにこの guard を検査するものは無い（2026-12-03 に `Tests` を `unsupported SMB 3.1.1` / `aes128CCM` で grep して 0 件）。

## 仕様と対象のサーバー（2026-12-03 の反証レビューで確認）

- MS-SMB2 3.1.4.1: 「If Connection.Dialect is "3.1.1" and Connection.SigningAlgorithmId is not empty, the sender MUST use
  Connection.SigningAlgorithmId … Otherwise, the sender MUST use AES-128-CMAC」。context が無ければ AES-128-CMAC
  （https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-smb2/a3e9ea1e-53c8-4cff-94bd-d98fb20417c0 ）
- MS-SMB2 3.2.5.2: 受け取った SigningAlgorithms に提示していない値があればエラー（count≠1 もエラー）。cipher は
  「0 でなく、提示したものでもない」ときだけエラーで、0 なら暗号化なし
  （https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-smb2/3b29f3af-86f9-4962-8cf3-43471cb59363 ）
- 署名の context を返さないサーバー: MS-SMB2 の behavior note <17> / <125> によると、Windows 10 以前と Windows Server v20H2 以前
  （2016 / 2019 を含む）は送らず、処理もしない（note 本文は直接は開いていない。出典は learn.microsoft.com の Q&A 1643706）。
  Samba は 4.15 で署名アルゴリズムの交渉が入った。macOS SMBX と NAS は未確認
- CI の Samba は `ubuntu:24.04` の distro Samba（issue 095）で、署名の context を返すため、この経路は CI に現れない

## 文書のずれ

`docs/smb-protocol.md` の「NEGOTIATE（3.1.1）の negotiate contexts」は、提示する cipher を
AES-128-GCM / AES-256-GCM / AES-128-CCM、署名を AES-GMAC / AES-CMAC と書いているが、実装は上のとおり
AES-256 も AES-CMAC も提示していない。直すときに合わせる。

## 対応方針

1. 署名: 提示を [AES-GMAC, AES-CMAC] にし、応答が AES-CMAC か context 無しなら `SMBSessionSigningAlgorithm.aesCMAC` で続ける。
   `SMBNegotiateConstants` に `aesCMAC` (`0x0001`) の定数が無いので足す。
   3.1.1 の署名の鍵は algorithm に依らず label `SMBSigningKey`（`SMBCrypto.smb311SigningKey`）なので鍵導出は変えない
   （Linux 側の `AESCMAC.Context` 生成・使用パスも既存のままで動く見込み）。
   `signingLabel` は `logNegotiatePerf` のログの文字列で、鍵とは関係ない
2. cipher: CCM は既存の送受信の分岐（nonce 11 bytes、`AESCCM`）と `smb311EncryptionKey` / `smb311DecryptionKey` がそのまま使える。
   直すのは ① guard ② `connect()` の鍵導出の `result.cipher == aes128GCM` の条件（今は GCM のときしか鍵を作らない。guard だけ緩めると、
   CCM が選ばれても鍵が無いまま進む） ③ `encryptionAlgorithm = .aes128CCM` の設定、の 3 点
3. 受け入れるのは cipher ∈ {無し, 0, 提示したもの}、signing ∈ {無し, 提示したもの}。count≠1 と提示していない値はエラー。
   cipher=0 は暗号化なしとして扱い、`supportsEncryption` も 0 を false にする（`logNegotiatePerf` の `cipher == 0` 表示も必要なら整える）。
   なお `SMBNegotiateCodec.decodeResponse` は `SMBProbe.probe` も共用しているため、`count != 1` や重複コンテキストの厳格化を
   `decodeResponse` に置く（壊れた応答の probe も落とす）か `connect()` の検証に置くかは着手時に決める
4. テスト: unit で署名の context 無し・CMAC 選択・CCM 選択・cipher=0 の NEGOTIATE 応答を decode → connect の判定まで通す。
   `Tests/SMBeeTests/SMBeeTests.swift` の `testNegotiateRequestRoundTripShape` はリクエスト全体の hex 文字列を固定比較しているため、
   signing 候補を増やす際に更新する。
   E2E は Samba 4.15 以降の `server smb3 signing algorithms` / `server smb3 encryption algorithms`（値は `AES-128-CMAC` などの大文字）で
   CMAC / CCM を選ばせる profile を足す。CI の Samba のバージョンで使えるかは着手時に確かめる

## 関連ファイル

- `Sources/SMBee/SMBClient.swift` — `connect()` の 3.1.1 の guard・鍵導出・`logNegotiatePerf`
- `Sources/SMBee/SMBNegotiate.swift` — `SMBNegotiateConstants` / `encodeSigningData` / `encodeEncryptionData` / `decodeResponse`
- `Sources/SMBee/SMBSessionCrypto.swift` — `SMBSessionSigningAlgorithm` / `SMBSessionEncryptionAlgorithm`
- `Tests/SMBeeTests/SMBeeTests.swift` — `testNegotiateRequestRoundTripShape`
- `docs/smb-protocol.md`

## 出典

外部から受け取った一般的な SMB2/3 クライアントの点検リスト（2026-12-03。swift-smbee のコードは見ていない）の
「署名・暗号化のダイアレクト別切替」の項を、実装と照合して見つけた。

## 進捗

- [x] 仕様の該当節を確認（2026-12-03、反証レビュー）
- [x] 実装（commit「fix(negotiate): SMB 3.1.1 の CMAC 署名と CCM 暗号の交渉を受け入れる」）
  - 選択の判定を `SMB311CryptoNegotiation`（`Sources/SMBee/SMBNegotiate.swift`）に寄せた。提示の一覧
    （署名 [GMAC, CMAC]、cipher [GCM, CCM]）と受け入れの判定が同じ一覧を読む。`connect()` はその結果を使うだけ
  - 署名の context が無い応答は AES-128-CMAC（§3.1.4.1）。提示していない値はエラー。cipher が無い・0 なら暗号化なし
  - 3.1.1 の暗号の鍵は `result.supportsEncryption` のときに作る（GCM だけの条件を外した）。`supportsEncryption` は 0 を false にする
  - 方針 3 の置き場は `decodeResponse` にした: ENCRYPTION / SIGNING の count≠1 と、PREAUTH / ENCRYPTION / SIGNING の
    context の重複はエラー（§3.2.5.2 の MUST）。`SMBProbe.probe` も同じ応答で落ちる（壊れた応答を probe で通す理由が無いため）
  - `logNegotiatePerf` に `none(no-common-cipher)` / `none(no-encryption-context)` を足した
- [x] unit（Linux コンテナの swift 6.2 で `swift test --skip SMBeeE2ETests`: 910 件・25 skip・失敗 0、2026-12-03）
  - `SMBNegotiateValidationTests` に、提示した全組の受け入れ、提示していない値の拒否、count≠1 と重複の 7 例、cipher=0、
    `SMBSession.connect()` まで通して選ばれた署名・cipher・鍵の有無を見るテストを足した
  - 変異で赤を確認: ① 署名の context 無しを拒否に戻す → 2 本が赤 ② 鍵の導出を GCM だけに戻す → connect のテストの CCM の行が赤
    ③ 重複の検査を外す → 重複の 3 例だけが赤。どれも元に戻したことを cmp で確認した
  - SwiftLint `--strict`（変更したファイル）: 0 件。`make lint-analyze` はこの Mac に XCTest が無くテストのビルドで止まるので、
    CI の `swiftlint-analyze` job で見る
- [x] E2E の profile を 2 つ足した（`.github/workflows/e2e.yml` の matrix、`Tests/SMBeeTests/SMB311NegotiatedAlgorithmsE2ETests.swift`）
  - `smb311-cmac-signing`（最初は `smb311-no-signing-context` として足した。下の「CI の結果」）: Samba の署名を AES-128-CMAC だけにする。暗号化は off。
    暗号化した応答は署名を検証しない（`SMBClient.verifyResponseProtection` が `decryptedFromTransform` なら `.authenticatedEncryption` で返す）ので、CMAC の署名の検証を
    実サーバーで通すには暗号化を切る必要がある（レビューの指摘で暗号化ありの profile から分けた）
  - `smb311-ccm-encrypted`: Samba の cipher を AES-128-CCM だけにする
  - 手元では E2E を回していない（この Mac に XCTest が無い）。CI の E2E の結果で判定する。E2E に変異を当てた赤は未確認
- CI の結果（2026-12-04、commit「fix(negotiate): SMB 3.1.1 の CMAC 署名と CCM 暗号の交渉を受け入れる」の E2E run 47133688856）:
  - `smb311-ccm-encrypted` は通った
  - `smb311-no-signing-context` は落ちた。Samba 4.19.5 は署名を HMAC-SHA256 だけにすると、context を省くのではなく、
    代わりに使う CMAC も許可されていないとして NEGOTIATE を拒否する（smbd のログ:
    `SMB3 signing algorithm[1][AES-128-CMAC] on dialect[SMB3_11] not allowed by 'server smb3 signing algorithms' - NT_STATUS_INVALID_PARAMETER`）。
    起票時に書いた「Samba は共通のものが無いと context を省いて CMAC で署名する」は誤りだった
  - profile を `smb311-cmac-signing`（CMAC だけを許す）に作り直した。実サーバーで確かめられるのは「CMAC が選ばれたときの署名の検証」まで。
    **署名の context を返さないサーバーとの接続は実サーバーで未確認**（unit の `testSMB311ConnectUsesTheNegotiatedSigningAndCipher` だけ）。
    確かめるには Windows Server 2019 以前か Samba 4.15 より前が要る（issue 120 の NAS の互換表で扱える）
- [x] docs/smb-protocol.md の 3.1.1 の negotiate contexts を実装に合わせた。docs/testing.md に profile 2 つを書いた

### 反証レビュー（opus 2 本、2026-12-03）の扱い

- 採った: 暗号化ありの profile では CMAC の署名を検証していない（上の profile の分割）、count のテストが片側だけ
  （逆向きと重複の例を足し、重複の検査を実装に足した）
- 受け入れた変化: probe も count≠1 と重複で落ちるようになった（仕様の MUST。壊れた応答を返す実サーバーは未確認）
- 未実測: 署名の提示の順を [GMAC] から [GMAC, CMAC] にしたので、管理者が CMAC を優先に設定した Samba では CMAC が選ばれうる。
  どちらも提示したものなので接続は成り立つ
- 範囲の外: レビューが「3.1.1 の最後の SESSION_SETUP の応答の署名を検証していない」と指摘した（裏は未確認）。
  この issue の変更とは無関係なので、118（セキュリティの方針）の着手時に確かめる
