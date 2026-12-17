# 305 (feat): SMBProbe.probe に時間の上限を渡す口が無い — 起票しない (上限は既に付けられる)

起票日: 2026-12-18

## 概要

288 の G6 (ux) の検出 (G6B-03) の記録。反証レビューの結果、作業の issue にはせず、却下の理由を残して done に置く。

## 候補の中身

`SMBProbe.probe(host:port:makeTransport:)` は `timeout:` を取らず、何も渡さないと `POSIXSocketTransport(timeout: nil)` を使う。TCP は受け付けるが NEGOTIATE に答えないホストでは戻らない
(done/124 が範囲外と記録した)。

## 却下の理由

- 上限は既に付けられる。公開の `SMBOperationDeadline.run(timeout:)` で包めば取り消しで戻る (`POSIXSocketTransport` の `receive` と `connect` は `withTaskCancellationHandler` の中で
  `interruptBlockingIO()` を呼ぶ。コードの読みで、実測はしていない)。`makeTransport` で `POSIXSocketTransport(timeout:)` を渡すこともできる。
- `smbcli probe` (Sources/smbcli/SMBCLI.swift の `Probe.run`) は `POSIXSocketTransport(timeout: transport.duration)` を渡し、`transport.withOperationDeadline` で包んでいる。
  `--timeout` と `--operation-timeout` は既に効く。
- 残る問題は、この使い方が doc に無いこと。309 に移した。`timeout:` の引数を足すかは、306 (overload の揃え) と一緒に決める。

## 再提起の条件

`SMBOperationDeadline.run` で包んでも戻らない経路 (取り消しに応じない transport の待ち) を実測で示したとき。

## 関連

124・128・306・309・288 (監査の記録。G6)
