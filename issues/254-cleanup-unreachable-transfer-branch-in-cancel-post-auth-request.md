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

## 進捗

- [ ] 方針を決める
- 188 で継続 (2026-12-06): 188 は done。この枝は 188 の方針 (待ちには `connectionClosed`、原因は `session_closed_on_fault`) に揃えるか消すかをここで決める
