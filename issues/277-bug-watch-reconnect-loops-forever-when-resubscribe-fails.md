# 277 (bug): watch の再接続が、再購読で落ちるサーバに対して上限なく繰り返す

起票日: 2026-12-17

## 概要

`withChangeNotifications(autoReconnect: true)` は再接続が通ると試行の回数を 0 に戻してから再購読するので、再購読 (CREATE / CHANGE_NOTIFY) だけが落ち続けるサーバでは上限に届かない。本文は反証レビューの後に書く。
