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

未実測。理由: 監査は読み取りだけで行った。測るのは着手のとき: container の Samba に対して、小さなファイル 1000 個のディレクトリの `put -r` / `get -r` の所要を、変更の前と後で同じ条件で続けて測る。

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
- [ ] 変更の前の実測
- [ ] 実装と変更の後の実測
