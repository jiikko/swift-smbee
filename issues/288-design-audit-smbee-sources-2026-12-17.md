# 288 (design): Sources/SMBee 全タイプ監査と対応の記録（2026-12-17）

起票日: 2026-12-17

## 概要

all-audit-on-diy で `Sources/SMBee` に audit skill の全タイプをかけ、見つけたものをこのセッションで直す・起票する・却下する記録。

- 起点: c68a19e
- 母集合: `git ls-files Sources/SMBee` の 63 ファイル (Swift 57 本・34,324 行、DocC 6 本)。関連として `Tests/` (126 ファイル)・`docs/` (13 ファイル)・root の CLAUDE.md を読む
- 前回の監査: 260 (2026-12-14、repo 全体)。各タイプの却下理由は done の 131〜247 の chore issue

## タイプごとの結果

(タイプを終えるごとに追記する)
