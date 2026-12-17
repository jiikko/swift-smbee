# 300 (perf): Linux の AES-CCM が CBC-MAC の入力を byte 単位のループで詰め直す — 起票しない (075 の trigger を満たさない)

起票日: 2026-12-18

## 概要

288 の G5 (performance) の検出が挙げた候補の記録。反証レビューの結果、作業の issue にはせず、却下の理由だけを残して done に置く。

## 候補の中身

Linux (CommonCrypto が無く、CryptoExtras が有る環境) の AES-CCM は `AESCCMCryptoExtras.swift` の経路を通る。CCM の nonce は 11 byte (`SMBSessionCrypto` の `case .ccm`) で、
SMB 3.0.2 の暗号化と、3.1.1 で CCM を合意した場合 (AES-256-CCM を含む) がこれに当たる。

この経路は frame ごとに次の処理をする。

- `seal` / `open` が呼ぶ `cbcMAC` の中で、`CMACBlockStream.append` が平文を 1 byte ずつ `partialBlock` へ写す。16 byte ごとに `completeBlockBatch.append` と 0 での埋め直しをし、8,192 byte ごとに `Array(...)` で写してから CMAC へ渡す。
- `ctrCrypt` が全量を 3 回写す (`var output = input`・`Data(input.dropFirst(16))`・`replaceSubrange`)。`AES.GCM.seal` を全量に掛けるので、捨てる tag の GHASH の CPU も掛かる。

## 却下の理由

- done/075 は、この経路の production の性能について、再開の trigger を「実 Linux 利用で CCM read が 25 MiB/s 未満、かつ CPU 律速」と決めている。
  CI の fix-ab では 64 MiB の read が 136.3 MiB/s、client の CPU ÷ wall が 0.71 で、trigger は外れたと記録している。
  075 は設計レビュー (D3) の決定として「合格基準を満たしたら内訳は測らない」とも書いている。
- done/061 は、追加の個別 issue を「既存の artifact・profile・新しい probe で、全体のコストの 10% 以上を説明できる仮説」に限っている。この候補は実測が無く、見積もりだけだった。
- 見積もり (1 MiB あたり 1〜3 ms) の根拠も弱い。
  - 比べた 2.9 ms/MiB は arm64 の micro-bench の値で、061 / 097 の 10% の基準は実転送の wall time に対するもの。
  - 実転送は CPU 律速ではない (CPU ÷ wall 0.71) ので、CPU を減らしても wall が同じ割合で減るとは言えない。

## 再提起の条件

075 の trigger と同じ。実 Linux 利用で CCM read が 25 MiB/s 未満かつ CPU 律速であることを測り、その profile でこの詰め直しと写しが全体の 10% 以上を占めることを示したとき。
直し方の候補:

- `append` を `withUnsafeBufferPointer` で書き、16 byte 単位の連続した範囲を写さずに `authenticator.update` へ渡す。
- flush の `Array(...)` を、slice の `withUnsafeBytes` に置き換える。

測り方: `SMBEE_BENCH_CCM=1` の `AESCCMBenchmarkTests.testAESCCMThroughputMeasurement`。正しさは `AESCCMBackendTests` の pyca の固定値で確かめる。

## 関連

done/075・done/061・done/097・done/014・288 (監査の記録。G5)
