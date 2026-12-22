# 0317 (bug): pipefail のスクリプトで、パイプの後段が入力を読み切らずに終わり、前段の SIGPIPE が失敗に数えられる

起票日: 2026-12-22

## 概要

`set -o pipefail` のスクリプトで、パイプの後段に `grep -q` や `head -n 1` のような「当たった所で読むのを止める」コマンドを置くと、
前段がまだ書いている途中なら SIGPIPE で死に、パイプ全体の rc が 141 になる。issue 278 の `bin/ci/lint-analyze` で踏んだのと
同じ仕組み (あちらは GNU grep の空の `-f`)。278 の修正の後に、同じ仕組みで grep し直した残り。

この Mac (macOS 27, bash 5) で測った値 (`set -o pipefail` の下で `seq 1 200000 | <後段>`):

| 後段 | rc |
|---|---|
| `grep -q 1` | 141 |
| `head -n 1 >/dev/null` | 141 |
| `grep 1 >/dev/null` | 0 |
| `sed -n 1p >/dev/null` | 0 |
| `grep -q 1 <<<"$x"` (here-string) | 0 |

前段の出力がパイプのバッファ (Linux 64KB) に収まって先に書き終わっていれば起きないので、ふだんは緑のまま通り、出力が大きい日にだけ誤る。

## 箇所と、起きたときの誤り方

`git ls-files` のうち Sources / Tests / issues / md を除いた全部を、`| grep …-q` / `--quiet` / `-m` / `| head` と、行末の `|` の次の行の形で grep した (2026-12-22)。
`bin/hooks/pre-push` は here-string で既に避けていた。`bin/ci/test-workflow-tee-status` の `swift --version | head -n 1` は fixture の workflow の文字列で、実行されない。
`bin/e2e/smbcli-smoke.sh` の `… | cmp <file> -` も最初の差で読むのを止めるが、止まるのはどのみち内容が違うときで、rc が 1 か 141 かの違いだけ (`set -e` でどちらも落ちる) なので直していない。

| 箇所 | 誤り方 |
|---|---|
| `bin/ci/check-e2e-class-runners` `is_e2e_file` | 141 を「E2E のファイルでない」と読み、そのクラスを、エラーを出さずに検査から外す (false green)。実装を元に戻して再現した (下) |
| `bin/e2e/container-samba.sh` `samba_ready` | `container logs` が大きいと「まだ準備できていない」と読み、待ちの上限まで回って落ちる |
| `bin/e2e/smoke-real-server.sh` (df / acl の JSON) | `set -e` で smoke が落ちる (出力は小さいので未発生) |
| `bin/ci/network-performance-study-rtt` `cleanup_command` | 許してよい後片付けの失敗を、失敗として返す |
| `bin/ci/test-agent-verifiers` の fake の `gh` | `--log-failed` を見落とした出力を返す (引数は小さいので未発生) |
| `bin/ci/select-xcode-for-swift-version`・`bin/e2e/container-samba.sh` (IP)・`bin/ci/resource-performance-container` の `head -n 1` | 前段の出力は 1〜2 行で、実際には起きない。同じ形を残さないために直した |
| `bin/ci/test-issue-conventions-fixtures`・`bin/ci/test-performance-scripts` の `! … \| grep -Fq` | 当たったときに 141 になると `!` で真になり、当たったのに「含まれない」と落とす (false red)。前段の出力は小さいので未発生 |

## 対応

- 後段を入力を読み切る形にした: `grep -q` → `grep … > /dev/null`、変数を流していたものは here-string、`head -n 1` → `sed -n 1p`
- `bin/ci/test-check-e2e-class-runners` に回帰のシナリオ `long-file` を足した (最初の `requireE2E()` の後に `environment:` 付きの行が 3000 行続くファイル。そのクラスはどの runner にも名前が無いので rc 1 が正しい)

## 進捗

- [x] 直した (commit「fix(ci): pipefail のパイプの後段が入力を読み切らずに終わる形を直す (issue 0317)」)
- [x] 検証: `check-e2e-class-runners`・`test-check-e2e-class-runners` (20 シナリオ)・`test-agent-verifiers`・`test-issue-conventions-fixtures`・`check-swift-version-pins`・`test-performance-scripts` (31 シナリオ)・`select-xcode-for-swift-version` (変える必要の無い経路) が rc 0
- [x] 実装をわざと元に戻して確かめた: `is_e2e_file` を元の `grep -vqE` に戻すと `long-file` が `rc=0, want 1` で落ち、`LongE2ETests` が検査から消える (「1 E2E classes in 1 files」)
- [x] 反証レビュー (opus): 置き換えの前後で、SIGPIPE 以外の場合 (当たる・当たらない・空・読み手の rc 2・`if` / `!`・`set -e`) の判定は同じ。見落としの箇所は無し。採った指摘 2 件: `! … | grep -Fq` の行の誤り方を逆に書いていた (false red が正しい。macOS で再現)、`cmp` の扱いを書いていなかった。`long-file` は約 320KB で Linux のパイプのバッファ (64KB) を大きく超える (Linux では未実行。推論)
- [x] push の後の CI: `6243113` (`f9281e4` を含む) で `bin/ci/verify-agent-push` が rc 0 (2026-12-22)。Test は run 51031053452 の attempt 3。
  attempt 1・2 は GitHub の macOS runner の不足で `build-test` などが始まらずに取り消され、その job だけを回し直した。
  `f9281e4` 単独の Test は最後まで回していない
- 未検証: `container-samba.sh` と `smoke-real-server.sh` は実行していない (この Mac では smoke を回せない。置き換えた式が同じ判定を返すことは上の表で測った)

## 再発防止 (2026-12-22 実装。ユーザーの依頼)

`bin/ci/check-pipefail-early-exit` を足した。シェルスクリプトと workflow の `run:` で、パイプの後段の `grep -q` / `-m` / `--quiet` / `--silent` /
`--max-count` と `head` を `file:line` つきで落とす。`make lint` と `test.yml` の job `pipefail-early-exit` (自己テスト → 本走査) で走る。
行をまたぐ形と、二重引用符の中の `$(...)` も拾う。検出しない形・読めない形・直し方は `--help` が正本。

- pipefail の有無は問わない。source される lib は呼び出し元の pipefail を引き継ぎ、step には後から `shell: bash` が付くため
- 例外の印は作っていない (今の木に要る行が無い)
- 今の木: シェルスクリプト 57 本・`run:` 81 個・パイプ 205 本で該当 0 件、読まなかった `run:` 0 個
- 直す前の `a86df95` に当てると、`f9281e4` で直した 12 行のうち 11 行を報告する。残り 1 行は `test-agent-verifiers` の fake の `gh` で、
  heredoc の本文なので読まない (fixture の文字列と区別できない)
- 自己テスト 47 シナリオ。検査をわざと壊した 86 通りは、どれも自己テストが落ちた

反証レビュー (opus) は 2 周した。

- 1 周目で直したもの: `[[ … ]]||` の後ろの違反がエラーを出さずに見えなくなる / `${…}` の中の引用符で rc 2 か見逃しになる /
  `${{ … }}` の中の引用符と `shell: python` の step で rc 2 / `case` の `;&` で rc 2 / 読めないファイルが 1 本あると他の違反を表示しない /
  値を取る wrapper の flag (`env -u X`) / 直し方の説明 (here-string は末尾に改行を足すので、変数が空だと `-qv` などの判定が逆になる)
- 2 周目で直したもの: 1 周目の修正の退行 (`"${v#'"'}"` で rc 2。`$'\''` と並ぶと間の違反を見逃す) / `case` のパターンの `case)` と `!(`
- 最後の修正の後は 3 周目を頼まず、2 周目の入力を回し直した: 引用符の組み合わせ 211,608 通りで見逃し 0、
  この Mac にある他のスクリプト 830 本で 1 周目の実装からの退行 0
- 直さないと決めたもの (どれも今の木に無く、対応すると検査が複雑になる。再提起するなら、この repo で書かれた実例を添える):
  1 行に詰めた `function f { case …`・`for ((…)) do case …` (rc 2)、`list | grep -q x file` と folded (`run: >`) の字下げの深い行 (誤検出)、
  `sudo -nu root head`・`env --unset X head`・`timeout --signal KILL 5 head`、`shell: /usr/bin/env bash` の step (見逃し。step は `not read` と表示する)
