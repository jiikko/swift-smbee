# 244 (docs): リリースの手順・タグ・リリースノートの置き場が無いのに、文書がそれを前提にしている

起票日: 2026-12-05

## 概要

この repo には git の tag が 1 つも無く、`SMBee.version` は `"0.0.1"` のまま、CHANGELOG もリリースの手順書も無い。一方で文書は、利用者が「exact version」で pin すること、互換を壊す変更に「release note」を付けることを前提に書いている。
互換を壊す変更を入れても、利用者へ知らせる置き場が無い。

あわせて、`docs/api-stability.md` の「0.x の間は case が増えうるので、error を switch するときは fallback の枝を使う」という案内が、どの書き方を指すのかを決めていない (下の 2)。

general の監査 (2026-12-05。forge Minimum+) の発見。3 体が同じ事実を挙げた。重さは割れた。

## 詳細

### 1. リリースの置き場 (master の 2a677cb。2026-12-05。tag は手元の ref で数えた)

- `git tag` は 0 件。`Sources/SMBee/SMBee.swift` の `SMBee.version` は `"0.0.1"`。`CHANGELOG*` は無い。
- `docs/api-stability.md`: provisional な低レベルの API を使う利用者は「pin an exact version」。別の節では「use an exact version or revision」。
- `docs/smbcli-json.md` の「Compatibility and update policy」: 必須のキーや型の変更には「a documented migration and a release note」が要る。
- 今の利用者 (親の repo) は submodule の revision で参照している。
- 配布は対象外と決めた記録がある: `todo2.md` の P0-2 は「pre-1.0 / 1.0 の source・binary artifact 配布方針は本 backlog の対象外」「残: なし」、`docs/api-stability.md` は「Artifact distribution is outside the scope…」。下の案 A / B は、この判断を改めるかどうかの判断になる。
- open の issue も release note を前提にしている: [063](../pending/063-api-credential-password-deprecation.md) (「migration documented in release notes」)、[168](168-security-negotiate-preauth-salt-is-all-zero.md) (「CHANGELOG に書く」)。

### 2. enum に case を足すときの案内

- `docs/api-stability.md` の「Error contract」: 「New cases may be added during 0.x. Consumers should use a fallback branch when switching over errors」。
- この package はソースから build される (library evolution は使っていない)。その場合、利用者の側の `switch` は全部の case を書けば `default` 無しで通り、case が足されると compile error になる。全部の case を書いたうえで `default:` も書くと、届かない枝の警告が出る見込み (compile して確かめてはいない)。「fallback の枝」が `default:` なのか `@unknown default:` なのかを文書は書いていない。
- 同じ節は直後に「The same applies to `SMBDialect`, `SMBSessionSigningAlgorithm`, and `SMBSessionEncryptionAlgorithm`」と書いている。値の enum にも同じ案内は既にある。足りないのは書き方の指定だけ。
- 重さは割れた。error の型 (`SMBError`・`SMBTransportError`・`SMBCodecError`) は `catch` のパターンで受けるのがふつうで、全部の case を `switch` する利用者は少ない、という反論がある。値の enum (`SMBDialect` など) は `switch` されやすい。

### 発火条件

- 互換を壊す変更 (例: [168](168-security-negotiate-preauth-salt-is-all-zero.md) の修正、smbcli の JSON のキーの変更) を入れたとき。書く先の release note が無い。
- public の enum に case を足したとき。全部の case を `switch` している利用者の build が止まる。知らせる置き場も無い。

## 対応方針

ユーザー判断。先にリリースの方式を決める。

| 案 | 何が起きるか | 失うもの |
|---|---|---|
| A. tag を打つ運用にする | v0.1.0 の tag・CHANGELOG・リリースの手順を置き、`SMBee.version` と tag の一致を検査する | リリースのたびの手間。検査と手順の保守 |
| B. tag を打たないと決めて文書を合わせる | `api-stability.md` の「exact version」を revision での pin に直し、`smbcli-json.md` の release note の書き先を決める (docs の中の変更履歴など) | version での pin はできないまま。互換を壊す変更は、決めた書き先を読む利用者にしか伝わらない |

監査の中の意見: 今は tag で pin する利用者がいないので、当面は B の文書の直しで足り、tag と version の一致の検査は 0.1.0 を切ると決めたときに入れればよい (1 体)。互換を壊す変更の知らせ先が無いことは今の問題 (2 体)。

どちらの案でも:

- enum の案内を、error の型と値の enum に分けて書き直す。勧める書き方 (`@unknown default:` など) は、小さな利用者の側のコードを compile して、警告・error の出方を確かめてから書く。public import のテストに同じ書き方の `switch` を 1 つ置いて固定する ([212](212-test-source-compatibility-tests-use-testable-import-and-miss-public-demotion.md) と調整)。
- 「0.x の間の case の追加は、ソースを壊す変更として知らせる」と決めるなら、その知らせ先が上の A / B で決めた置き場になる。
- `todo2.md` の P0-2 (「配布方針は対象外」「残: なし」) を、決めた方式に合わせる。B なら「対象外」のまま、知らせ先だけを足す。

## 関連ファイル

- `docs/api-stability.md`、`docs/smbcli-json.md`、`Sources/SMBee/SMBee.swift` (`SMBee.version`)、`Sources/SMBee/SMBee.docc/ErrorsAndCancellation.md`、`todo2.md`
- [212](212-test-source-compatibility-tests-use-testable-import-and-miss-public-demotion.md)、[063](../pending/063-api-credential-password-deprecation.md)、[168](168-security-negotiate-preauth-salt-is-all-zero.md)

## 進捗

- [x] リリースの方式を決める: tag を打たない (案 B)。知らせ先は `docs/api-stability.md` の「Breaking changes」の表
- [x] 文書を合わせる (commit「tag を打たない方式に文書を合わせ…」)
- [x] enum の案内を compile で確かめて書き直す

### 方式の判断 (2026-12-07)

ユーザー許可 (2026-12-06) により、opus の反証レビューの上で推奨を採った。
私の最初の推奨は、案 B に CHANGELOG.md (「Unreleased」の節に積む) を足す形だった。レビューはこれを 3 点で反証した。

- release を出さない B の下では、「Unreleased」の節は永久に Unreleased のまま残る。この部分は A の書き方だった。
- `docs/api-stability.md` の「Deprecated names」が、既に issue 番号を鍵にした変更の記録になっている。CHANGELOG を足すと置き場が 2 つになる。
- 「0.1」の文が tag の無い運用と食い違う。

採った形:

- CHANGELOG は置かない。`docs/api-stability.md` に「Breaking changes」の表を足し、日付と issue を鍵にする。最初の 2 行は 249 と 247。249 では、中身のある directory の非再帰の削除が throw するようになった。247 では、LSA の SID の引き当ての STATUS_CANCELLED が CancellationError になった。
- 「exact version」を「exact revision」に直した (2 か所)。「0.1」は published version でなく、この契約の名前だと書いた。
- `docs/smbcli-json.md` の release note を、この一覧の行に書き換えた。063 (release notes) と 168 (CHANGELOG) の知らせ先も、この一覧に書き換えた。
- `todo2.md` の P0-2 は「配布は対象外」のまま、tag を打たないことと知らせ先を 1 行足した。

事実の訂正: 概要の「今の利用者 (親の repo) は submodule の revision で参照している」は不正確だった。
レビューが `gh api` で obaket を読んだ。`shared/Package.swift` が SwiftPM の `branch: "master"` で取り込み、workspace の Package.resolved で pin していた。

### enum の案内 (compile で測った。2026-12-07)

library evolution の無い 2 つの module で、Swift 6.4 (CommandLineTools) の `swiftc -typecheck` を通した。言語モード 5 と 6 の両方で同じ結果だった。

| 利用者の switch | 今の case を全部書いたとき | case が 1 つ増えたとき |
|---|---|---|
| 全部の case + `@unknown default:` | 警告なし | 警告 (switch must be exhaustive。足りない case の名前が出る) で通る |
| 全部の case + `default:` | 警告なし | 警告なしで通る (増えた case は default に入る) |
| fallback なし | 通る | error で止まる |

レビューは記憶 (SE-0192) から、全部の case + `default:` は「default will never be executed」の警告になると書いた。測った結果は警告なしだったので、採らなかった。
`docs/api-stability.md` の Error contract を、`@unknown default:` で終える書き方を勧める文にした。値の enum も同じ節が受けている。

### 採らなかったもの

- public import のテストに同じ形の switch を置いて固定する案。テストは SMBee の case が増えても警告で通るので、何も検出しない。
- 互換を壊す commit の message に印を付け、obaket の `bin/bump-spm-pin` が拾う形 (レビューの提案)。obaket の変更になるので、ここではしない。利用者が実際に見る経路 (pin を上げるときの git log) に載せたくなったら、obaket の issue にする。
- tag と `SMBee.version` の一致の検査。tag を打たないので要らない。
