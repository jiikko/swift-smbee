# 126 perf: ライブラリの再帰 upload / download がファイルごとに接続し直す

起票日: 2026-12-04
関連: [done/016-perf-batch-recursive-cli-reuses-session.md](done/016-perf-batch-recursive-cli-reuses-session.md), [125-refactor-operation-bodies-copied-across-three-entry-layers.md](125-refactor-operation-bodies-copied-across-three-entry-layers.md)

## 概要

`SMBClient.uploadDirectoryRecursive` / `downloadDirectoryRecursive` は one-shot の API の上に組まれていて、1 ファイルの転送・ディレクトリごとの作成と列挙のたびに
`withSession` を通る (TCP の接続 → NEGOTIATE → SESSION_SETUP → TREE_CONNECT → 切断)。`SMBClientSession` には再帰の upload / download が無い。

2026-12-04 の design 監査 (forge Minimum+) の発見。**所要は未実測** (下の「実測」)。

## 詳細

- `copyDirectory` と再帰の delete は `SMBSession+Operations.swift` の中で 1 つの session を使う。再帰の実装が 2 つの層に分かれている
- `SMBClientSession`・`SMBClientTreeSession`・`SMBSession+Operations.swift` に `uploadDirectory` / `downloadDirectory` は無い (監査のエージェントの grep で 0 件)
- one-shot は `securityPolicy` を取らない (done/118 で決めた)。暗号化を必須にしたい consumer は session を使うことになるが、session には再帰の転送が無いので、再帰の転送を使えない
- `smbcli get -r` / `put -r` は `SMBee.downloadDirectory` / `uploadDirectory` を呼ぶので、同じ経路を通る
- done/016 の修正方針 4 (再帰の転送の API も内部で 1 つの session を使い回す) は対応されないまま done に置かれ、本文の状態は open のまま

### 発火条件

小さなファイルが多いディレクトリを `get -r` / `put -r`・`SMBee.uploadDirectory` で転送する (認証の往復がファイル数に比例する)。もう 1 つは、暗号化を必須にしたい consumer が再帰の転送を要るとき。

## 実測

2026-12-11。Apple container の Samba (`smb302-encrypted-required`) に、Linux container (`bin/ci/swift-image`、8 CPU・8 GB) の `smbcli` から、1 KiB のファイル 1000 個 (10 ディレクトリ × 100) を
`put -r` / `get -r`。前 = ca521a9 の release ビルド、後 = この変更の release ビルド。1 周の中で前と後を続けて測り、3 周 (秒):

| | 前 1 / 2 / 3 | 後 1 / 2 / 3 | 中央値 前 → 後 |
|---|---|---|---|
| `put -r` | 19.3 / 22.8 / 20.9 | 8.6 / 9.0 / 9.6 | 20.9 → 9.0 (2.3 倍) |
| `get -r` | 17.4 / 19.6 / 19.7 | 3.8 / 2.4 / 4.7 | 19.6 → 3.8 (5.2 倍) |

同じバイナリ (前) どうしを同じ手順で 3 周交互に測った揺れは put 24.4〜27.5、get 16.3〜22.8 で、差はそれより桁で大きい。3 周なので信頼区間は出していない。
手順は使い捨ての tmp/issue126-20261211/bench.sh (Samba を起こし、上の木を作って前後を交互に走らせる)。CI の Performance はこの経路 (再帰) を測らない。

## 対応方針

1. 先に決める: 1 つの session にまとめると、接続が切れたときの扱いが変わる。今は非冪等の操作も one-shot ごとの接続なので、失敗は 1 ファイルに閉じる。
   `continueOnError` で接続が切れた後に、残りのファイルをどうするか (再接続して続ける / そこで止める) を決める。016 の本文の注意点と同じ論点
2. 再帰の本体を `SMBSession+Operations.swift` (`copyDirectory` と同じ層) へ移し、`treeId` を受け取る形にする。`SMBClientSession` に `uploadDirectory` / `downloadDirectory` を足す (公開 API の追加)
3. one-shot は 1 回の `withSession` の中でそれを呼ぶ形にする
4. `perFileTimeout` の意味を保つ
5. 変更の前後を実測して、この issue に書く

## 関連ファイル

- `Sources/SMBee/SMBClientAPI.swift`: `uploadDirectoryRecursive` / `downloadDirectoryRecursive`
- `Sources/SMBee/SMBSession+Operations.swift`、`SMBClientSession.swift`、`SMBee.swift`
- `Tests/SMBeeTests/` の directory transfer のテスト

## 進捗

- [x] 接続が切れた後の方針を決める (2026-12-11、ユーザーの指示「codex に相談して推奨で進めて」): **1 つの session にまとめたら、接続・session・share が次のファイルを扱えない失敗で全体を止める** (`SMBRecursiveFailureCollector.endsTheOperation` の `.sharedSession` と同じ規則)。codex (gpt-6-luna) の推奨と根拠:
  - `.sharedSession` は `copyDirectory` と再帰削除が既に使う規則で、揃う
  - 再接続して続けるには、session だけでなく share / tree の状態も戻す必要がある。切れたときに失敗中のファイルの操作がサーバでどこまで済んだかも分からない
  - 失うもの: 今の one-shot はファイルごとに接続し直すので、1 本の接続が切れても次のファイルを試せる。止めると、その続きが失われる
  - 採らなかった案: 1 回だけ再接続して続ける (私の最初の案。上の 2 点の複雑さと、再接続が失敗するまで止まらない形になる)
  - 190 で継続 (2026-12-11): `continueOnError` の one-shot の download / upload は、1 つのファイルの接続の断・接続の失敗・share の断を今どおりそのファイルの記録にする
    (`SMBRecursiveFailureCollector.endsTheOperation` の `.perItem`。投げ直すのは取り消しだけ)。この判断で「止める」にするなら、`.perItem` の分岐を変える
    → この issue で `.perItem` ごと消した (下)
- [x] 変更の前の実測 / 実装と変更の後の実測 (上の「実測」)
- [x] one-shot の `downloadDirectory` / `uploadDirectory` を 1 回の `withSession` (`retry: .never`、operation 名 `DOWNLOAD_DIRECTORY` / `UPLOAD_DIRECTORY`) の中で `SMBClientSession` を使って再帰する形にした (対応方針 3)。
  `SMBRecursiveFailureCollector.ItemConnection` (`.perItem` / `.sharedSession`) を消し、全部の再帰の操作が `.sharedSession` の規則で止める
  - 変わる挙動 (docs/api-stability.md の Breaking changes に行を足した): 接続が切れたら `continueOnError` でも止まる (`smbcli` は exit 5) / 接続中の切断を再試行しない / upload の `dryRun` (resume なし) も 1 回接続する /
    download の一時ファイルが session の `.smbee-<UUID>.part` になる / 後始末の warning が session の診断 ID を含む
  - テスト: ファイルごとの台本だった 18 本を 1 つの session の台本 (`oneSessionScript`) に書き直し、`makeCount == 1` を見る。`testDownloadDirectoryStopsWhenTheSessionLosesItsConnection` を足した
    (分類を `.cancellation` だけで止める形に戻す変異で赤)
- [x] `perFileTimeout` の意味を保つ (対応方針 4): 反証レビュー (opus) の P1。item の期限を `operationContext` に入れていたので、期限で取り消した request の drain の期限が過去になり、共有の session がすぐ閉じて run 全体が止まっていた
  (copyDirectory は前からこの形。テストは偽の sleeper で item の期限を 30 秒先に置いていたので見えなかった)。`SMBOperationDeadline.runRecursiveItem` を、期限を context に入れず item の task を取り消すだけにした。
  `testCopyDirectoryRecordsAFileThatRanOutOfThePerFileTimeoutAndGoesOn` を perFileTimeout 1 ms にし、`testTheItemDeadlineIsNotTheDeadlineOfItsRequests` を足した (HEAD の `SMBOperationDeadline.swift` に戻す変異で両方赤)
  - 残る制約 (2 周目の反証レビューの P2。退行ではない): サーバが取り消した request に答えないと、`wireDrainGrace` (60 s) か cleanup timeout (5 s、READ / WRITE) で接続が閉じ、次のファイルで run が止まる。docs/smbcli-exit-codes.md とコードのコメントに書いた。
    download / upload の READ / WRITE の途中で per-file timeout が切れるテストは無い (新旧とも)
- 反証レビューで採らなかった指摘: `assertAtomicUpload` が「最初の CREATE」から「rename の直前の CREATE」を見る形に変わり弱まった (1 本の transport に複数のファイルが載るため。resume では rename の前に stat の CREATE が入るので「最初」に戻せない) /
  operation 名が copyDirectory の `COPY` と揃わない (docs と smbcli に名前へ依存する所は無い)
- [x] 対応方針 2 (2026-12-11): `SMBClientSession` に公開の `downloadDirectory` / `uploadDirectory` を足した (暗号化を必須にしたい consumer が、自分の持つ session で再帰の転送を使える)。
  atomic の staging・失敗の集計・`throwIfNeeded` は session の側へ移し、one-shot は `withSession` の中でそれを呼ぶだけにした (同じ処理を 2 つ持たない)。再帰の本体は `SMBClientAPI.swift` の
  `downloadDirectoryRecursive` / `uploadDirectoryRecursive` のまま (`private` を外した)。本体を `SMBSession+Operations.swift` へ移す案は採らなかった (移しても呼ぶ側が変わるだけで、責務は減らない)
  - one-shot の挙動を保つため、session が使えるままの失敗 (`recursiveOperationIncomplete`・ローカルの失敗。`SMBRecursiveFailureCollector.endsTheOperation` が false のもの) は `withSession` の中で受け、
    TREE_DISCONNECT と LOGOFF の後に投げる。受けないと `withSession` が接続をいきなり閉じる (`testDownloadDirectoryAtomicFailurePreservesExistingDestinationAndRemovesStaging` の
    「a denied READ leaves the session usable」が赤になるのを、受ける前の形で確かめた)。根の CREATE の失敗のように前は接続を閉じていたものも、TREE_DISCONNECT と LOGOFF で終わるようになった
  - 変わった挙動: atomic の staging を消せなかったときの `local_cleanup_failed` の warning が session の診断 ID を含む (docs/api-stability.md の 126 の行に足した)
  - テスト: `SMBSessionDirectoryTransferTests` (自分の session で 2 回 download して接続が 1 本のまま、その後も session が使える・upload の dry run)。
    download の終わりで session を閉じる変異で赤
  - 反証レビュー (opus) で直したもの: DocC の ErrorsAndCancellation.md が「downloadDirectory / uploadDirectory はファイルごとに接続し直す」(ed05e66 から古いまま) と
    「one-shot の downloadDirectory の後始末の warning は session を名指さない」と書いていた → 両方直した。最後の呼び出しの後に session が使えることを見ていなかった → assert を足した
  - 反証レビューの P3 で直していないもの (記録):
    - session が使えるままの失敗でも TREE_DISCONNECT と LOGOFF を送ってから投げるので、その往復 (`disconnect` は detached で cleanup timeout 5 s を 2 回) の間に `operationTimeout` が切れると
      `recursiveOperationIncomplete` の代わりに `SMBTransportError.timedOut` が返り、cancel もその往復の後になる。`recursiveOperationIncomplete` と成功の経路は HEAD でも同じ窓を持っていた。広がったのは根の CREATE の失敗のような、前は接続をすぐ閉じていた失敗
    - 同じ `SMBClientSession` の watch (`autoReconnect`) がファイルとファイルの間で再接続すると、残りのファイルは新しい接続で続く (呼び出しの頭で捕まえた session の warning の出口は古いまま)。
      「接続が切れたら止まる」はファイルの途中で切れたときの話
    - atomic の staging の親 dir を、接続の後に作るようになった (作れないときは接続してから落ちる。接続に失敗したときに親 dir を残すことは無くなった)
    - session の API のテストは dry run だけ。atomic・失敗の集計・install は one-shot のテスト (`SMBDirectoryTransferTests`) が同じ関数を通して見る
