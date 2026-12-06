# 226 (ux): 上書きの省略時の向きと flag の名前が入口ごとに違う

起票日: 2026-12-05

## 概要

転送先に同じ名前があるときの扱いが、操作ごとに違う。

| 操作 | ライブラリの引数 (省略したとき) | CLI の flag |
|---|---|---|
| download・upload (1 ファイル・再帰) | `overwrite` (true = 上書きする) | `get`・`put` の `--no-overwrite` (付けないと上書きする) |
| copy | `overwrite` (false = 上書きしない) | `cp` の `--replace` (付けないと上書きしない) |
| rename | `replaceIfExists` (false) | `mv` の `--replace` |

同じ「既にあるものを置き換えるか」に、名前が 2 つ (`overwrite`・`replaceIfExists`) と向きが 2 つある。`get`・`put` は何も付けないと既にあるファイルを上書きし、help はそれを言わない (flag の説明は「Fail if the destination exists」だけ)。

ux 監査 (2026-12-05。forge Minimum+) の発見。3 体が一致した。利用者に見える挙動の話なので、直す向きはユーザー判断。

## 詳細

- ライブラリ: `Sources/SMBee/SMBee.swift`・`SMBClientAPI.swift`・`SMBClientSession.swift` の `overwrite: Bool = true` (download・upload の入口) と `overwrite: Bool = false` (copy の入口)、`replaceIfExists: Bool = false` (rename)。`grep -n 'overwrite: Bool = \|replaceIfExists: Bool = ' Sources/SMBee/*.swift` で一覧が出る
- CLI: `Sources/smbcli/SMBCLI.swift` の `Get`・`Put` の `noOverwrite`、`Copy`・`Move` の `replace`。`BatchCommands.swift` の `MGet`・`MPut` の `noOverwrite` は意味が違う (既にあれば飛ばして続ける。[163](../163-chore-entry-parity-audit-low-findings-and-rejections.md) が記録済み)
- 確認の prompt は足さない: `docs/smbcli-json.md` が、`mget`・`mput` について「script で stdin を使えるように、対話の確認は置かない。`--dry-run` で確かめる」と決めている

### 発火条件

`smbcli get smb://…/report.txt ./report.txt` を、手元に別の内容の `report.txt` がある状態で打つと、何も言わずに上書きする。`cp` で同じことをすると失敗する。`cp` の感覚で `get` を使う利用者がファイルを失う。

## 対応方針 (ユーザー判断)

**ユーザー決定 (2026-12-06): 案 A** (省略時の向きは変えず、help と DocC に書き、向きを揃える flag を足す)。

| 案 | 何が起きるか | 今から失われるもの |
|---|---|---|
| A. 省略時の向きは変えず、help と DocC に「省略すると上書きする」を書く。名前の向きを揃える flag を足す (`cp`・`mv` に `--no-replace`、`get`・`put` に `--replace` など) | 今の script はそのまま動く | flag が増える。向きの違いは残る (例: `get` は何も付けないと上書きし、`cp` は失敗する、のまま) |
| B. 次の minor で `get`・`put`・download・upload の省略時を「上書きしない」にする | 4 つの操作の向きが揃う | 上書きを前提にした script と利用者のコードが、既にあるファイルで失敗するようになる (例: 毎晩同じ場所へ `get` する cron が、2 回目から失敗する) |

どちらでも、ライブラリの `replaceIfExists` を `overwrite` に寄せるか (古い名前は deprecated で残す。`docs/api-stability.md`) を一緒に決める。163 の `--no-overwrite` の意味の差 ([140](../140-bug-smbcli-mput-no-overwrite-existence-check-diverges-from-library.md) の作業のときに伺う、としたもの) と同じ場で決めると、flag の名前を 1 回で揃えられる。

## 関連

- [225-bug-recursive-resume-overwrites-despite-no-overwrite.md](../225-bug-recursive-resume-overwrites-despite-no-overwrite.md)
- [163-chore-entry-parity-audit-low-findings-and-rejections.md](../163-chore-entry-parity-audit-low-findings-and-rejections.md)
- [140-bug-smbcli-mput-no-overwrite-existence-check-diverges-from-library.md](../140-bug-smbcli-mput-no-overwrite-existence-check-diverges-from-library.md)
- [160-bug-download-overwrite-false-differs-between-one-shot-and-session.md](160-bug-download-overwrite-false-differs-between-one-shot-and-session.md)

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

指摘なし。崩せなかった主張: 省略時の値の表、`Copy`・`Move` の `--replace`、`MGet` の `noOverwrite` の意味。

## 進捗

- [x] 案の決定 (ユーザー判断): 案 A (2026-12-06)
- [x] CLI: `get`・`put`・`cp`・`mv` に共通の `--replace` / `--no-replace` (`Sources/smbcli/SMBCLI.swift` の `ReplaceOptions`)。省略時の向きは各コマンドのまま (`get`・`put` は上書き、`cp`・`mv` は失敗) で、help に書いた。`--skip-existing`・`--resume` は flag より先に効く (変更前の `--no-overwrite` と同じ。help と DocC に書いた)
  - `get`・`put` の `--no-overwrite` は `--no-replace` と同じ意味で残す。`--replace` と一緒に付けるとエラー
  - 各コマンドが使う値は `replacesExisting` (Get・Put・Copy・Move のプロパティ) 1 か所で決め、`run()` とテストが同じものを読む (Get・Put は `validate()` でも読み、`--replace` と `--no-overwrite` の衝突を parse のときに断る)
- [x] DocC: `SMBee` に「Existing destinations」節 (download・upload は省略すると上書き、copy・rename は失敗)。`SMBClient`・`SMBClientSession` からその節を指す
- [x] テスト: `SMBCLIHelperTests.testReplaceFlagsStateTheDirectionAndOmittingThemKeepsEachCommandsOwn` (parse から `replacesExisting` まで)。変異 3 本で red を確認: `mv` の省略時を上書きにする / `get` が `--no-overwrite` を渡さない / `--replace` と `--no-overwrite` の衝突を断らない
- [x] push と verify-agent-push: verify-agent-push 43c2af9 rc=0 (Test・E2E・Performance 成功。ca9e4a3 の analyzer の失敗は 43c2af9 で直した)
- 未検証: `run()` が `replacesExisting` を転送の呼び出しへ渡す配線 (Get 2・Put 3・Copy 2 か所。Move は下の rename の変更で `run()` を通すテストを足した)。unit は parse から `replacesExisting` までで、`run()` はサーバが要る。`run()` の枝で `!noOverwrite` に戻す退行はテストが緑のまま通る
- [x] ライブラリの `replaceIfExists` を `overwrite` に寄せる (下の「決定 (2026-12-06)」の 1〜7): 「feat(api): rename の replaceIfExists: を overwrite: に寄せ、古い名前は deprecated で残す (issue 226)」
  - `SMBee`・`SMBClient` の one-shot 4 つと `SMBClientSession.rename` に `overwrite: Bool = false`。`replaceIfExists:` の 5 つは deprecated の転送 (`renamed:` は overload ごとの完全な名前)
  - CREATE → SET_INFO → CLOSE は `SMBSession.renamePath` (`SMBSession+Operations.swift`) に 1 つにした。one-shot と session が同じ手続きを通る
  - smbcli `mv` は `overwrite:`。DocC「Existing destinations」と各 `- Parameter overwrite:`、docs/api-stability.md「Deprecated names」
  - テスト `SMBRenameOverwriteTests`: 5 つの入口と deprecated の 5 overload と smbcli `mv` の `run()` が、SET_INFO の ReplaceIfExists の byte に選んだ値を載せる。省略すると 0。deprecated の `SMBClient` の 2 つは `makeTransport:` を転送する。引数を省いた・trailing closure の古い呼び出しはコンパイルだけで確かめる (`deprecatedRenameCallsWithOmittedArguments`)
  - 変異 8 本: 7 本 red (古い overload が false を固定で渡す 4 本 / `makeTransport` を落とす / `mv` が false を渡す / session の省略時を true にする)。古い overload の `port` の省略時の値を外す変異は、互換の関数の行でビルドが落ちる
  - 上の「未検証」だった `run()` の配線のうち `Move` は、このテストで通るようになった (Get・Put・Copy は未検証のまま)
  - smoke は不要 (同じ SET_INFO を送る。wire は変わらない)
  - push と verify-agent-push: b92bdd2 (issues だけの tip。Test・E2E・Performance は 9b08eef の run) で rc=0 (2026-12-06)
- スコープ外: `mget`・`mput` の `--no-overwrite` (既にあれば飛ばして続ける。意味が違うので `--no-replace` にしていない。163・140 で扱う)
- smoke は不要 (CLI の引数と DocC だけ。wire は変わらない)

- 2026-12-06: 160 は done (ディレクトリの download も overwrite: false で既にある宛先を残す)。旗の名前と省略時の挙動の違いはこの issue で継続

## 敵対的レビュー (2026-12-06、opus の read-only サブエージェント 1 体)

後方互換 (`cp`・`mv` の `--replace`、`get`・`put` の `--no-overwrite`、`-r` との衝突)、`!noOverwrite` の取り残し、DocC の省略時の値は崩せなかった。

- 採用: `--no-replace` の help が「失敗する」と言い切るが、`--resume`・`--skip-existing` が先に効く → help と DocC に書いた
- 採用: `SMBCLIBatchTests` の get・put が `noOverwrite` だけを見ていた → `replacesExisting == false` も見る
- 記録: テストが `run()` を通らない (上の「未検証」)
- 一部却下: 「ディレクトリの download は丸ごと差し替える」は `atomic: true` のときだけ (`SMBClient.downloadDirectory` の staging の分岐)。smbcli は `atomic` を使わないので、CLI では file ごとに書く。DocC はこの形で書いた

## 決定 (2026-12-06): rename の `replaceIfExists` を `overwrite` に寄せる (案 a)

ユーザー指示 (「先回りで回答するものは opus で敵対レビューをさせた上で推奨を選択してよい」) に従い、opus の read-only サブエージェント 1 体に反証させてから推奨を選んだ。

| 案 | 何が起きるか | 今から失われるもの |
|---|---|---|
| **a. `overwrite: Bool = false` の新しい overload を足し、`replaceIfExists:` の overload は deprecated で残す** [採用] | 名前が copy・upload・download と揃う。`replaceIfExists:` を付けた呼び出しは警告つきで動き続ける | rename を関数の値として参照する形 (`let f = session.rename`) が、新旧の 2 つで曖昧になる (docs/api-stability.md が保証の外に置いている形) |
| b. 変えない。DocC に同じ意味だと書く | 何も壊れない | 名前が 2 つのまま残る (この issue の「名前が 2 つ」が片付かない) |
| c. 名前を変えて古い名前を消す | 名前が 1 つになる | `replaceIfExists:` を付けた呼び出しがコンパイルできなくなる (docs/api-stability.md の 0.x の source 互換に反する) |

反証レビューで採った修正 (実装で入れる):

1. `renamed:` は overload ごとの完全な名前にする (`rename(fromPath:toPath:overwrite:)` が正しいのは `SMBClientSession` だけ)。`message:` も付ける
2. 古い overload は `replaceIfExists` だけ省略時の値を外す (両方に省略時の値があると、引数を省いた呼び出しが曖昧になる)。`port`・`timeout`・`makeTransport` の省略時の値は残す
3. 古い overload は新しい overload へ転送するだけにする
4. テスト: 古い 5 overload の転送を source 互換のテストに足し、`replaceIfExists: true` と `overwrite: true` の両方で SET_INFO の ReplaceIfExists の byte が 1 になることを確かめる。古い overload が `false` を固定で渡す変異で red
5. DocC の「Existing destinations」を `overwrite: false` にし、`overwrite: true` は大小だけ違う名前への rename も断らないと書く
6. smbcli の `mv` を `overwrite:` に移す
7. docs/api-stability.md に、repo で初めての deprecated であること・消す時期 (1.0)・関数値の参照が曖昧になることを書く

壊せなかった主張: 名前を付けた呼び出しの overload 解決 (credential / credentialProvider・trailing closure の `makeTransport` を含む)、`SMBClientTreeSession` に rename が無いこと、deprecated の警告で CI が落ちないこと (`-warnings-as-errors` が無い)。内部の `SMBClient.rename(treeId:fileId:newPath:replaceIfExists:)` は MS-FSCC の名前に合わせた internal なので変えない。

## 実装の反証レビュー (2026-12-06、opus の read-only サブエージェントで 2 周)

1 周目 (実装の直後。壊す観点と素通りの観点の 2 体) の指摘はすべて直した: 古い overload の省略・trailing closure の形をコンパイルで確かめる / 省略時の 0 を 5 つの入口すべてで見る / deprecated の `makeTransport:` の転送 / smbcli `mv` の `run()` / `renamePath` の置き場所 (`SMBSession+Operations.swift` の冒頭の規約) / DocC の言い過ぎ / api-stability.md の注記。

2 周目 (直した差分): 壊せなかったもの: 互換の関数 (参照されなくても型検査される。省略時の値・overload を消すとビルドが落ちる)、省略時の 0 の 5 入口、`makeTransport` の転送、`mv`、置き場所、api-stability.md。

- 採用: DocC の 3 か所 → 「Replace an existing file at `toPath`」(ディレクトリへの置き換えはサーバが断るという指摘。MS-FSA 2.1.5.14.11 を記憶で引いたもので未実測)、大小だけ違う同じ file への rename は「サーバに任せる」と書く (コードはこの形を判定していない)、copy が断るのは「大小を無視して同じパス」(`SMBPath.validateFileCopyTarget` はパスの比較で、file の同一性は見ない)
- 採用: どのテストも `fromPath` / `toPath` を確かめていなかった → CREATE の名前と SET_INFO の宛先を assert。転送で 2 つを入れ替える変異と `renamePath` が `toPath` を開く変異で red
- 記録 (未テスト): `timeout`・`port` の転送 (scripted transport は connect の port も socket の timeout も記録しない)。`renamePath` の成功時の CLOSE を外す変異と、SET_INFO が失敗する枝 (catch の CLOSE と呼び出し元が受け取るエラー)。どちらも commit の前からの穴で、今は 5 つの入口が `renamePath` の 1 か所を通る
- 記録: `testSmbcliMvSendsTheReplaceChoice` は `SMB_PASSWORD` / `SMB_NT_HASH` があると skip する (CI の unit の job は立てない)
