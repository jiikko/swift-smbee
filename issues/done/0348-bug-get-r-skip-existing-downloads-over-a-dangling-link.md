# 0348 (bug): `get -r --skip-existing` が、壊れたリンクを受け取った後に飛ばし、`--dry-run` では受け取ると表示する

起票日: 2026-12-27

出典: [0347](0347-bug-smbcli-cp-and-mget-skip-existing.md) の「残っていること」。直すことは 2026-12-27 にユーザーが承認した。

## 概要

`get -r --skip-existing` (`downloadDirectory(skipExisting: true)`) は、手元の名前が使われているかをリンクの先で見ていた (`SMBDirectoryTransfer.keepsLocalItem` の `fileExists`)。
壊れたリンク (先の無いシンボリックリンク) は「無い」と読むので、次のようになっていた。リンクが上書きされることは無い (置くときに 281 の処理が断る)。

| 相手 (`--resume` なし) | 直す前 | 直した後 |
|---|---|---|
| ファイル | 中身を全部受け取ってから `skip` | 受け取らずに `skip` |
| ファイル (`--dry-run`) | `download` と表示 | `skip` と表示 |
| ディレクトリ | `createDirectory` が失敗する | 中へ入らずに `skip` |
| ディレクトリ (`--dry-run`) | `mkdir` と中のファイルの `download` を表示 | `skip` と表示 |

## 対応方針

- `mget` と `get` が使っていた判定 (`localNameIsTaken`) をライブラリへ移し (`smbLocalNameIsTaken`)、`keepsLocalItem` も同じ関数を呼ぶ。中身は、リンクを辿らない既存の `smbLinkStatus` (`lstat`) にした
- 置く瞬間の処理 (281) は変えない。転送中に現れた名前は今までどおりそこで飛ばす
- `--resume --replace` と一緒のときは今までどおり resume が先 (225)。壊れたリンクがあると、ファイルは受け取った後に置くところで失敗し、リンクは残る
  (`FileManager.moveItem` は壊れたリンクがある名前へ動かせない。2026-12-27 に macOS と Linux で実測)
- `--resume --skip-existing` のディレクトリも resume が先なので、壊れたリンクがあると今までどおり `createDirectory` で失敗する

## 関連ファイル

`Sources/SMBee/SMBDirectoryTransfer.swift`・`Sources/SMBee/SMBLocalDownloadInstallation.swift`・`Sources/smbcli/BatchCommands.swift`・`docs/api-stability.md`・`bin/e2e/smbcli-smoke.sh`

## 反証レビュー (opus、2026-12-27)

ファイルを失う経路は見つからなかった。指摘 5 件のうち 3 件を文書に反映した。

- 反映: `--resume --replace` で「置き換わる」と書いていたのは誤り (上の実測) / ディレクトリの skip は `--resume` なしのときだけ / `--include` に合わない名前でも、壊れたリンクなら `skip` の行が出る (普通の既存のファイルと同じ)
- 受け入れた: ディレクトリの名前が壊れたリンク (外したボリュームを指すなど) だと、失敗でなく終了コード 0 で終わり、中身は受け取らない。既存のディレクトリを飛ばすときと同じ扱いで、`skip` の行と集計に出る
- テストを足さなかった: `--resume` と壊れたリンクの組み合わせ。この変更が触らない経路で、前からの動作
- 前の判定 (`fileExists` か `destinationOfSymbolicLink`) との差: 末尾に `/` を付けた壊れたリンクでも答えは同じ (macOS と Linux で実測)

## 残っていること

- `--resume` は手元の大きさをリンク自身で測る (`smbLocalFileSize`) ので、リンク先の文字列のバイト数がリモートの大きさと同じだと、受け取らずに `skip` になる。前からの動作 (コードを読んだだけで、動かしていない)
- 置く直前の確認 (`SMBLocalDownloadInstallation.swift`) が `smbLocalNameIsTaken` と同じ式を直接書いている。寄せるかはユーザーに確認中

## 確かめたこと (2026-12-27)

- [x] unit 1663 本 (Linux、66 本 skip、失敗 0)・`make lint`・macOS の `swift build`
- [x] E2E (smb302-encrypted-required)。`smbcli-smoke.sh` で、`get -r --skip-existing` と `--dry-run` のどちらも `skip` を出し、リンクが残る
- [x] 実装を 4 か所わざと壊すと (判定を `fileExists` に戻す・ディレクトリだけ戻す・共通の関数を `fileExists` にする・フラグを見ない)、どれもテストが落ちた
- [x] CI: `bfadfdc9` で Test (run 52064848724、macOS の job を含む)・E2E・Performance・Issues の全 job が通った
