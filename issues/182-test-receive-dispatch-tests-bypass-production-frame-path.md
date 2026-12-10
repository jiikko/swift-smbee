# 182 test: 受信の確定を見るテストが、本番の processRawFrame と手順の違う dispatchReceivedPacket を通っている

起票日: 2026-12-05
関連: [121](121-refactor-smbsession-state-collaborators.md), [135](done/135-cleanup-unsent-request-record-actor-used-only-by-tests.md), [143](done/143-test-credit-payload-capacity-rule-copied-test-only-helper.md), [186](186-chore-dead-code-audit-low-findings-and-rejections.md)

## 概要

`SMBSession.dispatchReceivedPacket` (`Sources/SMBee/SMBClient.swift`。private) を呼ぶのは `dispatchReceivedPacketForTesting` (2 つの overload) と
`dispatchReceivedPacketThenCancelForTesting` だけで、本番の受信 (`processRawFrame`) は通らない。2 つは受信の確定の手順が違う。

| 段 | 本番 `processRawFrame` | `dispatchReceivedPacket` |
|---|---|---|
| transform の復号 | する | しない (平文の packet を受け取る) |
| `validateResponseFrame` | する | する |
| `commitResponseEffects` | `deferReadPayloadDecode: true` | 引数なし (`false`) |
| `recordCreditGrants` (grant の適用と `acknowledgeFinalCreditGrant` での記録の回収) | する | **しない** |
| `completeReadyOperationBarriers` | する | する |
| reader を続けるかの判定 (戻り値と `makeReaderDormantIfIdle`) | する | しない |

テストからの呼び出しは 8 か所 (`grep -rn dispatchReceivedPacket Tests`。`SMBWireDiagnosticsTests` 5・`SMBSessionReaderLifecycleTests` 2・`SMBRequestTimeoutTests` 1)。
`swiftlint-analyze` の unused_declaration は ForTesting からの参照を使用と数えるので、この形は止まらない。

## 発火条件

- 上の 8 か所は相関・破棄・identity を見るテストで、credit・decode・reader の段を通らない。ただしその段は別のテストが見ている (反証レビュー 2026-12-05):
  `processRawFrameForTesting` を通るテストが 24 か所あり、`SMBWireDiagnosticsTests` は `creditGrantReceiptCountForTesting()` / `creditBalanceForTesting()` を assert し、
  `SMBSessionReaderLifecycleTests` は `shouldContinue` を assert する。READ の遅れた decode は reader の loop を通る read のテストで走る (`false` にして赤くなるかは未確認)。
  **「本番を壊しても緑」という検知の穴は、credit と reader については成り立たない見込みで、残る問題は受信の確定の手順が 2 つあること**
- `processRawFrame` の確定の手順を変えたとき (段を足す・順を変える)、`dispatchReceivedPacket` に写し忘れると、8 か所は本番と違う手順を検査し続ける。変異は当てていない
- 逆に `dispatchReceivedPacket` だけを壊すと、本番に影響しないのにテストが赤くなる

## 対応方針 (監査の中で案が割れた)

1. **受信の確定 (validate → commit → `recordCreditGrants` → barriers) を 1 つの private の関数に寄せ、`processRawFrame` と ForTesting の両方から呼ぶ** [推奨]。
   `dispatchReceivedPacketThenCancelForTesting` (確定の直後に取り消しを差し込む) の差し込み口を残せる。ただし寄せた関数に `await recordCreditGrants` が入ると、
   取り消しは credit window への 1 回の待ちの後に動くので、今と同じ窓にはならない。前と同じものを見ていることを変異で確かめる
2. 8 か所を既にある `processRawFrameForTesting` へ向け直し、`dispatchReceivedPacket` と ForTesting の 3 つを消す。
   失うもの: `testCleanupCallerCancellationAfterResponseDispatchKeepsSuccessfulResult` が使う「確定の直後に取り消す」差し込み口が `processRawFrame` の側に無い。
   先に差し込み口を作り、前と同じ窓を見ていることを変異で確かめる必要がある。`processRawFrame` は Bool を返し transform の復号も通るので、テストの前提も変わる

どちらでも先に確かめること:

- 経緯 (反証レビューで確認): `dispatchReceivedPacket` は 08dbcd6 (2026-07-03) では本番の dispatch の本体だった。c4d354e (2026-10-04。issue 106 の Commit 2) で `processRawFrame` が
  validate → commit → `recordCreditGrants` を自分で持つようになり、同じ名前の 4 行の関数がテスト用に残った。[done/106](done/106-feat-unsent-request-retirement-primitive.md) は両方が本番の経路にある前提で書かれていて、
  「credit を通さない差し込み口」として意図した記録は [done/104](done/104-bug-compound-response-chain-not-split.md)・done/106・コメントのどこにも見つからなかった
- 寄せる前に、`recordCreditGrants` の呼び出しを外す変異を当て、今どのテストが赤くなるかを控える (赤くなるテストが無ければ、それがこの issue の実害)

## テスト

- 寄せた後、`recordCreditGrants` を外す変異・`deferReadPayloadDecode` を `false` にする変異で、向け直したテストが赤くなること
- 受信の経路を触るので `make test` → `bin/e2e/container-samba.sh` → `make smoke`

## 進捗

- [x] 意図の確認 (c4d354e で写しになった。意図した記録は無い)
- [ ] 変異で今の検知の範囲を控える
- [ ] 方針を決めて寄せる
