# 236 (ci): schedule だけで起動する workflow は、変更しても次の schedule まで一度も走らない

起票日: 2026-12-05

## 概要

`.github/workflows/samba-compat.yml` と `.github/workflows/wire-stress-e2e.yml` の起動は `schedule` と `workflow_dispatch` だけ (同じ形の workflow はほかに 2 本ある。下の「範囲」)。workflow のファイルを変える commit を push しても、その変更は次の schedule の日まで一度も実行されない。
`bin/ci/verify-agent-push` が待つのは Test / E2E / Performance と Issues なので、変更で壊していても push の時点では気づけない。

ci の監査 (2026-12-05。forge Minimum+) の発見。型は C1 (走るべき変更で走らない)。1 体の発見で、クロスレビューが妥当と判断した。

## 詳細

### 実測 (2026-12-05)

- 2 つの workflow のファイルを最後に変えた commit は c6cd7c9 (2026-12-05 13:57。issue 196 の修正で、`| tee` を通す step に `shell: bash` を足した)。
- `gh run list --workflow samba-compat.yml` の最新は 46607658613 (2026-12-01、schedule、headSha 6a7d948)。`--workflow wire-stress-e2e.yml` の最新は 46261958645 (2026-11-29、schedule、headSha 6a7d948)。c6cd7c9 より後の run は無い。
- cron は wire-stress が `30 3 * * 0` (日曜)、samba-compat が `17 18 * * 1` (月曜)。c6cd7c9 の変更が初めて走るのは 2026-12-06 と 12-07 以降 (schedule の起動は数時間遅れることが多く、samba-compat の直近の起動は cron の翌日の 08:31 UTC だった)。

### 範囲

- `auto-merge-dependabot.yml` も `schedule` と `workflow_dispatch` だけで起動する。`network-performance-study.yml` は `workflow_dispatch` だけ (手で回す調査用)。この 2 本も、変更しても push では走らない。
- この issue が扱うのは、テストを回して退行を見つける役目の samba-compat と wire-stress。ほかの 2 本を同じ案に含めるかは、案を決めるときに一緒に決める (auto-merge-dependabot は [231](231-chore-swift-dependencies-have-no-update-path.md) が中身を扱う)。
- push の時点で見つかる誤りもある。`test.yml` の job `workflow-tee-status` は push のたびに `.github/workflows/*.yml` を全部読み、`| tee` を通す step の pipefail の欠落を落とす ([196](196-bug-performance-network-step-swallows-swift-test-exit-status.md))。YAML の構文や step の中身は検査しない。

### 前例

[done/098](done/098-ci-samba-compat-guest-job-fails-every-run.md): samba-compat の job が、気づかれないまま schedule のたびに赤だった。schedule の赤は push の流れの中で誰も見ない。

### 発火条件

2 つの workflow のファイル、またはそこからだけ呼ばれるスクリプトを変えて push したとき。YAML の誤り・step の順の誤り・呼び出すスクリプトの引数の誤りが、次の schedule まで残る (`| tee` の pipefail の欠落だけは上の検査が push の時点で落とす)。

## 対応方針

選択肢 (ユーザー判断):

| 案 | 何が起きるか | 失うもの |
|---|---|---|
| a. 各 workflow に `push: paths: ['.github/workflows/<自分>.yml']` を足す | 自分のファイルを変えた push でだけ走る | wire-stress は 1 回 約 3.7 分 (run 46261958645 の開始〜終了。監査の報告は約 13 分だったが、実測と合わない)。workflow から呼ぶスクリプトの変更は拾わない (paths に足すと走る回数が増える)。`verify-agent-push` はこの run を待たないので、結果は別に見る |
| b. CLAUDE.md の「push後のCI確認」に「schedule の workflow を変えたら `gh workflow run` で 1 回回し、結果を見る」を足す | 手順で補う | 機械では止まらない。書いた手順を忘れると今と同じ |
| c. 今のまま | 変更なし | 壊した変更が最長 1 週間残る |

a を採るなら、`issues.yml` のコメントにある「paths は push の範囲全体で評価される」の挙動 (複数の commit をまとめた push) を踏まえて書く。

c6cd7c9 の変更そのものは、次の schedule の run (wire-stress 2026-12-06、samba-compat 2026-12-07 以降) の結果を見るか、`gh workflow run` で先に回して確かめる。

## 関連ファイル

- `.github/workflows/samba-compat.yml`、`.github/workflows/wire-stress-e2e.yml`
- `bin/ci/verify-agent-push`
- [196](196-bug-performance-network-step-swallows-swift-test-exit-status.md) (c6cd7c9 の出どころ)

## 進捗

- [ ] c6cd7c9 の後の run が緑かを確かめる
- [ ] 案を決める (ユーザー判断)
