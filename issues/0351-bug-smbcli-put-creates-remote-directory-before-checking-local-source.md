# 0351 (bug): smbcli put が、送れないもののために、サーバを変えてから失敗する

起票日: 2026-12-28

issue に書くことと、今直すことの両方を、2026-12-28 にユーザーが承認した。

## 概要

`smbcli put` と `mput` には、送る元が無い・読めない・送れない種類だと、サーバを変えた後で知る打ち方がある。空のディレクトリが残り、打ち方によっては宛先の既存のファイルが空になる。何も送らずに成功と答える打ち方もある。
[0350](done/0350-bug-smbcli-get-saves-under-a-url-given-as-destination.md) の「見つけた別のこと」から起こした。起こした時点で分かっていたのは空のディレクトリの件だけで、残りは測っていて見つけた。どれも送る元の確かめ方の誤りなので、一緒に直す。macOS で `put /dev/null` が時々失敗する件も、同じ所にあったので入れた。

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

本物の Samba (container。SMB 3.0.2・暗号化必須) に、macOS と Linux の smbcli (`888257a2` の debug ビルド) から 93 通りで送った (木の中にデバイスを置く 2 通りは Linux だけ)。問題のあったものを挙げる。「既存」は宛先に前からある 13 byte のファイル。OS を書いていない行は macOS と Linux で同じ。

| 打ち方 | 結果 |
|---|---|
| `put -r` の元が無い (行き先の無いリンクも。`--continue-on-error`・`--resume`・`--json` を付けても) | rc=1。空のディレクトリが残る |
| 元が無い・読めない `put -r --skip-existing`。宛先のディレクトリがある | **rc=0 で `skip` と答える** |
| 元が無い `put -r --dry-run` | rc=1。`would mkdir` を出してから失敗する。サーバには残らない |
| `put -r` の元がファイルか、ディレクトリへのシンボリックリンク | macOS は rc=1、**Linux は rc=0**。どちらも空のディレクトリだけができる。Linux は `--dry-run` でも rc=0 |
| `mput -r` の元がディレクトリへのシンボリックリンク | macOS は rc=1、**Linux は rc=0** (当たるファイルが無い、という警告は出る) |
| `put -r` の途中に、読めないディレクトリか、名前に `\` を含むファイルがある | rc=1。その階層のディレクトリが空のまま残る。名前の順で前のファイルは送られている |
| `put --create-dirs` の元が無い・読めない・ディレクトリ・パイプ | rc=1。作った親のディレクトリが残る |
| `mput` が拾ったファイルが読めない (`-r` があっても無くても) | rc=1。作った親のディレクトリが残る |
| パイプか端末から `put /dev/stdin <既存>`。Linux の `put <(…) <既存>` (macOS では測っていない) | **rc=1。既存が 0 byte になる** |
| `put <ディレクトリ> <既存>` (`-r` の付け忘れ) | rc=1。**Linux では既存が 0 byte になる**。macOS では無事 |
| `put /dev/zero <既存>`・`put /dev/random <既存>`、Linux の `put /proc/self/status <既存>` | **rc=0。既存が 0 byte になる** |
| Linux の `/proc/sys/kernel/random` を `put -r`・`mput`。木の中に `/dev/zero` と同じデバイスがある `put -r` | **rc=0。空のファイルができる** |
| macOS の `put /dev/null` | **60 回に 3〜4 回、rc=1**。ほかのプロセスが `/dev/null` に書き続けている間は、60 回とも rc=1 |

`--atomic-replace` か `--resume` を付けると、元がディレクトリかパイプのどちらのときも、既存は無事だった。

原因は 3 つある。

- サーバを変えた後に手元を見ている。`put -r` はディレクトリを作ってから一覧を読む。`--create-dirs` と `mput` は親を作ってからファイルを開く
- 元の種類を見ていない。パイプと端末は、宛先を開いて空にした後、読む位置を動かす所で失敗する (`Illegal seek`)。Linux はディレクトリも開けるので、宛先を空にした後、読む所で失敗する (`Is a directory`)。`/dev/zero` や `/proc` の下のファイルは大きさ (`st_size`) を 0 と答えるので、何も読まずに 0 byte を送って成功と答える
- 送っている間に元が変わったかを、更新時刻で見ている。macOS の `/dev/null` の更新時刻は、どのプロセスが書いても変わる (Linux では変わらない)

元がファイルかリンクの `put -r` に Linux だけ成功と答えるのは、`FileManager.contentsOfDirectory` が、ディレクトリでないものに空の一覧を返すため (macOS は失敗する)。

## 決めたこと

- `put -r` は、手元の 1 階層を読んでから、サーバにその階層を作る。ライブラリの `uploadDirectory` の中で直したので、`SMBee`・`SMBClient`・`SMBClientSession` も同じになる
- 通常のファイルと `/dev/null` だけを送る。それ以外と、「0 byte」と答えるのに中身があるファイルは、宛先を開く前に断る。`/dev/null` を残すのは、宛先を空のファイルにする打ち方として通っていて、0 byte という答えも正しいため。`/dev/null` の更新時刻は比べない
- `put` (`-r` なし) は接続する前に元を確かめる。`mput` はファイルごとに、親を作る前に確かめる。どちらもライブラリの upload と同じ検査を呼ぶ (`smbRequireUploadableFile`)
- `put -r`・`mput -r` の元がディレクトリへのシンボリックリンクなら、macOS と Linux の両方で断る。macOS では前から失敗していて、Linux は何も送らずに成功と答えていた。[141](done/141-design-local-recursive-walk-differs-between-put-and-mput.md) の「根が symlink のときは両方の入口が辿る」は、測ると違った。`-r` なしの `mput <リンク>` は、前と同じくリンクの先のファイルを送る
- ディレクトリに `-r` を付け忘れたときは、引数の誤り (rc=2) として断る。`--skip-existing` を付けたときは前からこう答えていた。元がディレクトリへのリンクなら `-r` を付けても断るので、リンクではなくディレクトリを渡すように案内する
- 判定の順: [0332](done/0332-refactor-extract-handshake-directory-transfer-and-upload.md) が「保つこと」に挙げた upload の順のうち、ディレクトリの `skipExisting` は、手元の一覧 (名前の検査を含む) の後になる。一覧に出た 1 件ごとの順 (名前・exclude・include・転送) は変えていない。download・upload・copy の順を 1 つの関数に寄せる件 ([146](done/146-chore-duplication-audit-low-findings-and-rejections.md)) は、その 1 件ごとの判定を次に変えるときが条件なので、ここでは行わない

[131](done/131-chore-design-audit-low-findings-and-rejections.md) は、`put -r` が一覧の前にディレクトリを作るのを「download と同じ扱いで、直していない」としていた。変えるのは、残骸が他の人も見るサーバに残ることと、`--skip-existing` を付けると打ち間違いが成功に見えることが、測って分かったため。

### 変わること

上のテーブルで rc=0 だったものは、全部 rc=1 になる。`/dev/null` は、ほかのプロセスが書いていても rc=0 で終わる。ほかに変わるのは次のとおり。

| 打ち方 | 直す前 | 直した後 |
|---|---|---|
| 繋がらないサーバへ、無い・読めない・送れないファイルを `put` (`put -r` は rc=5 のまま) | rc=5 | rc=1 |
| 同じく、ディレクトリを `put` | rc=5 | rc=2 |
| 元も、宛先の親も無い `put -r` | rc=4 | rc=1 |
| `put <ディレクトリ>` (`-r` なし) | rc=1。`--json` の `category` は `other` | rc=2。`usage` |
| 読めないファイル・パイプを `put --skip-existing`。宛先がある | rc=0 (skip) | rc=1 |
| share の直下へ `put -r --skip-existing`。宛先に前からあるディレクトリが、手元で読めないか、名前に `\` を含むファイルを持つ | rc=0 (skip) | rc=1 |
| `put -r` の木の中に、「0 byte」と答えるのに中身があるファイル (`/proc` の下など) か、`/dev/null` 以外のデバイスがある | 空のファイルを作って先へ進む | そこで失敗する。`--continue-on-error` なら残りを送る |
| 送れないディレクトリの `mkdir` の知らせ (画面の行・`onAction`・`--json`・`would mkdir`) | 出してから失敗する | 出さない |

`--skip-existing` の行は、[0324](done/0324-ux-single-file-get-put-ignore-skip-existing-and-overwrite.md) の「手元のファイルが無い・ディレクトリのときは、飛ばさずに失敗する」と同じ考え方。

`put -r --skip-existing` は、渡したディレクトリを読めて宛先がもうあれば、中を見ずに丸ごと飛ばす。これは変わらない。share の直下へ送るときだけは中のディレクトリを 1 つずつ見るので、そこに差が出る。前は、読めないディレクトリで失敗した `put -r` を `--skip-existing` で打ち直すと、残っていた空のディレクトリを飛ばして rc=0 で終わっていた。

### 採らなかった案

- 失敗したら、作ったディレクトリを消す: 消すまでの間に、他の人がそこへ書いていることがある。消すのに失敗すれば結局残る
- 送る前に木の全部を読む: 大きな木では最初の 1 本が遅くなる。読んだ後に手元が変わることもあるので、途中の失敗は無くならない
- `FileManager.isReadableFile` で確かめる: 開けるかどうかを別の方法で推し量ることになり、種類も分からない
- パイプの中身を送れるようにする: 終わりまで読まないと大きさが決まらない。`SMBLocalFileUpload` は送った量を始めの大きさと比べて、途中で変わったファイルに気づく。欲しくなったら新しい機能として扱う
- 最後の 1 byte を読んで、答えた大きさのとおりの中身があるかを確かめる: Linux の `/sys` の下のファイルを断れるようになる。代わりに、どのファイルも、送り始める前に 1 回読む。iCloud Drive から降りていないファイルなら、そこでダウンロードが終わるまで待つことがある (測っていない)。`put` が読むのは接続の前で、`--operation-timeout` の時間はまだ始まっていない
- `--skip-existing` で宛先にあるディレクトリは、手元で読めなくても飛ばす (前の動きを残す): 送れていない中身を「済んだ」と答えることになる
- 「0 byte」と答えたファイルを確かめる 1 byte の読み取りを、`SMBClientSession` の actor の外へ出す: 待つのは、読んでも返らないファイルだけ。名前付きパイプを開く所も前から actor の上で待つので、出すなら両方を一緒に扱う

## 残ること (承知の上)

- `put -r` の途中で失敗したとき、それまでに送ったファイルと作ったディレクトリは残る。前と同じ
- `--dry-run` はファイルを開かないので、読めないファイルにも `would upload` と答える。前と同じ。断るようになった `/proc` の下のファイルとデバイスにも、そう答える
- 木の中のデバイスで `put -r` は失敗し、`mput -r` は通常のファイルだけを拾うので飛ばす ([162](done/162-bug-smbcli-mput-non-recursive-follows-symlinks.md))
- Linux の `/sys` の下のファイルは、1 ページの大きさを答えるのに中身は短い。宛先を開いた後で失敗し (rc=1)、既存のファイルは書き換わる。前と同じ
- `put -r --resume` は大きさだけを比べる。`/proc` の下のファイルは、サーバに空のファイルがあると「同じ大きさ」として飛ばす。前と同じ
- `mput --skip-existing --atomic-replace` は、先にサーバの名前を見る。読めないファイルでも、宛先があれば飛ばす。前と同じ (`put --skip-existing` は今回から失敗する)
- 名前付きパイプは、書き手が現れるまで開く所で待つ。`put -r` の木の中にあるときも同じで、`--operation-timeout` を付けても終わらない (5 秒待って止めた。どれも前から変わらない)
- `put --skip-existing <名前付きパイプ>` は、宛先があれば待たずに飛ばしていたのが、待つようになった。名前付きパイプは前から送れないので、待たせないための確認は足さなかった
- 1 byte の読み取りが返らないファイル (Linux の `/proc/kmsg` など) は、前は空のファイルを作って終わっていたのが、待つようになった。その間は、同じ `SMBClientSession` のほかの操作も待つ。コードを読んだ結論で、測れていない (container の root では開けなかった)
- 確かめてから開くまでの間に元が消えた場合と、読んでいる途中で失敗した場合は、前と同じくサーバに影響が残る
- 受け取る向きにも同じ形がある。`get -r` で URL を打ち間違えると、手元に空のディレクトリが残る ([131](done/131-chore-design-audit-low-findings-and-rejections.md))。`get` が失敗しても、手元に作った親が残る ([0350](done/0350-bug-smbcli-get-saves-under-a-url-given-as-destination.md))。残るのが自分の手元なので、ここでは直さない

## 関連ファイル

`Sources/SMBee/SMBDirectoryTransfer.swift` (`uploadDirectory`)・`Sources/SMBee/SMBLocalFileUpload.swift`・`Sources/SMBee/SMBLocalTransferHelpers.swift` (`smbLocalDirectoryChildren`・`SMBLocalFileSnapshot`)・`Sources/SMBee/SMBClientSession.swift` (`upload`)・`Sources/SMBee/SMBee.swift` (「Sources of an upload」)・`Sources/smbcli/SMBCLI.swift` (`Put`・`requireLocalSourceFile`)・`Sources/smbcli/BatchCommands.swift` (`MPut`)・`docs/api-stability.md`
テスト: `Tests/SMBeeTests/SMBCLIUploadSourceTests.swift`・`SMBUploadTargetTests.swift`・`SMBDirectoryTransferWalkTests.swift`・`SMBCLIBatchTests.swift`

## 確かめたこと (2026-12-28。最後の形の実装で)

- [x] 直す前と後の smbcli で本物の Samba へ同じ打ち方を送り、終了コードとサーバの中身を機械で並べた。変わったのは macOS で 50 通り、Linux で 57 通り。どれも、上のテーブルか「残ること」に書いてある
- [x] 単体テスト (Linux の container、root): 1,687 本のうち 66 本を skip、失敗 0。root でない利用者でも、関係する 5 クラスの 104 本が通る
- [x] 実装をわざと 33 通りに壊すと、30 通りでテストが落ちる。落ちない 3 つは次のとおり
  - 端末を `/dev/null` と同じに扱う形。違いは、1 行打つまで待つことだけ。端末を作るテストは足さず、手で測った
  - `/dev/null` の更新時刻を比べる形と、同じ `URL` が覚えている古い種類で判定する形。どちらも macOS でしか起きない。この Mac ではテストを build できないので、直す前の失敗は手で測った。この 2 つを見るテストが macOS で走るのは CI だけ
- [x] E2E: Linux の container で SMB 3.0.2 の暗号化必須 (40 本) と SMB 3.1.1 の署名必須 (6 本)、失敗 0。macOS の smbcli は `bin/e2e/smbcli-smoke.sh` で本物の Samba に通した。この Mac では `make smoke` が動かないので、この 3 つで代えた
- [x] macOS の `swift build`・`make lint`、未使用の宣言の検査 (0 件)

転送の命令の数 (`bin/linux-test instructions`) は比べていない。足したのはファイルとディレクトリ 1 つごとの確認で、READ・WRITE の 1 回ごとに通るコードは変えていない。

## 反証レビュー

opus の読み取りだけのレビューを 2 本ずつ 2 周回した。1 周目は「壊れる入力と前との差」「素通りするテストと文書の事実」、2 周目は「実装とテスト」「文書の事実」に分けた。指摘は合わせて 66 件 (P1 が 1 件)。

採ったもののうち、動きかテストが変わったもの

- macOS の `put /dev/null` が、ほかのプロセスの書き込みで失敗する (P1)。更新時刻を比べない形にした
- `URL.resourceValues` は macOS で最初の答えを覚え続ける。`lstat` に替えた
- ディレクトリへのリンクに `--recursive` を勧めるのに、そのとおり打つと断る。案内を分けた
- 退行を通すテスト: `--atomic-replace`・`--no-overwrite`・`-r` なしの `mput`・`mput -r` の根のリンク・大きさの同じ書き換え。どれも足した

残りは、この issue・`docs/api-stability.md`・コメントの言い過ぎと漏れで、測り直して直した。

動きを変えなかったもの

- share の直下の `--skip-existing` が失敗に変わる: 意図した変更 (「変わること」)
- `/sys`・`--resume`・`--dry-run`・返らない読み取り: 「残ること」に書いた
- 最後の 1 byte を読む案と、読み取りを actor の外へ出す案: 「採らなかった案」に書いた

2 周目の指摘を直した後の 3 周目は回していない。断る条件は変えておらず、直したのは案内・error の文・コメント・テスト・文書だけ。
