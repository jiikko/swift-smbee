# 229 (chore): ux 監査の low の発見・外した候補の記録

起票日: 2026-12-05

## 概要

ux 監査 (2026-12-05。forge Minimum+。swift-language-expert・architecture-reviewer・swiftui-test-expert の 3 体 + クロスレビュー) のうち、単独の issue にしなかったものの記録。対象は `Sources/smbcli` (2 ファイル) と、`Sources/SMBee` の公開の error・転送の API。監査は build・test を回していない。起票の前に、手元にあったバイナリ (`.build/debug/smbcli`) で引数の誤りの出力だけを実測した (221・224)。

全数: 統合の出力は high 2・medium 11・low 11・意見が割れた点 6・外した候補 5。

| 統合の出力 | 行き先 |
|---|---|
| high-1 (CommandError の表示)・low-9 (argv の `--json`)・medium-11 の argv の部分・割れた点 2 | [221](done/221-bug-smbcli-argument-errors-print-commanderror-dump-without-usage.md) |
| high-2 (error の説明)・割れた点 1・2・6 | [222](done/222-ux-public-errors-have-no-readable-description.md) |
| medium-1 (表に無い status)・割れた点 4 | [223](done/223-bug-unmapped-ntstatus-reported-as-unsupported.md) |
| medium-2 (URL の誤り)・medium-3 (`--verify`)・medium-10 (分類が散っている)・low-10 (表示のテストが無い)・割れた点 5 | [224](done/224-bug-smbcli-url-errors-exit-1-and-verify-mismatch-exits-2.md) |
| medium-4・medium-8 (`--resume`)・割れた点 3 | [225](done/225-bug-recursive-resume-overwrites-despite-no-overwrite.md) |
| medium-5 (上書きの向きと名前) | [226](done/226-ux-overwrite-default-and-flag-names-differ-by-entry.md) |
| medium-6 (進捗の行) | [227](done/227-ux-smbcli-progress-line-mixes-with-error-and-json-output.md) |
| medium-9 (user の無い URL)・medium-11 の環境の部分 | [228](done/228-ux-smbcli-url-without-user-silently-anonymous.md) |
| medium-7・low-1〜8 | この issue の記録 1〜9 |
| low-11 (全部が読み合わせ) | 各 issue に「実測していない」と書いた。221・224 の A は実測した |
| 外した候補 5 | この issue の「外した候補」 |

反証レビュー (2026-12-05。opus の read-only サブエージェント 1 体) は 221〜229 をまとめて見た。P1 は 2 件 (221 の方針 1 の範囲、228 が done/044 の決定に当たる) で、各 issue に反映した。226 は指摘なし。この issue への指摘は、外した候補 3 の一覧の漏れと番号の誤り (直した) と、記録 1 の未確認の点 (埋めた)。行き先の表に漏れと重複は無かった。

## 記録

### 1. --continue-on-error の部分失敗で、--json の error に失敗したパスが構造として入らない

- 該当: `Sources/smbcli/SMBCLI.swift` の `errorJSONString` と `SMBError.recursiveOperationIncomplete(failures:)`。text ではパスごとの行を出す (`printError`)。JSON の error の欄は `String(describing: error)` で、`recursiveOperationIncomplete(failures: [SMBee.SMBRecursiveFailure(path: …, message: …, …)])` の形の 1 つの文字列になる。パスと文は文字列の中にあるが、キーにはならない (反証レビューが読んだ)
- 進めるなら: error の object に `failures: [{path, message}]` を足す (キーを足すのは 0.x の互換の範囲)。[done/093](done/093-cli-json-recursive-output.md) の決定 (合図は error の object と終了コード) は変えない。`docs/smbcli-json.md` と形のテストを同じ commit で直す

### 2. mget・mput が 0 件のとき、--json でも summary を出さない

- 該当: `Sources/smbcli/BatchCommands.swift` の `MGet.run`・`MPut.run`。一致するファイルが無いと、stderr に `Warning: no files matched …` を出して return する。`writeBatchSummary` は通らない
- `docs/smbcli-json.md` は「項目ごとの object の後に、summary の object が 1 つ」と書いている。0 件のときの記述は無い
- 進めるなら: 0 件でも summary (count 0) を出す。0 件を失敗にするかは利用者に見える変更なので、ユーザー判断

### 3. TransportOptions.validate の文が、どの option が範囲外かを言わない

- 実測 (221 の表の 3 行目): 「timeout values must be finite, greater than zero, and at most 7 days」。`ByteRangeLock.validateOptions` は option の名前を出すので、入口で揃っていない
- [142](done/142-bug-timeout-range-validated-only-in-cli.md) で範囲の検査をライブラリへ移すときに、文を揃える

### 4. lock --wait・--hold-seconds、watch、--password-stdin が、待っている間に何も出さない

- 該当: `Sources/smbcli/SMBCLI.swift` の `ByteRangeLock.run`・`Watch`・`readPassword`
- 進めるなら: stderr に、取得・待ちの開始・解放の行を出す (stdout と `--json` の形は変えない)。`--password-stdin` で stdin が端末のときは案内を出す

### 5. 引数だけで決まる誤りを、資格情報を読んだ後に検査している

- 該当: `Get.run`・`Put.run`・`Copy.run` の「`--verify` と `--dry-run` は一緒に使えない」、`SetACL.run` の必須の option の検査。`makeEndpointAndCredential` (password の入力を待ちうる) の後にある。`Sparse`・`ByteRangeLock`・`MGet`・`MPut` は前で検査している
- 進めるなら `validate()` へ移す。221 を先に直す (移した誤りも CommandError の形で出るため)

### 6. 再帰のコマンドの text の出力に完了の要約が無く、--dry-run の行が本番の行と同じ

- 該当: `Sources/smbcli/SMBCLI.swift` の `recursiveActionLine`
- 見た目の決定なので、227 の 3 と一緒に見本で決める。JSON の形は変えない (done/093)
- → 227 で解消 (2026-12-09): 要約の行と、`--dry-run` の `would …` の行を足した

### 7. mget の validateRemoteEntryName の error の文に、名前もディレクトリも理由も無い

- 該当: `Sources/smbcli/BatchCommands.swift` の `validateRemoteEntryName`。名前を出すなら、[167](done/167-security-smbcli-text-output-prints-server-strings-with-control-characters.md) の制御文字の扱いに合わせる

### 8. --operation-timeout が、--verify の各段でそれぞれ満額の上限を取る

- 該当: `TransportOptions.withOperationDeadline` を、転送・`statForVerify`・`remoteHashForVerify` が別々に呼ぶ (監査の 1 体の報告)。help の「Overall」と合わない
- [203](done/203-perf-smbcli-verify-and-parent-creation-repeat-connections-and-creates.md) (照合を同じ session で行う) の作業のときに、期限を 1 つにするか help を直すかを決める

### 9. help の小さな食い違い

- `get`・`put` の位置引数の help が「file」のまま (`-r` ではディレクトリを取る)。`cat --range` が終端を含むことを言わない。[145](done/145-bug-range-and-filetime-boundary-values-trap.md) の作業のときに直す → 145 で直した

## 外した候補

1. **mkdir・put・mv・rm・setacl・sparse が、成功したとき text で何も出さない**: Unix の慣習の範囲。報告した 2 体も許容と書いた。再提起に要るのは、利用者が成功を確かめられずに困った例
2. **rm -r・setacl・上書きに確認の prompt が無い**: `docs/smbcli-json.md` が、`mget`・`mput` について「stdin を script で使えるように、対話の確認は置かない。`--dry-run` で確かめる」と決めている。同じ理由がほかのコマンドにも当てはまる。3 体とも自分で外した
3. **既にある issue と重なる候補**: sparse --query の片方の指定・get --create-dirs・`--per-file-timeout`・`--no-overwrite` の意味の差 ([163](done/163-chore-entry-parity-audit-low-findings-and-rejections.md)。2026-12-10 に done: sparse は直し、get --create-dirs は 125、残りは 129 へ移した)、1 ファイルの `--dry-run` ([156](done/156-bug-smbcli-single-file-get-put-cp-ignore-dry-run.md))、接続が切れたときの終了コード ([139](done/139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md))、制御文字 ([167](done/167-security-smbcli-text-output-prints-server-strings-with-control-characters.md)。2026-12-10 に解消)、shares の password ([161](done/161-bug-smbcli-shares-drops-url-password.md))、mget -r の照合 ([129](done/129-bug-smbcli-mget-recursive-bypasses-library-guards.md))、share の root の再帰の削除 ([157](done/157-bug-recursive-delete-of-share-root-removes-contents.md))、Ctrl-C の一時ファイル ([173](done/173-bug-smbcli-transfers-leave-temp-files-on-ctrl-c.md))、errno を捨てる ([191](done/191-bug-connect-failures-retried-as-connection-loss-and-cause-discarded.md))、timedOut の 2 つの意味 ([151](done/151-chore-leaky-abstraction-audit-low-findings-and-rejections.md) が既にある項目として挙げている)。watch の Ctrl-C・setacl --force・`--resolve-sids` の失敗も、監査の 3 体が既にある issue と重なるとして外した (どの issue かは、統合の出力に番号の一覧しか無く、1 つずつは照合していない)
4. **help の小さな食い違いを独立の issue にすること**: 記録 9 に留めた
5. **「obaket が error の文字列を解析しているかが未確認」を、222 を止める理由にすること**: error の text は `docs/smbcli-json.md` が「安定した値として解析してはいけない」と書いている。確かめる価値はあるが、止める理由にはしない

## 攻めたが見つからなかった範囲

- 終了コードとデータ (stdout) の誤り: 見つかったのは 224 の 2 つだけ。ほかのコマンドの成功の出力の形は、done/093 と `docs/smbcli-json.md` のとおりだった (監査の報告)
- 公開の API の引数の名前: 上書きの向き (226) のほかに、不揃いの報告は無い

## 進捗

- 2026-12-05: [161](done/161-bug-smbcli-shares-drops-url-password.md) で解消 (smbcli shares は URL の password を使うようになった)。この issue は継続
- 2026-12-09: [203](done/203-perf-smbcli-verify-and-parent-creation-repeat-connections-and-creates.md) は done。照合を 1 本の session に載せたが、`--operation-timeout` は 1 ファイルの照合ごとに掛かるままで、8 の「期限を 1 つにするか help を直すか」は決めていない。この issue は継続

- [x] 記録 (2026-12-05)
- 重なる候補のうち、1 ファイルの `--dry-run` は 156、share の root の再帰の削除は 157 で解消 (2026-12-05)
- 2026-12-06: 173 は done (smbcli の Ctrl-C で転送を取り消し、一時ファイルを片付けて SIGINT で終わる)。この issue の残りは継続
- 2026-12-06: medium-5 (上書きの向きと名前) は 226 で解消
- 191 で解消 (2026-12-06): errno を捨てる件。接続の失敗は `SMBConnectFailure` (reason と errno の `attempts`) を持つ。smbcli の文は `connect failed (refused): connect: 61` の形になる

- 2026-12-09: 221 は done。終了コードと stderr の文は `cliFailureReport(_:jsonOutput:showsUsage:)` (`Sources/smbcli/SMBCLI.swift`) が決める (継続)。

- 2026-12-11: 225 は done (ライブラリの再帰の download / upload の resume が overwrite: false を守る。CLI の断りは今どおり)

- 2026-12-16: 記録 1・2・3・5・7・8 を直した。残るのは記録 4 (待っている間の案内の行。見た目の決定なので、見本を見せて決める)
  - 記録 1: `--json` の error に `failures: [{path, message}]` を足した (`errorJSONString`。`SMBCLIFileFailure` に包まれていても出す)。`message` は `error` の text のその行と同じ。docs/smbcli-json.md に例を書いた。キーの追加なので 0.x の互換の範囲。テスト `testParseTimeValidationErrorsShowTheMessageNotTheParserWrapper` の後半に足した
  - 記録 2: `mget`・`mput` が 0 件のときも summary (`count` 0) を出す (text も JSON も)。終了コードは 0 のまま (0 件を失敗にするかはユーザー判断のまま)。docs に書いた。テスト `SMBCLIBatchTests.testMPutThatMatchesNothingStillPrintsTheSummary` (smbcli を子プロセスで起こす)
  - 記録 3: `TransportOptions.validate` の文が範囲の外の option の名前を出す (`--operation-timeout must be finite, …`)。テスト `testAnInvalidTimeoutNamesItsOption`
  - 記録 5: get・put・cp の `--verify` と `--dry-run` の検査は既に `validate()` にあった (221 の後)。`setacl` の ACE の検査を `validate()` へ移し、password を読む前に断る。テスト `testSetACLRefusesMissingOrMalformedACEsWhileParsing`
  - 記録 7: `mget` の名前の検査の error が、名前・理由・ディレクトリを出す (`SMBCLIFileFailure` で包む)。テスト `testAnInvalidRemoteEntryNameIsReportedWithItsDirectory`
  - 記録 8: 期限を 1 つにする作り替えはせず、help を実装に合わせた (`--operation-timeout` の help に「--verify では各ファイルの照合が別の期限を持つ」)
  - 追補 (2026-12-16): setacl に足した `validate()` が `SMBCLIURLCommand` の既定の `validate()` (URL の検査) を上書きし、URL が壊れているときに ACE の欠けを先に報告していた (Linux の全体の run で `SMBCLIURLValidationTests.testAMalformedURLIsAnArgumentMistakeWithTheUsageOfTheCommand` が赤)。`validateSMBURLs` を先に呼ぶ形に直した
  - 敵対的レビュー (opus 1 体、2026-12-16): P1・P2 なし。直した P3: docs の `failures` の `message` の説明 (`path: ` を含まない・複数行になりうる・`--verify` の食い違いでも出る)、share の root で名前の検査が落ちたときの前置きが空 (`Error: : …`) → `\` にした、`--operation-timeout` の help (照合の size と hash がそれぞれ満額を取る)、docs/smbcli-json.md の手順 4 の smoke の assert (0 件の `mget --json` が count 0 の summary を出す) を `bin/e2e/smbcli-smoke.sh` に足した。記録: `mget` の 0 件の summary を unit で見るテストは無い (listing を返す fake のサーバに smbcli を当てる形が要る。smoke で見る)。setacl の ACE の誤りは parse の失敗になったので、text では usage も出る (exit 2・category usage・JSON は同じ)。崩せなかった主張: docs の例は実際の出力と同じ・`failures` は包まれていても出る・サーバの名前は端末へ生では出ない・古い timeout の文を読む所は無い
- 2026-12-17: 上で重なる候補として挙げた 151 は done になった (残りの条件はコードの直近のコメントと 136 へ移した)
- 2026-12-17: 146 から移した (146 を閉じるため): `smbcli watch` の text の出力は rename の種別を `renamed-old` / `renamed-new` と出し、`--json` は `renamedOldName` / `renamedNewName` と出す (`SMBCLI.formatChangeAction`・`SMBCLIOutput.changeActionName`)。
  ほかの種別 (`added`・`removed`・`modified`・`other(…)`) は同じ。JSON の値は docs/smbcli-json.md の契約で変えない。text を JSON に揃えて 1 つの関数にするか、text の表記のまま残して文書に書くかを、ユーザーに聞く
- 2026-12-17: 記録 4 はユーザー決定 (2026-12-17: 「B (端末のときだけ)」) で直した。見本の A の文を、stderr が端末のときだけ出す (`SMBCLIStandardError.writeWaitingNotice`)
  - lock: 接続の後、`--wait` なら待つ前に `Waiting for the lock on share/a.txt (offset 0, length 10)...`、`--hold-seconds` が 0 より大きければ持つ間に
    `Holding the lock for 30s; Ctrl-C releases it.`、どちらかを出したら放した後に `Released the lock.`。`--json` では出さない
  - watch: 接続の前に `Watching share/dir for changes; Ctrl-C stops.` (一回きりの watch は `SMBee.withChangeNotifications` の中で接続するので、接続の後に差し込む口が無い)。`--json` では出さない
  - `--password-stdin`: stdin も端末のときだけ `Reading the password from stdin; finish with Ctrl-D.`。資格情報を読む関数はコマンドの `--json` を知らないので、`--json` でも出る
    (人が端末で打っている場面に限るので、stdout の JSON は変わらない)
  - テスト: `SMBCLIStandardErrorTests.testAWaitingNoticeReachesATerminalOnlyAndClosesAnOpenProgressLine` (端末でない stderr には出ない)、
    `SMBCLIWaitingNoticeTests` (lock・watch が頼む文と、`--json` で頼まないこと。コマンドを in-process で起こし、`SMBCLIWaitingNoticeTestOverride` で受ける)。
    `--password-stdin` の案内は stdin が端末であることが条件で、pty が要るので自動のテストは無い (未確認)
  - 変異 (worktree で 1 本ずつ): 端末の判定を外す → `testAWaitingNoticeReachesATerminalOnlyAndClosesAnOpenProgressLine` だけ赤、lock の `--json` の判定を外す → `testLockThatNeitherWaitsNorHoldsOrPrintsJSONAsksForNoNotice` だけ赤、watch の `--json` の判定を外す → `testWatchTellsHowToStopUnlessItPrintsJSON` だけ赤
  - docs/smbcli-json.md に書いた
- 残り: rename の表記 (`renamed-old` / `renamedOldName`) をユーザーに聞く (上の 2026-12-17 の項)
