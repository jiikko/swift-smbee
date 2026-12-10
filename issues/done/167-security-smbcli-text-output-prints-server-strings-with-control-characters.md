# 167 security: smbcli のテキスト出力がサーバ由来の文字列を制御文字のまま端末へ出す

起票日: 2026-12-05
関連: [154](154-bug-recursive-action-path-mixes-local-and-remote-paths.md), [144](../144-refactor-smb-name-component-validation-rules-diverge.md), [169](169-chore-security-audit-low-findings-and-rejections.md)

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

## 進捗

- [x] 2026-12-10 に実装した。commit:
  - `fix(security): smbcli の stdout と stderr で端末の制御文字を \uXXXX に置き換える (issue 167)`
  - `fix(security): stderr のエラーと warning でも、サーバの名前の改行を置き換える (issue 167 の反証レビュー)`
  - `test: --json のエラーが stderr で制御文字を置き換えられることを確かめる (issue 167 の反証レビュー 2 周目)`
- 実測 (macOS と Linux で同じ): `JSONEncoder` と `JSONSerialization` は C0 をエスケープするが、DEL・C1・U+2028 / U+2029・双方向の制御は生で出す
- 入れた形:
  - `SMBCLIOutput.terminalSafeLine` (改行も置き換える) と `terminalSafeText` (構造の `\n` だけ残す)。置き換える文字は C0・DEL・C1・U+2028 / U+2029・
    双方向の制御 (U+202A〜202E・U+2066〜2069)
  - 書き方は方針の `\x1b` から `\uXXXX` に変えた: JSON の中でも正しいエスケープになり、parse すると元の文字列に戻る (JSON の側の扱いはこれで決めた)
  - stdout は全部 `SMBCLIStandardError` を通す: `printLine` (1 行)・`printJSON` (JSON)・`writeData` (`cat` の中身。そのまま)。`print` を 68 か所置き換えた
  - stderr: エラーの文は `cliErrorLines` で行の配列として組み、テキストでは各行を `terminalSafeLine` に通す (JSON の `error` は元の文字列)。
    1 行の stderr (warning・mget / mput の名前) は `writeStandardErrorLine`。progress の行も置き換える
  - SwiftLint custom rule `smbcli_stdout_through_shared_writer` (`print(`・`Swift.print(`・`FileHandle.standardOutput`。fixture つき)。今の smbcli で誤検出は 0 件
  - `docs/smbcli-json.md` に、テキスト出力の置き換えと、機械で読むなら `--json` を使うことを書いた
- 変異 (Linux。どれも狙ったテストが赤): e1 `terminalSafeLine` がそのまま返す / e2 C1 を範囲から外す / e3 stderr の `write` が置き換えない /
  e4 `cliErrorText` を 1 本の文字列に戻す / e5 `writeErrorLine` が置き換えない
- unit 全体 (Linux): 1244 本・skipped 32・失敗 0。`make lint`・`make test-lint-rules`・macOS の `swift build` も通った。wire は変えていないので smoke は不要
- テストの範囲: 書き手 (`SMBCLIStandardError`) とエラーの文の単体で確かめた。方針の「`ls` / `watch` / `shares` / 再帰 / batch の台本を通す」テストは書いていない
  (どの出力も同じ書き手を通り、迂回は lint が止める)。出力の経路を書き手の外へ増やす変更が来たら足す
- 反証レビュー (opus) 2 周:
  - 1 周目 P2: stderr の `write` は構造の `\n` を残すので、エラーの文に入るサーバの path の改行が偽の行を足せた → 2 つ目の commit で直した
  - 2 周目 P2: 1 周目の直しで `write` の置き換えを見るテストが無くなった → 3 つ目の commit で直した
  - 残すもの (P3):
    - `\` は置き換えないので、文字の `\u001b` と ESC が同じに見える。SMB の名前に `\` は入らないが、reparse の target・DFS の target・SID の名前 (`DOMAIN\user`) では起きうる。
      影響は表示の取り違えで、端末は動かない。直すなら `\` を `\\` にする (出力の形が変わる)
    - ゼロ幅の文字・書字方向のマーク (U+200B〜200F・U+2060〜2064・U+FEFF・U+061C) とタグ文字は置き換えない。端末を動かさず、同じ形に見える名前は
      制御文字の置き換えでは原理的に閉じない
    - 続きの行の先頭はサーバの path なので、`Error: disk full` のような名前の path は本物の診断に似た行になる (改行は要らない)
    - lint が見ない形: `debugPrint`・`dump`・`let h: FileHandle = .standardOutput`・`writeStandardError("…\(x)\n")` に戻す変更 (5 か所の
      `writeStandardErrorLine` の呼び出しはテストが無い)。直すなら `writeStandardError` に渡せる値を失敗の報告だけに絞る
    - ライブラリ自身の診断 (`--debug`・`--trace-wire`・`SMBEE_DEBUG`・`SMBEE_PERF`) は置き換えない (docs に書いた)。吸収した error の文にサーバの path が入るかは未確認
    - stdout が stdio のバッファから 1 行ごとの `write(2)` になった。大きな `ls` をパイプへ出すときの所要は未実測。再提起するなら実測を添える
