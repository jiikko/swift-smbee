# 153 refactor: TreeId の生の値から identity を引くたびに、無ければ登録する (ensureTreeIdentity)

起票日: 2026-12-05
関連: [121](121-refactor-smbsession-state-collaborators.md), [152](152-refactor-facade-lease-procedure-assembled-by-callers.md), [155](155-chore-encapsulation-audit-low-findings-and-rejections.md)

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
[152](152-refactor-facade-lease-procedure-assembled-by-callers.md) の順序 (本番では届く経路が見つかっていない) が起きると、`treeIdentityForRequest` が退役した TreeId に新しい identity を登録し、受付の検査を通って、切断済みの TreeId で wire へ要求が出る。
監査の中で medium と判定されたのは、152 と重なったときの評価。152 が本番で届かないので、今の重さは low。

## 対応方針

1. `SMBResourceRetirementLedger` に、登録しない問い合わせ (`liveTreeIdentity(for:)`。無ければ nil → 呼び出し側は `treeUnavailable`) を置き、本番の箇所をそれに替える
2. 無ければ登録する入口はテスト用 (`ForTesting`) に限る。先にテストの 26 行を、その入口へ分ける
3. transfer の state に、受け付けたときの identity を持たせ、後片付けの走査を identity で比べる
4. hot path なので Performance の gate を見る。`Sources/SMBee` を変えるので smoke が要る

## 着手する条件

152 を直すとき (152 の対応方針 4)、または `SMBResourceRetirementLedger` に問い合わせの API を足すとき。121 の候補 2 (ledger への移設) は完了済みなので、121 の残りの候補とは別の作業になる。

## 進捗

- [ ] 152 と同じ作業で入れる
