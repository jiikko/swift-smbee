# 0346 (bug): smbcli setacl が、--allow・--deny の値に続けて書いた URL を ACE として読み、「URL が無い」と断る

起票日: 2026-12-26
関連: [175](done/175-bug-smbcli-setacl-places-allow-aces-before-deny.md) (ACE の並び)・[221](done/221-bug-smbcli-argument-errors-print-commanderror-dump-without-usage.md) (引数の誤りの出し方)・[224](done/224-bug-smbcli-url-errors-exit-1-and-verify-mismatch-exits-2.md) (引数の値をエラーの文に出さない決定)・[0339](done/0339-refactor-move-smb-commands-to-their-own-file.md) (見つけた作業)

## 概要

`smbcli setacl` の使い方の行は、option を先、URL を最後に書く。

```
USAGE: smbcli setacl [<options>] <url>
```

このとおりに `--allow` か `--deny` を最後の option にして打つと、`--allow` が URL まで自分の値として読み、URL が無いと断る (rc=2)。

```
$ smbcli setacl --allow S-1-1-0:0x1F01FF smb://user@127.0.0.1:1/share/f
Error: Missing expected argument '<url>'
Help:  <url>  smb://user@host[:445]/share/path
Usage: smbcli setacl [<options>] <url>
  See 'smbcli setacl --help' for more information.
```

打った行には URL があるので、このエラーを読んでも、どこを直せばよいか分からない。

## 事実 (2026-12-26 に、03c4c629 の smbcli を macOS で build して打った)

接続先は誰も待ち受けていないポート (127.0.0.1:1)。rc=5 (接続を断られた) は、引数の解析を通って接続まで進んだことを表す。

| 打った形 (URL は `smb://user@127.0.0.1:1/share/f`) | rc |
|---|---|
| `setacl --allow A <url>` | 2 |
| `setacl --deny A <url>` | 2 |
| `setacl --allow=A <url>` | 2 |
| `setacl --allow A --allow B <url>`・`setacl --allow A --deny B <url>` | 2 |
| `setacl --json --allow A <url>` (エラーは JSON で出る) | 2 |
| `setacl --allow A --force <url>`・`--allow A --owner S <url>`・`--allow A --timeout 1 <url>` | 5 |
| `setacl --allow A -- <url>` | 5 |
| `setacl <url> --allow A`・`setacl <url> --allow A --allow B`・`setacl <url> --allow A B` | 5 |
| `setacl --owner S <url>` | 5 |

- 断るのは引数の解析の途中なので、サーバへは何も書かない。ACL を取り違えて書くことは無い
- 避け方は 2 つ。URL を先に書くか、ほかの option を全部書いた後に `--` を置いてから URL を書く (`--` の後ろに option を書くと rc=2)
- ACE を書き忘れた `--allow <url>` と、値が空の `--allow= <url>` も、同じ文で rc=2 になる。値を 1 つ取る `--owner <url>`・`--owner= <url>` も同じなので、下のどちらの案でも変わらない

## 原因

`Sources/smbcli/SMBCLI.swift` の `SetACL` が、`allow` と `deny` を `parsing: .upToNextOption` で宣言している (593fe06f、2026-07-02 から)。
swift-argument-parser の `upToNextOption` は、次の option か `--` が来るまでの値を全部その option の値にする。URL は `-` で始まらないので、値に数えられる。

`smbcli` で配列を受ける option のうち、この読み取り方をするのは `setacl` の 2 つだけ。`get`・`put`・`cp` の `--include`・`--exclude` と `mget`・`mput` の `--exclude` は、
1 つの option に値を 1 つ取る (`smbcli get --include '*.txt' <url> <保存先> -r --dry-run` は、同じ並びで接続まで進む)。

## 対応方針 (どちらを採るかの判断が要る)

1. **`parsing:` を外し、値の読み取り方を、ほかの配列の option と揃える (1 つの option が取る値は 1 つ)** [推奨]。使い方の行のとおりの並びが通り、help の「repeatable」とも合う。
   zsh の補完も、`--allow` を何度でも候補へ出すようになる (今は 1 回だけ。`get` の `--include` は何度でも出る)。
   失うもの: `--allow A B` のように 1 つの `--allow` の後ろへ ACE を 2 つ以上並べる打ち方が通らなくなる (`--allow A --allow B` と書き直せば通る)。
   この打ち方は help と文書のどちらにも書いていないが、`SMBCLIHelperTests` の `testSetACLWritesDenyACEsBeforeAllowACEs` が使っているので、テストも書き直す。
   `--allow A B --force <url>` は今は通るが、案 1 の後は B を URL として読み、「invalid SMB URL」と断る見込み (値を 1 つ取る `acl --domain X B <url>` で確かめた)。
   文を読んでも理由が分かりにくいので、help に「ACE ごとに option を繰り返す」と書く
2. 読み取り方は変えず、`CommandConfiguration` の `usage:` で使い方の行を `smbcli setacl <url> [<options>]` にする。今通る打ち方は全部残る。
   この行は、help だけでなくエラーの `Usage:` にも出る見込み (ArgumentParser のコードを読んだだけで、試していない)。
   失うもの: ほかのコマンドの使い方の行と並びが変わる。URL を最後に書いた人が同じエラーに当たることは変わらない

採らない案: ACE を option の型 (`ExpressibleByArgument` か `transform:`) で検査し、`--allow` の値が ACE ではないと文で知らせる形。ArgumentParser のエラーの文が引数の値を出し、
`password` を含む URL も画面に出る。同じ理由で採らないと 224 で決めている (今も `setacl --timeout <url>` のエラーの文には URL が出る)。
→ 2026-12-27: URL の password は [0349](done/0349-bug-smbcli-argument-errors-print-url-password.md) で `***` になる。残る理由は、伏せられない打ち間違い (0349 の一覧) と、URL そのものが文に出ること。

## 受け入れ条件

案 1:

- [ ] 上の表で今 rc=2 の並びが解析を通ることを、`url`・`allow`・`deny` の値まで見るテストで固定する
- [ ] `<url> --allow A B`・`--allow A B --force <url>`・`--allow A B -- <url>` が rc=2 で断られることと、そのときの文をテストで固定する (`SMBCLIURLValidationTests` と同じく、`parseAsRoot` から見る)
- [ ] help に「ACE ごとに option を繰り返す」と書く
- [ ] [docs/api-stability.md](../docs/api-stability.md) の「Breaking changes」に 1 行足す

案 2:

- [ ] `setacl --help` の `USAGE:` とエラーの `Usage:` が、URL を先に書く形であることを、テストで固定する。並びのテストだけでは、直ったかを見分けられない (URL を先に書いた打ち方は、今も通る)

## 見つけた経緯

[0339](done/0339-refactor-move-smb-commands-to-their-own-file.md) の作業で、`smbcli` のコマンドを Samba の container へ順に打って確かめていたときに当たった (2026-12-23)。0339 の範囲の外なので報告だけにし、2026-12-26 にユーザーの指示で起こした。

## 進捗

- 2026-12-26: 起票。直していない。opus の反証レビューを 1 回通した。断る並び・原因・「2 つだけ」・「取り違えて書くことは無い」は崩れず、受け入れ条件・残る形・224 の決定・案ごとの差を足した
