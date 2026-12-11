# 258 (retro): 自分で作った E2E の class の検査に落ちる形のテストを push した (189・190 の作業の振り返り)

起票日: 2026-12-11

## 概要

2026-12-10〜11 の同じ会話で、issue 183・219・225・190・189 ほかを進めた。この retro は、そのうち 189 の E2E を push したときの踏み外しを扱う。

会話の前半で、`bin/ci/check-e2e-class-runners` を自分で作った。足した commit は「test(e2e): 期限つきの再帰の E2E を runner に足し、どの runner にも当たらない E2E のクラスを落とす (issue 183)」。この検査は次の 2 つを確かめる。

- E2E のテストのメソッドを持つファイルに、1 行の class の宣言がある。
- その class が、どこかの runner の filter に名前を書かれている。

189 の E2E は、この検査に落ちる形のまま master へ push した。その commit は「test(e2e): Samba の再起動を proxy で演じ、watch の再接続を確かめる (issue 189)」。テストのメソッドは、新しいファイル `SMBWatchReconnectE2ETests.swift` の中で class の extension のメソッドとして書いていた。その commit の木で検査を回すと rc=1 になり、`has test methods but no one-line class declaration this can read` を出す (2026-12-11 に確かめた)。

## 踏んだところ

### 1. CI にある静的な検査を、push の前に回していなかった

push の前に回したのは、次の 3 つだった。

- Linux の container で全体のテスト
- 2 つのプロファイルの E2E
- `make lint`

`check-e2e-class-runners` は `test.yml` の `test-registration-coverage` job でしか走らず、手元で毎回打つコマンドのどれにも入っていなかった。気づいたのは push の後で、commit の後の見直し (refresh-on-session) の中だった。直した commit は「test(e2e): watch の再接続のテストを SMBOperationalCoverageE2ETests の class の中に移す (issue 189)」。

その間の push で途中の commit の CI の run は取り消され、こちらも途中の commit の verify を止めた。そのため、この形の CI の赤は記録に残っていない。

失ったのはカバレッジではない。テストは filter に名前のある `SMBOperationalCoverageE2ETests` の extension だったので、CI の E2E では走る形だった。壊れていたのは、検査が赤になる形だったこと。

### 2. 小さなもの (提案にしない)

- python で issue を書き換える処理と `git commit` を同じ Bash の呼び出しに並べ、hook に止められた。hook が既に止めている。
- 配列のリテラルの型を推論できず、build が落ちた。`as [any LocalizedError]` を付けて直した。局所の話。

## 提案と対応

| 提案 | 一般形 | 切り出し先 | 機械で止められるか | 結果 |
|---|---|---|---|---|
| A | CI にある、build の要らない数秒の検査は、push の前に毎回打つコマンドからも走らせる。CI だけに置いた検査は、作った本人も回し忘れる | この repo の `Makefile` の `make lint` | 道具 | 対応した (下) |

- 却下: 「push の前に CI と同じ検査を回す」を rule に足す。`verify-execution-not-just-exit-code.md` に既にある。「最後の編集の後に、変更したファイルを実際に検査する gate (CI と同じ lint・テスト) を回す」と「構造で守れるなら守る」の 2 つ。今回は、文があるのに守らなかった記録。足りなかったのは配線で、配線は A で塞いだ (塞げた範囲は下の「A の対応」)。
- 却下: 「検査を新設したら、手元で毎回打つ入口にも配線する」を `new-tool-requires-entrypoint-docs.md` に足す。同じ rule の「入口に『いつ使うか』を書く」と、`self-tests-not-in-push-gate.md` の「製品のコードの規約を固定するテストは gate に残す」で足りる。183 でこの検査を CI の job にだけ足したのは、A と同じ配線の漏れで、文を足しても同じ結果になる見込み。

### A の対応

- `make lint` が、SwiftLint の strict の後に `bin/ci/check-e2e-class-runners` を回すようにした。
  - `make lint` は [done/238](done/238-chore-no-local-entry-for-ci-strict-swiftlint.md) で「CI の strict lint と同じコマンド」として作った。今回、その範囲をこの検査まで広げた。
  - この repo の CLAUDE.md は、Swift のファイルを変えた push の前に `make lint` を求めている。この Mac で push の前に毎回回しているのも `make lint`。
  - 検査は runner のファイル (`.github/workflows`・`bin/e2e`・`Makefile`) も読む。そこで、filter を持つ runner だけを変えた push の前にも `make lint` を回すよう、CLAUDE.md に書いた。手元で止まるのは、この手順を守ったときだけ。守らなければ、止めるのは CI の検査だけになる。
  - 検査の差し替え口 `TEST_ROOT` / `RUNNER_PATHS` は、`make lint` からは `env -u` で外して渡す。親のシェルや make の引数の値で別の木を見て、緑になるのを防ぐ。
  - pre-push の hook (`bin/hooks/pre-push`) には置かなかった。`make setup-hooks` を打っていない checkout では走らないため (この Mac の本体の checkout も `core.hooksPath` が空)。
  - CI の job `SwiftLint (strict)` も `make lint` を打つので、CI では `test-registration-coverage` と合わせて 2 か所で走る。どちらも数秒。
    - その step の名前を、検査も回すと分かる名前に変えた。
    - この検査が落ちると、同じ job の後の step `make test-lint-rules` は skip され、その run では結果が出ない。直して push し直せば両方走るので、step を分けずに受け入れた。
- 検査の fixture のテスト (`bin/ci/test-check-e2e-class-runners`) は `make lint` に入れていない。`self-tests-not-in-push-gate.md` のとおり CI だけで回す。
- CLAUDE.md と `docs/testing.md` に、`make lint` がこの検査も回すことを書いた。
- 確かめたこと。どれも macOS で `TOOLCHAIN_DIR=/Library/Developer/CommandLineTools make lint` を回した。
  - 今の木: SwiftLint 0 件、続けて検査が `12 E2E classes in 13 files` を出し、rc=0。
  - どの filter にも名前の無い E2E のクラス (`SMBEE_E2E` を読む `SMBMutant258E2ETests`) を足して回した。SwiftLint は 0 件のまま通り、検査が `SMBMutant258E2ETests is named by no runner's test filter` を出して `make lint` が落ちた。足したファイルは消した。
  - 検査は `/bin/bash` (3.2) でも rc=0 で回った。

### 反証レビュー (opus、read-only、2026-12-11)

P1 は無かった。正しい木で `make lint` と CI の job が落ちる経路も見つからなかった。

- P2: 当初は「配線は A で閉じた」と書き、CLAUDE.md には「テストのファイルだけを変えた push の前にも回す」と書いていた。テストのファイルは Swift のファイルなので、元の手順に既に入っている。抜けていたのは runner だけを変えた push で、上のとおり直した。
- P3: step の名前と、後の step が skip されること。上のとおり直し、skip は受け入れた。
- P3: `TEST_ROOT` / `RUNNER_PATHS` が届くこと。`env -u` で外した。`TEST_ROOT=/nonexistent` を付けて検査を直接打つと `test root not found` で rc=1 になり、値が届くことを確かめた。同じ値で `make lint` を打つと rc=0 で、検査は repo の木を見た。
- P3: 238 を引いていない。上に足した。
- 補足: CI のカバレッジは失っていなかった。概要の後に足した。
- 本文の事実 (3 つの commit の subject・検査の出力の文言・`core.hooksPath` が空・却下理由で引いた rule の文言) は、レビューで裏が取れた。

## 進捗

- [x] 振り返りを書く
- [x] A: `make lint` から `check-e2e-class-runners` を回す
