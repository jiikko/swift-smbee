# 191 bug: 接続前の失敗が接続の断として再試行され、原因 (errno・名前解決の結果) が捨てられる

起票日: 2026-12-05
関連: [139](done/139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md), [124](done/124-bug-one-shot-api-has-no-request-timeout.md), [188](188-bug-self-initiated-transport-close-cause-never-reaches-waiters.md), [148](148-bug-nwconnection-transport-errors-bypass-connection-loss-classification.md), [195](195-chore-error-handling-audit-low-findings-and-rejections.md)

## 概要

2 つの層が、接続の失敗の原因を順に落としている。

**(1) `POSIXSocketTransport.connectBlocking`** (`Sources/SMBee/POSIXSocketTransport.swift`)

- `getaddrinfo` が 0 以外を返すと、戻り値を見ずに `SMBTransportError.invalidAddress` を投げる。一時的な名前解決の失敗 (`EAI_AGAIN`) も「不正なアドレス」になる
- 候補ごとの `socket()` / `connect()` の失敗は、時間切れ以外は捨てて次の候補へ進み、全部失敗すると `socketFailure("connect failed")` を投げる。
  `ECONNREFUSED`・`EHOSTUNREACH`・`ENETUNREACH`・`EMFILE` の区別は残らない。候補を 1 つも試せなかった場合 (全部の `socket()` が失敗) も同じ error になる

**(2) one-shot の `SMBClient.withSession`** (`Sources/SMBee/SMBClientAPI.swift`) と `Error.isSMBConnectionLoss`

- `isSMBConnectionLoss` は `connectionClosed`・`socketFailure`・`timedOut` を真、`invalidAddress` を偽にする
- `withSession` は `session.connect()` の失敗もこの判定に通す。真なら 1 回だけ作り直して再試行し、それも失敗すると **元の error を捨てて** `SMBError.connectionLost(operation:)` を投げる

組み合わせると、分類が逆になる: 接続を断られた (恒久の見込みが高い) は再試行され、名前解決の一時的な失敗は再試行されない。

## 発火条件

- 止まっているサーバ・閉じた port に one-shot の API を呼ぶ: 利用者は「`connectionLost`」だけを受け取る (断られたのか・届かないのか・時間切れかが分からない)。
  `withSession` の呼び出し 19 のうち、再試行つきの 9 (ECHO・READ・LIST・QUERY_INFO・QUERY_SECURITY・READLINK・STAT と、渡す前だけ再試行する 2) は接続を 2 回試みる。
  `.never` の 10 (UPLOAD・COPY・DELETE・MKDIR・RENAME・SET_METADATA・SET_SECURITY・CHANGE_NOTIFY) は 1 回だけ試し、最初の失敗をすぐ `connectionLost` に包む (原因を捨てる点は同じ)
- DNS が一時的に引けない: 再試行されず `invalidAddress` (利用者には host 名の誤りに見える)
- file descriptor が尽きている (`EMFILE`): 「connect failed」になり、再試行される
- 実行では再現していない (コードを読んで導いた)。`NWConnectionTransport` の側の分類は 148

## 対応方針

- `connectBlocking`: 候補ごとの失敗 (errno と、どの呼び出しか) を集めて、投げる error に入れる。`EAI_AGAIN` は一時的な失敗として `invalidAddress` にしない。
  `EMFILE` / `ENFILE` (手元の資源の枯渇) は再試行の対象にしない。errno を `socketFailure` の文字列に詰めると分類が文字列の照合になるので、
  **構造のある値 (errno の数値と操作) を持つ形にする**。`SMBTransportError` は公開の型なので `docs/api-stability.md` の判断が要る
- `withSession`: 接続が確立する前の失敗は「接続の断」ではないので、包まずに元の `SMBTransportError` を投げる。再試行するかは原因で決める
  (断られた・届かないは再試行しない。connect の時間切れを再試行するかは決める)。接続した後の断だけを `connectionLost` にし、包む前に原因を warn に出す (187)
- `connectionLost` に原因を持たせるかは、139 の案と 188 の方針 2 と同じ判断なので 1 回で決める
- 先に確かめる: `SMBOneShotListRetryTests.testListReportsConnectionLostWhenRetryAlsoDrops` (done/123) は、2 回の断で `connectionLost("LIST")` と作り直しの回数 2 を固定している。
  台本の断が接続の後なら衝突しない (未確認)

## テスト

- `POSIXSocketSyscalls` の差し込み口で `socket()` / `connect()` の errno を注入し、投げる error と `isSMBConnectionLoss` を assert する。分類を戻す変異で赤。
  `getaddrinfo` はこの差し込み口を通らず直接呼ばれているので、`EAI_AGAIN` を試すには名前解決の差し込み口を足す
- 接続を断る fake の transport で、`connect` が 1 回しか呼ばれず、元の error の型が出ること
- transport の挙動が変わるので `make test` → `bin/e2e/container-samba.sh` → `make smoke`

## 進捗

- [ ] error の形を決める (139・188 と合わせる)

## ユーザー決定 (2026-12-06): 139 の案 A と一緒に入れる

接続が確立する前の失敗は包まずに `SMBTransportError` のまま投げ、smbcli は 139 の案 A で `SMBTransportError` も終了コード 5 に分類する。止まったサーバに `smbcli get/ls/stat` を打ったときの終了コード 5 と JSON の category は変えない (変わるなら同じ変更で docs/smbcli-exit-codes.md と smbcli-json.md を直す)。

opus の反証レビュー (2026-12-06) が挙げた条件:
- 「確立前」は `transport.connect` の失敗 (`transport_connect_failure`) に限る。`session.connect()` の全体にすると、NEGOTIATE の途中の一時的な断が再試行されなくなる
- `SMBProbe.probe` も同じ再試行と `connectionLost("PROBE")` に包む処理を持つ。同じ止まったサーバで probe と get の終了コードが割れないよう、probe も同じ分類に寄せる
- connect の時間切れが `SMBTransportError.timedOut` のまま出ると、`operationTimeout` の時間切れと見分けられなくなる (今は `connectionLost` なので見分けられる)。errno と操作を持つ構造のある値の形と一緒に決める
- `EAI_AGAIN` をどの case で返すかは公開の値の意味の変更になる。`NWConnectionTransport` と利用者の transport には内部の分類が効かない (148)
- 190 の `SMBRecursiveFailure.init(path:error:)` は `error as? SMBError` なので、one-shot の再帰の接続の失敗が素の `SMBTransportError` に変わると `error` が nil になる。190 の `SMBRecursiveFailure.error` の扱いを先に決める
- done/123 のテストの断りは QUERY_DIRECTORY の後 (`SMBStaticListRetryScriptTransport`) なので、この変更とは衝突しない (レビューが確かめた)
- 187 で継続 (2026-12-06): 包む前の原因の warn は `SMBSession.warn` に reason を足して出せる (one-shot は入口の `withWarningHandler` の handler が session に渡る)。reason は `SMBWarningReason` と docs/api-stability.md の一覧を揃える
- 139 で継続 (2026-12-06): 案 A が入った。smbcli は素の `SMBTransportError` も 5 / smb に分類する (`cliErrorOutcome`)。接続前の失敗を包まずに投げても、止まったサーバへの get / ls / stat の終了コード 5 は変わらない
