# 133 refactor: credit window と lease の型が、名前の合わないファイルに同居している

起票日: 2026-12-04
関連: [131-chore-design-audit-low-findings-and-rejections.md](131-chore-design-audit-low-findings-and-rejections.md) (L7), [121-refactor-smbsession-state-collaborators.md](../pending/121-refactor-smbsession-state-collaborators.md)

## 概要

2 つのファイルで、ファイル名と中身が合っていない。

- `Sources/SMBee/SMB2Header.swift` (982 行): wire の header の codec (`SMB2Header`・`SMB2Credit`) と、credit window の状態機械 (`SMB2CreditWindowFastState`・`actor SMB2CreditWindow`) が同居している。後ろの約 750 行が credit window
- `Sources/SMBee/SMBCleanupPreparation.swift`: tree の identity・後片付けの期限・credit の token・操作の lease (`SMBFacadeOwner` 〜 `SMBOperationLeaseHarness`) の 3〜4 群が同居している (監査の 3 体が一致。main は型の所在を読んでいない)

挙動を変えずにファイルを分ける。**今すぐは動かさない** (下の「着手する条件」)。

2026-12-04 の responsibility 監査 (forge Minimum+) の発見。重さの評価は割れた (medium 1・low 2)。

## 詳細

- main が確かめたこと (2026-12-04): `SMB2Header.swift` の型の宣言は 4 つ (`SMB2Header`・`SMB2Credit`・`SMB2CreditWindowFastState`・`SMB2CreditWindow`)。
  同じファイルに `SMBTreeIdentity` (11 回) と `SMBTreeCreditCancellationToken` (8 回) の名前が出る (`grep -o` で数えた。コメントを含む)。どちらも `SMBCleanupPreparation.swift` で定義された型。`SMBSession`・`SMBCleanup`・`SMBFacade` で始まる名前は 0 件
- 131 の「攻めて見つからなかった範囲」は「codec・crypto・transport のファイルから session・client への逆向きの依存は grep で 0 件」と書いた。
  `SMB2Header.swift` をファイル単位で見ると、credit window の部分が tree の identity と credit の取り消しの token の型を参照している。型の単位では credit window は codec ではないので、131 の記述は「codec の型からは 0 件」と読むのが正しい (131 に注記を足す)
- `scripts/check-code-coverage.sh` の `CRITICAL_FILE_FLOORS` は `SMB2Header.swift=88` をファイル名で持つ。ファイルを分けると、この床が header だけを見るようになる

### 3 問のどれが良くなるか

- 探すコスト: credit の不具合を直すときに header の codec のファイルを開かずに済む。lease を直すときに「CleanupPreparation」という名前から探さずに済む
- 責務の分離・参照範囲: 型は既に分かれているので、変わらない。複雑性は下がらない

得るものが探すコストだけなので、単独の作業にはしない。

## 着手する条件

次のどれかのときに、同じ作業の最初の commit (挙動を変えない単独の commit) として入れる。

- 131 の L7 (`SMBOperationLeaseHarness` の改名) を行うとき: lease の型を `SMBOperationLease.swift` へ移す
- credit window の挙動を変えるとき: `SMB2CreditWindow.swift` を新しく作り、`SMB2CreditWindowFastState`・`SMB2CreditWindow` と、`SMBCleanupPreparation.swift` の credit の token を移す。`SMB2Credit` は header の側に残す

## 移すときに同じ commit で行うこと

1. `scripts/check-code-coverage.sh` の `CRITICAL_FILE_FLOORS` に新しいファイルの床を足す。値は移した後の実測で決める
2. `SMBCleanupPreparationTests.testSourceShapeOperationLifecycleWritesStayInsideTransition` はソースのパス (`Sources/SMBee/SMBCleanupPreparation.swift`) を読む (反証レビューが確かめた)。パスを直す。
   読む対象を一覧で持つ形にするなら、移した先が対象から外れても緑のまま通らないことを、実装をわざと壊して確かめる
3. テスト専用の差し込み口 (`SMBCleanupCreditRefundInterleavingPoint` など) は、退行で動く処理と同じ関数に並べたまま移す
4. docs/coverage.md のファイル名の列

## 135 から足したもの (2026-12-11)

- `Sources/SMBee/SMBUnsentRequestRecord.swift` は 135 で actor `SMBUnsentRequestRecord` を消した後、その名前の型を持たない (残るのは `SMBRequestIdentity`・`SMBSessionMonotonicTime`・request の状態の enum・`SMBRetirementReceipt`・`SMBTransferRequestHandle` など)。
  上の移設と同じ時に、ファイルの名前を中身に合わせる

## 進捗

- [x] 131 に注記を足す (逆向きの依存の数え方。2026-12-04)
- [x] lease の型を移した (2026-12-11、commit「refactor: 操作の lease の型を SMBCleanupPreparation.swift から SMBOperationLease.swift へ移す (issue 133)」)。
  `SMBFacadeOwner` から `SMBOperationLifecycle` (旧 `SMBOperationLeaseHarness`) まで。ソースの形を読むテストは新しいファイルを読む (`transitionOperationLifecycle` が見つからなければ落ちる)。
  `scripts/check-code-coverage.sh` の床と docs/coverage.md はこのファイルを名指ししていなかった (`grep` で 0 件) ので、床は足していない
- [x] credit window を `SMB2CreditWindow.swift` へ移した (2026-12-17。ユーザー指示「これらを対応して」で、着手の条件を待たずに行った。commit「refactor: credit window を SMB2CreditWindow.swift へ移す (issue 133)」)。
  移したもの: `SMB2Header.swift` の `SMB2CreditWindowFastState`・`SMB2CreditWindow` と、`SMBCleanupPreparation.swift` の credit の token (`SMBTreeCreditGrantClaim`・`SMBCleanupCreditRefundInterleavingPoint`・`SMBTreeCreditCancellationToken`)。中身は変えていない。`SMB2Credit` は header に残した。
  行数: header 228・window 825・cleanup 146。
  移すときの 4 つ: 1 は床 `SMB2CreditWindow.swift=88` を足した (移す前の `SMB2Header.swift` と同じ値。移した後の実測は window 95.02%・header 99.34%。window の床を 99 にした run は rc=1 で落ちる)。
  2 は該当なし (ソースの形を読むテストが読むのは `SMBOperationLease.swift` で、移したファイルを読むテストは `git grep` で 0 件)。3 は差し込み口を token と同じファイルに並べて移した。4 は docs/coverage.md が型名で書いているので直すところが無い。
  docs/architecture.md の credit window の置き場所を直した。Linux の全体は 1338 本・0 failures (coverage つきの run)、`make lint` と macOS の build も通った
- [x] `SMBUnsentRequestRecord.swift` の名前を中身に合わせる (上の「135 から足したもの」)。2026-12-11 に `SMBRequestRecord.swift` へ改名した (中身は変えていない。
  ファイル名を名指しするコード・設定・テストは `git grep` で 0 件。Linux の全体は 1263 本・0 failures)
- 2026-12-11: 131 は done (L1〜L9 は決着。L8 の残り (DFS の cache のリセットと注入の口・向き先の allowlist) は利用者の需要が出たときに新しい issue で扱う)。この issue への影響は無い
- 2026-12-17: 決着して閉じる。`SMBCleanupPreparation.swift` に残るのは tree の identity (`SMBTreeIdentity`・`SMBSessionIncarnationIdentity`) と後片付けの期限 (`SMBCleanupDeadlines` と 2 つの enum) の 146 行で、credit の token と lease は出ていった。
  identity を別のファイルへ移すのは探すコストだけの変更なので行わない (この issue の「3 問」と同じ理由)。再提起するなら、identity と期限を一緒に変えずに別々に変えた commit が続くことを示す
