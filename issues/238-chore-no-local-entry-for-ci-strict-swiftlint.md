# 238 (chore): 手元から CI と同じ strict SwiftLint を回す入口 (make lint) が無い

起票日: 2026-12-05

## 概要

CI の job `SwiftLint (strict)` (`.github/workflows/test.yml` の `swiftlint`) は warning を 1 つでも落とす。手元には、同じ検査を回す入口が無い。`Makefile` の lint の target は `lint-analyze` (analyzer rules) だけで、CLAUDE.md の手順にも strict の lint は出てこない。
その結果、「手元では `make lint-analyze` と `make test` が緑、push したら CI の strict lint が赤」が、振り返りの issue に 3 回書かれている。

lint-from-done の監査 (2026-12-05。forge Minimum+。3 体 + クロスレビュー) の発見。2 体が同じ指摘を出した。

## 詳細

### 今の入口 (origin/master。2026-12-05)

| 検査 | CI | 手元の入口 |
|---|---|---|
| strict lint (warning も落とす) | `test.yml` の job `swiftlint`: `swift package plugin --allow-writing-to-package-directory swiftlint -- lint --strict --no-cache` | 無い (上のコマンドを手で打つ) |
| analyzer rules | job `swiftlint-analyze`: `bin/ci/lint-analyze` | `make lint-analyze` |
| build 中の lint | job `build-test` の `swift build` でも同じ plugin が走る (表示だけ) | `swift build` の build tool plugin。`--strict` を渡さないので、warning は表示されるだけで build は落ちない |

`make test` は build tool plugin の lint を通るが、`--strict` ではないので warning (trailing comma など) では止まらない。

### 再発の記録

- [done/101](done/101-retro-075-2026-10-01.md) の 2: `make lint-analyze` を回した後にテストへ 1 行足し、CI の `SwiftLint (strict)` が trailing comma で落ちた。「CLAUDE.md の smoke の節に strict lint のコマンドを並べる案もある (局所)。実行はユーザー判断」と書いて、実行されていない。
- [done/107](done/107-retro-m3-reland-retirement-primitive-2026-10-05.md) の 6: 後から足した修正が CI の strict SwiftLint を落とした。手元で回していたのは `make lint-analyze` だけ。memory への追記で閉じた。
- [done/114](done/114-retro-106-commit5-m1-m4-2026-10-16.md) の 5: こちらは逆で、strict lint だけを回して analyzer を回さず、CI で落ちた。2 つの検査の取り違えという点で同じ根。

101 は案を書いたまま、107 は memory への追記、114 は CLAUDE.md の `make lint-analyze` の条件の追記で閉じた。strict lint を回す入口は、3 件の後も無いまま (Makefile・`bin/hooks/pre-push`・CLAUDE.md・AGENTS.md・docs に strict lint の記述は 0 件)。

### 既にある記録・決定との関係

- [169](169-chore-security-audit-low-findings-and-rejections.md) の記録 5 が、条件つきの案として「lint を `make lint` と CI に寄せて target から外す」を挙げている。[233](233-chore-dependency-audit-low-findings-and-rejections.md) の記録 1 は、build tool plugin を target から外すかをユーザー判断として持っている。plugin を外すと、手元で lint が走る入口は `make lint` だけになるので、この issue はその前提になる。
- [done/064](done/064-ci-swiftlint-strict-no-warnings.md) は受け入れ条件「ローカルの `swift build` と CI で同じ結果になる (lint 結果の乖離が起きない)」を、同じバイナリを使うことで満たしたとして閉じた。同じなのは rule とバイナリで、warning を落とすかどうか (`--strict`) は今も違う。この issue はその残りを扱う。

### 発火条件

Swift のファイルを変えて、strict lint だけが拾う warning を入れたまま push したとき。CI の Test が赤になり、`bin/ci/verify-agent-push` が通らず、直して push し直すことになる (CI の 1 周が増える。2026-12-05 の 2 push では Performance の終了まで約 28〜30 分。[237](237-chore-ci-audit-low-findings-and-rejections.md) の記録 4)。

## 対応方針

1. `Makefile` に `lint` の target を足す。中身は CI と同じコマンドにし、CI の job `swiftlint` からも `make lint` を呼んで、コマンドを 1 か所にする。
2. CLAUDE.md の「実装を変更したら」の手順に `make lint` を 1 行足す (`make lint-analyze` と役割が違うことを 1 行で書く)。AGENTS.md (Codex 向けの入口) には lint の記述が無いので、どちらに書くか・両方から読める形にするかを同じ変更で決める。
3. 足した後に、warning を 1 つ入れた木で `make lint` が rc≠0 になることを確かめる。

分けて決めること (ユーザー判断):

- pre-push のフックに入れるか。入れると push のたびに手元の所要が増える (所要は未測定。plugin の初回の承認の対話が出るかも確かめる)。入れないと、手順を読まなかったときは今と同じ。
- `make test` に含めるか。CLAUDE.md は `make test` を「CI の macOS と同じ」と書いているので、含めるならその記述も直す。

## 関連ファイル

- `Makefile`、`CLAUDE.md`、`.github/workflows/test.yml` (job `swiftlint`)
- [239](done/239-test-swiftlint-custom-rules-have-no-fixture-tests.md) (custom rule の検査。入口は別)

## 進捗

- [x] `make lint` を足し、CI から呼ぶ (2026-12-09): `Makefile` の `lint` に CI と同じコマンドを置き、`test.yml` の job `swiftlint` は `make lint` を呼ぶ。続けて 239 の `bin/ci/test-swiftlint-custom-rules` も回す。
- [x] CLAUDE.md に足す: 「Swift のファイルを変えたら push の前に `make lint`」と、`make lint-analyze` とは別の検査であること。AGENTS.md は CLAUDE.md を読ませる形なので足していない。
- [x] warning を入れた木で赤を確かめる: `Sources/SMBee/SMBError.swift` の末尾に trailing whitespace の行を足すと `make lint` は rc=2 (`trailing_whitespace` の 1 件)、戻すと rc=0 (157 files、0 violations)。
- 手元の条件: Xcode の無い Mac では plugin が `sourcekitdInProc` を読めずに落ちる (rc=1、`Fatal error: Loading sourcekitdInProc.framework`)。`TOOLCHAIN_DIR=/Library/Developer/CommandLineTools` を付けると通る。CLAUDE.md に書いた。
- 再発の記録の追加: 起票の後も done/124 と done/243 で、同じく CI の strict lint だけが落ちている。
- [x] pre-push・`make test` には入れない (ユーザー決定 2026-12-09)。CLAUDE.md の手順 (Swift を変えたら push の前に `make lint`) と CI の job `SwiftLint (strict)` に任せる。再提起するなら、手順を守っても push の後に strict lint で赤になった例を添える
- 2026-12-09: 239 で解消 (done。fixture の検査は `make lint` の中で回る)。この issue は pre-push の判断だけが残る。
- 2026-12-09: fixture の検査を `make lint` から外し、`make test-lint-rules` に分けた。lint の設定の自己テストは push の前の検査に入れない (global rule `self-tests-not-in-push-gate`、ユーザー指示 2026-12-06)。CI の job `swiftlint` は `make lint` と `make test-lint-rules` を別の step で毎回回す。
