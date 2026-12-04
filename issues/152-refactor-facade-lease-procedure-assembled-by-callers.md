# 152 refactor: facade と lease の手順を呼び出し側が組み立てている (退役した owner の再登録を harness が断らない)

起票日: 2026-12-05
関連: [121](121-refactor-smbsession-state-collaborators.md), [132](132-bug-client-session-operation-continues-on-new-connection-after-reconnect.md), [153](153-refactor-tree-identity-lazily-registered-on-lookup.md), [155](155-chore-encapsulation-audit-low-findings-and-rejections.md)

## 概要

facade (tree の利用者) と operation lease の手順 (登録 → lease の取得 → 解放 → close のときの受付の停止 → 退役) を、状態の持ち主 (`SMBOperationLeaseHarness`) ではなく呼び出し側 (`SMBClientTreeSession`・`SMBClientSession`) が組み立てている。
`SMBClientTreeSession.withOperationLease` は操作のたびに `registerFacade` を呼ぶ。harness の `.registerFacade` は `retiredFacades` を見ずに `knownFacades` へ入れ、`.retireFacade` は `knownFacades` と `closing` の両方から外す。
harness の契約としては、退役の後に同じ owner で `registerFacade` → `acquire` を呼ぶと lease が出る。
**本番の `withOperationLease` からこの順序に届く経路は見つかっていない** (下の「届かない理由」)。今は、呼び出し側の順序と実行器の FIFO が守っている不変条件で、型もテストも守っていない。

2026-12-05 の encapsulation 監査 (forge Minimum+) の発見 (E2 不変条件の外部維持)。3 体が同じ手順の外部化を指摘した (medium 2・low 1)。
最初の本文は bug (退役した owner に lease が出る) として書いたが、同日の反証レビュー (opus) が本番では届かないことを示したので、refactor に直した (ファイル名も `152-bug-…` から変えた)。
main が確かめたのは `withOperationLease`、harness の `.registerFacade`・`.retireFacade`・`.acquire`、`isClosed = true` の 2 か所、`SMBSession.acquireOperationLease` の guard、`treeIdentityForRequest`。

## 詳細

### harness の契約

- `SMBCleanupPreparation.swift` の `SMBOperationLeaseHarness`: `.retireFacade` は `knownFacades.remove(owner)`・`closing.remove(owner)` を行い、参照が残っていれば `retiredFacades` に入れる。`.registerFacade` は無条件に `knownFacades.insert(owner)` を行う。`.acquire` の条件は `knownFacades.contains(owner)` と受付が止まっていないこと
- 本番の入口 `SMBSession.acquireOperationLease` は、harness の前に `if let tree, case .some = retirementLedger.treeLifecycle[tree] { return nil }` で断る (退役の途中の tree。forget の後は記録が消えるので通る)
- harness の外から `registerFacade`・`retireFacade` を呼ぶ行は `Sources` に 18 (`grep -rn 'registerFacade\|retireFacade' Sources | grep -v SMBCleanupPreparation.swift | wc -l`。定義と転送の行を含む)

### 本番で届かない理由 (反証レビューの読み)

- 本番の `SMBClientTreeSession` を作るのは `SMBClientSession.withTree` の 1 か所で、必ず `treeIdentity` を渡す。`withOperationLease` で `isClosed` の検査の後に来る最初の suspension は `await session.registerFacade(owner:)` そのもの
- `SMBClientTreeSession` は actor で、close の側 (`closeReporting`・`prepareCloseIntentIfMatching`) は最初の `await` より前に `isClosed = true` を立てる。close が入れるのは、操作の側が register の job を積んで actor を離した後に限られる
- `SMBSession` の実行器 (`SMBSessionExecutor`) は直列の `DispatchQueue` に `queue.async` で積む FIFO。操作の register は close のどの呼び出しより先に走り、その後の retire で owner が外れるので、`acquire` は nil を返す (`treeUnavailable`)

### 仮に届いたときの帰結

- TREE_DISCONNECT が成功して forget まで進むと、`treeLifecycle` と `treeIdentityByTreeId[treeId]` の両方が消える。`acquireOperationLease` の guard を通る
- `lease.tree` は取得の後どこからも読まれない (反証レビューの grep)
- 操作の本体は `treeIdentityForRequest` に入り、`retirementLedger.treeIdentityByTreeId[treeId] ?? ensureTreeIdentity(treeId:)` が退役した TreeId に新しい identity を登録する ([153](153-refactor-tree-identity-lazily-registered-on-lookup.md))。新しい identity には lifecycle の記録が無いので受付の検査を通り、切断済みの TreeId で wire へ要求が出る

### 発火条件

次のどれかの変更を入れたとき、テストが緑のまま上の帰結に届く:
- `withOperationLease` の `isClosed` の検査と `registerFacade` の間に `await` を足す
- close の側で `isClosed = true` を最初の `await` より後へ動かす
- `SMBSessionExecutor` の順序を FIFO でなくする
- `SMBClientTreeSession` を `treeIdentity` なしで本番から作る (`ensureTreeIdentity` の `await` が間に入る)

### 今ある記録の漏れ (lease は出ない)

反証レビューが見つけた経路: `closeReporting` で `prepareTreeCleanupIntent` が nil を返すと、`retireFacade` を呼んで `.failed` を返す (`closeOutcome` と `cleanupIntent` は nil のまま)。
その後に `SMBClientSession.close` が `prepareCloseIntentIfMatching` を呼ぶと、`registerFacade` で owner が戻る。prepare がまた nil なら退役しない。`performClose` まで進めば退役するが、届かなければ `knownFacades` に残る。
`isClosed` で止まるので lease は出ない。残るのは harness の記録だけ。

### 呼び出し側ごとの差 (寄せる前に挙げる)

- `SMBClientSession.close` は、自分の `facadeOwner` を `registerFacade` して `closeFacade` するが、退役の行が無い。子は `performClose` が `closeIfMatching` で個別に退役させる (barrier の期限切れで `performClose` に届かない経路の子は退役しない)
- `SMBClientSession.withTree` は、親の owner を呼ぶたびに登録し、退役させるのは子の owner だけ
- `SMBSession.bestEffortTreeDisconnect` は同じ順 (register → prepare → closeFacade → retire) を踏むが、`Sources` からの呼び出しは 0 件で、テストだけが呼ぶ

意図か見落としかは未確認。

## 対応方針

1. harness に対するテストを置く: イベント列 (register / acquire / stopAdmission / retire / release) を総当たりし、「退役した owner に lease が出ない」「退役の後にどの集合にも owner が残らない」を確かめる。今の harness では赤になるはず (契約の穴を示す。本番で届くことの証明にはならない)
2. 直し方を選ぶ
   - 案 A: 登録を `SMBClientTreeSession` を作るときの 1 回だけにし、`withOperationLease` から `registerFacade` を外す (操作のたびの登録という前提を外す。監査の反証の担当の推奨)
   - 案 B: harness が、退役した owner の再登録を断る。`retiredFacades` は参照が外れると消えるので、断るための記録の寿命を決める必要がある
   - 案 C: 範囲で囲む API (`withOperationLease(owner:tree:body:)`・`closeTreeFacade(…)`) を `SMBSession` に置き、手順を持ち主に閉じる。案 A と両立する
   - `~Copyable` の登録の token は、actor をまたぐ `Sendable` と `withTree` の親子の lease の寿命に合うかが未確認なので採らない
3. 「今ある記録の漏れ」と「呼び出し側ごとの差」を 1 つずつ確かめ、寄せる commit と差を直す commit を分ける
4. 153 の「登録しない問い合わせ」を同じ作業で入れる (仮に届いたときの帰結を、`treeUnavailable` で止める)

`Sources/SMBee` の session の挙動を変えるので、smoke E2E と verify-agent-push が要る。

## 着手する条件

`SMBClientTreeSession` の close・lease の経路か `SMBSessionExecutor` を次に触るとき。対応方針 1 のテストは、条件を待たずに置ける (本番のコードを変えない)。

## 関連ファイル

- `Sources/SMBee/SMBClientTreeSession.swift`: `withOperationLease` / `closeReporting` / `prepareCloseIntentIfMatching`
- `Sources/SMBee/SMBCleanupPreparation.swift`: `SMBOperationLeaseHarness`
- `Sources/SMBee/SMBClientSession.swift`: `close` / `performClose` / `withTree`
- `Sources/SMBee/SMBClient.swift`: `SMBSession.acquireOperationLease` / `treeIdentityForRequest` / `registerFacade`
- `Sources/SMBee/SMBSessionExecutor.swift`

## 進捗

- [ ] harness のイベント列のテスト
- [ ] 直し方を選んで直す
- [ ] 記録の漏れと呼び出し側ごとの差の確認
