# 210 (bug): tree の close が intent の準備中に重なると、2 本目が failed を返して facade を retire する (未再現)

起票日: 2026-12-05

## 概要

`SMBSession.prepareTreeCleanupIntent` は、tree を quarantine に入れてから `treeCleanupIntents` に intent を登録するまでに `await` を挟む。
await があるのは、その tree に処理中の request があるときだけで、その間に同じ tree の close がもう 1 本来ると、登録済みの intent は見つからず、quarantine は始まっているので nil が返る。
呼び出し元の `SMBClientTreeSession.closeReporting` は nil を「intent を登録できなかった」と読み、`.failed("TREE_DISCONNECT could not register cleanup intent")` を返して、1 本目が使っている最中の facade を `retireFacade` する。

concurrency 監査 (2026-12-05。forge Minimum+) の発見 (型は K1: check-then-act)。1 体が見つけ、別の 1 体がコードで確かめた。**再現はしていない**。重さは low と medium に割れた。反証レビュー (2026-12-05) で発火条件が狭まったので (処理中の request が要る)、low 寄りに扱う。

`docs/api-stability.md` の「Repeated or concurrent `close()` calls on an SMB client session or scoped tree share one cleanup operation」に反する。

## 詳細

### 該当箇所

- `Sources/SMBee/SMBClient.swift` の `SMBSession.prepareTreeCleanupIntent`
  1. `if let existing = treeCleanupIntents[identity] { return existing }`
  2. `guard retirementLedger.treeLifecycle[identity] == nil else { return nil }`
  3. `retirementLedger.transitionTreeLifecycle(identity, owner: owner, event: .beginQuarantine)` (同期)
  4. その tree の identity を持つ処理中・待ち行列の request ごとに `await beginTreeRequestBarrier(…)` (3 つの for ループの中。operation lease の harness は別の actor なので、ここで `SMBSession` が空く)。**request が 1 本も無ければ await は無く、3〜5 は actor の 1 回の実行で終わる** (窓は開かず、2 本目は 1 で intent を受け取る)。3 と 5 の間のほかの await は無い (soft deadline の Task は起こすだけで待たない)
  5. `treeCleanupIntents[identity] = intent`
- `Sources/SMBee/SMBClientTreeSession.swift` の `closeReporting(onEvent:joinEvenInsideLease:)`
  - `if let closeOutcome { … return closeOutcome }` → `isClosed = true` → `await session.registerFacade` → `cleanupIntent` が nil なら `await session.prepareTreeCleanupIntent(…)` → nil なら `await session.retireFacade(owner: facadeOwner)` して `.failed(…)`
  - `closeOutcome` と `cleanupIntent` が入るのは await の後なので、同じ `SMBClientTreeSession` の `close()` を 2 回呼ぶだけでも、2 本目は 1 本目の結果を見ずに `prepareTreeCleanupIntent` まで進む

### 発火条件

1 本目の close の時点で、その tree に処理中の request (別の Task の操作) があり、同じ tree identity の close が 2 本、次の順で重なる。close が 2 本あるだけでは起きない。

1. 1 本目が `prepareTreeCleanupIntent` の 3 を済ませ、4 の await で止まる
2. 2 本目が `prepareTreeCleanupIntent` に入る。1 は nil、2 は quarantine 済みなので nil を返す
3. 2 本目の `closeReporting` が `retireFacade` して `.failed` を返す

重なる組み合わせ (反証レビューで直した):

- 同じ `SMBClientTreeSession` の `close()` を 2 つの Task から呼ぶ
- session の `close()` が子へ打つ `prepareCloseIntentIfMatching` が 1 本目になり、その間に子の `close()` が来る。`prepareCloseIntentIfMatching` が 2 本目になる向きでは、prepare が nil でも `.failed` を返さず retire もしない (後の `closeReporting` が 1 で intent を受け取る)
- `withTree` の body が `Task { await child.close() }` のように待たずに戻り、`withTree` の終わりの `closeReporting(joinEvenInsideLease: true)` が 2 本目になる。このとき `withTree` は `SMBError.cleanupFailed` を投げる (1 本目の後片付けは成功していても)。body が `child.close()` を await していれば、body が戻る前に prepare が終わるので重ならない

`retireFacade` の帰結 (反証レビューが harness の `.retireFacade` を読んだ報告。自分では読んでいない): owner を `knownFacades`・`facadeExecutors`・`closing`・`expiredCloses`・`closeWorkers` から消す。2 本目の retire が 1 本目の `beginClose` より前に着けば、1 本目の `closeFacade` は新しく worker を作って `performTreeCleanup` まで進むので、後片付けは崩れず、主な帰結は `.failed` の誤報になる。

未確認のリスク: retire が 1 本目の `beginClose` の後に着くと `closeWorkers[owner]` と `closing` が消え、その後に `closeFacade` を呼ぶ合流が 2 本目の worker を作って、TREE_DISCONNECT が 2 本出る可能性がある (順序を作って確かめていない)。

### テストで窓を作るときの注意

`treeCleanupIntentPreparedHookForTesting` は 5 の後に呼ばれるので、この窓の中で止める用途には使えない (監査の 1 体の報告)。barrier の評価の hook (`setOperationBarrierEvaluationHookForTesting`) も、呼ばれるのは close の worker の中 (`prepareTreeCleanupIntent` が戻った後) だけで、使えない。4 の中で止める hook は今は無いので足す (反証レビューの指摘。最初の本文は barrier の評価の hook を使うと書いていて誤りだった)。

## 対応方針

1. 再現のテストを先に書く: tree に処理中の request を 1 本置き、4 の中で 1 本目を止め (hook を足す)、2 本目の `closeReporting` を呼ぶ。2 本目が `.failed` を返さず 1 本目に合流すること、facade が retire されないことを assert する。再現しなければ、この issue は「未確認の懸念」として [211](211-chore-concurrency-audit-low-findings-and-rejections.md) へ移す
2. 直し方: 「1 つの tree identity の intent の準備は 1 本だけ」という不変条件の持ち主は `SMBSession` なので、準備中であること (待てる Task か、準備中の印) を 3 と同じ同期の区間で `treeCleanupIntents` に入れ、2 本目はそれを待つ。`SMBClientTreeSession` に準備中の Task を持たせる案は、別の facade・session の `close()` からの呼び出しが残るので採らない
3. `closeReporting` の nil の枝で、自分が登録していない facade を `retireFacade` しないようにするかは、2 の後に決める (2 を入れると nil の枝に来るのは identity が古い・ledger の上限のときだけになる。その 2 つで retire が要るかを確かめる)
4. [208](208-bug-concurrent-session-close-returns-before-cleanup-finishes.md) の案 C (閉じる過程を 1 つの状態にまとめる) を採るなら、tree 側も同じ形に揃える

## 関連

- [208-bug-concurrent-session-close-returns-before-cleanup-finishes.md](208-bug-concurrent-session-close-returns-before-cleanup-finishes.md): session 側の同じ形
- [121-refactor-smbsession-state-collaborators.md](../pending/121-refactor-smbsession-state-collaborators.md): `SMBSession` の状態の分割

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

P1 2 件を反映した: 4 の await は処理中の request があるときだけ (発火条件が狭まった)、窓の中で止める hook は今は無い。ほかに、重なる組み合わせの列挙と `retireFacade` の帰結を直した。崩せなかった主張: 手順 1〜3・5 の順、`.failed` と retire の流れ (条件が揃えば成り立つ)。

## 進捗

- 方針 (2026-12-09、opus の反証を経た判断を任された): 計画 2 を採る。反証で崩せなかった: quarantine から intent を入れるまでの await は `beginTreeRequestBarrier` から harness の `beginBarrier` への hop だけで、barrier を記録するだけで待たない。2 本目は lease・barrier・continuation を持たない (`withTree` の `closeChild` は `closeReporting` の前に 2 つの lease を返す) ので、`SMBSession` に置いた準備中の Task を 2 本目が待っても循環しない
  - 採らない近道: intent を barrier より先に入れる形。2 本目が intent を受け取り、close の worker の `waitForBarrier` が止めるものを見つけられず、要求が途中のまま TREE_DISCONNECT を送りうる
  - 計画 3 は要らない: tree identity ごとに持ち主の `SMBClientTreeSession` は 1 つで、nil の枝が retire するのは数行上で自分が登録した `facadeOwner`。計画 2 の後に nil の枝へ来るのは identity が古いときと cleanup の ledger の上限のときだけで、どちらも retire してよい
  - 本文の古い所: `closeReporting` の nil の枝は今 `.failed` でなく `.notAttempted("TREE_DISCONNECT could not register cleanup intent")` を返す。`withTree` はこれを `cleanupFailed` として投げる
- [x] 再現のテスト (2026-12-09): `SMBClientCloseReconnectRaceTests.testSecondTreeCloseDuringIntentPreparationJoinsTheFirstCleanup`。quarantine を始めた直後で止める hook (`setTreeCleanupQuarantineBegunHookForTesting`) を足し、1 本目をそこで止めて、2 本目が待ちに入る (`treeCleanupIntentPreparationWaiterCountForTesting`) か戻るまで待ってから進める。処理中の request は置かない (hook の await が窓を作る)。2 本目の待ちを外す変異で赤: 2 本目が `.notAttempted("TREE_DISCONNECT could not register cleanup intent")` を返す (issue の不具合を再現した)。直した後は 3 回続けて緑
- [x] retire が `beginClose` の後に着く順序: 直した後は、重なった 2 本目が nil の枝 (retire) へ来ないので、この順序は起きない。直す前の木での確かめはしていない
- [x] 実装・smoke (2026-12-09): `SMBSession.treeCleanupIntentPreparationWaiters` を足し、quarantine を始めた同期の区間で印を入れ、関数の終わりで 1 本目が返すのと同じ intent で待っている側を起こす。全体 1190 本 (skip 31) 失敗 0 (Linux container)、E2E smb302-encrypted-required・smb311-signing-required 失敗 0、make lint rc=0、macOS の swift build rc=0
- 実装の反証レビュー (2026-12-09、opus の read-only 1 体が commit を `git show` で読んだ): P1・P2 なし。崩せなかった: 印から起こすまでの間に return も throw も無く (早い return は全部印より前)、取り消しでも止まらないので待ちは取り残されない。印と待ちを外から読む・消す箇所は無い。間の await (harness の `beginBarrier` / `completeBarrier`・`creditWindow.cancelWaiters`・`refundCredit`) はどれも待たず `SMBClientTreeSession` に触れないので循環しない。hook が nil のときは await が無い
  - P3 (記録・今回より前からある形): 別の facade (`bestEffortTreeDisconnect` の owner) の 2 本目が 1 本目の intent を受け取ると、request の barrier は 1 本目の owner に付いているので 2 本目の `closeFacade` は止まらず、2 つの worker が `performTreeCleanup` の owner の確認を通りうる。前の `existing` の経路も同じで、今回はそれより早く起こさない。TREE_DISCONNECT が 2 本出るかは確かめていない
  - P3 (記録・前からある形): 1 本目が止まっている間に別の後片付けが intent を消すと、待っていた側も 1 本目と同じく古い intent を受け取り `.notAttempted("…owner is no longer current")` になる
- [x] CI (2026-12-09): `bin/ci/verify-agent-push` が f251df2 (この issue の commit を含む tip) で rc=0
- 同じ形の待ちが残っていた (2026-12-24): 2 本目が待つ人の一覧に入る前の 1 周で 1 本目の準備が終わると、起こされなかった。[0341](0341-bug-request-never-returns-when-the-connection-ends-at-the-queue.md) で直した
