# 239 (test): SwiftLint の custom rule 7 本に、当たる行・当たらない行の fixture のテストが無い

起票日: 2026-12-05

## 概要

`.swiftlint.yml` の `custom_rules` は 7 本あり、どれも過去の不具合の再発を正規表現で止めるためのもの。この正規表現が「止めたい形に当たり、正しい形に当たらない」ことを確かめるテストが 1 本も無い。
正規表現や `included` を書き換えて rule が何にも当たらなくなっても、strict lint は緑のまま通る。

[done/042](042-ci-swiftlint-does-not-lint-test-target.md) の対応方針 4 (custom rule 用の positive / negative の fixture のテストを script にする) と、「リグレッションテスト / CI受け入れ条件」の節の「`no_fire_and_forget_session_close` と `no_cancellable_cleanup_close` の positive / negative の fixture が期待どおり判定される」に当たるものが、今の木に無い (042 に進捗・決着の節は無く、見送ったという記述も無い)。

lint-from-done の監査 (2026-12-05。forge Minimum+) の発見。2 体が同じ指摘を出した。

## 詳細

### 母集合 (origin/master。`.swiftlint.yml` の `custom_rules:` の下の rule 名を数えた)

1. `no_character_based_smb_path_separator`
2. `no_trapping_uint16_length_cast`
3. `no_unfired_manual_sleeper_timeout`
4. `no_direct_xctestcase_subclass`
5. `no_direct_smb_session_init`
6. `no_fire_and_forget_session_close` (warning)
7. `no_cancellable_cleanup_close` (warning)

`bin/ci/` にある lint の道具は `lint-analyze` だけで、custom rule を fixture に当てる検査は無い (`ls bin/ci | grep -i 'lint\|rule'`)。`.swiftlint.yml` を読んで検査するテストも無い (反証レビューが repo 全体を grep した)。

### 既に起きている取りこぼし

rule 6・7 の正規表現は、止めたい形の変種に当たらない ([240](240-chore-cleanup-close-lint-rules-stuck-at-warning-with-stale-notes.md))。fixture のテストは書いた変種しか試さないが、止めたい形の変種を fixture に足していく置き場があれば、取りこぼしを見つけたときに固定できる。

### 発火条件

custom rule の `regex`・`included`・`excluded` を書き換えたとき、SwiftLint のバージョンを上げて正規表現の解釈や `match_kinds` の扱いが変わったとき、対象のファイルを移して `included` の path に合わなくなったとき。どれも、rule が当たらなくなる向きの退行は lint の緑として現れる。

## 対応方針

`bin/ci/test-swiftlint-custom-rules` (名前は仮) を足し、CI の Test に配線する。

- rule ごとに、当たるべき行と当たってはいけない行を書いた fixture を置く。
- lint の出力を rule の識別子ごとに数え、期待の件数と名前の完全一致で照合する。検出の総数が 0、または lint した対象が 0 件なら落とす (走っていない緑を止める)。
- 入れた後に、rule を 1 本ずつ壊して (正規表現を当たらない形にして) 検査が赤くなることを確かめる。

先に実測が要ること:

1. fixture の置き場。top-level の `included` は `Sources` と `Tests` だけで、custom rule の側にも `included` の正規表現がある (例: rule 5 は `(^|/)Sources/.*\.swift$`)。fixture を build の対象の外に置いたまま、両方の `included` に合う path にできるか。CLI に path を渡したときに top-level の `included` がどう扱われるかを SwiftLint 0.65 で確かめる。
2. fixture 用に `.swiftlint.yml` を分けるなら、`custom_rules` を 2 か所に書かない形 (`parent_config` など) にできるか。2 か所に書くと、検査するのは写しの方になる。
3. fixture の Swift のファイルが、build・strict lint・analyzer・`scripts/check-test-discovery.sh` などの他の検査に拾われないか。

順序: rule を足す・正規表現を広げる・warning を error に上げる変更 ([240](240-chore-cleanup-close-lint-rules-stuck-at-warning-with-stale-notes.md) と [241](../241-chore-lint-from-done-audit-low-findings-and-rejections.md) の候補) は、この検査を入れてから行う。

## 関連ファイル

- `.swiftlint.yml` (`custom_rules`)
- `bin/ci/`、`.github/workflows/test.yml`
- [done/042](042-ci-swiftlint-does-not-lint-test-target.md)

## 進捗

- [x] fixture の置き場と config の形を実測で決める (2026-12-09、SwiftLint 0.65 の command plugin、macOS)
  - 本体の `.swiftlint.yml` だけで path を渡すと、top-level の `included` (Sources・Tests) が優先され、渡した path は lint されない (157 files を lint し、fixture は 0 件)。
  - `test/swiftlint-custom-rules/.swiftlint.yml` を `parent_config: ../../.swiftlint.yml` + `included: [Sources, Tests]` にすると、fixture も lint される (159 files)。rule は本体から読むので写しは無い。本体の included も残るので repo のファイルも lint されるが、検査は fixture の中の結果だけを見る。
  - rule の `included` / `excluded` は絶対パスに当たる正規表現なので、`test/swiftlint-custom-rules/Sources/SMBee/…` は `(^|/)Sources/` に合う。除外のファイル名 (`SMBPathSeparator.swift` など) と同じ名前の fixture で、除外も検査できる。
  - 他の検査に拾われない: `test/` はどの target にも入らず build されない。`scripts/check-test-discovery.sh` は `Tests/SMBeeTests`、debug-only の scanner は Sources / Tests だけを見る。
- [x] 検査を足して CI に配線する: `bin/ci/test-swiftlint-custom-rules`。fixture の行末の `// expect: <rule>` / `// clean: <rule>` (複数行の形は前の行の `// expect-next:`) を読み、fixture の中の custom rule の検出 (ファイル・行・rule) の集合が expect の集合と完全に一致することと、全部の rule が expect と clean を 1 本以上ずつ持つことを要求する。swiftlint が最後まで走らなかったとき (plugin の rc≠0 で `exit code 2` 以外) は落ちる。`make lint` が strict lint の後に呼び、CI の job `swiftlint` は `make lint` を呼ぶ (238)。
  - 母集合は起票時の 7 本ではなく 11 本だった (`no_debug_only_tests`・`unused_try_optional`・`empty_catch_all`・`smbcli_stderr_through_shared_writer` が後から入っていた)。241 の記録 9 で 1 本足して 12 本。
- [x] rule を 1 本ずつ壊して赤を確かめる: 11 本それぞれの regex を当たらない文字列に替えると全部 rc=1 で、その rule の名前で expect の行数だけ「not reported」が出た。`excluded` を外す変異 (`no_character_based_smb_path_separator`・`smbcli_stderr_through_shared_writer`・`no_direct_replace_item_at`) も rc=1。`TOOLCHAIN_DIR` を付けずに sourcekitd が読めない環境で回すと rc=1 (`swiftlint did not run to completion`)。
- 2026-12-09 の時点の検査: rules=12、fixtures=7、expected_hits=38。opus の反証レビューは P1 なし、P3 3 件 (240 に書いた 2 件と、`clean:` の前に `//` の無い印が数えられていない 1 件)。3 件とも直した。
- 検出しないもの (スクリプトの冒頭に書いた): built-in rule・analyzer rules・fixture に書いていない変種。
- 2026-12-09 (done の後): 入口を `make lint` から `make test-lint-rules` に分けた (238 に理由)。CI では job `swiftlint` の step 「Check every custom rule against its fixtures」が回す。
