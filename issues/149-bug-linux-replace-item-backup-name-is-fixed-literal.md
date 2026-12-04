# 149 bug: smbReplaceItem の Linux の枝で backup の名前が固定の文字列になっている

起票日: 2026-12-05

## 概要

文字列の補間のバックスラッシュが抜けている (2026-12-05 の leaky-abstraction 監査の発見。本文は反証レビューの後に入れる)
