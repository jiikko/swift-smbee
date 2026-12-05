# 191 bug: 接続前の失敗が接続の断として再試行され、原因 (errno・名前解決の結果) が捨てられる

起票日: 2026-12-05

## 概要

one-shot の `withSession` と `POSIXSocketTransport.connectBlocking` の組み合わせ。

(本文は反証レビューの後に入れる。2026-12-05 の error-handling 監査の発見)
