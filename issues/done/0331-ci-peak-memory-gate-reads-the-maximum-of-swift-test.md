# 0331 (ci): Performance のメモリの gate が、転送のメモリの増え方を見ていない

起票日: 2026-12-23

出典: [0329](0329-retro-extract-domains-from-large-types-2026-12-23.md) の残課題を閉じる途中で見つけた。

## 概要

CI の Performance は、READ と WRITE の転送のメモリの最大 (`max_rss_kb`) が前の master より 20% を超えて増えると落とす。
ところがこの値は、`swift test` が計測の process を起こした時点までの、`swift test` の最大値 (約 130 MiB) から始まる。
計測の process が使うのは多くて 90 MiB ほどで、130 MiB を超えるまで値は動かない。
[004](004-ci-throughput-cpu-memory-regression-metrics.md) は、streaming の経路が内部で全体を持ってしまう退行も見つけるつもりで、メモリを測り始めた。今の gate は、この退行を通す。

読む値を計測の process 自身の最大値に替えるだけでは足りない。20% の幅では、同じ退行を通すことがある。

2026-12-25 に、前の master と比べるのをやめて直した。今の形は「対応方針」にある。上の説明と次の節は、直す前の状態。

## 起きていること (実測 2026-12-23)

`max_rss_kb` は `getrusage` の `ru_maxrss` (`SMBeePerformanceRegressionTests.swift` の `ResourceUsageSnapshot.current()`)。
Linux の `ru_maxrss` は、起こした側の process の値から始まることがある。
300 MB に触れた親が、何もしない子を起こす小さな C のプログラムで確かめた (kernel 6.18.35、glibc 2.39、Apple の container)。

| 起こし方 | 親の 300 MB | 子の `ru_maxrss` | 子の `VmHWM` (`/proc/self/status`) |
|---|---|---|---|
| `posix_spawn` | 起こす前に解放 | 308,000 KB | 1,148 KB |
| `posix_spawn` | 持ったまま | 308,392 KB | 1,148 KB |
| `fork` + `exec` | 起こす前に解放 | 628 KB | 1,148 KB |
| `fork` + `exec` | 持ったまま | 307,612 KB | 1,148 KB |

`posix_spawn` では親のそれまでの最大値から、`fork` では起こした時点の親の大きさから始まる。
`swift test` は計測の process を `posix_spawnp` で起こす (SwiftPM 6.2.4 の `AsyncProcess.launch`)。
macOS 27.0.1 では 4 通りとも引き継がない (親が約 302 MiB、子が約 1.6 MiB)。

### CI と同じ 13 本のテストでの値

CI と同じ filter のテスト 13 本を Release の 1 つの process で回し、その中で 2 つの値を読んだ (Linux の container、Swift 6.2.4。GitHub の runner ではない)。

- 計測の process が動き始めた時点の `ru_maxrss` は 123,372〜133,204 KiB だった。親の `swift test` の最大値は 123,776〜133,812 KiB で、ほぼ同じ。自分の `VmHWM` は 32,608 KiB 以下しかない
- 8 回とも、`ru_maxrss` は READ と WRITE が終わるまで変わらなかった
- テストの binary を bash から直接起こすと、`ru_maxrss` は 32,136 KiB から始まった。READ の後も `VmHWM` との差は 1 MiB に届かない

CI の値も、転送のメモリではなく `swift test` の最大値と読める。

- 40 本の run の 1,600 process のどれでも、最初の計測から最後まで値が変わらない
- 同じ 40 本で、build をした側の 1 組目だけ大きい (136,240〜160,356 KiB)。2 組目からは 132,232〜133,560 KiB で、run と commit が違ってもほとんど同じ
- 42 本で前の master との差を見ると、Swift のファイルを 2 個以上足した 4 本だけが +0.09〜+0.21% で、残る 38 本は ±0.082% に収まる

### 退行を作って確かめた

READ が受け取った chunk を、転送が終わるまで持つ形を 2 通り作った。1 回の転送は 8 MiB。値はどれも process 1 つのもの (gate は 20 組の中央値を比べる)。
どの形でも、1 回だけは READ の後に最大値を戻してから WRITE を測った。

| 形 | 測った回数 | READ の後の `ru_maxrss` (`swift test` から起こした回) | READ の後の `VmHWM` |
|---|---|---|---|
| 変える前 | 7 | 123,372〜133,096 KiB | 69,156〜69,872 KiB |
| chunk を配列に持つ | 3 | 133,148・133,204 KiB | 77,212〜86,224 KiB (+11〜+24%) |
| 8 MiB の buffer 1 つにためる | 3 | 132,848・132,972 KiB | 77,584〜86,524 KiB (+12〜+24%) |

- 今の値は増えないので、gate を通る
- `VmHWM` で比べても、20% を超えたのは 6 回のうち 4 回だけ (変える前の中央値 69,504 KiB と比べた)
- WRITE の後の `VmHWM` は、コードを変えない 7 回でも 73,308〜91,148 KiB と 24% 開いた
- 転送が終わっても持ち続ける形では、今の値も 1,707,720 KiB まで増え、テストの上限 (512 MiB) で落ちた

## 影響

- 今の gate が落とすのは、計測の process が約 156 MiB を超えたとき。上で測った最大 (変える前の 7 回で 73,308〜91,148 KiB) の 1.7 倍から 2.2 倍にあたる。
  転送のたびに少しずつ残る漏れは、積もってここに届けば落ちる
- 表の `max_rss_kb` に差が出ても、転送のメモリが増えたとは言えない。測り直すと、同じ向きの差がまた出うる
- `SMBeeNetworkPerformanceE2ETests` と `SMBeeSmallReadPerformanceE2ETests` の `client_max_rss_kib` も同じ値を読んでいた。読む所が無かったので、値ごと消した

## 対応方針

- 転送のメモリは、ふつうの unit test (`SMBTransferMemoryTests`) で見る。前の master とは比べない
- `max_rss_kb` を、前の master と比べる表・gate・`bin/ci/same-code-performance.jsonl` から外す。計測の log と artifact には残す
- 計測の process が 512 MiB に届くと落とす上限は残す
- 計測の process では、転送を全部流した後に残った量も見る。前の gate が落としていた漏れの一部は、unit test では見えない (「反証レビュー」の 2 周目)

### テストの形

- 64 MiB の READ (`withReadStream`) と WRITE (chunk を渡す `upload`) を、1 MiB ずつ、応答を作るだけの偽の transport に流す。要求と応答には署名する
- chunk を受け渡すたびに、malloc が貸し出している量を読む。転送の前からの増え方の最大が、32 MiB (payload の半分) に届いたら落とす。
  最後の chunk だけで読むと、全部を受け取ってから、渡しながら放す形を見落とす
- 転送が終わり、session がまだある間に 4 MiB 以上残っていても落とす。chunk の一部だけが残る漏れは、増え方の最大では見えない。
  session が消えた後に読むと、session が持ち続けた分も一緒に消えて見えない
- 配列を渡す `upload` も 1 回流し、転送の後の残りだけを見る。渡した配列が 64 MiB あるので、増え方の最大では見分けられない
- 偽の transport は、受信の配列が空になったら手放す (`SMBeeTestSupport.swift` の `takeFirst`)。手放さないと、READ の後に配列の容量が約 6 MiB 残る
- 応答に署名する偽の transport (`SMBResponseSigningTransport`) は、frame を 1 つずつまとめて読む。session が先に求める 4 byte ずつ読むと、READ が 30 秒で終わらない
- 同じ転送で呼び出し側が payload を全部持つと、32 MiB を超えることも確かめる。持ち方は、chunk のまま並べる形と、1 つの buffer につなげて最後の 1 つ手前で放す形の 2 通り。
  malloc は前者を arena から、後者を mmap で貸す。どちらかの読み方が壊れても、最大の代わりに最後の値を読んでも、テストは落ちる
- session だけが 64 MiB を持つ転送も流し、転送の後の残りが 32 MiB を超えることを確かめる。測る関数 (`growth`) が、session の消えた後に残りを読む形へ変わると、テストは落ちる。
  `growth` を通さずに読む形は、この対照では見つからない
- 読む値は、Linux では `malloc_info`、macOS では `malloc_zone_statistics`。`VmRSS` は使わない。前のテストが解放した分も process に残り、増え方を隠すため
- sanitizer は malloc を置き換えるので、読み込まれているときは skip する

### 計測の process での検査

Performance の計測 (`SMBeeResourcePerformanceTests`) は、署名つきの READ を 200 回、WRITE を 70 回流す。1 回ごとに session を作り直す。
計測の前と、全部の転送の後の malloc の量を比べ、4 MiB 以上多ければ落とす (`assertNothingStays`)。残った量は log に出る。
最後の session の後片付けは、10 秒まで待つ。待つ前の量にも 12 MiB の上限を置く。転送 1 回の 8 MiB に 4 MiB を足した量で、session 1 つでは届かない。
READ の要求は 25,600 個、WRITE は 8,960 個あるので、要求 1 つにつき READ では約 160 byte、WRITE では約 470 byte の漏れから見える。

### 見ないもの

- 転送の間だけの、32 MiB より小さい増え方。配列を渡す `upload` では、転送の間の増え方を見ない
- session と一緒に消える漏れのうち、1 回の転送で 4 MiB に届かないもの
- session より長く残る漏れのうち、計測の全部の転送を合わせても 4 MiB に届かないもの
- process で 1 度だけ確保して、最後まで残るもの。計測の前の試しの転送で確保が済むので、差に出ない
- session を手放すのが遅れる退行のうち、同時に残る session が 1 つまでのもの
- 暗号化・ソケット・手元のファイルを扱うコード

### 決めたこと (2026-12-24)

ユーザーの委任 (2026-12-24「決めて欲しいことは、 fableに相談の上それを決定していいよ」) により、Fable に相談して次の 3 つを決めた。

- 1 つの run の中で見て、上限を超えたら落とす。表示だけにすると、summary を読んだ人しか気づかない
- 先に unit test で試す。採る条件は、全部のテストを 1 つの process で回した中で 20 回ずつ測り、転送の全体を持つ形だけが 20 回とも上限を超えること
- `compare-resource-performance` の `METRICS` と `parse-resource-performance` の `RESOURCE_METRICS` は、1 つに寄せない。前者は比べる行の選択、後者は log に出るはずの値の検査で、中身も 3 つと 5 つに分かれた

`CLAUDE.md` は「緑にする目的でしきい値を緩めたり迂回したりしない」と決めている。`max_rss_kb` を gate から外すのは、転送のメモリを表していないから。緑にすることが目的ではない。

### 採らない案

- 値を計測の process 自身の最大値に替え、今の 20% で比べる: 上の表のとおり、退行を 6 回のうち 2 回見逃す。WRITE は、コードを変えなくても 24% 開く
- READ だけを、上限を 5〜10% に下げて比べる: WRITE を見なくなる
- Performance の job に step を足し、大小 2 つの payload で process の最大値の増え方を比べる: READ と WRITE を別の process で回す script と、走ったことの検査が要る。上のテストで見分けられたので要らない
- 転送の payload を大きくして今の比べ方を残す: workload が変わるので、変えた push は前の master と比べられない。変えないときの WRITE の開きも残る

### 前の決定との関係

- [052](052-perf-calibrate-resource-metrics-and-plan-optimization.md) の Phase 3 は、メモリの増え方を payload の倍率で判定するとした。上限を payload の半分に置いたので、これに沿う
- 今までの 20% は commit「ci(performance): fail material master regressions」(2026-07-23) で入った。理由を書いた issue は見つからない

## 確かめたこと (2026-12-24〜25)

「CPU N つ」は、container に渡した CPU 時間の上限 (`container run -c N`)。中から見える CPU は、それより 1 つ多い。

### 増え方の最大

64 MiB (65,536 KiB) の転送を、形ごとに 20 回ずつ測った。どちらも debug の build。

| 形 | Linux の container (KiB) | macOS 27 (KiB) |
|---|---|---|
| READ、変える前 | 5,098〜8,190 | 4,215〜4,264 |
| READ が chunk を配列に持つ | 68,651〜68,774 | 66,609〜66,663 |
| READ が 1 つの buffer にためる | 70,711〜70,847 | 70,773〜70,824 |
| READ が先に確保した buffer にためる | 70,706〜70,821 | 69,762〜69,816 |
| READ が全部を受け取ってから渡す | 65,608〜65,746 | 66,602〜66,656 |
| WRITE、変える前 | 6,165〜6,232 | 2,157〜2,191 |
| WRITE が chunk を配列に持つ | 69,715〜69,762 | 66,634〜66,701 |
| WRITE が全部を受け取ってから送る | 65,555〜65,573 | 66,588〜66,589 |

転送の後、session がまだある間に残っていた量も、同じ 20 回で読んだ。「8 分の 1」は、8 本に 1 本を持ち続ける形。

| 形 | Linux の container (KiB) | macOS 27 (KiB) |
|---|---|---|
| READ、変える前 | -56〜55 | 47〜98 |
| READ で session が chunk の 8 分の 1 を持つ | 8,237〜8,354 | 8,361〜8,418 |
| READ で process が終わるまで chunk の 8 分の 1 を持つ | 8,238〜8,357 | 8,362〜8,418 |
| READ で session が署名を確かめた応答の 8 分の 1 を持つ | 8,239〜8,364 | 8,360〜8,418 |
| WRITE、変える前 | 76〜88 | 73〜123 |
| WRITE で session が chunk の 8 分の 1 を持つ | 8,265〜8,305 | 8,390〜8,426 |
| WRITE で process が終わるまで chunk の 8 分の 1 を持つ | 8,268〜8,311 | 8,389〜8,421 |
| WRITE で session が署名した要求の 8 分の 1 を持つ | 8,270〜8,314 | 8,388〜8,422 |
| 配列を渡す WRITE、変える前 | 75〜88 | 71〜86 |
| 配列を渡す WRITE で session が署名した要求の 8 分の 1 を持つ | 8,264〜8,276 | 8,388〜8,418 |
| 配列を渡す WRITE で session が配列を持つ | 65,615〜65,623 | 66,632〜66,651 |

- 上限は、増え方が 32,768 KiB、残りが 4,096 KiB。どの形も 20 回とも分かれた
- Linux の「変える前」は、全部のテスト (1,655 本) を回す 1 つの process の中で測った。ほかは、このテストだけを回した
- 変える前の幅は、回数を増やすと広がる。Linux で 6 つの process を並べた 240 回では、READ が 10,299 KiB、WRITE が 6,303 KiB、残りが 163 KiB まで。
  Linux の CPU を 8 つに増やした 100 回では、READ が 10,277 KiB、WRITE が 6,350 KiB、残りが 197 KiB まで。
  macOS で 14 の process を並べた 840 回では、READ が 7,337 KiB、WRITE が 2,249 KiB、残りが 161 KiB まで
- macOS は手元の Mac で測った。XCTest が無いので、同じ名前の関数を持つ小さな module を代わりに置いた

### 計測の process に残った量

CI と同じ 13 本のテストを Release の 1 つの process で回した (Linux の container、CPU 4 つ)。漏れの形は 2 回ずつ。

| 漏れの形 | READ の後 (KiB) | WRITE の後 (KiB) | `max_rss_kb` (KiB) |
|---|---|---|---|
| 無し (13 回) | 285〜419 | 22〜114 | 123,820〜133,704 |
| 署名を確かめた応答の 8 本に 1 本 | 205,539・205,542 | 247・264 | 274,976〜289,732 |
| 要求 1 つにつき 4 KiB | 109,772・109,781 | 38,779・38,793 | 180,036〜241,252 |
| 要求 1 つにつき 512 byte | 15,241・15,270 | 5,446・5,483 | 123,916・133,692 |
| 要求の記録そのもの | 28,208・28,218 | 9,978・10,008 | 124,316〜133,796 |
| `upload(path:data:)` に渡した配列の 8 分の 1 | 269・393 | 71,557・71,567 | 123,916〜155,872 |
| CLOSE から 50 ms 長く、session を持つ (待つ前の量) | 7,741・24,358 | 24,103・32,539 | 123,844〜190,776 |
| CLOSE から 100 ms 長く、session を持つ (待つ前の量) | 41,027・41,058 | 66,009・66,009 | 123,896〜269,660 |

- 漏れの形は、どれも `assertNothingStays` が落とした。要求 1 つにつき 512 byte の形と、要求の記録の形では、`max_rss_kb` の増え方が 20% に届かない。`upload` の形は 20% の前後 (+20.2%・+25.8%)
- 「無し」の 13 回のうち 1 回は、READ の速さの下限 (400 MiB/s) で落ちた。同じ Mac で別の測定を重ねていた。残りの検査は 13 回とも通った
- 50 ms の形の 1 回目は、READ の後に session が 1 つしか残っておらず、WRITE の後の量で落ちた
- 漏れが無いコードを CPU 4 つで 14 回、CPU 1 つで 28 回測ると、READ の後が 322〜421 KiB、WRITE の後が 37〜108 KiB だった。CPU 1 つのうち 14 回は、busy loop を 4 本回しながら測った。その 14 回は READ の速さの下限で落ちたが、メモリの検査は通った
- push の後の [run 572](https://github.com/jiikko/swift-smbee/actions/runs/51649204402) (GitHub の Linux の runner、arm64) では、20 回とも READ の後が 260〜359 KiB、WRITE の後が 30〜41 KiB だった
- 残りが上限を超えて見えると、最後の session の後片付けを 10 秒まで待つ。漏れが無い 55 回は、どれも待たずに上限を下回った

### テスト

- 退行の形を 13 個当てると、どれもこのテストが落ちた (Linux の container と macOS)。転送の全体を持つ形が 6 つ、転送の後も持ち続ける形が 7 つ (上の 2 つの表)
- 読み方を 4 通りに壊しても落ちた (Linux)。いつも 0 を返す・mmap の分を足さない・最大の代わりに最後の値を読む・`growth` が残りを session の消えた後に読む、の 4 つ
- 偽の transport が受信の配列を手放さないと、変えないコードでも落ちる (Linux)。READ の後に約 6 MiB 残っていると読める
- CPU 1 つで、busy loop を 0 本・4 本・16 本回しながら、30 回・14 回・5 回ずつ繰り返した。どれも最後まで終わり、テストは通った。
  増え方は READ が 7,199 KiB、WRITE が 6,264 KiB、残りは 204 KiB まで
- 全部のテスト (1,655 本) を 3 回回し、3 回とも通った (Linux、debug の build)。このテストの所要は 1 回 0.88〜0.89 秒
- AddressSanitizer の下では skip し、理由が出る
- 命令の数の比較 (`bin/linux-test instructions`) も、計測の検査を足した形で最後まで動いた。差は READ が -0.008%、WRITE が -0.007%

### gate

成功した master の push 73 本 (run 388〜570) の artifact で、メモリの 2 行を外す前と後を比べた。

- gate が落とす run は、外す前と後のどちらでも 0 本
- `p < 0.05` の行がある run は 30 本から 28 本に減った。コードが両側で同じ 16 本では、5 本から 6 本に増えた。比べる行が 8 から 6 に減り、Holm の補正が緩くなるため
- 読み取りの速さの差の最大は、コードが同じ 16 本で 3.45% のまま

## 反証レビュー (2026-12-24〜25、opus)

### 1 周目

指摘は 4 件 (P2 1・P3 3) で、全部直した。1 つ目の直しは足りていなかった (2 周目)。

| 指摘 | 扱い |
|---|---|
| 転送のたびに少しずつ残る漏れを、どの検査も落とさなくなった (P2)。READ の chunk の 8 本に 1 本を残すと、前の gate は中央値 274,908 KiB (+106.2%) で落とし、新しい gate とテストは通した | テストで、転送の後に残った量も見る |
| 読み方を壊しても、テストが通る所が 2 つある (mmap の分・最大を取る所)。対照が、chunk を最後まで並べる形しか無かった | 1 つの buffer につなげる対照を足した |
| WRITE の増え方の表が、今のテストと違う読み方で測った値だった | 今の形で測り直した |
| `Limits:` の文と、user CPU の行を壊しても、`test-performance-scripts` が落ちない | 検査を足した |

壊しても落ちないが、検査を足さなかったもの

- Linux の `malloc_info` の `fast` の分を引かない、転送の前の量を 0 とする: どちらも、貸し出している量を多く数える。退行を見逃す向きには働かない
- 上限を 64 MiB に緩める: 全部を持つ 6 つの形は、それでも落ちる
- `sanitizerIsLoaded()` がいつも true を返す: テストが skip になる。unit test の skip の本数を見る検査は無い

採らない案

- 計測の process の 512 MiB の上限を下げて、漏れを落とす: `docs/performance-resource-baseline.md` の表に、最大 278,964 KiB の記録がある

壊せなかった点

- 別の thread の arena・大きな配列の伸び・先に確保する形でも、全部を持てば上限を超える
- 受け手が遅いときに READ がためこむ形と、WRITE の先読みは、`SMBReadPipelineTests` と `SMBWritePipelineTests` が落とす

### 2 周目 (1 周目の後の全体)

指摘は 6 件 (P1 1・P2 2・P3 3)。5 件を直し、1 件はそのままにした。変えないコードで落ちる条件は見つからなかった。

| 指摘 | 扱い |
|---|---|
| session が payload を持ち続ける漏れを、テストが通す (P1)。残りを session が消えた後に読んでいた。READ の chunk の 4 本に 1 本 (1 回の転送で 16 MiB) を session が持っても、残りは 154 KiB と読め、全部のテストが通った | session がまだある間に読む。偽の transport の配列は、空になったら手放す |
| `docs/testing.md` とこの issue の「転送の後に 4 MiB 以上残ると落ちる」が、上の漏れも落とすと読める (P2) | 読む時点と、見えない漏れを書いた |
| 前の gate が落としていた漏れのうち 2 種類を、どの検査も落とさない (P2)。署名を確かめた応答の 8 本に 1 本を残す形 (+105.9%・+116.9%) と、要求 1 つにつき 4 KiB を残す形 (+35.1%・+95.6%) | 計測の process でも、転送の後に残った量を見る |
| `summarize-resource-baseline` が READ の user CPU の行を落としても、`test-performance-scripts` が落ちない (P3) | 並ぶ指標の名前を全部照らす |
| 増え方の表の幅が、回数を増やすと広がる (P3) | 回数を増やしたときの値も書いた |
| `docs/agent-performance-verification.md` の、性能に関わる変更の一覧に memory が残っている (P3) | そのまま。計測の process が漏れを見るようになったので、一覧は合っている |

採らない案

- 同じ session で 2 回流し、2 回目の後の増え方を見る: 偽の transport の配列の容量は 2 回目で伸びることがあり、漏れが無くても落ちうる
- `max_rss_kb` を gate に戻す: 上の漏れのうち、要求 1 つにつき 512 byte の形と、要求の記録の形を落とさない

壊せなかった点 (直す前の形で回した)

- 変えないコードは、macOS で 28 の process を並べた 1,680 回、Linux で 12 の process を並べた 1,200 回、CPU 1 つの 100 回のどれでも落ちない
- 計測の script をわざと 10 通りに壊すと、9 通りは落ちた。残る 1 通りが、上の user CPU の行

確かめていないもの: 27 以外の macOS、2.39 以外の glibc

この変更と関係の無い観測: CPU 1 つで全部のテストを回した 1 回で、`SMBReadPipelineTests.testUploadResumeComparesTheRemotePrefixWithPipelinedReads` が
3 秒の待ちの時間切れで落ちた。変更の前のコードでは、同じ条件で回していない。

### 3 周目 (2 周目の後の差分)

指摘は 6 件 (P2 2・P3 4) で、全部直した。変えないコードで落ちる条件は、この周でも見つからなかった。

| 指摘 | 扱い |
|---|---|
| 署名つきの経路と、配列を渡す `upload` では、session が payload を全部持ち続けても、どの検査も落ちない (P2)。署名を確かめた応答・署名した要求・渡した配列のどれを溜めても、全部のテストと計測が通った。この issue と `docs/testing.md` は、落ちると読める書き方だった | テストの要求と応答に署名し、配列を渡す `upload` を足した |
| session を手放すのが遅れる退行を、`assertNothingStays` の 10 秒の待ちが隠す (P2)。CLOSE から 100 ms 長く持つ形では、WRITE の `max_rss_kb` が 278,848〜307,296 KiB (+108〜+130%) に増えても通った。前の gate は落としていた | 待つ前の量にも、12 MiB の上限を置いた |
| process で 1 度だけ確保して残る 100 MiB を、どの検査も落とさない (P3) | 「見ないもの」に書いた。転送のたびに使うメモリではない |
| `test_compare_history` が、2 周目の直しで 2 通りの壊し方を見逃すようになった (P3)。CPU の行が 1 回目の process だけを読む形と、表の外に `max_rss_kb` を出す形 | 並ぶ 8 行を値まで照らし、`max_rss_kb` の名前は出力の全体で探す。前から見逃していた 4 通りを含めて、11 通りの壊し方が落ちる |
| 「`max_rss_kb` が 20% を超えて増えるのは 2 つだけ」が言い過ぎ (P3)。`upload` の形は +20.2%・+25.8% だった | 文を直した |
| 受信の配列に残る量の丸めが違う (P3) | 測り直した値に替えた |

壊せなかった点

- 変えないコードは、malloc の設定 (arena の数・mmap のしきい値・tcache の大きさなど) を変えても、計測とテストを通る
- 全部のテストを `--parallel` か `--enable-code-coverage` で回しても通る
- 計測の READ を 1,000 回・2,000 回に増やしても、残りは 694 KiB までで、伸び続けない

### 4 周目 (3 周目の後の差分)

指摘は 4 件 (どれも P3) で、全部直した。変えないコードで落ちる条件は、この周でも見つからなかった。

| 指摘 | 扱い |
|---|---|
| 転送の後の残りを読む所に、対照が無い。session が消えた後に読む形へ変えると、session が持ち続ける漏れを通し、テストも落ちない | session だけが 64 MiB を持つ対照を足した |
| 「12 MiB 以上なら、待たずに落とす」と書いていた。落とすのは合っているが、後片付けは 10 秒まで待つ | 文を直した |
| `test_compare_history` の 2 回の run は値が同じなので、統計の計算を 7 通りに壊しても通る。この変更の前からの穴 | 値の違う 4 回分を足した。7 通りとも落ちる (並びは 5 周目で直した) |
| 「busy loop を回しながら 30 回・44 回・5 回ずつ繰り返した」が、テストの 120 秒の監視 (013) で止まった run に触れていない | 最後まで終わる回数で測り直した |

壊せなかった点

- 計測の process で、転送が返った直後の量を毎回読んだ。負荷なし・busy loop 4〜16 本・6 つの process の並列の 9,720 回で、READ が 551 KiB、WRITE が 187 KiB まで。12 MiB には遠い
- 受け手や応答を遅くした形と、応答をまとめて返す形の 360 回でも、テストの増え方は 6,258 KiB、残りは 140 KiB まで
- 応答に署名する偽の transport に乱数の stream を 60,000 本読ませると、読み方を変える前と同じ frame を返した。違うのは、壊れた長さの後も読み続けたときだけ。session はそこで止まる
- `summarize-resource-baseline` を 34 通りに壊した。前の検査だけが落とす形は無い。並ぶ 8 行の外 (見出しの行・生の値の節・process の節など) の 15 通りは、前の検査も今の検査も通す

### 5 周目 (4 周目の後の差分)

指摘は 3 件 (どれも P3) で、全部直した。変えないコードで落ちる条件は、この周でも見つからなかった。
この周で直したのは、値の並びと文だけ。もう 1 周は回していない。

| 指摘 | 扱い |
|---|---|
| 「残りを session が消えた後に読む形へ変えると、テストは落ちる」が言い過ぎ。測る関数の外で読む形は通る | 文を直した |
| `test_compare_history` に足した 4 回分は、最初の値が最小だった。最小の代わりに最初の値を返す壊し方が通る | 最初と最後の値が、どの統計とも違う並びにした |
| 「CPU を 1 つに絞り、同じ CPU で」が実際と違う。絞ったのは CPU 時間で、CPU は 2 つ見えていた | 文を直した。`taskset` で本当に 1 つに絞った 30 回も通った |

壊せなかった点

- malloc の設定を 9 通りに変えた形と、Release の build の 3 回でも、変えないコードは通る
- warning の handler を持つ session でも、転送の経路は変わらない。session で handler を使うのは `SMBSessionDiagnostics` だけで、有無による分岐は無い
- 統計を別の 24 通りに壊すと、21 通りは落ちた。通る 3 通りは、`N` に run の数を混ぜるなどの作為的な形

## 受け入れ条件

起票のときは、GitHub の runner で 20 回ずつ測ると書いていた。採る形が unit test に変わったので、次の形に直した。

- [x] READ と WRITE のそれぞれで、転送の全体を持つ形に変えると、20 回とも上限を超える (Linux の container と macOS)
- [x] コードを変えていないときは、20 回で 1 回も上限を超えない (同じ)
- [x] session が持ち続ける漏れと、計測の process に残り続ける漏れも落ちる (2 周目の反証で足した条件)。前者は、署名つきの経路と、配列を渡す `upload` でも落ちる (3 周目で足した条件)
- [x] `max_rss_kb` を転送のメモリとして読む所が、表・説明・文書に残っていない
- [x] push の後の Test の job で、Linux と macOS のどちらでもこのテストが通る ([run](https://github.com/jiikko/swift-smbee/actions/runs/51649204368)。macOS は 26 と 15)
- [x] push の後の Performance の job の log で、計測の process に残った量が、どの組でも上限より十分に小さい (上限 4 MiB に対して 359 KiB まで)

## 確かめていないこと

- GitHub の runner での増え方の幅。テストは値を log に出さないので、通ったことしか分からない
- `VmHWM` で、WRITE の値が 24% 開く理由

## 関連

- [004](004-ci-throughput-cpu-memory-regression-metrics.md): メモリを測り始めた issue
- [052](052-perf-calibrate-resource-metrics-and-plan-optimization.md): `max_rss_kb` を「XCTest process 全体の peak」と書き、payload の倍率で見ると決めた issue。親の値から始まることには触れていない
- [205](205-perf-decode-path-allocates-and-copies-per-field.md): 192 MiB を全部メモリに読む形で、最大値の増え方を測った issue
- [056](056-ci-perf-history-comparison.md): 前の master と比べ始めた issue
- [0332](0332-refactor-extract-handshake-directory-transfer-and-upload.md): メモリの行の差を記録した issue
