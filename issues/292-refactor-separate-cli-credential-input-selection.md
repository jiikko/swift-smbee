# 292 (refactor): CLI の資格情報の選択を標準入力と端末から分ける

起票日: 2026-12-17

対象: `master` の `d4a3f97e43a9e573488bf4b35b3830e5f2cc9766`。

## 現状と影響

`SMBCLI.swift` の `makeCredential` と `readPassword` は、どの資格情報を採るかと、stdin の EOF を待つ・端末で入力を促すといった副作用を同じ経路で決めている。たとえば URL にパスワードがあれば `--password-stdin` があっても読み取らず、NT hash の形式不正と入力の競合が同時にあれば、既存の順では形式不正を先に返す。入力源を触る際に、この順序まで変わっていないかを個別に検査しづらい。現在の認証が誤るという報告ではない。

[136](done/136-chore-responsibility-audit-low-findings-and-rejections.md) の CLI の資格情報を切り出す提案を扱う。[063](pending/063-api-credential-password-deprecation.md) の公開資格情報の型・秘密の寿命は扱わない。

## 修正案

- CLI 内で、与えられた入力だけで資格情報を確定できるか、暗黙匿名接続の案内が必要か、stdin または対話端末から読む必要があるかを先に決める。端末確認と実際の読み取りは最後の実行部分だけに残す。
- URL / stdin / 環境 / 端末の優先順、明示・暗黙の匿名、NT hash の検証と排他の順、既存エラーと案内を維持する。ライブラリ公開 API や認証通信は変えない。

## 完了条件

- 合成入力で優先順とエラーの先勝ちを固定する。実コマンド入口で、拒否が stdin を待たず、後続の認証通信へ進まないことを確認する。
- 元の URL・環境・stdin・匿名の入口検証、unit、strict lint、analyzer を通す。実アカウント・実 NAS は使わない。

## 対応記録

`SMBCLIAuthenticationTests`、`SMBCLIHelperTests`、`SMBCLIWaitingNoticeTests` の macOS 対象57件が通過。URLパスワードとCLI hashの優先順、環境パスワードの保持、開いたままの stdin を待たずに実 `smbcli shares` が hash 形式エラーを返すことを合成データで確認した。公開資格情報の型、認証通信、端末への問い合わせ内容は変更しない。

## PR #25 の反証レビュー (2026-12-17、Fable 1 体、読み取りだけ)

P1・P2 なし。パスワードを探す順 (URL > `--password-stdin` > `SMB_PASSWORD` > 端末のプロンプト)・端末でないときの誤り・NT hash の順は前と同じ。branch の 1 本目の commit の件名が別の issue の番号「(289)」だったので、squash で PR の題 (292) の件名にして merge した。記録だけの P3:
- stdin と `SMB_PASSWORD` の順を入れ替えても、どのテストも落ちない。stdin の CR/LF の除去と、端末でないときの「Set SMB_PASSWORD...」の経路にもテストが無い (pipe を渡す subprocess のテストで足せる)。完了条件の「合成入力で優先順を固定」は一部だけ。
- `testURLPasswordWinsOverStdinAndTheEnvironment` には待ちの上限が無い。順が stdin 先に退行すると、CI では空の stdin で赤になるが、開発者の端末ではテストの runner の stdin を読んで止まる (推論。未確認)。
- SMBCLI.swift から「資格情報と転送の照合が同じファイルにある。次に触るとき分ける (issue 136)」のコメントが消えた。照合の半分は今も当てはまる。
- doc comment 「Selection alone never checks...」が `selectCredential` ではなく `private enum CredentialSelection` に付いている。

## PR #25 の反証レビューの P3 の対応 (2026-12-18)

- 優先順をテストで固定: `selectCredential` と `PasswordInput` を internal にし、テストが選択だけを呼ぶ (読み取りを伴わない)。
  `testStdinWinsOverTheEnvironmentPasswordAndTheEnvironmentOverTheTerminal` が stdin > `SMB_PASSWORD` > 端末を見る。
  `testURLPasswordWinsOverStdinAndTheEnvironment` も選択を見る形にしたので、順が退行しても runner の stdin を読んで止まらない。
- stdin の CR/LF の除去: 整形を `standardInputPassword(_:)` に切り出し、`testAPasswordFromStdinLosesOnlyItsLineBreaks` が改行だけを落とし空白を残すことと、UTF-8 でない入力の断りを見る。
- 端末でないときの案内: `testSharesWithoutATerminalOrAPasswordSaysWhereToPutThePassword` が実の `smbcli shares` に pipe の stdin を渡し、
  usage の終了コードと「Set SMB_PASSWORD...」の文、サーバへ request が届かないことを見る。
- SMBCLI.swift の照合の節に「転送の照合はこのファイルに残る。次に触るとき分ける (issue 136)」のコメントを戻した (資格情報の側は 292 で移した、と添えた)。
- doc comment 「Selection alone never checks...」を `selectCredential` に付け替えた。
- 変異で red を確認: stdin と `SMB_PASSWORD` の順を入れ替える・除去を `.whitespacesAndNewlines` にする・端末でなくてもプロンプトを出す (3 本)。

## 上の対応の反証レビュー (2026-12-18、opus 1 体、読み取りだけ)

P1 なし。直した P2: `--password-stdin` に pipe で渡したパスワードを読んで使う経路にテストが無く、`makeCredential` が読み先を無視して端末を見る退行が緑だった。
`testSharesReadsAPipedPasswordAndGoesOnToTheServer` (実の `smbcli shares` に `pass\r\n` を流し、サーバへ request が届くことを見る) を足した (その変異で red)。
直した P3: `standardInputPassword` のコメントを「両端の改行」に直した (先頭の CR/LF も落とす。挙動は前から同じ)。
記録だけ: 読んだパスワードを `standardInputPassword` で整形しない退行 (改行つきのパスワードで NTLM を組む) は、実の経路のテストからは見えない (サーバが NTLM の中身を確かめないため)。整形そのものは unit のテストが見る。
subprocess のテストの上限は 10 秒で、遅い runner では偽の赤になりうる (偽の緑にはならない)。
