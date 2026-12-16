# 241 (chore): lint-from-done の監査の low の発見と、起票しなかった指摘の記録

起票日: 2026-12-05

## 概要

lint-from-done の監査 (2026-12-05。forge Minimum+。swift-language-expert・architecture-reviewer・swiftui-test-expert の 3 体 + クロスレビュー。読んだ木は master の 61bd566) のうち、単独の issue にしなかったものの記録。次の監査が同じ候補を出し直さないために残す。

全数: 統合の出力は high 0・medium 5・low 13・外した候補 5・意見が割れた点 3。

**網羅していない**: `issues/done/` は 118 ファイル (監査が読んだ 61bd566 の時点)。本文まで読んだのは、3 体の申告で約 13・約 40・約 25 件で、残りは見出しと grep だけ。「done の全部から探した結果」ではない。次に回すなら、振り返り (retro) の issue を先に本文まで読む (再発防止の節がある)。

| 統合の出力 | 行き先 |
|---|---|
| medium-1 strict lint の入口 | [238](238-chore-no-local-entry-for-ci-strict-swiftlint.md) |
| medium-2 custom rule の fixture | [239](239-test-swiftlint-custom-rules-have-no-fixture-tests.md) |
| low-1 と medium-5、意見が割れた点 1 | [240](240-chore-cleanup-close-lint-rules-stuck-at-warning-with-stale-notes.md) |
| medium-3、low-12 | 記録 1 |
| medium-4 | 記録 2 |
| low-2 | 記録 3 |
| low-3、外した候補 1 | 記録 4 |
| low-4 | 記録 5 |
| low-5、意見が割れた点 2 | 記録 6 |
| low-6 | 記録 7 |
| low-7 | 記録 8 |
| low-8 | 記録 9 |
| low-9 | 記録 10 |
| low-10、外した候補 5 | 記録 11 |
| low-11、意見が割れた点 3 | 記録 12 |
| low-13 | 上の「網羅していない」 |
| 外した候補 2〜4 | 記録 13 |

## 記録

### 1. 補間を書き損じた `(UUID()…)` の形が Tests にもある ([149](149-bug-linux-replace-item-backup-name-is-fixed-literal.md) と同じ形)

- 該当: `Tests/SMBeeTests/SMBCLIBatchTests.swift` の `"outside-(UUID().uuidString).secret"` (`\(` の `\` が無いので、名前は毎回同じ文字列になる)。149 が扱う `Sources/SMBee/SMBLocalTransferHelpers.swift` の `smbee-backup-(UUID().uuidString)` と同じ書き損じ。
- 数え方: `grep -rn '(UUID()' Sources Tests` から `\(UUID()` を除くと 7 行。文字列の中にあるのはこの 2 行 (残りは引数として渡している正しい呼び出し)。
- 発火条件: 同じ一時 dir の親で 2 つの test の process が同時に走ると、同じ名前の fixture を互いに書き換える・消す。
- 149 を直す commit で一緒に直す。149 の方針 3 が、同じ形の grep と lint の検討を既に挙げている。
- lint の案: 文字列の中の `(名前()` を拾う custom rule (`match_kinds: [string]`)。149 の方針 3 には、反証レビューが試した regex が 16 件中 15 件の誤検出だった (文字列の境界をまたぐ) という記録がある。`match_kinds: [string]` でその誤検出が消えるか、SwiftLint 0.65 で補間の中をどう扱うかは未実測。[239](239-test-swiftlint-custom-rules-have-no-fixture-tests.md) の検査を入れてから試す。
- 根の案 (監査の追加の指摘): Tests は一時 dir を `temporaryDirectory` + `UUID()` で手で組んでいる。作って片付ける helper を `SMBeeTestCase` に 1 つ置けば、書き損じと片付け漏れが起きにくくなる。件数は数えていない。

### 2. build tool plugin が製品の target に付いているので、error の rule を足すと依存する側の build も止まる

- [233](233-chore-dependency-audit-low-findings-and-rejections.md) の記録 1 と同じ事実 (`Package.swift` の 3 つの target に `SwiftLintBuildToolPlugin`。依存する側で plugin が走ることは done/064 が観測済み。外すかはユーザー判断)。新しい issue にしない。
- 足す観点: custom rule を error で足す・warning を error に上げるとき、依存する側 (obaket) の build への影響を、今の `Sources` で当たり 0 件であることで確かめてから入れる。

### 3. 環境変数で gate したテストを、runner が設定する変数と突き合わせる検査が無い

- 該当 (監査の報告): `SMBEE_E2E_LARGE`・`SMBEE_E2E_WIRE_MULTIFLIGHT`・`SMBEE_BENCH_CCM`・`SMBEE_CREDIT_FIFO_*` で `XCTSkip` するテスト。
- [183](183-test-operation-deadline-e2e-class-never-runs.md) (一度も走らない E2E のクラス) と同じ種類の穴。183 を直すときに、gate の名前の集合と runner が設定する名前の集合を突き合わせる検査を検討する。手で回す gate は理由つきの一覧に載せる。
- 今の退行は見つかっていない ([done/045](045-ci-large-file-offset-e2e-is-permanently-skipped.md) は別のテストを足して閉じた)。

### 4. mput の名前の照合が、正規化の違う名前 (NFC / NFD) を同じ名前として扱う

- 該当: `Sources/smbcli/BatchCommands.swift` の `MPut.remoteExistingFileNames`・`MPut.upload`。Swift の `String` の `==` と `Set<String>` は正規等価で比べるので、サーバの上でバイトの違う 2 つの名前を同じとみなす (上書きしない指定のときに、誤って skip する向き)。
- [140](140-bug-smbcli-mput-no-overwrite-existence-check-diverges-from-library.md) の方針 2 (事前の照合をやめる) を採れば消える。140 を直すときにこの変種も確かめる。
- 140 で解消 (2026-12-09): `remoteExistingFileNames` の照合は消え、名前が同じかはサーバが決める (stat と CREATE の結果)。手元の `String` の比較は残っていない
- lint にしない理由: 名前で字句を照合する rule は今の木で当たりが 2 件で、うち 1 件は意図した例外、140 の後は 1 件以下になる (監査の報告。regex が報告に無く、件数は再現していない)。

### 5. one-shot の retry の使い分けが、呼び出しごとの手書き ([done/123](123-bug-one-shot-list-retry-duplicates-entries.md))

- 該当: `Sources/SMBee/SMBClientAPI.swift` の `SMBOneShotRetry` と `withSession` の `retry:` の引数。今の違反は 0 件 (監査の報告)。
- 型で分ける案は、分ける基準が callback の型の形でなく「受け取った値をもう一度渡すと重複になるか」という意味なので、形で分けると誤って分類する。[125](125-refactor-operation-bodies-copied-across-three-entry-layers.md) の整理のときに一緒に考える。それまで手を付けない。

### 6. user callback を `invokeSyncUserCallback` / `invokeAsyncUserCallback` で包む契約が Bool の引数 ([done/039](039-concurrency-synchronous-progress-callback-runs-on-session-actor.md))

- 違反は 0 件 (監査の報告)。意見が割れた。1 体は callback を型で包んで呼べる口を絞る案を出し、別の 1 体は「受け取る側が別のファイルにあるので fileprivate では成り立たず、package では何も止めない。Bool を省くと包む側になるので危険は小さい」と反証した。
- 起票しない。再提起の条件: user callback の経路を新しく足すとき。DocC の Callbacks の記述は、機械で強制されていない契約なので消さない。

### 7. `Double(UInt64.max)` との比較で範囲を守ったつもりになる形

- 該当: `Sources/SMBee/SMB2ReadCodecs.swift` の `dateToFiletime`。[145](145-bug-range-and-filetime-boundary-values-trap.md) が扱う。
- lint にしない理由: 当たりが 1 件。同じ形が 2 か所目に現れたら検討する。

### 8. 署名・MAC・tag の `==` での比較を止めるものが、ソースの形を見るテスト 1 本だけ (done/102 の 13)

- 該当: `Tests/SMBeeTests/SMBVerifySignedConstantTimeTests.swift`、`Sources/SMBee/SMBSessionCrypto.swift` の `SMBSessionSecurityContext.verify`。今の実装は正しい (監査の報告)。
- 監査の 1 体が出した custom rule の regex は、`protection == .signature` のような無関係の行にも当たると別の 1 体が確かめた。lint にしない。
- 再提起の条件: 署名を比べる場所を新しく足すとき。そのときは、署名を Equatable にしない値型 (定数時間の比較だけを公開する) で持つ案と比べる。

### 9. `replaceItemAt` の直接の呼び出しを禁じる rule ([done/034](034-linux-overwrite-replacement-can-delete-good-destination-first.md))

- 案: custom rule `no_direct_replace_item_at` (regex `\breplaceItemAt\(`、Sources だけ、`SMBLocalTransferHelpers.swift` を除く)。今の当たりは helper の中の 1 か所だけ (監査の報告)。Linux でだけ壊れる形で、macOS の unit は緑のままなので、費用に見合う。
- 149 を直すとき、[239](239-test-swiftlint-custom-rules-have-no-fixture-tests.md) の検査の後に入れる。

### 10. ファイルごとのカバレッジの下限が名前で固定され、分割した先のファイルに下限が無い

- 該当: `scripts/check-code-coverage.sh` の `CRITICAL_FILE_FLOORS`。表にあるのは 6 ファイル (SMBClient・SMB2ReadCodecs・SMB2Header・POSIXSocketTransport・SMBCrypto・AESCCM) で、[done/119](119-refactor-split-smbclient-and-test-monoliths.md) で分けた `SMBClientAPI.swift`・`SMBClientSession.swift` に下限は無い (反証レビューが表を読んだ)。
- これは done/119 が意図して選んだ結果。119 の対応方針は、`SMBClient.swift=65` の下限を保つために、unit のカバレッジが高い `SMBSession` を `SMBClient.swift` に残し、unit では測りにくい入口の層 (E2E で守る) を `SMBClientAPI.swift` へ出した。
- 監査の 1 体の案「1000 行を超えるファイルに下限か免除を強制する」は、行数を代理の指標にしている、と別の 1 体が指摘した。起票しない。
- 再提起するなら: done/119 のこの選択を引いたうえで、下限をファイル名で持つこと自体を見直す案 (module 全体の下限をファイルごとの最低値として掛ける・分割の手順に下限の移し先を入れる) を並べ、[133](../133-refactor-credit-window-and-lease-types-live-in-misnamed-files.md) と範囲を突き合わせる。

### 11. `issues/done/` の 45 ファイルが、本文に「状態: open」を持つ

- 数え方: `grep -liE '状態[:：] *\**open|status[:：] *\**open' issues/done/*.md` が 45 件 (61bd566 の 118 ファイルでも、その後の 122 ファイルでも同じ。監査の報告は 42)。
- 状態の出典は置き場の dir (`issues/README.md` も状態を dir で表すと書いている) で、本文の状態行は書き換え忘れで古くなる。`bin/ci/test-issue-conventions` は本文の相対リンク・retro の日付・human の期限は見るが、状態の行は見ない。
- 選択肢 (ユーザー判断): (a) 本文の状態行を消し、本文に状態を書かないことを `issues/README.md` に足す。失うものは本文だけを読んだときの手がかり。(b) 今のまま。
- 採らない案: 「done に open の行があれば落とす検査」。二重の管理を残したまま症状を見張るだけになる。

### 12. NTLM の `uppercased()` が、Windows の大文字化と食い違いうる (未確認リスク)

- 該当: `Sources/SMBee/NTLM.swift` の `ntowfv2` (`username.uppercased() + domain`)。同じファイルの `makeType1` も domain・workstation を `uppercased().utf8` にするが、これは NEGOTIATE の欄で、応答の計算には入らない (この仮説の対象の外)。
- 仮説: Swift の `uppercased()` は 1 文字が複数の文字になる変換をする (ß → SS)。サーバの大文字化が 1 文字対 1 文字なら (Windows・Samba がそうかは出典を確かめていない)、そういう文字を含むユーザー名では NTLMv2 の応答がサーバの計算と合わず、認証に失敗しうる。
- 実サーバで確かめていない。MS-NLMP の該当の条も引いていない。意見が割れた (1 体は issue にすべき、1 体は未確認リスクに留める)。
- 再提起に要るもの: ß などを含むユーザー名を Samba に作り、smbclient では通って SMBee では通らないことの実測。MS-NLMP の NTOWFv2 の定義の条番号と、Samba の大文字化の実装の確認。container の Samba で試せる見込みなので、E2E を触る次の機会に 1 本試す価値がある。

### 13. lint にしないと決めた候補 (監査が自分で外したもの)

- `UInt32` / `UInt8` への `.count` のキャストに rule を広げる案: 監査は Sources で 31 件当たると報告した (式が報告に無い。`grep -rnE 'UInt(32|8)\([^)]*\.count\)' Sources` では 19 件)。抜き取りでは先に guard があり、誤検出が大半になる。別の形の lint を外した前例として、[169](169-chore-security-audit-low-findings-and-rejections.md) (decoder の中の算術を拾う lint。誤検出で埋まる) と [138](138-bug-dcerpc-bind-ack-traps-on-short-input-unchecked-le-readers.md) (LE の読み出しの写しを止める rule。取りこぼす) がある。監査は「同じ理由」と書いたが、対象の形も理由も別。
- サーバの件数で `reserveCapacity` する形の rule (done/102 の 12): Sources の 17 件の大半は内部の件数で、サーバ由来かを字句で区別できない。
- `awaitWithTimeout` に `Task.value` を直接渡すのを禁じる rule (done/010): 今の helper は待つ Task を置いていく形に変わり、前提が消えた。hang guard の写しは [218](218-test-hang-guard-implemented-five-ways-with-one-self-check.md) で正本への委譲に寄せた (2026-12-12 解消)。

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

238〜241 の 4 本を「誤っている前提で」読ませた。P1 1 件・P2 13 件・P3 10 件。実物で確かめて反映した。

- P1: 240 の「Tests に 13 か所」は 1 行の grep の数え漏れで、複数行の形を含めると 20 か所。監査の案の regex でも 7 か所は当たらない (240 を直した)。
- P2 の主なもの: 238 の「入口は変わっていない」は strict lint に限った話 (114 は CLAUDE.md を直している)・169 の記録 5 と 233 の記録 1 が `make lint` と plugin を既に扱っている・done/064 の受け入れ条件との関係・AGENTS.md。240 の rule に `included` が無く依存する側の build に当たること・`self.close` を外したのは意図した設計で、その注記の方が古いこと・218 とは重ならないこと。241 の記録 13 の「169 と 138 が同じ理由」は誤り・31 件は再現しない・記録 10 は done/119 の意図した選択・記録 12 の該当の広げすぎ。
- 崩せなかった主張: strict lint の入口が無いこと (Makefile・`bin/hooks/pre-push`・CLAUDE.md・docs)、plugin が `--strict` を渡さないこと、custom rule が 7 本で fixture の検査が無いこと、`try? await` で close / closeCreatedHandle を呼ぶ行が 0 件であること、`closeCreatedHandle` と `bestEffortClose` の中身、記録 1 の 2 行、記録 11 の 45 件、リンク切れ 0 件。

## 進捗

- [x] 記録を残す
- 149 で継続 (2026-12-07): 記録 1 の Tests の `outside-(UUID…)` は 162 の commit (「fix(smbcli): mput は -r が無くても…」) で既に補間に直っていた。149 は残りの Tests 2 か所 (assert の文) を直し、文字列の中の `(識別子)` を拾う lint は見送った (理由と再提起の条件は done/149)。記録 1 の根の案 (一時 dir を作って片付ける helper) と、記録 9 の `no_direct_replace_item_at` は手つかずのまま残る
- 記録 9 (2026-12-09): custom rule `no_direct_replace_item_at` を足した (`\breplaceItemAt\(`、Sources だけ、`SMBLocalTransferHelpers.swift` を除く、コメントと文字列は除く、error)。今の木の当たりは 0 件。[239](239-test-swiftlint-custom-rules-have-no-fixture-tests.md) の fixture に当たる行・当たらない行 (除外のファイル・Tests・コメント) を足し、regex を壊す変異と excluded を外す変異の両方で検査が赤になった。
- 238・239・240 の対応は各 issue に書いた。この issue に残るのは、記録 1 の根の案 (一時 dir の helper)、記録 11 (done の本文の状態行。ユーザー判断)、記録 12 (NTLM の大文字化。実測待ち)
- 2026-12-09: 239・240 で解消 (done)。記録 1 の根の案・記録 11・記録 12 で継続。

- 2026-12-09: [238](238-chore-no-local-entry-for-ci-strict-swiftlint.md) は done (pre-push・make test には入れない)

- 2026-12-11: 183 で解消: `bin/ci/check-e2e-class-runners` が、E2E のクラスの名前と runner の filter が名指しするクラスを突き合わせる

- 2026-12-16: 記録 1 の根の案: `SMBDownloadTests` の private な `makeScratchDirectory()` を `SMBeeTestCase` へ上げ (名前に UUID が入り、`addTeardownBlock` で消す)、この日に書いたテストはそれを使う。docs/testing.md の Tier 1 に入口を書いた。手組みの一時 dir は 14 ファイル 61 か所 (`grep -rn 'temporaryDirectory.appendingPathComponent' Tests/SMBeeTests`) で、触るときに移す (一度に書き換えない。挙動は同じで、書き損じの再発は名前の UUID で防げる)
- 2026-12-17: 記録 11 はユーザー決定 (2026-12-17) で (a) を採った: `issues/done/` の 43 ファイルから「状態: open」の行を消し (事情を書いた 2 行は「起票時の見立て」として中身を残した)、`issues/README.md` の運用ルールに「本文に状態の行を書かない」を足した。起票時の数え方 (45 件) は、状態の行でない本文の文 2 行も数えていた
- 2026-12-17: 記録 12 を測った (Apple container の Samba 4.19、smb311-signing-required の設定に `useradd --badname straße` と `smbpasswd -a` で作ったユーザー): smbclient は `straße` と正しい password で SESSION_SETUP を通り (TREE_CONNECT は `valid users` で断られる)、誤った password では LOGON_FAILURE。SMBee (`smbcli ls`) は正しい password でも `STATUS_LOGON_FAILURE`。仮説どおり、Swift の `uppercased()` が ß を SS にして NTOWFv2 の hash がサーバと食い違っていた。`NTLM.uppercasedPerCharacter` (1 文字を 1 文字に写せるときだけ大文字にする) に直し、`SMBNTLMTests.testNTOWFv2UppercasesTheUserNameOneCharacterToOne` を足した。MS-NLMP 3.3.2 の NTOWFv2 は `Uppercase(User)`。Windows の大文字化の表は確かめていない (Samba の対照だけ)

## 検証 (2026-12-17)

- 手元: Linux の container の unit 全体 (1335 本・0 failures) と、Apple container の Samba 4.19 (smb311-signing-required) に当てた `SMBeeE2ETests` (29 本・0 failures)。新しいテストは、直す前の形に戻す変異で赤になることを Linux で確かめた (256 のテストは macOS だけなので CI で通ったことだけを確かめた)
- CI: f97bb5a の Test の run (49839263237) は macos-15 で 1359 本・0 failures (所要の上限の検査だけが赤で、beaa9db で直した)、E2E・Performance・Issues は success。beaa9db の run は (49848684769 ほか) で Test・E2E・Performance・Issues が success (Test は runner が割り当てられず 15 分で cancelled になった job を 2 回再実行した)。Performance の regression gate は PASS で、read_stream・write_stream の throughput と CPU はどれも within noise
