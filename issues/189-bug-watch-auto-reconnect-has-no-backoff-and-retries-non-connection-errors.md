# 189 bug: watch の autoReconnect に待ちが無く、reconnect 自身の認証失敗なども回数の上限まで再試行する

起票日: 2026-12-05
関連: [132](132-bug-client-session-operation-continues-on-new-connection-after-reconnect.md), [172](done/172-bug-keepalive-task-outlives-dropped-client-session.md), [139](done/139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md), [187](done/187-design-library-has-no-always-on-warn-sink-for-swallowed-failures.md), [195](195-chore-error-handling-audit-low-findings-and-rejections.md)

## 概要

`SMBClientSession.withChangeNotifications(autoReconnect: true, maxReconnectAttempts: 5)` (`Sources/SMBee/SMBClientSession.swift`) の再接続の loop は次の形。

1. watch が失敗し、`isReconnectable(error)` が真なら `reconnect(expectedGeneration:)` を呼ぶ
2. `reconnect` が失敗したら `reconnectAttempts += 1` して `continue` (上限に達したら最後の error を投げる)
3. loop の頭に戻り、切れたままの session で CREATE を打って失敗し、1 に戻る

問題は 2 つある。

- **試行の間に待ちが無い**。サーバが接続を断る間 (再起動中など)、5 回の試行は接続の失敗が返る速さで使い切られる
- **`reconnect` 自身の失敗には `isReconnectable` が掛からない**。`reconnect` が `logonFailure` や `accessDenied` で失敗しても `continue` し、次の CREATE の失敗 (接続の断) で
  また `reconnect` を呼ぶ。doc コメントの「Cancellation and non-connection errors always propagate」と食い違う

## 発火条件

- サーバの再起動・NAS の sleep からの復帰のように、数秒〜数十秒だけ接続が断られる場面。autoReconnect を指定していても watch は 1 秒もたたずに error で終わる (見積もり。実測していない)
- 再接続のときに資格情報が失効している場面 (パスワードの変更・アカウントの lock)。失敗する認証を上限の回数だけ繰り返す (lockout の回数を進める)
- 実行では再現していない (コードを読んで導いた)

## 対応方針

- 試行の間に上限つきの指数 backoff を入れる。`reconnect(expectedGeneration:)` は private で、呼ぶのは `withChangeNotifications` と `reconnectForTesting` だけなので (132 の記述と同じ)、
  置き場は watch の loop でも `reconnect` の中でもよい。再接続の入口を増やす予定があるなら `reconnect` の側に置く。
  待ちは差し込める sleeper を通し (既にある形: `ReconnectInfo.requestTimeoutSleeper`・`closeSetupDeadlineSleeper`・`SMBOperationDeadline.sleeperForTesting`)、取り消しに応じる
- 待ちを足すと、切れた session に他の操作が当たる時間と、132 の競合の窓が延びる。132 と順を決める
- `reconnect` が接続の断でない error で失敗したら、1 回で投げる
- `close()` が待ちの途中で呼ばれたときに loop を抜けることを確かめる (待ちを足すと生まれる新しい窓)
- 試行ごとの失敗と発端の error を warn に出す (187)
- `maxReconnectAttempts` の DocC に、試行の間隔を書く。時間の予算の引数 (`maxReconnectDuration` など) を足すかは公開の API の変更なので、足すならユーザーに伺う

## テスト

- N 回接続を断る fake の transport と、待ちを記録する sleeper で、待ちが入ること・回数を assert する (実時間は待たない)。backoff を外す変異で赤
- `reconnect` が `logonFailure` を返す台本で、認証が 1 回しか試されないこと。判定を外す変異で赤
- 待ちの途中で `close()` を呼び、loop が抜けること
- サーバの再起動を起こす E2E は今は無い (Tests・bin・.github に restart は 0 件)。[done/046](done/046-ci-real-transport-cancellation-reconnect-and-cleanup-e2e-gap.md) が受け入れ条件に「再起動の後に autoReconnect が overflow を 1 回知らせる」を挙げ、
  container の操作か proxy で起こす案を書いている (未実装) ので、E2E を置くならそこから始める。session の挙動が変わるので `make test` → `bin/e2e/container-samba.sh` → `make smoke`

## 進捗

- [ ] reconnect の側に寄せる設計

## 判断 (2026-12-06)

ユーザー許可 (2026-12-06) により、opus の反証レビューの上で推奨を採った。

- 対応方針のとおり、上限つきの指数 backoff と「接続の断でない error は 1 回で投げる」を入れる。レビューが挙げた次の 3 つを条件にする
  1. 「1 回で投げる」は 191 の `EAI_AGAIN` の分離より後に入れる。先に入れると、スリープ復帰・Wi-Fi の切り替え直後の一時的な DNS の失敗 (今は `invalidAddress` で `isReconnectable` が偽) で watch がすぐ終わる
  2. 191 の「断られたは再試行しない」と分類の関数を共有しない。サーバの再起動中 (ECONNREFUSED) に backoff して再接続するのがこの issue の目的で、方針 (再試行してよいか / 再接続してよいか) は別々に書く (139 の判断と合わせる)
  3. `close()` は `reconnectWaiters` を起こすが backoff の sleep は起こさない。close で backoff の待ちを起こす口を足し、close の後に watch の task が最長 1 回分の backoff だけ残らないことをテストで確かめる
- 試行 5 回 (指定しないときの値) の backoff の合計がサーバの再起動 (数十秒) を覆うかは上限の値で決まる。値を決めたら DocC に間隔を書く

## 139 からの引き継ぎ (2026-12-06)

- 139 で分類を `SMBFailureKind` (`Sources/SMBee/SMBFailureKind.swift`) 1 つに寄せ、`SMBClientSession.isReconnectable` はそれを default の無い switch で受ける形にした (中身は前と同じ)。backoff と「断でない error は 1 回で投げる」は、この switch の上で再接続の方針として書く
- `networkNameDeleted` (`.shareUnavailable`) は 139 では再接続の理由に数えたまま残した。share が消えただけで生きている session を閉じる件 (139 の concurrency 監査の追記) は、ここで backoff と組で決める。決めたら `isReconnectable` のコメントを直す
- 187 で継続 (2026-12-06): 試行ごとの失敗は `SMBSession.warn` に reason を足して出す。handler は `ReconnectInfo` が新しい session へ運ぶ
- 139 で継続 (2026-12-06): `isReconnectable` は `SMBFailureKind` の default の無い switch になった。`networkNameDeleted` (`.shareUnavailable`) は真のままで、backoff と組でここで決める。`watch --reconnect` の再接続を使い切った後の終了コードのテストもここで足す

## 191 からの引き継ぎ (2026-12-06)

- 191 で、接続を確立できなかった失敗は `SMBTransportError.connectFailed(SMBConnectFailure)` になった。`SMBFailureKind.connectFailed` は
  `isReconnectable` が真・`isSMBConnectionLoss` が偽。POSIX の transport では getaddrinfo の `EAI_AGAIN` / `EAI_FAIL` が `.nameResolution` になり
  (前は `invalidAddress`)、上の判断 1 の前提 (`EAI_AGAIN` の分離) は満たされた
- ただし macOS の offline の getaddrinfo が `EAI_AGAIN` を返すかは測っていない (online の存在しない名前は `EAI_NONAME` 8 を返した)。
  `EAI_NONAME` なら、macOS では DNS の一時的な失敗が今も `invalidAddress` で、判断 1 の心配が残る。「1 回で投げる」を入れる前に offline で測る
- watch の reconnect の中の connect の失敗は、今も `isReconnectable` を通らずに回数を数えるだけ。`connectFailed` の行は、watch の本体が
  connect の失敗を受け取るようになったときに使われる (191 のテストでは実行時に観測できない)
- 判断 2 (分類の関数を共有しない) は 191 でも守った: one-shot の再試行は `isSMBConnectionLoss`、再接続は `isReconnectable` で別々に決める
