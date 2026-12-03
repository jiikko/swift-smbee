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
- [ ] 実装
- [ ] unit / E2E
- [ ] docs/smb-protocol.md を実装に合わせる
