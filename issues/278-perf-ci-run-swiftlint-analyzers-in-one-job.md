# 278 (perf): CI の SwiftLint analyzer を 1 つの job にまとめ、プロセスを並べて回す

起票日: 2026-12-17

## 概要

Test workflow の SwiftLint analyzer は、規則と組ごとに 3 本の macOS の job (unused_declaration 1/1・unused_import 1/2・2/2) に分かれ、
どの job もクリーン build を繰り返している (issue 235 の決定)。PR が重なると macOS の runner が足りず、job が 1 時間以上待たされたうえ、
step を 1 つも走らせずに取り消される (2026-12-17 に PR 4 本で起きた)。analyze は 1 コアしか使わないので、1 つの job の中で
swiftlint を組ごとに同時に起こせば、build と runner の割り当てを 1 回にできる。

ユーザー決定 (2026-12-17): 「1 job にまとめて並列」を選んだ (案: job を分けたまま本体を直接起こす / 今のまま、と比べて)。
235 の「規則ごとの matrix に分ける」を置き換える。

## 実測 (2026-12-17)

CI (master の Test の直近 3 run: 49985754523・49990834149・50002318145。job の開始から終わり):

| | macOS の runner の時間 / run | うち analyzer の 3 job |
|---|---:|---:|
| 3 run | 55.1〜57.5 分 | 約 36 分 (unused_import 2 本が 13.5〜15.7 分、unused_declaration 7.1〜9.3 分) |

analyzer の job の内訳 (run 50002318145 の unused_import 2/2): クリーン build 2.5 分、analyze (93 ファイル) 11.4 分。
analyze の起動の行と最後の行の時刻の差で、swiftlint の出力は tee でバッファされるため、ファイルごとの時刻は取れない。

手元 (この Mac・14 コア・CommandLineTools の Swift・製品の target だけの `swift build -v` のログ、unused_import):

| 起こし方 | 30 ファイル | メモ |
|---|---:|---|
| `swift package plugin` 経由 1 本 | 136 秒 | CPU 時間 138 秒 (user 85 + sys 53)。1 コアしか使わない |
| `swift package plugin` 経由 3 本同時 | 117 秒 | package の `.build` の lock で 1 本ずつしか進まない |
| swiftlint 本体を直接 1 本 | 111 秒 | |
| swiftlint 本体を直接 3 本同時 | 68 秒 | 組の分け方 (名前順に 3 つおき) の偏りで 3 倍にならない |

- ファイル 1 本の所要: 37 行のファイル 0.4 秒、`SMBClient.swift` (11,526 行) 40 秒。起動の固定費は小さく、時間はファイルの大きさで決まる。
  同時に起こしたときの下限は、最大のファイルを含む組の所要になる
- 1 本の最大の常駐メモリ (1 本だけで起こしたとき): unused_import の `SMBClient.swift` で約 0.7 GB、製品の target だけの unused_declaration (61 ファイル) で約 1.4 GB
- 3 組を同時に起こしたとき (下の写しの run。`/usr/bin/time -l`): unused_declaration 1,974 MiB (68 秒)・unused_import 1/2 1,557 MiB (141 秒)・
  2/2 1,728 MiB (101 秒)。合計で約 5.3 GB。テストの target を含む CI ではもっと大きい (未実測)。runner の 7 GB に近いので、最初の run で読む

## 変更

- `bin/ci/lint-analyze`: 引数なしで呼ぶと、クリーン build を 1 回行い、`bin/ci/analyzer-rules --units` の組ごとに swiftlint を同時に起こす。
  組ごとに rc と `Done analyzing! … in <その組のファイルの数> files` を確かめ、出力は組ごとに書き出してから順に出す
  (違反の行は group の外にも出す)。`--only-rule [--shard]` は今までどおり 1 本だけを回す
- swiftlint は `swift package plugin` を通さず、`.build/artifacts` の SwiftLintPlugins の binary を直接起こす。使う前に
  `swiftlint version` が Package.resolved の swiftlintplugins のバージョンと同じかを確かめ、違えば断る
- `bin/ci/analyzer-rules`: `--matrix` (GitHub Actions の JSON) を `--units` (1 行に「規則 K/N」) に置き換えた
- `.github/workflows/test.yml`: matrix の 3 job を 1 つの job `SwiftLint analyzer rules` にした。自己テストの job `analyzer-rules` (ubuntu) は残し、
  `needs` を外して並べて走らせる
- 残したもの: 規則の照合・組の数の照合・空の組・module の検査・解析したファイルの数の照合 (どれも組ごとに当てる)。自己テスト
  `bin/ci/test-lint-analyze-shards` は `--units` を見るように直した
- 反証レビュー (opus の read-only 1 体) の指摘で足したもの:
  - 組の出力は全部の組が終わってから log に出るので、analyze の step に 26 分の上限を付け、組ごとの出力と rc を `if: always()` で artifact
    (`swiftlint-analyze-units`、14 日) に上げる (時間切れで job ごと切られると、何も残らなかった)
  - 組ごとに `/usr/bin/time -l` で最大の常駐メモリを取り、runner の CPU の数とメモリと一緒に log に出す
  - `--list-units`: 引数なしの run と同じループで決めた組とファイルを出す。自己テストで、組の一覧が `analyzer-rules --units` と同じで、規則ごとに
    全部のファイルを 1 回ずつ覆うことを確かめる (29 件)。変異: ループが 2/2 の代わりに 1/2 を 2 回起こす形にすると 2 件が赤、戻すと緑
  - Package.resolved のバージョンを読む awk は、次の package の identity で読むのをやめる (swiftlintplugins が version を持たない pin になったとき、別の package の version を読まない)
- 反証レビューで崩れなかった点: rc のファイルが無い・空・kill (137) はどれも失敗に数える / rc≠0 で Done の行がある形と、その逆も失敗 /
  配列の添字は 1 つのループで揃えて作る / plugin は analyze に `--cache-path` を足さず、cwd から設定を探すので、直接起こしても同じ /
  `.build/artifacts` で 2 つ見つかったら断る / bash 3.2 で使える書き方だけ / `needs` を外しても自己テストの job の失敗で workflow は落ちる /
  古い job 名と `--matrix` を参照する所は repo に無い。master に branch protection と ruleset は無い (必須の check の名前は変わらない)

- 2 周目の反証レビュー (直した差分、opus の read-only 1 体): P1・P2 なし。採った P3: upload の失敗で job を落とさない (`continue-on-error`)、
  job の上限を 30 → 34 分にして analyze の step の 26 分が先に効くようにする。採らなかった P3: `--list-units` の組の一覧の検査は、組を
  `analyzer-rules --units` から取るので、落ちた・重なった組しか捕まえず、下の規則ごとの覆いの検査と重なる (残しても害は無い) /
  Package.resolved が 1 行に詰められた・identity の前に state がある形では、別の値を読んでバージョンの照合で断る (誤って通す形は無い。SwiftPM はそう書かない) /
  時間切れのとき、背景の swiftlint は最初の SIGINT で止まらず、upload が書きかけの出力を写すことがある (判定は変わらない)

手元の確かめ (2026-12-17): 写し (`--build-tests` と SMBeeTests の module の検査を外し、included を `Sources` だけにした設定) で 3 組を同時に起こした。
unused_import の 2 組は 31 ファイルずつ通り、unused_declaration はテストからだけ使う宣言を違反として出して rc=2 で失敗し、全部の組の出力の後に全体が rc=1 で終わった
(違反のある組だけを失敗に数えることの確かめ)。Package.resolved のバージョンを書き換えた写しでは、build の前に rc=1 で断った。
本物のスクリプトは、この Mac では `--build-tests` の build が通らない (sourcekitd と XCTest) ので、CI で初めて最後まで走る

## 見込みと確かめること

- 見込み (未実測): macOS の job が 1 run あたり 7 本 → 5 本。analyzer の runner の時間は約 36 分 → 約 13 分
  (build 2.5 分 + CPU 時間の和 約 29 分を runner のコアの数で割った分。macos-26 の標準の runner のコアの数は未確認)。run の所要はほぼ同じ
- [x] 最初の CI の run で: job の所要、組ごとの所要と最大の常駐メモリ、`Done analyzing` のファイルの数、違反 0 (下の「最初の CI の run」)
- [x] runner のコアの数を job のログで確かめる: 3 CPU・7,168 MiB

## 最初の CI の run (2026-12-17、commit「ci: SwiftLint analyzer を 1 つの job にまとめ…」、run 50031052303・job 154228851389)

| | 所要 | 最大の常駐メモリ | ファイル | 違反 |
|---|---:|---:|---:|---:|
| job 全体 (最初の step から summary まで) | 23 分 13 秒 | | | |
| クリーン build (`--build-tests`) | 3 分 9 秒 | | | |
| unused_declaration 1/1 | 426 秒 (7.1 分) | 1,689 MiB | 188 (全部) | 0 |
| unused_import 1/2 | 1,154 秒 (19.2 分) | 1,734 MiB | 94 | 0 |
| unused_import 2/2 | 1,139 秒 (19.0 分) | 2,044 MiB | 94 (2 組で 188) | 0 |

- 3 組の最大の常駐メモリの和は約 5.4 GB (runner の 7 GB の中で、落ちてはいない)
- macOS の runner の時間: analyzer は 3 job の約 36 分 → 1 job の約 23 分 (約 13 分減)。macOS の job は 1 run あたり 7 本 → 5 本
- 同時に起こすと 1 組が遅くなる: unused_import の 1 組は、job を分けていたとき (runner を 1 本で使う) の analyze 11.4 分から約 19 分に延びた
  (同じ 94 ファイル前後。1.7 倍)。CPU (3 コアに 3 本と runner の agent) とメモリのどちらが効いているかは、この run の log では分からない (未切り分け)
- そのため analyzer の門を通るまでの時間は延びた: job を分けていたときは runner が揃えば約 14〜16 分、今は約 23 分。
  runner の待ち (macOS の job が runner を得られず 1 時間を超えて取り消される) は job の数が減る分だけ減る見込みだが、未実測
- unused_declaration は 7 分で終わり、残りの 12 分は 1 コアが空く。組を細かく分けて 3 本の枠で順に回せば、和の約 45 分 ÷ 3 ≈ 15 分まで縮む見込み
  (未実測。bash 3.2 に `wait -n` が無いので枠の実装が要る)。→ 2026-12-17 にユーザーが「analyzer を枠で順に回す案で進めて」と決め、下の「枠で順に回す」で入れた
- analyze の step の 22.5 分は、step の上限 26 分に対して余裕が 3.5 分しか無かったので、step の上限を 40 分・job の上限を 48 分に広げた
  (止まったときのための上限。門の時間の目標ではない)
- 2 回目 (commit「ci: analyzer の job の上限を広げ…」、run 50039976526・job 154259514441): job 22 分 5 秒、build 3 分 33 秒、
  unused_declaration 426 秒 (1,702 MiB)・unused_import 1/2 1,054 秒 (1,787 MiB)・2/2 1,038 秒 (2,071 MiB)、違反 0、ファイルの数は全部。
  1 回目とほぼ同じ (unused_import は 1 回目より約 1.7 分短い)。`bin/ci/verify-agent-push` は成功
- 同じ run の build-test と SwiftLint (strict) は runner を得られず取り消された (「not acquired by Runner … capacity constraints」。step は 1 つも走っていない)
- [x] 失敗の経路: 違反のある組だけが rc≠0 になり、全部の組の出力が出て job が落ちること (上の手元の写しで確かめた)

## 関連

- [235](done/235-ci-swiftlint-analyze-job-duration-approaching-timeout.md): 規則と組で job を分けた決定 (この issue が置き換える)
- [083](done/083-ci-swiftlint-analyzer-unused-declaration.md): analyzer を CI に入れた

## 枠で順に回す (2026-12-17、ユーザー決定「analyzer を枠で順に回す案で進めて」)

- `bin/ci/analyzer-rules`: unused_import を 2 組 → 7 組に分ける (1 組 5 分前後の見込み。最大のファイル SMBClient.swift は全体 4.9 MB の約 11%)
- `bin/ci/lint-analyze`: 組を CPU の数 (`SMBEE_LINT_ANALYZE_JOBS` で替えられる。1〜999。build の前に確かめる) の枠で一覧の順に取って回す。
  組を取った印は `mkdir` (1 つの枠だけが成功する)。取れなかった組・rc のファイルの無い組は、今までどおり失敗に数える。終わった組をその場で 1 行出す
- 見込み (未実測): 1 回目の run の和 約 45 分 ÷ 3 枠 ≈ 15 分 + build 3 分 ≈ job 18〜19 分 (今は約 22 分)
- 手元の確かめ (写し・製品の target だけ・3 枠): 8 組を 3 枠で 1 回ずつ取り、unused_import の 7 組は 0 違反で全部のファイルを解析し、
  違反のある unused_declaration だけを失敗に数えて rc=1。自己テスト 38 件 (`SMBEE_LINT_ANALYZE_JOBS` の 0・abc・1000・全角の 3 を断る検査を含む)
- [x] CI の run で job の所要と組ごとの所要を読み、見込みと比べる: **見込みに届かなかった。job 23.7 分 (前の 2 組の形は約 22 分、見込みは 18〜19 分)**。
  Test run 50062419903 (commit 7c3b24bf)・job 154336644780 の log の時刻から:
  - resolve 41 秒、クリーン build 約 3.2 分 (13:33:20 → 最初の組の開始 13:36:35)、組を回す区間 19.5 分 (13:36:35 → 13:56:04)
  - 組ごと (rc=0): unused_declaration 442 秒、unused_import 1/7〜7/7 が 489・373・493・425・442・303・287 秒。和は 3254 秒 (54 分)。2 組の形の和 約 45 分より 9 分多い
  - 3 枠で 3 巡した。最後の巡は 7/7 と 6/7 の 2 組だけで、1 枠が 13:52 から 4 分空いた
  - 和が増えた理由は確かめていない。組を細かくしても、組ごとに解析の前の準備 (compiler の引数の読み込みなど) を繰り返すからだと考えている (未確認)
  - 次の手の候補 (未決): 組の数を枠の数の倍数 (3・6) に寄せる / 長い組を先に取る / 2 組の形へ戻す。どれも和と最後の巡の空きを比べてから決める
- [x] 組を 3 枠の倍数に寄せる (ユーザー指示 2026-12-17「analyzer の組を 3 の倍数に寄せて試して」): unused_import を 5 組にし、全部で 6 組・3 枠で 2 巡
  (commit「ci: unused_import を 5 組にし…」)。CI の run で job の所要・組ごとの所要と和を、7 組の run (23.7 分・和 54 分) と 2 組の形 (約 22 分) と比べる
  - 結果 (Test run 50167964725・job 154708459290、先頭 75abe5b): **job 21.8 分**。clean build 約 3.5 分、組を回す区間 17.4 分。
    組ごと: unused_declaration 407 秒、unused_import 1/5〜5/5 が 515・478・609・564・531 秒。和 3104 秒 (51.7 分)。2 巡目は 3 組がほぼ同時に終わり、空きは無かった
  - 7 組 (23.7 分) より 1.9 分短く、2 組の形 (約 22 分) とほぼ同じ。組を細かくしても和は 45 → 52〜54 分に増え、1 組あたりの所要は
    同時に 3 本走ることで延びる (単独 1 組 11.4 分の測定と、sys の時間の多さ)。組の分け方だけでは 20 分を切れない見込み
  - 2 回目 (Test run 50182716119、先頭 475cc10): job 20.7 分、組ごとに 365・526・456・593・546・501 秒 (和 2987 秒)
  - [x] 枠を 2 に減らして測る (ユーザー指示 2026-12-18「analyzer は組を 2 本に減らして試して」)。test.yml の step に `SMBEE_LINT_ANALYZE_JOBS: "2"`。
    組は 6 のまま (2 の倍数)。log の「6 unit(s) in 2 slot(s)」で効いたことを確かめ、job の所要と組ごとの所要を 6 組 3 枠の 2 回 (21.8・20.7 分) と比べる
  - 結果 (Test run 50222550820・job 154893309184、先頭 8158ea5): log に「6 unit(s) in 2 slot(s)」。**job 23.1 分** (3 枠の 2 回は 21.8・20.7 分)。
    組ごとに 331・401・415・392・391・350 秒 (和 2280 秒 = 38 分。3 枠では 2987〜3104 秒)。1 組ずつは 2〜3 割速くなったが、3 巡になって job は延びた。
    枠は 3 (指定しなければ CPU の数) に戻した
  - 次の手の候補 (未決): analyze 自体を減らす (変わったファイルだけを解析する等) / 枠を 2 に減らして 1 本あたりの延びを抑える。runner は 3 CPU のまま
- 2026-12-17 に別の run (50039976526、2 組を同時に回した形) で採った各組の `/usr/bin/time` 相当の値 (job の log の time の行): unused_import の組は
  user 約 6 分・sys 約 10 分・実時間 約 1050 秒、swap 0 回、major page fault 約 2 千、page reclaim 約 175 万、非自発の context switch 約 150 万。
  メモリ不足の仮説 (swap) は外れた。sys の時間は VM の page の回収と CPU の取り合いから来ている。単独で回すと (以前の別 job の形) 1 組 11.4 分、同時だと約 17.5 分
- 反証レビュー (opus の read-only 1 体、commit「ci: analyzer の組を細かく分け…」): 偽の緑になる経路は無かった (組は mkdir で 1 枠だけが取る /
  回らなかった組は rc のファイルが無く失敗に数える / 枠が途中で死んでも残りの組は他の枠が取る / scratch は組を取る前に消す / 出力は組ごとのファイル /
  bash 3.2 の `set -u` で空の配列も通る)。採った P3: `SMBEE_LINT_ANALYZE_JOBS=08` が検査を通り、`for (( ))` が 8 進として読んで build の後に落ちた
  → 10 進に直し、自己テストに `00` を足した / 自己テストは呼び出し元の `SMBEE_LINT_ANALYZE_JOBS` を外す。
  受け入れた P3: 組を取る仕組み (mkdir の印) を壊す変異 (`|| continue` → `|| true`) は、同じ組を 2 枠が同じ出力へ回しても緑になりうるが、
  自己テストは build をしないので検査できない (CI の所要と組ごとの行で見る) / 手元の Mac では枠が CPU の数 (最大 8) になり、メモリは最大で約 6 GB /
  `make lint-analyze` を 2 本同時に回すと scratch を消し合う (前からある形。失敗に数えられ、緑にはならない)
- 2026-12-18: 287 を done にした (性能の job と strict lint の移設)。analyzer の job の短縮はこの issue で継続

## 変わったファイルだけに unused_import を当てる (2026-12-22、ユーザー決定)

ユーザー決定 (2026-12-22): 「変わったファイルだけ」を選んだ。比べた案は「unused_import から Tests を外す」(直近 6 か月で Tests の import を外した
commit が 6 本以上あり、CI が拾っている) と「今のまま」。受け入れた損失: ほかのファイルの変更で使われなくなった import は、毎日の全部のファイルの run で見つかる。

- 根拠の数: 組の所要の和 約 45〜52 分のうち unused_import が 38〜45 分 (unused_declaration は 7 分)。unused_import は 1 ファイルの中の参照だけで判定し、
  Tests が全体のバイト数の 2/3 (3.4 MB 対 Sources 1.7 MB)
- `bin/ci/lint-analyze --changed-since <commit>`: 1 ファイルの規則 (`bin/ci/analyzer-rules --per-file`) を、その commit から作業ツリーまでに変わった・足した Swift の
  ファイル (rename の新しいパス・untracked を含む。`-z` で読む) だけに当てる。ほかの規則は全部のファイル。全部のファイルの判定を変えうる入力 (Package.swift・
  Package.resolved・.swift-version・.swiftlint.yml・lint-analyze・analyzer-rules・swiftlint-analyze.yml・test.yml) が変わったら全部のファイル。変わったファイルが 1 ファイルの規則の組に
  全部入ったことを数で突き合わせ、違えば rc=1 (パスの形が find と食い違うと、見ないまま緑になるため)
- CI: job の中身を `.github/workflows/swiftlint-analyze.yml` (workflow_call・毎日の schedule・workflow_dispatch) に移し、test.yml の job はそれを呼ぶ。
  pull request は base から、master への push は Test が最後に成功した master の push の commit から比べる。比べる commit を決められない・取れないときは全部のファイル
- 自己テスト (`bin/ci/test-lint-analyze-shards`、57 件。bash 5 と /bin/bash 3.2 で緑): 一時の git repo に写し、変わっていない・作業ツリーの変更・rename・削除・untracked・
  commit 済み・非 ASCII の名前 (core.quotePath=true)・共通の入力 8 つ・`./Sources` の形 (rc=1)・不正な commit を確かめる。
  変異で赤を確かめた: 絞り込みを外す (5 件赤)・Package の 2 つを共通の入力から外す (1 件赤)・rename を落とす (3 件赤)・`-z` で読まない (4 件赤)・突き合わせを外す (1 件赤)
- 反証レビュー 1 周目 (opus の read-only 1 体): P1 なし。採った P2: (1) push の起点を `github.event.before` にすると、赤で終わった・取り消された run の commit の
  ファイルを次の push が見ないまま緑にする → 最後に成功した Test の commit を起点にした (2) git の引用した名前・included の `./Sources` の形で、変わったファイルが組に
  入らないまま緑になる → `-z` と数の突き合わせ。採った P3: 共通の入力に workflow を足し、自己テストで 7 つを 1 つずつ変える。記録した P3: CI 側 (式・fetch の step・
  shallow の diff) は自己テストに無く、push の後の log で確かめる / `swiftpm-resolve-then` が Package.resolved を書き換えると毎回全部のファイルになる (未確認。log の
  `-> analyzing every file` で見る) / check の名前が `SwiftLint analyzer rules / SwiftLint analyzer rules` になる (verify-agent-push は workflow の名前で照合する。
  master に branch protection は無い) / pull request の base が古いと base 側の変更も入る (多く見る向き)
- 反証レビュー 2 周目 (直した差分、opus の read-only 1 体): P1・P2 なし。起点の決め方は「成功した run の commit の木と HEAD の木の diff」で成り立つので、
  rerun・run の順と commit の順のずれ・force push・今走っている run・gh の失敗のどれでも崩れなかった。突き合わせの検査も偽の緑を作れなかった。
  採った P3: test.yml を共通の入力に足す (analyze の job を止めた run が成功に数えられると、その間の変更を見ないまま起点が進む) / summary の行が
  sha を 2 回出していた / 自己テストの一時の repo の git から GIT_DIR・GIT_WORK_TREE・GIT_INDEX_FILE を外す。
  記録した P3: runner の image (Xcode・SDK) が変わっても全部のファイルには回らない (毎日の run が拾う) / 手元の Mac で大文字小文字だけを変えた rename は rc=1 になりうる (未確認。緑にはならない)
- [x] push の後の CI で: log の `N Swift file(s) changed since …` の行、job の所要 (見込み約 10〜11 分: build 3 分 + unused_declaration 7 分) (2026-12-22)
  - 変わったファイルが 0 件の run (workflow_dispatch・changed-since=866202c、run 50984143497): unused_import の 5 組は全部「not analyzed」、
    unused_declaration 1/1 が 267 秒、job の所要 8 分 19 秒 (見込みより短い)
  - 検査そのものを変えた push (b3e8363、run 50985695833): 共通の入力 (workflow・analyzer-rules・lint-analyze) が変わったので全部のファイル (6 組、3 slot)。
    job の所要 18 分 25 秒、unused_declaration 346 秒・unused_import の各組 441〜495 秒
- 不具合 (2026-12-22): 自己テスト (job analyzer-rules、ubuntu) が `--changed-since` の最初の場面で何も出さずに rc=1。
  変わったファイルが 0 件のとき、`shard_files` の `grep -Fxf <空のファイル>` は GNU grep だと入力を読まずに終わり、前段が SIGPIPE で落ちて
  pipefail の rc 141 を lint-analyze が返していた (macOS の BSD grep は入力を読み切るので手元では緑。CI でも 866202c の run は取り消され、
  b3e8363 が最初に最後まで走った run)。本番の analyze の job は macos-26 (BSD grep) で回るので、落ちるのは ubuntu の自己テストだけ (本番は未実測。commit 0a48e44 の message の「本番の push でも落ちる」は誤り)。
  直し方: 絞り込みを入力を読み切る awk にし、パイプの後段の `grep -q` (lint-analyze・analyzer-rules・自己テストの 4 か所) も `grep … > /dev/null` にした。
  自己テストは、lint-analyze が落ちたら rc と stderr を出してから止まるようにした (今回は何も出さずに止まった)。
  macOS では直す前のコードも緑なので、この退行は手元の変異では見えない。手元で確かめるなら bin/ci/swift-image の container で自己テストを回す。
  確認: 直す前の木を Linux の swift の container (bin/ci/swift-image) で回して rc=141 を再現、直した木で 57 checks 0 failed (Linux・macOS の bash 5・bash 3.2)
- [ ] 毎日の schedule の run が全部のファイルで回ったこと
