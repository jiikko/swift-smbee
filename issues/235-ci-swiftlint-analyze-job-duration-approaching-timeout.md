# 235 (ci): swiftlint-analyze の job の所要が 10 月の約 2 倍に伸び、上限の 30 分に近づいている

起票日: 2026-12-05

## 概要

Test workflow の job `swiftlint-analyze` (`bin/ci/lint-analyze`) の所要が、2026-10 の初めの 8〜12 分 (表では 7.7〜12.3 分) から 2026-12-05 の 18〜22 分に伸びた。`timeout-minutes: 30` まで 8 分ほどしか残っていない。
上限を超えると、コードに問題が無くても Test が赤になり、`bin/ci/verify-agent-push` が通らなくなる。Test workflow の中ではこの job が最長。push の後の待ち全体は Performance の方が長い (2026-12-05 の 2 push で、Test の終了より 6〜9 分遅い)。

ci の監査 (2026-12-05。forge Minimum+。3 体 + クロスレビュー) の発見。3 体が一致した。型は C4 (時間を食っている step)。

## 詳細

### 実測 (gh の API で取った job の開始〜終了。master の成功した Test の run のうち、取得した 60 件の新しい方 6 件と古い方 6 件)

| 日付 | run | 所要 |
|---|---|---|
| 2026-10-01 | 36840420621 | 9.1 分 |
| 2026-10-01 | 36871398309 | 7.7 分 |
| 2026-10-01 | 36900104293 | 11.2 分 |
| 2026-10-01 | 36936767905 | 12.3 分 |
| 2026-10-02 | 36957969253 | 9.2 分 |
| 2026-10-02 | 37006489498 | 10.9 分 |
| 2026-12-05 | 47453876948 | 17.6 分 |
| 2026-12-05 | 47457727272 | 19.2 分 |
| 2026-12-05 | 47479861526 | 19.9 分 |
| 2026-12-05 | 47481811494 | 22.3 分 |
| 2026-12-05 | 47487873643 | 22.2 分 |
| 2026-12-05 | 47505375809 | 19.6 分 |

- run 47487873643 の step の内訳: `Resolve packages` 30 秒、`Analyze against a clean verbose build` 21 分 30 秒。伸びているのは `bin/ci/lint-analyze` の中。
- 同じ commit (08a0971) の job のログから、反証レビューが取った内訳: クリーン build 2 分 18 秒、`swiftlint analyze` が始まってから 1 ファイル目の `Analyzing` まで約 3 分、ファイルごとの analyze 13.6 分。大半は analyze の本体。
- 監査の 3 体は 12 月の最大を 26 分と報告した (自分が取った 6 件の最大は 22.3 分。26 分の run は確かめていない)。
- 間の 48 件は所要を取っていない。いつ・どの変更で伸びたかは未測定。

### 採用したときの前提との差

[done/083](done/083-ci-swiftlint-analyzer-unused-declaration.md) が analyzer を入れたときの実測は、手元で build 34 秒 + analyze 135 秒、対象は 55 files (`Done analyzing! … in 55 files`)。今の CI のログは `in 139 files` で、`find Sources Tests -name '*.swift' | wc -l` の 139 (2026-12-05) と一致する。前提が変わったときに見直す仕組みは無かった。

### 伸びた理由の仮説 (どれも未確認)

- ファイルの数と行数の増加 (55 → 139)。
- CI のログ約 39.7 万行のうち `Apple Swift version` の行が約 20 万行、という監査の報告がある。`bin/ci/lint-analyze` は `compile.log` をファイルへ書くので、build の出力ではない。この行は `swiftlint analyze` が始まった後に出ている。`compile.log` の `-v` が、analyze が compiler へ渡す引数に入っている疑い。
- macOS runner のコア数と、手元との差。
- build tool plugin (`SwiftLintBuildToolPlugin`) の lint が、クリーン build の中でもう一度走っている分 (build は全体で 2 分強なので、削れるのはその中)。

### 発火条件

所要が 30 分を超えた run。自分が取った最大 (22.3 分) からは 7.7 分、監査の報告の最大 (26 分) からは 4 分。同じ日の 6 run の中でも 17.6〜22.3 分と 5 分近く揺れている。超えると job が取り消され、Test が赤になる。

## 対応方針

**直す前に内訳を測る。** 大きな区切り (build・analyze の前段・ファイルごとの analyze) は既存の run のログの時刻で取れる (上の内訳)。残りは、`Analyzing` の行の時刻の差から target ごと・ファイルごとの所要を取ることと、10 月の run の同じ内訳と比べること。手元でも取り、コア数を控える。

そのうえでの選択肢 (ユーザー判断):

| 案 | 何が起きるか | 失うもの |
|---|---|---|
| a. 出力を減らす・重複した lint を外すなど、内訳で分かった無駄を削る | 所要が縮む (量は内訳しだい) | なし (内訳に無駄が無ければ効果も無い) |
| b. target ごとに job を分ける | 1 job の所要が縮む | クリーン build が job の数だけ増える。`unused_declaration` は複数のファイルを見て判定するので、ファイル単位では分けられない。target で分けても、SMBee の宣言を smbcli・Tests だけが使っている場合に偽の違反になる |
| c. `timeout-minutes` を延ばす | 上限での赤が遠のく | 所要の伸びに気づくのが遅れる。push の後の待ちは縮まない |
| d. 依存の build だけを cache で温め、SMBee・smbcli・SMBeeTests だけをクリーンに build する | build の分 (全体で 2 分強) の一部が縮む | `lint-analyze` の「走っていない緑」を落とす検査 (module 名の検査) の前提を保つ確認が要る |

採らない案:

- 「変更したファイルだけ analyze する」: `unused_declaration` は他のファイルからの参照を見るので、対象を絞ると偽の緑になる。
- 「Swift のファイルが変わった push だけ走らせる」: 監査の集計で、コードを含む push が 90 件に対し docs だけの push は 3 件。省ける run がほとんど無い。

所要の見張り: まず job summary に所要を毎回書くだけにする。「N 分を超えたら warning」は壁時計の閾値で、runner の揺れで日常的に出ると読まれなくなる。分布を見てから決める。

## 関連ファイル

- `.github/workflows/test.yml` (job `swiftlint-analyze`)
- `bin/ci/lint-analyze`
- [done/083](done/083-ci-swiftlint-analyzer-unused-declaration.md)

## 進捗

- [x] 所要の内訳を CI で測る (2026-12-09、run 47598869498・29.1 分): job の開始から analyze の開始まで 4 分 49 秒、最初の `Analyzing` の前の `Collecting` に 4 分 37 秒、144 ファイルの analyze に 19 分 26 秒。遅いファイルは SMBClient.swift 93 秒、SMBUnsentRequestActivationTests 59 秒、SMBWireDiagnosticsTests 51 秒、SMBeeTestSupport 43 秒、SMBReadPipelineTests 41 秒。ログには `Apple Swift version` の行が 208,152 行あった。
- [x] 間の run の所要を取り、伸びた時期を特定する (104 run): 9/25〜10/4 は 8〜12 分、10/6〜10/14 に 17〜20 分へ伸び、その後は 15〜26 分。Swift のファイル数と行数 (b809c9b 69 ファイル 51.6k 行 → 643c50b 87・79.3k → HEAD 157・98.7k) の増え方と所要は比例していない。
- [x] 原因の候補を手元で測る (2026-12-09、この Mac・CommandLineTools の Swift 6.4、製品の target だけ (56 ファイル) の `swift build -v --build-system native` のログ):
  - `-v` が付いたままのログを analyze に渡すと、15 分たっても `Collecting` が 16 ファイル目までで、止めた (`Apple Swift version` が 1,017 行)。
  - 同じログの swiftc の行から ` -v ` を外すと、全部 (56 ファイル) を 184 秒で終え、`Apple Swift version` は 0 行。違反は 190 件 (テストの target が無いので出る unused_declaration。前に既定の build system のログ (-v なし) で測った数と同じ)。
  - CI の 208,152 行は、analyze が swiftc の引数の `-v` を SourceKit に渡し、要求のたびに driver がバージョンの行を出していた、で説明が付く。
- [x] 案 a として `bin/ci/lint-analyze` で compile.log の swiftc の行から `-v` を外した写しを analyze に渡す (build は今と同じ `swift build -v`。`-v` を外すのは analyze が読む写しだけ)。
- [x] push の後の run で確かめた (2026-12-09、run 48241925029、3b2bcec): 違反は 0 件のまま、`Apple Swift version` は 208,152 行 → 0 行 (job のログは約 1,300 行)。**所要は縮まなかった**: job は 29.0 分 (06:16:08〜06:45:09)。build 4 分 12 秒、`Collecting` は 4 分 37 秒 → 1 分 39 秒に縮んだが、`Analyzing` が 19 分 26 秒 → 22 分 07 秒に伸び、analyze の全体は約 24 分で前と同じ。1 run なので揺れ (同じ設定の run で 15〜26 分) と区別できないが、所要の原因が -v だという仮説は支えられなかった。
  - 手元の A/B の差 (15 分たっても 16 ファイル対 184 秒) は CI で再現しなかった。手元の -v ありの run で何が遅かったかは調べていない (同じ時刻に SourceKitService が 1 つ常駐していた以外、条件の違いを控えていない)。
  - 変更は戻さずに残した: ログを読める大きさにする効果があり、検出は変わらない。コメントから所要の主張を外した。
- [x] 遅いファイルの所要が何で決まるかを手元で測る (2026-12-09、ユーザーが「遅いファイルを先に測る」を選んだ。この Mac・14 コア・CommandLineTools の Swift・製品の target だけ (58 ファイル) の `swift build -v` のログから `-v` を外して渡した。手順は `bin/ci/lint-analyze` と同じ plugin の `analyze`):
  - 規則を分けた所要 (壁時計。build を除く): 両方 201 秒・`--only-rule unused_import` 144 秒・`--only-rule unused_declaration` 39 秒。**所要の約 4 分の 3 は unused_import**。unused_declaration は違反 190 件 (テストの target が無いので出る。前回と同じ数) を出しても速い
  - ファイルごとの所要は**手元では取れなかった**: plugin を通した出力は 4 回のまとまり (344・221・159・62 行) で届き、`Analyzing` の行の時刻の差はファイルの所要を表さない (遅く見えたのは、まとまりの直前の行のファイル。規則で変わる)。CI のログの時刻の差 (SMBClient.swift 93 秒など) も同じ理由でファイルの所要と読めるかは未確認。ファイルの大きさとの比例は判定できない
  - 次に測るなら: unused_import だけを外した CI の run で job の所要を取る (規則の分け方が CI でも同じ比なら、unused_import を別の job にする・頻度を下げる案が候補になる)。unused_import を外すと、191 のような余計な import が push の後に分からなくなる (issue 191 の `SMBConnectFailure.swift` の実例) ので、外すなら代わりの検査を決めてから
- [x] 対策の決定 (2026-12-09): **job を規則ごとの matrix (unused_import・unused_declaration) に分けて並べ、job summary に所要を書く。timeout は 30 分のまま**。ユーザーの指示「opus に 3 回相談した上で判断を決めてよい」により、観点を分けた opus の read-only 3 体 (案を出す・案を壊す・過去の決定と CI の実データ) に相談した。2 体が分割を推し、1 体は「macOS の job が 1 つ増えて同時実行の上限 (未確認だが 5) で待ちが出うるので、先に CI で規則の比を測ってから」とした
  - 採った理由: 規則で分けるなら、どちらの job も全部の target とファイルを見るので、案 b (target で分ける) の偽の違反は起きない。分けた最初の run が CI での規則ごとの比の実測を兼ねる。他の macOS の job は 8 分以内に終わるので、待ちが出ても短い。見込みは unused_import の job が 20〜22 分、unused_declaration が 10 分前後 (手元の比からの見積もりで、未実測)
  - 採らなかった案: unused_import を CI から外す・頻度を下げる (191 の余計な import を捕まえたのはこの job だけで、この Mac では analyze が回らない) / timeout だけ延ばす (伸びに気づくのが遅れる。分けても 30 分に近づいたら次の手として残す) / 依存の build の cache (縮むのは build の一部だけで、所要の大半は analyze)
  - CI のデータ (相談の 1 体が取った master の Test の 20 run): 12/06〜12/09 は 23〜29 分が大半で、15 分台が 2 run。上限で取り消された run は 0 件。`bin/ci/verify-agent-push` は workflow の結論を待ち job 名を見ないので、分けても壊れない。master に branch protection は無い (404)
  - 記録: run 47667212304 の analyze は時間切れでなく `swift-plugin-server produced malformed response` で落ちていた (どの issue にも記録が無かった)。また出たら flaky として起票する
  - 変更: `.github/workflows/test.yml` の job `swiftlint-analyze` に matrix と所要の step、`bin/ci/lint-analyze` の冒頭の入口の説明
- [x] 実装の反証レビュー (2026-12-09、opus の read-only 1 体): P2 (直した): `--only-rule` は設定の analyzer_rules を読まないので、手で書いた matrix だと yml に足した規則を CI が回さないまま緑になる → matrix を `.swiftlint.yml` から作る job `analyzer-rules` (`bin/ci/analyzer-rules --json`。一覧が空なら rc=1) を足し、`bin/ci/lint-analyze` は一覧に無い `--only-rule` を build の前に拒否する。確かめた: 空の一覧 → rc=1 / コメント付きの行と後ろの別の key → `["a","b"]` / 綴りの誤り → 拒否。P3 (受容): analyze が 0 ファイルを見て緑になる形は、分割の前からある (build のログの module 名だけを見ている)。所要の step は `ANALYZE_STARTED` が無いと 0 から数える (最初の step が落ちたときだけ)
- [ ] 分けた後の CI の run で、2 つの job の所要と `Done analyzing! … in <全ファイル> files`・違反 0 件を確かめる (3 run 以上。同じ設定で 15〜26 分揺れる)。unused_import の job が 22 分を超え続けるなら、unused_import をファイルの一覧で分ける (unused_import がファイルごとに判定するかは未確認)
  - run 1 (2026-12-09、5dac1ef、Test run 48276472595): unused_import 22 分 44 秒 / unused_declaration 8 分 04 秒 (job の開始から終わりまで。どちらも `Done analyzing! Found 0 violations, 0 serious in 162 files.`)。分ける前の 1 本の job は 23〜29 分。Test workflow の最長は unused_import の job で、所要は分ける前とあまり変わらない (unused_declaration の分だけ短い)。見込み (20〜22 分) より少し長い
  - run 2 (2026-12-09、070b7f3、Test run 48289979564): unused_import 22 分 26 秒 / unused_declaration 7 分 28 秒 (どちらも `Done analyzing! Found 0 violations, 0 serious in 163 files.`)
- [x] 所要の見張り (2026-12-09): job summary に `swiftlint-analyze <規則>: Xm Ys (from the first step)` を毎 run 書く (`if: always()`)。閾値の warning は分布を見てから決める
