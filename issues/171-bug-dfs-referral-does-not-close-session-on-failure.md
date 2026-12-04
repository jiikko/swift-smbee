# 171 bug: SMBClient.dfsReferral が失敗時に session を close しない

起票日: 2026-12-05

## 概要

resource-leaks 監査 (2026-12-05) の発見。本文は反証レビューの後に入れる。
