# 207 (bug): operation lease の ID が再接続の前後で重なり、withTree が precondition で落ちる

起票日: 2026-12-05

## 概要

operation lease の ID は「facade の owner」と「`SMBSession` ごとに 0 から数える連番」の組で、session の世代を含まない。
一方、今生きている lease の ID はプロセス全体で 1 つの集合に入れ、同じ ID が 2 つ入ると `precondition` で落とす。
`SMBClientSession` の owner は再接続しても変わらないので、再接続の前の `withTree` がまだ body を実行している間に、再接続の後の `withTree` が同じ連番の lease を取ると、利用者のプロセスが trap する。

concurrency 監査 (2026-12-05。forge Minimum+) の発見 (型は K4: 共有の名前空間の衝突)。コードの読み合わせで 2 体が成立を確かめた。**実行での再現はしていない** (この Mac には Xcode が無く、host でテストを回せない)。

## 詳細

### 該当箇所

- `Sources/SMBee/SMBCleanupPreparation.swift`
  - `SMBOperationLeaseID`: 欄は `owner` と `sequence` の 2 つ。session を表す値は `SMBOperationLease` の `session` にあり、ID には入らない
  - `SMBOperationTaskContext.activeLeaseIDs`: static の集合 (プロセス全体で 1 つ)。`withLease` が ID を入れ、入らなければ `precondition(inserted, "operation lease cannot be active twice")`。`precondition` は最適化したビルドでも落ちる
  - `SMBOperationLeaseHarness.nextLeaseSequence`: harness ごとに 0 から始まる。harness は `SMBSession` が 1 つずつ持つ (`SMBClient.swift` の `operationLeaseHarness`)
  - `SMBFacadeOwnerAllocator.make`: こちらは lock つきの static の採番で、プロセス全体で重ならない
- `Sources/SMBee/SMBClientSession.swift`
  - `facadeOwner`: `let` で、actor の寿命のあいだ同じ値
  - `withTree`: `setupSession.acquireOperationLease(owner: facadeOwner, tree: nil)` で親の lease を取り、`SMBOperationTaskContext.withLease(parentLease)` の中で body を走らせる
  - `performReconnect`: 新しい `SMBSession` を作って `session` を差し替える。新しい session の harness は連番を 0 から数え直す

子の lease の owner (`childOwner`) は `withTree` のたびに `SMBFacadeOwnerAllocator.make()` で作るので重ならない。`SMBClientTreeSession` の操作が取る lease も子の owner を使う。重なるのは、`SMBClientSession` の `facadeOwner` で取る親の lease だけ。

### 発火条件

1. `SMBClient.connect` の session で `withChangeNotifications(autoReconnect: true)` を回す (`performReconnect` を起こすのは、今はこの監視のループと `reconnectForTesting` だけ)
2. 同じ session で `withTree` (A) を呼ぶ。古い `SMBSession` の harness で親の lease が連番 n で取られ、body が長く走る
3. 接続が切れて監視が再接続し、`session` が新しい `SMBSession` に替わる。A の body はまだ戻っていない (A の lease の ID は集合に残っている)
4. 別の Task (または A の body の中) から `withTree` (B) を呼ぶ。新しい harness での親の lease の連番が n なら、`withLease` の `precondition` で落ちる

連番が一致する典型は n = 0: 接続して最初に取った lease が A の親の lease で、再接続の後に最初に取る lease が B の親の lease のとき。連番は同じ harness が出す子の lease・`SMBClientTreeSession` の操作の lease でも進むので、一致しない組み合わせでは落ちない。新しい harness で B より先に lease を取るものは無い (`performReconnect` の TREE_CONNECT と監視は lease を取らない) ので、再接続の後の最初の `withTree` は必ず連番 0 になる。

A が終わった後に B が同じ ID を取る順序では trap は起きないが、A の body が起こした非構造の `Task {}` は task-local の ancestry を引き継ぐので、その Task から見た `SMBOperationTaskContext.hasActiveLease()` は B の lease が生きている間 true を返す。その Task から `close()` を呼ぶと、合流しない枝 (`.returnedWithoutJoining`) に入る (反証レビューの指摘。未再現)。

落ちるのは error ではなく trap なので、利用者は捕まえられない。

### 既存のテスト

`Tests/` 全体で、1 つのテスト関数の中に再接続 (`reconnectForTesting` か `autoReconnect: true`) と `withTree(` の両方を含むものは 0 本 (反証レビューが数えた)。この組み合わせを通すテストは無い。

## 対応方針

1. 回帰テストを先に置く: fake の transport で、`withTree` の body の中で `reconnectForTesting` を最後まで進め、同じ body の中 (と別の Task) から `withTree` を呼ぶ。落ちずに 2 つとも戻り、lease が全部 release されることを assert する。直す前は trap するので、赤は「テストのプロセスが落ちる」で見る
2. 直し方 (監査で 3 案に割れた。**ユーザー判断**):

| 案 | 何が起きるか | 今の挙動から失われるもの・懸念 |
|---|---|---|
| A. ID に session の世代を入れる (`SMBOperationLeaseID` に `SMBSessionIncarnationIdentity` を足す。`SMBTreeIdentity` が session の世代を持つのと同じ形) | 別の session の lease は別の ID になる | ID を作る・照合する箇所 (`hasActiveLease` の ancestry の照合を含む) を全部同じ鍵に揃える必要がある |
| B. 連番をプロセス全体で 1 つにする (`SMBFacadeOwnerAllocator` と同じ lock つきの static の採番) | 直す箇所が採番の 1 か所で済む | 連番の値を前提にしたテストは無い (反証レビューが `Tests/` を `.sequence`・`SMBOperationLeaseID(`・`lease.id` で探して 0 件)。`nextLeaseSequence` を名指しするのは `SMBCleanupPreparationTests.testSourceShapeOperationLifecycleWritesStayInsideTransition` の正規表現だけで、採番を外へ移しても落ちない (移した後の採番をこの検査は守らない) |
| C. プロセス全体の集合と `precondition` を外し、`hasActiveLease` を harness に聞く | 集合そのものが無くなる | `hasActiveLease` は同期の関数で、`close` の分岐から await なしで呼ばれている。非同期にすると `close` の窓 (208) が増える |

   推奨は B (直す箇所が 1 つで、揃え漏れが残らない)。A は ID の意味としては正しいが、照合する側の揃え漏れを型が止めない
3. 直した後に、ID が重なったときの扱いを決める: 内部の採番の誤りが利用者のプロセスの trap になる形を残すか、debug では assert・release では warn のログを出して続けるか。今の `precondition` が見つけた不具合の記録は issues と docs に無い (反証レビューが探した。`precondition` が入ったのは issue 106 Commit 4 の commit)。採番を直した後に重なる経路は挙がっていないので、推測で防御を足す形にならないかを先に判断する

`Sources/SMBee` を変えるので、`make test` → `bin/e2e/container-samba.sh` → push の後に `bin/ci/verify-agent-push` の順で確かめる。

## 関連

- [132-bug-client-session-operation-continues-on-new-connection-after-reconnect.md](../132-bug-client-session-operation-continues-on-new-connection-after-reconnect.md): 再接続をまたぐ操作のもう 1 つの不具合。発火の前提 (監視の再接続) が同じ
- [208-bug-concurrent-session-close-returns-before-cleanup-finishes.md](208-bug-concurrent-session-close-returns-before-cleanup-finishes.md): 案 C を採ると影響する
- [211-chore-concurrency-audit-low-findings-and-rejections.md](../211-chore-concurrency-audit-low-findings-and-rejections.md): 外した付記 (別 session の lease の取り違え) の理由

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

崩せなかった主張: 発火の成立 (古い lease の ID は `withLease` の defer でしか集合から抜けず、`performReconnect` は lease を待たない)、n = 0 で一致する順序、再接続の起点が 2 つだけであること。直した記述: 一致しない組み合わせの帰結 (非構造の Task からの取り違え)、既存のテストと案 B の「未確認」の決着。

## 進捗

- [x] 回帰テスト (2026-12-09): `SMBCleanupPreparationTests.testLeasesFromTwoWireSessionsForTheSameOwnerStayDistinctWhileBothAreActive`。fake の transport で再接続を通しで組む代わりに、同じ owner を 2 つの `SMBSession` (再接続の前と後の wire session) に登録して lease を 1 つずつ取り、ID が違うことと、2 つを入れ子で生かして落ちないことを見る。ID が重なったら trap させずに XCTFail で止める。直す前の木で赤 (「the new wire session reused the active lease ID」)、直した後に緑
- [x] 直し方の決定 (2026-12-09、ユーザーが opus の反証を経た判断を任せた): 案 B。opus の read-only 1 体の反証で崩せなかった: 連番の値・harness ごとであること・0 から始まることに頼る箇所は無い (`SMBOperationLeaseID` の生成・`activeLeaseIDs`・harness の `leases`・`hasActiveLease` と、source の形の検査の正規表現だけ。lease の ID で並べる箇所も無い)。B は 211 の付記 (harness の `hasActiveLease(in:)` が別の session の同じ (owner, 0) を取り違える件) も一緒に閉じる。案 A は ancestry の frame の全部に世代を持たせないと閉じないので、B より安全ではない
- [x] 実装・smoke (2026-12-09): `SMBOperationLeaseID.make(owner:)` (lock つきの static の採番) にし、harness の `nextLeaseSequence` を消した。source の形の検査の正規表現からも `nextLeaseSequence` を外した。全体 1189 本 (skip 31) 失敗 0 (Linux container)、E2E smb302-encrypted-required 24 本・smb311-signing-required 24 本 失敗 0、make lint rc=0、macOS の swift build rc=0
- 実装の反証レビュー (2026-12-09、opus の read-only 1 体): 崩せなかった。`SMBOperationLeaseID` を作るのは lock の中の `make(owner:)` だけで、harness の `hasActiveLease` (`leases[frame.leaseID]` と owner の確認) もプロセス全体の集合も、プロセスで一意な ID を見る。`nextBarrierSequence` は harness ごとのままだが、barrier の受け取りはプロセス全体の集合に入らない
- [x] CI (2026-12-09): `bin/ci/verify-agent-push` が f251df2 (この issue の commit を含む tip) で rc=0
- [x] ID が重なったときの扱いの決定 (2026-12-09): `precondition` を残す。`withLease` の呼び出し元は `withTree` (親と子の別の lease) と `SMBClientTreeSession.withOperationLease` (毎回新しい lease) だけで、B の後に重なる経路は挙がっていない
