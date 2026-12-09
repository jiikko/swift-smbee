# 234 (ci): Performance の reference の build が、復元した cache と同じ commit なのに毎回ゼロから走る

起票日: 2026-12-05

## 概要

Performance workflow (`.github/workflows/performance.yml` の job `resource-performance`) は、今の commit (current) と前回成功した master (reference) を 20 ペア測る。
`actions/cache` が復元する `.build` は、ほとんどの run で reference と同じ commit のものなのに、current の `.build` にだけ置かれ、reference の worktree は pair 1 でゼロから build する。
reference の build は 1 push あたり 5 分前後かかる。cache を回して縮む見込みは、そのうち依存の compile の分 (下の run では約 75 秒) に留まる。Performance は push の後の待ちの最長なので、縮んだ分だけ待ちが縮む。

ci の監査 (2026-12-05。forge Minimum+。3 体 + クロスレビュー) の発見。3 体が一致した。型は C3 (使われていない cache)。

## 詳細

### 実測 (run 47505375827。master の 08a0971 の push。2026-12-05)

- step `Restore SwiftPM performance build` のログ: `Cache restored from key: performance-spm-Linux-ARM64-b95dc0be…-30209694fe43…`。key の末尾は `github.sha`。
- その 1 つ前に成功した Performance の run は 47487873648 で、headSha は 30209694。reference に選ばれるのは前回成功した master なので、復元した cache と reference は同じ commit。
- step `Alternating paired Release resource metrics` の pair 1: current の build は `Build complete! (251.54s)`、reference の build は `Build complete! (326.83s)`。どちらも `PERF_BUILD_CACHE exact_hit=false`。pair 2 以降は両方 `--skip-build`。
- 同じログで、current の build の `Compiling` の行は 9 本 (SMBee・smbcli・SMBeeTests の分だけ)、reference の build は 387 本 (依存を含む)。current は cache を復元しても自分の module を作り直している (`docs/performance-resource-baseline.md` の「CI build cost」が書く、checkout の mtime による作り直しと同じ)。
- reference の依存の取得は `Fetching … from cache` で、SwiftPM の cache (`RESOURCE_SWIFTPM_CACHE_DIR`) は reference にも使われている。ゼロからなのは compile。
- 監査の 3 体は別の 2 run でも key の SHA と reference の SHA の一致を見ており、reference の build は 191〜362 秒と報告した (自分で確かめたのは上の 1 run)。

### なぜそうなるか

- `performance.yml` の cache の step は `path` に current の `.build` だけを持ち、key は `…-${{ github.sha }}`、`restore-keys` は SHA を除いた前半。push のたびに SHA が変わるので exact hit は起きず (同じ SHA の re-run は除く)、直前に保存された entry (多くは前回成功した master) が前半一致で復元される。
- 測定の step は pair 1 で `reference_skip_build=false` に固定している。reference の worktree (`git worktree add --detach`) には `.build` が無い。
- つまり、復元した成果物は「内容が違う current」の差分 build にだけ使われ、「内容が同じ reference」には使われない。

### 発火条件

master への push (issues/ だけの push を除く) のたび。

復元される entry と reference がずれる場合がある。reference は step `Prepare previous successful master` が `event=push`・`status=success` の最新の run から選ぶ。cache の保存は job が成功したときだけ走る。そのため、(1) `resource-performance` は成功して entry を保存したが、別の job が落ちて workflow が failure になった run、(2) master の上の `workflow_dispatch` の run、の後ではずれる。そのときは今と同じ build になるだけ。

## 対応方針

効果は未実測。監査の見積もりは約 140 秒〜5 分で割れたが、上の run の値から読むと、もっと小さい。current は cache があっても 251.54 秒かかっており、reference に cache を回しても同じ作り直しが起きるなら、縮むのは 326.83 − 251.54 = 約 75 秒 (依存の compile の分。見積もり)。**変更の前後で、pair 1 の `Build complete!` の秒数と job の所要を同じ commit で比べてから採る。**

案:

- A. 復元した `.build` を、current が build を始める前に reference の worktree へ写す。key の SHA と reference の SHA が一致するときだけ行う。
- B. reference の SHA を key にした `actions/cache/restore` を別に置く。ただし actions/cache は `path` も entry の照合に使う (公式の仕様。手元では未実測) ので、`.build` で保存した entry を別の path へ直接は復元できない見込み。`.build` へ復元してから reference の worktree へ移す手順が要り、current の復元と順番を分ける必要がある。

A で SHA の一致を見るには復元した key が要る。今の `actions/cache` の step が `cache-matched-key` を出すかは未確認 (`actions/cache/restore` は出す)。

どちらでも守ること:

1. 復元・写しは current の build が `.build` を書き換える前に行う。
2. `reference_skip_build=true` にしてよいのは SHA が完全に一致するときだけ (`docs/performance-resource-baseline.md` の規則)。それ以外は build を走らせ、cache は差分 build の入力として使う。
3. `.build` の中に前の run の `resource-performance.log`・jsonl が残って計測に混ざらないこと。今の実装では pair 1 が `RESOURCE_APPEND_LOG=false` で log を空にし、jsonl は上書きされる (反証レビューが実装で確かめた)。current も今すでに前の run の `.build` を復元しているので、新しく生まれる経路ではない。変更の後も同じかだけ見る。
4. `PERF_BUILD_CACHE exact_hit` の意味が変わるなら、docs と `bin/ci/test-performance-scripts` の検査を同じ変更で直す。
5. pair 1 の process の値 (`/usr/bin/time -v` の elapsed・max_rss) は、今も current (差分 build) と reference (ゼロから) で build の量が違うまま記録されている。gate はこの値を使わない (`compare-resource-performance` は `type == "summary"` の行だけを読む。表示だけ) が、reference だけ build を省くと差の向きが逆になる。build を測定の前の別の step に出す形を同時に検討する ([237](../237-chore-ci-audit-low-findings-and-rejections.md) の記録 6)。

cache の entry の数 (push ごとに約 300 MB) はこの修正では減らない。[237](../237-chore-ci-audit-low-findings-and-rejections.md) の記録 3 で別に扱う。

## 関連ファイル

- `.github/workflows/performance.yml` (job `resource-performance` の step `Restore SwiftPM performance build`・`Prepare previous successful master`・`Alternating paired Release resource metrics`)
- `bin/ci/run-resource-performance`、`bin/ci/test-performance-scripts`
- `docs/performance-resource-baseline.md`
- [done/085](085-retro-perf-ci-swiftpm-cache-2026-08-28.md) (この cache を入れたときの振り返り)

## 進捗

- [x] 変更の前の pair 1 の build の秒数を控える (2026-12-09。job `resource-performance` のログの `Build complete!`、pair 1 は current → reference の順)

  | run | commit | current | reference | job の所要 |
  |---|---|---|---|---|
  | 48216900455 | 3cac783 | 201.56 秒 | 368.64 秒 | 26.9 分 |
  | 48213106376 | 9ac7f59 | 154.30 秒 | 228.85 秒 | 20.9 分 |
  | 47713078386 | 3eed7f3 | 146.45 秒 | 219.44 秒 | 20.0 分 |
  | 47679465084 | 202019d | 235.81 秒 | 360.43 秒 | 27.2 分 |

  reference − current は 73〜167 秒。

- [x] 案を決めて入れる (2026-12-09): 案 A の変形。復元した key を step の出力から取れるかは未確認なので、key に頼らない形にした。
  - job が成功したら step `Record the commit of the cached build` が `.build/performance-build-sha` に `GITHUB_SHA` を書く (actions/cache は job が成功したときだけ、全 step の後に `.build` を保存する)。
  - 次の run の step `Prepare previous successful master` は、reference の worktree を作った後、この印が reference の commit と一致するときだけ `cp -a .build <reference の worktree>/.build` する。ログに `PERF_REFERENCE_BUILD_SEED seeded=true|false` を出す。
  - 守ること 1〜4: 写しは測定の step (current の build) より前。`reference_skip_build` は false のまま (写しは差分 build の入力)。log と jsonl は今と同じく pair 1 で書き直される。`PERF_BUILD_CACHE exact_hit` の意味は変えていない。
  - 守ること 5 (pair 1 の process の値): reference の build の量が減るので、current との差の向きは今と変わりうる。gate はこの値を使わない。build を測定の外の step に出す案は入れていない (237 の記録 6 は残る)。
  - `.build` の持ち主: container は root で動くが、`.build` の最上位は runner が作り (`mkdir -p`)、復元も runner が展開する。container の中の成果物は終了前に読み取りの権限を足している (docs の「CI build cost」)。`cp -a` と印の書き込みが通るかは push の後の run で確かめる。
- [x] 変更の後の秒数と job の所要を比べ、ここに書く。印はこの変更の最初の run が書くので、seed が効くのは 2 本目の run から
  - 1 本目 (3b2bcec の run): `PERF_REFERENCE_BUILD_SEED seeded=false cached=none`。印を書く step は成功した
  - 2 本目 (3a89d23 の run https://github.com/jiikko/swift-smbee/actions/runs/48246502646、2026-12-09): `seeded=true sha=3b2bcec…`。pair 1 の build は current 127.21 s・reference 126.63 s (pair 1 は current → reference の順。`.github/workflows/performance.yml` の `run_current` / `run_reference`)。変更の前の reference は 219〜369 s、current は 146〜236 s。run 1 本の値で、揺れの幅は測っていない
  - `cp -a` と印の書き込みは権限の誤りなく通った (2 本とも step が成功)
