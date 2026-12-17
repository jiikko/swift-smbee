# 307 (bug): withTree が lease を取る前に close に負けると、body を走らせずに cleanupFailed を投げる

起票日: 2026-12-18

## 概要

288 の G6 (ux) の検出 (G6D-03)。`SMBClientSession.withTree` は `guard !isClosed` の後に `await setupSession.acquireOperationLease` を待つ。
その間に親の `close()` が `stopAdmission` を通すと lease が nil になり、`closeChild()` の結果によって次のどちらかを投げる。どちらも body は走っていない。

- cleanup が失敗したとき: `SMBError.cleanupFailed(resource: .tree, …)`。結果の `isExpected` は見ていないので、親の close による接続断も含む。
- cleanup が成功したとき: `SMBError.treeUnavailable(treeId:, operation: "withTree")`。

直前の `guard !isClosed` に当たれば `connectionLost(operation: "SESSION")` なので、「setup 中に session が閉じた」という同じ原因が 3 つの error に分かれる。

## 詳細

- DocC の約束と食い違う: ErrorsAndCancellation は「`cleanupFailed` は body が戻った後にだけ投げる」、docs/api-stability.md も「successful body の後」と書く。
  `SMBOperationLease.swift` の `cleanupError` の doc も「body が成功した後に withTree が投げる error」と書く。
  `cleanupFailed` は「body が lock / tree 無しで走ったかもしれない」と読む契約なので、利用者の判断を誤らせる。
- 発火条件: `withTree` の TREE_CONNECT と `SMBClientTreeSession.make` が終わった後、lease を取る前に、別の task が `session.close()` を呼ぶ。close との競合の狭い窓だけで起きる。
- done/155 (2026-12-17 の表) は同じ箇所の lease・tree・handle の持ち越しを見て「壊れる形は無い」と結論したが、投げる error の型と DocC の約束は見ていない。
- lease が nil になる条件は close だけではない: `SMBSession.acquireOperationLease` は `retirementLedger.treeLifecycle[tree]` があるときにも nil を返す。
  close が子を先に引き取った場合、`closeChild` は `.notAttempted` ("cleanup owner is no longer current" など) で cleanupFailed になりやすく、treeUnavailable の枝に入るのは `.success` のときだけ。
- 既存の決定: done/253 は `guard !isClosed` の経路で「join しない (close が子を引き取り、withTree は TREE_DISCONNECT を待たずに `connectionLost` を返す。
  `testCloseWaitsForScopedTreeSetupAndOwnsPublishedChild` が守る。join にすると 3 秒の時間切れで落ちた)」と「報告しない (close の `closeIfMatching` が結果を捨て、報告すると close の警告と重なる)」を決めた。
  done/268 は「body の開始前に親へ引き渡すと親だけが退役させる」と決めた。今の lease が nil の枝は `closeChild()` (`closeReporting(joinEvenInsideLease: true)`) で join していて、253 と形が違う。
- 未確認: この順序をテストで作る差し込み口 (`SMBOperationLifecycle` の `onCloseDecisionForTesting` など) が使えるか。

## 対応方針

- lease を取れなかったときは body の前の失敗として 1 つの error に揃える。候補: `guard !isClosed` と同じ `connectionLost(operation: "SESSION")`。
  後始末は 253 の形 (join せず close に任せ、報告しない) を基準に比べる。close 以外で nil になる場合 (`treeLifecycle` がある) の扱いも同じ決定の中で決める。
- テスト: TREE_DISCONNECT の応答を返す形と返さない形の 2 本で、投げる error が同じで body が走らないことを assert する。変異: lease の nil の枝を今の形に戻して red を見る。

## 関連

155・209・253・268・298 (done。tree の lease の中の detached Task。DocC に書いて再現テストで固めた)・288 (監査の記録。G4・G6)

## 進捗

- [x] commit「fix: withTree が lease を取る前に close に負けたら、join せずに connectionLost を投げる (issue 307)」
  - lease が取れず `isClosed` なら 253 と同じ形 (join せず close に任せ、`connectionLost(operation: "SESSION")`)。`isClosed` でないなら子を退役させて警告し、`treeUnavailable`
  - body の前に `cleanupFailed` を投げる経路は無くなった。297 の断りの枝と同じ手順を `retireChildBeforeBody` に寄せた
  - テスト `testCloseThatStopsAdmissionBeforeTheTreeLeasesLeavesTheChildToCloseAndThrowsConnectionLost`: 差し込み口 `setWithTreeBeforeLeaseHookForTesting` で止めて close を走らせる。
    lease の nil の枝を前の形に戻す変異で red (close の cleanup に join して待ちが切れる)。3 回続けて緑
  - 確かめたこと: macOS の swift build rc=0、make lint rc=0、Linux の unit 1391 件 失敗 0
- [x] commit「fix: 307 の敵対的レビューの P3 を当てる (到達しない枝の理由・DocC の範囲・何も見ない assert)」

## 敵対的レビュー (opus) の結果

- 壊せなかった: 子は必ず close に渡る (close は `isClosed = true` と同じ同期の区間で `childTrees` を写し、子は `guard !isClosed` の前に `childTrees` に入る。
  `closeTask` が先に終わっていても写しは close の開始時)。facade の退役も close の `closeForParentClose` が行う。parent の lease を持ったまま child の lease が nil になる形も、
  `releaseOperationLease(parentLease)` が barrier を解くので前と同じ
- P3 (直した): `isClosed` でない枝は本番から届かない (admission を止めるのは session の close だけ、tree を隔離するのは子の close と session の close だけ)。
  守りとして残し、届かない理由をコメントに書いた
- P3 (直した): テストの警告の assert は、どの形でも警告しないので何も見ていなかった → 外した
- P3 (直した): DocC の文は、TREE_CONNECT の最中に close の setup の期限が transport を閉じる形 (`connectTree` の transport の error) と、297 の断りの形に当てはまらない → 「tree が繋がった後、body の前」に絞った
- P3 (未対応・記録): child の lease だけが nil になる枝 (close の準備が tree を隔離した後、admission を止める前) のテストは無い。今のテストは parent の lease の枝に届く
- 範囲外の既存の穴 (コードを読んだだけ・未再現): 253 の `guard !(isClosed && closeSetupDeadlineExpired)` から `childTrees[childID] = child` までの await (`treeIdentity`・`registerFacade`・`make`) の間に
  setup の期限が来ると、`performClose` の写しが子を含まず、子が `childTrees` に残って facade が退役しない。transport は既に閉じているので、残るのは手元のメモリと ledger の entry だけ
