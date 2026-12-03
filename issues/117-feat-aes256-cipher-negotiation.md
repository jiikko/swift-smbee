# 117 feat: SMB 3.1.1 で AES-256-GCM / AES-256-CCM を交渉できるようにする

起票日: 2026-12-03
反証レビュー: 未実施（5h 枠の都合でリセット後に回す）

## 概要

`SMBNegotiateCodec.encodeEncryptionData` が提示する cipher は AES-128-GCM と AES-128-CCM だけで、
`SMBSessionEncryptionAlgorithm` にも 256 bit の case が無い（定数 `SMBNegotiateConstants.aes256GCM` だけは在る）。
サーバー側で 256 bit の cipher だけを許す設定（Windows Server の `EncryptionCiphers` など。既定ではない）だと、
共通の cipher が無く、暗号化が必須の share に繋げない。

## 対応方針（着手時に確かめること込み）

- 3.1.1 の cipher が AES-256 のとき、鍵導出の長さ (L) が 256 になり、session key の扱いが変わる（MS-SMB2 の鍵導出の節を引いてから実装する）
- 提示の順序（128 を先に置くか）を決める。性能は 128 と大差ない見込みだが未実測
- 116 の後に着手する（同じ guard と提示の関数を触る）
- テスト: 鍵導出は仕様の test vector があれば unit で固定。E2E は Samba で 256 bit だけを許す profile を足せるか調べる

## 優先度

低〜中。既定の設定で困るサーバーは知られていない。116 の方が先。

## 関連ファイル

- `Sources/SMBee/SMBNegotiate.swift` — `encodeEncryptionData`
- `Sources/SMBee/SMBSessionCrypto.swift` — `SMBSessionEncryptionAlgorithm`
- `Sources/SMBee/SMBCrypto.swift` — 鍵導出

## 出典

116 と同じ外部の点検リスト。
