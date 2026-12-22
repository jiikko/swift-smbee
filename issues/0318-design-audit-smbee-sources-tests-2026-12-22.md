# 0318 (design): Sources と Tests の品質・テスト監査の記録（2026-12-22）

起票日: 2026-12-22

## 概要

audit skill の品質 10 タイプ (security・resource-leaks・broken-code・dead-code・comment-cleanup・error-handling・false-green・performance・concurrency・operation-lifecycle) を `Sources` 全体に、テスト 2 タイプ (test-cleanup・test-helpers) を `Tests` にかけた記録。テストのコードは変えず、候補を issue に書くだけにする (ユーザー決定 2026-12-22)。

- 起点: 6243113
- 母集合: `git ls-files Sources` の 67 本 (39,137 行) と、`git ls-files Tests` の Swift 130 本
- 検出は fable の読み取り専用のサブエージェントを 1 体ずつ直列で起こす。採否は main が実コードで確かめて決める。codex は使わない
- 前回の監査: 288 (2026-12-17〜18)。comment-cleanup と operation-lifecycle はこの repo で初めて回す

## タイプごとの結果

(まとまりを終えるごとに追記する)
