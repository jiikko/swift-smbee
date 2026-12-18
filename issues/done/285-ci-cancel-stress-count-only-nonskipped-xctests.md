# 285 (ci): macOS の取消・終了ストレスで skip を実行数に数えない

起票日: 2026-12-17

対象: `master` の `9a59bc4844e6a176ce6a388a73a435d2aa18f904`。

## 発生条件と影響

[macOS の Cancel and teardown bounded stress](../../.github/workflows/test.yml) (step「Cancel and teardown bounded stress」) は `KeepAlive|Cancel` を 20 回回し、各回の `swift test` 終了値が 0 で、`bin/ci/require-xctest-executed "$log" 100` が通ることを要求する。[判定スクリプト](../../bin/ci/require-xctest-executed) は XCTest 要約のうち `Executed N tests` の最大値を取り、同じ行の `K tests skipped` を引かない。テストが選ばれた後で条件付き skip に変わると、意図した取消・解放の本体を一度も実行せずに下限を満たせる。

[200 の記録 3](200-chore-false-green-audit-low-findings-and-rejections.md) と [252](252-ci-stress-step-repeats-harness-self-tests.md) は「filter/--skip の変更で対象が 0 件になる」状況を扱った。今回の差は XCTest が十分な件数を選び、その全体または大半が `XCTSkip` になる場合。[198](../waiting/198-test-local-smoke-marker-written-without-proof-tests-ran.md) の Samba smoke マーカーでも、テスト名の skip と結果マーカーを確認する Wire stress E2E でもない。実際の GitHub Actions が全 skip で成功したことは確認していない。

## 手元での確認

現行の `bin/ci/require-xctest-executed <合成ログ> 100` を単独実行したところ、100 件全 skip の要約も、103 件中 4 skip（実行 99）の要約も終了値 0 だった。103 件中 2 skip、skip 欄なしで 100 件の正対照も終了値 0。実 XCTest・実 CI の run ではなく、判定器の挙動を確認した。

## 修正案

- XCTest の `Executed N tests, with K tests skipped and F failures` / skip 欄がない要約を解釈し、同じ行の `N - K` を判定対象にする。summary が複数行あるとき、同じテストを suite ごとに再加算せず最上位の集計を取る。要約が壊れたときは成功扱いにしない。
- `swift test` の終了値、既存の timeout、サンプリング、ストレス回数を変えない。100 件の要求を下げて緑にせず、正常 run の実際の非 skip 数を確かめる。必要な特定ケースの検出を増やす判断は、そのケースを名指しする別の契約として扱う。

## 完了条件・次のアクション

- [launcher の自己テスト](../../bin/ci/test-e2e-launchers) (`test_xctest_executed_counts`) から、100 件全 skip、103 件で 4 skip（実行 99）が拒否され、103 件で 2 skip（実行 101）、100 件で skip 欄なしが通ること。0 件、要約なし、異常な数値、複数 suite を含むログの扱いも固定する。
- まず合成 XCTest ログで判定だけを実行する。現行判定の再現と、取り込む修正を外した対照が赤になることを確認する。実 CI の結果を記録するときは実行した run の URL と数を添える。

## 対応と検証

- stress の filter・20 回・timeout・下限 100 は変更しない。XCTest の最上位集計から skip を引き、壊れた集計や部分ログで成功にしない。個別テストの成功や swift test の終了判定はこの件数ゲートとは別。
- 変更前の[macOS の実行ログ](https://github.com/jiikko/swift-smbee/actions/runs/50182716119/job/154759532530)から stress 20 回を再判定し、全 20 回とも選択 124・skip 2・実行 122 を確認。旧判定は全 100 skip と 103 件中 4 skip の両方で 0（成功）、修正後は両方 1（拒否）。新しい CI run が成功したという記録ではない。

## merge の前の反証レビュー (2026-12-18、opus、PR #29)

- P1・P2 なし。skip を引く処理を戻すと自己テストが赤になる (レビューが辿った)
- P3: 自己テストは Linux (mawk) で、本番の検査は macOS (BSD awk) で走る → macOS で `bin/ci/test-e2e-launchers` を回し、57 件が通った (2026-12-18)
- P3 (受け入れた): `SMBEE_DEBUG` の行が suite の行と `Executed` の行の間に挟まると、緑になる向きではなく赤になる向きで落ちうる (未再現)。
  1 回の run は 124 選んで 2 skip、上限まで 22 件の余裕
- squash で merge (a5340b0)
