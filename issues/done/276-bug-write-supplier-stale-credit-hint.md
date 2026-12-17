# 276: WRITE 応答の直前の残高と直後の送信数を組み合わせ、次の供給サイズを過小にする

## 対象・発生条件
- 基準 `f646f160ea3381f30bf9bef58422ad19738ed72f`。公開 `SMBClientSession.upload(path:totalBytes:nextChunk:)` (省略可能な引数を除く) から `Sources/SMBee/SMBClient.swift` の `stepWriteTransfer` (9485–9514)、`completeWriteTransferRequest` (10725)、`applyCreditGrants` (8235) を通る経路。既存契約は [issue 102 M3](102-task-architecture-review-2026-10-01.md)。
- 1 MiB の WRITE で 16 credit を使い切ったとき、supplier の次の上限を決めるために `await creditWindow.balance` が 0 を読む。session に戻る前に直前の WRITE が完了し、最後の送信スロットが退役して 16 credit が補充されると、古い残高 0 と新しい残スロット数 0 の組合せになる。従来の revision の記録は「送信中の WRITE が残る場合」の待機には効くが、この場合は待機分岐に入らない。

## 観測事実・影響・未検証
- Mac の既存試験 `SMBWritePipelineTests.testSupplierWaitsForCreditBeforeChoosingTheNextWriteSize` (通常の合成 2 MiB、CREATE と WRITE ごとに 16 credit)。基準の `make test` と `swift test --filter SMBWritePipelineTests.testSupplierWaitsForCreditBeforeChoosingTheNextWriteSize` で、次の 1 MiB の要求が 65,536 B に縮んだ。未変更バイナリの単独 5 回中 5 回で同じ失敗。再現率はこの実行環境の値で、一般の通信での頻度ではない。
- 診断専用に残高と件数だけを観測し、取得値 0、再開時の同窓の値 16、送信中スロット数 1→0、creditRevision 0→1 を確認。2 回目の supplier 上限・実 WRITE ともに 65,536 B。余分な供給と要求を招く。試験の後続の connectionClosed は 2 要求だけを想定した模擬相手での結果で、実サーバーでの切断やデータ破損を示すものではない。診断出力は変更に含めない。
- スループットへの影響は未計測。サーバーによる少量付与、他の操作による消費は別であり、常に 1 MiB を保証する変更ではない。

## 修正案・維持する契約
- 残高が 0 で送信中の WRITE もない場合でも、読み取り前後で creditRevision が変化したら 1 credit に縮めず再評価する。既存の待機ループは古い revision を渡せば待機せず再評価する。送信中で 0 のままなら従来どおり応答で起床する。同期 snapshot の用途を増やさず、既存の設計検査を維持する。
- ヒントは予約ではない。supplier 呼出し後の本予約と送信時の上限、取消・期限検査、0 credit かつ送信中なしでの EOF・供給エラーの取得、公開 API は変えない。

## 完了条件・次のアクション
- 既存試験が実入口から supplier の全 3 回の上限、各 1 MiB の WRITE 2 回、全バイト一致を検査するため、同じ検査を複製しない。修正後は単独 20/20 回成功。SMBWritePipelineTests (実残高 0 のままの `testZeroCreditWithNoCommittedWriteStillCallsSupplier` を含む 23 件)、同期 snapshot の用途検査と取消前の供給エラーの試験の計 25 件も成功。旧実装の失敗を負対照とする。
- 最終コミットで `make test`、`make lint` と clean な macOS の `make smoke` を確認。未変更 master にもある READ timer 試験の失敗とは分けて記録する。push 後に `bin/ci/verify-agent-push` で必須 CI と比較結果を確認するまでは未完了。

## merge と検証 (2026-12-17)

- PR #14 を master へ rebase merge した (commit「fix(transfer): WRITEのcredit補充後に古い残高で供給サイズを決めない (issue 276)」)。merge の前に opus の read-only の反証レビューを通し、止める指摘は無かった
- PR 7 本 (#9〜#15) を積んだ木で、`make lint` (strict) は違反 0、Linux の全 unit は 1,351 件・skip 34・失敗 0。master で落ちていた
  `SMBTransferM4Tests.testProductionReadDrainTimerUsesTheFixedDeadlineAfterALateFailure` と
  `SMBWritePipelineTests.testSupplierWaitsForCreditBeforeChoosingTheNextWriteSize` も、このとき通った (#12 と #14 で直った)
- merge した後の master (51bedac) で、macOS の `swift build` と Linux の E2E 2 プロファイル (smb302-encrypted-required: 117 件・skip 12、
  smb311-signing-required: 99 件・skip 33、どちらも失敗 0) が通った。この Mac では `make smoke` が動かないので、この 2 つで代えた
  (smoke の印は書かない)
- PR の CI のうち macOS の job の一部は runner が付かずに取り消された (issue 278)。`bin/ci/verify-agent-push` は 278 を積んだ後の最終の tip で回す
- レビューの P2 (残る窓・未修正): 直したのは、credit の付与が速い経路 (`SMB2CreditWindow.grantIfUncontended`) を通るときだけ。同じ session で別の操作が credit を
  待っている (読み込みを並べているなど) と、`grantSynchronously` が nil を返して `applyCreditGrants` は `await creditWindow.grant` で待つ。
  `commitResponseEffects` の中の `completeWriteTransferRequest` は slot をその前に外すので、その間に再開した `stepWriteTransfer` は、残高 0・committedSlotCount 0・
  revision も変わっていない状態を読み、1 credit (65,536 B) に縮める。データは壊れない。直すなら slot を外すときに revision を進める (または知らせる)
  か、外すのを付与の後に移す。この経路を通るテストは無い
- 2026-12-17: 上の P2 (付与を待つ経路の窓) は 279 に切り出した

## 完了 (2026-12-18)

- push した最終の先頭 75abe5b (master) の `bin/ci/verify-agent-push` が rc=0: Test run 50167964725・E2E run 50167964679・Performance run 50167964715 が success、
  性能の regression gate は PASS (監査のセッションが回した。run の結論は gh で確かめた)。この commit はこの issue の変更を含む
- 付与を待つ経路の窓 (P2) は 279 に切り出した
