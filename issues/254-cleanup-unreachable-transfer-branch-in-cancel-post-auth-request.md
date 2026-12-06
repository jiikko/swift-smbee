# 254 cleanup: `cancelPostAuthRequest` の `.transfer` の枝は本番から届かず、届けば wire に CancellationError を入れる

起票日: 2026-12-06
関連: [188](done/188-bug-self-initiated-transport-close-cause-never-reaches-waiters.md), [139](done/139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md)

## 概要

`SMBSession.cancelPostAuthRequest(identity:)` (`Sources/SMBee/SMBClient.swift`) は、queue に居る要求が転送 (`.transfer`) なら次の順で session を閉じる。

```swift
failTransferRequest(ticket, error: CancellationError())
failWire(error: CancellationError())
beginSessionFaultTerminalization(cause: "post_auth_transfer_cancel_before_send", error: CancellationError())
```

この枝は本番の経路から届かない (反証レビュー 2026-12-06 で確認、呼び出し元を数え直した):

- `cancelPostAuthRequest` の呼び出し元は `scheduleCancel(identity:generation:)` と `cancelPostAuthRequestForTesting` の 2 つ
- `scheduleCancel(identity:)` を呼ぶのは取引の経路 (`signedWireTransaction`・`validateNegotiateWireTransaction`・`longPollDemuxedWireTransaction`) の
  取り消しの handler だけで、これらが `enqueuePostAuthRequest` に積む要求は `transferTicket` を持たない (`.transaction`)
- 転送の要求 (READ / WRITE の transfer の `enqueuePostAuthRequest`) の取り消しは、`stopReadTransferForCancellation` / `stopWriteTransferForCancellation` が
  window を止め、sender の loop が `retireStoppedTransferRequestBeforeCommit` → `retireUnsentTransferRequest` で外す。こちらは `failWire` も session の close もしない
- テストの 2 か所 (`SMBUnsentRequestActivationTests` の `cancelPostAuthRequestForTesting`) はどちらも ECHO の取引で、`.transfer` の枝を通らない

届いた場合の形は 188 の方針と逆になる: `failWire(CancellationError())` が wire の最初の fault になり、同じ session の他の待ち (取引の待ちは
`failAllPendingResponses`、転送の待ちは `failWire` の中の `markRead/WriteTransfersSessionFailure`) と後の操作 (`isGenerationActive` の guard・
`request_after_wire_failure`) が `CancellationError` を受け取る。`SMBFailureKind` は `.cancellation` なので、接続の断として分類されない。

## 対応方針

- `.transfer` の枝を消すか、届かないことを `preconditionFailure` で表す。テスト用の口 (`cancelPostAuthRequestForTesting`) が転送の要求でこの枝を作れないようにする
- 枝を残すなら、188 の他の fault の経路と同じく `failWire` を外し、待ちには `connectionClosed` を渡す
- 枝が入った経緯 (106 の作業) を `git log -S post_auth_transfer_cancel_before_send` で読み、届く経路を想定していたかを確かめてから決める

## テスト

- 消すなら: 転送の取り消し (送信の前) が session を閉じず、他の操作に影響しないことを、本番の経路 (`stop*TransferForCancellation`) で確かめる既存のテストがあるかを見る。無ければ足す
- smoke は要らない (届かない枝の片付け)

## 決めたこと (2026-12-06)

ユーザー許可 (2026-12-06。「他に先回りで回答するものがあったら opus で敵対レビューをさせた上で推奨を選択していいよ」) により、opus の反証を通した上で、本文の推奨の 1 つ目 (枝を消し、届かないことを `preconditionFailure` で表す) を採った。

- 経緯: 枝は d085790 (106 の Commit 3) で入った。commit message は、この枝に届く経路に触れていない。同じ commit は「止めた transfer の未送信 request を MID の採番の前に退役させる」(`retireStoppedTransferRequestBeforeCommit`) も入れていて、送る前の転送の取り消しはそちらが受け持つ。switch を網羅するために書いた枝と読んだ
- `cancelPostAuthRequest` の入口で、`activePostAuthRequestRecords[identity]?.transferOwner` が nil でなければ `preconditionFailure`。queue から取り出した要求も `guard case .transaction` で受け、`.transfer` なら `preconditionFailure`。
  `.transfer` の枝 (`failTransferRequest`・`failWire(CancellationError())`・`post_auth_transfer_cancel_before_send` の terminalization) と `transferTicket` の分岐を消した
- 枝を残して 188 に揃える案は採らなかった: 届かない経路を保守し続けることになり、届いたときの正しい扱い (取り消しは session を閉じない) は転送の window の側が既に持つ
- 何もせずに戻る案 (release では知らせない) も採らなかった: 将来の変更で届いたとき、転送の要求が `caller = .cancelled` のまま window と食い違う形を気づかないうちに作る。この repo は届かない不変条件に `preconditionFailure` を使う (`SMBCleanupPreparation` の barrier の receipt など)

## テスト

- 送る前の転送の取り消しが session を閉じないことは、既存のテストが本番の経路 (`stopReadTransferForCancellation` → sender loop の退役) で守っている。テストは次の 2 本
  `SMBTransferM4Tests` の部分予約の返金のテスト (取り消しの後に `transport.closeCount == 0`) と、`SMBReadPipelineTests` の queue に積んだ READ の取り消し (`cancel-with-queued-reads.bin`。未送信の ticket が transport に届かず、MID を採らない)
- 新しいテストは足していない。消した枝にも新しい `preconditionFailure` にも本番から届かず、XCTest では trap を赤として観測できない
- smoke は回していない (届かない枝の片付けで、wire に出るものは変わらない)

## 検証 (2026-12-06、worktree の HEAD 8733fd6 + 変更)

- Linux container (`bin/ci/swift-image`) で `swift test --skip SMBeeE2ETests`: 1097 本、失敗 0 (skip 30)
- macOS: `swift build` (CommandLineTools) rc=0
- strict SwiftLint (Linux の swiftlint で `lint --strict --no-cache`): 違反 0

## 反証レビュー (opus の read-only サブエージェント 2 体、2026-12-06)

観点は「クラッシュ・届く経路」と「transaction の経路の後退」。どちらも壊せなかった。

- 壊せなかった主張は次のとおり
  - `scheduleCancel(identity:)` の呼び出し元は 3 つの transaction の `onCancel` だけで、どれも直前に `makeRequestIdentity` で作った identity を渡す
  - `transferOwner` を入れるのは `transitionTransferRequest(.beginPreparing)` の 1 か所で、新しい record を作るときだけ
  - `nextRequestSequence` は戻らず、identity が transaction と転送で重なることは無い
  - `.transfer` の要素を queue に積むのは `transferTicket` を持つ経路だけ
  - テストの `cancelPostAuthRequestForTesting` の 2 か所はどちらも ECHO の transaction
  - transaction の経路の手順と順序 (resume → ledger → refund → `.refunded` → reclaim → barrier) は前と同じ
  - 消した cause の文字列を参照する Tests・docs は無い
- 採った P3: 「呼ぶのは transaction の handler だけ」のコメントが、テスト用の関数 (`cancelPostAuthRequestForTesting`) も呼ぶことを落としていた。直した
- 採らなかった P3: 内側の `guard case .transaction` は外側の guard の後では外れない冗長な防御。`continuation` を取り出すのに要るので残した

## 進捗

- [x] 方針を決める (上の「決めたこと」)
- [x] 実装・検証・反証レビュー
- [ ] push の後の verify-agent-push
- 188 で継続 (2026-12-06): 188 は done。この枝は 188 の方針 (待ちには `connectionClosed`、原因は `session_closed_on_fault`) に揃えるか消すかをここで決める
