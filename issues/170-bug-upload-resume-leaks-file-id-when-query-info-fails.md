# 170 bug: upload(resume: true) で QUERY_INFO が失敗すると FileId が閉じられない

起票日: 2026-12-05

## 概要

resource-leaks 監査 (2026-12-05) の発見。本文は反証レビューの後に入れる。
