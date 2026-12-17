# 294 (design): one-shot の listShares / lookupSIDs が withSession を通らず、接続の喪失の扱いが他の one-shot と違う

起票日: 2026-12-18

## 概要

288 の監査 (設計系・entry-parity) で見つかった。`SMBClient.listShares(host:port:credential:timeout:makeTransport:)` と
`SMBClient.lookupSIDs(...)` (`Sources/SMBee/SMBClientAPI.swift`) は connect → `treeConnect(share: "IPC$")` → 操作 → disconnect を
自分で組んでいて、他の one-shot が通る `withSession` を通らない。`withSession` が持つ次のものが、この 2 つには無い。

- 接続の喪失 (`isSMBConnectionLoss`。`transportClosed` (`connectionClosed`・`socketFailure`) と `transportTimedOut`) を `SMBError.connectionLost(operation:)` に変える。
  再試行しない (`retry: .never`) ときも変える。この 2 つは `SMBTransportError` が素のまま出る
- `.oneShotConnectionLost` の warning (session 側の `wireEndReported` は、普通の `connectionClosed` では立たないので、この 2 つでは喪失の warning が出ない)
- `SMBCallerCallbackError` を剥がす (この 2 つには callback が無いので、今は差が出ない)
- 接続の喪失の再試行 (`SMBOneShotRetry.onConnectionLoss`)

## 直すと変わるもの (判断が要る理由)

`withSession` に寄せると、公開の API が投げる error の型が変わる。接続を失ったときに `SMBTransportError` (`connectionClosed`・`socketFailure`・`timedOut`) を
受けていた呼び出し元が `SMBError.connectionLost(operation:)` を受けるようになる。

- `SMBOneShotRequestTimeoutTests` は listShares / lookupSIDs の request timeout で `SMBTransportError.timedOut` が出ることと、試行が 1 回 (`expectedAttempts: 1`) であることを確かめている。
  型はどの案でも変わり、試行の回数は再試行する案で 2 回になる
- `smbcli shares` の終了コードは、どちらの型でも 5 (`docs/smbcli-exit-codes.md` の 5 の行が `shares` を名指ししている)
- `smbcli` は ACL を表示するときに `SMBee.lookupSIDs` で名前を引き、失敗すると SID のまま表示して stderr に "Warning: could not resolve SID names…" を出す (`SMBCLI.swift`)。
  型が変わると、その行に出る error の文が変わる。再試行する案では、応答しないサーバで SID のまま表示に戻るまでの待ちが最大 2 倍になる
- repo の外の利用者 (obaket など) がこの 2 つの error を型で照合しているかは未確認 (手元に checkout が無い)

## 前例

- 139 (done) は、`shares` が one-shot でも素の `SMBTransportError` を通すことを把握したうえで、error の型には手を付けず、`smbcli` の終了コードを 5 に揃えて決着している (docs/smbcli-exit-codes.md の 5 の行)。
  CLI の側の差は既に吸収されているので、残るのはライブラリの利用者から見た型の差と、組み立ての写しだけ
- `docs/api-stability.md` の 265 の行は、callback が投げた `SMBTransportError` を `connectionLost` に包まずに返すように変えている (喪失でない error を包まない向き)。
  one-shot の接続の喪失を `connectionLost` に揃える全体の方針を書いた行は無い

## 選択肢

| 案 | 何が起きるか | 今の挙動から失われるもの |
|---|---|---|
| A. `withSession` (share に "IPC$") に寄せ、`retry: .never` にする | 接続の喪失は `connectionLost(operation: "LIST_SHARES")` などになり、warning も他の one-shot と揃う。再試行はしないので待ちは今と同じ | `SMBTransportError` を型で受けていた呼び出し元は、`connectionLost` を catch するよう直す必要がある。`docs/api-stability.md` に行を足す |
| B. `withSession` に寄せ、`retry: .onConnectionLoss` にする | A に加えて、接続の喪失で 1 回だけ再接続する (読み取りだけの操作なので再試行してよい種類) | A の失うものに加え、応答しないサーバで失敗までの待ちが最大 2 倍になる (smbcli の SID の名前の解決も) |
| C. `withSession` に寄せるが、error を変換しない口を足す | 組み立ての写しは消え、error の型は今のまま | 他の one-shot と error の型が揃わないまま残る。`SMBOneShotRetry` に口が 1 つ増える |
| D. 今のまま | 何も変わらない | 組み立ての写しが 2 つ残り、`withSession` に足すもの (warning・後始末) が届かない |

推奨は A。写しを消して warning と error の型を他の one-shot に揃え、待ちの長さは変えない。再試行 (B) は、利用者から要望が出たときに足せる。

## 範囲の外 (この issue では扱わない)

- credentialProvider を受ける overload が `timeout` を受けないのは listShares に限らない (`SMBClientAPI.swift` の 26 本のうち、受けるのは `securityInfo` と `setSecurityInfo` の 2 本だけ)。揃えるなら別の issue
- `SMBSession.listShares` の中の named pipe の手順の写しは 146 (done) が扱った

## 関連

- 288: この発見を出した監査の記録
- 139 (done): `shares` の終了コードを 5 に揃えた
- 124・215 (done): one-shot の request timeout。191 (done): 接続の確立の前の失敗は包まない
