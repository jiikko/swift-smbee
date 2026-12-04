# 140 bug: smbcli の mput --no-overwrite の「リモートに同名があるか」の判定がライブラリと食い違い、stat の失敗を「無い」と読む

起票日: 2026-12-05
関連: [129](129-bug-smbcli-mget-recursive-bypasses-library-guards.md), [146](146-chore-duplication-audit-low-findings-and-rejections.md)

## 概要

`smbcli mput --no-overwrite` は、送る前に「リモートに同名があるか」を自分で調べる。調べ方が経路ごとに違い、ライブラリの upload (`CREATE` の結果の `nameCollision` で決める) とも違う。

- 再帰でない経路: 列挙した名前の `Set<String>` との完全一致 (`remoteExistingFileNames`)。ディレクトリは除く
- `-r` の経路: `sessionPathExists` が `session.stat` を呼び、**どんな error でも `false` (無い) を返す**

2026-12-05 の duplication 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合) の発見。実行での再現はしていない (コードを読んで導いた)。
main が確かめたこと: `Sources/smbcli/BatchCommands.swift` の `sessionPathExists` が `catch { return false }` であること。ログは出していない。
完全一致の照合・ディレクトリの除外 (`!$0.isDirectory`) は、反証レビューが確かめた。`upload` が `overwrite: !noOverwrite` で呼ばれることは main が確かめた。

## 発火条件

1. サーバが大文字と小文字を区別しない share で、リモートに `A.txt` があり、ローカルの `a.txt` を `mput --no-overwrite` で送る。事前の照合は「無い」と判定し、upload が `nameCollision` で失敗して、batch が途中で止まる (skip にならない)
2. 再帰でない経路で、リモートに同名のディレクトリがある。照合はディレクトリを除くので「無い」と判定し、同じく `nameCollision` で止まる (`-r` の経路は stat なので「在る」と判定して skip する)
3. `-r` で、stat が認証の失敗・接続断・時間切れで失敗する。「無い」と読んで upload へ進む。upload は `overwrite: !noOverwrite` で呼ばれ、`--no-overwrite` のときは FILE_CREATE になるので、上書きはしない。同名があれば `nameCollision` で batch が止まる (skip にならない)
4. 事前の照合と upload の間に別の client がファイルを作る (check-then-act)

## 対応方針

1. 先にテスト: 大文字と小文字だけが違う名前を、`CREATE` で衝突を返す fake に置き、mput の再帰でない経路・`-r`・ライブラリの `uploadDirectory` の 3 つで skip になることを assert する。stat が接続断で失敗する場合に upload へ進まないことも assert する
2. 事前の照合をやめ、ライブラリと同じく upload の `catch SMBError.nameCollision where noOverwrite` を skip として数える。check-then-act の窓も消える
3. `--dry-run` が事前の照合を要るなら、ライブラリの照合 (`SMBDirectoryEntrySelection`。`SMBClientSession.swift` にある) を package にして使う
4. 握り潰していた stat の失敗は、残すなら理由つきの warn を出す

## 関連ファイル

- `Sources/smbcli/BatchCommands.swift`: `MPut` の `remoteExistingFileNames` / `sessionPathExists` / `upload`

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

直した記述: 発火条件 3 (最初の本文は「上書きする」と書いたが、FILE_CREATE なので上書きはしない。起きるのは batch の停止)。足した事実: `-r` の経路は `--no-overwrite` が無くてもファイルごとに stat を打つ (余分な往復。レビューの指摘。main は未確認)。

## 進捗

- [ ] テストで赤を確認
- [ ] 修正
