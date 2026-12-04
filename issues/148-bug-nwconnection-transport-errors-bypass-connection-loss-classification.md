# 148 bug: NWConnectionTransport が NWError と CancellationError をそのまま投げ、接続断の分類を通らない

起票日: 2026-12-05

## 概要

transport の契約 (失敗の型・EOF・cancel) が conformer ごとに違う (2026-12-05 の leaky-abstraction 監査の発見。本文は反証レビューの後に入れる)
