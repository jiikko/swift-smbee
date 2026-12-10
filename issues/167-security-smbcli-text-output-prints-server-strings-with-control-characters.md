# 167 security: smbcli のテキスト出力がサーバ由来の文字列を制御文字のまま端末へ出す

起票日: 2026-12-05
関連: [154](done/154-bug-recursive-action-path-mixes-local-and-remote-paths.md), [144](144-refactor-smb-name-component-validation-rules-diverge.md), [169](done/169-chore-security-audit-low-findings-and-rejections.md)

## 概要

security 監査 (2026-12-05。forge Minimum+) の発見 (3 体が一致。重要度は low)。
`smbcli` の JSON でない出力は、サーバが返した名前を `print` へそのまま渡す。名前に ESC (0x1B)・OSC・改行・CR が入っていると端末がそれを解釈する。

該当 (`Sources/smbcli/SMBCLI.swift` と `BatchCommands.swift`。行番号ではなく出力の種類で挙げる):

- `ls` の行 (`"\(kind) \(entry.fileSize) \(entry.name)"`)
- `watch` の行 (`change.name`)
- `shares` の行 (`share.name`)
- `dfs` の referral の行 (向き先のパス)
- reparse point の表示 (`substituteName` / print name)
- `df` の `label:` (`info.volumeLabel`) と `filesystem:` (`info.filesystemName`)
- `getacl` の SID の表示 (`formatSID` が出す LSARPC で解決した名前)
- 再帰の操作の行 (`recursiveActionLine` の `action.path`)
- batch の行 (`batchActionLine` の `source` / `destination`)

ここに挙げたのは監査が見つけた箇所で、`print(` の全数ではない (`SMBCLI.swift` だけで `print(` は数十ある)。着手時に、サーバ由来の値を
出す `print` を全部数えてから直す (`SMBCLI.swift` の `print(` は 66 件。反証レビューの数え)。エラーメッセージに入るサーバ由来の文字列 (stderr) も同じ扱いにするかを決める。

## 発火条件

- 悪意のあるサーバ、または share に書き込める別の利用者が、制御文字を含む名前のファイルを置く (SMB の名前は UTF-16 で、C0 の制御文字を
  サーバが断るかはサーバ次第。Samba が ESC を含む名前を受け付けるかは未実測)
- 利用者が端末で `smbcli ls` などを打つ。端末のタイトルの書き換え・行の上書きによる表示の偽装 (別のファイル名に見せる)・改行による偽の行の
  差し込みが起きうる。端末によっては OSC でクリップボードへ書ける
- 出力をパイプで別のコマンドへ渡す利用者には、改行を含む名前が 2 行に割れて届く

## 対応方針

- 表示用に制御文字 (C0・DEL・C1・U+2028 / U+2029) を `\x1b` の形へ置き換える関数を `SMBCLIOutput` に 1 つ置き、サーバ由来の文字列を出す
  テキストの出力を全部通す。JSON の出力 (`JSONEncoder` と、`recursiveActionLine` などの `JSONSerialization`) は C0 の制御文字をエスケープする。
  DEL・C1 (U+009B の CSI など)・U+2028 / U+2029 をエスケープするかは未実測で、`--json` を端末へ出したときに安全とは言い切れない。実測してから JSON の側の扱いを決める
- 置き換えは表示のための派生の値に留め、パスの同一性・ローカルのパスの組み立てには使わない
  (`survey-receiver-guards-before-passing-new-values.md` の「表示のための正規化を identity に使わない」)
- 判断が要る点: テキストの出力をパイプで受けて名前を使っている利用者には、制御文字を含む名前が元の bytes でなくなる。
  「端末 (isatty) のときだけ置き換える」か「常に置き換える (機械で読むなら `--json`)」かを決める。推奨は後者 (出力が端末かどうかで変わらない)
- 再発防止: `smbcli` の中で `SMBCLIOutput` の外から `print` を呼ぶ形を SwiftLint の custom rule で止められるかを検討する (誤検出の数を先に数える)

## テスト

- unit: ESC・改行・CR・C1 を含む名前を返す台本で、`ls` / `watch` / `shares` / 再帰の行 / batch の行の出力に生の制御文字が無いこと。
  JSON の出力は decode すると元の文字列に戻ること
- production の wire は変えないので smoke は要らない

## ユーザー決定 (2026-12-06)

- 常に置き換える: 出力が端末かパイプかで変えない。機械で読む利用者は `--json` を使う (JSON の側の DEL・C1・U+2028 / U+2029 の扱いは実測してから決める)
