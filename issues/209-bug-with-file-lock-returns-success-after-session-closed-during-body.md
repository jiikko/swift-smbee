# 209 (bug): withFileLock の body の間に session が閉じても、lock を失ったことが分からず成功を返す

起票日: 2026-12-05

## 概要

withFileLock は operation lease を取らず、unlock の失敗を捨てる。concurrency 監査 (2026-12-05) の発見。本文は反証レビューの後に入れる。
