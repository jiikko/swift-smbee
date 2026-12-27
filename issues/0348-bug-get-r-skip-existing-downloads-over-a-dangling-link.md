# 0348 (bug): `get -r --skip-existing` が、壊れたリンクを受け取った後に飛ばし、`--dry-run` では受け取ると表示する

起票日: 2026-12-27

出典: [0347](done/0347-bug-smbcli-cp-and-mget-skip-existing.md) の「残っていること」。直すことは 2026-12-27 にユーザーが承認した。

## 概要

`get -r --skip-existing` (`downloadDirectory(skipExisting: true)`) は、手元の名前が使われているかをリンクの先で見ていた (`SMBDirectoryTransfer.keepsLocalItem` の `fileExists`)。
壊れたリンク (先の無いシンボリックリンク) は「無い」と読むので、次のようになっていた。リンクが上書きされることは無い (置くときに 281 の処理が断る)。

| 相手 | 直す前 | 直した後 |
|---|---|---|
| ファイル | 中身を全部受け取ってから `skip` | 受け取らずに `skip` |
| ファイル (`--dry-run`) | `download` と表示 | `skip` と表示 |
| ディレクトリ | `createDirectory` が失敗する | 中へ入らずに `skip` |
| ディレクトリ (`--dry-run`) | `mkdir` と中のファイルの `download` を表示 | `skip` と表示 |

## 対応方針

- `mget` と `get` が使っていた判定 (`localNameIsTaken`) をライブラリへ移し (`smbLocalNameIsTaken`)、`keepsLocalItem` も同じ関数を呼ぶ。中身は、リンクを辿らない既存の `smbLinkStatus` (`lstat`) にした
- 置く瞬間の処理 (281) は変えない。転送中に現れた名前は今までどおりそこで飛ばす
- `--resume --replace` と一緒のときは今までどおり resume が先 (225)。壊れたリンクは受け取ったファイルに置き換わる

## 関連ファイル

`Sources/SMBee/SMBDirectoryTransfer.swift`・`Sources/SMBee/SMBLocalDownloadInstallation.swift`・`Sources/smbcli/BatchCommands.swift`・`docs/api-stability.md`・`bin/e2e/smbcli-smoke.sh`
