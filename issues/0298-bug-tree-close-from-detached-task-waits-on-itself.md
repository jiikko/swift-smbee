# 0298 (bug): tree の lease の中から detached の Task で close を待つと、soft の期限まで止まり、TREE_DISCONNECT を送らずに失敗する

起票日: 2026-12-18

## 概要

`SMBOperationLifecycle.close` (SMBOperationLease.swift) は、「lease の中から呼ばれた close か」を、呼んだ Task の task-local (`SMBOperationTaskContext.ancestry`) だけで判定する。
- `SMBClientSession.withTree` の body は、tree の lease の中で走る (`withLease(childLease)`)。
- `SMBClientTreeSession` の `list`・`withDirectoryStream`・`stat`・`readlink` も、`withOperationLease` で lease を取る。

その中で、ancestry を引き継がない Task から `tree.close()` を呼び、完了を待ったとする。close は合流する側に入り、呼び出し元が持つ lease が外れるのを barrier で待つ。
呼び出し元は close を待っているので、待ちは循環する。抜けるのは tree の cleanup の soft の期限 (`cleanupTimeout`。指定しなければ 5 秒) が来たときで、
`cleanupIntentSoftDeadlineDidFire` が `expireClose` を呼ぶ。そのとき close は `.failed("operation lease barrier exceeded the cleanup soft deadline")` で終わり、TREE_DISCONNECT は送られない。
288 の G4 (concurrency) の検出。

## 詳細

起きる形の例:

```swift
try await session.withTree(share: s) { tree in
    await Task.detached { await tree.close() }.value
}
```

`withDirectoryStream` の `onEntry` の中から同じように呼んでも起きる。GCD の block の中で起こした `Task {}` も ancestry を持たないので、同じことになる。

起きない形 (ancestry を引き継ぐので、待たない側の `.startedOnly` に入る):

- 素の `await tree.close()`
- 構造化された子 Task
- Task の文脈から起こした `Task {}`

DocC との食い違い:

- `ErrorsAndCancellation.md` は "When `close()` is called inside a callback holding an active operation lease, it starts cleanup and returns without waiting" と書き、`SessionsAndTrees.md` も同じ趣旨を書く。
- 実装は、呼んだ Task が lease の ancestry を持つかで分けている。detached から呼ぶと、soft の期限まで待ってから cleanup の失敗を返す。tree は TREE_DISCONNECT を送られずに退役する。

待っている間に抜けない理由:

- 待ちは `withCheckedContinuation` で、取り消しに応じない。そもそも detached の Task には取り消しが届かない。
- session の close が同時に走っても、その `expireClose` が解くのは session の owner だけで、tree の owner は解かない。

確かめていないこと:

- 実行しての再現はしていない。コードを読んで導いた。
- tree の intent のタイマーを通してこの形を試すテストがあるかは確かめていない。`SMBCleanupPreparationTests` は lifecycle を直接呼んでいる。

## 対応方針 (未決。判断が要る)

- (a) DocC に書く。判定は呼んだ Task の ancestry によること。ancestry を持たない Task から呼んで完了を待つと、soft の期限まで止まって cleanup の失敗になること。
- (b) 判定を ancestry 以外で行う。例えば、close する tree の lease を持つ Task が close の完了を待っていることを検出する。仕組みは未設計。
- 再現テストの案: fake の transport と cleanup の sleeper を使い、`withTree` の body から detached の close を待つ。sleeper を soft の期限まで進め、`.failed(…soft deadline)` が返ることと、TREE_DISCONNECT が送られないことを assert する。

## 関連

done/207 (lease の ID と ancestry)・done/211 (lease の待ち。外した候補 1 は逆向きの形)・289 (open。keepalive が ancestry を引き継がない。同じ仕組みの別の入口)・288 (監査の記録。G4)

## 進捗

- [ ] 方針を決める
- [ ] 再現テストで止まり方を確かめる
