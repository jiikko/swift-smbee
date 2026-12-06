# 251 (feat): smbcli の put / cp から atomicReplace を選べるようにする

起票日: 2026-12-06

## 概要

192 でライブラリの upload と copy に `atomicReplace` を足した。これは、一時の名前へ書いてから rename で入れ替える option。
192 のユーザー決定 (2026-12-06) で smbcli の flag は別 issue に切り出したので、ここで smbcli の `put` / `cp` から選べるようにする。

## 詳細

- `put` (単一ファイル) は `SMBee.upload(fileURL:)` / `upload(localFile:)` を呼ぶ。この 2 つには 192 で `atomicReplace` が入っている
- `put -r --resume` は `SMBee.uploadDirectory` を通る。192 から、resume で上げる各ファイルは atomic になる (flag は要らない)。
  ただし挙動が変わる: 宛先の親 dir への作成と rename の権限が要り、宛先を他の client が開いていると rename で失敗しうる (192 の E2E では、Samba は削除の共有つきの open なら rename を通した)。接続が切れると `.smbee-<UUID>.tmp` が残りうる。
  `--resume` の help (今は `Resume partial uploads when possible`) にこれを書く
- `put` を `--resume` 無しで中断すると、192 から、新しく作った宛先は消える (後の `put --resume` は 0 byte から始まる)。`--resume` の help に書く
- `put --resume` (単一ファイル) は byte 単位で続きを書く。`atomicReplace` とは同時に指定できない
  (ライブラリは CREATE の前に `invalidValue` で断る)。flag どうしの排他は `validate()` で先に断る
- `cp` (単一ファイル) は one-shot の `SMBee.copy` を呼ぶ。one-shot の copy には `atomicReplace` が無い
  (192 で足したのは `SMBClientSession.copy` だけ)。`cp` に flag を足すなら、`SMBClient.copy` / `SMBee.copy` にも引数を通す
- `cp -r` (`copyDirectory`) は各ファイルを atomic にしない (192 で `copyFile` に `atomicReplace: false` を渡している)
- `mput` (`Sources/smbcli/BatchCommands.swift`) も `SMBClientSession.upload(path:fileURL:overwrite:onProgress:)` で上げる。この API は `atomicReplace` を持つので、`put` と揃えて flag を足せる

## 対応方針 (未決)

- flag の名前 (`--atomic` / `--atomic-replace`) と、`get` の既存の挙動との揃え方。`get` は local の一時ファイル (`.<名前>.smbee-<UUID>.tmp`) に書いてから入れ替える (173 より前からある。173 は Ctrl-C のときにその一時ファイルを片付けるようにした)。
  remote の一時の名前は、192 で宛先の名前を含めない形 (`.smbee-<UUID>.tmp`) にした (名前の長さの上限・`:` の ADS・`._` との重なりを避ける)
- `cp` で足すなら、one-shot の `SMBClient.copy` / `SMBee.copy` の overload 全部に `atomicReplace` を通す
- `mput` も含めるか
- 「失うもの」は 192 の DocC (`SMBee` の "Existing destinations") と同じ。help に 1 行で書く
  (ファイル ID・ACL・作成日時が引き継がれない、宛先の親 dir への作成と rename の権限が要る)

## 関連ファイル

- `Sources/smbcli/SMBCLI.swift`: `Put`・`Copy`・`ReplaceOptions`
- `Sources/smbcli/BatchCommands.swift`: `mput`
- `Sources/SMBee/SMBClientAPI.swift`: `SMBClient.copy`
- `Sources/SMBee/SMBee.swift`: `SMBee.copy`

## 進捗

- [ ] 方針 (flag の名前・`cp` の範囲) を決める
- 2026-12-06: 192 は done (ライブラリの `atomicReplace` が入り、CI は c4fda76 で緑)。この issue は継続
