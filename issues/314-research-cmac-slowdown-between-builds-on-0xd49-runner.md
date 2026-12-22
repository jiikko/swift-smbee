# 314 (research): CPU 0xd49 の runner で、修正の通らない CMAC のベンチマークがビルドの間で約 3% 遅くなるのが配置の差かを確かめる

起票日: 2026-12-22

## 概要

313 の修正の前後のビルドを比べると、修正が 1 行も通らない cmac_scaling が CPU `0xd49` の runner で毎回約 -3% になる。配置の差かを確かめる。

## 詳細

- 313 の修正 (35fa0fd) の前後のビルドを CI の Performance (resource-performance) で 20 ペアずつ比べると、修正が 1 行も通らない
  `testSyntheticCMACScalingProfile` (`SMBSessionSigning.signatureForNormalizedPacket` を呼ぶだけ) の cmac_scaling 8 MiB が、ペアの対数比の中央値で
  -3.25% / -2.91% / -2.92% (正は 0 / 0 / 1 / 20)。3 本とも runner の CPU は `arm64 implementer 0x41 part 0xd49`。
  両方の腕に修正が入った A/B は -0.08%、Sources が同じ対照 (CPU 0xd84) は -0.12%。
- 同じ 3 本で read_stream の throughput は平均約 -1.35%、write_stream は約 -1.28% (60 ペア)。read の約 4 割が CMAC なので、CMAC の -3% で read の
  約 -1.2% を説明できる (見積もり)。修正のロジックの中に read を遅くする経路は見つかっていない (313 の進捗)。
- 修正の Sources の差は `SMB2CreditWindow.swift` と `SMBClient.swift` だけ。`SMBSession` には release にも残る stored property
  (`creditRefundBeforeApplyHookForTesting`) が 1 つ増えた。これが actor の大きさを変え、ヒープかコードの配置を通して CMAC の速さを変えている、が仮説。
- 313 で試した配置の A/B (375c202 に使わない同じ型の stored property を同じ位置へ足した a0cffad と 375c202) は runner が CPU 0xd84 で、差は出なかった
  (cmac 8 MiB -0.07%)。CPU が違うので判定できない。
- 弱い点: 同じ関数を呼ぶ write profile の `signing_only` では修正の前後の差が出ない。

## 対応方針

- 実験: a0cffad と 375c202 の比較を、CPU 0xd49 の runner で 1 本以上取る。runner の CPU は選べないので、同じ commit を一時の branch
  `perf/314-layout-probe-1`〜`3` に載せて 3 本を同時に起こし、0xd49 に当たった run だけを読む (E2E の pre-push gate を外して push する。ユーザー承認 2026-12-22)。
  当たらなければ同じ数をもう 1 回まで起こす。2 回で当たらなければ止めて記録する。
- 読み方 (測る前に決める): 0xd49 の run で
  - cmac_scaling 8 MiB の中央値が -2% より下で、正が 20 ペア中 3 以下 → 使わない field 1 つで修正と同じ遅さが出る。配置の差と判断し、修正のロジックは原因でないと閉じる。
  - 中央値が ±1% の中 → field の追加だけでは出ない。配置の差の仮説のうち「actor の大きさ」は外れる。次は修正の field を今の master から消す逆向きの A/B を考える。
  - その間 → 判定不能として記録する。
- 測り終えたら、一時の branch を全部消す。

## 進捗

- 2026-12-22: 起票 (313 の残り。ユーザーの指示で起票してすぐ着手)。本文の反証レビューは、実験の結果を書いた後に回す。
- 2026-12-22 実験 1 (a0cffad と 375c202、一時の branch 3 本を同時に、gate を外して push。測った後に branch を消した)。3 本とも CPU 0xd49 に当たった:
  - run https://github.com/jiikko/swift-smbee/actions/runs/50946171157 : cmac 8 MiB +0.46% (正 15/20)、read throughput +1.36% (-0.08%〜+2.85%)、write +0.04%
  - run https://github.com/jiikko/swift-smbee/actions/runs/50946174986 : cmac 8 MiB +0.01% (正 11/20)、read +0.35%、write +0.32%
  - run https://github.com/jiikko/swift-smbee/actions/runs/50946179503 : cmac 8 MiB -0.01% (正 10/20)、read +0.19%、write +0.20%
  - 決めた読み方で「±1% の中」。使わない field を 1 つ足すだけでは CMAC は遅くならない。「actor の大きさ」の仮説は外れ。
- 次 (実験 2、測る前に決めた読み方): 今の master から hook の field (`creditRefundBeforeApplyHookForTesting`) を消した版と今の master を、同じく 3 本で比べる
  (setter は空にし、`refundCredit` は hook を見ない。release の挙動は同じ)。0xd49 の run で
  - 消した版の cmac 8 MiB が +2% より速く、正が 17/20 以上 → 修正のコードと field の組み合わせで配置が変わっている。
  - ±1% の中 → field は関係しない。修正の前後の CMAC の差は、field 以外のコードの大きさ・inline の差によるもので、ロジックの実行ではない、として閉じる
    (それ以上の切り分けは、変えたコードを 1 か所ずつ戻す二分探索になり、得るものに比べて費用が大きい)。
  - その間 → 判定不能として記録して閉じる。
