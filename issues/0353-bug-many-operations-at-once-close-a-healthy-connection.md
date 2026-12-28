# 0353 (bug): 1 つの session で 65 件以上の操作か取り消しが重なると、正常な接続を閉じる

起票日: 2026-12-28
関連: [067](067-perf-partial-read-api-for-thumbnails.md) (D の「同時に開く handle の上限」を見直していて見つけた)・[069](done/069-bug-cleanup-failure-kills-shared-session.md)・[106](done/106-feat-unsent-request-retirement-primitive.md)・[010](done/010-bug-linux-unit-suite-hang-multiflight-demux.md) (上限を入れた作業)

## 概要

1 つの `SMBClientSession` で多数の操作を同時に動かすと、サーバに異常が無くても session が自分で接続を閉じ、残りの操作が `connectionClosed` で失敗する。
起きる場面は 2 つある。

- 65 件以上の操作の CLOSE が、返事を同時に待っているとき (warning は `cleanup_ledger_limit`)
- 返事を待っている要求を 65 件以上、同時に取り消したとき (warning は `session_closed_on_fault`、`cause=cancel_tombstone_limit`)。取り消していない操作と、その後の操作も失敗する

利用側が並列度を 64 以下に抑えていれば起きない。obaket の画像のサムネイルは 4 並列という記録なので、今の利用側では踏んでいない。

## 再現 (2026-12-28、container の Samba 4.19.5、SMB 3.1.1 署名必須、RTT を 20 ms 足した)

小さいファイルの `readPrefix(path:maxLength: 65_536)` を、1 つの session で N 本同時に始める。

| N | 直す前に失敗した数 | 直した後に失敗した数 |
|---|---|---|
| 64 | 0 | - |
| 65 | 0 (警告は出て、接続は閉じる) | 0 |
| 100 | 34 | 0 |
| 200 | 135 | 0 |
| 1,000 | - | 0 (0.62 秒) |

RTT を足さなくても、同じ数だけ失敗した。

取り消しは、100 本を始めて 71 件が返事を待っている所で全部を取り消すと、35 本が `connectionClosed` になり、同じ session の次の `readPrefix` も失敗した。
直した後は、73 件が返事を待っている所で 100 本を取り消しても、全部が `CancellationError` で返り、次の `readPrefix` は成功した。

## 原因

どちらの上限も「サーバが返事をしない要求が溜まり続ける」のを止めるために入れたが、期限の残っている正常な要求まで数えていた。

- 後始末: `SMBResourceRetirementLedger.cleanupAttemptCount` が、送ったばかりの CLOSE (`.sending`) も数える。操作は必ず CLOSE で終わるので、この数は同時に動く操作の数になる
- 取り消した要求: `SMBSession.maxCancellationTombstones` (64)。取り消した要求は、最終応答が来るまでの約 1 往復のあいだ必ず残る

上限を入れたときは、これが唯一の歯止めだった。

- 010 の時点では、取り消した要求に期限が無く、最終応答が来なければ無期限に残った
- 069 の M1 の時点では、`requestTimeout` が nil の session の CLOSE に期限が無く、「件数の上限だけになる」と書いてある

その後の 106 で、取り消した要求の全部に `wireDrainGrace` (60 秒)、後始末の全部に soft (5 秒) と hard (最大 60 秒) の期限が付いた。期限を過ぎれば session が閉じるので、件数で止める理由は無くなっていた。
「送信中を含めて数える」「取り消した要求の上限を 64 に戻す (106 の DL1)」と決めた記録に、並列の利用への影響は書かれていない。

## 直し方

- 後始末の上限 (64) は、呼び出し元に失敗を返した後始末だけを数える (`SMBResourceRetirementLedger.failedCleanupCount`)。soft の期限までに返事の来なかったもの・送れなかったもの・サーバに断られたもの
- 取り消した要求の件数の上限は外す。1 件ごとの期限が残る

### 外した上限が防いでいたもの

| 防いでいたもの | 今は何が防ぐか |
|---|---|
| 返事の来ない取り消した要求が溜まり続ける | 1 件ごとの `wireDrainGrace`。最初の 1 件が 60 秒を過ぎた時点で session が閉じる。期限の処理を外すと `SMBUnsentRequestActivationTests` の 6 本が落ちる |
| 記録がメモリを使い続ける | 送った要求は credit を 1 つ以上持ち、返事が来るまで戻らない。残る記録は、サーバが渡した credit の数を超えない |
| 失敗した CLOSE の FileId が session の終わりまで残る | 今までどおり 64 件の上限 (この部分は変えていない) |

### 採らなかった案

- 上限の数字を上げる: 並列度が上がれば同じことが起きる
- 上限に達したら、次の操作を待たせる (067 の D の形): `copy` は handle を 2 つ持ち、callback の中から別の操作を始められ、watch は handle を開いたまま長く待つ。上限の数だけこれらが並ぶと、互いに空きを待って進まなくなる。上限を正しく数えれば待たせる必要が無い

## テスト

- `SMBClientCloseReconnectRaceTests.testMoreThan64OperationsAtOnceKeepAHealthyConnection`: 80 件の `stat` の CLOSE が同時に返事を待つ
- `SMBSessionReaderLifecycleTests.testMoreThan64RequestsCancelledAtOnceKeepAHealthyConnection`: 返事を待つ 80 件を取り消し、同じ接続で次の要求が通る
- `SMBClientCloseReconnectRaceTests.testFailedFileAndTreeCleanupsShareTheLimitOf64`: 失敗した後始末が 63 件なら次を送り、64 件なら次で接続を閉じる
- `SMBResourceRetirementLedgerTests.testOnlyACleanupThatFailedItsCallerCounts`

消したテスト: `testCleanupLedgerLimitCountsSendingAttemptsAndClosesAt65`・`testCancellationEnforcesTombstoneLimit`・`testOrdinaryCancellationTombstonesCloseOnTheSixtyFifth`。3 本とも、直す前の数え方を固定していた。

わざと壊して、対象のテストが落ちることを見た: 送ったばかりの CLOSE も数える / 上限の比較を 1 件ゆるめる / 上限を 63 にする / Tree の後始末を数えない / 取り消した要求の上限を戻す。

## 進捗

- [x] 再現・修正・unit のテスト
- [x] 実サーバ (container の Samba) で直ったことの確認
- [ ] E2E・CI
