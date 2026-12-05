# 124 bug: one-shot API が requestTimeout を渡さず、応答を無期限に待つ

起票日: 2026-12-04
関連: [123-bug-one-shot-list-retry-duplicates-entries.md](123-bug-one-shot-list-retry-duplicates-entries.md), [done/080-bug-ci-multiflight-connection-closed.md](080-bug-ci-multiflight-connection-closed.md)

## 概要

`SMBClient.connect` が返す session には、指定しなければ 60 秒の `requestTimeout` (`SMBClient.defaultRequestTimeout`) が当たる。
one-shot の API (`withSession` を通る操作と `listShares` / `lookupSIDs`) が作る `SMBSession` にはこの値が渡らず、`SMBSession.init` の `requestTimeout: Duration? = nil` (上限なし) が使われる。
サーバが RST を送らずに応答を止めると、one-shot の呼び出しは戻らない。

2026-12-04 の design 監査 (forge Minimum+) の発見。3 体とも同じ指摘で、main が実コードで確かめた。実機・container での再現はしていない。

## 詳細

`SMBSession(` を作るのは 5 か所 (2026-12-04 に `grep -rn 'SMBSession(' Sources` で数えた):

| 場所 | requestTimeout |
|---|---|
| `SMBClientAPI.swift`: `SMBClient.withSession` | **渡さない** |
| `SMBClientAPI.swift`: `SMBClient.listShares(credential:)` | **渡さない** |
| `SMBClientAPI.swift`: `SMBClient.lookupSIDs(credential:)` | **渡さない** |
| `SMBClientAPI.swift`: `SMBClient.connectSession` (private。`connect` の実体) | 渡す |
| `SMBClientSession.swift`: 再接続 (`ReconnectInfo` から) | 渡す |

- `SMBClient.defaultRequestTimeout` の doc comment は、応答待ちが上限なしだと consumer が無言で止まる (obaket issue 453 の実観測) ことを理由に、
  opt-in にすると呼び忘れた consumer が全員この罠を踏むので、何も渡さないときも上限を有効にする、と書いている。one-shot はこの方針から漏れている
- 過去に決めた仕様ではない。done/080 が「one-shot の static API は `requestTimeout` を渡さない」と事実として書いているだけで、理由の記録は無い
  (2026-12-04 に `issues/`・`docs/`・`README.md` を `one-shot|withSession` と `timeout` で grep した)
- one-shot に `securityPolicy` を渡さないのは done/118 で決めた範囲で、この issue には含めない
- long-poll (CHANGE_NOTIFY) は `SMBRequestTimeoutPolicy` の `.excluded(.longPoll)` で timer の対象外なので、one-shot の `withChangeNotifications` に上限を当てても待ちは切れない
- **`listShares` / `lookupSIDs` は、`requestTimeout` を渡しても主な待ちが切れない**。どちらも named pipe の RPC で、`SMBSession.readNamedPipeChunk` と `pipeTransceive` が `requestTimeoutPolicy: .excluded(.namedPipeReadOrTransceive)` を指定している (`SMBClient.swift`)。
  上限で止まるのは接続・TREE_CONNECT・CREATE・WRITE までで、RPC の応答待ちは上限なしのまま残る。`SMBClient.connect` の session の `listShares` も同じなので、one-shot だけの問題ではない

### 発火条件

接続した後にサーバが RST を送らずに応答を止める (NAS のスリープ・経路の断)。かつ呼び出し側が `timeout:` (socket の上限) を渡さず、facade の `operationTimeout` も渡さない。
この組み合わせで one-shot の stat / list / upload / delete / listShares / lookupSIDs が戻らない (listShares / lookupSIDs は、上の named pipe の除外があるので、この issue の修正の後も RPC の応答待ちで戻らない経路が残る)。error も出ないので、上位の再試行も始まらない。

## 対応方針

1. one-shot の 3 か所で `SMBClient.defaultRequestTimeout` を渡す。公開の引数は足さない (one-shot の signature は docs/api-stability.md の契約)
2. 再発を止める: 本番の `SMBSession` の生成を `SMBClient` の内部の 1 つの関数に寄せ、5 か所がそれを通る形にする。
   `SMBSession.init` の `requestTimeout` を省略できなくする案は、100 件を超えるテストの書き換えになるので採らない (監査の反証で過剰と判定)
3. テスト: `withSession` を通る one-shot で、応答を返さない fake の transport と注入した sleeper を使い、`requestTimeout` が発火することを確かめる。壁時計は使わない。
   listShares / lookupSIDs は、上限が渡っていること (CREATE の応答待ちで発火する) までを確かめる。long-poll が切れないことも確かめる
3b. named pipe の除外 (`.namedPipeReadOrTransceive`) を RPC (listShares / lookupSIDs の `pipeTransceive`) にも当てたままにするかを決める。除外の理由がコードのコメントか issue にあるかを先に探す。
   理由が「pipe の読みは相手の書き込みを待つので長くなりうる」なら、応答がすぐ返る RPC の transceive は対象に戻せる可能性がある。決めるまでは、この issue では変えない
4. DocC (SessionsAndTrees) と `defaultRequestTimeout` の doc comment に、one-shot にも当たることを書く
5. 123 を先に入れる (上限で `timedOut` が増えると、idempotent の操作の再試行が増える)。one-shot の最悪の所要は 60 秒 × 2 + 接続になる
6. `Sources/SMBee` を変えるので、`make test` → commit → smoke E2E → push → `bin/ci/verify-agent-push`

### 挙動の変更 (ユーザーに伝える)

(2026-12-05 追記) 1 応答が長くなりうるのは COPYCHUNK のほかに FLUSH がある。`upload` (どの overload も `SMBClientSession.upload` を通る) と `copy`、それらで組み立てる `uploadDirectory` / `copyDirectory` はデータを送った後に FLUSH を送り、サーバが遅いディスクへ書き込むと 60 秒を超えうる。
超えると、データが書けていても one-shot は `connectionLost` で失敗する (UPLOAD / COPY は再試行しない)。FLUSH は `.eligible` で、STATUS_PENDING を受けても timer は延びない。`SMBClient.connect` の session では前から同じ。DocC (SessionsAndTrees) に書いた。

one-shot で、1 つの応答に 60 秒より長くかかる操作は、修正の後は `timedOut` で落ちる (idempotent なら 1 回再試行)。
60 秒は 1 つの READ / WRITE の応答が低速回線でも収まる値として `defaultRequestTimeout` に選ばれている。サーバ側のコピー (FSCTL) のように 1 応答が長い操作が one-shot にあるかは、修正の前に `requestTimeoutPolicy` の指定を一覧して確かめる。

## 関連ファイル

- `Sources/SMBee/SMBClientAPI.swift`: `SMBClient.withSession` / `listShares` / `lookupSIDs` / `defaultRequestTimeout` / `connect`
- `Sources/SMBee/SMBClient.swift`: `SMBSession.init` (`requestTimeout`)、`SMBRequestTimeoutPolicy`
- `Sources/SMBee/SMBClientSession.swift`: `ReconnectInfo`

## 反証レビュー (2026-12-04、opus の read-only サブエージェント 1 体)

崩せなかった主張: `SMBSession(` を作るのは 5 か所で one-shot の 3 か所は渡さない / `init` の `requestTimeout` は `= nil` / 意図の記録は DocC にも docs にも無い / long-poll は除外されている。
直した記述: listShares / lookupSIDs は named pipe の除外があるので、上限を渡しても RPC の応答待ちは切れない (元の本文は「戻るようになる」と読める書き方だった)。main が `SMBClient.swift` の `.excluded(.namedPipeReadOrTransceive)` の 2 か所で確かめた。

## 進捗

- 123 は 2026-12-05 に解消した (前提の「123 を先に直す」は済み)。one-shot の再試行の方針は `SMBOneShotRetry` で選ぶ形になったので、この issue で `withSession` を触るときはその引数を保つ
- [x] `requestTimeoutPolicy` の一覧 (2026-12-05、`grep -rn 'requestTimeoutPolicy:' Sources/SMBee`): 除外は CHANGE_NOTIFY (`.longPoll`)・待つ LOCK (`.blockingLock`)・named pipe の READ と TRANSCEIVE の 3 つだけで、ほかは `.eligible`。
  1 応答が長くなりうる one-shot はサーバ側のコピー (`copy` の FSCTL_SRV_COPYCHUNK_WRITE) で、1 要求は `SMB2CopyChunkLimits` の初期値 (16 チャンク × 1 MiB = 16 MiB) まで。
  `SMBClient.connect` の session では同じ要求に前から 60 秒が当たっているので、one-shot だけが厳しくなるわけではない
- [x] named pipe の RPC の除外をどうするか決める (3b): 2026-12-05 ユーザー決定「RPC も上限に入れる」。issue 215 に切り出し、124 の後に実装する。除外を入れた commit (`feat: opt-in の release request timeout を追加 (issue 010 §修正方針 3, …)`) の message は「除外: … named-pipe READ・TRANSCEIVE」と書くだけで、理由はコードにも issue 010 にも無い (2026-12-05 に `git log -S'namedPipeReadOrTransceive'` と issues/・docs/ の grep で確かめた)。この issue では変えていない
- [x] テストで赤を確認 (下の「修正」の変異)
- [x] 修正 (3 か所 + 生成の 1 本化): `SMBClient.makeSession` (引数に省略時の値を持たない) と `makeOneShotSession` を `Sources/SMBee/SMBSessionFactory.swift` に置き、5 か所をそこへ通した。
  one-shot の 3 か所は `defaultRequestTimeout` と、引数を取らない one-shot の API のための test seam `SMBOneShotSessionTestOverride.sessionTime` (session の時計。指定しなければ `.production()`) を渡す。
  時計を差し替えるのは、timer が起きた後に応答の期限を session の時計と比べ直すため (`requestDidTimeOut`)。sleeper だけを差し替えて早く起こすと、期限前と判断して眠り直す (sleeper の呼び出しが 16 万回に達したのを観測して分かった)
  再発止めは SwiftLint の `no_direct_smb_session_init` (Sources の中で `SMBSession(` / `SMBSession.init(` を factory のファイルの外で書くと error)。型の別名・metatype を通す生成は検出しない
- [x] テスト: `SMBOneShotRequestTimeoutTests` (stat は 2 回の試行の両方で、listShares / lookupSIDs は 1 回で、TREE_CONNECT の後に応答を止めた transport に対して 応答を止めた送信の後に `defaultRequestTimeout` の timer が張られること、時計を進めると timer が発火して呼び出しが error で戻ること)。60 秒の timer は、各試行の送信の後に時計を止めたまま待って確かめる (次の試行の handshake の timer がまだ無く、時計を進めていないので長さが削れない)。
  long-poll と named pipe の除外は session の層の既存テスト (`testLongPollDoesNotStartRequestTimeout` / `testBlockingLockAndNamedPipeTransactionsDoNotStartRequestTimeout`) が守っていて、one-shot は同じ session の経路を通る (named pipe の除外は 215 で外し、後者は `testBlockingLockDoesNotStartRequestTimeout` になった)
- [x] DocC (SessionsAndTrees) と `defaultRequestTimeout` の doc comment
- 変異 (2026-12-05、`bin/mutate-verify`、Linux の container): `makeOneShotSession` の `requestTimeout` を `nil` にすると 3 本とも「request timeout closes the transport」で赤、`.seconds(30)` にすると 3 本とも「応答を止めた後に 60 秒の timer が無い」で赤 (2 周目の修正の後に取り直した値は下の 2 周目の項)。
  lint: withSession を `SMBSession(...)` と `let session: SMBSession = .init(...)` に戻すと、どちらも build が `no_direct_smb_session_init` で落ちる
- 敵対的レビュー (2026-12-05、opus の read-only 2 本。観点は「安全機構と本番の挙動を壊す」と「テストの false green」)。P1 なし。採ったもの:
  - テストの 60 秒の確認は、handshake の要求の timer でも満たせた → 応答を止めた最初の送信の時点で記録の位置を控え、それより後の timer だけを見る形にした
  - error の確認が緩かった → stat は `connectionLost(operation: "STAT")`、listShares / lookupSIDs は `timedOut` に絞った
  - lint が `let s: SMBSession = .init(...)` を見逃す → 正規表現に足し、検出しない形 (戻り値の型から決まる `.init(`・`Self(`・型の別名・metatype) と、コメント・文字列にも当たることを規則のコメントに書いた
  - DocC の「各要求は最大 60 秒」は CHANGE_NOTIFY に当てはまらず、「約 2 倍」は止まったサーバの場合だけ → 直した。FLUSH で失敗しうることも書いた (上の「挙動の変更」)
  - issue の seam の名前が古かった → 直した
  記録だけにしたもの:
  - deadline を送信の完了からでなく session の開始から数える退行は、handshake の間に時計が止まっているので、このテストでは区別できない。session の層の `testRequestTimeoutDoesNotStartUntilBlockedTransportSendCompletes` が守る
  - handshake の最後の要求の timer task が遅れて走ると、控えた位置より後に 60 秒を記録しうる。そのとき見逃すのは「応答を止めた要求だけが 60 秒と違う長さの timer を張る」退行。timer が無い退行は見逃さない (60 秒の timer を待つ所で必ず落ちる。2 周目のレビューの訂正)。偽の赤にはならない
  - `SMBProbe.probe` (`smbcli probe`) は SMBSession を使わず、受信の上限の無い `POSIXSocketTransport()` で NEGOTIATE の応答を読むので、止まったサーバで戻らない。この issue の範囲外
  - 時計を差し替えている間に作った session の cleanup の sleeper も偽の時計を使う。テストの後に残った task が起きないだけで、結果は変わらない
  - lint の `included` の正規表現は、checkout の親に `Sources` という名前の dir があると Tests にも当たる (既存の規則と同じ書き方)
  崩れなかった主張: Sources の `SMBSession(` は factory の中だけで 5 か所が通る / smbcli は `SMBSession` に届かない (internal) / `.production()` の sleep は connect の sleeper と同じ `Task.sleep` / seam を書く本番のコードは無い / 書き込みの one-shot はどれも `.never` で、timedOut の再試行で二重に書かない
- 敵対的レビュー 2 周目 (2026-12-05、opus の read-only 1 本、1 周目の修正の差分に)。P1 なし。採ったもの:
  - stat の 1 回目の試行の確認の範囲が、2 回目の試行の handshake の 60 秒の timer まで含んでいた (1 回目だけ 30 秒の退行を見逃す) → 範囲を後で切る形をやめ、各試行の送信の後に時計を止めたまま 60 秒の timer を待つ形にした
  - 時計を並行して進めていたので、deadline を読んでから timer が now を読むまでの間に進むと 50 秒が記録され、偽の赤になりうる → 同じ修正で消えた (60 秒を確かめるまで時計を進めない)
  - DocC の「約 2 倍で失敗」は、送信が終わらない場合 (大きな書き込みの途中でサーバが読むのを止める) に当てはまらない。timer は送信が終わってから張られ (`testRequestTimeoutDoesNotStartUntilBlockedTransportSendCompletes`)、one-shot の transport は `timeout` を渡さないと送信の上限が無い (`POSIXSocketTransport` の `SO_SNDTIMEO` は `timeout` が nil なら設定しない) → 上限が送信の完了から数えることと、`timeout` で送信を縛れることを書いた
  - DocC の「one-shot は `requestTimeout` を取らない」に `dfsReferral` (`requestTimeout` と policy を取る) の例外を書いた
  - issue の FLUSH を送る API の範囲が狭かった → 直した (上の「挙動の変更」)
  変異を取り直した (2026-12-05、`bin/mutate-verify`): `requestTimeout` を `nil` にしても `.seconds(30)` にしても、3 本中 3 本が「attempt 1 arms a timer of defaultRequestTimeout after the silent send」で赤。直した後のテストは 3 回続けて緑
  採らなかったもの: lint が `SMBSession (` (`(` の前の空白) を見逃す → 正規表現を広げると Sources のコメントの「one SMBSession (issue 121)」2 件に当たる (2026-12-05 に grep で確かめた)。広げず、検出しない形として規則のコメントに書いた
  崩れなかった主張: 範囲の境界と XCTUnwrap / lock の順序 (transport → durations だけで逆が無い) / API ごとの error (stat は `.onConnectionLoss` で 1 回再試行して `connectionLost(operation: "STAT")`、listShares / lookupSIDs は pipe の CREATE が `.eligible` で `timedOut` をそのまま投げる) / lint の今の Sources での誤検出なし / DocC の除外と `.never` の記述
- [x] smoke E2E (2026-12-05): この Mac は Command Line Tools だけで XCTest が無く、`bin/e2e/smoke-all` が走らない。代わりに Linux の container (swift の image) から Samba の container へ `SMBeeE2ETests` を回した: SMB 3.0.2 encrypted-required で 15 本 (skip 2 本はこの変更と無関係)、SMB 3.1.1 signing で 4 本、全部緑
- [x] verify-agent-push: `fix: one-shot API の session にも defaultRequestTimeout を当てる (issue 124)` の CI は SwiftLint (strict) で落ちた (`SMBOneShotRequestTimeoutTests` の stat の呼び出しが 2 つのクロージャを渡して末尾クロージャを使い、`multiple_closures_with_trailing_closure`)。手元の検査に CI の `swiftlint lint --strict` を入れていなかった。
  `test: one-shot の timeout のテストで末尾クロージャを 1 つにする (SwiftLint strict)` で判定を static 関数にし、その commit の `bin/ci/verify-agent-push` が rc=0 (Test / E2E / Performance が success、regression gate PASS)
