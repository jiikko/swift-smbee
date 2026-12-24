# 208 (bug): session の close() を並行して呼ぶと、2 本目が後片付けの終わりを待たずに戻る

起票日: 2026-12-05

## 概要

`SMBClientSession.close(onEvent:)` は `isClosed = true` を立ててから `closeTask` を入れるまでに `await` を挟む。
その間に来た 2 本目の `close()` は、`closeTask` がまだ nil なので合流できず、`isClosed` の guard で `.returnedWithoutJoining` を出してすぐ戻る。
`docs/api-stability.md` は「lease の外からの `close()` は、後片付けが終わってから戻る」と約束しているので、契約に反する。

concurrency 監査 (2026-12-05。forge Minimum+) の発見 (型は K1: check-then-act)。3 体が独立に見つけ、互いにコードで確かめた。**実行での再現はしていない**。

これは既に決めた仕様の退行にあたる。[done/102](102-task-architecture-review-2026-10-01.md) の表の 17 は「最初の close が共有の close task を持ち、後の close はその完了を待つ。… は最初の await より前」を対応済みにしている。反証レビュー (2026-12-05) が履歴を追ったところ、当時の `close(onEvent:)` は `isClosed = true` の後に await を挟まずに `closeTask` を入れていて、窓は issue 106 Commit 4 の commit (`feat(session): issue 106 Commit 4 — issue 069 M2 の統合 …`) が `registerFacade` と `prepareCloseIntentIfMatching` の await を Task の外に足したときに入った (`git log -S` での確認は反証レビューの報告。自分では打ち直していない)。

## 詳細

### 該当箇所

- `Sources/SMBee/SMBClientSession.swift` の `close(onEvent:)`
  1. `if let closeTask { … await closeTask.value; return }` (合流の枝)
  2. `guard !isClosed else { onEvent?(.returnedWithoutJoining); return }`
  3. `isClosed = true`
  4. `await closingSession.registerFacade(owner: facadeOwner)` と、子ごとの `await child.child.prepareCloseIntentIfMatching(…)` ← ここで actor が空く
  5. `let task = Task { … closeFacade … performClose … }`、`closeTask = task`
- 契約: `docs/api-stability.md` の「Repeated or concurrent `close()` calls on an SMB client session or scoped tree share one cleanup operation. Calls outside an active operation lease return after cleanup finishes」

原因は actor の再入で、別の actor (`SMBSession`・`SMBClientTreeSession`) を await する 4 の間に、2 本目の `close()` が 1〜2 を通る。監査の 1 体は「`SMBSession` が自前の executor を持つから」と理由を書いたが、executor の種類は関係しない (別の actor への await は必ず中断点になる)。

### 発火条件

2 つの Task が同じ `SMBClientSession` の `close()` を、どちらも operation lease の外から呼ぶ。2 本目が、1 本目の 4 の await の間に actor に入ると、後片付け (TREE_DISCONNECT・LOGOFF・transport を閉じる) が終わる前に 2 本目が戻る。
戻った側が「閉じ終わった」前提で次の処理 (同じサーバへの接続し直し・プロセスの終了・資源の解放の確認) へ進むと、後片付けの途中の状態と重なる。子の tree が多いほど 4 が長くなり、窓が広がる。

### 既存のテスト

`Tests/SMBeeTests/SMBClientCloseReconnectRaceTests.swift` の `testConcurrentSessionCloseWaitsForFirstCleanup` は、TREE_DISCONNECT が送られ、cleanup の sleeper が登録された後に 2 本目を起こすので、この窓を通らない (反証レビューがテストの本体を読んで確かめた)。

### 同じ形のほかの場所

閉じる過程を `isClosed` (Bool) と、後から入る別の値 (`closeTask`・`closeOutcome`・`cleanupIntent`) の 2 つで持ち、間に await を挟む形が 3 か所にある。

- `SMBClientSession.close(onEvent:)` (この issue)
- `SMBClientTreeSession.closeReporting` (`isClosed = true` の後に await、`closeOutcome` は最後に入る。[210](210-bug-second-tree-close-fails-during-cleanup-intent-preparation.md))
- `SMBSession.prepareTreeCleanupIntent` (quarantine を始めてから `treeCleanupIntents` に入れるまでに await。ただし await があるのは、その tree に処理中の request があるときだけ。210)

1 か所ずつ分岐を足して直すと、閉じる経路を足すたびに同じ窓が戻る。

## 対応方針

1. 回帰テストを先に置く。2 本目を起こす時点を「4 の最初の await の直後」「子の prepare の中」の 2 点に分け、どちらでも 2 本目が `.joinedExistingCleanup` を出し、1 本目の後片付けが終わるまで戻らないことを assert する。時点は sleep で作らず、テスト用の hook で止める。「子の prepare の中」には既存の `setTreeCleanupIntentPreparedHookForTesting` が使える (子の `prepareTreeCleanupIntent` の末尾で呼ばれ、4 の内側にあたる)。「4 の最初の await の直後」で止める hook は今は無いので足す。`setOperationBarrierEvaluationHookForTesting` は close の worker の中 (`closeTask` が入った後) でしか呼ばれないので、窓の中では使えない。「`closeFacade` の中」も `closeTask` が入った後なので、既存のテストと同じ形になる (反証レビューの指摘)。並行のテストなので 3 回続けて緑を見て、直しを外す変異で赤を見る
   - 「`isClosed = true` の後、`closeTask` を入れるより先に await がある形」を落とす検査 (source の形のテストか lint) も検討する。done/102 の 17 は、守る検査が無いまま後の commit で崩れた
2. 直し方 (監査で割れた。**ユーザー判断**):

| 案 | 何が起きるか | 今の挙動から失われるもの・懸念 |
|---|---|---|
| A. 4 を `Task` の中へ移し、`isClosed = true` と同じ同期の区間で `closeTask` を入れる (issue 106 Commit 4 の前の形に戻す) | 窓が無くなる | lease の中から呼んだ `close()` が戻った時点で、子の tree の close intent が立っている、という今の順序が崩れる恐れがある (`close()` が戻った後の子の操作を断る前提)。移す前に、`prepareCloseIntentIfMatching` が立てる intent を読む箇所を grep し、順序を固定するテストを先に置く |
| B. 2 本目を待たせる continuation の一覧を持ち、`closeTask` が入ったら起こす | 4 の順序はそのまま | 2 つの状態の食い違いを待ち合わせで埋める形で、状態が 1 つ増える |
| C. `isClosed` と `closeTask` を 1 つの状態 (`.open` / `.closing(Task)` / `.closed`) にまとめ、同期で Task を公開する | 状態が 1 つなので、片方だけ立った中間の状態が無くなる。`isClosed` を読む guard (`performReconnect`・`withTree`・監視のループなど) を 1 つの述語に寄せられる | 変更の範囲が広い。A と同じく 4 を Task の中へ入れるなら、順序の懸念も同じ |

   推奨は C を目標にし、順序を固定するテスト (A の懸念) を先に置くこと。tree 側 (210) も同じ形に揃える
3. wire に出る順序が変わりうるので、smoke も回す

## 関連

- [210-bug-second-tree-close-fails-during-cleanup-intent-preparation.md](210-bug-second-tree-close-fails-during-cleanup-intent-preparation.md): tree 側の同じ形
- [121-refactor-smbsession-state-collaborators.md](../pending/121-refactor-smbsession-state-collaborators.md): `SMBSession` の状態の分割。案 C を tree 側まで広げるなら範囲が重なる
- [211-chore-concurrency-audit-low-findings-and-rejections.md](211-chore-concurrency-audit-low-findings-and-rejections.md): `close()` が keepalive の Task を待つ件 (未確認の懸念)

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

崩せなかった主張: 4 が必ず中断点になること、既存のテストが窓を通らないこと、docs の引用。直した記述: テストの時点と hook (窓の中で使えるのは `setTreeCleanupIntentPreparedHookForTesting`)、done/102 の 17 の退行であること、`prepareTreeCleanupIntent` の条件。

## 進捗

- [x] 回帰テスト (2026-12-09、SMBClientCloseReconnectRaceTests): `testConcurrentSessionCloseDuringPreparationJoinsTheFirstCleanup` (準備の中で止める hook `setClosePreparationHookForTesting` を足し、1 本目を `registerFacade` の直後で止めて 2 本目を呼ぶ。2 本目が `.joinedExistingCleanup` を出し、TREE_DISCONNECT が終わるまで戻らない) と `testCloseInsideWithTreeReturnsOnlyAfterTheChildRefusesOperations` (`withTree` の body の中の `close()` が戻った直後の子の `stat` が `treeUnavailable` で断られ、準備の間に CREATE が出ない)。どちらも 3 回続けて緑
  - 変異: 直す前の形 (4 を actor の中で await してから `closeTask` を入れる) に戻す → 窓のテストが赤 (2 本目が `.returnedWithoutJoining`)。案 A (4 を Task へ移し、lease の中の戻りで準備を待たない) → 順序のテストが赤 (子が CREATE を送る)
  - 2 つ目の時点 (「子の prepare の中」) は、1 つ目と同じ窓 (準備の Task の中) なので別のテストにしていない。source の形の検査は置いていない (窓のテストが同じ退行で赤になる)
- [x] 直し方の決定 (2026-12-09、opus の反証を経た判断を任された): 案 A / C (4 を Task の中へ移す) は採らない。反証で崩れた: lease の中から呼んだ `close()` は `.returnedWithoutJoining` で戻り、harness の `beginClose` (受け付けを止める) は Task の中の `closeFacade` でしか走らないので、戻った直後の子の操作を断るのは `prepareCloseIntentIfMatching` が立てる子の `isClosed` だけ。4 を Task へ移すと `withTree` の body の `await client.close(); try await tree.stat(…)` が新しい lease を取って要求を送れる (これを固定するテストは無い)
  - 採る形: `isClosed = true` と同じ同期の区間で `prepareTask = Task { 4 }` と `closeTask = Task { await prepareTask.value; 残り }` を公開する。合流しないで戻る経路 (lease の中の 1 本目と、`if let closeTask` の lease の枝) は、戻る前に `prepareTask.value` を待つ。今の順序を保ったまま窓が無くなる。4 の await (`registerFacade`・`ensureTreeIdentity`・`beginBarrier`) は lease を待たないので、待ち合わせの循環は増えない。`closingChildren` の写しは Task の外で取る
- [x] 実装・smoke (2026-12-09): 上の決定の形。`isClosed` を立てると同じ同期の区間で `closeTask` も入るので、その後の `guard !isClosed` の枝は届かなくなり、消した。全体 1192 本 (skip 31) 失敗 0 (Linux container)、E2E smb302-encrypted-required・smb311-signing-required 失敗 0、make lint rc=0、macOS の swift build rc=0
- 実装の反証レビュー (2026-12-09、opus の read-only 1 体が 5d953c1 を読んだ): P1・P2 なし。崩せなかった: 消した `guard !isClosed` は届かない (`isClosed`・`closePreparationTask`・`closeTask` の書き手はそれぞれ 1 か所で、`isClosed = true` から `closeTask = task` までに await が無い)。準備の Task が受け継ぐ lease の祖先は前の `closeTask` と同じで、準備の経路 (`registerFacade`・`prepareCloseIntentIfMatching`・`prepareTreeCleanupIntent`) は `SMBOperationTaskContext` も取り消しも読まない。`beginTreeRequestBarrier` は lease の終わりを待たないので、lease の中から準備を待っても循環しない。`closingChildren` は前と同じく同期に控える
  - P3 (採った): `if let closeTask` の lease の枝で準備を待つ行を消しても緑だった → `testCloseInsideWithTreeAfterAnOutsideCloseWaitsForThePreparation` を足した (外の `close()` の準備を止めている間に body の中で `close()` を呼ぶ)。その行を消す変異で赤
  - P3 (採った): 順序のテストが「100ms の間に CREATE が出ない」で判定していて、遅い machine では準備を待たない変異を見逃しうる → 準備を止めている間に body の中の `close()` が戻らないことで判定する形に書き換えた。準備を待たない変異で赤
- [x] CI (2026-12-09): `bin/ci/verify-agent-push` が f251df2 (この issue の commit を含む tip) で rc=0
