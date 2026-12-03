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
