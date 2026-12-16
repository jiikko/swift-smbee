# 152 refactor: facade と lease の手順を呼び出し側が組み立てている (退役した owner の再登録を harness が断らない)

起票日: 2026-12-05
関連: [121](../pending/121-refactor-smbsession-state-collaborators.md), [132](../132-bug-client-session-operation-continues-on-new-connection-after-reconnect.md), [153](../waiting/153-refactor-tree-identity-lazily-registered-on-lookup.md), [155](../155-chore-encapsulation-audit-low-findings-and-rejections.md)

## 概要

facade (tree の利用者) と operation lease の手順 (登録 → lease の取得 → 解放 → close のときの受付の停止 → 退役) を、状態の持ち主 (`SMBOperationLifecycle` (2026-12-11 までの名前は `SMBOperationLifecycle`)) ではなく呼び出し側 (`SMBClientTreeSession`・`SMBClientSession`) が組み立てている。
`SMBClientTreeSession.withOperationLease` は操作のたびに `registerFacade` を呼ぶ。harness の `.registerFacade` は `retiredFacades` を見ずに `knownFacades` へ入れ、`.retireFacade` は `knownFacades` と `closing` の両方から外す。
harness の契約としては、退役の後に同じ owner で `registerFacade` → `acquire` を呼ぶと lease が出る。
**本番の `withOperationLease` からこの順序に届く経路は見つかっていない** (下の「届かない理由」)。今は、呼び出し側の順序と実行器の FIFO が守っている不変条件で、型もテストも守っていない。

2026-12-05 の encapsulation 監査 (forge Minimum+) の発見 (E2 不変条件の外部維持)。3 体が同じ手順の外部化を指摘した (medium 2・low 1)。
最初の本文は bug (退役した owner に lease が出る) として書いたが、同日の反証レビュー (opus) が本番では届かないことを示したので、refactor に直した (ファイル名も `152-bug-…` から変えた)。
main が確かめたのは `withOperationLease`、harness の `.registerFacade`・`.retireFacade`・`.acquire`、`isClosed = true` の 2 か所、`SMBSession.acquireOperationLease` の guard、`treeIdentityForRequest`。

## 詳細

### harness の契約

- `SMBOperationLease.swift` の `SMBOperationLifecycle`: `.retireFacade` は `knownFacades.remove(owner)`・`closing.remove(owner)` を行い、参照が残っていれば `retiredFacades` に入れる。`.registerFacade` は無条件に `knownFacades.insert(owner)` を行う。`.acquire` の条件は `knownFacades.contains(owner)` と受付が止まっていないこと
- 本番の入口 `SMBSession.acquireOperationLease` は、harness の前に `if let tree, case .some = retirementLedger.treeLifecycle[tree] { return nil }` で断る (退役の途中の tree。forget の後は記録が消えるので通る)
- harness の外から `registerFacade`・`retireFacade` を呼ぶ行は `Sources` に 18 (`grep -rn 'registerFacade\|retireFacade' Sources | grep -v SMBCleanupPreparation.swift | wc -l`。定義と転送の行を含む)

### 本番で届かない理由 (反証レビューの読み)

- 本番の `SMBClientTreeSession` を作るのは `SMBClientSession.withTree` の 1 か所で、必ず `treeIdentity` を渡す。`withOperationLease` で `isClosed` の検査の後に来る最初の suspension は `await session.registerFacade(owner:)` そのもの
- `SMBClientTreeSession` は actor で、close の側 (`closeReporting`・`prepareCloseIntentIfMatching`) は最初の `await` より前に `isClosed = true` を立てる。close が入れるのは、操作の側が register の job を積んで actor を離した後に限られる
- `SMBSession` の実行器 (`SMBSessionExecutor`) は直列の `DispatchQueue` に `queue.async` で積む FIFO。操作の register は close のどの呼び出しより先に走り、その後の retire で owner が外れるので、`acquire` は nil を返す (`treeUnavailable`)

### 仮に届いたときの帰結

- TREE_DISCONNECT が成功して forget まで進むと、`treeLifecycle` と `treeIdentityByTreeId[treeId]` の両方が消える。`acquireOperationLease` の guard を通る
- `lease.tree` は取得の後どこからも読まれない (反証レビューの grep)
- 操作の本体は `treeIdentityForRequest` に入り、`retirementLedger.treeIdentityByTreeId[treeId] ?? ensureTreeIdentity(treeId:)` が退役した TreeId に新しい identity を登録する ([153](../waiting/153-refactor-tree-identity-lazily-registered-on-lookup.md))。新しい identity には lifecycle の記録が無いので受付の検査を通り、切断済みの TreeId で wire へ要求が出る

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
- `Sources/SMBee/SMBOperationLease.swift`: `SMBOperationLifecycle`
- `Sources/SMBee/SMBClientSession.swift`: `close` / `performClose` / `withTree`
- `Sources/SMBee/SMBClient.swift`: `SMBSession.acquireOperationLease` / `treeIdentityForRequest` / `registerFacade`
- `Sources/SMBee/SMBSessionExecutor.swift`

## 進捗

- [x] harness のイベント列のテスト (2026-12-11、commit「test: tree の facade の lease と退役のどの順でも、退役の後に lease も記録も残らないことを確かめる (issue 152)」)。
  `SMBTreeFacadeRegistrationTests.testNoOrderOfLeasesAndRetirementLeavesALeaseOrARecordAfterRetirement`: 子の facade を 1 回登録した後、acquire 2 本・stopAdmission・retire・release 2 本の
  全順序 (release は対の acquire の後に限る 180 通り) で、受付の終わった後に lease が出ず、終わると子の記録 (facade・lease・親の記録・retired・親の lease 数) が残らない。
  変異 4 本で赤: acquire の stopAdmission の検査を外す / retire で `knownFacades` から外さない / release の後の prune を外す / retire で親の記録を消さない。
  retire した owner の登録し直しは範囲の外 (harness は受け付ける。案 B は採らない。tree は案 A で登録し直さない)
- [x] 直し方: 案 A を入れた (2026-12-10、commit「refactor: tree の facade の登録を SMBClientTreeSession.make の 1 回にし、close の後の登録し直しを lint で止める (issue 152)」)。
  `SMBClientTreeSession.make(session:treeId:treeIdentity:parent:)` (async の factory。init は private) が 1 回だけ登録し、`prepareCloseIntentIfMatching`・
  `closeReporting`・`withOperationLease` の 3 か所の登録し直しを消した。`withTree` の子も `make(parent:)` で作る
- [x] 案 B (harness が retire した owner の登録を断る) と案 C (範囲の API) は採らない (2026-12-11 に決着。案 B は、owner は 1 つの process で単調に振られるので、退役した owner を集合で持つと長生きの session で際限なく増える)。親の facade (`SMBClientSession`) は reconnect の後の新しい
  `SMBSession` に登録し直す必要があり、今も `registerFacade` を呼ぶ (親は retire されないので、今は穴に届かない。反証レビューの読み)
- [x] 記録の漏れと呼び出し側ごとの差の確認 (2026-12-11、コードを読んだ。直すものは無い)
  - 記録の漏れ: 案 A で `prepareCloseIntentIfMatching` の登録し直しが消えたので、「今ある記録の漏れ」の経路は閉じた (`testAFacadeRetiredByACloseThatCouldNotPrepareStaysRetired` が守る)
  - 親の owner (`SMBClientSession.facadeOwner`) は `withTree` と `close` が登録し、退役させない: 登録は `knownFacades` への insert なので呼ぶたびに増えない。
    記録は親が使っている `SMBSession` の lifecycle にあり、reconnect で捨てる session・close した session ごと消える。退役の行を足す必要は無い
  - barrier の期限切れで `performClose` に届かない子も退役しない: 同じく close した `SMBSession` の lifecycle ごと消える。lease は `isClosed` で出ない
  - `SMBSession.bestEffortTreeDisconnect` は今も `Sources` からの呼び出しが 0 件 (テスト 2 か所だけ)。手順は他と同じ順なので残す
- [x] 153 の「登録しない問い合わせ」: 2026-12-11 に 153 で入れた。本番の session は登録していない TreeId を `treeUnavailable` で断るので、上の「仮に届いたときの帰結」の最後の段 (新しい identity で受付を通る) は起きない

### 検証 (2026-12-10)

- テスト `SMBTreeFacadeRegistrationTests`: cleanup intent を用意できない close の後、facade の記録が 0。`prepareCloseIntentIfMatching` に登録し直しを戻す変異
  (lint の regex を避けて local を通した形) で red。**3 か所のうちこのテストが捕まえるのはこの 1 か所だけ**: `withOperationLease` の登録は `isClosed` の検査の後なので close の後に届かず、
  `closeReporting` の登録はその場で retire し直すので件数が 0 のまま。残りの 2 か所は lint だけが止める。テストの `stat` が `treeUnavailable` になる assert は
  `isClosed` で断られるので、この変更の証拠にならない (commit message の「操作が断られる」は言い過ぎ)
- lint: `no_tree_facade_reregistration` (SMBClientTreeSession.swift の `registerFacade(owner: facadeOwner)`) と、反証レビューの P2 を受けた
  `no_child_facade_registration_outside_make` (ほかのファイルの `parent:` 付きの登録と `<値>.facadeOwner` の登録)。直接の形の変異は build の lint plugin で止まる。
  withTree に前の 2 行を戻す変異で make lint が 2 件で落ちる。local に写してから渡す形と、別の helper を通す形は検出しない
- Linux の全体のテスト (`--skip SMBeeE2ETests`): 1238 本・0 failures。make lint・make test-lint-rules・macOS の swift build は通る

### 反証レビュー (opus 1 体、5 観点。2026-12-10)

- P1 なし。生きている tree の受付が外れる経路は見つからなかった (`SMBClientTreeSession(` を作るのは `make` だけ、retire するのは `closeReporting` と
  withTree の `closeChild` だけで、どちらも `isClosed = true` の後。reconnect は harness が `SMBSession` ごとで、子は `setupSession` を持ち続ける)
- P2 (採った): lint の範囲 → 上の 2 本目の rule
- P3 (採った): `beginClose` のコメントの「registerFacade とこの close の間」が古い → 直した
- P3 (記録): テストが 3 か所のうち 1 か所しか見ない (上)。2 回目の `closeReporting` が retire の後に `closeFacade` へ届くと close の worker をもう 1 つ起こす
  (`treeIdentity == nil` のときだけ。本番は identity を渡すので届かない。この変更の前から同じ)
