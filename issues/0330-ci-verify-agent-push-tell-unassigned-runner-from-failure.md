# 0330 (ci): verify-agent-push が、runner を割り当てられなかった job とテストの失敗を分けて出す

起票日: 2026-12-23

出典: [0325](done/0325-retro-audit-0318-fix-and-ci-2026-12-23.md) の 1。起票はユーザーの承認 (2026-12-23)。

## 概要

macOS の runner が割り当てられないと、job は step を 1 つも実行しないまま `cancelled` になり、workflow は `failure` で終わる。
`bin/ci/verify-agent-push` はこれをテストの失敗と同じ「workflow failed」と出して rc=1 で終わる。今は、読んだ人が job の step の数を見て
`gh run rerun <id> --failed` を手で繰り返している。macOS の job があるのは Test だけなので、対象は Test の run。

## 例 (ほかの commit でも起きている)

| commit | Test の run | 通った attempt | 最初の attempt の開始から通るまで |
|---|---|---|---|
| `3fc0e7c` | 51112673884 | 6 | 約 3 時間 |
| `4c9b3dd` | 51185723210 | 3 | 約 2 時間 |
| `94ebcb0` | 51215452147 | 2 | 約 1 時間 |
| `7e4df06` | 51269273383 | attempt 1・2 とも未割り当て。3 は 2026-12-23 の時点で実行中 | |
| `28906f7` | 51279643801 | 通らなかった。`macos-tsan` が attempt 4 まで未割り当て。次の commit `38e8c51` の run で通った | |

## 見分け方 (実測 2026-12-23)

どの形でも job は `cancelled`・step 0 本になる。違いは check run の注記に出る。

| 注記 | 意味 | 実例 |
|---|---|---|
| `The job was not acquired by Runner of type hosted even after multiple attempts` | 未割り当て | run 51215452147 の attempt 1 |
| `Canceling since a higher priority waiting request for … exists` | 新しい push に取り消された | run 51225703373 |
| 無い | 決められない | run 50226102918 (Performance) の `resource-performance` |

「未割り当てだけで落ちた」は次の全部が成り立つこと。それ以外と、注記を取れなかったときは、今と同じ失敗として扱う。

- 成功・skipped 以外の job が 1 件以上ある (job が 0 件の run がある。50226124222)
- その全部が `cancelled`・step 0 本で、未割り当ての注記を持つ

注記の文は GitHub が変えうる。step 0 本の `cancelled` で文が一致しない job は、注記をそのまま出す。

## 対応方針

1. 失敗の表示を分ける: 未割り当ての job は「runner を割り当てられなかった」と書き、未割り当てだけなら再実行のコマンドも出す。ここまでは読むだけの動作
2. 再実行は flag (`--rerun-unassigned`) を付けたときだけ行う。何も付けない verify が run を起こしたり、ほかの run を取り消したりしないようにする
3. 再実行してよいのは、Test が未割り当てだけで落ち、E2E・Performance・Issues に失敗が無いとき
4. 再実行の直前に毎回確かめ、どちらかがあれば run を示して止まる
   - 同じ workflow・同じ ref の、終わっていない別の run (event を問わない。`workflow_dispatch` も同じ concurrency の group に入る)
   - より新しい push の run
   - 理由: 古い run の再実行も同じ group に入るので、新しい run を取り消しうる (GitHub の文書からの推測。実例は見ていない)。確かめてから打つまでの窓は残る
5. 上限は run の attempt の番号と全体の待ち時間で決める。起動ごとの回数で数えると、打ち直しや別のセッションの verify で増える。
   案: attempt 6 まで・全体 4 時間 (上の 3 件が収まる値)。今の `AGENT_PUSH_VERIFY_TIMEOUT_SECONDS` は指定しないと 7200 秒で、`3fc0e7c` は収まらない
6. 再実行の後は attempt の番号が進んだことを見てから待つ (前の attempt の `completed` を読んで終わらない)。job の一覧も、run の状態と同じ attempt のものを読む
   (`7e4df06` の再実行の前後に `gh run view` を 1 回読むと、run は attempt 2 の `completed` なのに、成功以外の job が 1 つも無かった。成功と読み違えた)。`gh run rerun` は `gh-retry` で包まず、
   失敗したら attempt を読み直す (受理された後に通信が切れると 2 回打つ)
7. 再実行の後に新しい push で取り消されたら「新しい run に置き換えられた」と出して止まる

## 受け入れ条件

- [ ] `bin/ci/test-agent-verifiers` で、次のそれぞれについて `gh run rerun` を呼んだ回数を確かめ、判定をわざと壊すと落ちる
  - 呼ぶ: 未割り当てだけ・1 回目が未割り当てで 2 回目に成功
  - 呼ばない: flag なし・step の失敗だけ・未割り当てと step の失敗の両方・注記なし・取り消しの注記・job 0 件・注記の取得の失敗・
    E2E の失敗・未完了の dispatch の run・新しい push の run・attempt の上限・全体の上限
  - 2 回目に本物の失敗が出たら rc=1。再実行の直後に前の attempt の `completed` が返っても終わらない。`gh run rerun` の失敗
- [ ] `--help`・`CLAUDE.md`・`docs/agent-performance-verification.md` の説明を合わせる
- [ ] 実際の未割り当てで 1 回動くのを見る (起こせないので、次に起きたときに確かめる)

## 関連

- [0328](done/0328-chore-run-push-swiftlint-analyzer-on-linux.md): 待つ macOS の job を 4 本から 3 本に減らした。未割り当ては残っている
