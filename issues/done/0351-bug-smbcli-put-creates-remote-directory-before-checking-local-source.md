# 0351 (bug): smbcli put が、送れないもののために、サーバを変えてから失敗する

起票日: 2026-12-28

issue に書くことと、今直すことの両方を、2026-12-28 にユーザーが承認した。

## 概要

`smbcli put` と `mput` には、送る元が無い・読めない・送れない種類だと、サーバを変えた後で知る打ち方がある。空のディレクトリが残り、打ち方によっては宛先の既存のファイルが空になる。何も送らずに成功と答える打ち方もある。
[0350](0350-bug-smbcli-get-saves-under-a-url-given-as-destination.md) の「見つけた別のこと」から起こした。起こした時点で分かっていたのは空のディレクトリの件だけで、残りは測っていて見つけた。どれも送る元の確かめ方の誤りなので、一緒に直す。macOS で `put /dev/null` が時々失敗する件と、名前付きパイプを渡すと待ち続ける件も、同じ所にあったので入れた。

守ること: **送る元が送れると分かるまで、サーバを変えない。**

```
$ smbcli put -r ~/Docments smb://nas/share/Documents      # 打ち間違い
直す前: rc=1。空の Documents がサーバに残る
直した後: rc=1。サーバには何も残らない

$ tar c dir | smbcli put /dev/stdin smb://nas/share/dir.tar   # dir.tar はもうある
直す前: rc=1。dir.tar が 0 byte になる
直した後: rc=1。dir.tar は元のまま
Error: local source is not a regular file: /dev/stdin
```

## 直す前の動き

本物の Samba (container。SMB 3.0.2・暗号化必須) に、macOS と Linux の smbcli (`888257a2` の debug ビルド) から、同じ 102 通りで送った (うち 10 通りは Linux にだけあるファイルを送るので、macOS では元が無いときの結果になる)。問題のあったものを挙げる。「既存」は宛先に前からある 13 byte のファイル。OS を書いていない行は macOS と Linux で同じ。

| 打ち方 | 結果 |
|---|---|
| `put -r` の元が無い (行き先の無いリンクも。`--continue-on-error`・`--resume`・`--json` を付けても、宛先が無いときに `--skip-existing` を付けても) | rc=1。空のディレクトリが残る |
| `put -r --skip-existing` の元が無いか読めない、または直下に `\` を含む名前がある。宛先のディレクトリはもうある | **rc=0 で `skip` と答える** |
| 元が無い `put -r --dry-run` | rc=1。`would mkdir` を出してから失敗する。サーバには残らない |
| `put -r` の元がファイルか、ディレクトリへのシンボリックリンク | macOS は rc=1、**Linux は rc=0**。どちらも空のディレクトリだけができる。Linux は `--dry-run` でも rc=0 |
| `mput -r` の元がディレクトリへのシンボリックリンク | macOS は rc=1、**Linux は rc=0** (当たるファイルが無い、という警告は出る) |
| `put -r` の途中に、読めないディレクトリか、名前に `\` を含むファイルがある | rc=1。その階層のディレクトリが空のまま残る。名前の順で前のファイルは送られている |
| `put --create-dirs` の元が無い・読めない・ディレクトリ・パイプ | rc=1。作った親のディレクトリが残る |
| `mput` が拾ったファイルが読めない (`-r` があっても無くても) | rc=1。作った親のディレクトリが残る |
| パイプか端末から `put /dev/stdin <既存>`。Linux の `put <(…) <既存>` (macOS では測っていない) | **rc=1。既存が 0 byte になる** |
| `put <ディレクトリ> <既存>` (`-r` の付け忘れ) | rc=1。**Linux では既存が 0 byte になる**。macOS では無事 |
| `put /dev/zero <既存>`・`put /dev/random <既存>`、Linux の `put /proc/self/status <既存>` | **rc=0。既存が 0 byte になる** |
| Linux で、`/proc/sys/kernel/random` を `put -r`・`mput`。Linux で、木の中に `/dev/zero` と同じデバイスがある `put -r` | **rc=0。空のファイルができる** |
| 名前付きパイプを `put`。`put -r` の木の中にあるときも | 書き手が現れるまで待つ (5 秒で止めた)。`--operation-timeout 1` を付けても同じ |
| macOS の `put /dev/null` | **60 回のうち 2 回、rc=1**。別のプロセスが `/dev/null` に書き続けている間は、60 回とも rc=1 |
| macOS で、`/dev` の下のものを `put`。`/dev` のデバイスの番号 (`st_dev`) が負のとき | **プロセスが落ちる**。`/dev/null` は CI のテストで起きた (下の「最初の push の CI」)。`/dev/zero`・端末などは、コードを読んだ結論。番号は起動のたびに変わる。上の行の macOS の結果は、番号が正の起動で測った |

`--atomic-replace` か `--resume` を付けると、元がディレクトリかパイプのどちらのときも、既存は無事だった。

原因は 3 つある。

- サーバを変えた後に手元を見ている。`put -r` はディレクトリを作ってから一覧を読む。`--create-dirs` と `mput` は親を作ってからファイルを開く
- 元の種類を見ていない。パイプと端末は、宛先を開いて空にした後、読む位置を動かす所で失敗する (`Illegal seek`)。名前付きパイプは、開く所で書き手を待つ。Linux はディレクトリも開けるので、宛先を空にした後、読む所で失敗する (`Is a directory`)。`/dev/zero` や `/proc` の下のファイルは大きさ (`st_size`) を 0 と答えるので、何も読まずに 0 byte を送って成功と答える
- 送っている間に元が変わったかを、更新時刻とデバイスの番号も比べて見ている。macOS の `/dev/null` の更新時刻は、どのプロセスが書いても変わる (Linux では変わらない)。macOS のデバイスの番号は符号つきで、`/dev` の番号は負のことがある。それを符号なしの整数に変える所でプロセスが落ちる

元がファイルかリンクの `put -r` に Linux だけ成功と答えるのは、`FileManager.contentsOfDirectory` が、ディレクトリでないものに空の一覧を返すため (macOS は失敗する)。

## 決めたこと

- `put -r` は、手元の 1 階層を読んでから、サーバにその階層を作る。ライブラリの `uploadDirectory` の中で直したので、`SMBee`・`SMBClient`・`SMBClientSession` も同じになる
- 通常のファイルと `/dev/null` だけを送る。それ以外と、「0 byte」と答えるのに中身があるファイルは、宛先を開く前に断る。`/dev/null` を残すのは、宛先を空のファイルにする打ち方として通っていて、0 byte という答えも正しいため。`/dev/null` の更新時刻は比べない
- 種類は、開く前と開いた後の 2 回見る。名前付きパイプは開くだけで待つので、先にパスの種類で断る。開くまでの間にパスの指すものが変わることもあるため、開いたものの種類でも断る
- デバイスの番号と inode は、どのファイルでも比べない。開いたままのファイルではどちらも変わらないので、比べても何も見つからない。[081](081-design-upload-snapshot-blind-to-mtime-preserving-writes.md) は「持つこと自体は無害」として残していたが、違った
- `put` (`-r` なし) は接続する前に元を確かめる。`mput` はファイルごとに、親を作る前に確かめる。どちらもライブラリの upload と同じ検査を呼ぶ (`smbRequireUploadableFile`)
- `put -r`・`mput -r` の元がディレクトリへのシンボリックリンクなら、macOS と Linux の両方で断る。macOS では前から失敗していて、Linux は何も送らずに成功と答えていた。[141](141-design-local-recursive-walk-differs-between-put-and-mput.md) の「根が symlink のときは両方の入口が辿る」は、測ると違った。`-r` なしの `mput <リンク>` は、前と同じくリンクの先のファイルを送る
- ディレクトリに `-r` を付け忘れたときは、引数の誤り (rc=2) として断る。`--skip-existing` を付けたときは前からこう答えていた。元がディレクトリへのリンクなら `-r` を付けても断るので、リンクではなくディレクトリを渡すように案内する
- 判定の順: [0332](0332-refactor-extract-handshake-directory-transfer-and-upload.md) が「保つこと」に挙げた upload の順のうち、ディレクトリの `skipExisting` は、手元の一覧 (名前の検査を含む) の後になる。一覧に出た 1 件ごとの順 (名前・exclude・include・転送) は変えていない。download・upload・copy の順を 1 つの関数に寄せる件 ([146](146-chore-duplication-audit-low-findings-and-rejections.md)) は、`skipExisting` を含む判定のどれかを次に変えるときが条件で、字面ではこれに当たる。寄せるのは挙動を変えない単独の commit にするものなので、ここでは行わず、146 に書き足す

[131](131-chore-design-audit-low-findings-and-rejections.md) は、`put -r` が一覧の前にディレクトリを作るのを「download と同じ扱いで、直していない」としていた。変えるのは、残骸が他の人も見るサーバに残ることと、`--skip-existing` を付けると打ち間違いが成功に見えることが、測って分かったため。

### 変わること

上のテーブルのうち、rc=0 だったものと待っていたものは rc=1 になる。残っていた空のディレクトリは残らなくなり、0 byte になっていた既存のファイルは元のままになる。`/dev/null` は、別のプロセスが書いていても rc=0 で終わる。ほかに変わるのは次のとおり。

| 打ち方 | 直す前 | 直した後 |
|---|---|---|
| 無い・読めない・送れないファイルを `put`。パスワードが違う・share が無い・サーバに繋がらない (`put -r` は変わらない) | rc=3・4・5 | rc=1 |
| 同じく、ディレクトリを `put` | rc=3・4・5 | rc=2 |
| 元も、宛先の親も無い `put -r` | rc=4 | rc=1 |
| `put <ディレクトリ>` (`-r` なし) | rc=1。`--json` の `category` は `other` | rc=2。`usage` |
| 読めない・送れないファイルを `put --skip-existing`。宛先がある | rc=0 (skip) | rc=1 |
| share の直下へ `put -r --skip-existing`。宛先に前からあるディレクトリが、手元で読めないか、名前に `\` を含むファイルを持つ | rc=0 (skip) | rc=1 |
| `put -r` の木の中に、「0 byte」と答えるのに中身があるファイル (`/proc` の下など) か、`/dev/null` 以外のデバイスがある (Linux で測った) | 空のファイルを作って先へ進む | そこで失敗する。`--continue-on-error` なら残りを送ってから rc=1 |
| `put -r --continue-on-error` の木の中に名前付きパイプがある | そこで待つ | 残りを送ってから rc=1 |
| 送れないディレクトリの `mkdir` の知らせ (画面の行・`onAction`・`--json`・`would mkdir`) | 出してから失敗する | 出さない |

`--skip-existing` の行は、[0324](0324-ux-single-file-get-put-ignore-skip-existing-and-overwrite.md) の「手元のファイルが無い・ディレクトリのときは、飛ばさずに失敗する」と同じ考え方。

`put -r --skip-existing` は、宛先がもうあれば、渡したディレクトリの中を見ずに丸ごと飛ばす。変わったのは、そのディレクトリを読めないか、直下に `\` を含む名前があるときだけ。だから、途中で失敗した `put -r` を `--skip-existing` で打ち直すと、残りを送らないまま rc=0 で終わる。続きを送るのは `--resume`。

share の直下へ送るときだけは、中のディレクトリを 1 つずつ見る。前は、読めないディレクトリで失敗した `put -r` をそこへ `--skip-existing` で打ち直すと、残っていた空のディレクトリを飛ばして rc=0 で終わっていた。今は rc=1 になる。

### 採らなかった案

- 失敗したら、作ったディレクトリを消す: 消すまでの間に、他の人がそこへ書いていることがある。消すのに失敗すれば結局残る
- 送る前に木の全部を読む: 大きな木では最初の 1 本が遅くなる。読んだ後に手元が変わることもあるので、途中の失敗は無くならない
- `FileManager.isReadableFile` で確かめる: 開けるかどうかを別の方法で推し量ることになり、種類も分からない
- パイプの中身を送れるようにする: 終わりまで読まないと大きさが決まらない。`SMBLocalFileUpload` は送った量を始めの大きさと比べて、途中で変わったファイルに気づく。欲しくなったら新しい機能として扱う
- 最後の 1 byte を読んで、答えた大きさのとおりの中身があるかを確かめる: Linux の `/sys` の下のファイルを断れるようになる。代わりに、どのファイルも、送り始める前に 1 回読む。iCloud Drive から降りていないファイルなら、そこでダウンロードが終わるまで待つことがある (測っていない)。`put` が読むのは接続の前で、`--operation-timeout` の時間はまだ始まっていない
- `--skip-existing` で宛先にあるディレクトリは、手元で読めなくても飛ばす (前の動きを残す): 送れていない中身を「済んだ」と答えることになる
- 「0 byte」と答えたファイルを確かめる 1 byte の読み取りを、`SMBClientSession` の actor の外へ出す: 待つのは、読んでも返らないファイルだけ
- 名前付きパイプを待たずに開いて (`O_NONBLOCK`)、開いたものの種類だけを見る: 開いた時点で、待っていた書き手が動き出す (macOS で測った)。先にパスの種類を見る形なら、書き手には何も起きない

## 残ること (承知の上)

- `put -r` の途中で失敗したとき、それまでに送ったファイルと作ったディレクトリは残る。前と同じ
- `--dry-run` はファイルを開かないので、読めないファイルにも `would upload` と答える。前と同じ。断るようになった `/proc` の下のファイル・デバイス・名前付きパイプにも、そう答える
- 木の中のデバイスと名前付きパイプで `put -r` は失敗し、`mput -r` は通常のファイルだけを拾うので飛ばす ([162](162-bug-smbcli-mput-non-recursive-follows-symlinks.md))
- Linux の `/sys` の下のファイルは、1 ページの大きさを答えるのに中身は短い。宛先を開いた後で失敗し (rc=1)、既存のファイルは書き換わる。前と同じ
- `put -r --resume` は大きさだけを比べる。`/proc` の下のファイルは、サーバに空のファイルがあると「同じ大きさ」として飛ばす。前と同じ
- `mput --skip-existing --atomic-replace` は、先にサーバの名前を見る。読めないファイルでも、宛先があれば飛ばす。前と同じ (`put --skip-existing` は今回から失敗する)
- `put -r --create-dirs` は、宛先の親を作らないまま、親が無ければ rc=4 で終わる。`-r` を付けると `--create-dirs` は使われず、そのことを知らせない。前と同じ
- `put -r /絶対パス/link/.` は、リンクの先のディレクトリを送る。`mput -r` の同じ打ち方は断る。前は、macOS の `mput -r` は断り、Linux の `mput -r` は何も送らずに成功と答えていた
- macOS で読めないファイルを `put` すると、OS の error が「保存する権限が無い」と言う (`You don’t have permission to save the file …`)。前と同じ
- 1 byte の読み取りが返らないファイルは、前は空のファイルを作って rc=0 で終わっていたのが、待つようになった。`--operation-timeout 1` を付けても同じ (溜まったメッセージを読み終えた Linux の `/proc/kmsg` で測り、5 秒で止めた)。その間は、同じ `SMBClientSession` のほかの操作も待つ (コードを読んだ結論)
- 確かめてから開くまでの間に元が消えた場合と、読んでいる途中で失敗した場合は、前と同じくサーバに影響が残る
- 受け取る向きにも同じ形がある。`get -r` で URL を打ち間違えると、手元に空のディレクトリが残る ([131](131-chore-design-audit-low-findings-and-rejections.md))。`get` が失敗しても、手元に作った親が残る ([0350](0350-bug-smbcli-get-saves-under-a-url-given-as-destination.md))。残るのが自分の手元なので、ここでは直さない

## 関連ファイル

`Sources/SMBee/SMBDirectoryTransfer.swift` (`uploadDirectory`)・`Sources/SMBee/SMBLocalFileUpload.swift`・`Sources/SMBee/SMBLocalTransferHelpers.swift` (`smbLocalDirectoryChildren`・`SMBLocalFileSnapshot`)・`Sources/SMBee/SMBClientSession.swift` (`upload`)・`Sources/SMBee/SMBee.swift` (「Sources of an upload」)・`Sources/smbcli/SMBCLI.swift` (`Put`・`requireLocalSourceFile`)・`Sources/smbcli/BatchCommands.swift` (`MPut`)・`docs/api-stability.md`
テスト: `Tests/SMBeeTests/SMBCLIUploadSourceTests.swift`・`SMBUploadTargetTests.swift`・`SMBDirectoryTransferWalkTests.swift`・`SMBCLIBatchTests.swift`・`SMBLocalSourceTestSupport.swift`

## 最初の push の CI

最初の commit (`f4db4b26`) の CI では、Test の macOS 15 の job だけが赤になった。`SMBCLIUploadSourceTests.testPutOfTheNullDeviceLeavesAnEmptyFile` の途中で、テストのプロセスが `Negative value is not representable` で落ちた。その後のテスト (`SMBUploadTargetTests` など) は、この job では走っていない。macOS 26 の 2 つの job では同じテストが通り、手元の macOS 27 の smbcli でも起きない。

落ちたのは `SMBLocalFileSnapshot` の `UInt64(value.st_dev)`。この行は直す前からあり、`/dev/null` を送るテストを足したので見つかった。job の番号が負だったことは、直接測っていない。`Sources` で `stat` の値を確かめずに符号なしへ変えていたのがこの行だけなので、そう読んだ。

通るかどうかを分けるのは OS のバージョンではなく、起動。XNU の `devfs_getattr` は、`/dev` の番号に、起動のたびに決める乱数を混ぜたハッシュの 32 bit を返す (macOS 15 のソースと main で同じ)。符号つきで読むので、およそ半分の起動で負になる。だから次の CI が緑になっても、直った証拠にはならない。

デバイスの番号と inode の欄を外して直した (「決めたこと」)。番号が負のファイルを渡すテスト (`testASourceOnADeviceWithANegativeNumberIsTaken`) を足したので、macOS ではどの起動でも、この変換が戻ると落ちる。Linux の番号は符号なしなので、Linux では見つけられない。

2 本目の commit (`2413209b`) の CI では、macOS 15 の job で 1,684 本が最後まで走り、失敗は 0 だった。番号が負のファイルのテスト・`/dev/null` の 2 本・前は走らなかった `SMBUploadTargetTests` も通っている。

## 確かめたこと (2026-12-28。最後の形の実装で)

- [x] 直す前と後の smbcli で本物の Samba へ同じ 102 通りを打ち、終了コードとサーバの中身の差を機械で出した。変わったのは macOS で 60 通り、Linux で 66 通り。どれも、上の 2 つのテーブルか「残ること」に書いてある
- [x] macOS の `/dev/null` を 60 回ずつ送る。直した後の失敗は、何も起こさないときと、別のプロセスが書き続けている間のどちらも 0 回
- [x] 単体テスト (Linux の container、root): 1,692 本のうち 67 本を skip、失敗 0。root でない利用者では、関係する 4 クラスの 93 本が skip なしで通る。root では、読めないディレクトリとパイプのテストが skip になる。CI の Linux の job も root なので、CI でこの 2 本が走るのは macOS の job だけ
- [x] 実装をわざと 42 通りに壊すと、40 通りでテストが落ちる。落ちない 2 つは、`/dev/null` の更新時刻を比べる形と、同じ `URL` が覚えている古い種類で判定する形。どちらも macOS でしか起きず、この Mac ではテストを build できないので、直す前の失敗を手で測った。この 2 つを見るテストが macOS で走るのは CI だけ
- [x] macOS でだけ意味のあるテストの中身を、取り出して macOS で動かした。番号が負のファイルは、今の形では通り、変換を戻した形ではプロセスが落ちる。名前付きパイプの見張りは、開いて待つ読み手を 300 回とも捕まえ、誰も開いていないときに「開いた」と答えたのは 0 回
- [x] E2E (Linux の container): SMB 3.0.2 の暗号化必須で 40 本、SMB 3.1.1 の署名必須で 6 本が通り、失敗 0。macOS の smbcli は `bin/e2e/smbcli-smoke.sh` で本物の Samba に通した。この Mac では `make smoke` が動かないので、この 3 つで代えた
- [x] macOS の `swift build` と `make lint`。未使用の宣言は 0 件
- [x] CI (`2413209b`): Test・E2E・Performance が通った。Test の macos-tsan は、GitHub の runner が付かずに 1 度取り消され、起動し直して通った。Performance の 6 つの差は、どれも同じコードを測ったときに出る大きさの内側

転送の命令の数 (`bin/linux-test instructions`) は比べていない。足したのはファイルとディレクトリ 1 つごとの確認で、READ・WRITE の 1 回ごとに通るコードは変えていない。

## 反証レビュー

opus の読み取りだけのレビューを、2 本・2 本・1 本・1 本・1 本で 5 周回した。1 周目は「壊れる入力と前との差」「素通りするテストと文書の事実」、2 周目は「実装とテスト」「文書の事実」に分け、3 周目と 4 周目は 1 本で全部を見た。5 周目は、4 周目の後に直した分だけを見た。指摘は合わせて 97 件 (P1 が 1 件)。

採ったもののうち、動きかテストが変わったもの

- macOS の `put /dev/null` が、別のプロセスの書き込みで失敗する (P1)。更新時刻を比べない形にした
- `URL.resourceValues` は macOS で最初の答えを覚え続ける。`lstat` に替えた
- ディレクトリへのリンクに `--recursive` を勧めるのに、そのとおり打つと断る。案内を分けた
- 最初の commit の後は、宛先を飛ばすときとサーバの不通で終わるときも、名前付きパイプの `put` が書き手を待っていた (その前は待たなかった)。開く前に断る形へ替えた
- 最初の commit で、`put -r` の木の中に読めないディレクトリがあると、Linux の error がその名前を言わなくなった (前は `mkdir` の行で分かった)。error に場所を足した
- `/dev` の番号は起動ごとに決まるので、次の CI が緑でも直った証拠にならない。負の番号を渡すテストを足した
- 名前付きパイプの見張りは、待たずに開く読み手には気づけない。読む権限の無いパイプを渡して、開く前に断ることを見るテストを足した
- 退行を通すテスト: `--atomic-replace`・`--no-overwrite`・`-r` なしの `mput`・`mput -r` の根のリンク・大きさの同じ書き換え・大きさだけの変化・端末・名前付きパイプ・ファイルを指すリンク。どれも足した

残りは、この issue・`docs/api-stability.md`・help・コメントの言い過ぎと漏れで、測り直して直した。

5 周目の後に直したのは、テスト 1 本・help の 1 文・文書の 6 か所。動きは変えていないので、ここで閉じた。

動きを変えなかったもの

- share の直下の `--skip-existing` が失敗に変わる: 意図した変更 (「変わること」)
- `/sys`・`--resume`・`--dry-run`・返らない読み取り・`-r` と `--create-dirs`: 「残ること」に書いた
- 最後の 1 byte を読む案と、読み取りを actor の外へ出す案: 「採らなかった案」に書いた
- CI で `/dev` の番号を出す案と、`st_dev` を符号なしに変える書き方を断る lint の規則: 負の番号を渡すテストが、macOS ではどの起動でも同じ退行を止める
