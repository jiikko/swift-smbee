# 224 (bug): smbcli の終了コードで、URL の形の誤りが 1、--verify の不一致が 2 (usage) になる

起票日: 2026-12-05

## 概要

`smbcli` の終了コードに、逆向きの誤分類が 2 つある。

- URL の形の誤り (利用者の入力の誤り) が、usage (2) ではなく other (1) になる
- `--verify` の照合の不一致 (転送の結果の失敗) が、other ではなく usage (2) になる。script が 2 を「引数を直せ」と読むと、壊れた転送を見逃す

根は、error から終了コード・text・JSON を決める判断が `exit(with:)`・`printError`・`errorJSONString`・`SMBCLIExitCode` に散っていて、error の型だけで枝を選んでいること。

ux 監査 (2026-12-05。forge Minimum+) の発見。

## 詳細

### A. URL の形の誤りが exit 1

- `Sources/SMBee/SMBProbe.swift` の `SMBURLParser` (`parseReadURL`・`parseServerURL` ほか): 形の誤りを `SMBCodecError.invalidValue(…)` で投げる (12 か所。`grep -c 'throw SMBCodecError' Sources/SMBee/SMBProbe.swift`)。`SMBShareName.init`・`SMBPath.normalize` も `SMBCodecError` を投げる
- `Sources/smbcli/SMBCLI.swift` の `SMBCLIMain.exit(with:)`: `SMBCodecError` は ArgumentParser の誤りでも `SMBError` でもないので、最後の枝 (other = 1) に落ちる
- 実測 (2026-12-05。`.build/debug/smbcli`): `smbcli stat 'http://x'` は rc 1、stderr は `Error: invalidValue("expected smb://[user@]host[:port]/share[/path]")`
- `docs/smbcli-exit-codes.md` は 1 を「uncategorized non-usage errors」と書いている。URL の誤りがどちらかは書いていない。2 の行は「ArgumentParser validation and parse failures, including `ValidationError`」で、B の今の exit 2 は文書どおりの挙動 (B を直すときは、この行を書き換える)

### B. --verify の不一致が exit 2

- `Sources/smbcli/SMBCLI.swift` の `verifyDownloadedSize`・`verifyUploadedSize`: `throw ValidationError("size verification failed: remote=… local=…")`。`verifyLocalRemoteHash`・`verifyRemoteCopyPair` も直接投げる。`verifyRecursiveDownloads`・`verifyRecursiveUploads`・`verifyRecursiveCopies` は、それらを通して間接に投げる (反証レビューが読んだ)。`localFileSize` の「local file size unavailable」も、引数の誤りでない `ValidationError`
- `ValidationError` は ArgumentParser の型なので、`exit(with:)` は `.validationFailure` の枝 (usage = 2) に入る。`run()` から投げた `ValidationError` は説明の文を持つので、text は `Error: size verification failed: …` と読める形で出る ([221](221-bug-smbcli-argument-errors-print-commanderror-dump-without-usage.md) の形にはならない)。JSON では `category: usage`・`exitCode: 2` になる (反証レビューがコードから導いた。実測はしていない)
- 文に、どのファイルで不一致だったかが入らない (再帰の転送では、どれが壊れたか分からない)
- `Sources/smbcli` の `ValidationError(` は 35 か所。うち、引数の誤りではないもの (照合の不一致・内部の前提の違反) がいくつあるかは数えていない

### 発火条件

- A: `smb://` で始まらない URL、share の無い URL、port が数値でない URL、`.`・`..` を含むパス
- B: `get`・`put`・`cp` に `--verify size` か `--verify hash` を付け、転送の後の照合が一致しない (転送の途中でファイルが書き換わった・転送が壊れた)

## 対応方針

1. **分類の関数を 1 つ置く**: `Error -> (終了コード, category, text, usage を出すか)` を返す、`Foundation.exit` を呼ばない関数にする。error の型ごとの表のテストで固定する。[139](139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md) が求める (code, category) の関数と、[221](221-bug-smbcli-argument-errors-print-commanderror-dump-without-usage.md) の 3 と同じ関数にする
2. **A**: `SMBCodecError` を型で一律に usage へ写さない (`SMBCodecError` は wire の decode の失敗でも投げられるので、サーバの応答の不整合が usage になる)。URL の解析が専用の error を投げるようにするか (公開 API の変更。`docs/api-stability.md` と照らす)、CLI で URL を `ExpressibleByArgument` の型にして解析の段で断る。各コマンドの `run()` に catch を足す形は、入口の数だけ漏れるので採らない。文に URL を出すなら userinfo を伏せる (password が入りうる。[169](../169-chore-security-audit-low-findings-and-rejections.md))
3. **B**: 照合の不一致の error の型を CLI に置き (パス・local の値・remote の値・mode を持つ)、終了コードを usage 以外にする。1 にするか新しい番号を足すかは、利用者に見える変更なのでユーザー判断。再帰の照合を、最初の 1 件で止めるか全件を照合して一覧で出すかも決めて help に書く
4. A・B とも終了コードが変わるので、`docs/smbcli-exit-codes.md` を同じ commit で直す
5. 再発防止: `run()` の中から `ValidationError` を投げる形を lint で止められるかを検討する (`validate()` の中は許す)

`Sources/smbcli` と URL の解析の変更で、wire は変わらない。`make test` を回す。URL の解析を変えるなら、smoke の script が URL の誤りの終了コードを読んでいないかを先に grep する。

## 関連

- [139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md](139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md)
- [221-bug-smbcli-argument-errors-print-commanderror-dump-without-usage.md](221-bug-smbcli-argument-errors-print-commanderror-dump-without-usage.md)
- [203-perf-smbcli-verify-and-parent-creation-repeat-connections-and-creates.md](../203-perf-smbcli-verify-and-parent-creation-repeat-connections-and-creates.md): `--verify` の接続の回数
- [130-design-cli-only-types-in-library-public-api.md](../130-design-cli-only-types-in-library-public-api.md): `SMBCLIExitCode` がライブラリにある件

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

P1 は無し。P2 2 件を反映した: URL の解析の throw は 12 か所 (10 と書いていた)、`docs/smbcli-exit-codes.md` の 2 の行は `ValidationError` を名指ししている。verify の関数の内訳と、`run()` から投げた `ValidationError` の表示を埋めた。
崩せなかった主張: A の経路 (最後の枝で exit 1)、`ValidationError(` が 35 か所、照合の不一致の文にパスが無いこと。

## 進捗

- [x] 分類の関数と表のテスト: `cliErrorOutcome(_:)` (139) と `cliFailureReport(_:jsonOutput:showsUsage:)` (221) が 1 か所で決める。A・B はどちらもこの関数に枝を足さずに済んだ (A は解析の段の `ValidationError`、B は `SMBFailureKind` の unclassified)
- [x] A: URL の誤り (2026-12-09): `SMBCLIURLCommand` (`Sources/smbcli/SMBCLIURLValidation.swift`) の `validate()` が、コマンドの URL を解析の段で `SMBURLParser` に通し、`SMBCodecError` を `ValidationError("invalid SMB URL: <理由>")` に写す。exit 2・category usage で、221 のとおりそのコマンドの Usage が付く。文に URL を出さない (password が入りうる)。自分の `validate()` を持つ get・put・cp は `validateSMBURLs(_:)` を呼ぶ。ライブラリは変えていない (`SMBeePublicAPITests.testURLValidationExposesPublicCodecError` が `SMBCodecError` を固定している)
  - テスト `SMBCLIURLValidationTests`: 全サブコマンド (22) の全 URL の位置に、port の誤った URL (password つき) を入れ、exit 2・`Error: invalid SMB URL: `・`Usage: smbcli <名前>`・password が text にも JSON にも出ないことを見る。表のコマンドの集合が `SMBCLI.configuration.subcommands` と一致することも見る (コマンドを足すと赤)
  - 変異: get の `validate()` から呼び出しを外す → get の 2 行が赤 / `extension Cat: SMBCLIURLCommand` を外す → cat の 1 行が赤 (Linux container)
- [x] B: 照合の不一致 (2026-12-09): `SMBCLIVerificationFailure` (CLI の型。path と理由) を投げ、exit 1・category other。文はパスを名指す。`localFileSize` の「local file size unavailable」も同じ型にした (exit 2 でなくなる)。再帰の照合は `verifyEach`: `--continue-on-error` が無ければ最初の不一致で止め、あれば全部を照合して `recursiveOperationIncomplete` (パスごとに 1 行・exit 1) で終える。照合の不一致でない error (接続) はそこで止める。`--verify` の help と `docs/smbcli-exit-codes.md` を直した
  - テスト `SMBCLIVerificationFailureTests` (4 本)。変異: `verifyEach` の `where continueOnError` を外す → 止まるはずのテストが赤
  - 確かめていない: 実サーバでの不一致 (起こす手段が無い)。`verifyRecursive*` が `verifyEach` を通ることは型とコードの読み合わせだけ
- [x] 5 の lint (2026-12-09 に検討): 採らない。`run()` の中と `validate()` の中の `ValidationError(` を regex で分けられず (どちらも同じ型の中の関数)、`run()` から呼ぶ helper (`makeCredential` の資格情報の組み合わせ・`setacl requires …`) は引数の誤りなので exit 2 が正しい。再提起に要るのは、引数の誤りでない `ValidationError` が `run()` から新しく出た例
- 139 で継続 (2026-12-06): 分類の関数は `cliErrorOutcome(_:)` が (終了コード, category) を返す形で入った (`exit(with:)` と JSON が読む)。text と usage を出すかはまだ含まない

- 2026-12-09: 221 は done。終了コードと stderr の文は `cliFailureReport(_:jsonOutput:showsUsage:)` (`Sources/smbcli/SMBCLI.swift`) が決める (継続)。

## 判断 (2026-12-09)

ユーザー許可 (2026-12-06) によりレビューの上で推奨を採った。opus の read-only サブエージェント 1 体に、推奨が誤りだという前提で反証させた。

- B の終了コード: 新しい番号を足さず 1 (other)。新しい番号はライブラリの公開の `SMBCLIExitCode` に定数を足すことになる (130 が既に問題にしている)。JSON の category も `other` のまま: 推奨の段では `verification` を足す案だったが、レビューが `docs/smbcli-json.md` の category の一覧 (`smb`・`usage`・`interrupted`・`other`) は閉じた一覧で、足すと契約の変更になると指摘したので採らなかった
- B の再帰: レビューの指摘で「最初の不一致で止める」を `--continue-on-error` のときだけ全部を照合する形に改めた (flag を渡した利用者に、途中で止まる挙動を help で約束しない)
- A: 推奨の段では `run()` の中で呼ぶ wrapper だったが、レビューが「`run()` から投げると 221 の形では Usage が付かず、他の引数の誤りと揃わない」と指摘したので、解析の段 (`validate()`) で検査する形にした。`ExpressibleByArgument` は ArgumentParser の文が引数の値 (password を含む URL) を出すので採らない。`parseProbeURL` は使われていないので wrapper を作らない

## 反証レビュー (2026-12-09、opus の read-only サブエージェント 1 体)

P1・P2 は無し。崩せなかった主張: 全サブコマンドで URL の検査が走る (protocol の extension の `validate()` が witness になり、自分の `validate()` を持つ get・put・cp は先に呼ぶ。`TransportOptions.validate` も今までどおり走る)・検査と `run()` が同じ parser を使う・理由の文に URL が入らない。
- P3 (直した): 照合の失敗でない error の例を、doc コメントに「開けない手元のファイル」も足した (`attributesOfItem` の CocoaError は `--continue-on-error` でもそこで止める)
- P3 (受容): `put -r --verify --continue-on-error` の一覧で、手元のサイズが読めなかった行だけが手元のパス、ほかは宛先の SMB のパスになる。理由の文 (`local file size unavailable`) で手元の行と分かり、手元のパスの方が直す手がかりになるので変えない

