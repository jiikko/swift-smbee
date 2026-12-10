# 225 (bug): get / put の --resume が --no-overwrite の指定を無視して書き込む (-r では上書き、1 ファイルでは追記)

起票日: 2026-12-05

## 概要

再帰の転送 (`smbcli get -r`・`put -r`、ライブラリの `downloadDirectory`・`uploadDirectory`) で `resume` を指定すると、転送先にあるサイズの違うファイルを、`overwrite` が false でも上書きする。
CLI では `--no-overwrite` (help は「Fail if the destination exists」) と `--resume` (help は「Resume partial downloads when possible」) を一緒に付けられ、断られない。利用者が「既にあるものは守る」と指定したファイルが書き換わる。

ux 監査 (2026-12-05。forge Minimum+) の発見。ライブラリの DocC にはこの挙動が書いてある (下)。問題は、CLI の help がそれを言わず、組み合わせを断らないこと。

## 詳細

### 該当箇所

- `Sources/SMBee/SMBClientAPI.swift` の再帰の download と upload の、ファイル 1 つを転送する呼び出し: `overwrite: resume ? true : overwrite` (2 か所。`grep -n 'resume ? true' -r Sources`)。その前で、`resume` かつサイズが一致するファイルは飛ばす
- 同じファイルの `downloadDirectory`・`uploadDirectory` の DocC: 「サイズが一致するファイルを飛ばす。`resume` と `skipExisting` の両方が true なら `resume` が先。サイズで飛ばすだけで、byte 単位の続きではない」。download・upload のどちらも「無いファイルとサイズの違うファイルは、overwrite を有効にして転送する」とも書く (`SMBClientAPI.swift` と `SMBee.swift` の facade の両方)
- `Sources/smbcli/SMBCLI.swift` の `Get`・`Put`: `--no-overwrite`・`--skip-existing`・`--resume` を別々の flag として持ち、`overwrite: !noOverwrite`・`resume: resume` をそのまま渡す。組み合わせの検査は無い
- `--resume` の help は、1 ファイルの転送 (byte 単位で続きから) と再帰の転送 (サイズで飛ばす) で同じ文
- [done/093](093-cli-json-recursive-output.md) は、`--resume` と `--skip-existing`・`--no-overwrite` の組み合わせの検査を「対象外のまま (必要なら別 issue)」と書いている。open の issue には引き継がれていなかった

### 発火条件

`smbcli get -r smb://…/dir ./dir --no-overwrite --resume` を、`./dir` の中にサイズの違う同名のファイルがある状態で打つ。そのファイルは remote の内容で上書きされる (`--resume` が無ければ、既にあることを理由に失敗する)。`put -r` も向きが逆なだけで同じ。
`--skip-existing --resume` では、サイズの違うファイルは飛ばされずに上書きされる (DocC のとおり)。

1 ファイルの `get`・`put` の `--resume` は別の経路 (転送済みの先頭を照合して続きから書く) だが、そこでも `--no-overwrite` は無視される: `downloadCore` の `guard overwrite || resume || !fileManager.fileExists(…)` があるので、`--no-overwrite --resume` では既にあるファイルに続きを書く。照合するのは先頭の 64KiB だけ (反証レビューが読んだ)。

## 対応方針

1. CLI の `validate()` で、`--resume` と `--no-overwrite` の組み合わせを断る (`-r` に限らない。1 ファイルの経路も同じ)。`Get`・`Put` に `validate()` は今は無い (文に、理由と代わりの指定を書く)。`--resume` と `--skip-existing` は DocC が順を決めているので、断るか help に書くかを選ぶ
2. `-r` の `--resume` の help を、実際の挙動に合わせる (サイズが一致するファイルを飛ばし、違えば上書きする。byte 単位の続きではない)
3. ライブラリでも `resume && !overwrite` を断るかは、公開 API の挙動の変更なのでユーザー判断。CLI だけで断ると、ライブラリを直接使う利用者には同じ罠が残る。DocC には今の挙動が既に書いてあるので、断らないなら CLI の help だけを直す
4. テスト: flag の組み合わせの表 (resume × overwrite × skipExisting × 既にあるファイルのサイズ) を置く。`resume ? true :` を外す変異で赤になることを見る
5. 1・2 は `Sources/smbcli` だけ。3 でライブラリを変えるなら、転送の挙動の変更なので smoke を回す

重さ: 監査の中で medium と high に割れた (明示した指定に反してファイルを失う)。ここでは medium として扱う。

## 関連

- [226-ux-overwrite-default-and-flag-names-differ-by-entry.md](226-ux-overwrite-default-and-flag-names-differ-by-entry.md): 上書きの省略時の向きと名前
- [163-chore-entry-parity-audit-low-findings-and-rejections.md](163-chore-entry-parity-audit-low-findings-and-rejections.md): `--no-overwrite` の意味が `get`・`put` と `mget`・`mput` で違う件 (163 は 2026-12-10 に done。この件は 129 へ移した)
- [done/093-cli-json-recursive-output.md](093-cli-json-recursive-output.md)

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

P1 は無し。P2 2 件を反映した: download の側の DocC にも同じ文がある (upload の側にしか無い、は誤り)。1 ファイルの経路でも `--resume` が `--no-overwrite` を無視する (題と方針 1 を広げた)。
崩せなかった主張: `resume ? true : overwrite` は 2 か所、`--resume` が無ければ既にあることを理由に失敗する、CLI に組み合わせの検査が無い、done/093 の引用。

## 進捗

- [x] CLI の検査と help (2026-12-09): `get`・`put` の `validate()` が、`--resume` と、置き換えを断る指定 (`--no-overwrite`・`--no-replace`) の組を断る (`validateResumeKeepsReplacement`。`-r` の有無を問わない。exit 2)。`--resume --skip-existing` は断らない (DocC と 226 の help のとおり `--resume` が先に効く。サイズの違うファイルを置き換えることは `--resume` の help に書いた)。`get` の `--resume` の help を、1 ファイルは続きから・`-r` はサイズで飛ばして違えば取り直す、に書き直した。`put` の help の「--no-replace の指定に関わらず置き換える」と `--replace` の help の「--resume が先に効く」を、断る形に合わせて直した
  - テスト: `SMBCLIHelperTests.testGetAndPutRefuseResumeWithADestinationTheUserAskedToKeep` (get・put × 断る 4 組・通す 5 組)。get の `validate()` から呼び出しを外す変異で get の 4 行が赤、戻すと緑 (Linux container)
- [x] ライブラリで断るかの決定 (2026-12-11): 案 2 を採った。ユーザーの指示は「fable に相談した上でおすすめで」で、fable (read-only) が案 2 を推した (下の「決定と実装」)

### ライブラリの判断の反証 (2026-12-11、opus の read-only サブエージェント 1 体)

出した推奨: `overwrite` と `resume` を取るライブラリの全部の入口 (29 関数。行き着く先は `downloadCore`・`downloadDirectoryRecursive`・`uploadDirectoryRecursive`・`SMBClientSession.upload` の 4 つ) で、
`resume && !overwrite` を `SMBCodecError.invalidValue` で断る。どの入口も省略時は `overwrite: true`・`resume: false` なので、壊れるのは組を明示した呼び出しだけ (Sources には無く、テストに 8 か所)。

崩れた点:
- 1 ファイルの upload (`SMBClientSession.upload`) では、この組は安全で意味がある。resume は remote の先頭を全部照合してから続きを書き、無いファイルは FILE_CREATE (上書きしない) で作るので、
  「自分の書きかけだけを続け、ほかのものは壊さない」の意味になる。E2E とテストはこの組を普通の形として使っている (`SMBeeE2ETests` の resume の upload・`SMBClientSessionTests.testClientSessionStreamingUploadResumeWritesFromRemoteSize`・`SMBReadPipelineTests`)。断ると今より悪い
- 1 ファイルの download (`downloadCore`) も切り詰めはしない。先頭 64KiB が一致したら続きを足すだけで、残る危険は「先頭 64KiB が同じ無関係のファイルに remote の後ろが付く」(元の byte は消えない)。
  これは `overwrite: true` でも起きるので、断っても防げない
- 中身を壊す罠は再帰の 2 つだけ: サイズが違うと切り詰めて上書きする (`downloadDirectoryRecursive` の `overwrite: resume ? true : overwrite`、upload は同じ式と `atomicReplace: resume`)
- 推奨の書き方の誤り (P1 相当): 断った後に `resume ? true : overwrite` を「`true` にできる」と書いたが、正しくは `overwrite` と等しくなる。`true` にすると `overwrite: false, resume: false` の再帰の転送が上書きする
- 公開の `downloadDirectory` で断ると、`atomic: true, resume: true, overwrite: false` (今は `resume` を無視して `overwrite: false` で入れる) が新たに失敗する。断るなら atomic の正規化の後
- dryRun はこの組で今は計画を出す。断ると失敗に変わり、Breaking changes の行が要る

崩せなかったもの: Sources に組を渡す呼び出しは無い (smbcli は `get`・`put` の `validate()` が既に断る。mget・mput・sync・cp は resume を渡さない)、入口の漏れは無い (29 関数とも上の 4 つに行き着く)。

ユーザーに伺う選択肢 (どれも CLI の今の断りは残す):
1. 再帰の 2 つだけで断る (atomic の正規化の後)。1 ファイルの入口は今のまま
2. 再帰の 2 つで `overwrite` を守る (`resume ? true :` を外す)。サイズの違うファイルは `overwrite: false` なら失敗、`skipExisting` なら飛ばす。新しい error は足さない
3. 断らない。今の挙動を組み合わせの表のテストで固定し、DocC はそのまま
- [x] 組み合わせのテスト (2026-12-11): 1 本の表ではなく、組ごとのテストにした (下の「決定と実装」)
- 2026-12-06: 226 は done (CLI の `get`・`put`・`cp`・`mv` に `--replace` / `--no-replace`、ライブラリの rename は `overwrite:`)。`--resume` が `--no-replace` より先に効く組み合わせの扱いはこの issue で継続

### 決定と実装 (2026-12-11)

fable に 3 案を読ませた答え: 案 2。理由は、`resume: true, overwrite: false` に「同じサイズは飛ばし、無いものは送り、違うものは守る」という他に無い意味が付くこと、
1 ファイルの upload の扱い (この組は安全で意味がある) と揃うこと、新しい error も atomic の正規化との順序も要らず dryRun が計画を出し続けること、
壊れる向きが安全側 (上書きの代わりに失敗) であること。案 3 は罠を残す。fable が挙げた落とし穴 (upload が全部書いてから rename で失敗する・
`skipExisting` が `!resume` で門をかけられていて、式を外すだけでは飛ばさない・既存のテストが古い挙動を確かめている) は全部実装で潰した。

実装 (`SMBClientAPI.swift`):
- `downloadDirectoryRecursive`: `overwrite: resume ? true : overwrite` を `overwrite` に。`skipExisting` の判定を `skipExisting && (!resume || (!overwrite && !entry.isDirectory)) && 在る` に (resume では既にある directory には入る)
- `uploadDirectoryRecursive`: 同じ式を `overwrite` に。サイズの照合を 3 値 (`RemoteResumeTarget`: 無い・同じ・違う) にし、違って `overwrite: false` なら転送の前に `SMBError.nameCollision` (operation `resume upload size check`) を投げる。
  `skipExisting` なら catch が飛ばす。dryRun で `skipExisting` が無いときは、resume の無いときと同じく upload を計画する。catch の条件は `skipExisting && !(resume && overwrite)`
- `overwrite: true` (省略時) の挙動は変えていない。DocC (再帰の 6 つと facade の 4 つ)・facade の「Existing destinations」の段落・CLI の `validateResumeKeepsReplacement` のコメント・`docs/api-stability.md` の Breaking changes を直した

テスト (`SMBDirectoryTransferTests`。古い挙動を確かめていた upload の resume のテストは `overwrite: true` に書き換えた):
- download: `overwrite: false` でサイズの違うファイルを残し失敗に数え、無いファイルは落とす / `skipExisting` で飛ばす / `overwrite: true` と `skipExisting` では置き換える / 既にある directory に入る
- upload: `overwrite: false` でサイズの違うファイルを照合だけで断り、無いファイルは `ReplaceIfExists` 0 の rename で上げる / `skipExisting` で飛ばす / dryRun は upload を計画する
- E2E `SMBeeE2ETests.testAuthenticatedWriteOperations`: 実サーバで、サイズの違う remote のファイルが残り、error が nameCollision で、一時ファイルが残らないこと
- 変異 (どれも Linux container で狙ったテストが赤、戻して緑): download の `resume ? true :` を戻す / upload の式を戻して照合の断りを外す / 照合の断りだけ外す / download の `skipExisting` の判定を `!resume && skipExisting` に戻す /
  upload の catch を `skipExisting && !resume` に戻す / 判定から `!overwrite` を外す / `!entry.isDirectory` を外す / dryRun の条件を外す。upload の式と断りを戻す変異は E2E (smb302) でも赤
- 検証: Linux の全体 1272 本 0 failures、E2E smb302-encrypted-required と smb311-signing-required が通る、`make lint` 0 件、macOS の `swift build` rc=0

反証レビュー (opus の read-only サブエージェント、2 周):
- 1 周目 (P1 無し): P2 facade の段落が `resume + skipExisting + overwrite: true` で偽、優先の文が消えた → 直した / P2 `overwrite: true` の不変と directory に入ることを固めるテストが無い → 足した /
  P3 dryRun の向きの不一致 → upload を download に揃えた / P3 合成した error がサーバの CREATE の応答に見える → operation を変えた / P3 何も検査しない WRITE の assert・弱い E2E・無いファイルの upload が無い → 直した
- 2 周目 (P1・P2 無し): P3 の残りの飾りの assert・facade の「`skipExisting` は既にあるものを飛ばす」が resume の directory に当たらない・upload の「データを送る前」が照合の後に現れたファイルには当たらない・長い行 → 直した
- 記録だけにしたもの (2 周目の P3):
  - remote が directory で local がファイルのとき、`overwrite: false` の失敗の operation が「resume upload size check」と出て、型の食い違いとは書かない。挙動は正しく (`skipExisting` なら download と同じく飛ばす)、診断の文だけの問題
  - download で `resume + skipExisting + overwrite: false` のとき、include で外れるファイルが既にあると `.skip` を報告する。resume の無い `skipExisting` と同じ順序 (判定が include の前) で、新しい食い違いではない
  - download の dryRun は、`overwrite: false` で既にあるファイルを (resume の有無に関わらず) `.download` と計画し、本番では失敗する。前からの挙動で、この issue では変えない

