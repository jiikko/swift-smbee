# 243 (bug): 上書き download の後のファイルの metadata の扱いが Darwin と Linux で違う

起票日: 2026-12-05

## 概要

download で既存のファイルを上書きするとき、一時ファイルを書いてから `smbReplaceItem` で置き換える。この関数は OS で実装が分かれていて、Darwin は `FileManager.replaceItemAt`、それ以外は元のファイルを退避してから一時ファイルを `moveItem` で置く。
Linux の枝では、置き換えた後のファイルは一時ファイルそのものなので、元のファイルの permission・所有者は引き継がれない。Darwin の `replaceItemAt` は元の項目の metadata を残す動作とされている (下の「未確認の点」)。同じ API の結果が OS で変わる。

general の監査 (2026-12-05。forge Minimum+) の発見。1 体の発見で、クロスレビューが実装を確かめた。

## 詳細

### 実装 (master の 2a677cb。`Sources/SMBee/SMBLocalTransferHelpers.swift` の `smbReplaceItem`)

- `#if canImport(Darwin)`: `_ = try fileManager.replaceItemAt(destination, withItemAt: source)` (options なし)。
- `#else`: `destination` を backup の名前へ `moveItem` → `source` を `destination` へ `moveItem` → backup を消す。mode・所有者を写す処理は無い。

一時ファイルは `open(…, O_WRONLY | O_CREAT | O_EXCL, 0o666)` で作る。この値は意図して選んだもので、直上のコメントが「0o666 & ~umask で、以前の `FileManager.createFile` の経路と同じ mode (ふつう 0644) にする。0o600 に固定したら group / other から download が読めなくなった」と書いている。

範囲:

- `smbReplaceItem` の呼び出しは 3 か所 (`SMBClientSession.swift` に 1、`SMBClientAPI.swift` に 2)。`SMBClientAPI.swift` の 1 つは staging の directory での置き換えで、file だけの関数ではない。
- resume は元のファイルへ追記するので mode は残る。上書きでない download は `moveItem` で、置き換える相手が無い。
- `Sources/` に `setAttributes`・`chmod`・`utimes` の呼び出しは無い (反証レビューが数えた)。metadata を写す経路はどこにも無い。
- README は「data fork only」で、extended attribute は保存しないと書いている。これはサーバの側のファイルの属性の話で、手元の宛先の permission を残すかどうかは決めていない。

### 発火条件

Linux で、permission を絞ったファイル (例: 0600) や所有者が自分でないファイルを、上書きの download の宛先にしたとき。置き換えの後のファイルは、一時ファイルを作ったときの mode (process の umask による) と実行ユーザーの所有になる。監査は「0600 が 0644 になる」と書いたが、実行はしていない。

### 未確認の点

- Linux の枝の結果 (mode がどう変わるか) を実行で確かめていない。
- Darwin の `replaceItemAt` が permission・所有者・xattr のどれを残すかを実測していない (文書による理解)。
- Linux で Foundation の `replaceItemAt` を使っていない理由は `smbReplaceItem` の doc コメントにある (swift-corelibs-foundation の実装が、throw するか・置き換えずに戻るかで安定しない)。[done/034](done/034-linux-overwrite-replacement-can-delete-good-destination-first.md) は退避してから置く順序を決めた issue。

## 対応方針

先に、上書きで何を残すかを関数の契約として決め、`docs/api-stability.md` か DocC に書く (ユーザー判断)。

| 案 | 何が起きるか | 失うもの |
|---|---|---|
| a. Linux の枝で、置き換える前に元のファイルの mode を一時ファイルへ写す | Linux が Darwin に近づく。Darwin の今の動作は変わらない。宛先が無いときの 0o666 & ~umask はそのまま (上のコメントの判断は変えない) | 所有者は root でないと写せない (失敗のときに warn して続けるか、download を失敗にするかを決める)。xattr・ACL を範囲に入れるなら実装が増える |
| b. Darwin も新しいファイルの metadata にする (`.usingNewMetadataOnly`) | 2 つの OS が揃う | macOS で、絞っていた permission が上書きで緩む向きに変わる |
| c. 今のまま、差を文書に書く | 変更なし | Linux で permission が変わることに利用者が気づきにくい |

クロスレビューは a を推した (b は macOS の動作を安全でない向きに変える)。

テスト: `smbReplaceItem` の `#else` の枝は macOS では compile されず、差し替えの口も無い。置き換えの方針 (何を写すか) を OS に依らない関数に切り出して両方の OS で unit にするか、Linux の CI の unit で実際に通ることを確かめる。[149](done/149-bug-linux-replace-item-backup-name-is-fixed-literal.md) が同じ関数の同じ枝を直すので、同じ変更で扱う。

## 関連ファイル

- `Sources/SMBee/SMBLocalTransferHelpers.swift` (`smbReplaceItem`・`makeSMBDownloadTemporaryFile`)
- [149](done/149-bug-linux-replace-item-backup-name-is-fixed-literal.md)、[done/034](done/034-linux-overwrite-replacement-can-delete-good-destination-first.md)

## 進捗

- [ ] Linux と Darwin の結果を実測する (mode・所有者)
- [ ] 契約を決める (ユーザー判断)
- [ ] 149 と一緒に直す
- 149 で継続 (2026-12-07): 149 は backup の名前だけを直し (`smbReplacementBackupURL(for:)`)、置き換えで写す mode・所有者は変えていない。「149 と一緒に直す」は、149 が先に閉じたので、この issue だけで直す
