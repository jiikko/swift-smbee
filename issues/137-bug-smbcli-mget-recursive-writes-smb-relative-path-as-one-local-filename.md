# 137 bug: smbcli の mget -r が、SMB の相対パス (`\` 区切り) をそのまま 1 つのローカルのファイル名にする

起票日: 2026-12-05
関連: [129](129-bug-smbcli-mget-recursive-bypasses-library-guards.md), [146](146-chore-duplication-audit-low-findings-and-rejections.md)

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

- [ ] テストで赤を確認
- [ ] 修正 (129 と同じ作業か、単独か)
