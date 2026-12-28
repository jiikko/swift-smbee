# 188 bug: 自分で transport を閉じた原因 (diagnosticError) が、待っている操作に届かない

起票日: 2026-12-05
関連: [139](139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md), [187](187-design-library-has-no-always-on-warn-sink-for-swallowed-failures.md), [191](191-bug-connect-failures-retried-as-connection-loss-and-cause-discarded.md), [195](195-chore-error-handling-audit-low-findings-and-rejections.md)

## 概要

`SMBSession.terminateTransportWithoutJoin(cause:diagnosticError:)` (`Sources/SMBee/SMBClient.swift`) は次の順で動く。

```swift
failWire(error: SMBTransportError.connectionClosed, recordFirstFault: false)
let terminalError = wireFailure ?? diagnosticError ?? SMBTransportError.connectionClosed
```

`failWire` は `wireFailure = wireFailure ?? error` を必ず入れるので、次の行の `wireFailure` は nil にならず、**`?? diagnosticError` には到達しない**。
待っている操作 (pending の応答・read / write の transfer) が受け取るのは、前からあった `wireFailure` か `connectionClosed` で、閉じた原因は
`SMBEE_PERF=1` のときの `[wire] close_transport` の行にしか出ない。

原因が `connectionClosed` に置き換わるのは、先に `failWire` を通らずに `beginSessionFaultTerminalization` へ来る経路 (反証レビュー 2026-12-05 で確認):

- `requestDidTimeOut` (`cause: "request_timeout"`): `timedOut` を受け取るのは時間切れになった要求だけで、同じ session の他の待ちと後の操作は `connectionClosed`
- 後片付けの CLOSE が pending のときの受信の失敗 (`cleanup_close_receive_failure`)
- 認証の後の送信の失敗 (`post_auth_send_failure`)

受信の断で始まる普通の場面は別の流れで、`terminateForReceiveFault` が先に `failWire(error)` で本当の error を入れるので、待ちは本当の error を受け取る (この issue の対象ではない)。

## 発火条件

- ある要求が request の時間切れになると session が閉じ、同時に待っていた他の操作と、その後の操作は理由の無い `connectionClosed` を受け取る (時間切れだったことが分からない)
- keepalive の ECHO が、wire は生きたまま status や decode の error で失敗して `closeTransportAndWait(cause: "keepalive_echo", diagnosticError:)` が呼ばれたとき、その後の操作は `connectionClosed` を受け取る
  (ECHO が受信の断で失敗したときは、先に受信の側が本当の error を入れて閉じるので、この経路は何もしない)
- 書いた人が原因を届けるつもりだったのか (式の順の誤り)、届けないつもりだったのか (`?? diagnosticError` が残骸) は、コードからは決まらない
- 実行では再現していない (コードを読んで導いた)

## 対応方針 (先に意図を決める)

1. **原因はログ (187 の warn) にだけ出し、待っている操作には今と同じ `connectionClosed` を返す。到達しない `?? diagnosticError` は消して、理由をコメントに書く** [推奨]。
   失うもの: 呼び出し側は error の値から原因を読めないまま
2. 接続の断の分類を保ったまま原因を付ける (原因を持つ接続の断の型)。139 の分類の一本化と、191 の「`connectionLost` に原因を持たせるか」と同じ判断なので、1 回で決める。
   失うもの: 公開の error の形が変わる (`docs/api-stability.md` の判断)

**採らない案: `diagnosticError` をそのまま `failWire` に渡す**。`isReconnectable` と `isSMBConnectionLoss` は error の型で分類するので、
watch の autoReconnect が再接続せずに止まり、one-shot の経路の smbcli の終了コード 5 も外れる (session の経路は今も 1。139)。cleanup の ledger の上限の `invalidValue` を渡すと、再試行されない型に変わる。

## テスト

- request の時間切れと、status の error で失敗する ECHO を注入し、他の待ちと次の操作が受け取る error の型 (接続の断として分類されること) と、原因が warn に出ることを assert する
  (受信の断で注入すると、この経路を通らない)
- transport の teardown を触るので `make test` → `bin/e2e/container-samba.sh` → `make smoke`、`make lint-analyze`

## 進捗

- [x] 意図を決める (139・187・191 と合わせる): 方針 1 (下の「判断」)
- [x] 実装・テスト・文書 (下の「実装」「テスト」)
- [x] 検証 (下の「検証」)

## 判断 (2026-12-06)

ユーザー許可 (2026-12-06) により、opus の反証レビューの上で推奨を採った。

- 方針 1 を採る: 原因は 187 の warn にだけ出し、待っている操作には今と同じ `connectionClosed` を返す。到達しない `?? diagnosticError` は消して理由をコメントに書く
- レビューで確かめたこと: `terminateTransportWithoutJoin` の中で `failWire` が必ず `wireFailure` を入れるので、`?? diagnosticError` には届かない (消しても挙動は変わらない)
- 残る条件: 187 の決定は「client / session の init に sink を渡す」だが、`SMBClient` と `SMBee` は static の API だけを持つ enum で init が無い。smbcli の get・ls・stat・put と 191 の `withSession` はこの one-shot の経路を通るので、one-shot へ sink を渡す道 (全部の overload に引数を足す / TaskLocal) を 187 で決めるまで、one-shot の経路では原因がどこにも出ない。187 の実装で先に決める
- 187 で継続 (2026-12-06): 187 は one-shot へ handler を渡す道を `SMBClient.withWarningHandler` (TaskLocal) に決めた。one-shot の経路でもこの issue の警告が出る

## 実装 (2026-12-06)

方針 1 (原因は警告にだけ出し、待ちには今と同じ `connectionClosed` を返す) を、187 の警告の口で入れた。

- `terminateTransportWithoutJoin(cause:diagnosticError:onFault:)`: session が自分で見つけた fault で閉じる経路 (`onFault: true`) で、
  先に wire の fault が記録されていない (待ちが原因を受け取らない) ときだけ、`SMBWarning` の reason `session_closed_on_fault` を
  `cause=<cause>` と error つきで 1 回出す (`reportFaultClose`)。error が `isExpectedDuringCleanup` (`connectionClosed` / `socketFailure` / 取り消し) なら出さない
  - `onFault: true` を渡す経路: `beginSessionFaultTerminalization` の全部 (request_timeout・send_failure・transfer_send_failure・cancel_tombstone_limit・
    cleanup_deadline_at_or_after_fixed_boundary・cleanup_close_receive_failure ほか)・`beginWireDrainTerminalization` (wire_drain_* の 5 つ)・
    `beginTransferDrainTerminalization`・read / write_transfer_drain_timeout の `closeTransportAndWait`
    （`cancel_tombstone_limit` は、→ [0353](../0353-bug-many-operations-at-once-close-a-healthy-connection.md) で上限ごと外した。2026-12-28）
  - `close()`・失敗した connect / 操作・reconnect・keepalive_echo など、呼び出し側が閉じる経路は `onFault: false` で、警告しない
- `performDemuxSend` の送信の失敗は `closeTransport` から `beginSessionFaultTerminalization` に替えた (ほかの送信の失敗の経路と同じ入口)
- 到達しない `?? diagnosticError` を消し、待ちに `connectionClosed` を渡す理由 (timedOut は待ち自身の時間切れに読める・invalidValue / CancellationError は
  watch の再接続と smbcli の終了コード 5 を止める) を `terminateTransportWithoutJoin` のコメントに書いた
- `wireEndReported`: `session_closed_on_fault` か `cleanup_ledger_limit` を出したら立て、同じ終わりで失敗した keepalive の ECHO の `keepalive_failed` を出さない
  (`warnUnlessWireEndReported`)。後片付けの要求 (CLOSE・UNLOCK・LsarClose・TREE_DISCONNECT) の警告は止めない: 自分が時間切れになった後片付けの要求は、
  自分の reason と detail (CLOSE・UNLOCK なら file=) で警告する。待っていただけの後片付けの要求は `connectionClosed` を受け取り、前と同じく警告しない
- 文書: `docs/api-stability.md` の reason の一覧、DocC `ErrorsAndCancellation.md` の Warnings

## テスト (Tests/SMBeeTests/SMBWarningTests.swift)

- `testRequestTimeoutReportsOnceThatTheSessionClosedTheWire`: 2 本の READ の片方を時間切れにし、`timedOut` と `connectionClosed`、警告は `session_closed_on_fault` 1 件 (cause と error の文)
- `testKeepaliveEchoTimeoutReportsOnlyThatTheSessionClosedTheWire` / `testKeepaliveEchoSendTimeoutReportsOnlyThatTheSessionClosedTheWire`: ECHO の時間切れ・送信の時間切れで `keepalive_failed` が出ない
- `testCleanupUnlockThatTimesOutWarnsBesideTheSessionClose`: 時間切れの UNLOCK は `session_closed_on_fault` と `unlock_failed` の 2 件
- `testWireDrainDeadlineReportsThatTheSessionClosedTheWire`: wire drain の締め切り
- `testReceiveFailureDoesNotWarn` / `testClosingDuringAPendingRequestDoesNotWarn`: 待ちが原因を受け取る・呼び出し側が閉じるときは出ない
- `testFailedKeepaliveEchoIsReported` を keepalive の終わりまで待って完全一致にした
- 実装をわざと壊して落ちるかを確かめた (どれも想定のテストが赤): 警告を消す / `!waitersGetTheCause` を外す / `failWire` に diagnosticError を渡す /
  `warnUnlessWireEndReported` の検査を外す / `closeTransportAndWait` が常に `onFault: true` を渡す / 時間切れの UNLOCK の警告を `wireEndReported` で止める / wire drain の `onFault: true` を外す
- 既存の `SMBOneShotRequestTimeoutTests` (LsarClose の時間切れで `lsar_close_failed` が出る) は通る

## 実装の敵対的レビュー (1 周目 opus 2 本: 壊す・回帰 / テストの素通り)

採ったもの:
- P1: 最初の実装は `wireEndReported` で後片付けの警告まで止めたため、時間切れの LsarClose で `lsar_close_failed` が出ず
  `SMBOneShotRequestTimeoutTests.testOneShotLookupSIDsReturnsNamesWhenServerGoesSilentBeforeLsarCloseResponse` が赤になる。時間切れの CLOSE / UNLOCK の警告も file= を失う
  → 後片付けの警告は止めず、`keepalive_failed` だけを止める形に直した (共有の session で無関係の `unlock_failed` を落とす、actor の hop の後に読む問題も一緒に消えた)
- P2: DocC の「ただの接続の断は報告しない」は偽だった (ETIMEDOUT / EAGAIN は `timedOut`、NWError は `.unclassified` で報告する) → 報告しないのは `connectionClosed` / `socketFailure` だけ、と書き直した
- P2: DocC の「他の待ちは `connectionClosed`」は、先に `failWire` を通る経路 (post_auth_send_failure・cancel_send_failure・post_auth_transfer_admission_failure・
  messageId の無い send_failure・post_auth_transfer_cancel_before_send) では偽 (待ちは元の error を受け取り、警告は出ない) → 「待ちが原因を受け取らないときだけ報告する」と書き直した
- テストの穴: wire drain の経路・後片付けの時間切れ・keepalive の既存テストの緩さ・空振りのコメント・ECHO の時間切れの error の文 → テストを足し、直した
- `terminateTransportWithoutJoin` の `onFault` の説明の誤り (時間切れの要求自身は `timedOut` を受け取る・transfer drain は `closeTransportAndWait` から true を渡す) → 直した

採らなかったもの (理由):
- `terminalError` を `wireFailure ?? diagnosticError ?? …` に戻しても挙動は変わらない (`failWire` が必ず `wireFailure` を入れる)。テストできない等価な形なので、テストは足さない
- `close_barrier_timeout` / `upload_cleanup_incomplete` と `session_closed_on_fault` が同じ停止で並ぶ: 前者は barrier・後片付けの未完という別の事実を述べるので二重にしない
- `performDemuxSend` の差し替えで join が二重に予約される: 2 本目の `terminateTransportWithoutJoin` は false を返し、join は別の Task で走るので無害 (`terminalizeSendFailureBeforeCreditRefund` と同じ形)

2 周目 (直した差分に opus 1 本):
- P2: DocC と `warnRequestFailure` のコメントの「後片付けの要求は警告を残す」は、その要求自身が時間切れになったときだけ正しい (待っていただけなら `connectionClosed` で黙る)。
  `lsar_close_failed` / `disconnect_failed` は file を持たない → 書き直した
- P3: DocC の「transport の timedOut は報告する」は、普通の受信の失敗 (`failWire` が先) には当たらない / keepalive の文が例外を 1 つ書き漏らす / fault の例の列挙の不足 /
  `reportFaultClose` のコメントが NWError の reset (`.unclassified` で報告する) と食い違う / keepalive のテストのコメントは、ECHO の送信の失敗で先に wire が終わるので検出できないことを述べていた → 直した
- 取り消し: Ctrl-C で止めた転送が送信の途中で `transfer_send_failure` に `CancellationError` を持って来るなら、smbcli が `session_closed_on_fault ... CancellationError` を出しうる
  (本番で届くかは確かめていない)。後片付けの判定 (`isExpectedDuringCleanup`) と揃えて取り消しは報告しない形に決めた (1 周目のレビューの「取り消しは報告する」は採らない)。
  失うもの: 共有の session で 1 本の転送を取り消して wire が閉じても、他の待ちには原因が出ない
- `testCleanupUnlockThatTimesOutWarnsBesideTheSessionClose` が cause を見ていない → 足した

## 検証 (2026-12-06、最後の編集の後に回したもの)

- Linux container の全体のテスト: 1065 件、失敗 0 (skip 30)
- strict の SwiftLint: 149 ファイルで違反 0
- macOS の `swift build`: 通った (Linux の検査が見ない Darwin の Sendable の差を見るため)
- Samba に対する E2E (`SMBeeE2ETests`): smb302-encrypted-required が 22 件中 skip 3・失敗 0、smb311-signing-required が 22 件中 skip 9・失敗 0。
  `make smoke` はこの Mac で動かないので、この 2 つのプロファイルで代えた
- 実装をわざと壊す確かめ 7 本 (上の「テスト」) は、2 周目のレビューの文書とテストの直しの前に回した。直しは文書・コメントと、テストの assert を足しただけ
- push の後 (2026-12-06): dece707 は CI の Performance の Release のテストの build で落ちた。
  `testWireDrainDeadlineReportsThatTheSessionClosedTheWire` が `#if DEBUG` の中だけにある `beginWireDrainTerminalizationForTesting` を
  guard 無しで呼んでいた (`make test`・Test・E2E は debug で build するので緑)。3c0701a (test(warning): wire drain のテストを #if DEBUG で囲む)
  で直し、`bin/ci/verify-agent-push 3c0701a…` は rc=0 (Test・E2E・Performance・Issues が成功)
- 再発防止: repo の CLAUDE.md と docs/testing.md「Performance はテストを Release で build する」に書いた
  (docs: テストが #if DEBUG の中の関数を呼ぶなら囲む)。push の前に機械で止める検査は [255](255-ci-debug-only-symbols-referenced-outside-debug.md) で決める

## 残り

- テストが届いていない経路: transfer drain の締め切り (`beginTransferDrainTerminalization`・read / write_transfer_drain_timeout。→ 0326 の候補 7 で `SMBWarningTests` に 2 本を足した)、
  `performDemuxSend` で送信の前に失敗する場合 (`security.seal` / credit の予約が投げる。ECHO の送信の失敗は先に `terminalizeSendFailureBeforeCreditRefund` が閉じる)、
  取り消しを報告しないこと (`.transportClosed` だけを除く形に戻しても緑。取り消しで閉じる経路に本番から届くか未確認)、`cleanup_ledger_limit` の `wireEndReported = true` (切られた ECHO の `keepalive_failed` を止める)
- `cancelPostAuthRequest` の `.transfer` の枝 (`post_auth_transfer_cancel_before_send`) は `failWire(CancellationError())` を先に呼ぶが、本番の経路から届かない
  (反証レビューで確認) → 254 に切り出した
- smoke: この Mac では `make smoke` が動かない。wire の送受信の形は変えていない (閉じる経路の警告と、送信の失敗の入口の差し替え)
