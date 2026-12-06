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

## 対応方針

**決定 (2026-12-06)**: ユーザー許可 (2026-12-06) により、opus の反証レビューの上で推奨を採った。

- flag は `--atomic-replace` (ライブラリの引数 `atomicReplace` と同じ語)。`--atomic` は、ライブラリの `downloadDirectory(atomic:)` (local の dir を丸ごと入れ替える) と意味が違い、将来 `get -r` に足す名前と重なるので採らない
- 対象は `put` (単一ファイル。`--progress` の有無の 2 つの枝)・`cp` (単一ファイル)・`mput`
- `cp` を 1 つの経路 (one-shot の `SMBee.copy`) のままにするため、one-shot の `SMBClient.copy` / `SMBee.copy` (credential / credentialProvider) に `atomicReplace: Bool = false` を足す。
  192 のユーザー決定は「192 で足す入口」を決めたもので、cp の flag はこの issue に回されていた
- 置き換えてよいかは flag 無しと同じ (`cp` は `--replace` が要る。`put --no-replace` / `mput --no-overwrite` は ReplaceIfExists = 0 の rename)。flag は置き換えを有効にしない
- `-r` (`uploadDirectory` / `copyDirectory` は引数を持たない) と単一ファイルの `--resume` との組は `validate()` で断る。断る message で `-r --resume` を勧めない (size の同じファイルを飛ばすので、中身だけ変わったファイルが更新されない)
- 以下は元の問い (決定の前の記録)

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

- [x] 方針 (flag の名前・`cp` の範囲) を決める (「対応方針」の決定)
- [x] 「feat(smbcli): put / cp / mput に --atomic-replace を足し、one-shot の copy に atomicReplace を通す (issue 251)」
  - `AtomicReplaceOptions` (`Sources/smbcli/SMBCLI.swift`) を `Put`・`Copy`・`MPut` が持つ。`validateCombination(recursive:resume:)` が `-r` と単一ファイルの `--resume` との組を断る
  - one-shot の `SMBClient.copy` 2 つと `SMBee.copy` 2 つに `atomicReplace: Bool = false`。DocC の "Existing destinations"・`docs/api-stability.md`・`docs/smbcli-exit-codes.md` を直した
  - `put --resume` の help を書き直した (`-r` では各ファイルが一時ファイルを経て置き換わる・`--resume` 無しの中断は作った宛先を消す)
  - テスト: `Tests/SMBeeTests/SMBCLIAtomicReplaceTests.swift` (scripted transport で put・put `--progress`・mput・cp を flag 有り / 無しで流し、CREATE の名前と SET_INFO の FileRenameInformation を見る。one-shot の copy の credentialProvider の overload 2 つ。validate の拒否 3 つ)
  - E2E: `bin/e2e/smbcli-smoke.sh` に `put --atomic-replace`・`cp --replace --atomic-replace`・`mput --atomic-replace` で既存の宛先を置き換えて `cmp` し、`ls --json` に `.smbee-` が残らないことを見る段を足した
  - 変異 (Linux の container、`mutate-verify`。全部想定したテストで赤): put の 2 つの枝が flag を落とす・cp が落とす・mput が落とす・one-shot の copy が false を渡す・credentialProvider の overload 2 つが転送しない・validate の 2 つの guard を外す
- [x] 「fix(smbcli): --atomic-replace が置き換えの選択を変えないことをテストで固定し、help と smoke を直す (issue 251)」
  - `put --no-replace`・`cp` (`--replace` 無し)・`mput --no-overwrite` で、rename の ReplaceIfExists が 0 のままであることを固定した
  - 変異 (全部赤): put・cp・mput で `overwrite || atomic.atomicReplace` を渡す
- 検証: Linux container で `swift test --skip SMBeeE2ETests` 1134 本 失敗 0 (skip 30)、strict SwiftLint 違反 0、macOS の `swift build` rc=0、
  Linux の smbcli を container Samba (smb302-encrypted-required) に向けた `bin/e2e/smbcli-smoke.sh` rc=0
- 方針の反証レビュー (opus 1 体): P1 1 件・P2 数件・P3 1 件を採った
  - P1: `cp` は `--replace` 無しだと rename で衝突して失敗する。help に書き、smoke は `--replace` を付ける
  - P2: flag の名前と `--no-replace` の関係を help に書く・断る message で `-r --resume` を勧めない・`--progress` の枝のテスト・mput の最初の CREATE が一時の名前であることを SET_INFO を基に見る
  - P3: one-shot の copy への引数の追加は 192 のユーザー決定の範囲の外 (192 は cp を 251 へ回した)。ユーザー許可 (2026-12-06) で推奨を採った
- 実装の反証レビュー (opus 1 体、db824e3): P1 無し。P2-1 (置き換えの選択が flag で変わらないことが無検査、mput の `--no-overwrite` の scripted 経路、smoke の OR の grep、help の不足) を 2 つ目の commit で直した
  - 採らなかった: smoke では rename の経路が通ったことを証明できない (配線は unit が、Samba での rename は 192 のライブラリの E2E が見る)・
    share の root の一覧で残骸を探す (他の作業の残りを拾う)・`MPut` の `XCTAssertNoThrow` は parse が通ることだけを見る (それで足りる)・
    環境変数で skip する形 (既存のテストと同じ)
  - 確かめていない: debug ログに SET_INFO が出るか
- 2026-12-06: 192 は done (ライブラリの `atomicReplace` が入り、CI は c4fda76 で緑)。この issue は継続
