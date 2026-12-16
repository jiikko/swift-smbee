# 143 test: credit 数を payload の上限に変える規則が本番に複数あり、テストだけが呼ぶ写し (creditWindowChunkSize) を SMBCreditWindowTests が検査している

起票日: 2026-12-05
関連: [121](../pending/121-refactor-smbsession-state-collaborators.md), [135](135-cleanup-unsent-request-record-actor-used-only-by-tests.md), [146](../146-chore-duplication-audit-low-findings-and-rejections.md)

## 概要

`SMBTransferLimits.creditWindowChunkSize` (`SMBLocalTransferHelpers.swift`) を呼ぶのは `Tests/SMBeeTests/SMBCreditWindowTests.swift` の 5 か所だけで、`Sources` には定義しか無い (main が `grep -rn creditWindowChunkSize Sources Tests` で確かめた)。
本番が credit 数から payload の上限を求める式は `SMBClient.swift` の 4 か所に別々にある (反証レビューが所在を確かめた): `SMBPreReservedCredit.payloadLimit`・`creditCappedLength`・write の準備の `UInt64(balance) * UInt64(SMB2Credit.unitSize)`・`Int(clamping: UInt64(reserved.charge) * UInt64(SMB2Credit.unitSize))`。
`SMBCreditWindowTests` の 5 か所は本番が呼ばない写しを検査している (135 と同じ形)。
本番の経路は `SMBTransferM4Tests` が別に検査している (`testReadCreditChargeUsesTheSMB2RoundingRuleAtANonIntegralBoundary` など。`header.creditCharge` と READ の長さを、テストの側で独立に計算した値と照合する)。4 か所のどこまでを捕まえるかは未確認。

2026-12-05 の duplication 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合) の発見。実行での再現はしていない (コードを読んで導いた)。

## 発火条件

本番の 4 か所のどれかで、credit 1 つあたりの byte 数 (65536) や切り上げの規則を変える。`SMBCreditWindowTests` の 5 か所は緑のまま通る。`SMBTransferM4Tests` が落ちるかは、4 か所を 1 つずつ壊して確かめる (対応方針 1 の前に行う)。

## 対応方針

1. `SMB2Credit` に `payloadCapacity(credits:)` を置き、本番の 4 か所がこれを呼んでから、それぞれの上限で切る。credit が 0 のときの扱いは呼び出し側に残す (`max(1, …)` と write の分岐は意味が違う。監査の指摘)
2. `creditWindowChunkSize` を消し、`SMBCreditWindowTests` を `payloadCapacity` と本番の経路を見る形に書き換える。消す前に、本番の式を壊して残るテストが落ちることを確かめる (落ちなければ、テストを先に向け直す)
3. write の hot path なので、Performance の gate を見る
4. 121 の候補 3・4 と範囲が重なる。121 の commit とは分ける

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

直した記述: 「本番の式が退行しても落ちない」は言い過ぎだった (`SMBTransferM4Tests` が本番の経路を検査している)。崩せなかった主張: `creditWindowChunkSize` の参照が Tests の 5 か所だけであること、本番の式が 4 か所にあること。

## 進捗

- [x] 本番の 4 か所を 1 つずつ壊して、落ちるテストを見た (下の結果。`SMBTransferM4Tests` ではなく別の suite が捕まえた)
- [x] 寄せる: `SMB2Credit.payloadCapacity(credits:)` を置き、4 か所がこれを呼ぶ。credit が 0 のときの扱い (`max(1, …)`・write の分岐) は呼び出し側に残した
- [x] テストを向け直す: `creditWindowChunkSize` と、それを検査していた 5 つの assert を消し、`payloadCapacity` を直接見るテスト (`testPayloadCapacityIsOneCreditUnitPerCreditWithoutOverflow`) を置いた

## 結果 (2026-12-11)

変異 (4 か所を 1 つずつ、credit の数を 2 倍にする形で壊し、Linux の全体を回した。壊す前は 1231 本・0 failures):

| 箇所 | 落ちたテスト |
|---|---|
| `SMBPreReservedCredit.payloadLimit` | 24 本 (`SMBClientSessionTests.testClientSessionPrefixStreamAcceptsExactlyThePrefixLimit` ほか) |
| `creditCappedLength` (QUERY_DIRECTORY の出力の上限) | `SMBClientSessionTests.testClientSessionReusesConnectedTreeForMultipleOperations` が hang し、watchdog (120 秒) で止まった |
| write の準備の `balance` の上限 | 3 本 (`SMBClientSessionTests.testClientSessionAsyncSupplierUploadUsesCreditAwareSizesAndWritesSupplierBytes`・`SMBWritePipelineTests.testCreditGrantBetweenBalanceReadAndRevisionSnapshotDoesNotLoseWakeup` ほか) |
| write の準備の `reserved.charge` の上限 | 5 本 (`SMBSessionReadWriteDemuxTests.testSessionWriteWithOneCreditSplitsMultiCreditPayload`・`SMBWritePipelineTests.testSingleCreditWritesKeepSerialLengthsAndMessageIds` ほか) |

- 足したテストは、`payloadCapacity` を `max(1, credits)` にする変異で落ちた (0 credit が 65536 になる)
- 消した 5 つの assert (`creditWindowChunkSize` の 2・1・0 credit と、1・16 credit) が守っていたのは本番が呼ばない写しで、本番の 4 か所は上のとおり別のテストが捕まえる。失ったカバレッジは無い
- macOS の build・`make lint`・Linux の全体 (1231 本・0 failures) が通った。式は同じ値を返すので smoke は回していない。write の hot path なので、Performance の gate は push の後の CI で見る
