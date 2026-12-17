# 278 (perf): CI の SwiftLint analyzer を 1 つの job にまとめ、プロセスを並べて回す

起票日: 2026-12-17

## 概要

analyzer の 3 job (規則・組ごとにクリーン build) を 1 job にし、build を 1 回にして swiftlint 本体を並べて起こす。本文は反証レビューの後に書く。
