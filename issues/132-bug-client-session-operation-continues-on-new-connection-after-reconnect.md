# 132 bug: SMBClientSession の操作が、途中の再接続の後に古い FileId を新しい接続へ送る

起票日: 2026-12-04

## 概要

`SMBClientSession` の操作は `await` のたびに actor の `session` と `treeId` を読み直すので、操作の途中で再接続が入ると、古い接続で得た FileId を新しい接続へ送る。

2026-12-04 の responsibility 監査 (forge Minimum+) の発見。本文は反証レビューの後に入れる (採番の確保)。
