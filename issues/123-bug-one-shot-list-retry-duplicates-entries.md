# 123 bug: one-shot の LIST が接続断の再試行で同じ entry を 2 回渡す

起票日: 2026-12-04

## 概要

onEntry を呼んだ後に接続が切れると、withSession が列挙を最初からやり直し、entry が重複する。

(本文は反証レビューの後に入れる。2026-12-04 の design 監査の発見)
