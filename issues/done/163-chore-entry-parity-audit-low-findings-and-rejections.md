# 163 chore: entry-parity 監査 (2026-12-05) の low の発見と、外した候補の記録

起票日: 2026-12-05
関連: [156](156-bug-smbcli-single-file-get-put-cp-ignore-dry-run.md), [157](157-bug-recursive-delete-of-share-root-removes-contents.md), [158](158-bug-recursive-delete-directory-detection-lives-in-cli.md), [159](159-bug-file-copy-does-not-reject-same-source-and-destination.md), [160](160-bug-download-overwrite-false-differs-between-one-shot-and-session.md), [161](161-bug-smbcli-shares-drops-url-password.md), [162](162-bug-smbcli-mput-non-recursive-follows-symlinks.md), [125](../125-refactor-operation-bodies-copied-across-three-entry-layers.md), [129](../129-bug-smbcli-mget-recursive-bypasses-library-guards.md), [140](140-bug-smbcli-mput-no-overwrite-existence-check-diverges-from-library.md), [141](141-design-local-recursive-walk-differs-between-put-and-mput.md), [144](../144-refactor-smb-name-component-validation-rules-diverge.md), [145](145-bug-range-and-filetime-boundary-values-trap.md), [147](../147-chore-polymorphism-audit-findings-and-rejections.md)

## 概要

2026-12-05 の entry-parity 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合) の全数勘定と、個別の issue にしなかった発見・外した候補を記録する。
監査は 123〜155 と done/016・022・028・040 を読んだ上で回した。どの発見もコードを読んで導いたもので、実行では再現していない。
同日の反証レビュー (opus) が 156〜163 を実コードと突き合わせた。骨子を崩す指摘は無く、156 の検査の置き場・157 の経路 (中身が消えるまではコードで確定)・160 と 161 の未確認の点・下の記録 3 項を直した。
N3 (debug API の点検) は対象外 (この repo に debug API は無い)。

## 全数勘定

統合の結果は high 2・medium 7・low 12・除外 3・評価の対立 4。

| 発見 | 型 | 行き先 |
|---|---|---|
| high: 単一ファイルの get / put / cp が `--dry-run` を使わない | N2 | 156 |
| high: 再帰の delete に share の root を渡すと中身を消す | (型の外) | 157 |
| medium: 再帰の delete の directory の判断が CLI にしか無い | N1 + N2 | 158 |
| medium: ファイルの copy が同じパスを断らない | N2 | 159 |
| medium: download の `overwrite: false` の仕上げの差 | N2 | 160 |
| medium: `shares` が URL の password を捨てる | N2 | 161 |
| medium: `mput` の再帰でない走査が symlink を辿る | N2 | 162 |
| medium: 単一と再帰の option を 1 つの struct に平らに持つ | (構造の案) | 下の「構造の案」 |
| medium: テストの台本の status が実サーバと合っているかを確かめる手段が無い | (テスト) | 158 の対応方針 4 と下の記録 |
| low 12 件 | | 下の「記録だけ」 (2 件は 159 の案) |

## 構造の案 (156 を直すときに決める)

`Get`・`Put`・`Copy` は、単一ファイルと再帰の option を 1 つの struct に平らに持ち、`run()` の `if recursive` で分ける。再帰でしか読まない option が単一の枝から見えるので、「受け付けて使わない」形が繰り返し生まれる (`--dry-run`・`--per-file-timeout`・`--include`)。
案: `run()` の頭で、再帰の値を `-r` のときだけ non-nil になる 1 つの値 (または `enum Mode { single, recursive(…) }`) に変換してから分岐する。

## 記録だけ (今は動かさない。着手する条件を書く)

- **時間の上限の option を受け付けて使わない入口** (N2): `--per-file-timeout` は全部のサブコマンドが受け付ける (`TransportOptions`) が、読むのは `get -r`・`put -r`・`cp -r` の 3 か所だけ。`watch --reconnect` の枝は `withOperationDeadline` を通らないので、`--operation-timeout` を使わず、`TransportOptions.validate()` (値の範囲の検査) も走らない (反証レビューの読み)。条件: 129 で `mget -r` をライブラリの再帰へ寄せるとき。それまでに直すなら、上限を実際に当てるか、help の文を直す
- **`get --create-dirs` が何も変えない** (N2): one-shot の download は必ず親の dir を作る。session の download は作らない。条件: 125 で download を 1 本にするとき、親を作るかを引数にする。CLI の flag は、そのとき外すか働くようにする
- **`--no-overwrite` の意味が `get`・`put` (失敗する) と `mget`・`mput` (飛ばして exit 0) で違う** (N2)。README・docs に理由は無い。揃える向きは利用者に見える変更なので、ユーザーの判断が要る (140 の作業のときに伺う)。
  選択肢: `mget`・`mput` に `--skip-existing` を足して `--no-overwrite` を「失敗」に揃える (失うもの: 飛ばして exit 0 を前提にした script が失敗するようになる) / 今のまま差を help と docs に書く
- **長さ 0 の byte-range lock を断る判断が CLI にしか無い** (N1): `ByteRangeLock.validateOptions` の `guard length > 0`。ライブラリの `withFileLock` は受け付ける。
  ライブラリで断る案は退けた (下の「外した候補」)。条件: 145 で offset + length のあふれを直すとき、`withFileLock` の doc に長さ 0 の意味を書き、CLI の検査の理由をコメントに書く。Samba・Windows が長さ 0 をどう扱うかは未実測
  → 145 で doc とコメントを書いた (lock の経路に offset + length のあふれは無かった)
- **password の読み方が入口で違う** (N2): stdin は前後の CR / LF を落とし、env は落とさない。TTY の `getpass` は長い入力を切り詰めうる (macOS で未実測)。条件: 147 の資格情報の種別を触るとき。正規化を 1 つの関数にする。`getpass` を自前の termios に替える案は、シグナルで抜けたときに echo を戻す後始末が要るので、`readpassphrase(3)` と比べてから
- **空の username を anonymous に読み替える判断が CLI の `makeCredential` にしか無い** (N1)。条件: 147 と同じとき。実サーバが空の username をどう扱うかは未確認
- **`smbcli setacl` は `--force` を付けても空の DACL を書けない** (N1): ACE が 0 個だと `dacl: nil` を渡す。ライブラリは空の DACL を書ける。条件: setacl を次に触るとき。`--force` の help から empty の語を外すか、`dacl: []` を渡してライブラリの `validateWritableDACL` に任せる
- **URL のパスは空の要素 (`a//b`) を詰めて受け、ライブラリの API は断る** (N2): `SMBURLParser.parseReadURL` の `omittingEmptySubsequences: true`。条件: 144 で名前の規則を 1 つにするとき
- **`sparse --query` を付けて `--zero-offset` と `--length` の片方だけを指定すると、対かの検査を飛ばし、zero を実行しない** (型の外。両方を付ければ `--query` があっても実行する)。「受け付けて使わない」形。条件: 156 と同じ作業で、片方だけの指定を `--query` の有無にかかわらず断る
- **`mget`・`mput` が、走査・上書きの判定・timeout をライブラリと別に持つ** (構造): 129・141・done/016 の方針 (ライブラリの再帰の転送へ寄せる) と重なる。再帰でない走査も深さ 1 として同じ関数を通すと、162・`--per-file-timeout`・`--no-overwrite` がまとめて閉じる
- **unit の台本の status が実サーバと合っているかを確かめる手段が無い**。`InMemoryTransport` は台本どおりに返すだけで、拒否の status (`FILE_IS_A_DIRECTORY` など) は台本に書けば返る (`SMBSessionOperationTests` に前例がある)。危険は、台本の作者が実サーバと違う status を書くこと。158 のテストでは、台本の status を E2E の実測と突き合わせる

159 の直し方の案として出た low 2 件 (同じパスの比べ方を 1 つの値の型にする・コピー元を FILE_SHARE_READ だけで開く) は 159 の対応方針に入れた。

## 外した候補 (再提起するなら、ここに書いた条件を満たすこと)

- **`TransportOptions` に、入口ごとに受け付けるかを表す型の引数を持たせる**: 困っているのは上限が働かない入口が 3 つあることだけ。上限を当てるか、働かない入口で断れば足りる
- **長さ 0 の lock を「欠陥」としてライブラリで断る**: MS-FSA では長さ 0 の lock は正当な操作 (監査の反証の担当 2 体の指摘。条番号は引かれていない)。公開 API で断ると、仕様が許す入力を狭める。再提起の条件: Samba か Windows で長さ 0 の LOCK が拒否される実測、または条文
- **既に issue がある項目**: 125・129・140・141・144・145・147、done/022 (再帰の download の path traversal)・done/028 (再帰の upload の symlink)。重なる分は出し直していない

## 評価が割れた点 (どれも実装の前にユーザーの判断が要る)

- `--dry-run` の直し方 (断る / 単一ファイルにも実装する): 156
- 同じパスの copy の検査の範囲 (常に / overwrite のときだけ / 共有違反に任せる): 159
- `--no-overwrite` をどちらに揃えるか: 上の記録
- 長さ 0 の lock をライブラリで断るか: 断らない (上)

## 攻めて見つからなかった範囲

入口が 1 つしか無い操作の一覧と「規則 × 入口」の表は、統合の出力に含まれていない (run の記録は tmp にあり、残らない)。
次の entry-parity 監査は、rename・mkdir・ACL の読み取り・watch の入口を挙げたかを最初に確かめること (今回の発見に含まれていない)。`bin/` の script は入口として読まれたかが分からない。

## 進捗

- 2026-12-05: [161](161-bug-smbcli-shares-drops-url-password.md) で解消 (smbcli shares は URL の password を使うようになった)。この issue は継続

- [ ] 着手する条件が来た項目から、それぞれの issue で扱う (この issue は記録)
- [x] 156 で解消 (2026-12-05): `-r` なしの `--dry-run` を `validate()` で断る (案 A)。「構造の案」は採らなかった (断る形なので、単一の枝から再帰の option が見える構造は残る。
  同じ形の「受け付けて使わない」option がまた問題になったら再提起)。「記録だけ」の `sparse --query` の片方の指定は 156 では触っていない (継続)
- [x] 157 で解消 (2026-12-05): share の root の再帰の delete はライブラリで断る (案 A)

- 2026-12-06: 160 で解消 (ディレクトリの download も overwrite: false で既にある宛先を残す)。162 で解消 (mput は -r が無くても通常のファイルだけを送る)
- 2026-12-06: 158 で解消 (再帰の delete の directory の判断をライブラリへ移し、対象の種類をサーバの答えで決める。台本の status は E2E の実測と突き合わせた)
- 2026-12-06: 159 で解消 (overwrite の copy で同じファイルへの copy を断る。祖先への directory の copy は 250 へ切り出した)。この issue は継続

## 決着 (2026-12-10)

「記録だけ」の各項を、今直す・行き先の issue へ振り分けた。この issue に残る作業は無いので done へ移す。

| 記録 | 行き先 |
|---|---|
| 時間の上限の option を受け付けて使わない入口 | 129 へ移した |
| `get --create-dirs` が何も変えない | 125 へ移した |
| `--no-overwrite` の意味の差 (ユーザーの判断が要る) | 129 へ移した (着手の前に伺う、を選択肢ごと書いた) |
| 長さ 0 の byte-range lock | 145 へ移した (外した候補の再提起の条件も一緒に) |
| password の読み方・空の username | 147 の D1 へ移した |
| setacl `--force` で空の DACL を書けない | 今直した: CLI は空の DACL を作れないので、`--force` の help を「deny だけの DACL を許す」にした。空の DACL を書く口を足すのは、要る場面が出てから |
| URL のパスの空の要素 | 144 へ移した |
| `sparse --query` で片方だけの指定 | 今直した: 検査を `validate()` へ移し、`--query` の有無にかかわらず断る。変異 (「`--query` のときは飛ばす」を戻す) で `testSparseCommandParsesActionsAndValidates` が赤 |
| `mget`・`mput` が走査・判定・timeout を別に持つ | 129 へ移した |
| unit の台本の status と実サーバの照合 | 158 で、台本の status を E2E の実測と突き合わせた。一般の手段 (台本の status を機械で照合する) は作らない。再提起するなら、台本の status が実サーバと食い違って退行を見逃した例を添える |
| 構造の案 (単一と再帰の option を平らに持つ) | 156 で採らなかった (上の進捗)。同じ形の「受け付けて使わない」option がまた問題になったら再提起 |

- commit: `fix: sparse の片方だけの範囲の指定を --query でも断り、setacl --force の help から empty を外す (issue 163・169 の記録)`
