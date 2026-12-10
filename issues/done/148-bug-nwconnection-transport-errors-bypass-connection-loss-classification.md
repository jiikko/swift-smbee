# 148 bug: NWConnectionTransport が NWError と CancellationError をそのまま投げ、接続断の分類を通らない

起票日: 2026-12-05
関連: [139](139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md), [127](../127-refactor-default-transport-factory-copied-28-places.md), [124](124-bug-one-shot-api-has-no-request-timeout.md), [done/062](062-design-cancel-tears-down-shared-session.md), [151](../151-chore-leaky-abstraction-audit-low-findings-and-rejections.md)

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
`makeTransport` を渡すと `timeout:` は接続に使われない (`resolvedTransportFactory` が `makeTransport ?? … { POSIXSocketTransport(timeout: timeout) }` の順で選ぶ)。これは今の挙動で、文書で決めた仕様ではない (docs/api-stability.md と [124](124-bug-one-shot-api-has-no-request-timeout.md) に、この扱いの記述は無い)。そのため `.waiting` に入ると、NW の connect を止めるのは利用者の cancel だけになる。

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

- [x] 契約を doc に書く (`TransportRequirements.md` の「Report failures in the transport's terms」と `SMBTransport.receive` の doc)
- [x] NW の写しと契約テスト (`NWConnectionTransportErrorContractTests`)
- [x] `.waiting` の実測
- [ ] InMemory の cancel の mode と回帰テスト → 採らなかった (下の「結果」)

## 結果 (2026-12-10)

commit: 「fix: NWConnectionTransport の失敗を SMBTransportError で投げ、接続断の分類に乗せる (issue 148)」と、反証レビューを受けた
「fix: NW の失敗の写しを Task の文脈で行い、待つべき .waiting は待つ」「fix: close の後の NW の失敗は errno によらず connectionClosed にし、…」
「test: close の後の send の失敗も errno によらず connectionClosed になることを固定する」ほか 2 本 (helper を 1 つにする・DNS の判定を 1 つにする)。

### 実測: NWConnection の connect の状態 (macOS 27、2026-12-10)

`NWConnection` を張って `stateUpdateHandler` の状態を記録した (使い捨ての probe。結論は `NWConnectionTransport.connect` のコメントに移した):
- 閉じたポート (`127.0.0.1`): `.waiting(.posix(ECONNREFUSED))` に入り、cancel まで戻らない
- 存在しない名前: `.waiting(.dns(-65554 NoSuchRecord))` に入り、cancel まで戻らない
- 応答しないアドレス (`10.255.255.1`): `.preparing` のまま、cancel まで戻らない

### 写し (`NWConnectionTransport`)

| 起きたこと | 投げるもの |
| --- | --- |
| connect の `.failed`、`.waiting` の ECONNREFUSED | `connectFailed` (理由は errno から) |
| connect の `.waiting` / `.failed` の NoSuchRecord・NoSuchName | `invalidAddress` |
| connect の `.waiting` のほかの理由 (ENETDOWN・Local Network の許可など) | 待ち続ける (上限なし。文書に「cancel か deadline を」と書いた) |
| 呼び出しの Task の cancel | `CancellationError` |
| `close()` の後に届いた失敗 (errno によらない) | `connectionClosed` |
| 接続を持ったままの send / receive の失敗 | `socketFailure` (ECANCELED は `connectionClosed`) |

写しは continuation から戻った後 (Task の文脈) で行う。completion は Network.framework の queue で走り、そこで `Task.isCancelled` を読むと常に偽になる
(1 周目の反証レビューの P1。最初の実装はこれを踏み、Task を cancel した connect と receive が `connectionClosed` を投げていた)。
公開の挙動の変更なので docs/api-stability.md の Breaking changes に行を足した。

### テスト・検証

- `NWConnectionTransportErrorContractTests` (写しの表・`.waiting` で失敗する connect と待ち続ける connect・connect 中の close と cancel・receive の失敗・
  Task を cancel した receive・close で待ちの receive)、既存のテストの `catch NWError` 6 か所を `SMBTransportError` に直した。
  close の後の失敗は fake に ENOTCONN を返させて固定した (ECANCELED だけだと slot の確かめを消しても緑のままだった。3 周目の P3)
- **NW のテストは手元で 1 度も走っていない**: Linux では compile されず、この Mac には XCTest が無い。macOS の CI (test.yml) が初めて走らせる。
  そのため変異で赤を見たのも未確認で、各テストがどの変異で赤くなるかは反証レビュー (opus) がコードを読んで確かめた
  (catch の `checkCancellation` を外す → `testACancelledReceiveThrowsCancellationError`、`failsWhileWaiting` を外す → `testAConnectWaitingForANetworkKeepsWaitingUntilClosed`、receive の slot の確かめを外す → `testCloseReleasesAWaitingReceiveWithConnectionClosed`)
- `make lint` 0 件、macOS の `swift build` と Linux の `SMBConnectFailureTests` (24 本) は緑
- 反証レビュー (opus) 3 周: 1 周目 P1 2 (Task の外での cancel の判定・既存テストの `catch NWError`)・P2 5・P3 6、2 周目 P2 1 (「ほかの `.waiting` は終わる」は未確認)・P3 3、3 周目 P3 2。直したものは上の commit

### 採らなかったもの・残すもの

- 対応方針 5 (InMemory に「cancel で閉じる」mode と reader の回帰テスト): 書いて試したが、変異 (`makeReaderDormantIfIdle` の guard を外す・send の完了のたびに reader を止める) で赤にならなかった。
  呼び出し元 4 か所 (`SMBClient.swift` の `makeReaderDormantIfIdle` を呼ぶ所) が全部 `!hasReaderEligibleResponseOutstanding` を見てから呼び、InMemory は request を送った時点で応答を出すので、
  receive の最中の reader を止める場面を作れなかった。応答の来ない request を先に出して reader を待たせる形も、credit を足して書いたが緑のまま (probe で、止めたときに receive の待ちが無いことを確かめた)。
  検出できないテストは置かず、`TransportRequirements.md` に「SMBee は応答待ちが無いときだけ reader を止める」と書いた。2 周目の反証レビューも、receive の最中の reader が止められる経路を組み立てられなかった。
  再提起するなら、receive で待っている reader を止める経路 (応答待ちがあるのに dormant にする呼び出し) を先に示す
- 対応方針 3 の conformer を横断する 1 つの表のテストは置いていない。NW は上のテスト、POSIX は `SMBConnectFailureTests` が同じ写しを個別に見る
- 詳細 4 (data も error も無く完了でもない receive が `[]` を返す): 今のまま。呼び出し元が `[]` を `connectionClosed` と読むので、契約 (「空配列は EOF」) どおりに扱われる
- `.failed(.dns(PolicyDenied))` は `nameResolution` に分類され、`notPermitted` にならない (届くかは未実測。2 周目の P3)
- 既に cancel された Task が connect に入ると、`onCancel` が `start` より前に走る。`start` の前に cancel された接続が `.cancelled` を届けるかは未確認 (先頭の `checkCancellation` から `install` までの窓)。この窓は [256](../256-test-nwconnection-connect-cancellation-times-out-under-tsan.md) が扱う (148 は窓を変えていない)
- rule-harvest: 「別の queue の callback の中で Task の cancel を判定しない」を dotfiles の rule `swift-off-actor-callback-outside-actor` に追記した
- 247 の「NWConnectionTransport の E2E」: 足さない。e2e.yml の container Samba は Linux の runner だけで動き、Network.framework が無い。macOS の CI で Samba を起こす手段ができたら再検討する

- 191 で継続 (2026-12-06): `POSIXSocketTransport` の connect の失敗は `SMBTransportError.connectFailed` に分類した。session の connect と probe は
  transport を問わず `SMBTransportError.normalizingConnectError` を通すが、写すのは `SMBTransportError.timedOut` / `socketFailure` だけで、`NWError` は写さない。
  NW の transport が refused で `.waiting` のまま返らない件と、NW の error の分類はここで扱う
- 247 から継続 (2026-12-07): 直すときに、container の Samba に対する NWConnectionTransport の E2E (接続 → 一覧 → 読み取り) を 1 本足すかを決める。今は実サーバと照合する自動の検査が無い。`NWConnectionTransportTests` は loopback が使えないと skip し、e2e.yml は Linux だけ (Network.framework が無い)。
