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
- 2026-12-22 実験 2 (今の master 96680f9 から `creditRefundBeforeApplyHookForTesting` の field を消した版 c7b9e7d と 96680f9。一時の branch 3 本、gate を外して push、測った後に消した)。3 本とも CPU 0xd49:
  - run https://github.com/jiikko/swift-smbee/actions/runs/50950916072 : cmac 8 MiB -0.11% (正 8/20)、read +0.86%、write +0.38%
  - run https://github.com/jiikko/swift-smbee/actions/runs/50950920174 : cmac 8 MiB -0.23% (正 8/20)、read +1.20%、write +0.97%
  - run https://github.com/jiikko/swift-smbee/actions/runs/50950924449 : cmac 8 MiB +0.28% (正 11/20)、read +1.31% (+0.33%〜+2.37%、Holm p=0.15)、write +0.30%
  - 決めた読み方で「±1% の中」。field は cmac_scaling の差に関係しない。
- 2026-12-22 反証レビュー (opus の read-only、結論の案を対象) と、それを受けた結論の書き直し:
  - P1 (採用・手元で確かめた): 同じ `SMBSessionSigning.signatureForNormalizedPacket` を同じ 8 MiB で測る write profile の `signing_only` は、修正の前後で差が無い
    (push の run -0.21%、run 50921455707 +0.20%、run 50926230293 -0.19%。絶対値はどの腕も約 1470〜1500 MiB/s)。cmac_scaling だけが、修正の前の系 (375c202・a0cffad) で
    1555〜1610 MiB/s、後の系で 1466〜1563 MiB/s と違う。遅くなったのは CMAC の関数ではなく、cmac_scaling という計測の中だけ (修正の前の系の cmac_scaling だけが速かったとも読める)。
  - P1 (採用): cmac の差と read / write の差は run ごとに連動しない。cmac 8 MiB は 3 本とも約 -3% なのに、read は -2.71% / +0.48% / -1.76%、write profile の
    `full_synthetic` は -3.09% / +0.67% / -2.00%。「read の約 4 割が CMAC なので read の差を説明できる」(本文の詳細の見積もり) は撤回する。
  - P1 (採用): 「Sources のコードの大きさ・inline の差」と言う直接の証拠 (逆アセンブル・hot loop の alignment) は無い。375c202 と 35fa0fd の間では
    `Tests/SMBeeTests/SMBWritePipelineTests.swift` も変わっていて、cmac_scaling の hot loop (`signPackets`・`testSyntheticCMACScalingProfile`) はテストの target 側にある。
    差が計測の側か製品の側かも決まっていない。
  - P2 (記録): 時期・runner の差 (image の digest・kernel・Swift は全 run で同じ) とビルドの揺れ (0xd49 で同じ系どうしの 7 本は ±0.5% の中) はほぼ除けている。
    同じ commit を 0xd49 で 2 回ビルドした対照は無い。
  - P3 (記録): 実験 2 は修正後どうしなので、単体では修正の前後の差が今も出るかを示さない。ただし 96680f9 と 0ca2194 は Sources・Tests・Package が同じで、
    0ca2194 と 375c202 は同じ日に 0xd49 で 2 本 -3% を出しているので、「今はもう出ない」の可能性は低い。
  - 実験 1・2 の値と CPU、「±1% の中」の判定は反証できなかった。
- 2026-12-22 決着 (done へ。ユーザーの指示「残りを issue にして今対応して」の範囲): cmac_scaling の約 3% の差は、この計測に固有の差で、同じ関数の `signing_only` には出ない。
  313 の修正で増えた field は関係しない (実験 1・2)。read / write の差は run ごとに符号まで変わり、cmac とは連動しない。製品の経路 (signing_only・read・write) に
  一貫した悪化は見えない。原因 (配置かどうか、計測の側か製品の側か) は分けていない。
  - 再提起するなら: master への push の Performance で read / write の悪化が続けて出たとき。安い切り分けの候補は、(a) Linux の container で 375c202 と 35fa0fd の
    release のテストバイナリを作り、`testSyntheticCMACScalingProfile` の内側のループの開始アドレスの alignment を objdump で比べる、
    (b) 375c202 の Sources に 35fa0fd の Tests だけを載せた版を 0xd49 で測る (差がテスト側から来るかを分ける)。
