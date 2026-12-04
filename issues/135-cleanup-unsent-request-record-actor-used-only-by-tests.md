# 135 cleanup: SMBUnsentRequestRecord の actor を本番が使わず、テストだけが使う

起票日: 2026-12-04

## 概要

`Sources/SMBee/SMBUnsentRequestRecord.swift` の actor は `Sources` の中で参照が無く、`SMBWireDiagnosticsTests` だけが使う。

2026-12-04 の responsibility 監査 (forge Minimum+) の発見。本文は反証レビューの後に入れる (採番の確保)。
