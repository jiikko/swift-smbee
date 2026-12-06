# 148 bug: NWConnectionTransport が NWError と CancellationError をそのまま投げ、接続断の分類を通らない

起票日: 2026-12-05
関連: [139](done/139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md), [127](127-refactor-default-transport-factory-copied-28-places.md), [124](done/124-bug-one-shot-api-has-no-request-timeout.md), [done/062](done/062-design-cancel-tears-down-shared-session.md), [151](151-chore-leaky-abstraction-audit-low-findings-and-rejections.md)

## 概要

`SMBTransport` の protocol は、失敗をどの型で投げるかを決めていない (`throws` に型が無く、doc と `SMBee.docc/TransportRequirements.md` にも書いていない)。
利用者への約束は docs/api-stability.md の Error contract にある (「`SMBTransportError` represents connection failures and operation deadline expiry」)。公開している `NWConnectionTransport` はこの約束を守っていない。
上の層の接続断の判定 (`Error.isSMBConnectionLoss`・`SMBClientSession.isReconnectable`) は `SMBTransportError` だけを接続断として読む。
`POSIXSocketTransport` は `SMBTransportError` を投げるが、`NWConnectionTransport` は `NWError` をそのまま投げる。
そのため、`makeTransport` で `NWConnectionTransport` を渡した利用者では、transport が `NWError` で失敗を返したとき (RST・経路の断・connect の `.failed`・close の後の ECANCELED) に、one-shot の再試行・watch の再接続・`SMBError.connectionLost` への写しが働かない。
サーバが FIN で切ったとき (`receive` が `connectionClosed` を投げる) と、切れた後の後続の request (`SMBClient` が `connectionClosed` を投げる) は今も分類される。

2026-12-05 の leaky-abstraction 監査 (forge Minimum+) の発見 (L5 暗黙契約)。3 体が独立に報告した。
main が `NWConnectionTransport.connect`・`receive` と `isSMBConnectionLoss`・`isReconnectable` を読んで確かめた。
`Sources/` の中で `NWConnectionTransport(` を作る箇所は 0 件 (grep) で、使うのは `makeTransport` で渡した利用者だけ。

## 詳細

### 1. NWError がそのまま出る

- `NWConnectionTransport.connect` は `.failed(let error)` を `.failure(error)` で返す (error は `NWError`)
- `NWConnectionTransport.receive` は completion の `error` (`NWError`) をそのまま返す。`sendFrame` も同じ (`NWBatchSendCompletion` が `NWError` を持つ)
- `Error.isSMBConnectionLoss` (`SMBClientAPI.swift`) は `self as? SMBTransportError` が nil なら false を返す
- `SMBClientSession.isReconnectable` は `SMBError` 3 種と `SMBTransportError` 3 種だけを true にする
- 139 (2026-12-06) の後: 上の 2 つと `isExpectedDuringCleanup`・smbcli の終了コードは `SMBFailureKind(error)` (`Sources/SMBee/SMBFailureKind.swift`) で分類してから判定する。`NWError` は `.unclassified` になり、どの方針でも接続断にならない (smbcli は 1 / other)。NW の error をどこで `SMBTransportError` に写すか (この issue の対応方針) は変わらず、写せば 4 つの方針が揃って効く
- `isSMBConnectionLoss` を使う箇所はほかに `SMBProbe.probe` (`makeTransport` を受ける) と、`SMBClientSession` の streaming の READ が `connectionLost(operation: "READ")` へ写す 2 か所
- 途中で `NWError` を包む経路は無い (反証レビューが reader・send・connect の catch を読んだ: `runActorRawReader` → `readerDidExit` → `failWire` は error をそのまま流す。`SMBError.transport(` を作るコードは `Sources` に 0 件)
- `close()` の後、待っていた receive・send は `NWError` (ECANCELED) で戻る

発火条件: `makeTransport: { NWConnectionTransport() }` を渡し、通信の途中でサーバが切る (RST・Wi-Fi の切り替え)。
`withSession(retry: .onConnectionLoss)` は再試行せず、利用者に `NWError` が届く (`SMBError` に写らない)。compile は通り、テストも落ちない (silent)。

### 2. connect と close() が重なると、cancel していない呼び出しが CancellationError を受ける

`connect` の `stateUpdateHandler` は `.cancelled` を `CancellationError()` で返す。
`.cancelled` は、利用者の Task の cancel のほかに、別の task が `close()` を呼んだときにも来る。
後者では、cancel していない呼び出しが `CancellationError` を受ける。
`send` は `if Task.isCancelled { throw CancellationError() }` で分けているが、`connect` は分けていない。`POSIXSocketTransport.connect` は分けている (close では `connectionClosed`)。

発火条件: `makeTransport` で返した instance を利用者が自分で持ち、`connect` が戻る前に `close()` を呼ぶ。
ライブラリの中で connect 中の transport を閉じる経路 (`SMBClientSession.close`・`cancelReconnectWaiter`) は、先に Task を cancel するので当たらない (反証レビューの読み)。
監査の中では low と medium に割れたが、ライブラリの中に経路が無いので low として扱う。

### 3. connect が `.waiting` を捨てる (未実測)

`stateUpdateHandler` の `default: break` が `.waiting(NWError)` を捨てる。
Network.framework は、経路が無い・相手が拒否したときに `.failed` ではなく `.waiting` に入って待ち続けることがある。その場合 `connect` は戻らない。
**未実測**。この Mac で `127.0.0.1` の閉じたポートへ `NWConnection` を張り、状態の遷移を記録すれば分かる (修正の段で測る)。
`.waiting` に入らないなら、この項は取り下げる。
`makeTransport` を渡すと `timeout:` は接続に使われない (`resolvedTransportFactory` が `makeTransport ?? … { POSIXSocketTransport(timeout: timeout) }` の順で選ぶ)。これは今の挙動で、文書で決めた仕様ではない (docs/api-stability.md と [124](done/124-bug-one-shot-api-has-no-request-timeout.md) に、この扱いの記述は無い)。そのため `.waiting` に入ると、NW の connect を止めるのは利用者の cancel だけになる。

### 4. receive の「空配列 = EOF」の doc と実装

`SMBTransport.receive` の doc は「An empty array means peer EOF」と書く。
`NWConnectionTransport.receive` は EOF (`isComplete`) で `SMBTransportError.connectionClosed` を投げ、data も error も無く `isComplete` でもないときに `[]` を返す。
`POSIXSocketTransport` も EOF で `connectionClosed` を投げる (`receiveBlocking`)。`[]` を EOF として返すのは `InMemoryTransport` の `.eofWhenDrained` だけ。
今は呼び出し元 (`SMBClient.receiveExactly`・`SMBProbe.receiveExactly`) が `[]` を `connectionClosed` に変えるので発火しない (反証レビューが確かめた)。

### 5. Task の cancel で transport が閉じるかが conformer で違う

`NWConnectionTransport` は connect・send・receive のどれも `onCancel` で `connection.cancel()` を呼ぶ (cancel された 1 本が transport 全体を終わらせる)。`POSIXSocketTransport` は connect と receive の cancel で閉じ、send の cancel は writer を呼んだ後だけ閉じる (反証レビューの読み)。
`InMemoryTransport` は cancel で閉じない。unit は `InMemoryTransport` で走るので、「receive の cancel が共有の session を壊す」退行 (done/062 の形) は unit から見えない。
今は発火する経路が見つかっていない (潜在)。terminal の後片付け以外で reader の Task を cancel するのは `SMBClient.makeReaderDormantIfIdle` だけで、次に見る候補はここ。

## 対応方針

1. 契約を決めて書く: `SMBTransport` の doc と `TransportRequirements.md` に「接続の失敗は `SMBTransportError` で投げる」「利用者の Task の cancel は `CancellationError`」「EOF の返し方 (1 つに決める)」「cancel で transport を終わらせてよいか」を書く
2. `NWConnectionTransport` の中に `NWError` → `SMBTransportError` の写しを 1 つ置き、connect・send・receive の 3 経路で通す。
   `.cancelled` / `ECANCELED` は `Task.isCancelled` を先に見て `CancellationError` と `connectionClosed` に分ける (無条件に `connectionClosed` へ写すと、利用者の cancel が接続断として再試行される)
3. conformer を横断する契約テストを置く: POSIX・NW・InMemory に同じ表 (失敗の種類 × `isSMBConnectionLoss` の結果、EOF、close の後の I/O、connect 中の close) を通す。NW は既にある fake の connection (`NWConnectionTransportConnection`) で流す
4. `.waiting` を実測し、入るなら `.waiting(let error)` で cancel して失敗を返す
5. `InMemoryTransport` に「cancel で閉じる」動作を選べる mode を足し、reader・send の cancel で session が壊れない回帰テストを置く (全部の unit に影響しないよう、選んだテストだけ)

採らなかった案 (監査の中で対立した):
- 境界 1 か所 (`resolvedTransportFactory`) で decorator に包む: protocol extension の `send(_ segments:)` を decorator が転送し忘れると、segment の送信が 1 本ずつの送信に変わっても compile が通る。NW の中で写す方が変更が 1 ファイルに閉じる
- typed throws (`throws(SMBTransportError)`): 公開 API の変更。139 の案 B を採るときに一緒に検討する

wire は変わらないので smoke は要らない。NW のテストは macOS の CI (test.yml の `swift test --skip SMBeeE2ETests`) で走る (Linux では compile されない)。

## 関連ファイル

- `Sources/SMBee/NWConnectionTransport.swift`: `connect` / `receive` / `sendFrame`
- `Sources/SMBee/SMBTransport.swift`: `SMBTransport` の doc / `InMemoryTransport`
- `Sources/SMBee/SMBClientAPI.swift`: `Error.isSMBConnectionLoss`
- `Sources/SMBee/SMBClientSession.swift`: `isReconnectable`
- `Sources/SMBee/SMBee.docc/TransportRequirements.md`
- `Tests/SMBeeTests/NWConnectionTransportTests.swift`

## 進捗

- [ ] 契約を doc に書く
- [ ] NW の写しと契約テスト
- [ ] `.waiting` の実測
- [ ] InMemory の cancel の mode と回帰テスト

- 191 で継続 (2026-12-06): `POSIXSocketTransport` の connect の失敗は `SMBTransportError.connectFailed` に分類した。session の connect と probe は
  transport を問わず `SMBTransportError.normalizingConnectError` を通すが、写すのは `SMBTransportError.timedOut` / `socketFailure` だけで、`NWError` は写さない。
  NW の transport が refused で `.waiting` のまま返らない件と、NW の error の分類はここで扱う
- 247 から継続 (2026-12-07): 直すときに、container の Samba に対する NWConnectionTransport の E2E (接続 → 一覧 → 読み取り) を 1 本足すかを決める。今は実サーバと照合する自動の検査が無い。`NWConnectionTransportTests` は loopback が使えないと skip し、e2e.yml は Linux だけ (Network.framework が無い)。
