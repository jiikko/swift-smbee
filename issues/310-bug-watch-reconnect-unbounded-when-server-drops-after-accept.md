# 310 (bug): watch の再購読がサーバに受理された直後に切れ続けると、再接続が待ちも上限も無く繰り返される

起票日: 2026-12-18

## 概要

PR #31 (issue 277) の反証レビュー (opus、2026-12-18) で見つかった。#31 は「再接続は成功するが再購読が失敗し続ける」場合に再接続の回数を
`maxReconnectAttempts` で打ち切るようにした。ただし、再購読がサーバに受理された (`wasAccepted`) 後で失敗したときは、回数を 0 に戻し、
待ち (backoff) を通らずにすぐ再接続する。受理した直後に毎回切れるサーバでは、この経路が待ちも上限も無く繰り返される。

#31 の前の master も同じ挙動なので、#31 が入れた退行ではない (master は受理の前の失敗でも回り続けた。#31 で、上限が掛からない形は受理の後に落ちる形だけに縮んだ)。277 の不変条件「再接続の回数は有限」が、この形では成り立たない。

## 詳細

`SMBClientSession.withChangeNotifications` (#31 の後の `Sources/SMBee/SMBClientSession.swift`) の catch で、`recovery.wasAccepted` が真なら
`reconnectAttempts = 0` にし、`waitAfterWatchFailure` を呼ばずに再接続の loop に入る。`wasAccepted` は CHANGE_NOTIFY の interim
(STATUS_PENDING) か、直接の final を受けたときに立つ。

起きる手順 (コードを読んで辿った。実サーバでは再現していない):

1. 再接続が成功する
2. CHANGE_NOTIFY に STATUS_PENDING が返る (受理された)
3. すぐに STATUS_NETWORK_NAME_DELETED が来るか、接続が落ちる
4. `wasAccepted` が真なので回数が 0 に戻り、待たずに 1 へ戻る

NOTIFY_ENUM_DIR を返してから落ちるサーバも同じ経路に入る。#31 のテストの fixture `.afterPending` はこの形で、「0 に戻る」を期待値として固定している。

## 対応方針 (案。実装の前に決める)

- 受理された後の失敗でも、最低 1 回は backoff を通す
- または、受理されてから一定の時間かイベントを経たときだけ回数を 0 に戻す

どちらでも、`.afterPending` のテストの期待値を変えることになる。`maxReconnectAttempts` の公開 doc
(「An accepted CHANGE_NOTIFY ... does [reset], even on a quiet directory」) と smbcli の help も変わる。

- この経路は `waitAfterWatchFailure` を通らないので、warning `watch_reconnect_failed` も出ない。caller に見えるのは毎周の `onChange(.overflow)` だけ。
  直すときは warn を出す (`warn-log-on-unexpected-behavior`)

## 関連

- 277 (PR #31): 受理される前の失敗に回数の上限と待ちを入れた
- 291: 再接続の判定を `SMBWatchReconnectPolicy` に移した

## 進捗

- 2026-12-18: 起票 (PR #31 の反証レビューの P2 から)
- 指摘は opus の敵対的レビューから来たもので、catch の経路は main がコードで確かめた
- 2026-12-18: 本文を opus の反証レビューに通した。主張はどれも反証されなかった (`reconnect()` にも待ちは無く、上限を見るのは
  `waitAfterWatchFailure` の中だけ。issues/ に同じ記録は無い。277 の「購読が成り立った後の切断は 0 から数え直す」の決定が残した穴)。
  補足の 3 点 (master との差・warning が出ない・公開 doc) を本文に足した
- 2026-12-18: PR #31 (277) を merge した (cc1e4ed)。この issue は継続
