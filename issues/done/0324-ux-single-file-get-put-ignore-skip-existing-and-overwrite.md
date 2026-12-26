# 0324 (ux): 単一ファイルの smbcli get / put が --skip-existing を読まずに上書きする

起票日: 2026-12-23

出典: [0318](0318-design-audit-smbee-sources-tests-2026-12-22.md) の「担当の外で気づいたこと」

## 概要

`smbcli get --skip-existing <url> <file>` は、`-r` が無いと `--skip-existing` を読まない。`get` と `put` は省略時に上書きなので、既にあるファイルを、断りも警告も無く上書きする。

- 読まない箇所: `Sources/smbcli/SMBCLI.swift` の get・put の `run()`。`skipExisting` と `continueOnError` を渡すのは `recursive` の枝だけで、`validate()` も見ていない (コードを読んで確かめた。実行はしていない)
- help は「Skip recursive items whose destination already exists」と書く。`-r` が必須とは書いていない
- `mget` / `mput` は 1 ファイルでも `--skip-existing` のとおりに飛ばす
- `cp` も読まないが、省略時は上書きせず失敗するので、ファイルは失われない

## 過去の決定との関係

156 は、`-r` が無いと読まれない option (`--include`・`--exclude`・`--skip-existing`・`--continue-on-error`) を「書き込みの結果を増やさない」として直さなかった。
`--skip-existing` には当てはまらない。飛ばすつもりのファイルが上書きされる。

## 対応方針

- 案 A: 単一ファイルでも飛ばす。`mget` / `mput` と揃う。今 flag を付けて上書きしている script は、上書きしなくなる
- 案 B: `-r` が無ければ `--dry-run` と同じく使い方の誤りで断る。今 flag を付けている script は失敗するようになる

決定: 案 A (2026-12-23 ユーザー承認)。`--continue-on-error` は 1 ファイルでは意味が無いので、そのままにする。

## 結果 (2026-12-23)

- `get` / `put` は、`-r` が無くても `--skip-existing` で既存のファイルを残し、終了コード 0 で終わる。`skip <path>` を出し、`--json` では成功の出力に `"action":"skip"` が付く
- 宛先がディレクトリなら今までどおり失敗する。`mget` / `mput`・`-r` は名前を組み立てるので飛ばすが、単一ファイルでは宛先を人が書くので、書き間違いを成功と読ませない
- `put` は送る前に stat で有無を確かめる。stat を拒否されたら (書けるが読めないファイル)、上書きしない CREATE の答えで決める。手元のファイルが無い・ディレクトリのときは、飛ばさずに失敗する
- 確かめた後に別の client が作ったファイルも残す。サーバへ「無ければ作る」(FILE_CREATE、`--atomic-replace` では置き換えない rename) と頼むので、上書きしない
- `--resume` を一緒に付けたら、`-r` と同じく続きから転送する (225)
- [x] 実装を 10 か所わざと壊すと、`SMBCLISkipExistingTests` のどれかが落ちた
- [x] CI: `28906f7` で Test の `macos-tsan` 以外の全 job・E2E・Performance が通った (run 51279643801)。`macos-tsan` は runner の未割り当てで走らず、
  この変更を含む `38e8c51` で通った (run 51300896218)

## 残っていること

- `cp --replace --skip-existing` (`-r` なし) は `--skip-existing` を読まずに上書きする (コードを読んだだけで、実行していない)。上の「省略時は上書きせず失敗する」は `--replace` が無いときの話。
  この issue の承認の範囲は `get` / `put` なので直していない
  → 0347 で解消
- `get` で、転送が終わってファイルを置く直前の確認から置くまでの間に現れた名前は、置き換えうる (160 に記録した窓。`-r` は排他の rename を使う)
- `mget --skip-existing` は、転送中に現れたファイルで失敗する。`get` は飛ばす。以前からの動作で、ファイルは失われない (コードを読んで確かめた)
  → 0347 で解消
