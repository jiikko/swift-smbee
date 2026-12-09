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
- `ValidationError` は ArgumentParser の型なので、`exit(with:)` は `.validationFailure` の枝 (usage = 2) に入る。`run()` から投げた `ValidationError` は説明の文を持つので、text は `Error: size verification failed: …` と読める形で出る ([221](done/221-bug-smbcli-argument-errors-print-commanderror-dump-without-usage.md) の形にはならない)。JSON では `category: usage`・`exitCode: 2` になる (反証レビューがコードから導いた。実測はしていない)
- 文に、どのファイルで不一致だったかが入らない (再帰の転送では、どれが壊れたか分からない)
- `Sources/smbcli` の `ValidationError(` は 35 か所。うち、引数の誤りではないもの (照合の不一致・内部の前提の違反) がいくつあるかは数えていない

### 発火条件

- A: `smb://` で始まらない URL、share の無い URL、port が数値でない URL、`.`・`..` を含むパス
- B: `get`・`put`・`cp` に `--verify size` か `--verify hash` を付け、転送の後の照合が一致しない (転送の途中でファイルが書き換わった・転送が壊れた)

## 対応方針

1. **分類の関数を 1 つ置く**: `Error -> (終了コード, category, text, usage を出すか)` を返す、`Foundation.exit` を呼ばない関数にする。error の型ごとの表のテストで固定する。[139](done/139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md) が求める (code, category) の関数と、[221](done/221-bug-smbcli-argument-errors-print-commanderror-dump-without-usage.md) の 3 と同じ関数にする
2. **A**: `SMBCodecError` を型で一律に usage へ写さない (`SMBCodecError` は wire の decode の失敗でも投げられるので、サーバの応答の不整合が usage になる)。URL の解析が専用の error を投げるようにするか (公開 API の変更。`docs/api-stability.md` と照らす)、CLI で URL を `ExpressibleByArgument` の型にして解析の段で断る。各コマンドの `run()` に catch を足す形は、入口の数だけ漏れるので採らない。文に URL を出すなら userinfo を伏せる (password が入りうる。[169](169-chore-security-audit-low-findings-and-rejections.md))
3. **B**: 照合の不一致の error の型を CLI に置き (パス・local の値・remote の値・mode を持つ)、終了コードを usage 以外にする。1 にするか新しい番号を足すかは、利用者に見える変更なのでユーザー判断。再帰の照合を、最初の 1 件で止めるか全件を照合して一覧で出すかも決めて help に書く
4. A・B とも終了コードが変わるので、`docs/smbcli-exit-codes.md` を同じ commit で直す
5. 再発防止: `run()` の中から `ValidationError` を投げる形を lint で止められるかを検討する (`validate()` の中は許す)

`Sources/smbcli` と URL の解析の変更で、wire は変わらない。`make test` を回す。URL の解析を変えるなら、smoke の script が URL の誤りの終了コードを読んでいないかを先に grep する。

## 関連

- [139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md](done/139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md)
- [221-bug-smbcli-argument-errors-print-commanderror-dump-without-usage.md](done/221-bug-smbcli-argument-errors-print-commanderror-dump-without-usage.md)
- [203-perf-smbcli-verify-and-parent-creation-repeat-connections-and-creates.md](203-perf-smbcli-verify-and-parent-creation-repeat-connections-and-creates.md): `--verify` の接続の回数
- [130-design-cli-only-types-in-library-public-api.md](130-design-cli-only-types-in-library-public-api.md): `SMBCLIExitCode` がライブラリにある件

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

P1 は無し。P2 2 件を反映した: URL の解析の throw は 12 か所 (10 と書いていた)、`docs/smbcli-exit-codes.md` の 2 の行は `ValidationError` を名指ししている。verify の関数の内訳と、`run()` から投げた `ValidationError` の表示を埋めた。
崩せなかった主張: A の経路 (最後の枝で exit 1)、`ValidationError(` が 35 か所、照合の不一致の文にパスが無いこと。

## 進捗

- [ ] 分類の関数と表のテスト
- [ ] A: URL の誤り
- [ ] B: 照合の不一致 (終了コードはユーザー判断)
- 139 で継続 (2026-12-06): 分類の関数は `cliErrorOutcome(_:)` が (終了コード, category) を返す形で入った (`exit(with:)` と JSON が読む)。text と usage を出すかはまだ含まない

- 2026-12-09: 221 は done。終了コードと stderr の文は `cliFailureReport(_:jsonOutput:showsUsage:)` (`Sources/smbcli/SMBCLI.swift`) が決める (継続)。
