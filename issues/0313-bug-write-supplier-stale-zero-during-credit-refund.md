# 0313 (bug): credit の返金を待つ間に、WRITE の supplier が古い残高 0 を読んで 1 credit に縮める

起票日: 2026-12-19

## 概要

279 で付与について塞いだ窓が、返金 (`refundCredit` の `await creditWindow.refund`) には残っている。本文はレビューの後に書く。
