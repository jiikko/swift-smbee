# 141 design: ローカルの再帰の走査が put -r (ライブラリ) と mput -r (CLI) で別の実装で、隠しファイル・深さ・名前の検査が食い違う

起票日: 2026-12-05
関連: [129](129-bug-smbcli-mget-recursive-bypasses-library-guards.md), [131](131-chore-design-audit-low-findings-and-rejections.md) (L1), [146](146-chore-duplication-audit-low-findings-and-rejections.md)

## 概要

ローカルのディレクトリを再帰で辿って送るファイルを決める処理が 2 つある。

- `smbcli put -r` / `SMBee.uploadDirectory`: ライブラリの `uploadDirectoryRecursive`
- `smbcli mput -r`: CLI の `localRecursiveBatchGlobEntries` (`FileManager` の enumerator に `.skipsHiddenFiles`)

食い違いは 2 つ: 隠しファイル (mput -r は飛ばし、put -r は `contentsOfDirectory(options: [])` で送る) と、深さの上限 (ライブラリは `validateRecursionDepth` を呼び、mput -r は呼ばない)。
監査が挙げた「名前の検査の食い違い」は誤りだった (どちらもローカルの名前に `validateDirectoryEntryName` を呼ばない。反証レビューが確かめた)。

2026-12-05 の duplication 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合) の発見。実行での再現はしていない (コードを読んで導いた)。
main が確かめたこと: `Sources/smbcli/BatchCommands.swift` の enumerator が `options: [.skipsHiddenFiles]` を渡していて、`Sources` の中で隠しファイルを飛ばす指定はここだけであること、`validateRecursionDepth` を呼ぶのが `SMBClientAPI.swift` だけで smbcli に無いこと。

## 発火条件

`.env` や `.gitignore` を含むディレクトリを送る。`put -r` は送り、`mput -r '*'` は送らない。どちらも知らせは出ない。
深さの差: 64 段を超えるディレクトリ (上限の値は監査の報告のまま。main は未確認) を `put -r` は断り、`mput -r` は辿る。

## 判断が要る点 (隠しファイル)

どちらに揃えるかは利用者に見える挙動の変更で、意図して分けた記録は見つかっていない (監査のエージェントが issues/ と docs/ を探した)。

- (a) ライブラリに揃えて送る: `mput -r` が、今まで送らなかった `.env`・`.git`・`.DS_Store` を送るようになる
- (b) CLI に揃えて飛ばす: `put -r` と `SMBee.uploadDirectory` の利用者は、今まで送られていた隠しファイルが送られなくなる (公開 API の挙動の変更)
- (c) 差を残し、`--help` と README に理由を書く。走査の実装は 1 つにして、隠しファイルの扱いだけを引数にする

## 対応方針

1. 上の判断をもらう
2. `SMBLocalTransferHelpers.swift` に package のローカルの走査を 1 つ置く (symlink を飛ばす・深さの上限・`validateDirectoryEntryName`・相対パスの計算・glob)。`put -r` と `mput -r` の両方が呼ぶ
3. 同じローカルのディレクトリを両方の入口に通し、送るファイルの一覧が一致する (理由のある差を除く) テストを置く
4. 129 と 131 の L1 と同じ作業で扱う

## 進捗

- 2026-12-05: 162 で、通常のファイルの判定 (`isLocalBatchUploadCandidate`) だけを mput の 2 つの走査で共有した。走査の統合・隠しファイル・upload の open の `O_NOFOLLOW` (162 の反証レビューの記録) はこの issue に残る

- [x] 隠しファイルの扱いの判断 (2026-12-06 ユーザー決定: (a) 送る側に揃える)
- [x] 走査を 1 つにする (2026-12-09)
  - `SMBLocalTransferHelpers.swift` に package の `smbLocalDirectoryChildren(of:)` を置いた (1 段を読む。隠しファイルを含める・symlink は飛ばして辿らない・名前で並べる)。`SMBClient.uploadDirectoryRecursive` (put -r) と smbcli の `localRecursiveBatchGlobEntries` (mput -r) の両方がこれで辿る。mput -r は `FileManager.enumerator(.skipsHiddenFiles)` をやめ、`SMBPath.validateRecursionDepth` (package にした) で put -r と同じ深さの上限 (根の下 64 段) を持つ
  - mput -r の `--exclude` は、put -r と同じ照合 (`recursiveEntryIsExcluded`: 名前か相対パス、区切りは `/` でも `\` でもよい) で、一致したディレクトリも刈る (前はファイルにだけ当たり、区切りを含む pattern は当たらず、ディレクトリを外す手段が無かった)。pattern (include) はファイルにだけ当たる。`--help` を直した
  - 読めないディレクトリ (mode 000・macOS のプライバシー保護が守る `~/.Trash` など) は、何も送る前に batch を止める (error にはそのディレクトリのパスを付ける。`SMBCLIFileFailure`)。put -r も `--continue-on-error` が無ければ同じ所で止まる。前の enumerator は何も言わずに飛ばしたので、batch が全部送れたように見えた。外すには `--exclude` を使う
  - テスト (SMBCLIBatchTests): `testRecursiveUploadsSendTheSameFilesFromBothEntries` (隠しファイル・隠しディレクトリ・入れ子・ファイルとディレクトリへの symlink を含む木を両方の入口に通して一覧が一致する。`--exclude` で隠しディレクトリを名前と glob で刈る)、`testRecursiveUploadsRefuseTheSameDepthFromBothEntries` (64 段は通り 65 段は両方 `invalidRecursion`)、`testRecursiveUploadsStopAtAnUnreadableDirectoryFromBothEntries` (root では skip。macOS の CI と uid 1000 の Linux container で走る)
  - 変異 (Linux container): mput の `--exclude` を前の照合 (`isExcludedByGlob` の名前と `\` の相対パスだけ) に戻す → 赤 (`nested/sub` と `nested\sub` で刈れない) / 共有の 1 段に `.skipsHiddenFiles` を戻す → 赤 / mput の深さの検査を外す → 赤 / symlink を飛ばす検査を外す → 赤 / mput の前の enumerator の実装を戻す → 2 件赤 / mput のディレクトリの刈りを外す → 赤 / 読めないディレクトリを `try?` で飛ばす → 赤 (uid 1000)
  - 検証: 全体 1188 本 (skip 31) 失敗 0 (Linux container)、smbcli の smoke (macOS の smbcli → Apple container の Samba、mput -r を含む) 緑、make lint rc=0、macOS の swift build rc=0
  - 2 周目の反証レビュー (opus 1 体、刈りと読めないディレクトリの直しに対して): P2 2 件。区切りを含む `--exclude` が mput では当たらない → ライブラリと同じ照合に揃えて直した。`--exclude '*.log'` が `x.log` という名前のディレクトリを刈り、その下のファイルを送らなくなった → put -r と同じ挙動で、ユーザー決定 (a) (put -r に揃える) の範囲なので残した。`mget -r` の `--exclude` はディレクトリを刈らないので、送る向きと受け取る向きで差がある (146 へ記録)。P3 (help の文・error がパスを言わない・テストが入れ子の刈りと区切りを試していない) は直した
  - 残る差 (理由のあるもの): mput は通常のファイルだけを送る (162)。ライブラリはディレクトリでも symlink でもないもの (FIFO を含む) を送ろうとする (→ [0351](0351-bug-smbcli-put-creates-remote-directory-before-checking-local-source.md) から、送るのは通常のファイルと `/dev/null` だけ。FIFO も待たずに断る)。mput の pattern は 1 つで名前だけに当たり、put -r の include は名前か相対パスに当たる (CLI の契約の違い)
  - 反証レビュー (opus の read-only 1 体): P2 1 件 (読めないディレクトリで mput -r が止まるようになった。隠しファイルを辿るので `~/.Trash` で当たりやすい) を受けて、止める形に決めて理由をコードに書き、テストで固め、mput の `--exclude` をディレクトリに効かせた。P3 (ライブラリで子の resourceValues を先にまとめて読むので、取り消しの確認と失敗の順が少し変わる。どちらも prefetch のキャッシュから読むので実際には届かない) は受容。崩せなかったこと: ライブラリの並び・symlink を先に飛ばすこと・include / exclude に渡す名前と相対パスは前と同じ。根の外へ出ないこと (子の URL は親から作る)。根が symlink のときは両方の入口が辿る (→ [0351](0351-bug-smbcli-put-creates-remote-directory-before-checking-local-source.md) で測ると違った。macOS は失敗し、Linux は何も送らずに成功と答えていた。今はどちらでも断る)

- 2026-12-06: 162 は done (872cc60 の verify rc=0)。この issue は open のまま

## ユーザー決定 (2026-12-06)

- (a) を採る: `mput -r` も隠しファイルを送る (put -r / `SMBee.uploadDirectory` に揃える)。`.skipsHiddenFiles` を外し、走査を 1 つにする
