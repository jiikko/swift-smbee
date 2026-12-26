# 0347 (bug): smbcli の cp と mget が、--skip-existing で残すはずのものを上書き・失敗する

起票日: 2026-12-26

出典: [0324](done/0324-ux-single-file-get-put-ignore-skip-existing-and-overwrite.md) の「残っていること」。直すことは 2026-12-26 にユーザーが承認した。

## 直す前の動作

コードを読んで確かめた。直す前の実装は実行していない。

| 打つもの | 起きていたこと |
|---|---|
| `cp --replace --skip-existing` (`-r` なし) | `--skip-existing` を読まず、既存のファイルを上書きする |
| `cp --skip-existing` (`-r` も `--replace` もなし) | `--skip-existing` を読まず、名前の衝突で失敗する |
| `mget --skip-existing` で、手元の名前が壊れたリンク | 有無の確認がリンクの先を見るので「無い」と読み、受け取った後に、置くところで失敗する |
| `mget --skip-existing` で、転送中に手元の名前が現れた | 失敗し、残りのファイルを受け取らずに終わる |

## 直し方

- `cp`: `put` と同じ形にした。先に宛先を stat し、ファイルがあれば残して終了コード 0 で終わる。`skip <path>` を出し、`--json` では `"action":"skip"` が付く
  - `--replace` が無いときも同じ。`-r` と `get` / `put` (0324) に揃えた
  - 宛先がディレクトリなら失敗する。飛ばすときも、送信元が無い・ディレクトリなら失敗する (書き間違いを成功と読ませない)
  - stat の後に別の client が作ったファイルも残す。サーバへ上書きしない CREATE (`--atomic-replace` では置き換えない rename) を頼む
  - コピーの `fileIsADirectory` は飛ばさない。コピーは送信元を先に開くので、どちらのことか分からない
- `mget`: 有無の確認で壊れたリンクも「ある」と数える。受け取ったファイルは `get -r --skip-existing` と同じ処理 (`SMBClientSession.downloadSkippingExisting`、281) で置き、
  名前が取られていたら飛ばして次へ進む。取ったのがファイル・リンク・ディレクトリのどれでも同じ

## 残っていること

- `get --skip-existing` (`-r` なし) は、確認してから置くまでの間に現れた名前を置き換えうる (0324 と 160 に記録した窓)。`mget` には、この変更で無くなった
  (排他の rename もハードリンクも無い exFAT などでは残る。281)
