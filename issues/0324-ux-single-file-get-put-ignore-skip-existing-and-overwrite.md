# 0324 (ux): 単一ファイルの smbcli get / put が --skip-existing を読まずに上書きする

起票日: 2026-12-23

出典: [0318](done/0318-design-audit-smbee-sources-tests-2026-12-22.md) の「担当の外で気づいたこと」

## 概要

`smbcli get --skip-existing <url> <file>` は、`-r` が無いと `--skip-existing` を読まない。`get` と `put` は省略時に上書きなので、既にあるファイルを、断りも警告も無く上書きする。

- 読まない箇所: `Sources/smbcli/SMBCLI.swift` の get・put の `run()`。`skipExisting` と `continueOnError` を渡すのは `recursive` の枝だけで、`validate()` も見ていない (コードを読んで確かめた。実行はしていない)
- help は「Skip recursive items whose destination already exists」と書く。`-r` が必須とは書いていない
- `mget` / `mput` は 1 ファイルでも `--skip-existing` のとおりに飛ばす
- `cp` も読まないが、省略時は上書きせず失敗するので、ファイルは失われない

## 過去の決定との関係

156 は、`-r` が無いと読まれない option (`--include`・`--exclude`・`--skip-existing`・`--continue-on-error`) を「書き込みの結果を増やさない」として直さなかった。
`--skip-existing` には当てはまらない。飛ばすつもりのファイルが上書きされる。

## 対応方針 (判断待ち)

- 案 A: 単一ファイルでも飛ばす。`mget` / `mput` と揃う。今 flag を付けて上書きしている script は、上書きしなくなる
- 案 B: `-r` が無ければ `--dry-run` と同じく使い方の誤りで断る。今 flag を付けている script は失敗するようになる

推奨は案 A。`--continue-on-error` は 1 ファイルでは意味が無いので、そのままにする。
