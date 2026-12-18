# 311 (risk): Ubuntu の Samba が AES-128-GMAC の署名を外した (CVE-2026-126983)。SMBee が GMAC を提案し続けてよいかと、実サーバでの GMAC の検証が無くなった件

起票日: 2026-12-18

## 概要

2026-12-18 から、CI の E2E が 4 つの profile (smb311-ccm-encrypted・smb311-aes256-encrypted・smb311-aes256-ccm-encrypted・
smb311-signing-optional) の `SMBeeE2ETests.testProbeNegotiatesExpectedProfile` で落ちた。交渉した署名の方式が 1 (AES-CMAC) で、期待は 2 (AES-GMAC)。
コードの変更とは関係が無い。CI が apt で入れる Ubuntu noble の samba が `2:4.19.5+dfsg-4ubuntu9.10` (通った run: e2e 50209985541) から
`9.12` (落ちた run: e2e 50222551168) に上がり、9.12 の changelog に次がある:

> SECURITY UPDATE: AES-128-GMAC signing nonce reuse (CVE-2026-126983) …
> libcli/smb: don't offer AES-128-GMAC signing anymore … remove the AES-128-GMAC signing implementation …
> rename SMB2_SIGNING_AES128_GMAC to SMB2_SIGNING_AES128_GMAC_BROKEN

(出典: `https://changelogs.ubuntu.com/changelogs/pool/main/s/samba/samba_4.19.5+dfsg-4ubuntu9.12/changelog`、2026-12-18 に取得)

## 決めること

1. **SMBee が SMB 3.1.1 の NEGOTIATE で GMAC を提案し続けてよいか** (起票の時点の `SMB311CryptoNegotiation.offeredSigningAlgorithms` は `[.aesGMAC, .aesCMAC]`)。→ 下の「決定」で CMAC だけにした
   - SMBee の送る側: GMAC の nonce は MessageId と送り手・CANCEL の flag (`SMBSessionCrypto.gmacNonce`)。CANCEL は元の MessageId を使い
     (`SMB2Cancel` の doc)、Samba が直した「async の CANCEL を MessageId 0 で送る」形は持たない。要求の MessageId は 1 回しか使わないので、
     送る側の nonce は重ならない (コードを読んだ範囲。重ならないことを確かめるテストがあるかは未確認)
   - 受ける側: 同じ署名の鍵は両方向で使う。サーバが同じ MessageId の interim (STATUS_PENDING) と final を GMAC で署名すると、サーバ側で nonce が重なる。
     GMAC は nonce が重なると認証の鍵 (H) が漏れ、同じ鍵で署名する要求も偽造できる。advisory はこの形を挙げていない (下の「確かめたこと」の 1)
   - Samba の判断 (GMAC を外す) に揃えるなら、提案を `[.aesCMAC]` にする。Windows のサーバでの交渉と性能 (CMAC は GMAC より遅い) への影響を測ってから決める
2. **実サーバでの GMAC の検証をどうするか**。新しい Samba は GMAC を交渉しないので、E2E で GMAC の経路を通す profile が無くなった
   (docs/testing.md は「3.1.1 の GMAC signing-only path を通す」と書いていた)。GMAC を残すなら、古い samba を固定した profile を作るか、
   unit の検証 (NIST の test vector) だけにするかを決める

## 確かめたこと (2026-12-18)

### 1. CVE-2026-126983 の中身 (Samba の advisory: https://www.samba.org/samba/security/CVE-2026-126983.html 。要の文は curl で取って確かめた)

- GMAC の nonce は MessageId から作る。MessageId が一意なのは connection の中だけ。nonce が重なると GHASH の鍵が漏れ、
  MITM の攻撃者がそのセッションの要求も応答も偽造できる (Samba の CVSS 8.1)。CMAC・HMAC-SHA256 は nonce を使わないので漏れない
- 経路 1 (プロトコルの問題): session の bind (multichannel・切断の後の bind) で、新しい connection の MessageId が小さい値からやり直し、
  同じ鍵で nonce が重なる。advisory は「プロトコルの問題で、Windows を含む他の実装も影響を受ける。Microsoft に報告した」と書く
- 経路 2 (Samba のサーバの問題): 署名の不正な SESSION_SETUP に返すエラーの応答を、要求が名指ししたセッションの鍵で署名していた。
  MessageId は攻撃者が決めるので、multichannel が無くても nonce を重ねられる
- Samba upstream は 4.25.3・4.24.10・4.23.14 で、GMAC をクライアントとサーバの両方から外した (影響は 4.15.0 以降の全部)。Ubuntu は USN-9885-1
- 調べた範囲 (opus の調査。一次の出典に当たれた部分だけ): async の CANCEL・interim と final・compound・lease break は advisory に出てこない

### 2. SMBee が当たる経路

- SMBee は session の bind も multichannel も使わない (`Sources/SMBee` に binding の flag が無い。再接続は新しい session を張る)。経路 1 には当たらない
- 経路 2 には当たる: 修正していない Samba 4.15 以降 (NAS の多くは Samba) に GMAC で繋ぐと、ネットワーク上の攻撃者がそのセッションの GHASH の鍵を取れる。
  修正済みの Samba は GMAC を選ばないので、当たるのは修正前のサーバだけ。署名だけの session が対象 (暗号化した session の中身は GCM の transform が守る)

### 3. Windows の今の扱い

- Microsoft の advisory・KB・MS-SMB2 の errata は見つからなかった (MSRC のページは JS で描くので読めなかった)。Learn の SMB security (2025-07-22) は
  「Windows Server 2022 と Windows 11 は GMAC を自動で交渉する」のまま。2026 年に変えたかは未確認

### 4. 速さ (`tmp/gmac-bench-2026-12-18` の使い捨ての package で、公開の `AESCMAC.authenticationCode` と `SMBCrypto.aesGMAC` を交互に 9 回、中央値)

| packet | macOS (M3 Max) CMAC / GMAC | Linux aarch64 (container、swift 6.2) CMAC / GMAC |
|---|---|---|
| 4 KiB | 1.6 / 3.3 GB/s | 0.9 / 2.9 GB/s |
| 64 KiB | 1.9 / 12.6 GB/s | 1.0 / 7.7 GB/s |
| 1 MiB | 2.0 / 15.2 GB/s (7.6 倍) | 1.0 / 8.7 GB/s (8.7 倍) |
| 128 B | 0.26 / 0.13 GB/s (CMAC が速い) | 0.20 / 0.14 GB/s |

- 1 GbE (125 MB/s) なら CMAC でも 1 コアの 6〜13%。10 GbE (1.25 GB/s) では Linux の CMAC (1.0 GB/s) が先に詰まる見込み (見積もり。実転送では測っていない)
- `SMBeePerformanceRegressionTests` は GMAC で署名する transport (`algorithm: .aesGMAC`) と GMAC を選ぶ NEGOTIATE の応答で測っている。
  提案から GMAC を外すと、この性能のテストも書き換えになり、性能の CI の比較 (前の master は GMAC) で遅くなった側に出る

## 今回の対応

- E2E の期待値を、smb311 の profile で AES-CMAC に変えた (CMAC の署名は前から `smb311-cmac-signing` で通している)。docs/testing.md の GMAC の記述も直した

## 決定 (2026-12-18、ユーザー決定)

- 1 は「GMAC を提示から外し、CMAC だけにする」。理由: 修正前の Samba の NAS に署名だけでつないだときの偽造の危険を、
  クライアントの側で消せる手段がこれしか無い。失うのは署名だけの session の署名の速さ (上の 4)
- 2 は 1 の結果、GMAC は交渉で使わなくなったので、実サーバの profile は作らない。GMAC の実装は残し、NIST の test vector
  (`SMBCryptoPrimitiveTests`) と session に直に注入するテスト (`SMBSessionSetupSecurityTests.testSessionReadChunkUsesGMACSigningWithoutEncryption`) で守る

## 実装 (commit「feat(negotiate): SMB 3.1.1 の署名は AES-CMAC だけを提示する…」)

- `SMB311CryptoNegotiation.offeredSigningAlgorithms` を `[.aesCMAC]` にした。connect と `SMBProbe` は同じ encoder を通る。
  サーバが GMAC を選んだ応答は `resolve` が「did not offer」で断る
- テスト: `SMBNegotiateCodecTests` の request の署名の context (2 本。golden bytes を含む) を CMAC 1 件に直した。
  `SMBNegotiateValidationTests` で、サーバが GMAC を選ぶ場面を `resolve` と connect の両方で断ることを確かめる。
  性能のテスト (`SMBeePerformanceRegressionTests`) の 3 本は CMAC で交渉する形にした (コマンド数とバイト数を数えるテストで、時間の予算は持たない)
- docs (smb-protocol・architecture)・README・todo2・コメント (`SMB2Cancel`・`smb311-cmac-signing.conf` ほか) を直した
- 反証レビュー (opus、1 体、壊す・素通り・回帰の観点): P1 は `SMBNegotiateCodecTests` の期待値の直し漏れで、直した。
  接続を壊す経路と素通りは崩せなかった。P3 (古い記述・`SMBTestWire.negotiateResponse` の 3.1.1 の固定値が GMAC を選ぶ) は直した。
  残した P3: `bin/ci/network-performance-study-rtt-probe.py` は GMAC だけを提示する (この変更の前から新しい Samba とずれている。
  性能の調査の道具で、CI の gate ではない)。`docs/performance-resource-baseline.md` の GMAC の行は過去の測定の記録として残す

## 関連

- 116: CMAC・CCM の経路を実サーバで通す profile を足した

## 進捗

- 2026-12-18: 起票。E2E の期待値の変更と同じ commit
- 2026-12-18: 確かめたこと (CVE・Windows・速さ) を書いた。ユーザーの決定で GMAC を提示から外した
