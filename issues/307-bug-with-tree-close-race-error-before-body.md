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
