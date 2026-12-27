# 0347 (bug): smbcli の cp と mget が、--skip-existing で残すはずのものを上書き・失敗する

起票日: 2026-12-26

出典: [0324](0324-ux-single-file-get-put-ignore-skip-existing-and-overwrite.md) の「残っていること」。直すことは 2026-12-26 にユーザーが承認した。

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
  - 宛先がディレクトリなら失敗する。飛ばすときも、送信元が無い・ディレクトリ・宛先と同じなら失敗する (書き間違いを成功と読ませない)
  - stat の後に別の client が作ったファイルも残す。サーバへ上書きしない CREATE (`--atomic-replace` では置き換えない rename) を頼む
  - コピーの `fileIsADirectory` は飛ばさない。コピーは送信元を先に開くので、どちらのことか分からない
- `mget`: 有無の確認で壊れたリンクも「ある」と数える。受け取ったファイルは `get -r --skip-existing` と同じ処理 (`SMBClientSession.downloadSkippingExisting`、281) で置き、
  名前が取られていたら飛ばして次へ進む。取ったのがファイル・リンク・ディレクトリのどれでも同じ
  - この処理は、Linux で `link(2)` が ENOSYS を返す filesystem (FUSE の一部) で失敗した。`mget` にも届くようになるので、ENOSYS も「ハードリンク未対応」に数えて、確認してから rename する段へ進める (実際の FUSE では未確認)

## 確かめたこと (2026-12-26)

- [x] unit 1662 本 (Linux、66 本 skip、失敗 0)・`make lint`・macOS の `swift build`
- [x] E2E (smb302-encrypted-required)。`smbcli-smoke.sh` に、`cp --replace --skip-existing` が残す・無い名前へはコピーする・`mget --skip-existing` が壊れたリンクを残す、を足した
- [x] 実装を 14 か所わざと壊すと、`SMBCLISkipExistingTests` か `SMBRecursiveDownloadCollisionTests` のどれかが落ちた
- [x] CI: `ee9b6926` で Test (run 51906731353、`macos-tsan` を含む)・E2E・Performance・Issues の全 job が通った

## 残っていること

- `get --skip-existing` (`-r` なし) は、確認してから置くまでの間に現れた名前を置き換えうる (0324 と 160 に記録した窓)。`mget` には、この変更で無くなった
  (排他の rename もハードリンクも無い exFAT などでは残る。281)
- `get -r --skip-existing` は、壊れたリンクを受け取った後に飛ばし、`--dry-run` では受け取ると表示する (`SMBDirectoryTransfer.keepsLocalItem` がリンクの先を見る)。以前からの動作で、直すかはユーザーに確認中
  → 0348 で解消

## 反証の結果 (2026-12-26、opus 1 体)

指摘 6 件。既存のファイルが上書き・削除される経路は、上の窓のほかに見つからなかった。

- 直した 4 件: `link(2)` の ENOSYS・送信元と宛先が同じ `cp` が成功になる・古いコメント 2 か所・足りないテスト
- 受け入れた 2 件
  - 宛先が stat を拒否するディレクトリで、サーバが CREATE に名前の衝突を返すと、`cp` は飛ばして 0 で終わる。stat の後に別の client がディレクトリを作ったときも同じ。
    名前の衝突だけでは、ファイルかディレクトリか分からない。`put` (0324) も同じで、Samba は FILE_IS_A_DIRECTORY を返すので失敗する。Windows の応答は未確認
  - 飛ばすときの送信元の確認は stat なので、Windows の壊れた symlink は「ある」と読む (コピーなら失敗する)。応答は未確認。ファイルは変わらない
