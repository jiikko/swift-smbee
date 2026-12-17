# 280 (bug): 再帰 download の同名ファイルが宛先のローカルディレクトリを消す

起票日: 2026-12-17

## 症状と影響

`SMBClient.downloadDirectory` / `smbcli get -r` の通常の非 atomic 転送で、SMB 側の通常ファイルと同名のローカルディレクトリがあると、既定の `overwrite: true` でそのディレクトリをファイルに置き換える。宛先だけにある子ファイルも失われる。一括置換を明示した `atomic: true` とは異なり、非 atomic の契約は宛先だけにあるファイルを保持する。

## 根拠

- `master` の `9a59bc4844e6a176ce6a388a73a435d2aa18f904`。[`SMBClientAPI` の再帰ファイル処理](../../Sources/SMBee/SMBClientAPI.swift) は `overwrite` をそのままファイルの download に渡す。
- [ローカル確定処理](../../Sources/SMBee/SMBLocalTransferHelpers.swift) の `smbInstallDownloadedItem` (起票の時点の場所。#24 (issue 290) で `Sources/SMBee/SMBLocalDownloadInstallation.swift` に移った) は既存項目があるとき、`overwrite` だけを見て `smbReplaceItem` を呼ぶ。Darwin では `replaceItemAt`、Linux では退避からの入れ替えを使い、ファイルでディレクトリを置き換える場合を拒否していない。
- 以前の macOS の隔離テストでは、模擬共有が列挙する `a.txt` に対し、既存の `a.txt/local-only` が消えて転送が成功した。今回の再現も一時ディレクトリと模擬通信だけを使う。

## 対応

- ダウンロード済みファイルの確定直前に、宛先が実ディレクトリなら `SMBCodecError.invalidValue("local destination is a directory")` で拒否する。作った一時ファイルだけを既存の掃除手順で片付け、元のパスは触らない。
- 最終パスのシンボリックリンクそのものをディレクトリと扱わない。通常ファイル同士の上書き、`overwrite: false` のエラー、明示した atomic の一括置換は変えない。
- 同じ確定処理を使う単一 download にも拒否は適用される。宛先の判定から置換までを他プロセスに対してトランザクションにする修正ではない。同じパスへの競合操作は引き続き利用側で調整する。通常ファイルでの `skipExisting` の競合や一括確定前の取消は別件。
- [160](160-bug-download-overwrite-false-differs-between-one-shot-and-session.md) は `overwrite: false` の競合、[243](243-bug-overwrite-download-metadata-differs-between-darwin-and-linux.md) は置換後に引き継ぐ mode を扱う。今回も同じ種類の上書き時の metadata 経路を変えない。

## 完了条件と次の作業

1. 非 atomic の公開 API で、最初からある同名ディレクトリと、転送中かつ宛先の種類判定の前に `beforeDestinationInstall` で作成された同名ディレクトリの両方が、子の内容ごと残る。エラーを返し、一時ファイルやバックアップが残らない。
2. `atomic: true` の既存ディレクトリ全体の意図的な置き換えは引き続き成功する。既存の通常ファイル置換と `overwrite: false` のテストも通る。
3. 修正前後の差を回帰テストで確認した後、最終コミットで lint、unit、該当する Samba smoke を確認し、PR の検証結果を追記する。

## 記録

- 実装前の macOS（模擬 SMB）: 同名ディレクトリ 2 ケースとも既存の子ファイルが消え、保持の検査が失敗した。明示的な atomic 一括置換の対照は成功。
- 実装後の macOS: `SMBDirectoryTransferTests` と `SMBDownloadTests` は 59 件成功・1 件 skip・失敗 0。新規 3 件はすべて成功し、atomic 一括置換と従来の上書き不可・通常ファイルの mode 保持を確認した。

## 完了 (2026-12-18)

- push した最終の先頭 75abe5b (master) の `bin/ci/verify-agent-push` が rc=0: Test run 50167964725・E2E run 50167964679・Performance run 50167964715 が success、
  性能の regression gate は PASS (監査のセッションが回した。run の結論は gh で確かめた)。この commit はこの issue の変更を含む
