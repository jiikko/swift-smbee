# 227 (ux): smbcli の --progress の行が、error・JSON の行と同じ行に混ざる

起票日: 2026-12-05

## 概要

`smbcli` の `--progress` は、stderr に `\r` で同じ行を書き直す。行を確定させる改行は `TransferProgressWriter.finish()` が出すが、転送が失敗した経路では呼ばれない。error の文は、進捗の行の続きに出る。
1 ファイルの `get` では、`finish()` が照合と成功の JSON の出力より後にある。

ux 監査 (2026-12-05。forge Minimum+) の発見。3 体が独立に報告した。**実行では確かめていない** (コードの読み合わせ。失敗する転送を起こすにはサーバが要る)。

## 詳細

### 該当箇所

- `Sources/smbcli/SMBCLI.swift` の `TransferProgressWriter`: `emit` は `"\r<進捗>    "` を stderr に書き、`finish()` は 1 度でも `emit` していれば `"\n"` を書く
- `Get.run`・`Put.run` (それぞれ再帰と 1 ファイルの 2 か所)、`BatchCommands.swift` の `MGet.run`・`MPut.run`: `finish()` は転送の呼び出しの後に、ふつうの文として置かれている (`defer` ではない)。転送が throw すると通らない (`finish()` の呼び出しは 6 か所。`grep -n 'finish()' Sources/smbcli/*.swift`)。`Copy` に `--progress` は無い
- `Get.run` の 1 ファイルの経路: 転送 → `verifyTransfer` → 成功の JSON を `print` → `finish()` の順。照合が失敗すると `finish()` を通らない
- 再帰の転送では、進捗の行にファイルの名前も件数も無い。action の行 (`writeRecursiveAction`) は stdout に出るので、進捗 (stderr) とは別の stream。ファイルや pipe に取れば混ざらず、stdout の NDJSON も壊れない。混ざって見えるのは、両方が同じ端末に出るときだけ
- `printError` は、先に改行を出さない (反証レビューが読んだ)

### 発火条件

`smbcli get --progress …` の転送が途中で失敗する (接続が切れる・timeout)。stderr は `\r 45% …    Error: …` のように 1 行になる。端末では error の文が進捗の残りに重なり、stderr をファイルに取ると 1 行に繋がる。
`--json --progress` では、stderr の error の JSON の前に進捗の文字が付き、その行を JSON として読めない。

## 対応方針

1. 進捗の行を確定させる処理を、経路によらず通す (`defer` か、進捗を持つ scope を 1 つの関数にする)。error を出す前に必ず改行が出る形にする。1 ファイルの `get`・`put` では、照合と JSON の出力より前に確定させる
2. stderr が端末でないときは `\r` を使わない (行ごとに出すか、出さない) かを決める
3. 再帰の進捗にファイルの名前を出すか・完了の要約を出すかは、見た目の決定。候補を端末に出した見本で並べて選んでもらってから入れる ([229](229-chore-ux-audit-low-findings-and-rejections.md) の記録 6 と一緒に)
4. テスト: stderr の書き込み先を差し替え、転送が失敗する経路で、error の行が改行の後から始まることを見る。`finish()` を呼ばない形に戻す変異で赤になること

`Sources/smbcli` だけの変更。`make test` を回す。

## 関連

- [221-bug-smbcli-argument-errors-print-commanderror-dump-without-usage.md](done/221-bug-smbcli-argument-errors-print-commanderror-dump-without-usage.md): error の出力を 1 つの関数にする作業
- [173-bug-smbcli-transfers-leave-temp-files-on-ctrl-c.md](done/173-bug-smbcli-transfers-leave-temp-files-on-ctrl-c.md): 中断の経路の後始末

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

P1 は無し。P2 2 件を反映した: `Copy.run` に進捗は無い。action の行は stdout で、進捗とは別の stream (未確認と書いた点を埋めた)。
崩せなかった主張: `finish()` がどれも `defer` でないこと、1 ファイルの get・put の順 (転送 → 照合 → JSON → finish)、`printError` が先に改行を出さないこと。

## 進捗

- [x] 失敗の経路で行を確定させる: [253](done/253-bug-local-cleanup-failures-leave-files-without-warning.md) の commit「fix(cli): 進捗の行が開いている間に出す Warning / Error の行を、新しい行から始める (issue 253)」で済んだ (2026-12-09 に確かめた)。`SMBCLIStandardError` が stderr の唯一の書き手で、進捗の行が開いていれば改行を付けて 1 回で書く。各コマンドは `defer { progressWriter?.finish() }` を持ち、1 ファイルの get・put は照合と成功の JSON の前に `finish()` する。方針 4 のテストは `SMBCLIStandardErrorTests` (開いた行の後の書き込みが改行から始まる・finish の後の進捗を捨てる・複数 thread)
- [x] 端末でない stderr の扱いの決定: 253 の決定で「`isatty` で分けない」(テストできない枝が残る)。`\r` はファイルにも出るが、error の行は改行から始まる
- [x] 再帰の進捗の見た目 (2026-12-09、ユーザーが見本の案 C (最後に要約) を「おすすめで」と選んだ): `get -r`・`put -r`・`cp -r`・`rm -r` の text の出力は、最後に mget・mput と同じ形の要約 (`downloaded: 3, skipped: 1`・`--dry-run` では `planned: 3`) を stdout に 1 行出す。`--json` では出さない (記録は action の行と成功の object)。`--dry-run` の text の行は `would download …` (skip はそのまま。JSON の形は変えない)。mget・mput の `--dry-run` の行も同じにした。見本の要約の形 (`downloaded 3 files (4.0 MiB) in 0.7 s`) は採らず、既にある mget の形に揃えた (byte 数と時間は、再帰の API が全体の量を返さないので出せない)
  - 案 C の「進捗の行を要約で置き換える」は採らなかった: 反証レビュー (opus の read-only 1 体) の P2。stdout と stderr を 1 つのログ (`>run.log 2>&1`・`2>&1 | tee`) に取ると、`fstat` で同じ file と見えて空白で消す枝に入り、要約が進捗の文字と同じ物理行に繋がる (`grep '^downloaded:'` が外れる)。端末とファイルを分けるには `isatty` が要り、253 はそれを採らないと決めている。進捗の行を改行で閉じ (action の行と同じ扱い)、その下に要約を出す
  - レビューの P3 (直した): 要約が `--verify` の照合の前に出て、照合が失敗した run でも成功のように読めた → 照合の後に出す
  - P3 (受容): 再帰の失敗 (`--continue-on-error` で 1 件でも失敗) と中断では要約を出さない (error だけ。throw する経路は全部そう)。`put -r`・`cp -r` の `--skip-existing` は既にあるディレクトリを 1 件の skip として出すので、`skipped` が mget (ファイルの数) と違う単位を含む。ライブラリの action の粒度の話で、要るなら別に起こす
  - P3 (受容): `RecursiveActionTally.writeSummary` の呼び出し (`rm` は `-r` のときだけ・`--json` で出さない) は、端末の stdout を差し替えるテストが無く、配線は読み合わせだけ。崩せなかった主張: lock の順・action と要約の順・数え方 (mkdir は数えない・resume は download)・JSON の形・古い text を読む script (bin/e2e は JSON か捨てる)
  - テスト: `testDryRunTextLinesSayWouldAndTheJSONKeepsItsShape`・`testRecursiveCommandsCloseWithTheSameSummaryLineAsMgetAndMput`。変異: `would ` を外す → 1 本が赤 (Linux container)
- 2026-12-06: 173 は done (smbcli の Ctrl-C で転送を取り消し、一時ファイルを片付けて SIGINT で終わる)。この issue の残りは継続

- 2026-12-09: 221 は done。終了コードと stderr の文は `cliFailureReport(_:jsonOutput:showsUsage:)` (`Sources/smbcli/SMBCLI.swift`) が決める (継続)。
- [x] CI (2026-12-09): `bin/ci/verify-agent-push 935715d` rc=0 (777e509 を含む tip。Test・E2E・Performance・Issues が success、gate は PASS。Test run 48264439913)
