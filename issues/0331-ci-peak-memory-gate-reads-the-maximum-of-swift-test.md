# 0331 (ci): Performance のメモリの gate が、転送のメモリの増え方を見ていない

起票日: 2026-12-23

出典: [0329](done/0329-retro-extract-domains-from-large-types-2026-12-23.md) の残課題を閉じる途中で見つけた。

## 概要

CI の Performance は、READ と WRITE の転送のメモリの最大 (`max_rss_kb`) が前の master より 20% を超えて増えると落とす。
ところがこの値は、`swift test` が計測の process を起こした時点までの、`swift test` の最大値 (約 130 MiB) から始まる。
計測の process が使うのは多くて 90 MiB ほどなので、転送のメモリが増えても値は動かない。
[004](done/004-ci-throughput-cpu-memory-regression-metrics.md) は、streaming の経路が内部で全体を持ってしまう退行も見つけるつもりで、メモリを測り始めた。今の gate は、この退行を通す。

読む値を計測の process 自身の最大値に替えるだけでは足りない。20% の幅では、同じ退行を通すことがある。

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

- 今の gate が落とすのは、計測の process が約 156 MiB を超えたとき。上で測った最大 (変える前の 7 回で 73,308〜91,148 KiB) の 1.7 倍から 2.2 倍にあたる
- 表の `max_rss_kb` に差が出ても、転送のメモリが増えたとは言えない。測り直すと、同じ向きの差がまた出うる
- `SMBeeNetworkPerformanceE2ETests` と `SMBeeSmallReadPerformanceE2ETests` の `client_max_rss_kib` も同じ値を読む。こちらは gate には使っていない

## 対応方針

**メモリは、前の master と比べずに、1 つの run の中で見る。** 1 つの process で小さい payload と大きい payload を順に転送し、その process 自身の最大値が増えた量に上限を置く。
[052](done/052-perf-calibrate-resource-metrics-and-plan-optimization.md) の Phase 3 も「growth proxyはpayload倍率に対するscalingで判定する」と決めている。

転送の全体を持つ形では、payload の差に近い量が増える。[205](done/205-perf-decode-path-allocates-and-copies-per-field.md) は、192 MiB (196,608 KiB) のファイルを全部メモリに読んで測った (2026-12-09、Linux の release、4 回ずつ)。

| 全体を持つ形 | 増えた最大値 | payload との比 |
|---|---|---|
| 倍々に伸びる配列に足す | 200,140〜200,288 KiB | 1.02 |
| 読む長さを先に予約する (今の `SMBClient.readAll`) | 130,576〜130,640 KiB | 0.66 |

比が 0.66 の形もあるので、上限は payload の差の 6 割より下に置く。0.66 になった理由は確かめていない。

- 読む値: Linux は `/proc/self/status` の `VmHWM`、macOS は今の `ru_maxrss`。`VmHWM` は、後で読むと 0.5 MiB ほど小さいことがあった
- process: 最大値は下がらないので、READ と WRITE を別の process で測る。`/proc/self/clear_refs` へ `5` を書くと最大値は戻るが、それでも分けられなかった。
  READ が chunk を配列に持つ形では、戻した回の WRITE の後が 99,140 KiB になった (変える前の最大は 91,148 KiB。戻して測ったのは 1 回)
- READ の準備: 今の `measureRead` は、転送の前に応答を全部作って持つ。応答を読むときに作る transport が要る。
  1 本の転送が同時に出す READ は 4 つ、合わせて 4 MiB までなので (`SMBTransferWindow`)、小さい payload はそれより大きくする
- WRITE の準備: 今の `measureWriteSample` は、送る配列と、送った全部の写しを持つ。写しを残さない指定 (`retainOutbound: false`) と、chunk を渡す `upload` を使う
- payload の差: WRITE の後の値は、コードを変えなくても process どうしで 17,840 KiB 開いた。差はこれより十分大きくする
- 上限: コードを変えないときの最大と、全体を持つ形の最小の間に置く。両方を測ってから決める

**今の `max_rss_kb` の行は表と gate から外す。** テストが出す行と `parse-resource-performance` は変えない。行を消すと今の側の log が、parser から外すと前の master の log が、そこで止まる。

### どこで回すか

- job `resource-performance` に、20 組の計測の後の step を 1 つ足す。今の側の build をそのまま使い、前の master の側では回さない。
  build は container の中で作ったものなので、step も同じ image と同じ mount の container で回す
- テストは新しい class に置く。今の filter (`SMBee(PerformanceRegression|ResourcePerformance)Tests`) に当たらない名前を付ける。当たると、今の側の計測だけテストが増える
- step は新しい script で起こす。今の 2 つ (`run-resource-performance`・`resource-performance-container`) は、filter・log の置き場・container へ渡す環境変数が決まっている。
  書き換えると `performance-build-marker` の `build_inputs` が変わり、前の master の側を 1 回 build し直す
- script は READ のテストと WRITE のテストを、別の `swift test -c release --skip-build` で 1 本ずつ起こす
- 出力は別の log に書き、artifact に入れる。`parse-resource-performance` は、知らない `PERF_` の行を見つけると止まる。
  `PERF_ENV cpu_model` の行は出さない。`verify-agent-performance` は、job の log にこの行がちょうど 2 つあることを確かめる
- `make test` では全部のテストが 1 つの process で走り、値に意味が無い。step の渡す環境変数が無ければ skip する
- **走ったことを確かめる。** テストが skip しても、filter がどのテストにも当たらなくても、`swift test` は成功する。step の最後で `bin/ci/require-xctest-passed` に 2 つのテストの名前を渡す。
  `verify-agent-performance` には、必須の step の名前と、同じ検査を足す。job `samba-network-performance` が同じ形。その検査があることは `test-agent-verifiers` でも確かめる
- 台本を小さい payload で 1 回流すテストを、skip しない形で置く。置かないと、台本がコードとずれても push の後の Performance まで分からない (`testResourceScriptsMatchTheClientRequestSequence` を足した理由と同じ)

### 今の比べ方のまま直す案を採らない理由

- `docs/testing.md` は、比べる fixture (`PerformanceInMemoryTransport`) を前の master と同じ条件に保つと決めている。
  `size_mib` か `iterations` を変えると、その push だけは workload が違うので gate が止まる。2026-10-02 と 2026-12-05 に 1 回ずつ行った (`docs/performance-resource-baseline.md` の同じ日付の節)
- 今の 8 MiB の転送では、20% の幅で見分けられない。WRITE は、コードを変えなくても 24% 開く
- READ だけでよければ、値を `VmHWM` に替えて READ の上限を 5〜10% へ下げるのが一番小さい。READ の変える前の幅は 1.0%、退行の増え方は最小でも 11% だった。下の選択肢に入れた

### 同じ変更で直す所

`max_rss_kb`・`RSS`・`Process peak` で `bin/ci`・`docs`・`todo2.md`・`Tests` を探す。主なものは次のとおり。

- `compare-resource-performance`: メモリの 2 行・1 組目を除く処理・上限を書いた文
- `publish-resource-performance-summary`: Memory の行・読み方の説明・「Process-wide memory and CI cost」の節。この節が出す `< 512 MiB` の判定を残すかも決める
- `summarize-resource-baseline`: `max_rss_kb` を並べる表
- `test-performance-scripts`: 上の表示と、1 組目を除くことを固定しているテスト
- `bin/ci/same-code-performance.jsonl` のメモリの値
- `docs/testing.md`・`docs/performance-resource-baseline.md`・`todo2.md`。新しい検査は、`docs/agent-performance-verification.md` の一覧と `CLAUDE.md` の「push後のCI確認」にも足す
- gate の補正。メモリの 2 行を外すと、Holm の補正に入る行が 8 から 6 に減り、速さと CPU の補正後の p が小さくなる。`docs/testing.md` の「8 行のどこかでは 3 回に 1 回ほど」も変わる
- `SMBeeNetworkPerformanceE2ETests` と `SMBeeSmallReadPerformanceE2ETests` の `client_max_rss_kib`

## 決めたこと (2026-12-24)

ユーザーの委任 (2026-12-24「決めて欲しいことは、 fableに相談の上それを決定していいよ」) により、Fable に相談して決めた。

- 採るのは、下の表の 1 行目。1 つの run の中で見て、上限を超えたら落とす
- 形は、上の「どこで回すか」より小さい案を先に試す。新しい step・script・必須の step の検査まで足すのは、退行 1 種を止めるには重い
  - 小さい案: ふつうの unit test で、chunk を受け取るたびに「今の」使用量を読む。転送の前からの増え方の最大が、payload の 6 割より下に置いた上限を超えたら落とす。
    最後の chunk だけで読むと、全部を受け取ってから、渡しながら放す形を見落とす
  - 読むのは、malloc が今貸し出している量。Linux は `mallinfo2`、macOS は `malloc_zone_statistics`。
    `VmRSS` は使わない。前のテストが解放した分が process に残っていて、増え方を隠す。どちらの値で見分けられるかは、まだ測っていない
  - 採る条件: 全部のテストを 1 つの process で回した中で、READ と WRITE のそれぞれを 20 回測る。転送の全体を持つ形に変えると 20 回とも落ち、変えなければ 1 回も落ちない。READ は「退行を作って確かめた」の 2 つの形で見る
  - この案では、落ちるのは Performance でなく Test の job になる。受け入れ条件の 3 つ目 (2 つのテストの名前で、走ったかを見る) は、ほかの unit test と同じ扱いにして外す
  - 見分けられなければ、「どこで回すか」の設計に戻る
- `max_rss_kb` の行を gate から外すのは、代わりの検査を入れる変更の中で行う
- 始めるのは [0343](0343-ci-performance-can-compare-with-an-old-commit.md) の後。メモリの行を外すと補正の値が変わるので、比べる相手が確かになってから表を読む
- `compare-resource-performance` の `METRICS` と `parse-resource-performance` の `RESOURCE_METRICS` は、1 つに寄せない。
  前者は比べる行の選択、後者は log に出るはずの値の検査で、役割が違う。メモリの行を gate から外すと、中身も 3 つと 5 つに分かれる

### 比べた選択肢

転送のメモリの増えすぎを、どう検査するか。今の検査が落ちるのは、計測の process が約 156 MiB を超えたときだけ。どれを選んでも、テストの上限 (512 MiB) は残る。

| 選ぶもの | 起きること | 失うもの |
|---|---|---|
| 1 つの run の中で見て、上限を超えたら落とす (推奨) | 転送の全体を持つ退行を push すると、Performance の job が落ちる。見るのは `withReadStream` と、chunk を渡す `upload` の経路 | 次の 2 つでは、process が 156 MiB を超えても落ちなくなる。payload に比例しない増え方 (固定の大きさの buffer など) と、新しいテストが通らない経路。上限が狭いと、コードを変えていない push も落ちる。落ちた push は、次の push の比べる相手にならない |
| 1 つの run の中で見て、表示だけにする | 増えても job は成功する。summary を読んだ人だけが気づく | メモリで落ちるのは、512 MiB を超えたときだけになる |
| READ だけを、今の比べ方で見る | 値を計測の process 自身の最大値に替え、READ の上限を 5〜10% に下げる。READ は、payload に比例しない増え方でも落ちる。WRITE の行は gate から外す。テストは足さない | WRITE の転送で process が 156 MiB を超えても、落ちなくなる。runner の揺れが上限より大きいと、コードを変えていない push も落ちる (READ の幅 1.0% は手元の container で測った値)。替える push の 1 本だけは、前の master と値の意味が違うので比べられない |

前の決定との関係

- 052 の Phase 3 は、メモリの上限を CI を落とす条件の候補に入れ、増え方は payload の倍率で判定するとした。「成功判定」には「同一commit 20 runでguardrail false positiveが0」と「根拠なくCI failure条件へ昇格しない」がある。
  落とすなら、根拠は受け入れ条件の 20 回になる
- `docs/performance-resource-baseline.md` の「Guardrail decision」がメモリで落とす条件にしたのは、process の絶対の上限 (`< 512 MiB`) だけ。増え方の上限は決めていない
- 056 の「比較結果は failure 条件や guardrail に使わず」は、前の master と比べた結果の話。1 つの run の中で見る案には当たらない
- 今の 20% は commit「ci(performance): fail material master regressions」(2026-07-23) で入った。理由を書いた issue は見つからない。`todo2.md` は 20% を前提に書いている
- `CLAUDE.md` は「緑にする目的でしきい値を緩めたり迂回したりしない」と決めている。`max_rss_kb` を gate から外すのは、転送のメモリを表していないから。緑にすることが目的ではない

## 受け入れ条件

「1 つの run の中で見て、落とす」を選んだときのもの。

- [ ] READ と WRITE のそれぞれで、転送の全体を持つ形に変えると、20 回測って 20 回とも上限を超える (GitHub の runner)
- [ ] コードを変えていないときは、20 回測って 1 回も上限を超えない (GitHub の runner)
- [ ] 2 つのテストのどちらかが走らないと、job が落ちる
- [ ] `max_rss_kb` を転送のメモリとして読む所が、表・説明・文書に残っていない

20 回は、1 つの run の中で process を 20 回起こせばよい。052 の 20 回も、1 つの run の中で測った。
log は process ごとに分け、1 つが落ちても次へ進める。`require-xctest-passed` は、1 つの log の中で同じテストが 2 回通っても落ちる。

## 確かめていないこと

- GitHub の runner での、計測の process 自身の最大値とその揺れ。引き継ぎが CI でも起きていることは、上の CI の値から読んだ
- 大きい payload の増え方は、205 の 192 MiB の READ だけ。今のコードでは測っていない
- WRITE が転送の全体を持つ形。作って測ったのは READ だけで、WRITE の値が 24% 開く理由も分かっていない

## 関連

- [004](done/004-ci-throughput-cpu-memory-regression-metrics.md): メモリを測り始めた issue
- [052](done/052-perf-calibrate-resource-metrics-and-plan-optimization.md): `max_rss_kb` を「XCTest process 全体の peak」と書き、payload の倍率で見ると決めた issue。親の値から始まることには触れていない
- [205](done/205-perf-decode-path-allocates-and-copies-per-field.md): 192 MiB を全部メモリに読む形で、最大値の増え方を測った issue
- [056](done/056-ci-perf-history-comparison.md): 前の master と比べ始めた issue
- [0332](done/0332-refactor-extract-handshake-directory-transfer-and-upload.md): メモリの行の差を記録した issue
