# 182 test: 受信の確定を見るテストが、本番の processRawFrame と手順の違う dispatchReceivedPacket を通っている

起票日: 2026-12-05

## 概要

private の `SMBSession.dispatchReceivedPacket` は ForTesting の関数からしか呼ばれず、本番の受信の経路と手順が食い違う。

(本文は反証レビューの後に入れる。2026-12-05 の dead-code 監査の発見)
