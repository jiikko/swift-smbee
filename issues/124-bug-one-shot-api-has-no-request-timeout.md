# 124 bug: one-shot API が requestTimeout を渡さず、応答を無期限に待つ

起票日: 2026-12-04

## 概要

withSession・listShares・lookupSIDs が作る SMBSession に requestTimeout が渡らず、応答しないサーバで戻らない。

(本文は反証レビューの後に入れる。2026-12-04 の design 監査の発見)
