# 315 (chore): 新しい issue の番号を 4 桁で採れるようにする (検査と README の 3 桁の前提を外す)

起票日: 2026-12-22

## 概要

dotfiles の `scripts/issue_next_number.sh` と共通の issue 規約 (`~/dotfiles/_claude/issue-rules.md`) は、新しい番号を最低 4 桁で出す
(dotfiles の commit「fix(issues): 新規番号を最低4桁で採番する」、2026-12-15)。この repo の `bin/ci/test-issue-conventions` は
3 桁ちょうど (`[0123456789][0123456789][0123456789]-*-*.md`) だけを命名として受け、`issues/README.md` も 3 桁と書いていた。
313 を道具どおり `0313` で起票したところ Issues の CI が命名違反で落ち、313 に改名した。

## 対応方針

ユーザー決定 (2026-12-22): dotfiles は変えず、この repo を 4 桁に合わせる。
却下した案: この repo に 3 桁で出す `bin/next-issue-number` を置く (採番の実装が 2 つになり、999 で同じ問題が残る) /
dotfiles の道具を repo ごとの桁の指定に従わせる (共通の決まりに例外ができる)。

- 検査は番号を 3〜18 桁で受け、重複は 10 進の数値で比べる (`0315` と `315` は同じ番号)
- 種別は英字で始める形に限る (dotfiles の `scripts/lib/issue_numbers.sh` の `issue_max_number` が数える形と揃え、採番の道具に見えない番号を作らせない)
- README の採番の手順は dotfiles の道具を打つ形にする。CLAUDE.md に、316 からの番号は 4 桁のファイル名で探すことを書く

## 進捗

- [x] 直した — commit「fix(issues): 新しい issue の番号を 4 桁で採れるようにし、重複は数値で比べる (issue 315)」と、
  その反証レビューの指摘を直した commit「fix(issues): issue の番号は 18 桁まで・種別は英字始まりで受け、重複の一覧で改行の名前を割らない (issue 315)」
- [x] 確かめた (`LANG=ja_JP.UTF-8`、/bin/bash 3.2.57 と Homebrew の bash 5 で同じ結果): 今の 315 件は緑。0316 は通る。0313 と 313・1000 と done/1000 は重複で落ちる。
  31・全角の 316・種別の無い 0316-x・20 桁の番号・`2026-02-20-x.md`・数字始まりの種別は命名違反で落ちる。改行を含む名前 2 つは偽の重複を出さない
- [x] 変異: 元の 3 桁の検査に戻す → 0316 で赤。数値化を外して文字列で比べる → 0313 と 313 の重複を見逃して緑。
  番号とパスをタブで 1 行に書く形 (1 つ目の commit) → 改行を含む名前 2 つで偽の重複 (レビューで再現)
- [x] 反証レビュー (opus 2 体。壊す / 取り残しと回帰)。P1・P2 なし。P3 の扱い:
  - 直した: 20 桁を超える番号が 64 bit で折り返して別の番号との重複になる / 改行を含む名前で偽の重複 (1 つ目の commit で入った退行) /
    種別に数字や日付を受けて採番の道具から見えない番号ができる / CLAUDE.md の「issue 005 は `issues/005-*.md`」が 4 桁で外れる /
    README の「0315 と 315 は同じ」が道具の引数にも当てはまると読める (`issue_done.sh` はファイル名どおりの桁で探す)
  - 直さない: 検査に自己テストが無く、上の確認と変異は手で当てたもの (今の issues/ だけでは数値化を外す退行が CI で赤にならない)。
    自己テストを足すなら fixture の木を作って検査を回す形になり、この repo の他の CI の検査にも同じ仕組みは無い。
    再提起するなら、検査の退行が実際に入った例を添える
  - 受けた: 新しい 3 桁の番号 (`316-…`) も検査は通す (既にあるファイルと見分けられない。採番の道具が 4 桁で出すことで守る)。
    空の種別 (`001--x.md`) は今回から落ちる (今あるファイルには無い)
- [x] 本 issue 自体は 3 桁の名前で起票した (骨組みの push の時点では、検査がまだ 4 桁を落とすため)
- [x] CI: 先端 d38cafe (この issue の 2 commit を含み、Sources は 03f8162 と同じ) で `bin/ci/verify-agent-push` rc=0。
  Test https://github.com/jiikko/swift-smbee/actions/runs/50956097152 (3 回目の試行で success。1・2 回目と eb88ab8 の run の build-test は
  macOS arm64 の runner の不足 "The job was not acquired by Runner of type hosted" で取り消し) / E2E 50956097320 / Performance 50956097135 (gate PASS、全指標が雑音の範囲) / Issues 50956158780
- [x] 2026-12-22 追記: 上で「直さない」とした自己テストは、ユーザーの依頼で足した — commit「test(issues): issue の番号と命名の検査に fixture の自己テストを足す (issue 315)」と
  「test(issues): 自己テストに期限・日付・リンク・件数の場面を足し、CI でも ja_JP で回す (issue 315)」。`bin/ci/test-issue-conventions-fixtures` (18 場面) を
  Issues の workflow で回す。検査の 5 項目と 2 つの canary を外す変異、数値化を外す変異、番号を `[[:digit:]]` で受ける変異が、どれも狙った場面で赤 (opus の反証レビュー 1 周の指摘を反映)
