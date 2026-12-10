# 185 cleanup: 本番が呼ばない式の写し (nextWriteRange・ntProofStr・balanceAfterSending) をテストが検査している

起票日: 2026-12-05
関連: [143](done/143-test-credit-payload-capacity-rule-copied-test-only-helper.md), [135](done/135-cleanup-unsent-request-record-actor-used-only-by-tests.md), [186](186-chore-dead-code-audit-low-findings-and-rejections.md)

## 概要

次の 3 つの関数は Sources の中に宣言だけがあり、呼ぶのはテストだけ (`grep -rnw <名前> Sources Tests`。2026-12-05、b48b265)。本番は同じ計算を別の場所に持つので、
テストは本番が使わない方を守っている。143 (`creditWindowChunkSize`) と同じ形で、`swiftlint-analyze` はテストからの参照を使用と数えるので止まらない。

| 関数 | Sources の参照 | Tests | 本番が実際に使う式 |
|---|---|---|---|
| `SMBChunkedTransfer.nextWriteRange` (`SMBLocalTransferHelpers.swift`) | 宣言だけ | 1 (`SMBCreditWindowTests.testWriteChunkRangesCoverBoundarySizes`) | `writeChunk` の中の `min(data.count - cursor, negotiatedWriteChunkSize())` (呼ぶのは client-side copy だけ) と、upload の本線の transfer window の driver が持つ別の式 (`min(negotiatedWriteChunkSize(), maximumSlotLength)` など。`SMBClient.swift`) |
| `NTLM.ntProofStr` (`NTLM.swift`) | 宣言だけ | 1 (`SMBNTLMTests.testNTLMv2KnownVectors`) | `makeType3` の中に同じ式 (`hmacMD5(key: ntowfv2, message: serverChallenge + blob)`) を直接書いている |
| `SMB2Credit.balanceAfterSending` (`SMB2Header.swift`) | 宣言だけ | 2 (`SMBRequestCodecTests`) | `SMB2CreditWindowFastState` の `tryReserve` / `reserveForWaiter` (残高を確かめてから引く。「0 で止める」規則は本番に無い) |

本番の呼び出しが消えた commit は、`nextWriteRange` が b809c9b (2026-10-03)、`balanceAfterSending` が 9cf1daf。`ntProofStr` は追加の 1402921 で関数と `makeType3` の中の式が同時に入り、
一度も呼ばれていない (反証レビューで各 commit の diff を照合した)。

## 発火条件

- 本番の write の chunk の切り方 (末尾の端数・offset の overflow の検査)・credit を引く規則を壊しても、上のテストは緑のまま通る (本番の経路の別のテストが落ちるかは未確認)
- NTProofStr は事情が違う: `testNTLMv2KnownVectors` は写しを検査しているが、本番の `makeType3` の式は別の回帰ベクタ
  (`SMBSessionSetupSecurityTests.testMSNLMPSection424NTLMv2SessionKeyExchangeRegressionVector`。NtChallengeResponse の先頭 16 byte と sessionBaseKey を assert) が守っている。
  残る問題は、同じ式が 2 か所にあることだけ

## 対応方針 (関数ごと。どれも挙動を変えない単独の commit)

- `ntProofStr`: **`makeType3` の式を `NTLM.ntProofStr` の呼び出しに置き換える** (写しを 1 つにする)。3 つの中で一番小さい
- `nextWriteRange`: 143 と同じ作業で、本番の loop (`writeChunk` と transfer window の driver のどちらか。先に決める) に呼ばせて 1 本にするか、関数とテストを消して本番の経路のテスト (`InMemoryTransport` で WRITE の offset と長さの列を見る) に替える。
  本番は reservation の上限でも切るので、そのまま呼ばせられるかは 143 の方針と合わせて決める
  → 143 (2026-12-11) は credit から payload の上限を求める式を `SMB2Credit.payloadCapacity(credits:)` に寄せ、0 credit の扱いは呼び出し側に残した。`nextWriteRange` には触れていない。
  本番の write の上限を 2 倍にする変異は `SMBWritePipelineTests`・`SMBSessionReadWriteDemuxTests` が捕まえた (143 の結果の表)。消す案を取るときの「残るテストが赤くなるか」の材料になる
- `balanceAfterSending`: 関数と 2 行の assert を消す (対の `balanceAfterReceiving` は本番が使うので残す)

消す・置き換える前に、本番の式を壊す変異を当て、残るテストが赤くなるかを確かめる (赤くならないなら、本番の経路のテストを先に足す)。
テストを消すときは、消したテストの中身と失うカバレッジをこの issue に書く。

## テスト

- `ntProofStr`: 置き換えの後、式の連結の順を入れ替える変異で `testNTLMv2KnownVectors` が赤くなること。NTLM を触るので `make test` → `bin/e2e/container-samba.sh` → `make smoke`
- `nextWriteRange`・`balanceAfterSending`: 消すだけなら `make test` と `make lint-analyze`。本番の loop を変えるなら smoke まで

## 進捗

- [ ] ntProofStr
- [ ] nextWriteRange (143 と合わせる)
- [ ] balanceAfterSending
