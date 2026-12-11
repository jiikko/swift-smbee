# 183 test: E2E の SMBeeOperationDeadlineE2ETests がどの runner の filter にも当たらず、一度も実行されていない

起票日: 2026-12-05
関連: [128](128-api-operation-timeout-missing-on-smbclient-upload-copy-delete.md), [186](../186-chore-dead-code-audit-low-findings-and-rejections.md)

## 概要

`Tests/SMBeeTests/SMBeeOperationDeadlineE2ETests.swift` の `SMBeeOperationDeadlineE2ETests.testRecursiveFacadeOperationsWithOperationTimeout` (再帰の upload・copy・delete に
操作の期限を付けて通す E2E。download と read にも期限を付けている) は、追加の commit fd2f728 (2026-07-20。`test(e2e): cover recursive operation deadlines`) から、
CI と、何も指定しないときの runner (`bin/e2e/container-samba.sh`・`make smoke`) のどれにも実行されていない。手で `SMBEE_E2E_TEST_FILTER` を指定すれば回せる
(同じ日の dfbe55f から、追加の時点では手元で回した可能性がある)。

- `swift test --filter` は正規表現の部分一致で、`SMBeeE2ETests` は `SMBeeOperationDeadlineE2ETests` の部分文字列ではない
- `grep -rn 'OperationDeadline' .github bin Makefile test` は 0 件 (2026-12-05、b48b265)
- unit の経路 (`swift test --skip SMBeeE2ETests`) では実行されるが、`SMBEE_E2E=1` が無いので `XCTSkip` で抜ける

`SMBEE_E2E` を見る E2E のクラス 11 個 (11 ファイル) を runner (`.github/`・`bin/`・`Makefile`) の文字列と突き合わせた結果、当たらないのはこの 1 つだけだった
(`SMB311EncryptedLargeIOE2ETests`・`SMBDfsReferralE2ETests`・`SMBeeSharedSessionRangedReadE2ETests`・`SMBPathSeparatorE2ETests`・`SMBeeE2ETests`・`SMBeeWireStressE2ETests`・
`SMBUnicodePathE2ETests`・`SMB311NegotiatedAlgorithmsE2ETests`・`SMBOperationalCoverageE2ETests`・`SMBReparsePointE2ETests` は当たる。
数え方: `grep -rl 'SMBEE_E2E"\]' Tests` のファイルの class 名。反証レビューで、`SMBEE_E2E` を別の書き方で読むクラスが無いことを確かめた。
`SMBeeNetworkPerformanceE2ETests` は `SMBEE_NETWORK_PERFORMANCE` で分かれ、performance.yml が回す。`AESCCMBenchmarkTests` (`SMBEE_BENCH_CCM`) もどの runner も回さないが、手で回すベンチなので数えない)。

## 発火条件

- 再帰の upload・copy・delete の操作の期限の扱いが実サーバに対して退行しても、CI・`make smoke`・`bin/e2e/container-samba.sh` のどれも赤くならない
- このテストが今の実装で通るかも分かっていない (CI で一度も実行されていないので、足した時点で赤い可能性がある)

## 対応方針

1. `.github/workflows/e2e.yml` の追加の `swift test --filter` の並び (`SMBOperationalCoverageE2ETests`・`SMBUnicodePathE2ETests` の隣) と `bin/e2e/container-samba.sh` に足す
   (どの profile で回すかは、テストが前提にする share と権限を読んで決める)
2. 足しただけでは、filter の書き損じや `SMBEE_E2E` の欠けで skip になっても緑になる。追加の filter にも `bin/ci/require-xctest-passed` ([done/087](087-refactor-e2e-launcher-runtime-difference.md)) を通す
   (今の `required_test` は matrix の `test_filter` の 1 本にだけ掛かる)。`require-xctest-passed` は Linux の行の形だけを読むので、使えるのは e2e.yml だけで、
   `container-samba.sh` (Apple container) には付けられない
3. 再発防止: `swift test --list-tests` に出る E2E のクラスと、runner の filter の集合を突き合わせる検査を `test.yml` の test-registration の job に足す
   (どの runner にも当たらないクラスがあれば落とす)。CI の構成の監査 (この後に回す `ci`・`false-green`) でも同じ形を探す

## テスト

- 足した後の最初の run で、このテストが「実行されて通った」ことをログの行で確かめる (skip の行でないこと)
- このテストは、`.seconds(10)` の期限を付けた操作が成功して内容が一致することだけを見る。期限が再帰の子に届かなくても緑のまま通るので、期限の伝わり方の検査にはならない。
  守れるのは「期限つきの入口が実サーバで通る」ことまでで、変異で確かめるなら、期限つきの入口が操作を実行しない変更で赤くなること
- production は変えないので smoke は不要。ただしテストが赤ければ、その原因は別の issue にする

## 進捗

- [x] 手元の container で 1 回実行して、今通るかを見る (2026-12-11): Linux の container の Swift 6.2 から Apple container の Samba へ、
  smb302-encrypted-required と smb311-signing-required の両方で `testRecursiveFacadeOperationsWithOperationTimeout` が passed (skip ではない)
- [x] runner に足す + require-xctest-passed (commit「test(e2e): 期限つきの再帰の E2E を runner に足し、どの runner にも当たらない E2E のクラスを落とす (issue 183)」)
  - e2e.yml: smb302-encrypted-required の分岐で `SMBeeOperationDeadlineE2ETests` を回す。`bin/e2e/container-samba.sh` も同じ profile の分岐に足した
  - 追記の件: smb302 の `required_test` に、追加の filter のうち smb302 で passed するテスト (OperationalCoverage 2・Unicode 1・SharedSessionRangedRead 5・
    Deadline 1) を足した。`testSharedSessionRangedReadsHaveMultipleWireResponsesInFlight` は smb302 でも skip するので入れない (run 48585689958 のログで数えた)
  - どの profile でも走る `SMBOperationalCoverageE2ETests` は、run 48585689958 の 12 job すべてで passed した `testReadOperationTimeoutReturnsTimedOutOnRealServer` を、
    e2e.yml の step と samba-compat.yml の step で要求する (guest では他の 2 本が skip するので、全 profile で要求できるのはこの 1 本)
- [x] クラスと filter の突き合わせの検査: `bin/ci/check-e2e-class-runners` (test.yml の `test-registration-coverage` job)。fixture のテスト
  `bin/ci/test-check-e2e-class-runners` (最初は 13 シナリオ、反証レビューの後に 16)
  - 対応方針 3 の案から変えた点: `swift test --list-tests` ではなく、テストのファイルと runner の文面を読む静的な検査にした。E2E のクラスかどうかは
    一覧からは分からず (`SMBEE_E2E` を読むかはソースにしか無い)、runner の filter も文面にしか無いため。197 の `LIST_INPUT` は共有しない
  - E2E のクラスは「`SMBEE_E2E"]` を読むか `requireE2E…(` を呼ぶファイルのクラス」。本文の数え方 (`SMBEE_E2E"]` だけ) は
    `requireE2EProfile` を通る `SMB311NegotiatedAlgorithmsE2ETests` と `SMBSessionProtectionE2ETests` を落としていた。今の数は 12 クラス・13 ファイル
    (1 つは helper だけの `SMBE2ETarget.swift`)
  - 直す前の木では `SMBeeOperationDeadlineE2ETests` だけを名指しして rc 1
  - 検査をわざと壊して確かめた 6 か所: コメント行を除かない・filter の無い行も数える・語の境界を見ない・`requireE2E…` の呼び出しを数えない・
    読めないクラスの宣言を見逃す・クラス 0 件を通す。どれも狙ったシナリオで落ちる
  - 検出しないもの: 走らない分岐の中の filter・当たるが全部 skip する filter (それは `require-xctest-passed` の担当)・`#if` の中のクラス
- 反証レビュー (2026-12-11、opus の read-only サブエージェント 1 体。検査の新設なので最終ゲート):
  - 直した (P2): `--skip` の引数・行末の `# …`・YAML の `description:` の行にクラス名があるだけで「名前を書いた」に数えていた
    (今の repo では `test.yml` の `--skip SMBeeE2ETests`、`macos15-probe.yml` の description。どちらも別の行で正しく名前が書かれているので実害は無かった)。
    fixture に 3 シナリオを足し、除外を外す変異で 3 つとも落ちることを確かめた (計 16 シナリオ)
  - 直した (P3): bash 3.2 (macOS の /bin/bash) で、E2E のファイルが 0 件のとき空の配列が `set -u` で unbound になって落ちた。配列を展開する前に件数で止める。
    `/bin` を PATH の先頭にして 16 シナリオが通ることを確かめた
  - 受け入れた (P2): 検査はクラス単位なので、メソッドを名指す filter (`Class.testX`) がクラス全体を名指したことになる。今これに当たるのは
    `SMBeeWireStressE2ETests.testCreditFIFOHeadOfLineBlockingMeasurement` で、068 の計測のために手で回すもの (`SMBEE_E2E_STRESS` も要る) なので意図どおり。
    メソッド単位にするには、同じクラスにある unit の経路で走る合成のテスト (`testCreditWaitCaptureParsesAndJoinsSyntheticWireTimeline`) と、メソッドごとの
    gate を読み分ける必要がある。再提起するなら、どの runner にも当たらない E2E のメソッドで、手で回す意図が issue に無いものを示す
  - 受け入れた (P3): 属性や型引数つきのクラスの宣言 (`@MainActor final class`・`class X<T>:`) を読まない、`requireE2E…` 以外の名前の helper で
    環境変数を読むファイルを拾わない、複数行に分けた filter を読まない (読まないと落ちる側に倒れる)。どれも今の repo には無い。検査の冒頭に書いた
  - 崩せなかったもの: GNU grep / sed での実行、新たに要求したテストがその profile で通ること (`testReadOperationTimeoutReturnsTimedOutOnRealServer` は profile の guard を持たない)、
    passed が 2 回になる filter の重なり、`container-samba.sh` の追加が guard の中にあること
- 197 で解消 (2026-12-05) したのは check-test-discovery.sh のクラスの検査だけ。197 で一覧を外から渡す `LIST_INPUT` と回帰テスト `bin/ci/test-check-test-discovery` を足したので、
  対応方針 3 の突き合わせはそれを共有できる (継続)

## 追記 (2026-12-05。false-green 監査)

対応方針 2 (追加の filter にも `bin/ci/require-xctest-passed` を通す) は、新しく足す filter だけでなく、今ある 3 本にも要る。
`.github/workflows/e2e.yml` の `e2e-api` の step は `SMBOperationalCoverageE2ETests`・`SMBUnicodePathE2ETests`・`SMBeeSharedSessionRangedReadE2ETests` を `swift test --filter` で回すが、
「通った」を確かめるのは matrix の `required_test` の 1 件だけ。(`SMBeeSharedSessionRangedReadE2ETests` は smb302 の profile だけ。)
この 3 本は、クラスの改名で 0 件になっても、前提のずれで全部 skip になっても step は成功する (`samba-compat.yml` も同じ形で、追加の filter は `SMBOperationalCoverageE2ETests` の 1 本)。
run 47453876994 で `SMBUnicodePathE2ETests` が通っていたのは 10 job のうち smb302 の full の 1 job だけで、残る 9 job は skip だった (反証レビューが全 job のログで数えた)。
この skip はテストの guard による意図したもの (profile が `smb302-encrypted-required` のときだけ走る) なので、「通ることを要求するテスト」は smb302 にだけ置く。
直すときは、profile ごとに「通ることを要求するテスト」を matrix の宣言として持たせ、名前の出典を CI とローカルの smoke で別々に持たない ([198](../waiting/198-test-local-smoke-marker-written-without-proof-tests-ran.md))。
対応方針 3 の検査は [197](197-bug-test-discovery-check-sees-one-class-after-smbeetestcase.md) と同じ job・同じ一覧を読む。

- 2026-12-11: 219 で helper の unit test (`environment:` を渡す呼び出し) を E2E のファイルに数えない形にした。選び方は「`SMBEE_E2E"]` を読むか、`environment:` の無い行で `requireE2E…(` を呼ぶ」。
  反証レビューで 183 の修正 (`--skip` の引数・行末のコメント・`description:` の行) は崩せなかった (詳細は 219 の「反証レビュー」)
