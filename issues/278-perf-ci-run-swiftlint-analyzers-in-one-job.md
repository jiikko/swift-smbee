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
- [ ] 最初の CI の run で: job の所要、組ごとの所要と最大の常駐メモリ、`Done analyzing` のファイルの数 (unused_declaration は全部、unused_import は 2 組の和が全部)、違反 0。
  メモリで遅くなる・落ちるなら、同時に起こす数を 2 本に絞る (unused_import の 2 組を続けて回す) か、組を job に戻すかを決め直す
- [ ] runner のコアの数を job のログで確かめる (足りなければ、組の数と同時に起こす数を見直す)
- [x] 失敗の経路: 違反のある組だけが rc≠0 になり、全部の組の出力が出て job が落ちること (上の手元の写しで確かめた)

## 関連

- [235](done/235-ci-swiftlint-analyze-job-duration-approaching-timeout.md): 規則と組で job を分けた決定 (この issue が置き換える)
- [083](done/083-ci-swiftlint-analyzer-unused-declaration.md): analyzer を CI に入れた
