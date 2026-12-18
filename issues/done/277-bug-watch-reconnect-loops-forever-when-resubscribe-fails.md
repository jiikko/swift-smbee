# 277 (bug): watch の再接続が、再購読で落ちるサーバに対して上限なく繰り返す

起票日: 2026-12-17

## 概要

`SMBClientSession.withChangeNotifications(autoReconnect: true)` は、再接続 (`reconnect(expectedGeneration:)`) が通った時点で
`reconnectAttempts` を 0 に戻し、`onChange(.overflow)` を呼んでから、ループの頭で再購読 (`watchChanges`。CREATE と CHANGE_NOTIFY) する。
再接続の後の待ち (`SMBWatchReconnectPolicy.backoff`。2 秒から倍にして最大 30 秒) は、再接続そのものが失敗したときにしか入らない。

このため、再接続 (NEGOTIATE・SESSION_SETUP・TREE_CONNECT) は受けるが、再購読の CREATE か CHANGE_NOTIFY で接続を落とす
(または接続を保ったまま再接続できる種類の status を返す。下の詳細) サーバに対しては、
「再接続 → overflow → 再購読で接続断 → 再接続 …」を待ちなしで繰り返し、`maxReconnectAttempts` に届かない。利用者には overflow が出続け、
`watch` は終わらない (smbcli で `--operation-timeout` を付けたときだけ、その期限で終わる。ライブラリにはその上限が無い)。

PR #15 (issue 275) のレビューで見つかった (2026-12-17)。275 はこの挙動を文書に書いただけで、変えていない。

## 詳細

- 該当: `Sources/SMBee/SMBClientSession.swift` の `withChangeNotifications(path:filter:watchTree:autoReconnect:maxReconnectAttempts:onChange:)`。
  `reconnectAttempts = 0` が再接続の成功の直後にあり、再購読の成功を待たない
- 再購読の失敗が `SMBWatchReconnectPolicy.isSubscriptionFailureReconnectable` で偽になる error (ACCESS_DENIED は `.authentication`) なら throw するので、この形にはならない。
  繰り返すのは、再購読の段の失敗が再接続できる種類のとき: 接続断・transport の失敗のほか、接続を保ったまま返る NETWORK_NAME_DELETED (`.shareUnavailable`)、
  USER_SESSION_DELETED と NETWORK_SESSION_EXPIRED (`.connectionLost`。`SMBFailureKind.init`) も含む
- smbcli の `watch --reconnect` がこの経路を使う (`Watch.run`)。一回きりの `SMBee.withChangeNotifications` は再接続しないので対象外
- 実サーバで起きたという報告は無い。コードを読んだ上での指摘。上限や待ちを assert するテストは無いが、
  `SMBClientCloseReconnectRaceTests.testRepeatedReconnectableReceiveFailuresReportOverflowEachTime` が今の形 (再購読のたびに落ち、待ちなしで overflow と再接続が 2 回続く)
  を期待している。直すときはこのテストも同じ変更で直す (待ちの sleeper を差し込まないと、本物の 2 秒の待ちに入る)

## 期待する動作

- 回数は「再購読まで通った」ときにだけ 0 に戻す。再接続は通ったが再購読で落ちたものは、失敗した 1 回として数え、待ちを入れる
- その結果、再購読で落ち続けるサーバでも `maxReconnectAttempts` 回で最後の error を返す

## 対応方針 (案。実装の前に決める)

- 「再購読まで通った」をどこで判定するか: CREATE が通り、CHANGE_NOTIFY が受理された (STATUS_PENDING の中間応答を受けた) 時点が候補。
  「最初の最終応答」は採らない: 静かなディレクトリでは CHANGE_NOTIFY の long poll が受信の期限 (`.transportTimedOut`。smbcli は `--timeout` を渡す) に先に当たるので、
  正常に動いている watch の期限切れを毎回失敗に数え、上限で終わらせてしまう (`SMBChangeNotifyReceiveTimeoutTests`)。
  `watchChanges` の中に、購読が成り立った合図を外へ渡す口が要るかを先に調べる
- 購読が成り立った後に落ちた接続断 (長く動いた後の通常の切断) は、今どおり回数を 0 から数え直す。区別できないと、長時間動く watch が
  累積で上限に達してしまう
- テスト: 再接続の応答は返し、CREATE で接続を落とす fake (と、接続を保ったまま NETWORK_NAME_DELETED を返す fake) を連ねて、`maxReconnectAttempts` 回で error が返ることと、試行の間に待ち
  (`waitBeforeReconnect`) が入ることを見る。待ちの回数で見て、壁時計は使わない。今の実装で赤になることを先に確かめる
- 文書: 275 で書いた「overflow は再購読の完了を意味しない」、`maxReconnectAttempts` の doc の「Reset to zero after any successful resubscribe」
  (今のコードは再購読でなく再接続の成功で 0 に戻すので、今も実装と食い違う)、smbcli の `watch --reconnect` の help
  (「A failed reconnect is tried again after 2s, 4s, 8s and 16s」) を、直した挙動に合わせる

## 関連

- 275 (PR #15): overflow と再購読の順を文書にした
- [267](267-bug-watch-reconnect-retries-credential-provider-transport-error.md): 再接続の失敗の分類 (`isReconnectFailureRetryable`)

## 進捗

- 291 (watch の再接続の判定を `SMBWatchReconnectPolicy` に移した) を done にしたときに引き継いだ: `Sources/SMBee/SMBFailureKind.swift` の冒頭のコメントが、もう無い
  `SMBClientSession.isReconnectable` を指している (正しくは `SMBWatchReconnectPolicy.isSubscriptionFailureReconnectable`)。
  この issue の本文の `reconnectBackoff`・`isReconnectFailureRetryable` も 291 の前の名前なので、着手するときに今の名前で読み直す
  → 2026-12-18 に SMBFailureKind.swift のコメントと、この本文の `reconnectBackoff`・`isReconnectable` を今の名前に直した (`isReconnectFailureRetryable` は名前が変わっていない。`SMBWatchReconnectPolicy` の static になっただけ)。

- [x] 起票と反証レビュー (2026-12-17、opus の read-only 1 体)。崩れなかった主張: ループは実在する (待ちは再接続の失敗の catch の中だけ)、
  ほかに止めるもの (世代の検査・`performReconnect`・`reconnectInfo`) は無い、ACCESS_DENIED は throw する、smbcli の `watch --reconnect` が通り一回きりの watch は
  再接続しない (`retry: .never`)、同じ記録の issue は無い。採った指摘: 再接続できる status でも起きる・「最初の応答」の案は静かな watch を壊す・今の形を期待する既存のテスト・
  smbcli の help・`--operation-timeout` の上限
- [x] 判定の位置を決める
- [x] 赤のテストを書く
- [x] 直す・文書を合わせる
- 2026-12-18: 275 (文書) と 291 (判定を SMBWatchReconnectPolicy に移した) を done にした。この issue の挙動の修正は継続

## 対応と確認 (2026-12-18)

- 接続や CREATE の成功だけでは回数を戻さず、その watch の最初の CHANGE_NOTIFY に相関する STATUS_PENDING を reader が受理したとき、または最終応答から通知・overflow を取り出せたときだけ失敗を数え直す。他の watch は別の要求 ID と状態を持つ。再接続後、再購読前に呼ぶ gap の overflow は成功の合図にしない。
- 再接続と再購読は同じ連続失敗回数を使う。初回は待ちなし、上限前に 2 秒から最大 30 秒の待ちを入れ、上限では最後の失敗を返す。close、取消、利用者の callback の失敗の扱いは変えない。
- 公開 API を使う合成テストで CREATE の切断、接続を保ったままの NETWORK_NAME_DELETED、CHANGE_NOTIFY 受理前の切断を比較した。修正前は 3 回の上限を超え、どの場合も待ちが 0 回だった。修正後は接続 3 回、仮想待ち 2 秒・4 秒で最後の失敗を返した。STATUS_PENDING 後に通知のない場合と、pending を経ずに最終応答を得た場合を混ぜても、各受理後に 2 秒から数え直す。実サーバで障害が起きたとする記録ではない。

## merge の前の反証レビュー (2026-12-18、opus、PR #31)

- P2: 受理された直後に毎回切れるサーバでは、回数が 0 に戻り、待たずに再接続が繰り返される。前の master も同じ挙動で、この PR の退行ではない → 310 に切り出した
- P3 (受け入れた): `waitAfterWatchFailure` の先頭の取り消しの検査が warn より前にあり、取り消しと重なった失敗は warning を出さない。
  再購読の失敗の後の backoff の間の close・取り消しのテストが無い。`docs/api-stability.md` の行は「directory を開く間の切断」と書くが、
  数えるのは `isSubscriptionFailureReconnectable` の全部 (CREATE の NETWORK_NAME_DELETED を含む)。上限に達した最後の回も `retryable=true` と出る
- 素通りの確認: 再接続の直後に回数を 0 に戻す形に戻すと、足した 3 本のテストはどれも赤になる (レビューが assert を辿った。実行はしていない)
- squash で merge (cc1e4ed)
