# 134 refactor: DFS の解決規則が one-shot の SMBClient と static の cache に埋まり、unit で試せない

起票日: 2026-12-04

## 概要

DFS の referral を辿る規則 (loop・maxHops・fallback・cache) が `SMBClient` の private static にあり、検査するのは E2E だけ。

2026-12-04 の responsibility 監査 (forge Minimum+) の発見。本文は反証レビューの後に入れる (採番の確保)。
