# 150 bug: DFS の解決が、表に無い status を全部「DFS ではない」として扱う

起票日: 2026-12-05

## 概要

SMBErrorMapper の受け皿の .unsupported を合図に使っている (2026-12-05 の leaky-abstraction 監査の発見。本文は反証レビューの後に入れる)
