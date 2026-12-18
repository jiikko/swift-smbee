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

1. **SMBee が SMB 3.1.1 の NEGOTIATE で GMAC を提案し続けてよいか** (`SMBNegotiateConstants.offeredSigningAlgorithms` は `[.aesGMAC, .aesCMAC]`)。
   - SMBee の送る側: GMAC の nonce は MessageId と送り手・CANCEL の flag (`SMBSessionCrypto.gmacNonce`)。CANCEL は元の MessageId を使い
     (`SMB2Cancel` の doc)、Samba が直した「async の CANCEL を MessageId 0 で送る」形は持たない。要求の MessageId は 1 回しか使わないので、
     送る側の nonce は重ならない (コードを読んだ範囲。重ならないことを確かめるテストがあるかは未確認)
   - 受ける側: 同じ署名の鍵は両方向で使う。サーバが同じ MessageId の interim (STATUS_PENDING) と final を GMAC で署名すると、サーバ側で nonce が重なる。
     GMAC は nonce が重なると認証の鍵 (H) が漏れ、同じ鍵で署名する要求も偽造できる。CVE が「nonce reuse」と言うのがこの形かは、CVE の本文を読んでいないので未確認
   - Samba の判断 (GMAC を外す) に揃えるなら、提案を `[.aesCMAC]` にする。Windows のサーバでの交渉と性能 (CMAC は GMAC より遅い) への影響を測ってから決める
2. **実サーバでの GMAC の検証をどうするか**。新しい Samba は GMAC を交渉しないので、E2E で GMAC の経路を通す profile が無くなった
   (docs/testing.md は「3.1.1 の GMAC signing-only path を通す」と書いていた)。GMAC を残すなら、古い samba を固定した profile を作るか、
   unit の検証 (NIST の test vector) だけにするかを決める

## 今回の対応

- E2E の期待値を、smb311 の profile で AES-CMAC に変えた (CMAC の署名は前から `smb311-cmac-signing` で通している)。docs/testing.md の GMAC の記述も直した

## 関連

- 116: CMAC・CCM の経路を実サーバで通す profile を足した

## 進捗

- 2026-12-18: 起票。E2E の期待値の変更と同じ commit
