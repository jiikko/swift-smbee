# 183 test: E2E の SMBeeOperationDeadlineE2ETests がどの runner の filter にも当たらず、一度も実行されていない

起票日: 2026-12-05
関連: [128](128-api-operation-timeout-missing-on-smbclient-upload-copy-delete.md), [186](186-chore-dead-code-audit-low-findings-and-rejections.md)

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
2. 足しただけでは、filter の書き損じや `SMBEE_E2E` の欠けで skip になっても緑になる。追加の filter にも `bin/ci/require-xctest-passed` ([done/087](done/087-refactor-e2e-launcher-runtime-difference.md)) を通す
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

- [ ] 手元の container で 1 回実行して、今通るかを見る
- [ ] runner に足す + require-xctest-passed
- [ ] クラスと filter の突き合わせの検査
- 197 で解消 (2026-12-05) したのは check-test-discovery.sh のクラスの検査だけ。197 で一覧を外から渡す `LIST_INPUT` と回帰テスト `bin/ci/test-check-test-discovery` を足したので、
  対応方針 3 の突き合わせはそれを共有できる (継続)

## 追記 (2026-12-05。false-green 監査)

対応方針 2 (追加の filter にも `bin/ci/require-xctest-passed` を通す) は、新しく足す filter だけでなく、今ある 3 本にも要る。
`.github/workflows/e2e.yml` の `e2e-api` の step は `SMBOperationalCoverageE2ETests`・`SMBUnicodePathE2ETests`・`SMBeeSharedSessionRangedReadE2ETests` を `swift test --filter` で回すが、
「通った」を確かめるのは matrix の `required_test` の 1 件だけ。(`SMBeeSharedSessionRangedReadE2ETests` は smb302 の profile だけ。)
この 3 本は、クラスの改名で 0 件になっても、前提のずれで全部 skip になっても step は成功する (`samba-compat.yml` も同じ形で、追加の filter は `SMBOperationalCoverageE2ETests` の 1 本)。
run 47453876994 で `SMBUnicodePathE2ETests` が通っていたのは 10 job のうち smb302 の full の 1 job だけで、残る 9 job は skip だった (反証レビューが全 job のログで数えた)。
この skip はテストの guard による意図したもの (profile が `smb302-encrypted-required` のときだけ走る) なので、「通ることを要求するテスト」は smb302 にだけ置く。
直すときは、profile ごとに「通ることを要求するテスト」を matrix の宣言として持たせ、名前の出典を CI とローカルの smoke で別々に持たない ([198](198-test-local-smoke-marker-written-without-proof-tests-ran.md))。
対応方針 3 の検査は [197](done/197-bug-test-discovery-check-sees-one-class-after-smbeetestcase.md) と同じ job・同じ一覧を読む。
