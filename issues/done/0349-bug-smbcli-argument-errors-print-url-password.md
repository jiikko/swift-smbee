# 0349 (bug): smbcli の引数を間違えると、URL に書いた password がエラーに出る

起票日: 2026-12-27

直すことは 2026-12-27 にユーザーが承認した。

## 概要

ArgumentParser は置き場所を間違えた引数をエラーの文で引用する。`smbcli` では、URL に書いた password がそのまま stderr へ出ていた。

```
$ smbcli stat smb://nas/share smb://user:S3CRET@nas/share
Error: Unexpected argument 'smb://user:S3CRET@nas/share'      ← 直す前
Error: Unexpected argument 'smb://***@nas/share'              ← 直した後
```

画面に残るだけでなく、CI や cron の記録・エラーの貼り付けで人の目に触れる。[224](224-bug-smbcli-url-errors-exit-1-and-verify-mismatch-exits-2.md) は URL の形の誤りの文について同じことを防いだが
(`invalid SMB URL` の文は URL を出さない)、ArgumentParser が自分で作る文と、URL を手元のパスとして読んだ文は残っていた。

## 直す前に出ていた形 (2026-12-27 に macOS で実測。偽の password)

| 打ち方の例 | 出ていた所 |
|---|---|
| 余分な URL (`stat <URL> <URL>`・`get <URL> <保存先> <URL>`)、サブコマンドの書き忘れと打ち間違い (`smbcli <URL>`・`smbcli stta <URL>`) | `Unexpected argument '…'`・`2 unexpected arguments: …` |
| 値を取る option に URL (`--timeout <URL>`・`--timeout=<URL>`)、値を取らない option に URL (`--debug=<URL>`) | `The value '…' is invalid`・`… '…' was specified` |
| 手元のディレクトリの位置に URL (`mget <URL> '*.log' <URL>`・`mput <URL> '*.log' <URL>`) | `Local … directory does not exist: …` |
| 手元のファイルの名前の位置に URL (`mput <dir> <URL> <URL>`) | rc=0 の警告 `no files matched …` |
| 手元のファイルの位置に URL (`put`・`get` など) | Foundation のエラーの文 (`NSFilePath`・`NSURL`・ファイルか親ディレクトリの表示名) |
| `--password-stdin` に値を付けた (`stat <URL> --password-stdin <password>`・`--password-stdin=<password>`) | `Unexpected argument '…'`・`… does not take any value, but '…' was specified` |
| `--password-stdin` に付けた値が、書き忘れた引数の位置に入った (`mget <URL> '*.log' --password-stdin <password>`・`mput <dir> --password-stdin <password> <URL>`) | 上の `Local … directory does not exist: …`・`no files matched …` |
| ユーザー名の前にドメインを書いた URL を、端末で `watch` に渡した (`watch smb://DOMAIN/user:<password>@nas/share/a`) | `Watching user:<password>@nas/share\a for changes` (ドメインをホスト、その次を share と読む) |

正しい位置の URL で出していたのは、最後の行の `watch` だけ (接続の失敗も試した)。`stat`・`get`・`put`・`mget` のように `--json` を持つサブコマンドでは、同じ文がエラーの JSON に入る
(`stta <URL> --json` は `Unknown option '--json'` になり、`mput --json` の警告は素の文のまま stderr へ出る。`watch --json` は知らせを出さない)。

## 対応方針

stderr へ書く前に、コマンドラインに打たれた password を `***` に置き換える。

- 置き換えるのは `smbcli` の stderr の書き手 (`SMBCLIStandardError`) の 1 か所。エラー・警告・進捗・待ちの知らせがどれも通る。
  最初はエラーの文を作る関数に入れたが、上の表の警告 (`mput` の rc=0) がその関数を通らないので移した
- 伏せる字は打たれた引数から先に決める (`SMBCLITypedPasswords`)。エラーの文の中から password らしい所を探すことはしない
  - `//` の後ろ (URL の始まりが無ければ先頭) から最後の `@` までに、ポートの数字ではない `:` があれば、そこまでを全部伏せる。`@` の無い URL は、`//` の後ろがホストとポートに見えなければ全部伏せる。
    `smb:/`・`smb//`・`//` で始まるものも URL と読む
  - Foundation の文にはパスの要素が 1 つだけ出ることがあり、`watch` は先頭の要素を落とす。そこで、password が始まる要素と、ホストの手前までにある `@` で終わる要素は、単独でも伏せる。
    password に `/` が 2 つ以上あるときの、真ん中の要素は伏せない (`S3/a/CRET` の `a` を伏せると、ほかの語の `a` も全部 `***` になる)
  - `--password-stdin` に付けた値を伏せるのは、文の中で `'…'` と引用された所だけ。1 字の password を書いたときに、ほかの語の中の同じ字まで伏せないため。
    引用していなかった 2 種類の文 (`mget`・`mput` の `Local … directory does not exist`・`no files matched`) は、値を `'…'` で囲む形に変えた
- 同じ値が文に出るときの形を全部探す: 打ったまま・percent-encode を戻した形 (`watch` の知らせに出る share とパス)・制御文字を逃がした形・JSON の文字列の中・ファイルの表示名 (macOS では `:` が `/` になる)・file URL (percent-encode した形。相対の URL では先頭の部分の `:` も)

stdout は伏せない。`get -r` の保存先に URL を打つと、その名前のディレクトリを作って書くので、行に出るパスを変えると実物とずれる。

stderr に別の書き方を足さないことは SwiftLint の `smbcli_stderr_through_shared_writer` が見るが、止めるのは `FileHandle.standardError`・`fputs(`・`FileHandle(fileDescriptor: 2…)` の 3 つの書き方だけ。

### 採らなかった案

- エラーの文に正規表現を当てる: password に `'` や空白があると、どこまでが値か分からない
- 解析の前に、引数の password を目印に替えて後で戻す: 戻し忘れた経路で、認証に目印を送る
- URL の読み方を `SMBURLParser` か `URLComponents` に聞く: percent-encode していない `@`・`/`・`#`・`?` を含む password で早く切れるか、読めない URL として断る。macOS と Linux でも答えが違う
- 手元のファイルのエラーを短い文に変える: [222](222-ux-public-errors-have-no-readable-description.md) の反証レビューで、手元の error は詳しい文のまま出すと決めている

## 伏せられないもの (承知の上)

`smbcli` の引数に password を書かないのが確実で、`SMB_PASSWORD` か `--password-stdin` を使う。引数は `ps` でも見える。

URL の打ち間違い:

- ホストを書き忘れ、password に `@` がある: `smb://user:P@S3CRET` → `smb://***@S3CRET`
- `@` が無く、`//` の後ろがホストに見える: `smb://user:1234`・`smb://DOMAIN/user:S3CRET`
- `@` の前に `:` が無い (`smb://user/S3CRET@nas`・全角の `：`・`%3A`)、`@` の後ろに password がある (`smb://user@nas:S3CRET/share`)
- `@` が無く、始まりを URL と読めない: `user:S3CRET`・`smb:user:S3CRET`・`smb:\\user:S3CRET`・`cifs:/user:S3CRET`・`smb/user:S3CRET`。`/` で始まるもの: `/user:S3CRET@nas/share` (手元の `/backup/10:00@nas.sql` と形が同じ)
- 引用符を付けずに打ち、空白で割れた 2 語目: `smb://user:S3 CRET@nas/share` の `CRET@nas/share`
- 前に別の字が付き、`@` も無い: `url=smb://user:S3CRET`・先頭の空白。前に `-` や `--` が付いて option に見えるもの: `--smb://user:S3CRET`
- password が `/` で始まるか、数字と `/` で始まる URL (`smb://user:2026/S3CRET@nas/share`) を手元のファイルの位置に打つか、`watch` に渡す。URL 全体は伏せるが、要素が 1 つだけ出る文では出る。
  `smb://nas:445/share/icon@2x.png` と形が同じで、単独でも伏せると、正しい打ち方のエラーで `icon@2x.png` が読めなくなる。
  password の `@` の後ろに字と `/` が続く URL (`smb://user:P@S3/CRET@nas/a`) も同じで、`S3` をホストと読むので、`***@S3` か `CRET@nas` が出る
- percent-encode していない `#`・`?` を含む URL を `watch` に渡す (`watch 'smb://DOMAIN/user:S3#CRET@nas/share'`)。そこで URL が切れ、知らせに `user:S3` が出る
- password の先頭が結合文字 (U+0301 など)。前の `:` と合わさって 1 字になり、`:` の無い URL と読むので、全体が残る
- percent-encode していない `/` が 2 つ以上ある password の、真ん中の部分 (`watch` の知らせと、要素が 1 つだけ出る文)。`/` を含み `@` の無い URL の、後ろの要素だけが出る文

`--password-stdin` に付けた値:

- `-` で始まる値、`/`・`./`・`../` で始まる値、URL に見える値
- 間に別の option か `--` を挟んだ値 (`--password-stdin --timeout 2 S3CRET`)、`--password-stdin:S3CRET`、空白で割れた 2 語目
- `put --password-stdin <password> <URL>` (手元のファイルの書き忘れ。`--skip-existing` や `-r` を付けても同じ)。`put --password-stdin <ファイル> <URL>` という正しい打ち方と同じ並びなので、
  Foundation の文でも伏せると、見つからなかったファイルの名前が読めなくなる

ほか:

- 位置引数に打った password と NT hash (`stat <URL> <hash>`)。`smbcli` が持たない option に付けた password (`-p<password>`)
- CoreFoundation が stderr へ直接書く行。作業ディレクトリが消えているときに出ることを確かめたが、その行に URL は入っていなかった

## 余分に伏せるもの (承知の上)

- `:` と `@` を両方含む相対の名前 (`db_10:00@host.sql` → `***@host.sql`)、`//` で始まるパス (`//backup/10:00@nas.sql`)。`/` 1 つ・`./`・`../` で始まれば伏せない
- ポートを書き、パスに `@` がある URL (`smb://nas:445/share/a@b` → `smb://***@b`)
- `@` が無く、`:` の後ろがポートの数字ではない URL: `smb://nas:share/path`・角括弧の無い IPv6 (`smb://fe80::1/share`)・`smb://nas:445?x`
- `--password-stdin` の直後に正しく打った名前: `mput --password-stdin logs '*.log' <URL>` で `logs` が無いときの文は `Local source directory does not exist: '***'`。`./logs` と打てば名前が出る。
  `mput . --password-stdin '*.log' <URL>` で 1 つも合わないときの `no files matched '***'` には、この逃げ道が無い (`./*.log` は 1 つも合わない)。`--password-stdin` を後ろへ回せば出る
- password が短い字で終わる URL (`smb://user:S3/r@nas/share`) を打つと、同じ文の中のほかの `r@` も `***` になる
- `:"` のような JSON の記号だけの password を書くと、`--json` のエラーの行が JSON として読めなくなる。実際に使う password ではないので、コードは足さない

## 関連ファイル

`Sources/smbcli/SMBCLITypedPasswords.swift`・`Sources/smbcli/SMBCLIStandardError.swift`・`Sources/smbcli/BatchCommands.swift`・`Tests/SMBeeTests/SMBCLITypedPasswordsTests.swift`・`docs/smbcli-exit-codes.md`・`docs/smbcli-json.md`

## 残っていること

- `get <URL> <URL>` は、2 つ目の URL を手元の保存先と読み、`smb:/user:password@nas/share` というディレクトリを作る。名前に password が入り、接続に失敗しても (rc=5) 残る。`get -r` では stdout の行にも出る
  (`mget` は、ディレクトリが無ければ断る)。保存先が URL の形なら断る、が案だが、今の動作を変えるのでこの issue では直していない。→ [0350](../0350-bug-smbcli-get-saves-under-a-url-given-as-destination.md) で、保存先が URL なら断るようにした

## 確かめたこと (2026-12-27。最後の形の実装で)

- [x] Linux の unit テスト 1,674 本が通り、macOS のビルドと `make lint` に警告が無い
- [x] 実装を 46 通りにわざと壊すと、どれもテストが落ちた (macOS。この Mac には XCTest が無いので、同じテストのファイルを小さな代わりの XCTest と一緒にビルドして走らせた)
- [x] 本物の Samba (container。SMB 3.0.2・暗号化必須) に繋がる状態で、打ち間違いを 1,996 回。`put` と `get` は接続してから手元のファイルを開くので、サーバが無いと見えない。
  残ったのは「伏せられないもの」に書いた `put --password-stdin <password> <URL>` の 12 回だけ
- [x] 正しい位置に打った URL を、端末に繋いで 924 回 (接続の失敗と `watch` の知らせ)。残ったのは、password が `/` で始まるものか、数字と `/` で始まるものを `watch` に渡した 8 回だけ
- [x] 繋がらない状態で、22 個のサブコマンド全部の引数の位置と option を総当たりして 2,106 回。残った回は無い
- [x] password の文字 (空白・引用符・制御文字・`@`・`/`・`#`・絵文字など) と URL の形を変えて 2,544 回。`--json` の行はどれも JSON として読める。残ったのは、ホストを書き忘れて password に `@` がある形の 6 回だけ
- [x] Foundation が手元のファイルのエラーに出す名前を、呼び出し 8 種・URL の形 22・password 7〜14 種で 4,080 回。残ったのは、password が `/` で始まるもの・数字と `/` で始まるもの・`/` が 2 つあるもの (`S3/CRET/`) の真ん中
- [x] `watch` の知らせと、要素が 1 つだけ出る文を、password・ユーザー名の文字と percent-encode の混ぜ方をランダムに変えた 12 万通りで見た。残ったのは「伏せられないもの」に書いた 2 つの形 (`/` が 2 つ以上ある・`@` の後ろに字と `/` が続く) だけ

`Sources/SMBee` は変えていないので、E2E の smoke は回していない。

### push した後の CI

最初の push で `build-test` が落ちた。URL を手元のファイルの位置に打つテスト (`testAURLTakenForALocalFileIsNamedWithoutItsPassword`) が macOS の runner で 6.7 秒かかり、
テスト 1 本の上限の 4 秒を超えたため。伏せる文字列を探す処理を、エラー 1 つごとにやり直していた。

- URL 1 つにつき 1 回だけ探す形にし、親のディレクトリには、`smbcli` が実際に行う「作成」だけを当てる。この Mac で 2.35 秒 → 0.55 秒 (3 回ずつ交互に測った)、Linux の container で 1.75 秒 → 0.35 秒
- [x] 実装を 9 通りにわざと壊して、直す前のテストと比べた。8 通りは前と同じくこのテストが落ちる。残りの 1 通り (percent-encode を戻した形を持たない) は、前も後も `watch` の知らせのテストが落ちる
- [x] 直した commit では、[Test](https://github.com/jiikko/swift-smbee/actions/runs/52107421256)・[E2E](https://github.com/jiikko/swift-smbee/actions/runs/52107421226)・[Performance](https://github.com/jiikko/swift-smbee/actions/runs/52107421214)・[Issues](https://github.com/jiikko/swift-smbee/actions/runs/52107421383) がどれも通った。Test は、macOS の job 2 つに runner が付かず、始まらないまま取り消されたので、その 2 つだけを起動し直した
- 最初の push の Performance は、GitHub から action を取ってくる所で時間切れになって落ちた。直した commit の Performance が、最初の push の前の commit と比べて通っている

## 反証レビュー (2026-12-27)

opus のサブエージェント (読み取りだけ) に反証させた。1 周目は「伏せ字を破る」が 12 件 (P1 1)、「テストの素通りと issue」が 16 件 (P1 なし)。直した差分に当てた 2 周目は 6 件 (P2 2・P3 4)。直した主なもの:

- `--password-stdin` に付けた値が、書き忘れた引数の位置に入ると、そのまま出ていた (1 周目の P1)
- URL を手元のファイルの位置に打つと、Foundation は要素を 1 つだけ出すことがあり、password が残っていた
- 正しい位置に打った URL でも、端末の `watch` の知らせに password が出ていた。1 周目の後の形でも、`%40` のように percent-encode した password は残っていた (2 周目)
- `user@corp.example:S3/CRET@nas` のようにユーザー名に `@` があると、要素が 1 つだけ出る文で password が残った (2 周目)
- password が `/` で終わると、ほかの引数の `@` まで全部 `***@` になった (2 周目)
- password に `@/` が並ぶと、`watch` の知らせに後ろの半分が残った (2 周目の後に、ランダムな入力を当てて見つけた)
- password 付きの URL を大量に並べると遅かった (5,000 個で 51 秒。直した後は 1.6 秒)
- `=` を含む password・大文字の scheme・番号の無いポートの入力がテストに無かった

### 採らなかった指摘

- `--password-stdin` に付けた値を、引用符の無い所でも伏せる: `mput --password-stdin .` のような正しい打ち方で、文の中の `.` が全部 `***` になる
- JSON の行には JSON の形だけを当てる: 壊れるのは `:"` のような記号だけの password のときで、実際には使わない
- 「伏せられないもの」に書いた形を塞ぐ: 正しい打ち方と見分けられないか、塞ぐと別の引数が読めなくなる
