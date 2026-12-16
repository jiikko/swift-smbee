# 135 cleanup: SMBUnsentRequestRecord の actor を本番が使わず、テストだけが使う

起票日: 2026-12-04
関連: [121-refactor-smbsession-state-collaborators.md](../pending/121-refactor-smbsession-state-collaborators.md), [done/106-feat-unsent-request-retirement-primitive.md](106-feat-unsent-request-retirement-primitive.md), [done/119-refactor-split-smbclient-and-test-monoliths.md](119-refactor-split-smbclient-and-test-monoliths.md)

## 概要

`Sources/SMBee/SMBUnsentRequestRecord.swift` の `actor SMBUnsentRequestRecord` は、`Sources` の中では自分のファイルにしか名前が出ない。
使うのは `Tests/SMBeeTests/SMBWireDiagnosticsTests.swift` だけ (`SMBUnsentRequestRecord(` が 17 か所)。
このテストが検査するのは本番のコードが呼ばない actor の遷移で、本番の record (`SMBSessionActiveRequestRecord` と `SMBSession` の遷移) が退行しても落ちない。

2026-12-04 の responsibility 監査 (forge Minimum+) の発見。main が `grep -rln 'SMBUnsentRequestRecord\b' Sources Tests` (2 ファイル) と `grep -c 'SMBUnsentRequestRecord('` (17) で確かめた。
grep は型を解決しないので、消す前に `make lint-analyze` (unused_declaration) でも確かめる。

## 詳細

- 同じファイルにある `SMBRequestIdentity` などは本番が使う。消す対象は actor と、actor だけが使う型 (`SMBOneShotCreditRefundToken`・`SMBRequestRefundOwner`・`SMBRequestRetirementEffectOwner`・`SMBRequestAcknowledgementState`・`SMBRequestAcknowledgementSnapshot`)。反証レビュー (opus) が型ごとに数え、どれも `Sources` の中の参照は自分のファイルだけだった。
  `SMBRequestRecordSnapshot` は消さない (`SMBClient.swift` の `postAuthRequestRecordSnapshotForTesting` が使う。main が grep で確かめた)
- `SMBUnsentRequestActivationTests` は本番の経路を試している (監査のエージェントの判定)。名前が似ているが、消す対象ではない。
  done/119 は、このファイルが `SMBUnsentRequestActivationTests.swift` と「1対1 に対応する」と書いていて、この判定と合わない。対応方針 2 のときに中身を読んで確かめる
- done/119 の Phase 2a は、このファイルを「独立した状態型・actor の分離」として作った。actor が本番に接続されていないことは 119 に書かれていない

### 発火条件

未送信の要求の後片付け (credit の返金・ack の後の receipt) を本番で変えたとき、`SMBWireDiagnosticsTests` の 17 か所は緑のまま通る。
テストがあるので守られていると読み違える。

## 対応方針

1. done/106 を読み、この actor を後の milestone で本番に接続する計画が残っていないかを確かめる (反証レビューの grep では見当たらなかった。done/106 が「production は未接続」と書くのは準備の段 (lease など) の方)。残っていれば、この issue は「接続する」か「計画を取り下げる」かの判断に変わる
2. `SMBWireDiagnosticsTests` の 17 か所を 1 つずつ読み、主張を本番の record に向け直すか、本番の側に同じ主張のテストが既にあれば消す。
   消す前に、そのテストだけが捕まえる本番の壊し方を当て、残るテストが落ちることを確かめる (落ちなければ向け直す)
3. actor と、actor だけが使う型を消す。`make lint-analyze` を回す
4. 消す前後で `SMB2CreditWindow` の coverage を比べる (このテストだけが通していた返金・shrink の行があれば、床を割る。未確認)
5. 失ったカバレッジがあれば、この issue に書く

## 進捗

- [x] done/106 の計画の確認: 106 は actor を「record が credit window を直接呼ぶ」準備として入れ、actor の doc も「将来の呼び出し元のため。この milestone の post-auth の呼び出しは MessageId 先の経路のまま」と書いていた。
  その後の 106 の段 (D2 の未送信の要求・Tree の barrier) は、本番の record (`SMBSessionActiveRequestRecord` と `SMBSession` の遷移) の側に作られ、actor へつなぐ計画は残っていなかった
- [x] テストの扱い: actor を使うテストは `SMBWireDiagnosticsTests.swift` の中の別のクラス `SMBRequestRetirementPrimitiveTests` の 13 本 (本文の 17 か所は `SMBUnsentRequestRecord(` の行数) と、`SMBOneShotCreditRefundToken` の 1 本。
  14 本とも actor と token の遷移だけを検査していて、本番の record に同じ主張を向け直す先は無いので消した。actor のテストだけが本物の credit window を通していた経路 (待っている reserve の取り消し) は下の変異で確かめた
- [x] actor と、actor だけが使う 5 つの型を消した。テストの側で使われなくなった helper (`SMBRetirementCallbackCounter`・`SMBRequestRecordLifetimeProbe`・`SMBWeakRequestRecordBox`・`SMBRetirementCreditProbe`) も消した
- [ ] lint-analyze: この Mac ではテストを含む analyze が回らないので、push の後の CI の `swiftlint-analyze` で見る

## 結果 (2026-12-11)

- 変異: `SMB2CreditWindow` の reserve の待ちの `onCancel` を空にした (取り消された待ちが列に残る)。消す前の木で全体を回し、actor のテスト以外の 6 本が落ちた:
  `SMBCreditWindowTests.testSMB2CreditWindowReserveIsCancellable`・`SMBRequestTimeoutTests.testCreditParkedRequestDoesNotStartRequestTimeout`・
  `SMBUnsentRequestActivationTests` の 3 本・`SMBWireDiagnosticsTests.testCleanupCloseDeadlineBeforeSendRetiresOnlyThatFileId`。
  消した 14 本だけが捕まえる本番の壊し方は見つからなかった (actor は本番から呼ばれないので、actor の遷移の退行は本番に影響しない)
- `setReservationAcquiredHookForTesting` と `waitForPendingWaiterCount` は `SMBCleanupPreparationTests` などがまだ使うので残した
- テスト: Linux の全体 (`--skip SMBeeE2ETests`、hang しうる `testCleanupSoftTimeoutKeepsRecordUntilClaimedGrantRefundCompletes` を skip) で 1231 本・0 failures (消す前は 1245 本。差の 14 本が消したテスト)。macOS の build と `make lint` も通った
- 対応方針 4 の coverage の比較はしていない (代わりに上の変異で取り消しの経路を確かめた)。全体の line coverage の床は、消した行の分だけ数字が動く。CI の coverage の job で見る
- `Sources/SMBee/SMBUnsentRequestRecord.swift` には、もう `SMBUnsentRequestRecord` が無い (`SMBRequestIdentity`・receipt・`SMBTransferRequestHandle` などが残る)。名前の直しは [133](../133-refactor-credit-window-and-lease-types-live-in-misnamed-files.md) に足した
