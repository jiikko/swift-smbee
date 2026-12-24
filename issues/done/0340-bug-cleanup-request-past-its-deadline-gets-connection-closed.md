# 0340 (bug): 期限を過ぎた CLOSE・TREE_DISCONNECT が、timedOut でなく connectionClosed で失敗することがある

起票日: 2026-12-24

関連: [155](155-chore-encapsulation-audit-low-findings-and-rejections.md)、[188](188-bug-self-initiated-transport-close-cause-never-reaches-waiters.md)、[013](../013-linux-ci-intermittent-hang.md)、[121](../pending/121-refactor-smbsession-state-collaborators.md)

## 概要

- CLOSE と、`withTree` の tree の TREE_DISCONNECT には、soft と hard の 2 つの期限がある。session は次のどちらかで接続を閉じる
  - soft の期限が来たとき、要求を送っている途中だった
  - hard の期限が来ても応答が届いていない
- そのとき期限を過ぎた要求は `timedOut` で失敗し、応答を待っているほかの要求は `connectionClosed` で失敗する。188 が決めた約束で、`ErrorsAndCancellation.md` に書いてある
- 期限のタイマーより先に送信の完了か応答が session へ届くと、期限を過ぎた要求も `connectionClosed` で失敗していた
- 29359db5 (2026-10-12。soft と hard の期限を入れた commit) からある。121 の候補 3 の S2 を反証レビューに出して見つかった

## 呼び出し側への影響

変わるのは error の種類・警告の文・警告が出るかどうかの 3 つだけ。リモートのファイルと接続の扱いは変わらない。

| 後片付け | 直す前 | 直した後 |
|---|---|---|
| 失敗を投げない CLOSE (`bestEffortClose`) | 警告が出ない。`connectionClosed` の失敗は知らせない決まりのため | 警告 `cleanup_close_failed` が出る |
| 失敗を投げる CLOSE (`makeDirectory`・`delete`・再帰の削除の reparse point) | `connectionClosed` を投げる | `timedOut` を投げる |
| `withTree` の TREE_DISCONNECT (本体が成功したとき) | `cleanupFailed` の `underlying` が "The connection was closed" | "The operation timed out" |
| upload の一時ファイルの削除 | 警告 `upload_cleanup_incomplete` の文に `connectionClosed` が載る | `timedOut` が載る |

- one-shot の呼び出しはどちらの error も `SMBError.connectionLost` に包む。投げられる error の違いは session の API でだけ見える
- 警告 `session_closed_on_fault` は前から原因の `timedOut` と一緒に出ている
- `docs/api-stability.md` の「Breaking changes」には載せない。`timedOut` はタイマーが先に届いたとき前から返っていた error で、利用者がすることは増えない

## 原因

期限切れの知らせ方が 2 通りある。

- 期限のタイマー: 要求の持ち主を `softExpiredCleanupOwners` に入れる。要求の失敗を受け取る catch (`SMBSession.enqueuePostAuthRequest`) が、それを見て `timedOut` に変える
- 送信の完了と応答: 時計で期限切れと判定する (`SMBCleanupDeadlines.disposition`)。session を閉じるだけで、期限を過ぎた要求に答えていなかった

2 つ目が先に届き、catch までにタイマーの task が走らないと、接続の終わりが配る `connectionClosed` がそのまま呼び出し側へ届く。

155 は「期限の扱いを次に触るとき、状態 × 読み手の表を作り、`timedOut` の分類が変わるなら bug として起票する」と決めていた。表は次のとおり。
「送り終えた」は、session が送信の完了を記録した時刻が soft の期限より前のこと。transport が期限の前に送り終えていても、記録が期限の後なら「送信の途中」の行に入る。

| 期限が過ぎたときの要求の状態 | 期限のタイマーが先に届く | ほかの出来事が先に届く |
|---|---|---|
| tree を使う処理の終わりを待っている (TREE_DISCONNECT だけ) | 送らずに失敗する。文は "TREE_DISCONNECT was not sent: …" | 処理が終わる: 送らずに `timedOut` (`performTreeCleanup` が時計を見る) |
| credit か送信の順番を待っている | 送らずに `timedOut` | 順番が来る: 送らずに `timedOut` (`runSenderLoop` が時計を見る) |
| 送信の途中 | `timedOut`。session は終わる | 送信の完了か応答: **直す前は `connectionClosed`**。session は終わる |
| 送り終えて応答を待っている。hard の期限の前 | `timedOut`。session は続く | 送信の完了か応答: `timedOut`。session は続く (`enterCleanupDrain`) |
| 送り終えて応答を待っている。hard の期限の後 | `timedOut`。session は終わる | 送信の完了か応答: **直す前は `connectionClosed`**。session は終わる |

## 対応 (2026-12-24)

- 期限切れで session を閉じる枝 (`applyCleanupDeadlineEvent` の `.terminal`) が、閉じる前に、期限を過ぎた要求へ `timedOut` を返す。soft の期限で呼び出し側だけを先に返す `enterCleanupDrain` と同じ関数 (`timeOutCallerOfCleanupRequest`) を使う
- soft の期限が送信の途中で過ぎても session が終わることを、`docs/api-stability.md`・`SessionsAndTrees.md`・`ErrorsAndCancellation.md` に書いた。3 つとも、session が終わるのは hard の期限のときだけと読める文だった

### 変えなかったもの

- 同じ時に 2 つ以上の後片付けの要求が期限を過ぎたときは、session を終わらせた 1 つだけが `timedOut` で失敗し、残りは `connectionClosed` で失敗する。ふつうの要求の期限 (`requestDidTimeOut`) も同じ動きで、それに揃えた
  - 起きる例: 送信中の CLOSE の後ろに別の CLOSE が並んでいる。応答を待つ CLOSE が 2 つある間に、Mac が hard の期限より長くスリープする
  - `ErrorsAndCancellation.md` の "the timed-out request alone" は、どの要求のことか読み取れなかったので書き直した
  - 残りにも `timedOut` を返すなら、session を閉じる前に、soft の期限を過ぎた後片付けの要求を全部 `softExpiredCleanupOwners` に入れる。変える前に、`connectionClosed` では困る呼び出し側があるかを確かめる
- 期限と別の原因 (接続・送信・受信の失敗、session の close) で接続が先に終わると、期限を過ぎた要求もその失敗を受け取る。tree を使う処理の終わりを待っている TREE_DISCONNECT だけは、期限の失敗を返す
- 上の 2 つには例外がある。接続が終わった後、要求の catch より先にその要求の期限のタイマーが届くと、`connectionClosed` でなく `timedOut` になる。この差は 121 の S2 で無くした (2026-12-24)
- tree が閉じ始めると、credit か送信の順番を待っている CLOSE は、自分の期限より前でも `timedOut` で失敗する (`prepareTreeCleanupIntent` の `.retireUnsentForDeadline`)
- 期限切れの情報源 (時計と `softExpiredCleanupOwners`) は 1 つにまとめない。credit を頼んでから送信の列に入るまでの間に期限のタイマーが届いた要求は、`CancellationError` か `treeUnavailable` を受け取ることがある。それを `timedOut` に変える手がかりは、TREE_DISCONNECT では集合だけ (CLOSE には台帳の `.retiredUnknown` もある)
- `performTreeCleanup` の catch は集合だけを見るので、この経路では `failedAfterSoft` が false になる。台帳と tree の状態の値は true のときと違う。session が終わった後なので、呼び出し側から見える違いは無い

## 検証

- 新しいテスト 6 本 (`SMBUnsentRequestActivationTests`)。時計だけを進め、タイマーを起こさないまま、表の「ほかの出来事」を届ける。「処理が終わる」だけは、その後に走る `performTreeCleanup` をテストから呼ぶ
  - 直した 2 行: `testACloseWhoseSendEndsAfterItsDeadlineTimesOutBeforeItsTimerRuns`・`testACloseAnsweredAfterItsDeadlineWhileItIsStillBeingSentTimesOutBeforeItsTimerRuns`・`testATreeDisconnectWhoseSendEndsAfterItsDeadlineTimesOutBeforeItsTimerRuns`・`testACloseAnsweredAfterItsHardDeadlineTimesOutBeforeItsTimerRuns`
  - 前から正しかった 2 行: `testAQueuedCloseWhoseDeadlineHasPassedTimesOutUnsentBeforeItsTimerRuns`・`testATreeDisconnectWhoseDeadlineHasPassedTimesOutUnsentBeforeItsTimerRuns`
- `.terminal` の枝が答えないように戻すと、直した 2 行の 4 本が落ちる
- 前から正しかった 2 行は、時計の検査を守るテストが無かった。`runSenderLoop` の検査を外すと `testAQueuedClose…` だけが落ち、`performTreeCleanup` の検査を外すと `testATreeDisconnectWhoseDeadlineHasPassed…` だけが落ちる
- 次の 3 通りに壊すと、同じ要求に 2 回答えてテストのプロセスが落ちる: session を閉じた後で答える / 答えた印を付けない / 答えた要求を見分けない
- `record.caller` に `timedOut` を書かなくしても、どのテストも落ちない。直後に最後の応答か接続の終わりが別の値を書く。`caller` は「答えが決まったか」だけを読まれるので、外から見える差が無い
- CI の 20 組 (run 51430487012、直す前の `b04f7bb` との差): READ の速さ −1.45%・WRITE の速さ −1.11%。8 つの値はどれも、同じコードの run で出た幅の中

### 反証レビュー

opus の read-only サブエージェント 1 体に、直しとこの本文を「誤りがある前提で壊す」で 2 回渡した。直しそのものは、2 回とも壊れなかった。

- 1 回目: P1 は 0 件、P2 は 1 件、P3 は 11 件。P2 は「2 つ以上が同時に期限を過ぎる」の件で、上の「変えなかったもの」のとおり規則として書いた
- 2 回目: P1 は 0 件、P2 は 4 件、P3 は 9 件。どれも文書・この本文・テスト 1 本の誤りで、全部直した

疑ったが壊れなかったもののうち、また疑われやすいものの理由を書く。再提起するなら、この理由が成り立たない順序を示す。

- 同じ要求に 2 回答える: 答えた印を `pendingResponses` に書き戻してから session を閉じ、`failAllPendingResponses` は答えた要求を飛ばす
- どこからも答えが返らない: 答えた印を付ける箇所はどれも直後に答えを返す
- 期限で閉じた後に、残りの応答が古い要求に当たる: `pendingResponses` が空なので何もしない
- `record.caller` が早く決まって tree の後片付けや記録の回収が変わる: 読むのは MessageId の無い要求か、値が `.pending` かどうかだけ
- 再試行・再接続・`smbcli` の終了コードが変わる: `SMBFailureKind` を読む箇所のうち、2 つの error を別に扱うのは、後片付けの失敗を警告するかの判定 (`isExpectedDuringCleanup`) だけ
- 警告が 2 重に出る: `session_closed_on_fault` と `cleanup_close_failed` の両方が出るのは、文書に書いてあるとおり
- 後片付けの要求が、ほかの要求の終わりを新しく待たされる: `awaitAbandonedFileIdUseOwners` を呼ぶのは、後片付けでない要求のときだけ
- 再帰の操作が `timedOut` を 1 件の失敗として数えて先へ進む: `endsTheOperation` は 2 つの error のどちらでも true
