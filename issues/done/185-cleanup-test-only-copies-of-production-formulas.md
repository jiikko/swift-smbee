# 185 cleanup: 本番が呼ばない式の写し (nextWriteRange・ntProofStr・balanceAfterSending) をテストが検査している

起票日: 2026-12-05
関連: [143](143-test-credit-payload-capacity-rule-copied-test-only-helper.md), [135](135-cleanup-unsent-request-record-actor-used-only-by-tests.md), [186](../186-chore-dead-code-audit-low-findings-and-rejections.md)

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

- [x] ntProofStr (2026-12-11): `NTLM.makeType3` が `NTLM.ntProofStr` を呼ぶ形にした。式の連結の順を入れ替える変異で `SMBNTLMTests.testNTLMv2KnownVectors` と
  `SMBSessionSetupSecurityTests.testMSNLMPSection424NTLMv2SessionKeyExchangeRegressionVector` が red
- [x] nextWriteRange (2026-12-11): 本番の `SMBSession.writeChunk` (client-side copy の WRITE) が `while let range = try SMBChunkedTransfer.nextWriteRange(...)` で回る形にした。
  credit の reservation の上限 (`payloadLimit`) で切るのは今までどおり loop の中で、`nextWriteRange` が決めるのは negotiated の上限と末尾の端数だけ。
  upload の本線の transfer window の driver は別の式のままで、寄せていない (reservation と slot の上限を同時に見るので、この関数の形に合わない)。
  `guard maximumLength > 0` (`negotiatedChunkSize` が 1 以上を返すので届かない) は消した。末尾の `min(…, dataCount)` を外す変異で
  `SMBCreditWindowTests.testWriteChunkRangesCoverBoundarySizes` と `SMBSessionCopyTests` の client-side copy の 3 本が red (前は関数のテストしか落ちなかった)
  - codex の敵対的レビュー (2026-12-11、1 周目) の未確認リスク: 1 回の `writeChunk` が複数の WRITE に分かれる経路を wire で見るテストが無い (copy のテストの READ は書き込みの上限より小さい) →
    `SMBSessionCopyTests.testClientSideCopySplitsAReadLargerThanTheNegotiatedWriteSize` を足した (NEGOTIATE の MaxWriteSize を 4 にし、9 byte の READ が offset 0・4・8 の 3 つの WRITE になる)。
    `SMBTestWire.negotiateResponse` に MaxRead / MaxWrite の引数を、`authenticatedTreeResponses` に MaxWrite の引数を足した (55ab762 の commit message の「両方に MaxRead / MaxWrite」は誤り)。変異: 上限を無視して 1 回で書く → red (short write)、offset を 1 つずらす → red
  - codex の 2 周目 (2026-12-11): 前の周の 4 項目はどれも却下 (同じ式・到達しない guard・production の参照なし・複数 WRITE のテストで閉じた)。新しい未確認リスク (記録):
    copy のテストは MaxWriteSize が 4 なので、WRITE の credit の上限 (`writeChunk` の `min(maximumLength, payloadLimit)`) でさらに切る経路を通らない。この行は 2b881c3 で変えていない (前からの経路)。
    また MaxWriteSize の 4 は MS-SMB2 §3.2.5.2 の下限 65536 より小さい (decoder は受け入れる)。fixture を下限に寄せるなら、READ の credit charge も合わせて組む必要がある
  - codex の 3 周目 (2026-12-11。打ち切り): 前の周の項目を再判定し、製品の不具合は無し (NTProofStr・writeChunk・balanceAfterSending・複数 WRITE のテストはどれも却下)。残りは記録:
    - 確定 (テストの穴。前から): WRITE の credit の上限で range をさらに切る枝を通る wire のテストが無い。作るなら MaxWriteSize 131072・READ 131073 byte・WRITE の予約が 1 credit ずつの応答列で、offset 0・65536・131072 を見る
    - 要確認: fixture の MaxWriteSize 4 は §3.2.5.2 の「65536 未満なら切断を SHOULD」の外。decoder は受け入れる (MUST でないので、下限の検査を入れるかは別の判断)
    - 要確認 (文書の食い違い。前から): `SMBSession+Operations.swift` の `copyFileClientSide` の上のコメントは「試したサーバは server-side copy を断らない」、`docs/coverage.md` の server-side copychunk の行は
      「Samba の test FS は unsupported を返し fallback を通る」と書く。E2E の copy は結果の bytes だけを比べ、経路を見ない。確かめ方: `SMBEE_DEBUG=1` の E2E の run の log で
      FSCTL_SRV_COPYCHUNK の応答の status と、その後の WRITE を数える。分かった方に、もう片方を直す
    - 1 つ目と 3 つ目は 185 の範囲 (テストだけの写しを消す) の外で前からあるので、[259](../259-chore-client-side-copy-fallback-path-unverified.md) に移した。2 つ目は判断の記録として残す
- 2026-12-11: 対応方針の 3 つ (NTProofStr・writeChunk・balanceAfterSending) が済み、codex の 3 周で製品の不具合は出なかった。done
- [x] balanceAfterSending (2026-12-11): 関数と `SMBRequestCodecTests.testSMB2CreditChargeAndBalanceHelpers` の 2 行を消した。消した assert は「残高 3 から 2 を引くと 1・1 から 2 を引くと 0 で止める」で、
  本番の `SMB2CreditWindowFastState` は残高を確かめてから引くので、この規則を使っていない。失ったカバレッジは本番に無い規則の分だけ
