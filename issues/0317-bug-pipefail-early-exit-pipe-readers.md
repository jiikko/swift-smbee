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
- [ ] push の後の CI (verify-agent-push)
- 未検証: `container-samba.sh` と `smoke-real-server.sh` は実行していない (この Mac では smoke を回せない。置き換えた式が同じ判定を返すことは上の表で測った)

## 再発防止の案 (未着手。ユーザーの判断待ち)

`make lint` に、pipefail のスクリプトの中の `| grep …-q` / `| head` を落とす字句の検査を足せる。字句なので、行をまたぐ形・関数の中の後段は拾えない。
