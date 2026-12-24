# 313 (bug): credit の返金を待つ間に、WRITE の supplier が古い残高 0 を読んで 1 credit に縮める

起票日: 2026-12-19

## 概要

279 で付与について塞いだ窓が、返金 (`SMBClient.refundCredit` の `await creditWindow.refund`) には残っていた。
ほかの操作の返金が `creditWindow` の actor へ渡っている間に、slot の無い WRITE の supplier が残高 0 を読むと、
revision も進んでいないので 1 credit (65,536 B) に縮める。

## 詳細

- 279 の修正 (`creditGrantsInFlight`) は、付与が `await creditWindow.grant` の途中にある間だけを数えていた。返金は数えていなかった。
- 返金は charge が 1 以上なら必ず `await creditWindow.refund` で SMBClient の actor を手放す。付与と違って同期の速い経路が無い。
  そのため、送信のたびに起きる使わなかった charge の返金 (`claimOrReserveCredit` の `unusedCharge`) でも窓が開く。
- 窓が開く本番の経路 (反証レビューで挙がったもの。どれも `refundCredit` を通る):
  - `claimOrReserveCredit` の `unusedCharge`
    (2026-12-24 の訂正: 転送の要求では余りは出ない。`stepReadTransfer` と `stepWriteTransfer` が、取れた credit から要求の長さを決めるため。[0338](../0338-refactor-extract-send-queue.md) で、転送の要求はこの関数を通らなくなった)
  - `reserveVariableCredit` の世代切れ・tree の退役のときの返金
  - `enqueuePostAuthRequest`・`cancelPostAuthRequest`・`sendFramedPacket` の未送信分の返金
  - `admitReadTransferRequest` の返金
  - ほかの transfer の retirement の返金 (`runTransferRetirementRefundEffect`)
- 同じ transfer の自分の slot を retirement で返金する経路では、窓は開かない。返金の ack まで slot が `.retiringUnsent` のままで、
  `SMBTransferWindow.ownsCommittedTicket` が committed として数え続けるので、`committedSlotCount` は 0 にならない。
- 本番で supplier が返金より先に残高を読む順に、優先度の入れ替わりが要らない可能性がある (レビューの推論。未実測)。
  supplier が `await creditWindow.balance` を積んだ後に返金する側が `refund` を積むと、FIFO の actor では balance が先に 0 を読む。
  279 の本文は「優先度の入れ替わりが要る」と書いているが、同じ理由でこれも誤りの可能性がある。
- 影響は 279 と同じで、次の WRITE が 1 credit の大きさになり、供給と要求が 1 回増える。データは壊れない。

## 対応

- 279 の数を付与と返金の両方に使い、名前を `creditArrivalsInFlight` に変えた (テストが待つ関数も `waitForWriteSuppliersParkedForCreditArrivalsForTesting` に変えた)。
  増減は `SMBClient.awaitCreditArrival` の 1 か所で行い、`applyCreditGrants` と `refundCredit` の待つ経路がそこを通る。
- 待っている操作がいないときの返金は、付与の `grantIfUncontended` と同じく同期で当てる
  (`SMB2CreditWindow.refundIfUncontended` / `SMB2CreditWindowFastState.refundSynchronously`)。ふだんの返金では窓そのものが開かない。
  待っている操作がいるかの判定 (`isUncontended`) は付与と返金で共有する。待ちに並ぶ処理は `setWaitersPending(true)` → append →
  `resumeReadyWaiters` の順で残高を見直すので、同期の返金と交差しても取りこぼさない。
- 窓が開くのは、待っている操作がいて返金が actor を通るときだけになった。

## 進捗

- 2026-12-19: 起票 (279 の敵対的レビューで記録した P3 から。ユーザーの指示で issue にして直す)。
- 2026-12-19: commit `fix: 返金を待つ間も WRITE の supplier を待たせ、待ちの無い返金は同期で当てる (issue 313)` で直した。
  - テスト `SMBWritePipelineTests.testSupplierWaitsForARefundStillInFlightInsteadOfShrinkingToOneCredit`: ほかの操作の返金を
    `setCreditRefundBeforeApplyHookForTesting` で止め、最後の WRITE の応答を credit 0 で返す。supplier が待ちに入り、返金の後に 196,608 B を求めることを見る。
  - 変異で赤: `awaitCreditArrival` の増減を外す (このテストと 279 の 2 本)、`refundCredit` の後の `signalWriteTransfersForCreditAvailability` を外す (このテスト)。
    修正前の不具合は probe で確かめた (増減を外して待ちの確認を除くと、2 回目の大きさが 65,536)。
  - 同期の返金の経路を外す変異は緑のまま。actor への hop を省くだけで、待つかどうかの判断は変えないので、テストからは見えない。
  - 確認: 新しいテストを含む `SMBWritePipelineTests` が 3 回続けて緑。Linux の unit は 1416 本で失敗 0。Linux の E2E (302・311) は rc=0。macOS の swift build と make lint は rc=0。
- 2026-12-19 反証レビュー (opus の read-only、3 本):
  - 1 本目 (止まる・回帰): 壊せなかった。P3 として、返金には同期の速い経路が無く、送信のたびの返金でも数が増え、supplier が待つ回数が増えうる → 同期の経路を足して対応。
  - 2 本目 (素通り・本番で起きるか): 窓が開く本番の経路 (詳細の一覧) と、優先度の入れ替わりが要らないかもしれない点 (詳細) を反映した。
    P3: テストの緑だけでは修正前に縮めていたことを示さない → probe で確かめた (上)。
    P3: 1 回だけの待ちを slot が残る時点で使い切りうる → slot 0 のときに限る条件を一度入れたが、3 本目のレビューで効果が無いと分かり戻した (下)。
  - 3 本目 (同期の返金と、待つ条件を狭めた変更): 壊せなかった。待ちに並ぶ処理と同期の返金が交差しても取りこぼさないこと (`waitersPending`・`servicingWaiters`・`available` は同じ lock の中で読み書きされ、
    待ちの登録は append の後に `resumeReadyWaiters` で残高を読み直す) は反証できなかった。
    - P3 (対応): 待つ条件を slot 0 に狭めても挙動は変わらない。slot が空く `.finishDelivery` は `stepWriteTransfer` の入口 (`finishing` の `.retired`) でだけ走り、
      そのたびに新しい step で `waitedForCreditArrival` が false に戻る。同じ step の中で slot が 0 に減るのは stop だけで、stop の後は準備の段に来ない。効果の無い変更として戻した。
      再提起するなら、同じ step の中で stop 以外に slot が空く経路を示して。
    - P3 (記録): 待っている操作がいて返金が途中にある、という本番で残る組み合わせのテストは無い。今のテストは hook で actor の経路に入れている。
    - P3 (記録、以前から): nonisolated の `SMB2CreditWindow.reserveIfAvailable(charge:treeIdentity:requestIdentity:cancellationToken:)` は、claim が `.refundOnce` / `.rejected` のとき
      `fastState.refund` を直に呼び、`resumeReadyWaiters` を呼ばない。待ちがあると先頭の待ちが起きず、`servicingWaiters` が次の配りまで true のまま残る。
      条件は `isCancelled` の確認と tree の quarantine の cancel が競合したときだけ (推論。未再現)。今回の変更はこの旗が立っている間の返金を actor に回すので、悪化はしない。
  - 本文の主張はこの 3 本のレビューの結論で、issue 本文を対象にした反証レビューは別に回していない。
- 2026-12-19 検証の記録 (35fa0fd。e4bb55a は issues だけの差): `bin/ci/verify-agent-push e4bb55a` rc=0。
  Test https://github.com/jiikko/swift-smbee/actions/runs/50452345027 、E2E https://github.com/jiikko/swift-smbee/actions/runs/50452345055 、
  Performance https://github.com/jiikko/swift-smbee/actions/runs/50452345028 、Issues https://github.com/jiikko/swift-smbee/actions/runs/50452357426 。すべて success。
  Performance の regression gate は PASS (20 ペア、比べる相手は 1 つ前の master)。ただし次の値は 95% CI が 0 をまたがない:
  - `read_stream` throughput -2.71% (-3.77%〜-1.75%、Holm p=0.0002)、user CPU +3.37% (+2.34%〜+4.54%、p<0.0001)
  - `write_stream` throughput -2.04% (-2.93%〜-1.13%、p=0.0027)、system CPU +3.01% (+1.57%〜+4.44%、p=0.0051)。write の user CPU は +1.36% (p=0.32)
  - 対照: Sources が親と同じ 92a9a3d (CLAUDE.md だけの変更) の run https://github.com/jiikko/swift-smbee/actions/runs/50332340452 では、
    read / write の throughput と user CPU の差は ±1% 以内で、どれも CI が 0 をまたぐ。build の偏りだけでは説明しにくい。
    ただし runner が違う (read の throughput の中央値が 540 MiB/s と 836 MiB/s) ので、runner ごとの揺れの違いは除けていない。
  - 原因は切り分けていない。候補: 返金を同期で当てるようにして、actor を手放さずに続けて signal を出す (起こし直しの順が変わる)、
    返金も数えるので WRITE の supplier が待つ回数が増える。READ には supplier の待ちが無いので、read の悪化は前者の候補の方が説明しやすい (推論)。
- 2026-12-22 測り直し (手で起こした Performance、run https://github.com/jiikko/swift-smbee/actions/runs/50921455707 。今の master 0ca2194 (Sources は 35fa0fd) と
  修正の前の 375c202 を同じ runner で 20 ペア。`bin/ci/compare-resource-performance` で artifact から集計し直した値):
  - `read_stream` throughput +0.48% (-0.70%〜+1.63%、Holm p=1.0)、user CPU -0.84% (-2.06%〜+0.41%、p=1.0)
  - `write_stream` throughput -0.10% (-1.20%〜+1.02%、p=1.0)、system CPU +1.42% (-0.87%〜+3.78%、p=1.0)
  - push のときの run の悪化は再現しなかった。2 本で結論が割れたので、決着の決め方を先に書いてから 3 本目を回す:
    同じ組み合わせの run をもう 1 本回し、read / write の throughput と CPU の 95% CI が 0 をまたぐか改善側なら、push のときの悪化は
    runner の揺れとして閉じる。3 本目で悪化 (CI が 0 をまたがない) が再現したら、同期の返金の経路 (`SMBSession.refundCredit` の
    `refundIfUncontended` の if 節) を外した版と今の master の A/B に進む。
- 2026-12-22 3 本目 (run https://github.com/jiikko/swift-smbee/actions/runs/50926230293 。同じ組み合わせで 20 ペア):
  - `read_stream` throughput -1.76% (-3.26%〜-0.27%、Holm p=0.31)、user CPU +1.36% (-0.12%〜+2.84%、p=0.66)、system CPU +3.65% (-1.42%〜+8.95%)
  - `write_stream` throughput -1.66% (-3.95%〜+0.37%、p=0.96)、user CPU +1.56% (-0.51%〜+3.67%)、system CPU +1.62% (-1.64%〜+5.83%)
  - read の throughput の CI が 0 をまたがないので、上で決めた条件では閉じない (Holm で補正した p は 0.31 で有意ではない)。
    3 本の read の throughput は -2.71% / +0.48% / -1.76% で、write は -2.04% / -0.10% / -1.66%。小さい悪化がある可能性を除けない。
    次は同期の返金の経路を外した版と今の master の A/B (実験用の branch の承認待ち)。
- 2026-12-22 A/B (候補 1): 待ちの無い返金を同期で当てる if 節を `SMBSession.refundCredit` から外した版 (実験の commit 4ad990b。master には入れていない) を、
  一時の branch `perf/313-no-sync-refund` で今の master d64445b と 20 ペア比べた (run https://github.com/jiikko/swift-smbee/actions/runs/50934875458 。
  branch は E2E の pre-push gate を外して push した (ユーザー承認)。測った後に branch も worktree も消した):
  - `read_stream` throughput +0.13% (-1.21%〜+1.34%、p=1.0)、user CPU -0.19% (-1.46%〜+1.34%)
  - `write_stream` throughput +0.55% (-0.66%〜+1.67%、p=1.0)、system CPU -0.84% (-3.29%〜+1.67%)
  - 外しても差が出ないので、同期の返金の経路は悪化の原因ではない。
  - 候補 2 (返金も数えるので WRITE の supplier が待つ回数が増える) は、READ には supplier の待ちが無いので read の悪化を説明しない。
    候補 2 を外すのは修正そのものを戻すことになり、313 の不具合を戻す。
  - まとめ: 修正の前後の比較 3 本は read が -2.71% / +0.48% / -1.76%、write が -2.04% / -0.10% / -1.66% で、Holm で補正すると有意なのは 1 本目だけ。
    変えたコードの中に read を遅くする経路は見つからなかった。
- 2026-12-22 Fable の調査 (ユーザー指示。read-only):
  - 修正が 1 行も通らない CMAC のベンチマーク (`testSyntheticCMACScalingProfile`。`SMBSessionSigning.signatureForNormalizedPacket` を呼ぶだけ) が、
    修正の前後の比較では毎回約 -3% になる。8 MiB のペアの対数比の中央値: push の run -3.25% (正 0/20)、
    run 50921455707 -2.91% (正 0/20)、run 50926230293 -2.92% (正 1/20)。両方の腕に修正の入った A/B (run 50934875458) は -0.08%、
    Sources が同じ対照 (run 50332340452) は -0.12%。手元で 3 本を再計算して同じ値を得た。
  - 375c202 から 0ca2194 の Sources の差は `SMB2CreditWindow.swift` と `SMBClient.swift` だけで、`Package.resolved` は同じ。
    変えていない CMAC が遅くなるので、read / write の 1〜2% の差は、変えたロジックの実行ではなく、ビルドごとの配置 (コードかヒープ) の差で説明できる可能性が高い (推論)。
    read の経路で中断・actor の hop・起こし直しの回数を増やす変更は差分の中に見つからなかった。
  - 弱い点: write profile の `signing_only` (同じ関数) では差が出ないので、read の中の CMAC が遅い側に入るかは確かめていない。
  - 確かめる実験の候補: 375c202 の `SMBSession` に使わない optional の closure の stored property を 1 つ足しただけの版と 375c202 を比べる
    (cmac_scaling と read が下がれば、actor の大きさによる配置の差)。どの A/B でも cmac_scaling 8 MiB の差を先に読み、0 でない組は read / write の差をロジックの差として読まない。
  - ログと集計: Fable の置いたスクリプトと artifact は `tmp/313-perf-2026-12-22/fable/` (gitignore。消えても `gh run download` で取り直せる)。
- 2026-12-22 配置の A/B (Fable の提案 1): 375c202 の `SMBSession` に使わない optional の closure の stored property を 1 つ (35fa0fd で hook の field が入った位置に) 足した版 a0cffad を、
  一時の branch `perf/313-layout-probe` で 375c202 と 20 ペア比べた (run https://github.com/jiikko/swift-smbee/actions/runs/50942194545 。E2E の pre-push gate は外して push した (ユーザー承認)。測った後に branch と worktree を消した):
  - cmac_scaling 8 MiB -0.07% (正 8/20)、read throughput +0.05% (-0.46%〜+0.57%)、write throughput -0.22% (-0.85%〜+0.41%)。
  - ただしこの run の runner は CPU `0xd84` (read 約 830 MiB/s) で、CMAC の -3% が出た 3 本はどれも `0xd49` だった。CPU が違うので、配置の差の見立ては確かめても崩してもいない。
    runner の CPU は選べない (`ubuntu-24.04-arm` に当たったもの)。続けるなら、同じ組み合わせを `0xd49` に当たるまで回し、当たった run だけを読む。
- 2026-12-22 決着 (ユーザー指示で done へ): 修正のロジックの中に read / write を遅くする経路は見つからなかった。修正の通らない CMAC も修正の前後で同じだけ遅いので、
  ビルドの配置の差の可能性が高い (未確定)。修正は正しく、push の regression gate も PASS。配置の差かを確かめる続きは issue 314。
- 2026-12-22 → 314 で見直し: cmac_scaling の約 3% の差は計測に固有で、同じ関数の `signing_only` には出ず、read / write の差とも連動しない。
  上の「CMAC も同じだけ遅いので配置の差の可能性が高い」は根拠にならない。313 の field は関係しない。製品の経路に一貫した悪化は見えない (314 の決着)。
