# 214 (chore): test-cleanup 監査で残すと決めたテストと、外した候補の記録

起票日: 2026-12-05

## 概要

test-cleanup 監査 (2026-12-05。forge Minimum+。swift-language-expert・architecture-reviewer・swiftui-test-expert の 3 体 + クロスレビュー) の記録。対象は `Tests/SMBeeTests` (88 ファイル)。監査はテストを消しておらず、build・test も回していない。
次の監査が同じ候補を出し直さないように、「残す」と決めた理由と、再提起に要る証拠を書く。

全数: 統合の出力は high 0・medium 1・low 9・外した候補 8・意見が割れた点 2。

| 統合の出力 | 行き先 |
|---|---|
| medium-1 (`@testable` の互換テスト)・割れた点 2 (構造で閉じるか) | [212](212-test-source-compatibility-tests-use-testable-import-and-miss-public-demotion.md) |
| low-1〜6 (消す・書き換える・強める候補)・割れた点 1 (fake のテストの扱い)・外した候補 1 (反証レビューで理由が崩れ、213 の 7 に移した) | [213](213-test-cleanup-candidates-fake-only-duplicate-and-weak-oracle-tests.md) |
| low-7・low-8 | この issue の記録 1・2 |
| low-9 (既存の issue と重なる) | この issue の記録 3 |
| 外した候補 2〜8 | この issue の「残すと決めたテスト」「外した提案」 |

## 記録

### 1. SMBeeDocumentationExamplesTests の例は、docs と機械で照合されていない

- 該当: `Tests/SMBeeTests/SMBeeDocumentationExamplesTests.swift` の `testDocumentedExamplesCompileAgainstPublicAPI`
- テストは残す (`@testable` を使わずに公開 API を呼ぶテストは、これと `SMBeePublicAPITests` の 2 ファイル)。docs のコードの例とテストの中の写しは手で揃えているので、片方だけ変わってもどの検査も落ちない
- 単独の issue にしなかった理由: 揃えるには docs のコードブロックから生成するか照合する仕組みが要り、docs の例が変わる頻度を見てから決めたい (クロスレビューの判断)
- 再提起に要る証拠: docs の例とテストの写しが実際にずれた例 (commit)

### 2. source の形を見るテスト (testSourceShape*) は残す

- 該当: `SMBUnsentRequestActivationTests` の `testSourceShape*` 7 本 (統合の出力は 6 本と書いたが、`func testSourceShape` は 7 件)、`SMBCleanupPreparationTests.testSourceShapeOperationLifecycleWritesStayInsideTransition` ほか
- 残す理由: 挙動のテストからは見えない書き方 (遷移の関数の外で状態を書かない、など) を固定している。挙動のテストと重なる `contains` もあるが、初期値と同じ値を書く行のように挙動から見えないものがある
- 未決の論点 (起票しない): (a) 守りたい不変条件を、フィールドを `private(set)` にする・遷移の関数だけが組み立てられる型にする形でコンパイラに守らせる案。[121](../121-refactor-smbsession-state-collaborators.md) の作業で改名のたびに文字列を直す手間を前提にするか、可視性で守る案を先にするかは、121 に着手するときに決める (b) brace の深さを数えるループが `SMBUnsentRequestActivationTests` に 2 回書かれている。3 つ目を足すなら共通の helper に寄せる (c) コメントや文字列そのものを assert する形は増やさない (213 の 5)

### 3. 既存の issue と重なる候補 (本番が呼ばない経路だけを通るテスト)

3 体とも新しい発見に数えず、同じ番号に行き着いた。該当のテストは、各 issue を直すときに、本番の式を壊す変異を当てて残るテストが赤になることを見てから消す。

- [135](../135-cleanup-unsent-request-record-actor-used-only-by-tests.md) (`SMBUnsentRequestRecord`)
- [143](../143-test-credit-payload-capacity-rule-copied-test-only-helper.md) (`creditWindowChunkSize`)
- [152](../152-refactor-facade-lease-procedure-assembled-by-callers.md) (`bestEffortTreeDisconnect`)
- [182](../182-test-receive-dispatch-tests-bypass-production-frame-path.md) (`dispatchReceivedPacket`)
- [185](../185-cleanup-test-only-copies-of-production-formulas.md) (`nextWriteRange`・`ntProofStr`・`balanceAfterSending`)
- [186](../186-chore-dead-code-audit-low-findings-and-rejections.md) (記録 3・5・6・7・8・9)・121

統合の出力は 181 と 184 も挙げていたが、どちらの本文にも該当のシンボルは出てこないので外した (grep で 0 件)。186 の記録 11 に「本番が使わない写しをテストが検査する形を落とす検査」の案があり、下の「外した提案」と 213 を直すときに一緒に読む。

## 残すと決めたテスト (削除の候補から外した)

| テスト | 残す理由 | 再提起に要る証拠 |
|---|---|---|
| fake・ハーネス・計測の fixture の自己検査 (`InMemoryTransport` の send gate、`SMBValidateNegotiateScriptTransport`、`SMBTestTimeoutHelperTests`、`SMBeePerformanceRegressionTests` の fixture の検査ほか) | fixture が想定外の要求を拒むこと・hang guard の装置を固定している。消すと、ほかのテストの緑が偽になりうる | 自己検査が見ている fixture の性質を壊して、利用側のテストが赤になること |
| `SMBNegotiateValidationTests` の `…AcceptsSignedExactAndLongerResponseBuffer` と `…OutputCountExactly24` | 本文は同じ形だが、outputLength が 32 と 24 で境界の組になっている。名前が実態とずれているだけ | なし (名前を直すのは任意) |
| `SMBeeTests.testVersionIsNotEmpty` | `version = ""` の退行を捕まえるのはこの 1 本 (`smbcli --version` を見るテストはほかに無い) | `smbcli --version` の出力を見るテストが入ったとき |
| `SMBReadPipelineTests.testSuspendedReadRecoveryCountsAreAssertedAfterOperationJoin` | 本番は通らないが、隣のテストの assert の順序を固定してその検出力を守るテスト | 同じ保護を持つ別の検査が入ったとき |
| `SMBRequestTimeoutTests.testDefaultRequestTimeoutIsSixtySecondsAndOptOutIsExplicitNil` | 実装の定数を期待値にしているが、意図して値を固定したと doc comment に書いてある。適用の経路は別のテストが見ている。名前の後半 (opt-out は明示の nil) は assert していない | なし |
| encode と decode の往復だけの codec のテスト (`SMB2Header`・SecurityDescriptor ほか) | 対称な誤りは、固定のバイト列の fixture のテストと E2E が別に見ている | 固定のバイト列のテストが無い codec を示す |

「残す理由」は 3 体の読み合わせで、変異は当てていない。監査が残すとした `testClientSessionReadPrefixStopsAfterShortSuccessWhenMaxLengthExceedsFile` は、反証レビューで理由が崩れたので 213 の 7 に移した。
213 で変異を当てた結果 (2026-12-10)、このテストは別の理由で残した: short read で止まるのを最後の chunk のときだけにする変異 (213 の m7c) で、全体を貯める入口 `readPrefix` で赤になるのはこのテストだけだった。
監査の挙げた壊し方 (終わりの判定を `remaining` との比較に替える) では緑のままなので、再提起するなら m7c を当てて、ほかのテストが赤になることを示す。

## 外した提案

- **「fake の型のうち、検査するテストが 1 本だけのものを挙げる検査」を新設する**: 今回の該当が 1 件 (213 の 1) だけで、誤検出の量も測っていない。2 件目が出てから検討する

## 攻めたが見つからなかった範囲

- 新しい削除の候補は、fake だけを検査する 1 本 (213 の 1) と重複 2 本 (213 の 3・4) だけだった。常に真の assert は 213 の 6 (assert が無い) のほかに挙がっていない
- 3 体がファイルごとに「候補なし」と返した範囲の一覧は、この issue には写していない (監査の出力は残らない)。再監査するなら、ファイルごとの結果を issue に残す形で回す

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

P1 1 件を反映した: 残すとした ReadPrefix のテストの理由が崩れ、213 の 7 に移した。ほかに、source の形のテストの本数 (7 本)、記録 3 の番号とシンボルの対応 (181・184 を外し、186 の 7・8 を足した)、186 の記録 11 との重なりを直した。崩せなかった主張: テストの名前の実在、境界の組・version・timeout の理由、対応表の件数。

## 進捗

- [x] 記録 (2026-12-05)
- 2026-12-10: 212 で解消 (`SMBeeSourceCompatibilityTests` を `import SMBee` にし、契約のテストの `@testable` を lint で止めた)
- 2026-12-10: 213 で解消 (候補 1〜7 を変異で確かめて扱いを決めた。上の表の外した提案「検査するテストが 1 本だけの fake を挙げる検査」は、該当が 213 の 1 だけのまま (再提起の条件は変わらない))
