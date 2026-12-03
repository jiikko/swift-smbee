# 117 feat: SMB 3.1.1 で AES-256-GCM / AES-256-CCM を交渉できるようにする

起票日: 2026-12-03
反証レビュー: 2026-12-03 に opus のサブエージェントで実施。指摘を下の本文へ反映した

## 概要

`SMBNegotiateCodec.encodeEncryptionData` が提示する cipher は AES-128-GCM と AES-128-CCM だけで、
`SMBSessionEncryptionAlgorithm` にも 256 bit の case が無い（定数 `SMBNegotiateConstants.aes256GCM` だけは在る）。
サーバー側で 256 bit の cipher だけを許す設定（Windows Server の `EncryptionCiphers` など。既定ではない）だと、
共通の cipher が無い。このときサーバーは Ciphers[0]=0 を返す（MS-SMB2 3.3.5.4）。今は 0 を guard が拒否するので、
暗号化が必須でない share も含めて接続全体が失敗する（0 の受け入れは 116 で直す。116 の後は暗号化なしで繋がり、
暗号化が必須の share だけが失敗する）。Windows Server 2022 / Windows 11 以降では `Set-SmbServerConfiguration -EncryptionCiphers` で設定可能。

## 対応方針（着手時に確かめること込み）

- 鍵導出（反証レビューが引いた条文。着手時に読み直す）:
  - AES-256 のとき、Encryption / Decryption の鍵の導出元を Session.FullSessionKey にする（3.2.5.3.1）。NTLM では 16 byte の
    ExportedSessionKey のままでよい。32 byte になるのは Kerberos（MS-KILE 3.1.1.2）
  - KDF の L は Connection.CipherId で決まり、AES-256 なら 256（3.1.4.2）。16 byte の signing 鍵にも L=256 を入れるか
    （先頭 16 byte を使うか、`SigningKey` だけ `L=128` か）は、着手時に MS-SMB2 3.1.4.2 / 3.2.5.3.1 の原文突き合わせと
    E2E で必ず最終確認する。今の `SMBCrypto.sp800108CounterModeHMACSHA256` は L を出力長から作るので、L を別の引数に分ける
- 直す箇所:
  - `AESCCM` は `validate` が 16 byte 固定であるだけでなく、`AESCCM.swift` の非 CommonCrypto フォールバック（`sealFallback` / `openFallback` 等）が
    `AESCMAC.swift` の `AES128` 実装に直結している（Apple の CommonCrypto パスは `operationKey.count` 渡し、Linux 通常ビルドの
    `AESCCMCryptoExtras` は 11 byte nonce かつ `SymmetricKey` 経由）。AES-256-CCM をサポートするならフォールバック経路の 256 bit 鍵対応も必要
  - AES-256-CCM の定数 (0x0003) の追加、`SMBSessionEncryptionAlgorithm` への case 追加
  - `SMBClient.swift` の暗号化・復号で nonce 長を `== .aes128GCM` で決めている 2 か所、および `logNegotiatePerf` と `decryptTransform` の perf ログ文字列
    （現状は `== .aes128CCM ? "ccm" : "gcm"` の 2 択）
- 提示の順序（128 を先に置くか）は `docs/smb-protocol.md` の記載（現在 `AES-128-GCM / AES-256-GCM / AES-128-CCM` の順）と合わせて決める。
  なおサーバーがどの cipher を選ぶかは実装次第（3.3.5.4）で、提示の順で選ばれる保証は無い
- 116 の後に着手する（同じ guard と提示の関数を触り、`SMBeeTests.swift` の `testNegotiateRequestRoundTripShape` も同様に更新対象になる）
- テスト: 鍵導出は仕様の test vector があれば unit で固定。E2E は Samba 4.15+ の `server smb3 encryption algorithms = AES-256-GCM, AES-256-CCM` で
  256 bit だけを許す profile を足せるか確認する（`ubuntu:24.04` の Samba バージョンで動作確認）

## 優先度

低〜中。既定の設定で困るサーバーは知られていない。116 の方が先。

## 関連ファイル

- `Sources/SMBee/SMBNegotiate.swift` — `encodeEncryptionData`
- `Sources/SMBee/SMBSessionCrypto.swift` — `SMBSessionEncryptionAlgorithm`
- `Sources/SMBee/SMBCrypto.swift` — 鍵導出 (`sp800108CounterModeHMACSHA256`)
- `Sources/SMBee/AESCCM.swift` — `validate` および `AES128` 依存のフォールバック経路
- `Sources/SMBee/AESCMAC.swift` — `AES128` 実装
- `Sources/SMBee/SMBClient.swift` — `connect()` の鍵導出、暗号化・復号の nonce 長、perf ログ
- `docs/smb-protocol.md`

## 出典

116 と同じ外部の点検リスト。

## 進捗

- [x] 実装（2026-12-04）
  - 提示の一覧を [AES-128-GCM, AES-128-CCM, AES-256-GCM, AES-256-CCM] にした（Windows のクライアントと同じ順。128 を先に置く）。
    `SMBSessionEncryptionAlgorithm` に AES-256 の 2 つと、`mode`（CCM / GCM）・`keyLength`・`nonceLength`・`logLabel`・`init?(wireValue:)` を足し、
    `SMBClient` の暗号化・復号・perf ログの 2 択の分岐をそれに置き換えた。定数 `SMBNegotiateConstants.aes256CCM`（0x0003）を足した
  - 鍵導出: 暗号・復号の鍵の長さを cipher の `keyLength` にした（AES-256 は 32 byte。`sp800108CounterModeHMACSHA256` は L を出力長から作るので L=256 になる。
    L を別の引数に分ける案は採らなかった）。署名の鍵は cipher に依らず 16 byte（L=128）
  - 署名の鍵の L の決め方: MS-SMB2 §3.1.4.2 は「CipherId が AES-256 なら L=256」とだけ書き、署名の鍵を除くとは書いていない。
    一方 Samba（`libcli/smb/smb2_signing.c` の `smb2_signing_key_sign_create`）は署名の鍵を常に 16 byte で導出し、AES-256 の暗号の鍵だけを 32 byte にする。
    L=128 にした。ただし反証レビュー（下）で、Samba の L が 128 だというのは関数 1 つ分を読まずにした推測で、Linux の cifs は AES-256 なら署名の鍵も L=256 にすると分かった。
    **Windows との一致は未確認の前提**。cipher があると認証の後の要求は全部 transform で包み、最後の SESSION_SETUP の応答の署名も検証しないので、
    この鍵は今は wire で使われない（E2E はどちらの L でも通る）。署名の鍵を使う経路を足すときに Windows Server 2022 以降で確かめる（issue 120）
  - 導出元: §3.2.5.3.1 は AES-256 で FullSessionKey を使う。SMBee は NTLM だけで、exported session key は常に 16 byte なので
    SessionKey と同じ値。Kerberos を足すときは 32 byte の鍵を FullSessionKey として渡す必要がある
  - `AESCCM` の pure Swift のフォールバックの `AES128` を `AESBlockCipher` にして、16 / 32 byte の鍵を受ける（FIPS-197 の鍵の展開を Nk=4 / 8 で一般化）。
    `AESCCM.validate` も 32 byte を受ける。Apple の CommonCrypto と Linux の CryptoExtras はもとから鍵の長さを渡しているだけ
- [x] unit（Linux コンテナの swift 6.2 で `swift test --skip SMBeeE2ETests`: 915 件・28 skip（E2E）・失敗 0。レビューの対応の後に回し直した）
  - `AESBlockCipher`: FIPS-197 Appendix C.1 / C.3
  - AES-256-CCM: Wycheproof `aes_ccm_test.json`（C2SP/wycheproof の testvectors_v1）の tcId 334 / 336（鍵 256 bit・nonce 11 byte・tag 16 byte）を、
    選ばれる backend・フォールバック・CryptoExtras の 3 つで
  - KDF の L=256: Python の hmac / hashlib で計算した値（同じ計算で既存の 16 byte の値も一致することを確認）
  - `SMBTransformCipherTests`: 4 つの cipher のそれぞれで、送る transform を相手側（swift-crypto の AES-GCM と `AESCCM`）で開け、
    相手側で封じた応答を `SMBSession` が開けること。nonce の使わない byte が 0 であること
  - 交渉: AES-256 の 2 つの受け入れ、connect で鍵の長さが 32 になること、要求の hex
  - 変異で赤を確認: 鍵の展開の Nk=8 の SubWord を外す → FIPS-197・Wycheproof / 鍵の長さを 16 に固定 → connect のテスト /
    GCM の nonce を 11 に → 送受信のテスト / 提示から AES-256 を外す → 交渉のテスト。どれも元に戻したことを cmp で確認した
- [x] E2E: `smb311-aes256-encrypted`（Samba が AES-256-GCM だけを許す）と `SMB311NegotiatedAlgorithmsE2ETests.testSMB311AES256EncryptionRoundTrip` を足した。
  手元では回せない（XCTest が無い）ので CI で判定する。レビューの後に `smb311-aes256-ccm-encrypted`（AES-256-CCM だけ）と
  `testSMB311AES256CCMEncryptionRoundTrip` も足した（unit の `SMBTransformCipherTests` の CCM の相手側は検査対象と同じ `AESCCM` なので、実サーバーとの照合はこれだけ）
- [x] docs: `docs/smb-protocol.md` の提示の順と鍵導出、`docs/testing.md` の profile、`docs/architecture.md` の CCM の backend

## 反証レビュー（2026-12-04、opus のサブエージェント・read-only）

P1 は 0 件。P2 が 1 件、P3 が 5 件。対応 3 件・記録 3 件。

- P2-1（対応）: 署名の鍵の L=128 を「Samba に合わせた」と断定していた。上の「署名の鍵の L の決め方」と `docs/smb-protocol.md`・
  `SMBSession.connect` のコメントを、未確認の前提と確かめる時機に書き直した
- P3-1（対応）: AES-256-CCM の E2E が無かった → `smb311-aes256-ccm-encrypted` を足した
- P3-4（対応）: `AESCCMCryptoExtras.swift` のコメントが「SMB 3.0.2 の nonce」と書いていた → 3.0.x と 3.1.1 の CCM に直した。
  `docs/architecture.md` の「CryptoExtras（Linux）」は 11 byte の nonce のときだけという指摘で、SMB の CCM は常に 11 byte なので直していない
- P3-2（記録）: unit は session の鍵の長さだけを見て、値を見ない。値の退行は E2E（GCM・CCM の 2 本）が捕まえる。
  unit で値まで見るには fake の preauth hash から期待値を作る道具が要り、今回は足していない
- P3-3（記録）: 公開の `SMBCrypto.smb311EncryptionKey/DecryptionKey` の `length` は省略すると 16 になる。省略値を外すと既存の呼び出し元の
  ソースが壊れるので変えていない。`SMBCrypto` は `docs/api-stability.md` で 1.0 まで provisional な低レベル API。SMBee の中の呼び出しは全部 `keyLength` を渡している
- P3-5（記録）: cipher の id 0x0003 / 0x0004 を新しく提示する。仕様どおりのサーバーは知らない id を無視するが、NAS の firmware や macOS SMBX の反応は
  未確認。issue 120 の互換性の表で見る
