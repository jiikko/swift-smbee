# 237 (chore): ci の監査の low の発見と、起票しなかった指摘の記録

起票日: 2026-12-05

## 概要

ci の監査 (2026-12-05。forge Minimum+。swift-language-expert・architecture-reviewer・swiftui-test-expert の 3 体 + クロスレビュー。読んだ木は master の 7857535 の手前まで) のうち、単独の issue にしなかったものの記録。次の監査が同じ指摘を出し直さないために残す。

全数: 統合の出力は high 0・medium 2・low 8・外した候補 0・意見が割れた点 2。

| 統合の出力 | 行き先 |
|---|---|
| medium-1 Performance の reference の build | [234](234-ci-performance-reference-build-ignores-restored-cache.md) |
| medium-2 swiftlint-analyze の所要 | [235](235-ci-swiftlint-analyze-job-duration-approaching-timeout.md) |
| low-4 schedule だけの workflow | [236](236-ci-schedule-only-workflows-never-run-on-their-own-change.md) |
| low-1 | 記録 1 |
| low-2 | 記録 2 |
| low-3 | 記録 3 |
| low-5 | 記録 4 |
| low-6 と意見が割れた点 1 | 記録 5 |
| low-7 | 記録 6 (234 の方針 5 と同じ) |
| low-8 | 235 の案 d |
| 意見が割れた点 2 (234 の効果の大きさ) | 234 の対応方針 |

型ごとの件数 (統合の出力の 10 件): C1 は 1 件 (236)。C2 は記録 2・4。C3 は 234 と記録 3。C4 は 235 と記録 1・5、low-8 (235 の案 d)。記録 6 (low-7) は計測の表示の話で、どの型にも入れていない。

## 記録

### 1. SwiftPM の cache を持たない job が SwiftLintBinary (約 75 MB) を毎回 GitHub から取る

- 該当: `test/e2e/run-swift-in-container.sh`、`bin/ci/swiftpm-resolve-then`、`bin/ci/prewarm-swiftpm-artifacts`
- 実測: run 42472383238 (Wire stress E2E、2026-11-08、schedule) が `error: failed downloading 'https://github.com/realm/SwiftLint/releases/download/0.65.0/SwiftLintBinary.artifactbundle.zip'` を 3 回繰り返して失敗した (`prewarm: swift package resolve failed (attempt 1/3)` から)。監査が調べた失敗 run の中で、download の失敗はこの 1 件だけ。
- 取りに行くのは E2E の container だけではない。Performance の job `samba-network-performance` (run 47505375827 のログに `Downloading binary artifact … SwiftLintBinary`) と、`test.yml` の `bin/ci/swiftpm-resolve-then` を使う job も毎回取る。cache から取るのは `resource-performance` だけ。
- [done/085](085-retro-perf-ci-swiftpm-cache-2026-08-28.md) の 5 番は、`resource-performance` の cold cache の初回の download について「再発してから issue にする」と決めた。cache を持たない job の失敗は、その決定の範囲の外。ここでは同じ考え方を当て、3 か月で 1 件なので今は retry (3 回) のまま受け入れる、と監査の記録として判断した (ユーザーの決定ではない)。
- 再提起の条件: download の失敗による赤が 2 件目に出たとき。そのときの案は、SwiftPM の artifact の dir を `actions/cache` で持ち越して container に mount する (performance.yml の `RESOURCE_SWIFTPM_CACHE_DIR` と同じ形) か、Linux で build tool plugin を外すか ([233](../233-chore-dependency-audit-low-findings-and-rejections.md) の記録 1)。

### 2. docs や CLAUDE.md だけの push でも Test・E2E・Performance が全部起動する

- 該当: `test.yml`・`e2e.yml`・`performance.yml` の `paths-ignore: ['issues/**']`
- 頻度 (監査の集計。自分では数えていない): 2026-10-01 以降の push の範囲 216 のうち 3 件 (87394d9・091b3b3・7d0aa0f)。
- 起票しない理由: 頻度が低い。外すには 3 か所を同じ変更で揃える必要がある — `bin/ci/verify-agent-push` の `skip_prefix='issues/'` (祖先をたどる条件)、`bin/ci/test-agent-verifiers` の検査 (`paths-ignore: ['issues/**']` の行の数を要求する)、`docs/agent-performance-verification.md` の記述。public repo で runner は無料なので、得るものは待ちの短縮だけ。
- 再提起の条件: docs だけの push が増え、verify の待ちが作業を止めるようになったとき。

### 3. Performance の cache の key に `github.sha` が入り、push ごとに約 300 MB の entry が増える

- 該当: `performance.yml` の step `Restore SwiftPM performance build` の `key`
- 実測 (2026-12-05、`gh cache list`): entry は 23 件・7.19 GB で、全部が `performance-spm-` の key。上限は 10 GB で、超えた分は最後に使われた時刻の古い順に消える (7 日使われない entry も消える)。
- 各 entry が読まれるのは、ふつうは次の push の前半一致の復元の 1 回 (PR・master の上の dispatch・同じ SHA の re-run からも読まれうる)。[234](234-ci-performance-reference-build-ignores-restored-cache.md) を直しても保存量と件数は変わらない (監査の 1 体は「234 で解消する」と書いたが、クロスレビューが訂正した)。
- 起票しない理由: 今は上限の中で、古い entry が消える動作で回っている。ほかに cache を使う workflow が無いので、押し出されて困る entry も無い。
- 再提起の条件: E2E などに別の cache を足すとき (記録 1 の案)。そのときは key から SHA を外して `actions/cache/save` で保存する形か、`gh cache delete` の step (job に `actions: write` が要る) を一緒に検討する。

### 4. Tests だけを変えた push でも Performance (約 28〜30 分) が走る

- 頻度 (監査の集計。1 体だけの発見でクロスレビューは無い): 2026-10-01〜12-05 の issues/ 以外に触れた push の範囲 93 のうち 23 が `Tests/` だけ。
- 実測 (2026-12-05 の 2 push。run の作成〜終了): Performance は 27.9 分と 29.7 分、Test は 22.3 分と 21.0 分。push の後の待ちの最長は Performance で、Tests だけの push で外せば待ちが 6〜9 分縮む (監査の「待ちは analyzer が決めている」は実測と逆だった)。
- 単独で起票しない理由: 性能のテストは共有のテストの部品 (`SMBeeTestCase` など) を使うので、ファイル名で絞ると部品を変えた push を取りこぼす。外すには記録 2 と同じ 3 か所 (`verify-agent-push`・`test-agent-verifiers`・docs) を揃える必要がある。待ちを縮める手は [234](234-ci-performance-reference-build-ignores-restored-cache.md) が先にある。
- 再提起の条件: 234 の後も Performance が待ちの最長で、Tests だけの push の待ちが作業を止めるとき。絞り方 (性能のテストが使うファイルの一覧を機械で出せるか) を先に決める。

### 5. 計測の container の起動ごとに `apt-get update` / `apt-get install time` が走る

- 該当: `bin/ci/resource-performance-container`
- 意見が割れた。1 体は「計測のループの中の外部通信は、記録 1 と同じ失敗の入口になる」とした。別の 1 体は「[done/057](057-ci-perf-environment-metadata-and-image-pinning.md) が『計測区間の外』として扱いを決めている」とした (その 1 体は 233 の記録 3 にも載っていると書いたが、233 に apt の記述は無い。誤った引用)。
- 起票しない理由: 057 は apt が `/usr/bin/time swift test` の計測区間の外だと書き、完了条件 (毎回の apt install を不要にする構成か、その時間を測定結果から分ける構成) を満たしたとして閉じている。所要の見積もり (1 回 5〜7 秒 × 約 40 回 = 約 4 分) は docker の起動と分けて測っておらず、上限の見積もり。apt の失敗による赤は監査の中で 1 件も見つかっていない。
- 再提起に要るもの: docker の起動と分けて測った apt の所要か、apt の到達の失敗による赤の run。`time` を入れた image を先に作る案を採るなら、image の digest の記録と比較が変わって gate が skip にならないこと ([200](200-chore-false-green-audit-low-findings-and-rejections.md) の記録 1) を確かめる。

### 6. pair 1 の process の値が、current と reference で build の量が違うまま記録される

- current は cache を復元した後の差分 build、reference はゼロからの build で、どちらも `/usr/bin/time -v swift test` の中で走る (run 47505375827 では 251.54 秒と 326.83 秒)。
- gate はこの値を使わない (`compare-resource-performance` は `type == "summary"` の行だけを読み、process の行は読まない。反証レビューが実装で確かめた)。表示の誤解の余地だけが残る。
- 単独では起票しない。[234](234-ci-performance-reference-build-ignores-restored-cache.md) の修正と一緒に、build を測定の前の別の step に出すかを決める。

## 攻めたが見つからなかった範囲 (監査の報告)

- C1: `paths-ignore` は `issues/**` だけ。push で起動しない workflow は 4 本 (samba-compat・wire-stress-e2e・auto-merge-dependabot・network-performance-study) で、監査が挙げたのは前の 2 本だけだった (残りは反証レビューが見つけ、236 の「範囲」に書いた)。`bin/ci`・`Tests`・`Makefile` から `docs/` を読む検査は grep で 0 件。
- high は 0 件。

## 監査が残したもの

監査のエージェントが本体の checkout に空の dir `tmp/ci-audit-20261205` を作った (中身は無い。`tmp/` は commit されない)。

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

234〜237 の 4 本を「誤っている前提で」読ませた。P1 4 件・P2 12 件・P3 10 件。どれも実物で確かめて反映した。

- P1: 「push の後の待ちは swiftlint-analyze が決めている」は逆で、最長は Performance (235 の概要と記録 4 を直した)。234 の効果は、引いた run の値から約 75 秒と読める (234 の概要と方針を直した)。記録 5 の「233 の記録 3」は誤った引用。記録 4 の再提起の条件は既に成り立っていた (書き直した)。
- P2 の主なもの: 234 の案 B は path の照合で直接は復元できない見込み・ずれる条件は失敗や取り消しではない。235 の約 20 万行は analyze の最中に出ている・内訳は既存のログで取れる・target で分けると偽の違反。236 の wire-stress は約 3.7 分・push で起動しない workflow は 4 本・`workflow-tee-status` が一部を push で落とす。記録 1 の範囲と done/085 の 5 番の当て方。
- 崩せなかった主張: run 47505375827 の数値、所要の表 (4 件を引き直して一致)、55 files と 139 files が同じものの数であること、c6cd7c9 の後に run が無いこと、cache 23 件・7.19 GB、`actions/cache` を使う workflow が performance.yml だけであること、記録 2 の 3 か所。

## 進捗

- [x] 記録を残す
- 2026-12-09: 起票した 234・235・236 に着手した (236 は案 a を入れた。234 は reference の worktree へ .build を写す形を入れ、効果は run で測る。235 は analyze が読むログから `-v` を外した)。記録 6 は 234 の後も残る (reference の build の量が減るだけで、build を測定の外へ出してはいない)。記録 1〜5 は再提起の条件を待つ。
- 2026-12-09: 236 で解消 (done)。234・235 は継続。
- 2026-12-11: 200 は done (記録 1〜3 を直した。比較のコードの例外は skip でなく rc 2。この issue の記録 6 の「gate が skip にならないこと」の前提は変わらない)
- 2026-12-13: 235 で解消 (done)。unused_import をファイルの 2 組に分け、分けた後の 3 run で各 job が 13.1〜15.1 分・Test の run の全体が 17.2〜22.9 分。low-8 (235 の案 d) は採らずに閉じた (分けた後は 30 分の上限まで 7 分以上ある)
- 2026-12-16 (この issue を閉じる): 記録 1〜5 は再提起の条件つきの見送りで、今の作業は無い。条件は各記録に書いたとおり (download の失敗の 2 件目・docs だけの push の待ちが作業を止める・別の cache を足す・Tests だけの push の待ち・apt の所要か失敗の run)。記録 6 は 234 の後に決める約束だった: build を測定の前の別の step に出さない。gate は process の行を読まない (`compare-resource-performance` は summary の行だけ) ので、誤解の余地は表示だけで、step を分けると 234 で揃えた cache の流れを作り直すことになる。再提起に要るもの: process の行を判断に使う読み手 (人・道具) が現れたとき
