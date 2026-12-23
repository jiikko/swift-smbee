# 153 refactor: TreeId の生の値から identity を引くたびに、無ければ登録する (ensureTreeIdentity)

起票日: 2026-12-05

> **待っているもの** (2026-12-11 に waiting へ移した): 同じ session で、使用中の TreeId を TREE_CONNECT の応答で返すサーバ (MS-SMB2 は tree connect ごとに新しい TreeId を返すので、規格に沿わないサーバ) の観測。
> 来たら、残りの穴 3 (転送が止まった後の CLOSE が TreeId だけで tree を指し、前の tree の FileId を後の tree へ送る) が実際に起きるかが分かる。
> もう 1 つの再開の trigger は、`SMBOpenedHandle` に tree の identity を持たせる別の作業が来たとき。対応方針 1・2 と穴 1・2 は入れて、ca9568f の push の CI が通った (2026-12-11)
関連: [121](../pending/121-refactor-smbsession-state-collaborators.md), [152](../done/152-refactor-facade-lease-procedure-assembled-by-callers.md), [155](../done/155-chore-encapsulation-audit-low-findings-and-rejections.md)

## 概要

`SMBSession.ensureTreeIdentity(treeId:)` (`SMBClient.swift`) は、`retirementLedger.treeIdentityByTreeId[treeId]` に無ければ `registerTreeIdentity(treeId:)` で新しい identity を登録して返す。
「この TreeId は今も生きているか」の問い合わせが、登録を兼ねている。退役して ledger から外れた TreeId を生の `UInt32` で渡すと、新しい identity が作られる。

2026-12-05 の encapsulation 監査 (forge Minimum+) の発見 (E3 生の値の越境)。main が `ensureTreeIdentity` の本体を読んで確かめた。
`ensureTreeIdentity(` は `Sources/SMBee` に 12 行 (定義を含む。`grep -n 'ensureTreeIdentity(' Sources/SMBee/*.swift | wc -l`)、`Tests` に 26 行。

## 詳細

- 本番の `SMBClientTreeSession` は `treeIdentity` を渡して作られるので、`withOperationLease` の `ensureTreeIdentity` の枝には入らない (監査の反証の担当の読み)。nil の枝はテスト用の入口が通る
- `SMBSession` の中で `treeId` から identity を引き直す本番の箇所は 6 (`readChunkReportingRequestedLength`・`writeChunk`・`treeIdentityForRequest`・`validateFileIdAdmission`・`reserveTransferCredit`・`transitionTransferRequest`。反証レビューが数え直した)。どれも `treeIdentityByTreeId[treeId] ?? ensureTreeIdentity(…)` の形で、前半は `ensureTreeIdentity` の中の lookup と重なる。ほかにテスト用の入口が 2 つある
- 引き直した identity を lease の identity と突き合わせる箇所は無い (`lease.tree` は取得の後どこからも読まれない。反証レビューの grep)
- `ensureTreeIdentity` の guard (`isGenerationActive`) は接続が生きているかだけを見る。退役は見ないので、退役して forget まで済んだ TreeId でも登録する
- transfer の後片付け (`prepareTreeCleanupIntent` の `readTransfers`・`writeTransfers` の走査) は `retirementLedger.treeIdentityByTreeId[state.treeId] == identity` で比べる。state は生の TreeId しか持たず、今の対応表で引き直す。対応表が新しい identity に替わると、古い tree の transfer を拾わない

### 発火条件

今は、本番で退役済みの TreeId を `ensureTreeIdentity` に渡す経路は見つかっていない (潜在)。
[152](../done/152-refactor-facade-lease-procedure-assembled-by-callers.md) の順序 (本番では届く経路が見つかっていない) が起きると、`treeIdentityForRequest` が退役した TreeId に新しい identity を登録し、受付の検査を通って、切断済みの TreeId で wire へ要求が出る。
監査の中で medium と判定されたのは、152 と重なったときの評価。152 が本番で届かないので、今の重さは low。

## 対応方針

1. `SMBResourceRetirementLedger` に、登録しない問い合わせ (`liveTreeIdentity(for:)`。無ければ nil → 呼び出し側は `treeUnavailable`) を置き、本番の箇所をそれに替える
2. 無ければ登録する入口はテスト用 (`ForTesting`) に限る。先にテストの 26 行を、その入口へ分ける
3. transfer の state に、受け付けたときの identity を持たせ、後片付けの走査を identity で比べる
4. hot path なので Performance の gate を見る。`Sources/SMBee` を変えるので smoke が要る

## 着手する条件

152 を直すとき (152 の対応方針 4)、または `SMBResourceRetirementLedger` に問い合わせの API を足すとき。121 の候補 2 (ledger への移設) は完了済みなので、121 の残りの候補とは別の作業になる。

## 進捗

- [x] 対応方針 1・2 (2026-12-11、commit「fix: 本番の session は TREE_CONNECT が登録していない TreeId の要求を断る (issue 153)」)。
  テストの移し替えは採らず、`SMBSession.init` に `unconnectedTreeIds` (`.refuse` / `.registerOnFirstUse`) を足した。省くと `.registerOnFirstUse` (テストが直に作る session。
  `requestTimeout` を省くと無制限になるのと同じ前例)、本番の `SMBClient.makeSession` は `.refuse` を明示する (`no_direct_smb_session_init` が本番の `SMBSession(` を factory に閉じる)。
  本番の 6 か所と `validateTreeAdmission` は `connectedTreeIdentity(treeId:)` を通る。受付から外す command の一覧は `commandAddressesATree` 1 つ (NEGOTIATE を含む)。
  TREE_CONNECT は VALIDATE_NEGOTIATE_INFO の前に登録する
  - 測った移し替えの規模 (この日、締めた本番にテストを当てた): 30 suite の 318 本が落ちた。`SMBSession(` は Tests に 309 か所
  - 反証レビュー 1 周目 (opus) の P2: `SMBClientTreeSession.make` の `treeIdentity` を省くと `ensureTreeIdentity` で登録する → 必須にし、nil の枝 3 つを消した。
    P3: 知らない TreeId の READ・WRITE が `connectionClosed` (再接続の引き金) や codec の error で返る → `treeUnavailable` にした (`reserveTransferCredit`・`validateFileIdAdmission`)
  - 反証レビュー 2 周目 (opus) の P3: 暗号化の検査を登録より前に出すと、downgrade の検出 (VALIDATE_NEGOTIATE_INFO が transport を閉じる) を飛ばす → 順は前のまま
    (検証 → 暗号化の検査)。暗号化の検査で落ちると TreeId が登録のまま残る。本番に map を列挙する読み手が無いので受け入れた (コメントに書いた)。
    再提起するなら、残った登録を読む本番の経路を示すこと
    → 297 で、長く使う session の `withTree` は断った tree をサーバで切り、登録も退役させるようにした (one-shot と reconnect は transport を閉じるので前のまま)
  - 1 周目の P3 (記録): lint の `no_direct_smb_session_init` は factory のファイル自身を外すので、factory の中で `unconnectedTreeIds` を書き忘れると
    `.registerOnFirstUse` になる。止めるのは `testProductionSessionRefuses…` (`makeSession` を通す。`makeOneShotSession` も `makeSession` を通る)
  - `reserveTransferCredit` の `treeUnavailable` はテストで守れない: READ・WRITE の呼び出し元は先に `validateFileIdAdmission` を通る。届くのは、begin と予約の間に tree が退役したときだけ
- [x] 対応方針 3 (transfer の state に受け付けたときの identity を持たせる): 2026-12-11 に入れた
  (fix: 転送は受け付けた tree の identity を持ち、TreeId が後の tree を指したら止まる (issue 153))
  - `SMBSessionReadTransfer` / `SMBSessionWriteTransfer` は `treeIdentity` を持つ。`treeId` はそこから読む (0326 の候補 7 の後は、2 つが共に持つ `SMBSessionTransfer` にある)
  - TreeId が別の identity を指したら、次の 2 か所で `treeUnavailable` を返し、転送を止める:
    - `reserveTransferCredit` の頭
    - 送る直前の `validateTransferFileAdmission(admittedTreeIdentity:)`
  - `transitionTransferRequest(.beginPreparing)` では比べない。ここで `.slot(nil)` を返すと、転送は revision が変わるまで待つ。
    比べる形を試したところ、チャンクの間で identity が替わった read が止まらず待ち続けた (反証レビューの P2。下のテストで確かめた)
  - tree の後片付けの走査は `state.treeIdentity == identity` で選ぶ。TreeId の lookup で選ぶと、後の tree の後片付けが前の tree の転送を起こしていた
  - 使っていなかった `validateFileIdAdmission` の `cleanupFileId` と、FileId を持たない command の枝を消した (呼び出し元 6 つが全部 nil・READ / WRITE だった)
  - テスト:
    - `SMBSessionOperationTests.testAReadTransferStopsWhenItsTreeIdNamesALaterTree`
    - `testAnUploadStopsWhenItsTreeIdNamesALaterTree` (credit の予約を待つ間に替わる)
    - `SMBReadPipelineTests.testAReadStopsWhenItsTreeIdNamesALaterTreeBetweenChunks` (チャンクの間に替わる)
  - 変異で赤を確かめたもの:
    - 送る直前の比較を外す → 赤 (read・upload)
    - read の `admittedTreeIdentity` を外す → 赤 (read)
    - write の `admittedTreeIdentity` を外す → 赤 (upload)
    - `.beginPreparing` に比較を戻す → 赤 (チャンクの間のテストが待ち続ける)
  - 緑のまま (どのテストも単独では守らない): `reserveTransferCredit` の頭の比較を外す変異。外しても送る直前の比較が止める
  - 検証: Linux 1289 本 失敗 0、E2E smb302 29 本・smb311 29 本 失敗 0、make lint 0 件、macOS の debug と release の build 通過
- [x] 反証レビュー (opus、2 周) が出した、この変更の外に前からある穴 (2026-12-11 に 1 つ目と 2 つ目を塞いだ。3 つ目は下の記録):
  - 送信ループ (post-auth の sender loop) の受付は `validateTreeAdmission(treeId:)` で TreeId の今の identity だけを見て、
    要求の記録の `treeIdentity` と比べない。転送が enqueue した後、送られる前に TREE_CONNECT が同じ TreeId を登録し直すと、
    要求は後の tree へ出る
  - 1 回きりの read (`readChunkReportingRequestedLength`) と write は identity を受け取った後に `reserveVariableCredit` を待つ。
    その間に替わると、送るときの受付 (`demuxedWireTransaction`) が今の identity で通す
  - 転送が止まった後の CLOSE (`SMBSession.close(treeId:fileId:)`) は TreeId だけで tree を指す。替わった後は、前の tree の FileId を後の tree へ送る
    (上の 3 本のテストも、この CLOSE を待って応答している)
  - どれも、サーバが同じ session で使用中の TreeId を返すときだけ起きる。reconnect は新しい `SMBSession` を作るので起きない (反証レビューで確かめた)
  - 塞いだ形 (commit「fix: 受け付けた後に TreeId が後の tree を指した要求を送らない (issue 153)」): `validateTreeAdmission` に `admittedTreeIdentity` を足し、
    今の identity と違えば `treeUnavailable` (転送は `SMBTransferAdmissionRefusal(scope: .tree(admittedTreeIdentity))`) で断る。渡すのは 2 か所
    - `demuxedWireTransaction` の入口で `creditReservation?.treeIdentity` (1 回きりの READ・WRITE が credit を待つ前に控えた identity。2 つ目の穴)
    - 送信ループの MID を割り当てる前の受付で `activeRecord.treeIdentity` (入口で記録した identity。1 つ目の穴。固定の長さの要求が credit を待つ窓もここで止まる)
    - enqueue の経路 (credit を取った直後) にも渡す形を試したが、送信ループの比較と同じ窓を二重に見るだけで、片方を外してもテストが緑のままだったので外した
  - テスト (`SMBSessionOperationTests`): `testAQueuedReadTransferStopsWhenItsTreeIdNamesALaterTreeBeforeItIsSent` (送信ループの hook で替える)・
    `testAOneShotReadThatWaitedForCreditStopsWhenItsTreeIdNamesALaterTree`・`testACreateThatWaitedForCreditStopsWhenItsTreeIdNamesALaterTree`
  - 変異で赤: 入口の比較を外す → 1 回きりの read が赤 / 送信ループの比較を外す → CREATE と転送の 2 本が赤 / 転送の refusal の scope を `.tree(currentIdentity)` にする → 転送のテストが待ち続けて赤
  - 検証: Linux の全体のテスト 1301 本 失敗 0、make lint 0 件、macOS の debug と release の build 通過
  - 反証レビュー (opus、2026-12-11): P1 なし。P2 (転送が送信ループで断られる経路にテストが無く、scope の取り違えが緑のまま通る) → 上の転送のテストを足した。
    P3 (記録): 規格に沿わないサーバが、前の tree が繋がったまま同じ TreeId を返すと、前の tree に並んでいた要求は今は `treeUnavailable` になる (前は送っていた)。MS-SMB2 は tree connect ごとに新しい TreeId を返す
  - 3 つ目の穴 (転送が止まった後の CLOSE) は直していない: 直すには、開いたときの identity を CLOSE まで運ぶ必要があり、`SMBOpenedHandle` と CLOSE を出す 19 か所 (`bestEffortClose`・`closeCreatedHandle`) を変える。
    ただし、CLOSE の要求も送信ループの受付を通るので、TreeId が替わった後に入口へ来た CLOSE は後の tree の identity で記録されて送られるが、入口の前に記録された CLOSE は断られる (`.abandonUnsent`)。
    再開の trigger: 同じ session で TreeId を使い回すサーバを観測したとき、または `SMBOpenedHandle` に tree の identity を持たせる別の作業が来たとき
- [x] 152 と同じ作業で入れる → 152 だけを入れ、153 は試して戻した (2026-12-10。下の「試したこと」)。152 の facade の登録の修正で、152 と重なったときの経路は閉じた。2026-12-11 に上の形で入れた。152 は 2026-12-11 に done

## 試したこと (2026-12-10。入れずに戻した)

152 と同じ作業で対応方針 1 を試し、Linux の全体のテストで影響を測った。152 だけを commit し、153 の変更は戻した。

試した変更 (`Sources/SMBee/SMBClient.swift`):

- 本番の 6 か所を `treeIdentityByTreeId[treeId] ?? ensureTreeIdentity(…)` から `treeIdentityByTreeId[treeId]` (無ければ nil) に替えた
- `validateTreeAdmission` で、ledger に無い TreeId (`currentIdentity == nil`) を `treeUnavailable` で断った (今は素通りする)
- 受付の検査から外す command の一覧が `treeIdentityForRequest` と `validateTreeAdmission` で 2 つあり、どちらも NEGOTIATE を持っていなかった。
  1 つの関数 (`commandAddressesATree`: NEGOTIATE・SESSION_SETUP・TREE_CONNECT・ECHO・LOGOFF・CANCEL のとき false) に寄せた
- TREE_CONNECT の中の VALIDATE_NEGOTIATE_INFO が新しい TreeId で送られ、登録の前だったので断られた。`registerTreeIdentity` を VALIDATE_NEGOTIATE_INFO の前へ動かした

結果 (Linux。`swift test --skip SMBeeE2ETests`、ハングした 1 本を skip):

- 31 本が落ち、`SMBClientSessionTests.testClientSessionCloseSendsTreeDisconnectAndLogoff` で `Index out of range` の crash (signal 5) が起きて run が止まった
  (crash より後の suite は走っていないので、落ちる数はもっと多い)
- 落ちたのは、TREE_CONNECT を経ずに生の TreeId で要求を出すテスト (`SMBAsyncResponseTests` 6・`SMBChangeNotifyTests` 2・`SMBClientCloseReconnectRaceTests` 18・
  `SMBClientSessionTests` 5)。理由は `treeUnavailable(treeId: 13124, …)` か、それで要求が出ずに待ちが時間切れになったもの
- `SMBClientCloseReconnectRaceTests.testCleanupSoftTimeoutKeepsRecordUntilClaimedGrantRefundCompletes` は hang の watchdog (120 秒) で止まる

分かったこと: 本番の受付を締めると、テストが ledger に TreeId を入れる手段が要る。テストの多くは `ensureTreeIdentity` を明示して呼ばず、
lookup の副作用で登録されることに頼っている (26 行の明示の呼び出しの外にもある)。

2026-12-11 に同じ変更を当て直し、Linux の全体のテストを測り直した (2 本を skip: 上の hang する 1 本と、前回 crash した `testClientSessionCloseSendsTreeDisconnectAndLogoff`):

- 10 suite の 102 本が落ちた: `SMBClientSessionTests` 28・`SMBReadPipelineTests` 27・`SMBClientCloseReconnectRaceTests` 18・`SMBDownloadTests` 8・
  `SMBOpenedHandleScopeTests` 7・`SMBAsyncResponseTests` 6・`SMBOperationDeadlineTests` 3・`SMBDirectoryListingTests` 2・`SMBChangeNotifyTests` 2・`SMBRPCCodecTests` 1
- run は `SMBReadPipelineTests.testSessionDownloadClosesAndCleansLocalTempBeforePendingProgressFinishesAfterReadError` の hang の watchdog (120 秒) で止まった。後ろの suite は走っていないので、102 本も下限
- 落ち方は前回と同じ (`treeUnavailable(treeId: 13124, operation: "CREATE")` と、それで要求が出ずに待ちが時間切れになったもの)
- テストの移し替えが本番の変更より大きいので、ほかの issue を先に進めることにした (ユーザー指示「やりやすい順」)

2026-12-11 (2 回目) に、同じ変更 (NEGOTIATE は command 0 として一覧に足した) を 128 の後の木に当てて測り直した (3 本を skip: 上の 2 本と、前回 hang した `testSessionDownloadClosesAndCleansLocalTempBeforePendingProgressFinishesAfterReadError`):

- 17 suite の 174 本が落ちた: `SMBReadPipelineTests` 36・`SMBClientSessionTests` 28・`SMBSessionCopyTests` 22・`SMBSessionOperationTests` 20・`SMBClientCloseReconnectRaceTests` 18・
  `SMBRequestTimeoutTests` 8・`SMBDownloadTests` 8・`SMBOpenedHandleScopeTests` 7・`SMBSessionReadWriteDemuxTests` 6・`SMBAsyncResponseTests` 6・`SMBSessionSetupSecurityTests` 3・
  `SMBOperationDeadlineTests` 3・`SMBSessionReaderLifecycleTests` 2・`SMBRequestRetirementPrimitiveTests` 2・`SMBDirectoryListingTests` 2・`SMBChangeNotifyTests` 2・`SMBRPCCodecTests` 1
- run は `SMBSessionSetupSecurityTests.testSessionRejectsUnsignedResponseToSignedRequestWithoutSigningRequired` の `Index out of range` の crash (signal 5) で止まった。後ろの suite は走っていないので 174 本も下限
- テストは `SMBSession(...)` を直に作り (Tests の中に 306 か所)、TREE_CONNECT を経ずに `treeId: 0x3344` などで操作を呼ぶ。`SMBSession.init` は本番と共有 (`SMBSessionFactory` が呼ぶ) なので、init で登録する形は本番を変える。
  1 の入口は、テストの側の helper (登録した session を返す) にして、落ちた suite の作り方をそれへ寄せるのが筋。規模が大きいので、この日は入れていない

次に入れるときの順:

1. テスト用の登録の入口 (`registerTreeIdentityForTesting` か、fake の TREE_CONNECT を通す helper) を作り、落ちた suite をそれへ移す。本番は変えずに緑のまま入れる
2. その後で本番の 6 か所と `validateTreeAdmission` を締める (上の変更。NEGOTIATE を含む一覧の寄せと、VALIDATE_NEGOTIATE_INFO の前の登録も一緒に)
3. 退役した TreeId の要求が `treeUnavailable` で断られる回帰テストを置き、`?? ensureTreeIdentity` に戻す変異で赤を見る
- 2026-12-17: 関連の 155 は done になった (残りの条件はコードの直近のコメントへ、facade のテストは 268 へ移した)。この issue の扱いは変わらない
