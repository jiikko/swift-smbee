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
- [ ] 走査を 1 つにする

- 2026-12-06: 162 は done (872cc60 の verify rc=0)。この issue は open のまま

## ユーザー決定 (2026-12-06)

- (a) を採る: `mput -r` も隠しファイルを送る (put -r / `SMBee.uploadDirectory` に揃える)。`.skipsHiddenFiles` を外し、走査を 1 つにする
