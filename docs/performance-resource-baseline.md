# SMBee resource performance baseline

基準run: https://github.com/jiikko/swift-smbee/actions/runs/29155604555

- commit: `4faea896f7a312b6c7173a0adb2f27a7398b14be`
- Swift image: `swift:6.2`
- runner: `Linux/X64` (GitHub-hosted `ubuntu-latest`)
- baseline invocations: 20
- raw samples: 200 (read 100 / write 100)
- read workload: 160 MiB/sample (8 MiB × 20 transfer intervals)
- write workload: 8 MiB/sample

この基準 run の後、Performance の job は `ubuntu-24.04-arm` に移り、workload は下の日付つきの節のとおり変わった
（今は read 8 MiB × 40・write 8 MiB × 14 iteration。`SMBeeResourcePerformanceTests` の `readIterationsPerSample` / `writeIterationsPerSample`）。

測定用 Swift image は、リポジトリ直下の `.swift-image-digest` に manifest list digest を固定している（`<Swift のバージョン> sha256:…` の形。
書いたバージョンが `.swift-version` と違うと `bin/ci/swift-image` が落ちる。issue 232）。
`.swift-version` を変更した時、または意図的に測定 image を更新したい時は、
`bin/ci/update-swift-image-digest` を実行し、表示された old/new digest と差分を確認する。
`.swift-version` を変えたら、workflow に直に書いた Swift のバージョンも同じ commit で変える（`bin/ci/check-swift-version-pins`。docs/testing.md）。

Network RTT studyはActionsの`Network performance study`を`workflow_dispatch`し、`experiment=profiles`と
`rtt_levels=0,5,20`を指定すると、各profileの同じrunner上で追加RTT 0 / 5 / 20 msを測定する（対象はこの3値のsubset、既定は`0`）。
0 msだけの既定条件ではshaping用の`tc` / `ip` / `modprobe`を実行しない。既存のRTT shaping stateが残るzero-only runは、状態を消さず測定前に失敗するため、新しいSamba container/output directoryを使うか、前回stateを明示的にclearする。非ゼロ条件では対象netnsのnetlink情報とhost側の相互veth peerを確認し、Samba container IPの内部port 445へ直接接続してTCP確立後に15回のSMB2 NEGOTIATE request / responseを計時する。`SMBEE_E2E_PORT`はhostで公開するport、backend portはcontainer内のSamba port 445として扱う。校正probeのflower filterはcounterを取りながら分類を続け、実測と同じpref 1000 matchallからIFBへredirectする。各probe tuple専用の両方向filter counterと、構造化読み戻しによるIFB netem delay / ingress redirect先を照合し、各armの前後にもcontainer世代、netns inode、peer、shaper状態を再確認する。計測値が許容差を外れる、またはprobeに対応するpacket counterが不足する場合はsampleを採用せずjobを失敗させ、`network-shape.jsonl`と`network-shape.log`に条件・観測値・qdisc診断を残す。summaryは`Added RTT`ごとに集計する。

RTT guardの脅威モデルは、このscript自身の誤設定とSamba containerの再起動・差し替えから測定を守ること。arm実行中に外部プロセスが`tc`を変更して途中で元に戻すケースは検出対象外とする。GitHub-hosted runnerでは、このworkflow以外に`tc`を変更する主体はいない前提を置く。

## Resource log contract (version 1)

`bin/ci/run-resource-performance` のログは `bin/ci/parse-resource-performance` が検証する。
各 `PERF_BASELINE_RUN run=N total=M` の後、resource 測定テスト開始時に
`PERF_FORMAT version=1` を出力する（resource operation ごとに1回）。必須行は
`PERF_RESOURCE_SAMPLE` と `PERF_RESOURCE` で、`read_stream` と `write_stream` の各 operation に
ついて、sample 数が対応する `PERF_RESOURCE ... runs=` と一致し、5つの resource metric が揃う必要がある。
各 operation の全 `assertAndPrint` 完了後に `PERF_RUN_COMPLETE operation=<operation>` を出力する。
baseline run は1から連続し、重複や欠落は失敗扱いとする。

`PERF_ENV`、`PERF_BUILD_CACHE`、`PERF_METRIC`、`PERF_WRITE_PROFILE`、
`PERF_CMAC_SCALING_SAMPLE` / `PERF_CMAC_SCALING`、`Maximum resident set size (kbytes):` は任意行だが、
存在する場合も数値とフィールドを parser が検証する。未知の `PERF_*` 行、必須フィールド欠落、
形式 version 不一致、完了 marker 欠落は解析失敗となる。throughput、user CPU、max RSS が 0 のときも
解析失敗となる（今の側の user CPU か、比べる側の throughput が 0 だと、gate は改善と読んで通す）。artifact と job summary はこの共通 parser
の検証済み JSONL のみを利用する。`PERF_ENV <key> <自由テキスト>` の key は
`swift_version`、`kernel`、`cpu_model`、`cpu_count` に限定し、key の重複は解析失敗となる。
job summary の先頭には commit、Swift image、image digest、GitHub run ID/attempt、Swift version 全文、
kernel、CPU、runner、baseline run 数、operation 別 raw sample 数、build cache exact hit と、metric ごとの
代表値／分布（MAD・min–max・N）が表示される。

`Performance evaluation at a glance`ではRead I/O、Write I/O、CPU efficiency、memory、AES-CMAC signing、
payload scaling、measurement confidenceを独立して評価する。各行はstatusだけでなく、そのrunの根拠値と
「何が強化済みか／何がObserve-onlyか／次に何を測るか」を表示する。通常pushの1 invocationはhealth snapshot
として`Provisional`、5 invocation以上は`Baseline-backed`とし、catastrophic floorを改善目標とは扱わない。

parser は検証済みの summary 行と write profile 行から、producer のログには現れない派生行も JSONL に追加する。
これらはログ形式 version 1 の producer 契約を変更しない parser 生成データである。

- `{"type":"derived","baseline_run":N,"operation":...}` は、summary の user/system CPU median を
  operation の `size_mib`（`PERF_RESOURCE_SAMPLE` の `total_size_mib`）で割った user/system CPU ms/MiB と、
  user + system CPU median を `sample_elapsed_ms` median で割った CPU utilization（比率）を持つ。
  workload または elapsed の分母が 0 または欠落する場合、該当値は JSON `null` となり、job summary では `n/a` と表示する。
  read と write は sample あたりの量が異なる（今は read 320 MiB・write 112 MiB）ため、ms/MiB を operation 間で直接比較しない。
- `{"type":"derived_stage","baseline_run":N,"stage":...}` は、同一 baseline の
  `PERF_WRITE_PROFILE` の `median_ms` を `full_synthetic` の `median_ms` で割った比率を持つ。
  `full_synthetic` がない場合はこの派生行を出力しない。分母が 0、またはpipeline外の比較用
  `pure_swift_signing_only`では比率をJSON `null`とする。

CPU efficiency と write stage の比率は Observe-only であり、guardrail の判定、workflow の exit status、
既存の throughput/RSS 判定を変更しない。

CMAC scalingは4 / 8 / 16 MiBの各payloadについて、1 sampleが512 MiBの署名処理になるようiterationを
調整する。sample raw値とinvocation内medianをartifactへ保存し、current RSSは署名区間の直前・直後、
max RSSはprocess lifetime high-waterとして区別する。いずれもObserve-onlyである。resource workloadの
`size_mib`は全iterationの合計であり、Summaryは`MiB/iteration × iterations/sample × samples`に分解して表示する。

## Per-invocation representative metrics

各invocationは5 raw samplesのmedianを代表値とする。次の表は20代表値の分布。

| Metric | N | Median | p10 | p90 | MAD | CV | Min | Max |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `read_stream.max_rss_kb` | 20 | 128480.000 | 124981.200 | 131691.200 | 316.000 | 0.2415 | 124668.000 | 278964.000 |
| `read_stream.sample_elapsed_ms` | 20 | 283.340 | 278.704 | 295.179 | 2.833 | 0.0348 | 267.460 | 314.630 |
| `read_stream.system_cpu_ms` | 20 | 28.170 | 24.929 | 34.139 | 1.440 | 0.1188 | 24.399 | 37.672 |
| `read_stream.throughput_mib_s` | 20 | 564.693 | 542.146 | 574.090 | 5.703 | 0.0332 | 508.534 | 598.221 |
| `read_stream.user_cpu_ms` | 20 | 306.918 | 300.677 | 321.635 | 3.451 | 0.0365 | 293.463 | 344.745 |
| `write_stream.max_rss_kb` | 20 | 128480.000 | 124981.200 | 131691.200 | 316.000 | 0.2415 | 124668.000 | 278964.000 |
| `write_stream.sample_elapsed_ms` | 20 | 1096.191 | 1091.404 | 1188.414 | 4.549 | 0.0476 | 1088.418 | 1299.748 |
| `write_stream.system_cpu_ms` | 20 | 0.000 | 0.000 | 0.000 | 0.000 | 0.0000 | 0.000 | 0.000 |
| `write_stream.throughput_mib_s` | 20 | 7.298 | 6.732 | 7.330 | 0.030 | 0.0434 | 6.155 | 7.350 |
| `write_stream.user_cpu_ms` | 20 | 1102.052 | 1097.485 | 1194.177 | 4.274 | 0.0473 | 1095.107 | 1305.863 |

`max_rss_kb`はprocess全体の値で、転送が使うメモリではない（下の「Process RSS」）。

## Raw sample throughput

| Operation | N | Median | p10 | p90 | MAD | CV | Min | Max |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `read_stream` | 100 | 564.343 | 515.649 | 594.861 | 14.562 | 0.0617 | 451.390 | 620.329 |
| `write_stream` | 100 | 7.303 | 6.635 | 7.350 | 0.038 | 0.0494 | 5.393 | 7.379 |

## Process RSS

- first invocation (Release buildを含む): 666.7 MiB
- warm invocation median: 127.3 MiB
- warm invocation range: 123.5–136.7 MiB

最初のinvocationだけcompilerを含むため、XCTest process RSSの通常範囲やoperation間比較には使わない。
同様に`ru_maxrss`はprocess peakであり、read/write固有allocationの差分ではない。
Linuxでは、`posix_spawn`で起こしたprocessの`ru_maxrss`が、起こした時点までの親のpeakから始まる。XCTestのprocessの値も、`swift test`が
それを起こした時点までのpeakから始まり、XCTestがそれを超えるまで変わらない（2026-12-23にcontainerで確かめた。300 MBに触れてから解放した親が
`posix_spawn`で起こすと、何もしない子の値も300 MBになった。`fork`と`exec`で起こすと、起こした時点の親の大きさから始まる。issue 0331）。
転送が使うメモリと、転送の後に残るメモリは、mallocの量で見る（docs/testing.md「Push 後の performance regression 確認」）。

process の値は`/usr/bin/time -v`で採る。swift のimageにtimeは入っていないので、`bin/ci/resource-performance-image`が
jobの中で1回だけtimeを入れたimageを作り（`docker run`+`docker commit`。tagはbaseのimageの名前から決める）、
両側の40回の計測はそのimageで走る（issue 287。以前は計測ごとに`apt-get`で入れて約5秒かかっていた）。

## Guardrail decision

20/20 invocationでfalse positiveが0になることを確認した。

| Metric | Baseline decision | 理由 |
|---|---:|---|
| read throughput | `> 400 MiB/s` | 代表値medianの約71%、観測min 508.534より約21%低いcatastrophic境界 |
| write throughput | `> 5 MiB/s` | 代表値medianの約69%、観測min 6.155より約19%低く、現行値を維持可能 |
| sample duration | `>= 200 ms`（2026-10-02 に `>= 100 ms` へ下げた。下の節） | read min 267.460 / write min 1088.418で20/20 pass |
| XCTest max RSS | `< 512 MiB` | warm rangeと初回XCTest peakの双方から十分離れた絶対上限 |
| user/system CPU | Observe | 上側outlierがあり、現時点ではfailure条件にしない |
| 計測の後に残るmallocの量 | `< 4 MiB`。最後のsessionの後片付けを待つ前は`< 12 MiB`（2026-12-25に足した。issue 0331） | コードを変えない55回は、待つ前でも最大421 KiB。要求1つにつき512 byteの漏れはread 14.9 MiB / write 5.3 MiBになる |

guardrailは改善目標ではない。改善のA/B判定にはmedianとMADを使い、同一runner/workloadで差を確認する。

## 2026-10-02: read workload を 8 MiB × 80 iteration に変更

session の debug logger が packet ごとに `ProcessInfo.environment` を組み立てていたのをやめた結果
（`perf(debug): session の debug logger は環境変数を作成時に 1 回だけ読む …`）、read の 1 sample
(8 MiB × 20) が CI の runner で約 77 ms になり、計時の下限 100 ms を割った。read を 8 MiB × 80 iteration
（640 MiB/sample）に増やした。上の baseline の数値は 20 iteration 時代のもので、以後の run とは同一 workload の
比較にならない（履歴比較は `No comparable baseline` になる）。

## 2026-12-05: 応答に署名を付け、read workload を 8 MiB × 40 iteration に変更

それまでの fixture は SESSION_SETUP の後の応答 (TREE_CONNECT・CREATE・READ・WRITE・CLOSE ほか) に署名を
付けていなかった。実サーバは署名した要求への応答に署名する (MS-SMB2 §3.3.4.1.1) ので、本番のクライアントは
応答ごとに CMAC を検証しているのに、benchmark はその CPU を測っていなかった。issue 165 で、署名した要求への応答に
署名か AEAD を必須にするため、fixture の応答をサーバと同じく署名する形に変えた (`SMBeeResourcePerformanceTests`
の `serverSigned`)。read は 1 iteration で 8 MiB の応答を検証する分だけ 1 sample が重くなるので、80 から 40
iteration に減らした。`iterations` が変わるので、この変更の run だけは前回の master と比べられず
gate を飛ばす (`No comparable baseline`)。以後の run はこの workload どうしで比べる。

## History comparison

master の `push`（と `reference_sha` を渡した dispatch）では、直前の成功した master（または `reference_sha`）を同じ job の
worktree に checkout し、current と交互に `baseline_runs` ペア測る。他の run の artifact は読まない。
直前の成功した master は `bin/ci/performance-reference-commit` が run の番号で選ぶ。GitHub の返す run の一覧は古いことがあり、
古い一覧から選ぶと、何日も前の commit と比べてしまう (issue 0343)。そのため、間の run が一覧に全部あり、どの master の push にも結果が付いていることを確かめる。
確かめられないときは、cache から戻した build の commit と比べ、warning を出す。その build も使えないときは、理由を出して job を落とす。
落ちたら、時間をおいて job を再実行する。`does not know this run yet` と出たときは、一覧が追い付くまで待つ。
古い一覧から選んだ commit を、下の dispatch に渡さない。

消した run や終わらない run が原因だと、待っても同じ理由で落ちる。error に `The newest success in it is …` と出ていれば、
その commit を渡して master で dispatch する。`It shows no success.` なら渡す commit が無いので、一覧が戻るまで待つ。
まだ一度も成功していない repo では、待っても変わらない。`reference_sha` を渡さずに dispatch する。

```sh
gh workflow run performance.yml --ref master -f reference_sha=<full sha>
```

- master の先端を渡さない。落ちた push の差分を測らずに通してしまう
- master の push の run が走っていないときに打つ。push と dispatch は、後から始まった方が前の方を取り消す
- 成功すると build が cache に残り、次の push は、dispatch が測った commit と比べられる。そのときも warning は出る
- 落ちた run は、一覧が直らない限り再実行しても落ちるので、`bin/ci/verify-agent-push` は次の push で通す。
  次に push するものが無ければ、完了とは書かず、成功した dispatch の URL をユーザーに伝える

`bin/ci/compare-resource-performance --fail-on-regression` が、swift image・runner の OS / arch・CPU model / count と、
operation ごとの `size_mib`/`runs`/`iterations` が一致したときだけ比べ、退行なら job を失敗させる。一致しないと
`No comparable baseline` と表示して gate を skip する。閾値・判定・表の読み方の正本は docs/testing.md「Push 後の performance regression 確認」。

## Reproduction

1. Performance workflowを`baseline_runs=20`でdispatchする（比べる commit を `reference_sha` に渡すと、push と同じく交互に測る。
   渡さないと current だけを測り、artifact に reference の log / JSONL は入らない）。
2. `resource-performance-<sha>` artifactを取得する。
3. JSONLを集計する。

```sh
bin/ci/summarize-resource-baseline resource-performance.jsonl
```

## Write stage profile and A/B result

同一macOS Release build、8 MiB / 128 chunks / 5 runsのmedianで段階測定した。

| Stage | Before | After key reuse | Change |
|---|---:|---:|---:|
| codec only | 0.115 ms | 0.118 ms | noise range |
| AES-CMAC signing only | 640.369 ms | 404.875 ms | **-36.8%** |
| session + transport (outbound discard) | 658.768 ms | 417.499 ms | **-36.6%** |
| full synthetic write | 659.644 ms | 418.236 ms | **-36.6%** |
| full effective throughput | 12.128 MiB/s | 19.128 MiB/s | **+57.8%** |

Beforeではsigning onlyがfull wall timeの約97%を占め、outbound全量保持の差は1 ms未満だった。
`AESCMAC.authenticationCode`が各16-byte blockでAES-128 round keyを再展開していたため、CMAC呼び出しごとに
1回展開して全blockで再利用した。wire bytes、signature algorithm、鍵寿命は変更していない。RFC 4493 vector testで
互換性を検証し、同一stage profileのbefore/afterで20%調査triggerを超える差を確認した。

再現command:

```sh
swift test -c release --filter SMBeeResourcePerformanceTests/testSyntheticWriteStageProfile
```

profileは`PERF_WRITE_PROFILE`としてlog、Summary、JSONL artifactへ保存する。

## CI build cost

従来はdeterministic contractsとresource metricsが別runnerでそれぞれSwift packageをbuildしていた。
両方を同じRelease invocationへ統合し、resource testのための重複job/buildを1つ削除した。今は invocation ごとに
contracts と resource test の両方を回し（`bin/ci/resource-performance-container`）、build は最初の 1 回だけで、2 回目以降は同じ`.build`を再利用する。

統合前run `29155413131`のbuild合計は276.87秒（debug contracts 82.43秒 + Release resource 194.44秒）、
統合後run `29156285604`は193.51秒で、CPU build timeは30.1%減だった。50%目標には届かなかったため、`.build`を
OS、arch、Swift version、`Package.resolved`、commit SHAでkeyしたActions cacheを追加した。SHAを含むexact hitは
同一commitの再測定に使い、prefix restore後もSwiftPM自身がsource変更を検査して必要なtargetを再buildする。
cache hit時の結果は検証runをここへ追記する。

初回cache検証run `29157834623`ではDocker root所有のSwift index/ModuleCacheをActionsのtarが読めず保存に失敗した。
container終了前に`.build`へread/traverseだけを付与し（write権限は追加しない）、cache保存可能に補正した。

exact cache hit run `29158173179`はcache 156 MiBを復元したが、checkout後のsource timestampにより自packageを再compileし、
buildは109.00秒（cold 193.51秒比43.7%減）だった。そこでcommit SHAまで一致したexact hitに限り
`swift test --skip-build`を使う。別commitからのprefix restoreは`cache-hit=false`なので必ず通常buildし、古いbinaryを
実行しない。

最終exact-hit run `29158482813`では156 MiB cacheがcommit SHA完全一致で復元され、logにも
`PERF_BUILD_CACHE exact_hit=true`と`swift test -c release --skip-build`を記録した。`swift test` wall timeは
19.60秒、resource jobは統合直後run `29156285604`の4分10秒から1分8秒へ72.8%短縮した。cold build
193.51秒に対する再buildは0秒となり、50%削減目標を満たした。同runのwrite throughputは12.558 MiB/sで、
cacheによって測定対象が省略されていないことも確認した。

paired runのreferenceは別のworktreeでbuildするため、prefix restoreした`.build`を使わずpair 1でゼロからbuildしていた
（issue 234。2026-12のrunでreferenceのbuildは219〜369秒、currentは146〜236秒）。復元した`.build`はほとんどの場合、
前回成功したmaster = referenceのcommitのcurrent buildなので、job成功時に`.build/performance-build-sha`へcommitを記録し、
次のrunは記録がreferenceのcommitと一致するときだけ`.build`をreferenceのworktreeへ写す（log: `PERF_REFERENCE_BUILD_SEED`）。
写した`.build`の上の差分buildも、checkoutで全sourceのtimestampが変わるため自packageを全部compileし直していた
（2026-12-17のrunで140〜322秒。currentと同じ）。記録はcommitとbuildのscript（`resource-performance-container`・
`run-resource-performance`・`prewarm-swiftpm-artifacts`・`resource-performance-image`）のhashの組で、両方が一致したときだけreferenceのpair 1も
`--skip-build`にする（issue 287。`bin/ci/performance-build-marker`）。scriptが変わったcommitでは、両側を同じbuildの設定で
測るために写した上で差分buildする。写していないときは通常buildする。
pair 1のprocessの値（`/usr/bin/time -v`のelapsed・max_rss）はbuildを含む側と含まない側で違うが、gateは
`type == "summary"`の行だけを読む。summaryの`max_rss_kb`も、buildを含む側のpair 1だけ大きい（buildをした`swift test`のpeakから始まるため）が、
gateはこの値を使わない（issue 0331）。

## Issue 060: AES-CMAC profile and optimization

### Measurement identity

- before commit: `24f81d079b8831625315ee739fb6750ac9e393f2`
- before 10-run: https://github.com/jiikko/swift-smbee/actions/runs/29174853295
- after commit: `e91809a370f073f07155ee56526fc4101ba68fdf`
- after 10-run: https://github.com/jiikko/swift-smbee/actions/runs/29184222552
- Swift image（before/after共通）:
  `swift:6.2@sha256:dd349c6dfc3cd3040910a84ab3e5bd5d08efdd547e5fb9f77b765abed16fe5ff`
- runner（before/after共通）: GitHub-hosted `Linux/X64`
- stage workload: Release、8 MiB、128 × 64 KiB chunks、warmup後5 samples/invocation、10 invocations

beforeのresource representative値はwrite throughput 11.937 MiB/s（MAD 0.061）、user CPU
669.979 ms（MAD 2.516）、elapsed 670.204 ms（MAD 3.402）、XCTest max RSS 128,412 KiBだった。
afterはbenchmark自体を高速化後も200 ms以上に保つため8 MiB × 14 iteration（112 MiB/sample）へ変更し、
CPU snapshotをelapsedと同じtransfer-only区間へ補正した。このためresourceの絶対CPU/elapsedはbeforeとの
同一contract A/Bには使わず、同じ8 MiB stage profileを採用判断の正本とする。after resource値はwrite
334.014 MiB/s（MAD 2.282）、user CPU 341.676 ms / 112 MiB（MAD 3.883）、elapsed 335.317 ms
（MAD 2.293）だった。

### Profile evidence

macOS Time Profilerで変更前後の同じ8 MiB signing testを記録した。変更前6,347 samplesのうち
AES stackが6,156（97.0%）、AES stack上のallocation/copy symbolを含むsampleが1,987（31.3%）だった。
top leafには`_xzm_free` 602、`xzm_malloc_zone_size` 516、`_platform_memset` 321、
`mixColumns` 317、`swift_slowAllocTyped` 227、`malloc` 208が現れた。候補A後は1,995 samples中
AES stack 1,777（89.1%）、allocation/copy sample 35（1.8%）となり、top leafは`mixColumns` 323、
`subBytes` 278、bounds check 245、`addRoundKey` 231、`shiftRows` 169へ移った。

変更前のsourceとworkloadから数えられる8 MiBあたりのcopy-prone eventは次のとおり。

| Source | Count | Copied-byte proxy |
|---|---:|---:|
| AES round-key slices | 5,778,432 | 88.17 MiB |
| `shiftRows` Array CoW candidates | 5,253,120 | 80.16 MiB |
| CMAC message-block Arrays | 525,184 | 8.01 MiB |
| AES state CoW candidates | 525,312 | 8.02 MiB |
| SMB signature normalization | 128 | 8.01 MiB |
| **Total** | **12,082,176** | **約192.4 MiB** |

候補Aはround-key slice、message-block slice、`shiftRows` whole-state copyを除去し、AES stateをin-placeで
再利用した。候補Cの最終Apple backendもCBC出力を同じbufferへ書くため、CMAC内でpacket-sized bufferは
message copy 1本だけであり、別のciphertext全量bufferを作らない。最終Allocations traceは
`xcrun xctrace record --template Allocations`で採取し、CIではより再現可能なcurrent RSS before/afterと
process high-waterをJSONLへ保存する。

### Candidate decisions

| Candidate | Metric | Before median / MAD | After median / MAD | Change | Decision |
|---|---|---:|---:|---:|---|
| A: pure-Swift temporary allocation removal | signing-only（macOS） | 407.257 / 4.761 ms | 118.585 / 1.643 ms | -70.9% | adopt |
| A | full synthetic（macOS） | 424.344 / 12.201 ms | 133.676 / 0.868 ms | -68.5% | adopt |
| B: session expanded-key cache | AES block/key expansion call ratio | 525,312 / 128 | — | key expansion <0.024% of calls | reject before implementation |
| C: platform backend（Linux 10-run） | signing-only | 224.298 / 0.047 ms（optimized pure Swift） | 9.095 / 0.032 ms | -95.9% | adopt |
| C + A（Linux 10-run） | full synthetic | 669.927 / 1.409 ms（original） | 23.797 / 1.213 ms | **-96.4%** | adopt |

候補Bは10%事前条件を満たさず、176-byte expanded keyをsession寿命まで延ばすsecurity costもあるため
実装しなかった。候補CはAppleでCommonCrypto、Linuxでswift-crypto 4のstable `CryptoExtras.AES.CMAC`
（BoringSSL）を使う。unsupported platformではoptimized pure-Swift implementationへfallbackする。
AppleにCryptoExtrasをlinkするとcold build 63.99秒、`smbcli` 8,166,376 bytesまで増えたため、dependencyを
Linux条件付きにした。最終Apple cold buildは29.37秒、binaryは5,290,056 bytesで、beforeの37.03秒、
5,292,568 bytesに対してbinary増加はなく（-0.05%）、buildも悪化していない。

### CPU and RSS scaling

after 10-runは各sampleの総処理量を512 MiBに揃えた。payloadが増えてもthroughputとCPU効率はほぼ一定で、
署名区間のcurrent RSS delta medianは全sizeで0だった。payload fixtureを含むcurrent RSSは4→8 MiBで
+4.13 MiB、8→16 MiBで+8.15 MiBと線形に増え、超線形成長はない。

| Payload | Iterations | Elapsed median / MAD | Throughput | User CPU | Current RSS before→after | Process peak |
|---:|---:|---:|---:|---:|---:|---:|
| 4 MiB | 128 | 570.869 / 0.806 ms | 896.878 MiB/s | 570.719 ms | 32.689→32.689 MiB | 120.145 MiB |
| 8 MiB | 64 | 576.349 / 1.562 ms | 888.351 MiB/s | 576.255 ms | 36.822→36.822 MiB | 120.145 MiB |
| 16 MiB | 32 | 581.282 / 0.786 ms | 880.812 MiB/s | 581.224 ms | 44.967→44.967 MiB | 120.145 MiB |

`Process peak`は3行とも同じで、payloadの大きさの比較には使えない。`swift test`のpeakから始まる値だからだと考えられる（上の「Process RSS」。issue 0331）。

afterのwarm `swift test` process RSS medianは120.9 MiB（120.5–130.2 MiB）で、beforeの127.0 MiB
（123.6–128.8 MiB）から悪化していない。

### Correctness and security

- RFC 4493 vectors、0/1/15/16/17/31/32/33/63/64/65/65,536-byte boundary differential tests
- 64 concurrent one-shot CMAC contextsと独立reference implementationの一致
- full unit suite: 312 tests、18 skipped、0 failures
- deterministic performance contracts: 8/8 pass
- local `make smoke`: SMB 3.0.2 encrypted-required / SMB 3.1.1 signing-requiredともpass
- GitHub Actions: Test `29182627772`、E2E `29182627762`、Performance `29182627747`ともpass

backend contextは呼び出しlocalで、sessionへexpanded keyやmutable CMAC stateを追加していない。
CommonCrypto cryptorはone-shot、CryptoExtras contextはfinalize後に解放され、BoringSSLはCMAC subkey/blockを
cleanseする。既存のsession key寿命、close/reconnect/cancellation、GMAC/encryption、wire packet、message ID、
credit accountingは変更していない。E2Eで次の署名付きrequestを含む実通信も検証済みである。

再現command:

```sh
swift test -c release --filter SMBeeResourcePerformanceTests
bin/ci/test-performance-scripts
make smoke
```

## Issue 097: real Samba transfer

`samba-network-performance` job（`.github/workflows/performance.yml`）は 1 MiB × 100 の常設計測で、出力契約
（`PERF_NETWORK` 2 行・`PERF_NETWORK_SAMPLE` 各 100 行）は変えていない。size・暗号・commit を変えた分解測定は
手動の `.github/workflows/network-performance-study.yml` で行う。

| 道具 | 役割 |
|---|---|
| `Tests/SMBeeTests/SMBeeNetworkPerformanceE2ETests.swift` | `SMBEE_NETWORK_PERF_SIZES_MIB` / `_WARMUP` / `_SAMPLES` / `_JSONL` / `_METADATA_JSON` を受け、sample ごとに wall・client CPU・送受信 byte・READ/WRITE command 数（平文 frame のときだけ。暗号化 frame では `null`）を JSONL に出す。最初と最後の sample は SHA-256 を照合する |
| `Tests/SMBeeTests/SMBeeSmallReadPerformanceE2ETests.swift` | issue 067。workflow の `workload=small-read` で回す。`small_read_files` 件（例: 30,60）の先頭 `small_read_kib` KiB を 1 件ずつ読む batch を 1 sample とし、`readPrefix` と `read(path:range:)` の 2 つで測る。batch の wall・1 件あたりの wall・1 件あたりの CREATE / QUERY_INFO / READ / CLOSE の数（平文 frame のときだけ）を JSONL に出し、読んだ内容を file の先頭と照合する。`operation` は `prefix-x30` の形 |
| `bin/ci/network-performance-study-arm` | 比較する側（arm）を用意する。`current` / `nodelay`（connect 直後に `TCP_NODELAY`）/ `cmac-before`・`cmac-after`（`e91809a^` / `e91809a` に issue 098 の最小 backport と HEAD の harness を載せる） |
| `bin/ci/network-performance-study-run` | 1 profile 分を回す。metadata（Swift image digest・Samba version・runner CPU・交渉結果）を採り、arm を全部 build してから invocation を ABBA 順に実行し、Samba container の cgroup CPU を invocation ごとに採る |
| `bin/ci/summarize-network-performance-study` | invocation ごとの median → median / p10 / p90 / MAD / min / max。`--compare A:B` は 3×noise と 5% の両方を超えたときだけ差ありとし、固定 metadata が違う組は incomparable にする。size / SHA-256 の不一致があれば失敗する |

`cmac-*` arm に issue 098 の backport が要る理由: 098 より前の SMBee は SMB 3.0.x で常に暗号鍵を作り、暗号化非対応の
server にも TRANSFORM を送っていた。そのため 060 の AES-CMAC 署名は実 Samba の転送では一度も wire に乗らず、
`smb302-signing-required` でも接続が切れるはずである（issue 098 と同じ機構。098 では guest profile で実測。
この profile に古い commit をそのまま繋いだ実測はしていない）。両 arm に同じ backport を当て、差を 060 の変更だけにしている。

### 結果（2026-09-30）

#### 計測の同一性

- harness / 道具: `c7458a3` 時点の master（run A・C・D は `2ecb48a`。道具の差分は profile を絞る入力だけ）
- Swift image: `swift@sha256:9bea530093ffff8cf6c259991715ee843fe4d0f932e612f7f4b79cca6e00db87`（全 run 共通）
- Samba: ubuntu:24.04 の `Version 4.19.5-Ubuntu`（全 run 共通）。GitHub-hosted `ubuntu24-20260920.314.1`、4 vCPU
- 交渉結果は全 job で期待どおり（3.0.2 は dialect 0x0302・signing mandatory、context は無い。smb311-signing は GMAC、
  smb311-encrypted は GMAC + AES-128-GCM）
- **runner の CPU model は job ごとに違う**（run A の 4 job は Xeon 6973P / EPYC 9V74 / EPYC 9V45 / Xeon 8573C）。
  profile をまたぐ絶対値の比較は目安で、判定は job の中（CPU ÷ wall と、同じ runner の ABBA A/B）だけで行った
- 全 2,060 sample で size が一致し、SHA-256 の照合（最初と最後の sample、read と write の読み戻し）が全件通った

| Run | 内容 | URL |
|---|---|---|
| A | 4 profile × 1 / 64 MiB × 10 invocation（warmup 5・sample 5） | https://github.com/jiikko/swift-smbee/actions/runs/36682108096 |
| B | 3 profile × 1 GiB × 10 invocation（warmup 1・sample 1） | https://github.com/jiikko/swift-smbee/actions/runs/36683539581 |
| C | 060 A/B（cmac-before / cmac-after、smb302-signing-required、ABBA × 10） | https://github.com/jiikko/swift-smbee/actions/runs/36682114125 |
| D | TCP_NODELAY A/B（current / nodelay、smb302 の 2 profile、ABBA × 10、warmup 2） | https://github.com/jiikko/swift-smbee/actions/runs/36682119995 |

raw sample（JSONL）と metadata は各 run の artifact（90 日保持）。

#### 現状（HEAD、invocation median の median）

| Profile | Size | Read MiB/s | Write MiB/s | Client CPU ÷ wall（read / write） |
|---|---:|---:|---:|---:|
| smb302-encrypted-required（CCM） | 1 MiB | 4.835 | 5.103 | 0.20 / 0.22 |
| smb302-encrypted-required（CCM） | 64 MiB | 11.926 | 21.174 | 0.47 / 0.81 |
| smb302-signing-required（CMAC） | 1 MiB | 5.952 | 7.618 | 0.02 / 0.03 |
| smb302-signing-required（CMAC） | 64 MiB | 21.732 | 107.029 | 0.04 / 0.19 |
| smb302-signing-required（CMAC） | 1 GiB | 22.132 | 155.723 | — |
| smb311-signing-required（GMAC） | 1 MiB | 6.018 | 7.909 | 0.02 / 0.02 |
| smb311-signing-required（GMAC） | 64 MiB | 22.499 | 144.171 | 0.04 / 0.14 |
| smb311-signing-required（GMAC） | 1 GiB | 23.677 | 260.303 | — |
| smb311-encrypted-required（GCM） | 1 MiB | 6.009 | 7.918 | 0.02 / 0.02 |
| smb311-encrypted-required（GCM） | 64 MiB | 22.727 | 150.234 | 0.02 / 0.10 |
| smb311-encrypted-required（GCM） | 1 GiB | 23.323 | 231.646 | — |

Samba container の CPU ÷ invocation wall は 0.02〜0.06（run A、参考値）。smb302-encrypted-required の 1 GiB は、64 MiB の
throughput から 1 invocation 約 268 秒（read 86 秒 + write 48 秒 × 2 転送）、10 invocation で約 45 分と見積もり、30 分の
予算に入らないので測っていない。実際の所要: A の CCM job 23 分、B 32〜35 分、C 40 分、D の CCM job 45 分（B・C・D は
30 分の目安を超えた）。

#### 060 の A/B（run C、smb302-signing-required）

両 arm とも issue 098 の最小 backport と HEAD の harness を載せた代替 A/B（手順 5）。

| Size | Metric | Before median / MAD | After median / MAD | Change | Decision |
|---:|---|---:|---:|---:|---|
| 1 MiB | read throughput MiB/s | 10.418 / 0.096 | 74.686 / 0.812 | +616.9% | difference |
| 1 MiB | write throughput MiB/s | 10.226 / 0.121 | 68.173 / 0.632 | +566.7% | difference |
| 1 MiB | write client CPU ms | 90.936 / 0.572 | 8.676 / 0.054 | -90.5% | difference |
| 64 MiB | read throughput MiB/s | 10.621 / 0.051 | 85.938 / 0.515 | +709.1% | difference |
| 64 MiB | write throughput MiB/s | 10.522 / 0.055 | 81.305 / 0.432 | +672.7% | difference |
| 64 MiB | write wall ms | 6082.572 / 31.591 | 787.159 / 4.210 | -87.1% | difference |
| 64 MiB | write client CPU ms | 5736.896 / 22.240 | 476.801 / 2.064 | -91.7% | difference |

**反映率**（1 MiB あたりに揃えて比べる）: 060 の synthetic（Linux 10-run、8 MiB full synthetic）は 669.927 → 23.797 ms で、
1 MiB あたり 80.77 ms の削減。実転送の 64 MiB write は client CPU で 89.64 → 7.45 ms/MiB（82.19 ms/MiB の削減）、
wall で 95.04 → 12.30 ms/MiB（82.74 ms/MiB の削減）。**synthetic で減らした分は、実転送の client CPU・wall にほぼ全量
（約 102%）反映された**。throughput の比は synthetic の 28 倍に対し実転送は 7.7 倍で、after に残る 1 MiB あたり約 12.3 ms は
CMAC 以外（下の往復待ちを含む）。

#### TCP_NODELAY の A/B（run D）

| Profile | Size | Metric | Current median / MAD | Nodelay median / MAD | Change | Decision |
|---|---:|---|---:|---:|---:|---|
| smb302-signing-required | 1 MiB | read wall ms | 168.084 / 0.249 | 5.791 / 0.066 | -96.6% | difference |
| smb302-signing-required | 1 MiB | write wall ms | 129.209 / 0.114 | 6.636 / 0.189 | -94.9% | difference |
| smb302-signing-required | 64 MiB | read throughput MiB/s | 21.599 / 0.010 | 259.549 / 0.388 | +1101.7% | difference |
| smb302-signing-required | 64 MiB | write throughput MiB/s | 163.618 / 0.292 | 238.574 / 0.890 | +45.8% | difference |
| smb302-encrypted-required | 1 MiB | read wall ms | 237.085 / 0.223 | 74.033 / 0.582 | -68.8% | difference |
| smb302-encrypted-required | 1 MiB | write wall ms | 197.181 / 0.465 | 75.101 / 0.876 | -61.9% | difference |
| smb302-encrypted-required | 64 MiB | read throughput MiB/s | 8.759 / 0.014 | 14.049 / 0.072 | +60.4% | difference |
| smb302-encrypted-required | 64 MiB | write throughput MiB/s | 13.590 / 0.042 | 13.984 / 0.063 | +2.9% | within noise |

client CPU はどの行もほぼ変わらない（-0.1〜-17%）。減ったのは待ち時間で、原因は `POSIXSocketTransport.sendBlocking` が
direct-TCP の 4 byte header と本体を別の `send()` で書くこと（`0709833` で導入）と Nagle / 遅延 ACK の相互作用と考えられる。
実装は issue 099 で扱う。

#### 律速の判定（手順 6）

| Profile | 判定 |
|---|---|
| smb302-signing-required（CMAC） | **client のその他（往復ごとの待ち）**。client CPU ÷ wall 0.02〜0.19、server も 0.06 以下。TCP_NODELAY で 1 MiB の wall が -95〜-97% |
| smb311-signing-required（GMAC） | **client のその他（往復ごとの待ち）と推定**。1 MiB の固定遅延（166 / 126 ms）と CPU ÷ wall 0.02 が CMAC と同じ形。A/B は未実施 |
| smb311-encrypted-required（GCM） | 同上（推定。A/B は未実施） |
| smb302-encrypted-required（CCM） | 1 MiB と read は**往復の待ち**（TCP_NODELAY で -62〜-69%）、64 MiB の write は **client の暗号（CCM）**（CPU ÷ wall 0.81、TCP_NODELAY で変化なし）。CCM の数字は issue 075 に書き足した |

**全体の wall の 10% 以上を占める client 側の単一候補は「frame header の別 send による往復待ち」**で、issue 099 として
起票した。CCM は新しい issue を作らず 075 に書き足した（097 の完了条件どおり）。

**issue 099 で修正した（2026-09-30）**: 接続直後に TCP_NODELAY を立てる。修正前後を同じ runner で比べた fix-ab
（https://github.com/jiikko/swift-smbee/actions/runs/36701434912）で、4 profile の 1 MiB wall が -47〜-98%、64 MiB read が
+22〜+3387%。CCM の 64 MiB write だけ -12.4%（client の user CPU が約 17% 増。仮説と確かめ方は issue 099 / 075）。
以降の表は修正前の値なので、比べるなら fix-ab か新しい profiles run を使う。

## 2026-10-02: 追加 RTT ごとの Samba 転送 baseline（パイプライン化前）

`Network performance study` run 37007111257（commit 92e6146、`experiment=profiles`、
`profiles=smb311-signing-required`、`rtt_levels=0,5,20`、`sizes_mib=1,64`、20 invocations × 5 samples、warm-up 2）。
GitHub-hosted ubuntu runner、Samba 4.19.5、SMB 3.1.1 signing（AES-GMAC）。追加 RTT は IFB + netem で両方向に半分ずつ入れ、
各 arm の前後で校正した増加は RTT 0 で ±0.05 ms、5 ms で 4.96〜5.11 ms、20 ms で 20.12〜20.31 ms（60 回すべて pass）。

| 追加 RTT | サイズ | read median（MAD） | write median（MAD） |
|---|---|---|---|
| 0 ms | 1 MiB | 462.75 MiB/s（48.54） | 352.52 MiB/s（15.43） |
| 0 ms | 64 MiB | 911.77 MiB/s（14.91） | 214.06 MiB/s（1.00） |
| 5 ms | 1 MiB | 44.86 MiB/s（0.50） | 42.81 MiB/s（0.62） |
| 5 ms | 64 MiB | 159.24 MiB/s（0.36） | 100.86 MiB/s（0.46） |
| 20 ms | 1 MiB | 12.04 MiB/s（0.03） | 6.93 MiB/s（1.12） |
| 20 ms | 64 MiB | 45.00 MiB/s（0.03） | 38.70 MiB/s（0.04） |

各 cell は 100 samples。RTT 20 ms の 64 MiB read（45.0 MiB/s）は、1 MiB の READ を 1 往復に 1 本ずつ送る場合の
上限（1 MiB / 20 ms ≒ 50 MiB/s）にほぼ一致し、現状は READ / WRITE が往復ごとに直列であることを示す。
READ / WRITE のパイプライン化（issue 102 #14 #15 #16）の効果は、この表を before として同じ条件で測る。

## 2026-10-09: READ / WRITE のパイプライン化の後（issue 102 #14 #15）

`Network performance study` run 37817508192（commit c492c24、`experiment=fix-ab`、`baseline_ref=26fd9d7`（パイプライン化の前）、
`profiles=smb311-signing-required`、`rtt_levels=0,5,20`、`sizes_mib=1,64`、10 invocations × 5 samples、warm-up 2）。
同じ runner で baseline と current を交互に測った（日付・runner の違いを含まない比較）。値は throughput の median（MiB/s）。

| 追加 RTT | サイズ | read baseline → current | write baseline → current |
|---|---|---|---|
| 0 ms | 1 MiB | 338.9 → 336.0（−0.9%、noise の内） | 248.4 → 253.0（+1.9%、noise の内） |
| 0 ms | 64 MiB | 484.1 → 897.4（+85.4%） | 197.9 → 223.2（+12.8%） |
| 5 ms | 1 MiB | 42.9 → 42.4（noise の内） | 41.1 → 40.7（noise の内） |
| 5 ms | 64 MiB | 142.2 → 405.6（+185%） | 95.0 → 173.7（+83%） |
| 20 ms | 1 MiB | 11.89 → 11.87（noise の内） | 11.73 → 11.72（noise の内） |
| 20 ms | 64 MiB | 43.7 → 133.8（+206%） | 37.9 → 91.2（+141%） |

RTT 20 ms の 64 MiB read は、1 往復 1 本の上限（約 50 MiB/s）を超えた。1 MiB は 1 本の request なのでパイプライン化の余地が無く、変化は noise の内。
別の日の run 37807094939（commit 502ffb5、`experiment=profiles`）と 2026-10-02 の baseline を並べると 0 ms の 1 MiB が −29% に見えたが、
同じ runner の上の比較では差が無く、runner の違いだった。この run の時点では read(path:) がまだ直列だった（commit c492c24 で直した）。

## 2026-12-12: 小さい READ の batch（issue 067）

`Network performance study` run 48822930023（commit 6954033、`workload=small-read`、`experiment=profiles`、`rtt_levels=0,5,20`、batch 30 / 60 件 × 64 KiB、
5 invocations × 3 samples、warm-up 1）。値は 1 件あたりの wall の median（ms）。`readPrefix` と `read(path:range:)`、30 件と 60 件の差は noise の内。

| 追加 RTT | smb311-signing-required | smb302-encrypted-required |
|---|---|---|
| 0 ms | 0.92 | 2.9 |
| 5 ms | 15.95 | 18.4 |
| 20 ms | 61.05 | 63.6 |

1 件あたり CREATE・READ・CLOSE の 3 往復（QUERY_INFO は 0。署名の profile の command の数）で、所要は「追加 RTT × 3 + 定数」に沿う。

## 2026-12-28: 先頭の読み取りを 1 往復にした後（issue 067）

`Network performance study` run 52311069939（後 = commit 253132d0、前 = `baseline_ref=8c10bc09`。`experiment=fix-ab`、`workload=small-read`、`rtt_levels=0,5,20`、
60 件 × 64 KiB、20 invocations × 3 samples、warm-up 1）。同じ runner で前と後を交互に測った。値は 1 件あたりの wall の median（ms。括弧は MAD）。
差は組ごとの比の幾何平均、p は符号を入れ替える検定を 12 個の比較でまとめて Holm で補正した値（計算は `bin/ci/compare-resource-performance` の関数）。
足した RTT の実測は、5 ms で 4.99〜5.37 ms、20 ms で 20.03〜20.46 ms。

| 読み方 | 設定 | 追加 RTT | 前 | 後 | 差（95% CI） | p |
|---|---|---|---|---|---|---|
| `readPrefix` | smb311-signing-required | 0 ms | 0.93（0.002） | 0.49（0.006） | −47.3%（−47.7〜−46.9） | 2.3e-05 |
| `readPrefix` | smb311-signing-required | 5 ms | 15.96（0.010） | 5.47（0.004） | −65.7%（−65.7〜−65.7） | 2.3e-05 |
| `readPrefix` | smb311-signing-required | 20 ms | 61.05（0.016） | 20.50（0.005） | −66.4%（−66.4〜−66.4） | 2.3e-05 |
| `readPrefix` | smb302-encrypted-required | 0 ms | 2.71（0.145） | 1.48（0.060） | −45.8%（−46.5〜−45.1） | 2.3e-05 |
| `readPrefix` | smb302-encrypted-required | 5 ms | 18.05（0.242） | 6.40（0.089） | −64.5%（−64.6〜−64.4） | 2.3e-05 |
| `readPrefix` | smb302-encrypted-required | 20 ms | 63.35（0.215） | 21.54（0.115） | −66.0%（−66.1〜−65.9） | 2.3e-05 |
| `read(path:range:)` | smb311-signing-required | 0 ms | 0.92（0.003） | 0.91（0.003） | −0.25%（−0.62〜+0.13） | 0.87 |
| `read(path:range:)` | smb311-signing-required | 5 ms | 15.95（0.009） | 15.94（0.003） | −0.01%（−0.06〜+0.03） | 1 |
| `read(path:range:)` | smb311-signing-required | 20 ms | 61.03（0.018） | 61.03（0.017） | −0.02%（−0.03〜+0.00） | 0.095 |
| `read(path:range:)` | smb302-encrypted-required | 0 ms | 2.66（0.129） | 2.65（0.111） | +0.22%（−0.91〜+1.29） | 1 |
| `read(path:range:)` | smb302-encrypted-required | 5 ms | 18.09（0.281） | 17.98（0.208） | −0.19%（−0.36〜−0.02） | 0.21 |
| `read(path:range:)` | smb302-encrypted-required | 20 ms | 63.50（0.148） | 63.37（0.155） | −0.02%（−0.14〜+0.10） | 1 |

`readPrefix` の 1 件の所要は「追加 RTT × 3 + 定数」から「追加 RTT + 定数」になった（定数は署名で 0.9〜1.1 → 0.5 ms、暗号化で 2.7〜3.4 → 1.4〜1.5 ms）。送信は 60 件で 180 回から 120 回になった
（最後の CLOSE を測る区間の外で送る回は 119）。`read(path:range:)` は変えていない。前と後のどちらかに偏る測り方になっていないかを見る対照として、同時に測った。読んだ内容は 1,440 sample の全部で一致した。
