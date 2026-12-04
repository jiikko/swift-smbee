# 170 bug: upload(resume: true) で QUERY_INFO が失敗すると FileId が閉じられない

起票日: 2026-12-05
関連: [done/066](done/066-leak-cancellable-create-close-pairs-remain.md), [094](094-ci-resource-lifecycle-regression.md), [174](174-chore-resource-leaks-audit-low-findings-and-rejections.md)

## 概要

resource-leaks 監査 (2026-12-05。audit skill → forge Minimum+) の発見。3 体が一致し、main が該当の行を読んだ。
`SMBClientSession.upload(path:fileURL:overwrite:resume:onProgress:)` (`Sources/SMBee/SMBClientSession.swift`) の resume の枝は

```swift
do {
    fileId = try await session.create(treeId: treeId, request: .uploadResume(path: path))
    remoteSize = try await session.queryInfo(treeId: treeId, fileId: fileId).size
} catch SMBError.notFound {
    remoteSize = 0
    fileId = try await session.create(treeId: treeId, request: .upload(path: path, overwrite: true))
}
```

の形で、CREATE が成功した後の QUERY_INFO が失敗すると、開いた FileId を閉じる経路が無い。

- QUERY_INFO が `notFound` 以外 (取り消し = `STATUS_CANCELLED`・`accessDenied` などサーバのエラーの status) で throw する → そのまま外へ抜け、`bestEffortClose` に届かない。
  request の timeout は当たらない (`SMBSession.requestDidTimeOut` が session ごと閉じるので、サーバが handle を片付ける)
- QUERY_INFO が `notFound` で throw する → catch の中の 2 回目の CREATE が `fileId` を上書きし、1 つ目を閉じないまま失う。
  **この枝が実際に起きる条件は未確認** (反証レビューの指摘): `SMBErrorMapper` が `.notFound` にするのは `OBJECT_NAME_NOT_FOUND` / `OBJECT_PATH_NOT_FOUND` だけで、
  サーバが handle を失ったときの `FILE_CLOSED` / `INVALID_HANDLE` は `.unsupported` になり上の枝に入る。handle を指定した QUERY_INFO が `notFound` を返すサーバがあるかは分からない

## 影響

- 永続の `SMBClientSession` では、session を閉じるまでサーバに open が 1 つ残る。`SMB2CreateRequest.shareAccess` は指定しなければ `0x0000_0007`
  (READ | WRITE | DELETE) で `.uploadResume` も変えないので、SMBee 自身の resume のやり直しは `sharingViolation` にならない。
  共有を求めない別の client の open は失敗しうる
- ワンショットの API は `withSession` が接続ごと閉じるので、残るのは接続の間だけ
- 実行では再現していない (コードを読んで導いた)

## 対応方針

- CREATE (`.uploadResume`) の直後から `remoteSize` の確定までを do / catch で包み、失敗したら `bestEffortClose` してから rethrow する。
  CREATE 自身の `notFound` (ファイルが無いので新しく作る) と QUERY_INFO の `notFound` (1 つ目を閉じてから作り直す、または失敗にする) を分けて catch する
- 再発防止 (3 体が同じ方向): CREATE から CLOSE までを 1 つの関数 (`withCreatedHandle(treeId:request:) { fileId in … }` の形。throw で `bestEffortClose` して
  rethrow) に寄せ、この修正を最初の利用者にする。done/066 の方針 5 (「lint または構造 test で、CREATE 結果を受け取った scope に cleanup fallback がない直接 CLOSE を検出する」) は
  未実装 (関連の lint は `try? await close(treeId:` の形を見る 1 本だけ)。066 の方針 5 の対象は「cleanup の fallback の無い直接の CLOSE」で、今回の形 (CLOSE がそもそも無い) は
  その対象の外にある。CREATE の呼び出しは、反証レビューの数えで `Sources` に 52 か所: 字面の `session.create(` が 37 (`SMBClientAPI.swift` 12・`SMBClientSession.swift` 23・
  `SMBClientTreeSession.swift` 2。main も `grep` で 37 を確かめた)、`SMBSession+Operations.swift` の中の素の `create(treeId:` が 12、`session.createForMetadata(` が 3。
  反証レビューは 52 か所の後ろの行を読み、今回と同じ形は他に無かったとした。全部を一度に移さず、触った箇所から移し、移し終えたら関数の外からの CREATE を
  SwiftLint の custom rule で止める (`session.create(` だけを見ると残りの 15 か所を見落とす。3 つの形を全部対象にする)。先に `dupscan index -name` で似た helper が無いかを見る
- FileId を素の `[UInt8]` の `var` で持つので、上書きと閉じ忘れを型で止められない。所有権つきの型 (noncopyable) は async の境界の制約があるので、
  上の関数を入れた後に検討する (記録だけ)

## テスト

- unit: fake transport で、CREATE 成功の後の QUERY_INFO に ①エラーの status (`accessDenied`) ②取り消し ③`notFound` を返す 3 本 (③ は起きる条件が未確認でも、コードの枝として固定する)。1 つ目の FileId への CLOSE が
  ちょうど 1 回送られること (③ はその後に CREATE(.upload) が続くこと)。既存のテスト (`SMBClientSessionTests` の resume の 2 本) は成功の経路と
  prefix の不一致しか見ていない
- `bestEffortClose` を外す変異で赤くなること
- 094 (resource lifecycle の回帰の検査) に寄せられるかを見る
- 後始末の wire が変わるので、`make test` の後に `bin/e2e/container-samba.sh` を回す
