# 189 bug: watch の autoReconnect に待ちが無く、reconnect 自身の認証失敗なども回数の上限まで再試行する

起票日: 2026-12-05

## 概要

`withChangeNotifications` の再接続の loop に待ちが無い。

(本文は反証レビューの後に入れる。2026-12-05 の error-handling 監査の発見)
