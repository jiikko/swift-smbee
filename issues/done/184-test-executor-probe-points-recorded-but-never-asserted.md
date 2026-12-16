# 184 test: executor の観測点 6 つ (記録 14 か所) をどのテストも読んでいない

起票日: 2026-12-05
関連: [121](../pending/121-refactor-smbsession-state-collaborators.md), [186](../186-chore-dead-code-audit-low-findings-and-rejections.md)

## 概要

`SMBSessionExecutorProbePoint` (`Sources/SMBee/SMBSessionExecutor.swift`) は、Task がどの executor で走ったかをテストが確かめるための観測点。
次の 7 つ (記録のある 6 つと、宣言だけの 1 つ) は Tests のどこにも名前が出ない (`grep -rnw <名前> Tests` が 0 件。2026-12-05、b48b265)。

| 観測点 | Sources の記録 (`recordExecutionContextForTesting`) | Tests |
|---|---|---|
| `cancellationTask` | 8 | 0 |
| `creditFailureTask` | 2 | 0 |
| `sendOwnerTask` | 1 | 0 |
| `readCancellationTask` | 1 | 0 |
| `writeCancellationTask` | 1 | 0 |
| `wireDrainTimerWake` | 1 | 0 |
| `cleanupTreeDisconnectTask` | 0 (宣言だけ) | 0 |

`cleanupTreeDisconnectTask` は 29359db (2026-10-12) で唯一の記録の箇所が消えた (`git grep -c` で 29359db~1 は 1、29359db は 0)。その前から Tests は 0 件だった。
observer を使うテスト 15 か所はどれも点を名指しして読むので (`observations[point]`・`contains(.x)`)、名前を書かずに全件を読む検査は無い。
記録の関数は `#if DEBUG` の外では何もしないので、Release の性能には影響しない。

## 発火条件

- 取り消しの Task・credit の失敗の Task・wire の drain の timer・tree の後片付けの Task を、session の executor の外で走らせる変更
  (d085790 で直した Linux の性能の退行と同じ形) を入れても、どのテストも赤くならない
- 記録が置いてあるので「この点は検査されている」と読める。観測点を足した人の意図と検査の実際が食い違っている

## 対応方針 (先に点を分ける)

先に、14 か所の記録を 1 つずつ読み、「session の executor で走るのが正しい点」と「executor の外で同期に走るのが正しい点」(`onCancel` の中など) に分ける。
`cancellationTask` の 8 か所は重複を含む: `onCancel` の Task が記録した後に呼ぶ `scheduleCancel(identity:)` の頭でも同じ点を記録し、`scheduleCancel(messageId:)` は新しい Task の中でも記録する
(多くても 3 つの流れ)。分けた後で次のどれかを採る。

1. **observer が受け取った記録を点の名前で選ばず全件検査する** (「executor で走るはずの点」の集合を型か表で持ち、その全部が session の executor で走ったことを 1 本のテストで見る)。
   点を足したときに検査から漏れない。ただし記録の置き忘れは検出できない
2. `SMBSessionExecutorTests` に、6 つの点と tree の後片付けの Task の配置を見るテストを点ごとに足す
3. 検査しないと決めた点は、記録の箇所と case を消す (`cleanupTreeDisconnectTask` は、記録を戻すか case を消す)

## テスト

- 足した検査ごとに、その Task の `executorPreference` を外す変異で赤くなること
- 検査だけを足すなら production は変わらない。記録の箇所を消すなら `make test` と `make lint-analyze`

## 進捗

- [x] 14 か所を「executor の上が正しい / 外が正しい」に分ける (2026-12-11): 6 点とも executor の上が正しい (下の「結果」)
- [x] 方針を決める (2026-12-11): 案 1 (全件の検査) と案 3 (宣言だけの case を消す)

## 結果 (2026-12-11)

分類: 一時的に記録の関数から 6 点を出力させて Linux の全体 (1272 本) を回し、点を通るテストを数えた。6 点は全部の記録で session の executor の queue の上・task executor も一致
(cancellationTask 54・creditFailureTask 631・sendOwnerTask 469・readCancellationTask 17・writeCancellationTask 8・wireDrainTimerWake 12 回)。どれも「executor の上が正しい」で、外が正しい点は無かった。

変えたもの:
- `Tests/SMBeeTests/SMBSessionExecutorPlacement.swift`: 全部の点の置き場所 (session の executor の Task / actor の queue / 決めない) を `default` の無い switch で持つ。点を足すと compile が止める。
  `assertSessionExecutorPlacements` は observer が受け取った全件を表で検査し、テストが名指しした点が 1 回以上あることを要求する
- `SMBSessionExecutorObservationRecorder` が全件を持つ。呼び出し元の無くなった `observation(for:)` は消した
- 配置を確かめていたテスト (SMBSessionExecutorTests 3 本・SMBReadPipelineTests 4 本・SMBWritePipelineTests 2 本)、observer を新しく付けた `testCallerCancellationDrainsCommittedWritesWithoutNewCommitOrCancel`、 `SMBUnsentRequestActivationTests.runFinalAndOwnerBoundary` に配線した。
  `SMBUnsentRequestActivationTests` のほかの observer (同期のための待ち) には配線していない
- 宣言だけの `cleanupTreeDisconnectTask` を消した (案 3)
- 反証レビューの P2 を受けて、3 つの wire transaction の `onCancel` に写されていた取り消しの Task の起動を `SMBSession.startCallerCancellation` に寄せた。
  寄せる前は、negotiate と long-poll の経路を通るテストに observer が無く、その 4 つの Task の `executorPreference` を外しても赤くならなかった

変異 (Linux。どれも狙った点の検査で赤、戻して緑): 6 点それぞれの Task の `executorPreference` を外す (取り消しは寄せた関数の 2 つの Task) / wireDrainTimerWake の記録を消す (名指しした点が無いことで赤)。
緑を 3 回続けて確認。Linux の全体 1272 本 0 failures、E2E smb302・smb311 は 27 本で失敗 0、`make lint` 0 件、macOS の `swift build` rc=0。

検査が届かない範囲:
- `creditFailureTask` の `SMBSession.deinit` の Task は、session が解放された後にしか走らず、どのテストの検査の時点にも無い
- `scheduleCancel(messageId:)` の中の Task は、取り消しの経路から呼ばれる場合だけ検査される
- `executorIdentity` の比較は記録が必ずその executor を通るので常に成り立つ。効いているのは queue と task executor の 2 つ

