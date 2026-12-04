# 133 refactor: credit window と lease の型が、名前の合わないファイルに同居している

起票日: 2026-12-04

## 概要

`SMB2Header.swift` に credit window の actor が、`SMBCleanupPreparation.swift` に独立した 3〜4 群の型が同居している。

2026-12-04 の responsibility 監査 (forge Minimum+) の発見。本文は反証レビューの後に入れる (採番の確保)。
