# 221 (bug): smbcli の引数の誤りで、ArgumentParser の CommandError が型の中身のまま出て usage が出ない

起票日: 2026-12-05

## 概要

`smbcli` に渡す引数が足りない・範囲外のとき、stderr に `Error: CommandError(commandStack: [smbcli.SMBCLI, smbcli.Get], parserError: ArgumentParser.ParserError.noValue(forKey: source))` と、型の中身がそのまま出る。何が足りないかを人が読める文も、Usage の行も出ない。終了コード (2) は正しい。
`--json` を付けたときの error の欄にも、同じ文字列が入る。

ux 監査 (2026-12-05。forge Minimum+) の発見。3 体のうち 2 体が ArgumentParser のソースから推論し、起票の前に手元のバイナリで実測した。

## 詳細

### 実測 (2026-12-05。本体 checkout の `.build/debug/smbcli`、12-04 23:16 のビルド。stdin は `/dev/null`)

| 打ったもの | rc | stderr |
|---|---|---|
| `smbcli get` | 2 | `Error: CommandError(commandStack: [smbcli.SMBCLI, smbcli.Get], parserError: ArgumentParser.ParserError.noValue(forKey: source))` |
| `smbcli get --json` | 2 | `{"category":"usage","error":"CommandError(commandStack: …)","exitCode":2,"ok":false}` |
| `smbcli ls smb://127.0.0.1/s --operation-timeout 0` | 2 | `Error: CommandError(commandStack: [smbcli.SMBCLI, smbcli.List], parserError: ArgumentParser.ParserError.userValidationError(timeout values must be finite, greater than zero, and at most 7 days))` |

3 行目は `TransportOptions.validate` の範囲の検査で、文の本体は入っているが型の中身に包まれている (どの option が範囲外かも言わない。[229](../229-chore-ux-audit-low-findings-and-rejections.md) の記録 3)。

### 該当箇所

- `Sources/smbcli/SMBCLI.swift` の `SMBCLIMain.exit(with:)`: `SMBCLI.exitCode(for:)` が `.validationFailure` のとき `printError(error)` を呼ぶ
- 同じファイルの `printError`: text では `"Error: \(error)\n"` と、error を文字列補間する。ArgumentParser の `CommandError` は説明の文を自分では持たないので、型の中身が出る。ArgumentParser が用意している文 (`SMBCLI.message(for:)`・`SMBCLI.fullMessage(for:)`) を使っていない
- `printError` は `--json` かどうかを `CommandLine.arguments.contains("--json")` で決める。解析した結果ではなく argv の字面を見るので、位置引数の値が `--json` のとき (例: `--` の後ろ、`mget` のパターン) も JSON で出す。また、テストから JSON の経路を選べない (process の argv に依存する)

### 発火条件

必須の引数の不足、知らない option、型に合わない値、`validate()` が投げる誤り。`smbcli` の引数を誤るたびに出る。`--help` と、引数なしの `smbcli` (help を出して rc 0) は別の枝 (`parserExitCode.isSuccess`) を通るので影響しない。

## 対応方針

1. 解析の失敗 (`CommandError`) のとき、text では `SMBCLI.fullMessage(for:)` (誤りの文と Usage) を stderr に出す。JSON のときは error の欄に `SMBCLI.message(for:)` を入れる。`.validationFailure` の枝の全部を対象にしない: `run()` から投げた素の `ValidationError` (照合の不一致・`local file size unavailable`・`setacl requires …` など) も ArgumentParser は `.validationFailure` に数えるので、枝の全部に Usage を付けると、引数の誤りでない失敗にも Usage が出る。[224](224-bug-smbcli-url-errors-exit-1-and-verify-mismatch-exits-2.md) の B を先に直すか、`CommandError` だけを対象にする。出力の形を、直す前に実物で採る (ArgumentParser が返す文が何行で、Usage と help の案内をどこまで含むか)
2. `--json` かどうかは、解析できたコマンドの値から取る。解析に失敗したとき (コマンドの値が無い) に text で出す案は、`docs/smbcli-json.md` の冒頭の契約 (「`--json` を付けると、error は stderr に JSON の object で出る」) を書き換える変更になる (JSON を読む script は、引数を誤ったとき text を受け取る。同じ文書が求める形のテストと smoke の更新も対象)。ユーザー判断が要る。契約を変えないなら、argv を読む関数を 1 つに分け、位置引数の値を数えない形にする
3. error から (終了コード・text・JSON) を決める部分を、`Foundation.exit` を呼ばない関数に分け、`SMBCLI.parseAsRoot` が投げた error を渡すテストを置く: 出力が `CommandError(` を含まず、`Usage:` を含むこと。[224](224-bug-smbcli-url-errors-exit-1-and-verify-mismatch-exits-2.md) の分類の関数と同じ関数にする
4. `Sources/smbcli` だけの変更で wire は変わらないので、smoke は不要。`make test` を回す。smoke の script が usage の誤りの stderr を読んでいないかを、直す前に `bin/` と `test/` で grep する

## 関連

- [224-bug-smbcli-url-errors-exit-1-and-verify-mismatch-exits-2.md](224-bug-smbcli-url-errors-exit-1-and-verify-mismatch-exits-2.md): 同じ `exit(with:)` の分類
- [139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md](139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md): (code, category) を決める関数
- [229-chore-ux-audit-low-findings-and-rejections.md](../229-chore-ux-audit-low-findings-and-rejections.md)

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

P1 1 件を反映した: 方針 1 を `.validationFailure` の枝の全部に当てると、`run()` から投げた `ValidationError` にも Usage が付く。P2 1 件: 解析の失敗を text にする案は `docs/smbcli-json.md` の冒頭の契約と食い違う。
崩せなかった主張: 引数の誤りが通る枝と `.validationFailure` の条件、引数なしの `smbcli` と `--help` が別の枝を通ること、`CommandError` が説明の文を持たないこと、argv の `--json` の判定。

## 156 で済んだこと (2026-12-05)

156 の commit `fix(smbcli): parse 時の断りは ArgumentParser の包みでなく文言を出す (issue 156)` が、対応方針 1 の一部を済ませた:
`SMBCLI.exitCode(for:) == .validationFailure` のとき、text の stderr と JSON の `error` に `SMBCLI.message(for:)` の文言を出す (`cliErrorMessage`)。
`CommandError(commandStack: …)` の dump は出なくなった。`.validationFailure` の枝の全部が対象だが、出すのは `message(for:)` (誤りの文だけ) なので、
`run()` から投げた素の `ValidationError` にも Usage は付かない (対応方針 1 の懸念はこの形では起きない)。
JSON の契約は変えていない (`--json` の判定は argv のまま)。stderr の文は `cliErrorText` に切り出し、`SMBCLIHelperTests.testParseTimeValidationErrorsShowTheMessageNotTheParserWrapper` が固定する。

残り: 1 の Usage (`fullMessage(for:)` を `CommandError` のときだけ出す)、2 の `--json` の判定 (ユーザー判断)、3 の `Foundation.exit` を呼ばない関数への分割 (`exit(with:)` の終了コードの分類)。

## 進捗

- [x] 出力の形を実物で採って決める (2026-12-09。Linux container で `cliFailureReport` を通した実物): `smbcli get` は `Error: Missing expected argument '<source>'` / `Help:  <source>  …` / `Usage: smbcli get [<options>] <source> <destination>` / `  See 'smbcli get --help' for more information.`。未知の flag は Error・Usage・See の 3 行。`validate()` の誤り (`--operation-timeout 0`) は Error の文とそのコマンドの Usage。どれも root の `[SMBCLI]` は出ない
- [x] `exit(with:)` を分けてテストを置く (2026-12-09): stderr の文と終了コードを決める `cliFailureReport(_:jsonOutput:showsUsage:)` に分け、`exit(with:)` は書いて終えるだけにした。`main` は解析の失敗だけ `showsUsage: true` で、`run()` から投げた error には Usage を付けない
- [x] 2 の `--json` の判定 (判断 2026-12-06 のとおり): 解析に失敗したときだけ argv を読み (`smbcliJSONOutputRequested(in:)`。`--` の後ろは数えない)、解析できたら `--json` を持つコマンドの値 (`SMBCLIJSONOutputCommand`・`SMBCLIParsedCommand.jsonOutput`) を使う。Ctrl-C の知らせ (`SMBCLIInterruption`) も同じ値を受け取る
  - テスト (`SMBCLIHelperTests`): `testAParseErrorShowsTheMessageAndTheUsageOfTheCommand`・`testAnErrorFromRunGetsNoUsage`・`testTheJSONFormOfAParseErrorComesFromTheArgumentsBeforeTheSeparator`・`testTheJSONFormAfterParsingComesFromTheParsedFlag`・`testEveryCommandWithAJSONFlagReportsItsParsedValue` (help に `--json` が出るコマンドと protocol に適合するコマンドが一致する)
  - 変異 (Linux container): Usage の枝を外す → Usage のテストが 3 件赤 / `extension Get: SMBCLIJSONOutputCommand` を外す → 適合と解析した値のテストが赤 / argv の判定から `--` の扱いを外す → 区切りのテストが赤。戻して緑

## 判断 (2026-12-06)

ユーザー許可 (2026-12-06) により、opus の反証レビューの上で推奨を採った。

- 対応方針 2 は `docs/smbcli-json.md` の契約を変えない側を採る: 解析に失敗したときも `--json` を argv から読み、JSON で出す。argv を読む関数を 1 つに分け、`--` の後ろの値は数えない (`--include --json` は ArgumentParser が値として取らないので、位置引数の値が `--json` になるのは `--` の後ろだけ)
- 対応方針 1 の「`CommandError` だけを対象にする」は型では書けない (ArgumentParser 1.8.2 の `CommandError` は internal)。`main` の do / catch を 2 つに分け、`asyncParseAsRoot` が投げた error だけに Usage を付ける。`run()` から投げた素の `ValidationError` に `fullMessage` を使うと、root の `[SMBCLI]` の Usage が出る (`MessageInfo` が包む) ので使わない。解析に成功したときは、解析した `json` の値を使う
- 139 で継続 (2026-12-06): smbcli の (code, category) は `cliErrorOutcome(_:)` (`Sources/smbcli/SMBCLI.swift`) が決める。usage の誤り (`validationFailure`) は先頭で 2 / usage

## 反証レビュー (2026-12-09、opus の read-only サブエージェント 1 体。221・224・225・228 をまとめて)

- P3 (受容): `SMBCLIMain.main` の配線 (解析の段の呼び出しが `showsUsage: true`・実行の段が `false`、解析の後の `--json` を `command.jsonOutput` から取ること) はテストが無い。テストは `cliFailureReport` に引数を直接渡す。`main` は呼び出しが 1 か所ずつで、process を起こすテストを置く費用に見合わないので受容した。再提起するなら、`main` の 2 か所の引数を入れ替える退行が実際に起きた例を添える

