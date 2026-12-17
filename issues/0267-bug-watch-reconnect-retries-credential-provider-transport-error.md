# 0267 (bug): watch の再接続で、credential provider が投げた接続断の型の error を再試行に数える

起票日: 2026-12-17

## 概要

`SMBClientSession.withChangeNotifications(autoReconnect: true)` の再接続で、利用側の credential provider が
`SMBTransportError` (`connectionClosed`・`socketFailure`・`timedOut`・`connectFailed`・`invalidAddress`) を投げると、watch はそれを
再接続の失敗として再試行に数える。doc は「credential provider が投げたら即座に伝わる」と書いており、挙動と食い違う。
265 の反証レビュー (2026-12-17) で見つかった。265 より前からある挙動で、265 では記録だけした。

## 詳細

- `SMBClientSession.performReconnect` は `try await info.credentialProvider()` の error を包まずに投げる
- watch の loop (`withChangeNotifications` の再接続の catch) は `Self.isReconnectFailureRetryable(error)` で判定する。
  `SMBFailureKind(error)` が `SMBTransportError` を `.transportClosed` / `.transportTimedOut` / `.connectFailed` / `.invalidAddress` に分類するので、
  provider の error も retryable になる
- その結果、`watch_reconnect_failed` の警告を出し、backoff (2s, 4s, …, 最大 30s) を待ってやり直す。`maxReconnectAttempts` (指定しないと 5) に
  達すると、最後の error が伝わる
- doc: `withChangeNotifications` の `maxReconnectAttempts` の説明「A reconnect that fails for a reason other than the connection (a rejected logon or
  share, a credential provider that throws) propagates at once」。`docs/api-stability.md` の 189 の行も同じことを書く
- provider が `SMBError` (`connectionLost` など) を投げた場合も同じ分類を通る。どの case が retryable かは `isReconnectFailureRetryable` の表のとおり
- `performReconnect` を呼ぶのは `reconnect(expectedGeneration:)` で、production の呼び出し元は watch の loop だけ (ほかは `reconnectForTesting`)

## 対応方針

方向は 189 で決まっている: 189 の進捗は「credential provider の失敗 (`.unclassified`) などは 1 回で投げる」と書き、`docs/api-stability.md` の 189 の行が公開の約束にしている。
食い違うのは、provider が接続断の型の error を投げたときだけ。どの案で直すかは着手のときに決める (案 2 は 189 の決定と公開の約束を取り消すことになる)。

1. **provider の error は種類を問わず即座に伝える** (doc に合わせる): `performReconnect` で provider の error を包み (265 の
   `SMBCallerCallbackError` と同じ形の、利用側の error を表す型)、watch の判定の前に解いて投げる。provider が一時的な通信の失敗 (Keychain・
   外部の秘密の保管庫への問い合わせの timeout) を `SMBTransportError` で表していた利用者は、watch が即座に終わるようになる
   - `CancellationError` は包まない (または判定の前に解く)。包むと再接続の `catch is CancellationError` に当たらず、取り消しが `watch_reconnect_failed` の警告と失敗の 1 回に数えられる
     (189 の反証レビューは「provider の取り消しは CancellationError」を崩せなかった主張として記録している)
   - 解く位置は、再接続の catch の中で警告と `throw` より前にする。今の `catch let callerError as SMBCallerCallbackError` は `watchChanges` の do にしか掛かっていない。
     包んだ error は `SMBFailureKind` で `.unclassified` になるので、解かなくても 1 回で投げるが、利用者には内部の型のまま届き、警告の `error=` も包んだ型を出す
3. **`reconnectInfo` を作るところで provider を 1 回だけ包む**: `performReconnect` を通る将来の経路にも同じ扱いが付く。`SMBCallerCallbackError.marking` は値を 1 つ受け取る callback 用の形なので、引数の無い provider 向けの形が要る
2. **今の挙動を残し、doc を直す**: 「provider が接続断の型の error を投げたら、接続の失敗として再試行する」と書く

案 1 は 265 の判断 (利用側の callback が投げた error は、型が接続断でも接続断として扱わない) と揃う。

## 受け入れ条件

- provider が `CancellationError` を投げたときは、今までどおり取り消しとして終わる (警告を出さない) ことをテストで固定する
- 決めた案の挙動を、provider が `SMBTransportError.timedOut` を投げる回帰テストで固定する (案 1 なら再接続は 1 回だけ・警告の数・投げた error がそのまま返る)
- 変異 (包まない / 解かない) でテストが赤になる
- doc (`withChangeNotifications` の説明と api-stability) を挙動に合わせる。案 1 なら Breaking changes に行を足す

## 関連

- 265 (done): 利用側の callback が投げた接続断の型の error を、接続断として扱わないようにした
- 189 (done): 再接続の backoff と、接続以外の失敗の即座の伝播

## 反証レビュー (2026-12-17、opus の read-only サブエージェント 1 体)

中心の主張 (provider の error を包まずに投げる・分類で retryable になる・backoff と回数・production の呼び出し元は watch だけ・doc の 2 か所・HEAD でも同じ挙動) は崩れなかった。
採った指摘: 案 1 の取り消しの扱いと解く位置 (P2 2 件)、第 3 の案 (P2)、方向は 189 で決まっていること (P3)、265 の「watch 以外の reconnect も通る」は誤り (P3。265 を直した)。
案 1 で壊れる既存の利用者・テストは見つからなかった (smbcli の `watch --reconnect` は固定の credential、`SMBWatchReconnectBackoffTests` の provider は `{ .anonymous }` だけ)。
