# 188 bug: 自分で transport を閉じた原因 (diagnosticError) が、待っている操作に届かない

起票日: 2026-12-05
関連: [139](done/139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md), [187](done/187-design-library-has-no-always-on-warn-sink-for-swallowed-failures.md), [191](191-bug-connect-failures-retried-as-connection-loss-and-cause-discarded.md), [195](195-chore-error-handling-audit-low-findings-and-rejections.md)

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

- [ ] 意図を決める (139・187・191 と合わせる)

## 判断 (2026-12-06)

ユーザー許可 (2026-12-06) により、opus の反証レビューの上で推奨を採った。

- 方針 1 を採る: 原因は 187 の warn にだけ出し、待っている操作には今と同じ `connectionClosed` を返す。到達しない `?? diagnosticError` は消して理由をコメントに書く
- レビューで確かめたこと: `terminateTransportWithoutJoin` の中で `failWire` が必ず `wireFailure` を入れるので、`?? diagnosticError` には届かない (消しても挙動は変わらない)
- 残る条件: 187 の決定は「client / session の init に sink を渡す」だが、`SMBClient` と `SMBee` は static の API だけを持つ enum で init が無い。smbcli の get・ls・stat・put と 191 の `withSession` はこの one-shot の経路を通るので、one-shot へ sink を渡す道 (全部の overload に引数を足す / TaskLocal) を 187 で決めるまで、one-shot の経路では原因がどこにも出ない。187 の実装で先に決める
