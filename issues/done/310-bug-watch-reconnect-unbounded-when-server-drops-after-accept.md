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

## 決定 (2026-12-22)

- 再接続の失敗の回数 (`reconnectAttempts`) は今どおり受理で 0 に戻す。別に、受理から 10 秒未満で失われた購読を続けて数える回数
  (`shortSubscriptions`) を持ち、同じ backoff と `maxReconnectAttempts` を掛ける。10 秒以上もった購読で 0 に戻す。
  判定は `SMBWatchReconnectPolicy.isShortLived` (`shortestStableSubscription` = 10 秒)、時刻は `SMBWatchSubscriptionAcceptance.acceptedAt` (最初の受理を残す)。
- 10 秒はユーザー決定 (2026-12-22。候補は 10 秒 / 60 秒 / 受信の timeout に合わせる)。受け入れた代償: 受信の timeout が 10 秒未満のセッションで
  静かなディレクトリを watch すると、timeout のたびに短い購読と数えられ、`maxReconnectAttempts` 回で終わる (今までは無期限に続いた)。
- 却下した設計: 1 つの回数で「受理で 0 に戻してから +1」にする案は上限に届かない。共有の回数を受理で戻さない案 (最初の設計) は、
  opus の反証で P1 になった (サーバの再起動中の失敗 4 回を持ち越し、受理の後の 1 回の短い切断で上限に達する)。60 秒の案は、受信の timeout が 30 秒のような普通の値の
  静かな watch を約 3 分で終わらせる (同じ反証の P2)。
- warn `watch_reconnect_failed` の message に `stage=` (`reconnect` / `resubscribe` / `short_subscription`) を足した。

## 対応方針 (起票時の案)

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
- 2026-12-22: 直した。commit「fix(watch): 受理の直後に切れる購読も数えて待つ (issue 310)」
  - 確かめたこと: `bin/linux-test unit` 1452 本 failure 0、macOS の `swift build` と `make lint`、Linux の E2E (smb302-encrypted-required 6 本・smb311-signing-required 4 本) が緑。
  - 変異 (どれも狙ったテストが赤): 短い購読を数えない (修正を外す) / `<` を `<=` / 受理の前の失敗で短い回数を 0 に戻す / 受理で再接続の回数を戻さない /
    長い購読で短い回数を戻さない / 受理の時刻を上書きする / 受理の時刻を作った時点の値にする。
  - 反証レビュー (opus) 2 周。1 周目は P1 なし、P2 3 件 (長い購読での 0 戻し・最初の受理を残すこと・受理の時刻を読む位置を守るテストが無い) をテストで直した。
    2 周目は 310 について P1・P2 なし。
  - 残る制約 (受け入れ。直さない):
    - 受理から 10 秒を少し超えて切れるサーバ (例: 11 秒) は、今も上限なしに再接続する。1 周に 10 秒以上かかるので頻度には下限がある。
      寿命には、喪失の後の CLOSE の待ちと、受理の後の `onChange` の時間も入るので、それらが 10 秒かかれば受理の直後に切れるサーバも同じ扱いになる。
    - `maxReconnectAttempts` は連続した失敗の合計の上限ではなくなった。短い購読と再購読の失敗が交互に起きると、受理のたびに再接続の回数が 0 に戻る
      (合計は有限。limit 5 で 20 回台)。doc は「counted separately」と書いた。
    - `testASubscriptionIsAgedFromItsFirstAcceptanceNotItsLatestChange` は、`markAccepted` が受理済みでも時計を読むことに依存する。
      「受理済みなら読まない」に変えると、挙動は正しいままテストが赤になる。
  - テストを 3 本足したことで、Linux の `swift test --skip` がテスト名の引数の上限を超えた。0316 で直した。

- 2026-12-22: push 後の CI (b3e8363 と、それを含む 49cbe0a) で確かめた。
  - b3e8363 (`bin/ci/verify-agent-push`) の結果:
    - 緑: E2E (run 50985695698)、Performance (run 50985695505。回帰の gate を通過)、Issues。
    - Test (run 50985695833) は Linux・macOS-15・tsan の job が緑。
    - build-test は 2 回 cancelled (macOS の runner を取れなかったのと、後続の push の concurrency)。
    - analyzer-rules は 278 の commit 866202c から入った赤で、この変更と無関係 (278 の側で c00bd61 で直った)。
  - 49cbe0a の Test (run 50992696161) では build-test が緑。macOS の unit は 1445 本で failure 0、`SMBWatchReconnectBackoffTests` の 17 本が passed (job の log で数えた)。
