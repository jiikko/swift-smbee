# 137 bug: smbcli の mget -r が、SMB の相対パス (`\` 区切り) をそのまま 1 つのローカルのファイル名にする

起票日: 2026-12-05
関連: [129](../129-bug-smbcli-mget-recursive-bypasses-library-guards.md), [146](../146-chore-duplication-audit-low-findings-and-rejections.md)

## 概要

`smbcli mget -r` は、リモートの相対パス (例: `sub\a.txt`) を `URL.appendingPathComponent` にそのまま渡してローカルの保存先を作る。
POSIX では `\` は区切りではないので、`sub/a.txt` ではなく `sub\a.txt` という名前の 1 ファイルが保存先の直下にできる。
ライブラリの再帰 download (`get -r`) は要素ごとにローカルのパスを組むので、同じ入力で結果が違う。

2026-12-05 の duplication 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合) の発見。実行での再現はしていない (コードを読んで導いた)。
main が確かめたこと: `Sources/smbcli/BatchCommands.swift` の `remoteRecursiveBatchGlobEntries` が `SMBPath.join(relativeDirectory, entry.name)` で `relativePath` を作り、`MGet.download` が `URL(fileURLWithPath: localDirectory).appendingPathComponent(file.relativePath)` を使う。
`SMBPath.join` が `normalize` の後に `\` で繋ぐこと、ライブラリの側が要素ごとに `appendingPathComponent(entry.name)` を使うこと、この経路に `\` を `/` に直す処理が無いことは、反証レビューが確かめた。

## 発火条件

`smbcli mget -r smb://host/share/dir '*' ./out` で、`dir` の下に 1 段以上のサブディレクトリがある。
`./out/sub/a.txt` ができず、`./out/sub\a.txt` ができる (error は出ない)。`--no-overwrite` の存在判定も同じ誤ったパスで行う。

## 対応方針

1. 先に、2 段のディレクトリを持つ fake のリモートで `mget -r` を通し、ローカルにできるパスを assert するテストで赤を見る
2. リモートの相対パスからローカルの URL を作る処理を 1 つにして (`SMBPath` に package の関数)、SMB の区切りで分け、要素ごとに append する (名前の検査は、session の経路では `validateRemoteEntryName` が既に行っている)。ライブラリの再帰 download と `MGet.download` の両方が呼ぶ
3. 129 (mget -r が glob とガードを別に持つ) と同じ作業で扱える。129 で mget -r がライブラリの再帰 download を呼ぶ形になれば、この経路は消える
4. ローカルの FS に固有の衝突は、この検査では止まらない (反証の担当の指摘。未確認): macOS の `:`、NFC と NFD で別のリモート名が APFS で同じ名前に写り `--no-overwrite` を通り抜ける経路。扱いを決めてテストを置く

## 関連ファイル

- `Sources/smbcli/BatchCommands.swift`: `MGet.download` / `remoteRecursiveBatchGlobEntries` / `RemoteBatchFile`
- `Sources/SMBee/SMBPath.swift`: `join` / `validateDirectoryEntryName`

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

崩せなかった主張: 上の経路の全部。足した事実 (129 の作業で一緒に扱う): `mget -r` の再帰には深さの上限 (`validateRecursionDepth`) が無い (ライブラリの `downloadDirectoryRecursive` には有る。main が grep で確かめた)。`BatchCommands.swift` の `appendRemoteRecursiveBatchGlobEntries(endpoint:credential:…)` は自分自身からしか呼ばれない overload で、`validateRemoteEntryName` も呼ばない (レビューの指摘。main は未確認)。

## 進捗

- [x] テストで赤を確認した。テストは 2 つ。
  - unit: `SMBCLIBatchTests.testRemoteBatchFileMapsSMBRelativePathToNestedLocalFile`。2 段の相対パスが `out/sub/deeper/a.txt` になることを見る。
  - smoke: `bin/e2e/smbcli-smoke.sh` が `mget --recursive` で落としたファイルを `cmp` する。
  - 旧い `directory.appendingPathComponent(relativePath)` に戻すと、unit は `sub\deeper\a.txt` の 1 要素で落ちる。
    smoke は足した `cmp` で落ち、ファイルは `mget-recursive/child\nested.txt` に保存される (Linux container と Apple container の Samba、smb302-encrypted-required)。
- [x] 修正した (単独の commit「fix(smbcli): mget -r がリモートの相対パスを要素ごとにローカルのパスへ写すようにする (issue 137)」)。
  - `RemoteBatchFile.localFile(under:)` が `SMBPath.splitSMBPathComponents` で分けて、要素ごとに append する。
  - 対応方針 2 の「`SMBPath` に package の関数を置き、ライブラリと共有する」は採らなかった。
    ライブラリの再帰 download は既に要素ごと (`entry.name`) に append しており、相対パスを分ける処理が要らない。1 つの経路に寄せる作業は 129 で行う。
- 敵対的レビュー (opus 1 体、2026-12-05) の結果は P1・P2 なし。
  - 崩せなかった主張: 外へ書く入力・要素を落とす入力は無い。各要素は `validateDirectoryEntryName` を通った名前で、`SMBPath.join` の `normalize` も空・`.`・`..` を拒む。
  - 崩せなかった主張: 非再帰の `mget` は `[name]` になり、前と同じ。`--no-overwrite`・`--dry-run` も同じ `localFile` を使う。
  - P3 (記録): 途中のローカルのパスに既にある symlink を辿る。`out/child -> /elsewhere` なら `/elsewhere/nested.txt` に書く。
    ライブラリの `get -r` も同じ動き (`appendingPathComponent(entry.name)` + `createDirectory`) なので、扱うなら両方の経路で決める。
  - P3 (記録): unit テストは `localFile` だけを見る。`MGet.download` が `localFile` を使わなくなる退行は、smoke (`.github/workflows/e2e.yml` が回す) だけが捕まえる。
  - P3 (記録): `--progress` の行は `\` 区切りの `relativePath` のまま (表示だけ)。

## 残り

2026-12-09: 下の残りは 129 の進捗に「137 から継続」として移した。この issue は done にする。


- 対応方針 4 (APFS の NFC/NFD・大小文字の同一視・macOS の `:` の衝突) は未着手。ライブラリの `get -r` にも同じ衝突がある。
- 129 で扱うもの: reparse point を飛ばさない・深さの上限が無い・死んでいる `appendRemoteRecursiveBatchGlobEntries(endpoint:…)` の overload。
