# 138 bug: DCERPC.decodeBindAck が 24〜25 byte の bind_ack で範囲外を読んで落ちる (範囲を検査しない LE 読みの写しが 6 ファイルにある)

起票日: 2026-12-05

## 概要

2026-12-05 の duplication 監査 (forge Minimum+) の発見。本文は反証レビューの後に入れる (採番の確保)。
