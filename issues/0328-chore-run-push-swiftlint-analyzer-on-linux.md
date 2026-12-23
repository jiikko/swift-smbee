# 0328 (chore): push ごとの SwiftLint analyzer を Linux の runner へ移す

起票日: 2026-12-23

## 概要

macOS の runner が割り当てられず Test の再実行が続くので、push と pull request の analyzer の job を Linux へ移す（ユーザー指示 2026-12-23）。
毎日 1 回の全ファイルの検査は macOS に残し、Linux で見えない `#if canImport(Network)` などの中を見る。
