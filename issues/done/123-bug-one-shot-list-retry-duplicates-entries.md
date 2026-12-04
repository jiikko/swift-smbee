# 123 bug: one-shot の LIST が接続断の再試行で同じ entry を 2 回渡す

起票日: 2026-12-04
関連: [124-bug-one-shot-api-has-no-request-timeout.md](../124-bug-one-shot-api-has-no-request-timeout.md), [125-refactor-operation-bodies-copied-across-three-entry-layers.md](../125-refactor-operation-bodies-copied-across-three-entry-layers.md)

## 概要

one-shot の `SMBClient.withDirectoryStream(credential:)` は、`onEntry` を何件か呼んだ後に接続が切れると、新しい接続で列挙を最初からやり直す。
やり直しが成功すると、利用者の `onEntry` には同じ entry が 2 回渡り、呼び出しは正常に返る。
`SMBClient.list`・facade の `SMBee.withDirectoryStream` / `SMBee.list`・`smbcli ls` も同じ経路を通る。collector を再試行の外で作るので、戻り値・出力にも重複が入る。
`SMBClient.downloadDirectoryRecursive` は one-shot の `list` を使うので、重複した entry は同じファイルの 2 回目の download になる (`overwrite: false` なら「既にある」で失敗する)。
`smbcli mget -r` は `SMBClient.connect` の session を使うので、影響を受けない。

2026-12-04 の design 監査 (forge Minimum+) の発見。実行での再現はまだしていない (コードを読んだ結論)。修正の最初の一歩は、下の回帰テストで赤を見ること。

## 詳細

- `Sources/SMBee/SMBClientAPI.swift` の `SMBClient.withSession` は、`idempotent: true` のとき、`operation` が投げた error が `isSMBConnectionLoss`
  (`SMBTransportError` の `connectionClosed` / `socketFailure` / `timedOut`) なら、新しい transport と session で `operation` の全体を 1 回だけやり直す
- `withDirectoryStream(credential:)` は `idempotent: true, operationName: "LIST"` で `withSession` を呼び、本体は `session.create` → `session.queryDirectory(onEntry:)` → `bestEffortClose`
- `queryDirectory` は QUERY_DIRECTORY の応答を受けるたびに `onEntry` を呼ぶ。やり直しの 2 回目は最初の entry から渡し直す
- READ の one-shot (`withReadStreamCore`) には断りがある: chunk を 1 つでも渡した後 (`progress.startedYielding`) の接続断は `SMBError.connectionLost(operation: "READ")` に変える。
  `SMBError` は `isSMBConnectionLoss` が偽なので、`withSession` は再試行しない。LIST にはこの断りが無い
- 「利用者に何かを渡したら再試行しない」という規則を `withSession` が持たず、本体ごとに error の型を変えて守っているので、本体を足すたびに付け忘れが起きる

### 発火条件

1 ページ以上の entry を `onEntry` に渡した後、列挙が終わる前に、RST・socket の失敗・(`timeout:` を渡したときの) 受信の時間切れが起きる。
2 回目の接続が成功すると、重複したまま正常に返る (silent)。大きいディレクトリ (複数ページ) と不安定な回線で起きる。

### idempotent: true の呼び出し元 (2026-12-04 に `grep -n 'idempotent: true' Sources/SMBee/SMBClientAPI.swift` で数えた 8 か所)

| operationName | 利用者の callback | 渡した後の再試行 |
|---|---|---|
| ECHO | なし | 対象外 |
| LIST (`withDirectoryStream`) | `onEntry` | **断りなし (この issue)** |
| STAT / READLINK / QUERY_SECURITY / QUERY_INFO | なし | 対象外 |
| READ (`read` の全体読み。`withSession` を直接呼ぶ側) | `onProgress` | **再試行する。これは決めた挙動**: `SMBStaticReadProgressRetryTests.testStaticReadRetryResetsProgressAndDrainsNotificationsBeforeReturn` が、`onProgress` の後の接続断で再接続し (transport を 2 回作る)、progress をやり直すことを固定している |
| READ (`withReadStreamCore`) | `onChunk` / `onProgress` | `startedYielding` で断る (`onChunk` だけを数える) |

## 対応方針

1. 回帰テストを先に書いて赤を見る。fake の transport で 1 ページ目を返した後に `connectionClosed` を投げる。assert は 3 つ:
   (a) transport を作った回数が 1 (再接続しない) (b) 投げられるのが `SMBError.connectionLost(operation: "LIST")` (c) `onEntry` に渡った entry に重複が無い。
   (a)(b) が無いと、「再試行はするが collector を接続ごとに作り直す」形の誤った修正 (`list` の戻り値は正しいが `onEntry` には重複が残る) が緑で通る
2. 「利用者の callback を呼んだら再試行しない」の判定を `withSession` に寄せる。callback を包んで最初の呼び出しで印を立て、印が立っていたら `SMBError.connectionLost(operation:)` を投げる。
   READ の `startedYielding` による変換も同じ口へ移す。「渡した」に数えるのは、データを渡す callback (`onEntry`・`onChunk`) だけにする。`onProgress` は数えない (数えると上の表の `SMBStaticReadProgressRetryTests` が赤になる)
3. 利用者の callback 自身が `SMBTransportError.connectionClosed` などを投げると、今は接続断と読んで再試行する (`isSMBConnectionLoss` は error の型だけを見る。`invokeAsyncUserCallback` は error を包み直さない。反証レビューがコードで確かめた)。
   2 の印で同時に止まる (callback を呼んだ後なので再試行しない) ことをテストで確かめる
4. `idempotent: true` の操作の一覧を回す表のテストを足す: 1 回の接続断 → 再試行で成功 / 2 回の接続断 → `connectionLost(operation:)` / callback の後の接続断 → 再試行しない。操作を足すときの付け忘れを止める
5. 実装をわざと壊して、テストが落ちることを 2 通りで確かめる: `withSession` の判定を外したとき / READ の変換を消したとき
6. `Sources/SMBee` を変えるので、`make test` → commit → smoke E2E → push → `bin/ci/verify-agent-push`

124 (one-shot の requestTimeout) より先に直す。124 で 60 秒の上限を当てると `timedOut` が増え、再試行の回数が増えて、この重複の発火も増える。
本体の集約 (125) とは別の commit にする。

## 関連ファイル

- `Sources/SMBee/SMBClientAPI.swift`: `SMBClient.withSession` / `withDirectoryStream(credential:)` / `list` / `withReadStreamCore` / `Error.isSMBConnectionLoss`
- `Sources/smbcli/SMBCLI.swift`: `List` (collector を `withDirectoryStream` の外で作る)
- `Tests/SMBeeTests/`: READ の `connectionLost("READ")` のテスト群 (同じ口へ移した後も緑か確かめる)

## 反証レビュー (2026-12-04、opus の read-only サブエージェント 1 体)

崩せなかった主張: `queryDirectory` は 1 ページを受けるたびに `onEntry` を呼ぶ / `withSession` は接続断で `operation` の全体を 1 回やり直す / `list` と `smbcli ls` は collector を再試行の外で作る / `idempotent: true` は 8 か所 / LIST の再試行を固定・否定するテストは無い。
直した記述: READ の全体読みの行 (既にテストが挙動を固定していた)・影響範囲 (facade と `downloadDirectoryRecursive`)・callback が投げる error の扱い (未確認 → 確認済み)。

## 進捗

- [x] 回帰テストで赤を確認 (2026-12-04)
- [x] 修正 (2026-12-04)
- [x] 表のテスト → 型で置き換えた (下の「実施」)
- [x] verify-agent-push (2026-12-05。2 回目、tip fa2d421: Test・E2E・Performance・Issues が成功。smoke E2E・swiftlint-analyze・macOS の unit はこの run で確かめた)
  - 1 回目 (tip 4476ce7 の run): E2E・Performance・Issues は成功。Test は swiftlint-analyze が 1 件で失敗 (`SMBOneShotListRetryTests.swift` の未使用の `import Foundation`。この Mac では `make lint-analyze` を回せず、手元で見つけられなかった)。import を消して push し直す

## 実施 (2026-12-04)

commit: `fix: one-shot の LIST が、entry を渡した後の接続断で列挙をやり直すのをやめる (issue 123)`

- `withSession` の `idempotent: Bool` を `retry: SMBOneShotRetry` に置き換えた。`.never` / `.onConnectionLoss` / `.onConnectionLossBeforeDelivery(hasDelivered:)` の 3 つから選ぶ。
  接続断のとき、`hasDelivered` が真なら再試行せず `SMBError.connectionLost(operation:)` を投げる
- LIST は `onEntry` を呼ぶ直前に印を立てる。READ の stream は既存の `progress.startedYielding` を渡す形にして、`withReadStreamCore` の中の変換を消した (判定は `withSession` の 1 か所)
- READ の全体読みは `.onConnectionLoss` のまま (データは戻り値でしか渡らない。`SMBStaticReadProgressRetryTests` の既存のテストが固定している挙動)
- 対応方針 4 の「`idempotent: true` の操作を回す表のテスト」は書いていない。代わりに、操作を足すときに 3 つの方針から選ばないと build が通らない形にした。
  方針の選び間違い (callback を持つ操作に `.onConnectionLoss` を選ぶ) は型では止まらない。止めるのは操作ごとのテスト (LIST と READ の stream に置いた)
- 全件を返す `list` は `withDirectoryStream` を通さず、`.onConnectionLoss` で `withSession` を直接呼ぶ。collector は試行ごとに作るので、1 ページ目の後に接続が切れても、やり直した結果に重複は入らない。
  最初の実装は `list` も `withDirectoryStream` を通していて、1 ページ目の後の接続断で `connectionLost("LIST")` になっていた (修正前は重複つきで成功していた経路が失敗に変わる)。commit の前の敵対的レビュー (opus) の指摘で直した。
  `listFollowingDFS`・facade の `SMBee.list`・`downloadDirectoryRecursive` はこの `list` を通る。列挙の本体 (CREATE → QUERY_DIRECTORY → CLOSE) は `enumerateDirectory` の 1 か所
- `smbcli ls` は `withDirectoryStream` を使い続けるので、entry を出力した後の接続断は `connectionLost("LIST")` で終わる (出力済みの行は取り消せない)
- 利用者の `onEntry` が `SMBTransportError.connectionClosed` を投げた場合も、再試行せず `connectionLost("LIST")` になる (READ の `onChunk` と同じ扱い)

### 回帰テスト

- `SMBOneShotListRetryTests` (新規 5 本): entry を渡した後の接続断で再接続しない / 渡す前の接続断は 1 回だけ再接続する / 全件を返す `list` は 1 ページ目の後の接続断でやり直し、重複が無い / 2 回切れたら `connectionLost("LIST")` / `onEntry` が transport の error を投げても再接続しない
- `SMBStaticReadProgressRetryTests.testStaticReadStreamDoesNotReconnectAfterChunkWasDelivered` (新規): one-shot の READ の stream で、chunk を渡した後の接続断は再接続しない。
  これを足す前は、`withSession` の判定を外しても READ の側のテストは 1 本も落ちなかった (one-shot の READ の「渡した後は再試行しない」を固定するテストが無かった)

### 確かめたこと (Linux container、swift:6.2。この Mac は Xcode が無く、host では XCTest を解決できない)

| 条件 | 結果 |
|---|---|
| 修正前の `SMBClientAPI.swift` + 新しいテスト | 赤。`onEntry` に `["a.txt", "a.txt", "b.txt"]` が渡り、error なしで返る (重複の再現)。transport を 2 回作る |
| 修正後、追加の 7 本 | 緑 |
| `withSession` が `hasDeliveredData` を見ない | 赤 (LIST の 2 本と READ の stream の 1 本) |
| LIST が印を立てない | 赤 (LIST の 2 本) |
| READ の stream が `.onConnectionLoss` を選ぶ | 赤 (READ の stream の 1 本) |
| 全件を返す `list` が collector を再試行の外で作る | 赤 (`list` の 1 本。戻り値が `["a.txt", "a.txt", "b.txt"]`) |
| 全体 (`swift test --skip SMBeeE2ETests`) | 945 本、skip 27、失敗 0 |

確かめていないこと: container Samba の smoke E2E (`bin/e2e/container-samba.sh` は host の `swift test` を使うので、この Mac では回せない。push の後の CI の E2E で見る)、`make lint-analyze` (同じ理由。CI の swiftlint-analyze で見る)、macOS での unit。
実サーバで「1 ページ目の後に接続を切る」再現はしていない (fake の transport だけ)。

### 敵対的レビュー (commit の前、opus の read-only サブエージェント 1 体)

- 採った指摘: 全件を返す `list` が再試行しなくなる (上のとおり直した)
- 壊せなかった観点: `withSession` を通らない one-shot の経路 (credentialProvider の overload・facade・`listFollowingDFS` / `readFollowingDFS` はどれも `withSession` を通る)、印を立てる時点 (LIST も READ も callback の前)、READ の stream の 3 つの入力 (渡した後の接続断でない error・渡す前の接続断が 2 回・`onChunk` が transport の error を投げる) の旧実装との一致、後片付けの順、fake の transport と `SMBSession.queryDirectory` の食い違い
- `idempotent:` の置き換えは 20 か所 (旧ファイルで true 8・false 12)。operationName で 1 つずつ照合して、入れ替わりは無かった
- 変わったこと (挙動には出ない): READ の stream の接続断で `closeTransportAndWait(diagnosticError:)` に渡る値が、変換後の `SMBError.connectionLost` から元の `SMBTransportError` になった
