# 172 bug: close() を呼ばずに SMBClientSession を手放すと keepalive の Task が ECHO を送り続ける

起票日: 2026-12-05

## 概要

resource-leaks 監査 (2026-12-05) の発見。本文は反証レビューの後に入れる。
