# 116 bug: SMB 3.1.1 の NEGOTIATE が、署名の context の無い応答と自分で提示した AES-128-CCM を拒否する

起票日: 2026-12-03
反証レビュー: 未実施（5h 枠の都合でリセット後に回す。済むまで「反証されていない仕様」として扱う）

## 概要

`SMBClient.connect()` は dialect 3.1.1 の NEGOTIATE 応答に対し、署名のアルゴリズムが AES-GMAC で、
cipher が無いか AES-128-GCM であることを要求し、外れたら `unsupported SMB 3.1.1 crypto negotiation` で
接続を失敗させる。一方で送る側と読む側は次のとおりで、両者が食い違っている:

- `SMBNegotiateCodec.encodeEncryptionData` は **AES-128-GCM と AES-128-CCM の 2 つを提示する**。
  サーバーが CCM を選ぶと、自分で提示したものを拒否して接続が落ちる。
- `SMBNegotiateCodec.encodeSigningData` は AES-GMAC だけを提示する。
- `SMBNegotiateCodec.decodeResponse` は SMB2_SIGNING_CAPABILITIES が応答に無いと `signingAlgorithm` を nil のままにする。
  nil は上の guard で拒否される。

署名の context を返さないサーバー（署名アルゴリズムの交渉を実装していないサーバー）とは、3.1.1 を選ばれた時点で
接続できない。3.0.2 へ落として繋ぎ直す経路も無い。

## 未確認の前提（着手時に条文・実機で確かめる）

- MS-SMB2 で、3.1.1 の応答に SMB2_SIGNING_CAPABILITIES が無いときクライアントは AES-CMAC を使う、という規定（該当の節番号を引く）
- 署名の context を返さないサーバーの範囲。記憶では、署名アルゴリズムの交渉は 2021 年ごろの追加で、
  Windows Server 2019 / Windows 10 と Samba 4.15 より前は返さない。未確認
- CI の Samba は `ubuntu:24.04` の distro Samba（issue 095）で、署名の context を返すため、この経路は CI に現れない

## 文書のずれ

`docs/smb-protocol.md` の「NEGOTIATE（3.1.1）の negotiate contexts」は、提示する cipher を
AES-128-GCM / AES-256-GCM / AES-128-CCM、署名を AES-GMAC / AES-CMAC と書いているが、実装は上のとおり
AES-256 も AES-CMAC も提示していない。直すときに合わせる。

## 対応方針

1. 署名: 提示を [AES-GMAC, AES-CMAC] にし、応答が AES-CMAC か context 無しなら `SMBSessionSigningAlgorithm.aesCMAC` で続ける
   （3.1.1 の鍵導出は preauth hash を使うまま。label は今の `signingLabel` の分岐を見直す）
2. cipher: CCM を選ばれたら 3.1.1 の CCM（nonce 11 bytes）で動かすか、動かさないなら CCM を提示しない。どちらかに揃える
3. 拒否は「提示していないものが返った」場合だけに絞る
4. テスト: unit で署名の context 無し・CMAC 選択・CCM 選択の NEGOTIATE 応答を decode → connect の判定まで通す。
   E2E は Samba の設定（`server smb3 signing algorithms` / `server smb encryption algorithms` のような項目。名前と有無は未確認）で
   CMAC / CCM を選ばせる profile を足せるか調べる

## 関連ファイル

- `Sources/SMBee/SMBClient.swift` — `connect()` の 3.1.1 の guard
- `Sources/SMBee/SMBNegotiate.swift` — `encodeSigningData` / `encodeEncryptionData` / `decodeResponse`
- `Sources/SMBee/SMBSessionCrypto.swift` — `SMBSessionSigningAlgorithm` / `SMBSessionEncryptionAlgorithm`
- `docs/smb-protocol.md`

## 出典

外部から受け取った一般的な SMB2/3 クライアントの点検リスト（2026-12-03。swift-smbee のコードは見ていない）の
「署名・暗号化のダイアレクト別切替」の項を、実装と照合して見つけた。

## 進捗

- [ ] 仕様の該当節を確認
- [ ] 実装
- [ ] unit / E2E
- [ ] docs/smb-protocol.md を実装に合わせる
