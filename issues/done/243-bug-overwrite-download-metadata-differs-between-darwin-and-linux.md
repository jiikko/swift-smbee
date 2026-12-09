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
- Linux で Foundation の `replaceItemAt` を使っていない理由は `smbReplaceItem` の doc コメントにある (swift-corelibs-foundation の実装が、throw するか・置き換えずに戻るかで安定しない)。[done/034](034-linux-overwrite-replacement-can-delete-good-destination-first.md) は退避してから置く順序を決めた issue。

## 対応方針

先に、上書きで何を残すかを関数の契約として決め、`docs/api-stability.md` か DocC に書く (ユーザー判断)。

| 案 | 何が起きるか | 失うもの |
|---|---|---|
| a. Linux の枝で、置き換える前に元のファイルの mode を一時ファイルへ写す | Linux が Darwin に近づく。Darwin の今の動作は変わらない。宛先が無いときの 0o666 & ~umask はそのまま (上のコメントの判断は変えない) | 所有者は root でないと写せない (失敗のときに warn して続けるか、download を失敗にするかを決める)。xattr・ACL を範囲に入れるなら実装が増える |
| b. Darwin も新しいファイルの metadata にする (`.usingNewMetadataOnly`) | 2 つの OS が揃う | macOS で、絞っていた permission が上書きで緩む向きに変わる |
| c. 今のまま、差を文書に書く | 変更なし | Linux で permission が変わることに利用者が気づきにくい |

クロスレビューは a を推した (b は macOS の動作を安全でない向きに変える)。

テスト: `smbReplaceItem` の `#else` の枝は macOS では compile されず、差し替えの口も無い。置き換えの方針 (何を写すか) を OS に依らない関数に切り出して両方の OS で unit にするか、Linux の CI の unit で実際に通ることを確かめる。[149](149-bug-linux-replace-item-backup-name-is-fixed-literal.md) が同じ関数の同じ枝を直すので、同じ変更で扱う。

## 関連ファイル

- `Sources/SMBee/SMBLocalTransferHelpers.swift` (`smbReplaceItem`・`makeSMBDownloadTemporaryFile`)
- [149](149-bug-linux-replace-item-backup-name-is-fixed-literal.md)、[done/034](034-linux-overwrite-replacement-can-delete-good-destination-first.md)

## 決定 (2026-12-09)

案 a を採った。ユーザー許可 (2026-12-06。推奨案を opus の敵対レビューに通した上で選んでよい) によりレビューの上で推奨を採ったもので、ユーザーが個別に選んだものではない。

- Linux の枝 (`smbReplaceItemByMoving`) は、宛先と新しいものが regular file どうし・directory どうしのとき、宛先の rwx の bits (`st_mode & 0o777`) を新しいものに写す。
- setuid / setgid / sticky・所有者・xattr・ACL は写さない (ネットワークから取った内容に setuid を付けない。所有者は root でないと写せない)。種類が違う・宛先が symlink のときは、新しいものの mode のまま。
- lstat・chmod が失敗したら `local_permissions_failed` を warn して、download は成功にする。
- chmod は move で置いた後に当てる。
- Darwin の枝は変えない。契約 (DocC `SMBee` "Existing destinations") には Darwin の動作を書かず、「`replaceItemAt` の扱いはこの契約に含まない」とした。

### 反証レビュー (opus、2026-12-09) の結果

方針の段階で 5 件。採用 3 件・記録 2 件。

- 採用 P1: 宛先を退ける前に staging の directory へ mode を写すと、0500 のような書き込めない mode では、失敗の経路で `downloadDirectory` の catch が staged tree を消せない。→ chmod を move の後に移した (テスト `testAFailedDirectoryReplacementLeavesTheStagingDirectoryWritable`)。
- 採用 P2: Darwin は種類が違っても mode を写し、setuid も残す (下の実測)。そのため「Darwin と揃う」とは書けない。→ 契約に Darwin の動作を書かなかった。
- 採用 P2: reason を足すときは `docs/api-stability.md` の一覧も直す (`SMBWarningTests` が一致を検査する)。item には生成した名前を持つ source を渡す。
- 記録 P3: lstat から move までの間に宛先が別の項目に替わると、その項目の mode を写す。同じ dir に書ける相手は、今でも宛先そのものを替えられるので、新しい危険ではない。
- 記録 P3: move の後のパスでの chmod は symlink を辿る。理由は上と同じで、受け入れた。

実装の差分の敵対レビュー (opus、2026-12-09) では P1 は出なかった。P2 が 1 件、P3 が 4 件で、採用 2 件・記録 3 件。

- 採用 P2: lstat が失敗しても download を続ける経路にテストが無かった。catch を throw に変えても緑のまま通った。→ 差し込み口 `permissionsToKeep` を足し、テスト `testAReplacementThatCannotReadThePermissionsKeepsTheDownloadAndWarns` を書いた。catch を throw に変える変異で red になった。
- 採用 P3: install 経由のテストは Darwin でも走るので、契約の外にある `replaceItemAt` の結果も固定している。→ テストのコメントに「Darwin は実測で、契約ではない」と書いた。
- 記録 P3: 宛先の dir が 0500 なら、置き換えた dir も 0500 になる。root でない利用者では、atomic の置き換えのたびに古い dir (backup) の中身を消せず、`local_cleanup_failed` が出る (以前は最初の 1 回だけ)。backup が消せないのは、元の dir が書き込めない時点で今も起きている。宛先の mode を残すという契約どおりの結果なので受け入れた。
- 記録 P3: 0400 のファイルを置き換えると、以後の `resume` は書き込みを開けず EACCES で落ちる。Darwin と同じ結果で、利用者が絞った mode を残した結果なので受け入れた。
- 記録: S_IFMT と mode_t の型が Linux で合うかは、container の build とテストが通ったことで確かめた。

## 進捗

- [x] Linux と Darwin の結果を実測する (mode・所有者)
  - Darwin (macOS 27・`replaceItemAt`、2026-12-09): 0600 + xattr のファイルを 0644 で置き換えると mode 600・xattr が残る。setuid 4750 は 4750 のまま。dir 0700 を dir 0755 で置き換えると 0700。file 0600 を dir 0755 で置き換えると 0700。所有者は root でないと試せないので未実測。
  - Linux (container `swift:6.2.4`、今の枝と同じ手順、umask 022): 0600 の宛先が 0644 になる。
- [x] 契約を決める (上の「決定」)
- [x] 直す: `smbReplaceItemByMoving` で mode を写す。warning `local_permissions_failed` と、DocC・api-stability の記述を足した
  - テスト 6 本 (`SMBDownloadTests`)。install 経由で 0600 が残ることは Darwin と Linux の両方で走る。setuid を落とすこと、種類が違えば写さないこと、失敗のとき staging が 0755 のままであること、chmod や lstat の失敗が warn になって download は残ることを見る。
  - 変異で red を確かめた (Linux container): chmod の呼び出しを外す (3 本落ちる)、chmod を退ける前に当てる (staging のテストが落ちる)、`0o7777` を写す (setuid のテストが落ちる)、種類の判定を外す (種類のテストが落ちる)、lstat の失敗の catch を throw にする (読めないときのテストが落ちる)。
  - container で `swift test --skip SMBeeE2ETests`: 1152 本、失敗 0 (直した後で回した)。macOS で製品の target を `swift build`: 成功。
  - E2E smoke は回していない。変えたのは手元のファイルの置き換えで、SMB の wire は変えていない。
  - push の後の CI (9ac7f59、run 48213106407) で、SwiftLint (strict) が足したテスト 2 本の `multiple_closures_with_trailing_closure` で落ちた (E2E・Performance・Issues は success)。手元の container の lint は build plugin で strict でなかった。`moveItem:` をラベルつきで渡して直し、CI と同じ `swiftlint lint --strict` を container で回して 0 件を確かめた。
  - `bin/ci/verify-agent-push 3cac783…` rc=0 (2026-12-09): Test・E2E・Performance・Issues がすべて success。Performance の run は https://github.com/jiikko/swift-smbee/actions/runs/48216900455
- 149 で継続 (2026-12-07): 149 は backup の名前だけを直し (`smbReplacementBackupURL(for:)`)、置き換えで写す mode・所有者は変えていない。「149 と一緒に直す」は、149 が先に閉じたので、この issue だけで直す
