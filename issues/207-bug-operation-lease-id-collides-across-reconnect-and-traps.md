# 207 (bug): operation lease の ID が再接続の前後で重なり、withTree が precondition で落ちる

起票日: 2026-12-05

## 概要

lease の ID は (facade の owner, session ごとに 0 から数える連番) で、再接続の前後で同じ ID ができる。concurrency 監査 (2026-12-05) の発見。本文は反証レビューの後に入れる。
