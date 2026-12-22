# 279 (bug): credit の付与を待つ経路で、WRITE の supplier が古い残高 0 を読んで 1 credit に縮める

起票日: 2026-12-17

## 概要

276 の修正は付与が待たない経路だけを塞いだ。付与を待つ経路 (`await creditWindow.grant`) で同じ窓が残る。

## 詳細

276 (WRITE の応答で credit が補充されたのに、直前に読んだ残高 0 で次の供給を 1 credit に縮める) の修正は、残高を読む前に
`creditRevision` を控え、読んだ後に revision が変わっていれば縮めずに読み直す形にした (`SMBClient.swift` の `stepWriteTransfer`
の `revisionBeforeBalance`)。revision は付与の後の `signalWriteTransfersForCreditAvailability` で進む。

PR #14 の反証レビュー (opus の read-only、2026-12-17) が、付与を待つ経路では同じ窓が残ると指摘した。コードで辿った順:

1. WRITE の応答の処理で、`commitResponseEffects` が actor の 1 回の番の中で `completeWriteTransferRequest` を呼び、slot を外す
   (この時点で `committedSlotCount` は 0 になりうる)
2. 続く `await recordCreditGrants` → `applyCreditGrants`。`SMB2CreditWindow.grantIfUncontended` (中身は `grantSynchronously`) は、
   別の操作が credit を待っている (`waitersPending`。同じ session で読み込みを並べているなど)・`failed`・`servicingWaiters`・
   テストの hook を入れた (`grantHookInstalled`) のどれかで nil を返し、`await creditWindow.grant` で SMBClient の actor を手放す
3. 手放している間に `stepWriteTransfer` が走り、`revisionBeforeBalance` を控えて `await creditWindow.balance` を読む。
   `creditWindow` の actor で付与より先に読まれると残高は 0。revision はまだ進んでいない (進むのは 2 の付与が戻った後)
4. 3 が SMBClient の actor に戻ったとき、2 の続き (revision を進める) より先に走ると、残高 0・`committedSlotCount` 0・revision 不変の
   組を読み、`supplierLength = min(candidateLength, SMB2Credit.unitSize)` (65,536 B) に縮める

- 本番で 3 が付与より先に読むには前提が要る: hook の無い本番では `grant` は `creditWindow` の actor の 1 回の番で終わり、そのジョブは
  SMBClient の actor を手放す前に積まれる。3 の `await creditWindow.balance` はその後に積まれるので、先に読まれるには、優先度による
  ジョブの入れ替わり (WRITE の task の優先度が受信の task より高い) などが要る (推論。未実測)。未再現
- 起きたときの影響は 276 より狭い: この経路を通るのは別の操作が credit を待っているときで、`grant` は付与の直後に `resumeReadyWaiters` で
  待っている側に credit を渡す。そのため付与の後に読んでも残高は本当に 0 でありうる。そのとき 1 credit に縮めるのは誤りではない。
  誤りになるのは、待っている側に渡した後も credit が残る場合だけ。その場合は次の WRITE が 1 credit の大きさになり、余分な供給と要求が 1 回増える。データは壊れない
- 付与が待つ経路そのものはテストが通る (`SMBWritePipelineTests.testCreditGrantBetweenBalanceReadAndRevisionSnapshotDoesNotLoseWakeup`。
  付与の出どころは CREATE の応答)。WRITE の最後の応答で slot を外した後に付与が待つ組み合わせのテストは無い

## 対応方針 (案。未決)

- A: slot を外すとき (`completeWriteTransferRequest`) に、まだ付与が反映されていない応答があることを supplier に見せる
  (例: 付与待ちの件数を持ち、0 でない間は縮めずに待つ)
- B: slot を外す処理を付与の後へ移す (応答の処理の順が変わるので、READ と取り消しの経路への影響を先に洗う)
- どちらでも、先に赤を確かめるテストを書く。差し込み口は既にある: `SMBClient.setCreditGrantActorHookForTesting` で入れる
  `SMB2CreditWindow.grant` の先頭の hook は付与を当てる前に待ち、その間 `creditWindow` の actor は再入できるので `balance` が付与より先に返る
  (hook を入れると `grantIfUncontended` も nil を返し、必ず待つ経路に入る)。`creditGrantAfterAwaitHookForTesting` は付与の後に呼ばれるので、この窓は作れない
- 着手の前に、本番で 3 が付与より先に読まれうるか (上の前提) を確かめる。起きないなら、テストの hook でしか作れない窓として閉じる

## 関連ファイル

- `Sources/SMBee/SMBClient.swift`: `stepWriteTransfer` の `revisionBeforeBalance`・`applyCreditGrants`・`recordCreditGrants`・
  `completeWriteTransferRequest`・`signalWriteTransfersForCreditAvailability`
- `Sources/SMBee/SMB2CreditWindow.swift`: `grantIfUncontended`・`grant`
- 276 (待たない経路の修正)

## 進捗

- 2026-12-17: 起票 (276 の反証レビューの P2 から)。opus の read-only の反証レビューを通し、P1 (差し込み口とテストが既にある)・
  P2 (本番での到達の前提・影響の範囲)・P3 (nil を返す条件) を反映した。1〜4 の順・1 と 4 の間で creditRevision を進める経路が無いこと・
  参照は反証されなかった
- 2026-12-18: 276 を done にした (待たない経路の修正。この issue が待つ経路を継続する)
- 2026-12-18: 案 A で直した。`SMBClient` に `creditGrantsInFlight` を持ち、`applyCreditGrants` の待つ経路 (`await creditWindow.grant`) の前後で増減する。
  減らした後は付与の credit が 0 でも `signalWriteTransfersForCreditAvailability` で write の待ちを起こす。supplier は残高 0・slot 0・revision 不変でも、
  付与が当たっていない (`creditGrantsInFlight > 0`) 間は 1 credit に縮めずに待つ。slot を外す処理と付与の間に await は無い (`commitReceivedFrame` は
  `commitResponseEffects` の後すぐ `recordCreditGrants` に入り、待つ経路の前に数を増やす) ので、supplier が数 0 で古い 0 を読む窓は残らない。
  本番で 3 が付与より先に読まれうるか (優先度によるジョブの入れ替わり) は確かめていない。スケジューリングの順に頼らない形で塞いだので、確かめる必要は無くなった。
  テスト `testSupplierWaitsForAGrantStillInFlightInsteadOfShrinkingToOneCredit` (最後の WRITE の付与を `setCreditGrantActorHookForTesting` で止め、
  supplier が待ちに入ることと、付与の後に 3 credit 分 (196,608 B) を求めることを見る)。変異で red: 縮める条件から `creditGrantsInFlight == 0` を外す。
  3 回続けて緑。付与が 0 credit のときの起こし直し (減らした後の signal) を外す変異はこのテストでは見えない (付与が 3 credit で、後の signal が起こす)。
- 2026-12-18 敵対的レビュー (opus) の結果と対応:
  - P2 (対応): 付与を待つ枝は `continue` で抜けるだけで、ループの先頭の待ちは `committedSlotCount > 0` のときしか入らないので、付与が当たるまで
    balance の読み直しを繰り返す空回りになっていた。枝の中で `waitForWriteTransferEvent` で待つ形に直し、continuation が待ちに並んだ時点で数える口
    (`waitForWriteSuppliersParkedForCreditGrantsForTesting`) をテストが待つ。変異で red: 待たずに `creditWaitRevision` を置いて `continue` する (空回り)。
    数を足してすぐ戻す変異は前の口では緑のままだったので、数える位置を並んだ時点へ移した。
  - P2 (対応): 0 credit の付与で起こされる経路のテスト `testAZeroCreditGrantStillWakesTheSupplierParkedOnIt` を足した。減らした後の signal を外す変異は
    このテストでは緑のまま: その WRITE 自身の付与なら、付与の確認の後の `signalTransferWindowOwnerChange` が起こす (signal の呼び出し元を print で
    観測した)。無条件の signal が要るのは、ほかの応答の付与で待ちに入ったときだけで、その形はこのテストでは作っていない (記録だけ)。
  - P3 (記録): 返金 (`refundCredit` の `await creditWindow.refund`) で最後の slot が返るときにも、同じ古い 0 を読む窓がある。今回は付与だけを数えている。
    再提起するなら、返金で slot 0・残高 0 になる経路を hook で再現してから。
    → 313 で解消 (返金も同じ数で数え、待ちの無い返金は同期で当てる)。
  - P3 (受容): 待つ経路の付与の後は、付与の credit が 1 以上でも signal が 2 回走る (無条件の分と `totalCredits > 0` の分)。revision を進めて読み直すだけで、
    判断は変わらない。
  - 反証できなかった: 数の増減の対 (`grant` は throw も取り消しもしない)、READ 側の同じ縮め方 (`SMB2Credit.unitSize` に縮めるのは WRITE だけ)。
- 2026-12-18 敵対的レビュー 2 周目 (opus。commit `fix: 付与を待つ WRITE の supplier を空回りさせず event で待たせる (issue 279)` まで):
  - P2 (対応、未実測): 付与が待つ経路に入るのは credit の待ちが既に並んでいるときで、付与はまずその待ちに配られる。起きた supplier が 0 を読み直し、
    次の応答の付与が既に数を上げていれば待ち直すので、他の通信が続く間、前の挙動 (縮めて待ちの行列に並ぶ) より不利になりうる。
    `stepWriteTransfer` の 1 回の処理で付与を待つのは 1 回までにした (`waitedForGrantInFlight`)。2 回目からは前の挙動に戻る。
    テストは置いていない: 付与は受信のループで 1 本ずつ当たるので、数が 2 以上になるのは、起きた supplier と次の frame の付与の順が入れ替わるときだけで、
    その順をテストから決めて作れない。再提起するなら、READ と WRITE を同じ session で流して WRITE の supplier の所要が前より伸びる実測を添えて。
  - P3 (受容): 付与 2 本が待つ間に 1 本目で revision が進んでも、2 本目まで待つ。1 回までの上限があるので延びは付与 1 本分。
  - P3 (記録): 待っている間に cancel・session の close をするテストは無い。今の待ちは `stopWriteTransfer` の signal と `removeWriteTransfer` で起きる
    (レビューが経路を読んで確かめた。実行はしていない)。
  - 反証できなかった: 待ちに入る前の取りこぼし (数の確認から待ちに並ぶまで await が無い)、終了の経路、`onParked` の隔離。
- 2026-12-18 検証の記録 (275040d): `bin/ci/verify-agent-push` rc=0。Test https://github.com/jiikko/swift-smbee/actions/runs/50209985110 、
  E2E https://github.com/jiikko/swift-smbee/actions/runs/50209985541 、Performance https://github.com/jiikko/swift-smbee/actions/runs/50209985106 、
  Issues https://github.com/jiikko/swift-smbee/actions/runs/50209985566 。すべて success。smoke の代わりに Linux の E2E を 2 profile (302・311) で rc=0。
  Performance の regression gate は PASS (20 ペア)。`write_stream` の throughput は -2.10% (95% CI -3.60%〜-0.52%、Holm p=0.13) で、gate は「within noise」と判定した。
  user CPU は +3.38% (95% CI +1.43%〜+5.40%、Holm p=0.03) で、CI が 0 をまたがない。原因は切り分けていない。
  候補は、待つ経路の付与のたびに走る無条件の signal (付与 1 本につき write の起こし直しが 1 回増える)。
  再提起するなら、その signal を `totalCredits == 0` のときだけにした場合の同じ測定と並べて。
