# 124 bug: one-shot API が requestTimeout を渡さず、応答を無期限に待つ

起票日: 2026-12-04
関連: [123-bug-one-shot-list-retry-duplicates-entries.md](done/123-bug-one-shot-list-retry-duplicates-entries.md), [done/080-bug-ci-multiflight-connection-closed.md](done/080-bug-ci-multiflight-connection-closed.md)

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
- [ ] `requestTimeoutPolicy` の一覧 (60 秒を超えうる one-shot の応答があるか)
- [ ] named pipe の RPC の除外をどうするか決める (3b)
- [ ] テストで赤を確認
- [ ] 修正 (3 か所 + 生成の 1 本化)
- [ ] DocC
- [ ] smoke E2E / verify-agent-push
