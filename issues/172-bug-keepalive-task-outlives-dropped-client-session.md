# 172 bug: close() を呼ばずに SMBClientSession を手放すと keepalive の Task が ECHO を送り続ける

起票日: 2026-12-05
関連: [132](132-bug-client-session-operation-continues-on-new-connection-after-reconnect.md), [174](174-chore-resource-leaks-audit-low-findings-and-rejections.md)

## 概要

resource-leaks 監査 (2026-12-05。forge Minimum+) の発見 (3 体が一致。重要度は medium 2 / low 1)。
`SMBClientSession.startKeepAlive(interval:)` (`Sources/SMBee/SMBClientSession.swift`) は `let session = session` で `SMBSession` を取り、
`keepAliveTask = Task { while !Task.isCancelled { sleep → session.echo() } }` を起こす。Task は `SMBClientSession` を捕まえず、`SMBSession` を強く捕まえる。
`SMBClientSession` に `deinit` は無い (`Sources` の `deinit` は `SMBSession`・`SMBUnsentRequestRecord`・`POSIXSocketTransport` の 3 件)。
Swift 6.2 で、actor のメソッドの中の `Task {}` が、参照していない `self` を捕まえないことは compile では確かめていない。

利用者が `close()` を呼ばずに `SMBClientSession` への参照を全部手放すと:

- Task を止める者がいなくなる (`keepAliveTask` を持つ actor が消える)
- Task が `SMBSession` を握るので、`SMBSession.deinit` (transport を閉じる安全網) も走らない
- ECHO が成功し続ける限り、接続と session が残り、`interval` ごとに ECHO を送り続ける (reader の Task は応答を待つ間だけ走る)

keepalive を使わなければ、手放した時点で `SMBSession.deinit` が transport を閉じる。`smbcli` は `startKeepAlive` を呼ばないので、影響はライブラリの
利用者 (obaket など) に限られる。DocC の例 (GettingStarted・SessionsAndTrees) は成功と失敗の両方で `close()` を呼んでいるが、必ず呼ぶという規則としては書かれていない。実行では再現していない (コードを読んで導いた)。

## 対応方針 (評価が割れた)

- 案 A: `SMBClientSession` に `deinit { keepAliveTask?.cancel() }` を足す。変更が小さい。`reconnectTask` と `closeSetupDeadlineTask` は `self` を強く持つ
  (生きている間は deinit が走らない) ので、deinit で取り消しても意味が無い (反証レビューの指摘)
- 案 B: keepalive の loop が `SMBClientSession` を weak で持ち、tick ごとに今の `SMBSession` を引く。持ち主が消えれば loop が抜ける。
  tick の間は actor を通り、ECHO を待つ間は `SMBSession` を強く持つ
- **reconnect の後の keepalive** (反証レビューが読んだ。どの issue にも無かった): 今は最初に控えた `SMBSession` を使い続けるので、reconnect で古い session が閉じると
  ECHO が失敗して loop が抜け、keepalive は知らせずに止まる。案 B は reconnect の後も新しい session で続く。案 A では止まるまま。
  どちらを仕様にするかを決める (止まるなら DocC に書き、warn を出す)
- [132](132-bug-client-session-operation-continues-on-new-connection-after-reconnect.md) との関係: 132 は `startKeepAlive` を「session を最初に控えて最後まで使う」経路の例として
  挙げ、他の操作をその形に揃える方向を書いている。案 B (tick ごとに引き直す) はその方向と逆なので、132 の方針を決めるときに keepalive を例外にするかを合わせて決める

あわせて DocC に、`close()` を呼ぶこと・呼ばずに手放したときに起きること (transport を閉じるだけで LOGOFF は送らない)・reconnect の後の keepalive の扱いを書く。

## テスト

- `startKeepAlive` は `Task.sleep(for: interval)` を直接呼ぶ。差し替えられる sleeper (`requestTimeoutSleeper`・`closeSetupDeadlineSleeper`・`cleanupTimeoutSleeper`・
  `SMBOperationDeadline.sleeperForTesting`) はどれも keepalive の sleep に届かない (反証レビューの確認)。短い interval に頼ると壁時計のテストになるので、sleeper を注入する口を足すか、既存の
  `sessionDeinitHookForTesting` を待ちの条件にして「手放した後に `SMBSession` が解放される」ことを見る
- ECHO は回数で判定する (手放した後に増えないこと)
- 修正を外す変異で赤くなること (解放を待つ側に上限を置き、超えたら赤にする)
- wire の形は変えないが session の寿命が変わるので、`make test` の後に `bin/e2e/container-samba.sh` を回す

## 追記 (2026-12-05。dead-code 監査)

- [未確認] `stopKeepAlive` は取り消した keepalive の Task の終わりを待たず、loop の `catch` は `CancellationError` 以外を全部 `closeTransportAndWait` に流す。
  取り消しが `echo()` の途中で別の error として出ると、止めただけの session の transport が閉じうる (取り消しの伝わり方は未確認)。この issue の作業で確かめる。
  詳細は [186](186-chore-dead-code-audit-low-findings-and-rejections.md) の記録 2

## ユーザー決定 (2026-12-06)

- 案 B を採る: keepalive の loop は `SMBClientSession` を weak で持ち、tick ごとに今の `SMBSession` を引く。持ち主が消えれば loop が抜け、reconnect の後も新しい session で続く。
  132 の「session を最初に控えて最後まで使う」方向に対し、keepalive は例外とする (132 を決めるときにこの例外を書く)
