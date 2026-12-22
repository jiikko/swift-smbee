# 0322 (risk): 応答の SMB2_FLAGS_SERVER_TO_REDIR を確かめないので、送り返された request を応答として受け取る

起票日: 2026-12-22

監査の記録: [0318](0318-design-audit-smbee-sources-tests-2026-12-22.md) の B8 (security S5、medium)

## 概要

署名だけの session (AES-CMAC) では、署名がメッセージの向きに依らない。経路上の攻撃者が client の送った request をそのまま送り返すと、署名の検証を通り、MessageId・command も自分の request と一致する。
request の header で status の位置は 0 (成功) なので、応答の status しか見ない FLUSH・SET_INFO (rename・削除・属性・ACL)・CLOSE と、
request と応答の body の形が同じ ECHO・TREE_DISCONNECT・LOGOFF は、サーバに届いていないのに成功の応答として受け取っていた。

- 該当: `SMBSession.validateResponseSlice` (`Sources/SMBee/SMBClient.swift`)
- 影響: 行われていない rename・削除・flush・属性の変更が、成功として返る。READ・WRITE・CREATE は body の形が違って decode で落ちるので、読み書きの中身は偽れない
- 実行して確かめたのは ECHO だけ。ほかは、応答の status だけを見る実装 (`SMBSession.flush`・`rename`・`setDeletePending`・`setBasicInfo`・`setSecurityInfo`・`close`) からの結論
- 当たらない場合: AES-GMAC (nonce に送り手が入る)・暗号化した session (向きごとに鍵が違う)
- 仕様: MS-SMB2 2.2.1.2 は応答に SMB2_FLAGS_SERVER_TO_REDIR を MUST とし、3.2.5.1.7 は形に合わない応答を捨てて request を失敗させる (切断してもよい)。client がこの flag を検査せよと名指しする条文は 3.2.5.1 に無い

## 対応 (2026-12-22)

- 署名を検証した応答にこの flag が無ければ `SMBCodecError.invalidValue` を投げる (署名の不一致と同じく session を落とす)
- どの request の応答でもないメッセージは、3.2.5.1.2 のとおり今までどおり捨てる (検査はその後)
- 署名の無い応答は検査しない。送り返せる攻撃者は flag も書き換えられるので、検査しても防げない
- テスト: `SMBSessionReaderLifecycleTests.testASignedRequestSentBackToTheClientIsNotAResponse`・`testASignedMessageForNoRequestIsIgnoredWithoutTheResponseFlag`
- テストのサーバ役は `signedTestPacket(sender: .server)` で flag を立てる

## 検証

- unit 全体 (Linux の container): 1457 本 (skip 66)、失敗 0。`make lint` rc=0
- flag の検査を外すと、`testASignedRequestSentBackToTheClientIsNotAResponse` が「サーバが答えていないのに ECHO が成功した」で赤になる
- 実サーバ (container の Samba) は flag を立てて答える。`bin/linux-test e2e` の `smb302-encrypted-required` と `smb311-signing-required` が rc=0
