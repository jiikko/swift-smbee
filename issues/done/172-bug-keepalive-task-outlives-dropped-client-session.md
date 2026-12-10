# 172 bug: close() を呼ばずに SMBClientSession を手放すと keepalive の Task が ECHO を送り続ける

起票日: 2026-12-05
関連: [132](../132-bug-client-session-operation-continues-on-new-connection-after-reconnect.md), [174](../174-chore-resource-leaks-audit-low-findings-and-rejections.md)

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
- [132](../132-bug-client-session-operation-continues-on-new-connection-after-reconnect.md) との関係: 132 は `startKeepAlive` を「session を最初に控えて最後まで使う」経路の例として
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
  詳細は [186](../186-chore-dead-code-audit-low-findings-and-rejections.md) の記録 2

## ユーザー決定 (2026-12-06)

- 案 B を採る: keepalive の loop は `SMBClientSession` を weak で持ち、tick ごとに今の `SMBSession` を引く。持ち主が消えれば loop が抜け、reconnect の後も新しい session で続く。
  132 の「session を最初に控えて最後まで使う」方向に対し、keepalive は例外とする (132 を決めるときにこの例外を書く)

## 進捗

- [x] 案 B の実装・テスト・文書 (commit `fix: keepalive は手放した SMBClientSession を生かさず、reconnect の後は新しい接続で続ける (issue 172)`)
- [x] 132 に keepalive の例外を書いた
- [x] 186 の記録 2 をテストで確かめた (下)

## 結果 (2026-12-10)

- `startKeepAlive` の loop は `Task { [weak self] in }` で、tick ごとに `keepAliveSession()` (close 済みか self が無ければ nil) で今の `SMBSession` を引く。
  wire が死んでいる tick は ECHO を送らない (`isWireLive`)。ECHO が失敗したら接続を閉じて loop を続ける (前は抜けていた)。keepalive は自分では reconnect せず、次の操作が reconnect した後に ECHO が再開する。
  2 回の lookup の間に `stopKeepAlive()` が来たら ECHO の前に抜ける (`Task.isCancelled`)。sleep は init の `keepAliveSleeper` で差し替えられる (テスト用。internal)
- DocC (`SessionsAndTrees.md`) に、`close()` を呼ぶこと・呼ばずに手放すと LOGOFF せず、keepalive は次の tick で終わり、他に握るもの (子の tree・実行中の操作) が無くなれば接続が閉じることと、reconnect の後の keepalive を書いた。README・todo2・docs/coverage.md の keepalive の記述にも reconnect の後の再開を足した

テスト (`SMBClientSessionTests` 3 本を足し、`SMBWarningTests` の keepalive の 4 本を、loop の 2 回目の sleep を待つ形 (`startCountedKeepAlive`) に書き換えた):
- `testClientSessionReleasedWithoutCloseStopsHoldingItsConnection`: 手放すと sleep 中に `SMBSession` が解放され (deinit の hook)、次の tick で loop が終わる
- `testClientSessionKeepAliveMovesToTheReconnectedConnection`: `reconnectForTesting` の後の tick の ECHO が新しい transport に出る
- `testStopKeepAliveDuringAnEchoLeavesTheConnectionOpen`: 送信済みの ECHO の間の `stopKeepAlive()` は loop を終えるが transport を閉じない

変異 (Linux の container で当てた。どれも赤): `[weak self]` を `[self]` にする (release のテスト)・最初に控えた session を使い続ける (reconnect と release のテスト)・ECHO の失敗で loop を抜ける
(warning の 3 本)・`isWireLive` の skip を外す (`testKeepaliveSkipsAWireThatIsAlreadyGone`)・`CancellationError` の catch を外す (stop のテストと close のテスト)・
self が無いときに `break` せず `continue` (release のテスト)。
検査: Linux の unit 1222 本 (32 skip) が緑、keepalive の 10 本を 3 回続けて緑、strict lint 0 件、E2E は Linux の container から Samba に当てて smb302-encrypted-required と
smb311-signing-required の各 54 本が緑 (この Mac は host でテストを build できないため。`bin/e2e/container-samba.sh` は host の build で止まる)。

反証レビュー (opus 1 周): P1・P2 なし。採った: P3-1 (stop が lookup の間に来ると ECHO を 1 本送りうる) → ECHO の前に `Task.isCancelled` を見る、
P3-3 (release のテストが loop の終わりを見ていない) → Task の終わりを待つ形にして、`continue` の変異で赤を確かめた、P3-4 (文書の言い過ぎ) → DocC と README ほかを直した、P3-5 (132 に例外が書かれていない) → 書いた。
記録だけ: P3-2 (wire が死んだまま reconnect が来ないと、loop は interval ごとに actor を通り続ける): 抜けると reconnect の後に再開できないので、ユーザー決定 (reconnect の後も続ける) の結果として受け入れる。
間隔は利用者が決める値で、短い間隔 (1ms) を使うのはテストだけ。

186 の記録 2 の結論: 送信済みの ECHO の間に `stopKeepAlive()` で取り消すと、`echo()` は `CancellationError` を投げて loop が抜け、transport は閉じない (上のテストで確かめた。`CancellationError` の catch を外す変異で赤)。
medium の bug としては切り出さない
