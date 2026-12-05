# 184 test: executor の観測点 6 つ (記録 14 か所) をどのテストも読んでいない

起票日: 2026-12-05
関連: [121](121-refactor-smbsession-state-collaborators.md), [186](186-chore-dead-code-audit-low-findings-and-rejections.md)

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

- [ ] 14 か所を「executor の上が正しい / 外が正しい」に分ける
- [ ] 方針を決める
