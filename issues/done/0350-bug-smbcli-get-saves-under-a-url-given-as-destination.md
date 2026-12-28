# 0350 (bug): smbcli get の保存先に URL を打つと、その名前のディレクトリに保存して成功と答える

起票日: 2026-12-27

直すかどうかは 2026-12-27 にユーザーから「fableに質問した上で決めていいよ」と任された。Fable のサブエージェント (読み取りだけ) に聞き、断ることに決めた。断る形を広げるときにも、もう一度聞いた。

## 概要

`smbcli get <URL> <URL>` は、2 つ目の URL を手元の名前と読み、`./smb:/user:password@nas/share/` に保存して rc=0 で終わっていた。サーバには何も写らない。保存先が URL なら、引数の誤りとして断る。
[0349](0349-bug-smbcli-argument-errors-print-url-password.md) の「残っていること」から起こした。

```
$ smbcli get smb://user:S3CRET@nas/share/a smb://user:S3CRET@nas/share/b

直す前: rc=0。./smb:/user:S3CRET@nas/share/b ができる
直した後: rc=2
Error: Local destination must be a path, not a URL. To copy within a share, use cp. If the name itself begins this way, put ./ in front of it
```

## 直す前の動き (macOS の debug ビルドで実測。偽の password)

| 打ち方 | 結果 |
|---|---|
| 繋がるサーバで、保存先が `smb://user:password@nas/share/copied.txt` | rc=0。その名前の下に保存する。`--verify hash --json` を付けても `"ok":true` |
| 同じく `-r` | rc=0。password の入ったパスが stdout の行にも出る |
| 繋がらないサーバ | rc=5。`./smb:/user:password@nas/share` が残る。`--create-dirs`・`--skip-existing`・`--resume`・`--json` を付けても同じ。`-r`・`-r --dry-run` は残さない |
| 保存先が `SMB://`・`cifs://`・`smb:/`・`smb:user:password@…`・`smb:\\…` | 繋がるサーバでは、その名前で保存して rc=0 |
| 保存先が小文字の `file:` で始まる | `file:` を落とした残りのパスに保存する。`file:///tmp/x` は `/tmp/x`、`file:notes.txt` は `./notes.txt` (もとからあれば上書きする) |
| 保存先が `http://`・`https://` | rc=1。手元に何も残らない |

最後の 2 行は `URL(fileURLWithPath:)` の動きで、ビルドによって変わる。上は、バイナリに SDK 15.0 と記録されたもの (この Mac の `swift build`。`otool -l` で見える)。Linux ではどちらも相対パスと読む (`./file:notes.txt`・`./https:/…`)。macOS でも、SDK 27.0 と記録されたものは `file:///…` を `./file:/…` と読む。

## 決めたこと

- 断るのは、`smb:`・`file:`・`<scheme>://` で始まる保存先。大文字と小文字は区別しない。引数を読む段で断るので、接続せず、手元に何も作らない
  - `smb:` と `file:` は、後ろに `//` が無くても断る。`smb:\\user:password@nas\share\b` や `smb:user:password@nas/share/b` も、password の入った名前で保存していた。小文字の `file:` は、通すとビルドによって保存先が変わる
  - 手元の名前がこの形のとき (`File: 議事録.txt` など) は、前に `./` を付ければ保存できる。エラーの文でもそう案内する。`file:///tmp/x` と打った人が `./file:///tmp/x` と打ち直さないよう、「名前そのものがこう始まるなら」と書く
  - この Mac で `file:///tmp/x` に保存していた人は `/tmp/x` と打つ
- 断るのは `get` だけ (`-r`・`--dry-run`・`--resume`・`--skip-existing` を付けたときも)
  - `mget`・`mput` は、手元のディレクトリが無ければ rc=2 で終わる (`file://` を付けたときも)
  - `put` の元に `smb://` を打つと、ファイルが無いので失敗し、手元には何もできない
- エラーの文に保存先を出さない。password が入っていることがあるため。`smb:` で始まるときだけ `cp` も案内する
- URL の形の誤りを先に調べる。両方とも誤っていれば、元の URL の誤りを答える
- ライブラリ (`SMBee.download(localFile:)` など) は変えない。保存先を文字列ではなく `URL` で受け取るので、打ち間違いが入るのは `smbcli` だけ

### 採らなかった案

- 文書に書くだけ: 成功したという読み違いと、password の入った名前は残る
- 親のディレクトリを、接続の後に作る: 繋がるサーバでは今と同じ結果になる
- `smb:/`・`file:/`・`<scheme>://` だけを断る (最初の実装): 上の `smb:\\…`・`smb:user:…`・`file:notes.txt` が残る
- password を伏せる規則 (`SMBCLITypedPasswords`) で断る: 伏せる方は URL らしいものを広く拾う。同じ広さで断ると、`//tmp/x` や `db_10:00@host.sql` へ保存できなくなる

## 断らずに残るもの (承知の上)

手元の名前と見分けられないか、まれにしか打たないので、今までどおりその名前で保存する。

- `:` か scheme を打ち忘れた形 (`smb//user:password@nas/share/b`・`user:password@nas/share/b`)、全角の `：`、`\\nas\share\b`
- `smb:`・`file:` のほかで、`//` が続かない形 (`cifs:/…`)。前に字か空白が付いた形 (`url=smb://…`)
- `//user:password@nas/share/b`: 絶対パスと読む。macOS では `/` に書けず rc=1。`/` に書ける所 (root の container など) では保存されるはずだが、未実測
- 前の打ち間違いでできた `./smb:/user:password@nas/share` がある所では、`mget`・`mput`・`put` の手元の位置に打った同じ URL が、その残骸を指す。`mget` はそこへ保存し、`mput`・`put` はそこにあるファイルを上げて、どれも rc=0 で終わる

`:` で終わる名前のディレクトリに `/` を重ねた相対パスは、余分に断る (`dir="backup:/"` のときの `"$dir/b"` → `backup://b`)。これも `./` を付ければ保存できる。

## 見つけた別のこと (直していない)

- 接続に失敗した `get` はふつうの保存先でも親のディレクトリを残す (`get <URL> out/b` で `./out`)
- `put` は、手元のファイルやディレクトリが無いことを、サーバにディレクトリを作った後に知る。`put -r <無いディレクトリ> <URL>` は空のディレクトリを、`put --create-dirs <無いファイル> <URL>/new/b` は `new` を残して rc=1 で終わる → [0351](0351-bug-smbcli-put-creates-remote-directory-before-checking-local-source.md) で解消
- `put` の元の `file:` は今もビルドによって読み方が変わる。この Mac では `file:///tmp/x` で `/tmp/x` を上げる

## 関連ファイル

`Sources/smbcli/SMBCLIURLValidation.swift` (`validateLocalDestination`)・`Sources/smbcli/SMBCLI.swift` (`Get`)・`Sources/smbcli/SMBCLIStandardError.swift` (コメントだけ)・`Tests/SMBeeTests/SMBCLIURLValidationTests.swift`・`docs/smbcli-exit-codes.md`・`docs/api-stability.md`

## 確かめたこと (2026-12-28。最後の形の実装で)

- [x] 本物の Samba (container。SMB 3.0.2・暗号化必須) に対して、断る保存先 11 種と option の組 10 通りで 110 回。どれも rc=2 で、password は出ず、手元に何も残らない
- [x] 同じ Samba から、ふつうの保存先・`./` を付けた名前・`//` で始まる絶対パス・`db_10:00@host.sql` など 10 通りで保存できる
- [x] Linux の unit テスト 1,677 本が通り、macOS のビルドと `make lint` に、変えたファイルの警告が無い
- [x] 実装を 25 通りにわざと壊すと、どれも足したテストが落ちる
- [x] CI の [Test](https://github.com/jiikko/swift-smbee/actions/runs/52131606281)・[E2E](https://github.com/jiikko/swift-smbee/actions/runs/52131606255)・[Performance](https://github.com/jiikko/swift-smbee/actions/runs/52131606240) が通った。測った commit は、この修正の上に 0348 の 1 行の変更が載った `8d78cb4c`。この修正の commit 自身の run は、Test は macOS の runner が付かず、Performance は後の push に取り消されて、どちらも赤く終わった (E2E は成功)

`Sources/SMBee` は変えていないので、E2E の smoke は回していない。

## 反証レビュー (2026-12-28)

opus のサブエージェント (読み取りだけ) に、差分とこの本文を反証させた。1 周目で P3 を 7 件、直した差分に当てた 2 周目で P3 を 10 件挙げた (P1・P2 はどちらも無し)。推測と書かれていたもののうち、直す前と後のビルドで試した分は、どれもそのとおりだった。

1 周目:

| 指摘 | 対応 |
|---|---|
| `smb:\\…`・`smb:://…` などが一覧に無い | 断る形を `smb:` 全体に広げ、残るものは一覧に足した |
| `file:x` が通り、保存先がビルドで変わる。`file:` を URL と読むという説明も誤り | 断る形を `file:` 全体に広げ、説明を直した |
| 前の打ち間違いの残骸を、`put`・`mput` も読む | 一覧に足した |
| `SMBCLIStandardError` のコメントの例 (`get -r` に URL) が、もう起きない | 今も起きる例に替えた |
| `http://`・`https://` は、直す前の Mac のビルドでは rc=1 | `docs/api-stability.md` の説明を直した |
| `--dry-run` のときだけ通す、のように壊してもテストが落ちない | option の組ごとに確かめる形にした |
| `backup:/` と `/b` を繋いだ `backup://b` まで断る | 直さない。ごくまれで、`./` を付ければ保存できる。上に書いた |

2 周目:

| 指摘 | 対応 |
|---|---|
| `file:///tmp/x` と打った人が、エラーの案内のとおり `./` を付けると、また別の場所に保存する | 案内の条件を「名前そのものがこう始まるなら」に変えた |
| `docs/api-stability.md` の片付けの案内が `smb:` という名前だけを挙げていて、`smb:user:password@nas` が残る | 「この形の名前で残ったもの」に直した |
| `file.txt` まで断るように壊しても、テストが落ちない | 受け入れる名前の一覧に足した |
| 「推測はどれもそのとおり」は言い過ぎ・SDK 15.0 の意味が通じない・関連ファイルの漏れ・`file:` が落ちるのは小文字だけ | この本文を直した |
| 伏せる規則は断る規則を全部は含まない (`smb:x`) | コードのコメントを、違いを名指しする形に直した。エラーの文に保存先を出さないので、漏れは無い |
| `--verify` や `--include` を付けたときだけ見ない、`x://` を通す、`smbs://` に `cp` を案内する、と壊してもテストが落ちない | 直さない。起こりそうな書き換えではない |
| `my_nas://…`・全角の `ｓｍｂ://`・`smb%3A//…` が一覧に無い | 直さない。まれで、上の一覧と同じ扱い |
