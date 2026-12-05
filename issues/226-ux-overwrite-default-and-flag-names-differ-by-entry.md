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
- CLI: `Sources/smbcli/SMBCLI.swift` の `Get`・`Put` の `noOverwrite`、`Copy`・`Move` の `replace`。`BatchCommands.swift` の `MGet`・`MPut` の `noOverwrite` は意味が違う (既にあれば飛ばして続ける。[163](163-chore-entry-parity-audit-low-findings-and-rejections.md) が記録済み)
- 確認の prompt は足さない: `docs/smbcli-json.md` が、`mget`・`mput` について「script で stdin を使えるように、対話の確認は置かない。`--dry-run` で確かめる」と決めている

### 発火条件

`smbcli get smb://…/report.txt ./report.txt` を、手元に別の内容の `report.txt` がある状態で打つと、何も言わずに上書きする。`cp` で同じことをすると失敗する。`cp` の感覚で `get` を使う利用者がファイルを失う。

## 対応方針 (ユーザー判断)

**ユーザー決定 (2026-12-06): 案 A** (省略時の向きは変えず、help と DocC に書き、向きを揃える flag を足す)。

| 案 | 何が起きるか | 今から失われるもの |
|---|---|---|
| A. 省略時の向きは変えず、help と DocC に「省略すると上書きする」を書く。名前の向きを揃える flag を足す (`cp`・`mv` に `--no-replace`、`get`・`put` に `--replace` など) | 今の script はそのまま動く | flag が増える。向きの違いは残る (例: `get` は何も付けないと上書きし、`cp` は失敗する、のまま) |
| B. 次の minor で `get`・`put`・download・upload の省略時を「上書きしない」にする | 4 つの操作の向きが揃う | 上書きを前提にした script と利用者のコードが、既にあるファイルで失敗するようになる (例: 毎晩同じ場所へ `get` する cron が、2 回目から失敗する) |

どちらでも、ライブラリの `replaceIfExists` を `overwrite` に寄せるか (古い名前は deprecated で残す。`docs/api-stability.md`) を一緒に決める。163 の `--no-overwrite` の意味の差 ([140](140-bug-smbcli-mput-no-overwrite-existence-check-diverges-from-library.md) の作業のときに伺う、としたもの) と同じ場で決めると、flag の名前を 1 回で揃えられる。

## 関連

- [225-bug-recursive-resume-overwrites-despite-no-overwrite.md](225-bug-recursive-resume-overwrites-despite-no-overwrite.md)
- [163-chore-entry-parity-audit-low-findings-and-rejections.md](163-chore-entry-parity-audit-low-findings-and-rejections.md)
- [140-bug-smbcli-mput-no-overwrite-existence-check-diverges-from-library.md](140-bug-smbcli-mput-no-overwrite-existence-check-diverges-from-library.md)
- [160-bug-download-overwrite-false-differs-between-one-shot-and-session.md](done/160-bug-download-overwrite-false-differs-between-one-shot-and-session.md)

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

指摘なし。崩せなかった主張: 省略時の値の表、`Copy`・`Move` の `--replace`、`MGet` の `noOverwrite` の意味。

## 進捗

- [ ] 案の決定 (ユーザー判断)

- 2026-12-06: 160 は done (ディレクトリの download も overwrite: false で既にある宛先を残す)。旗の名前と省略時の挙動の違いはこの issue で継続
