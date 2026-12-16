# 220 (chore): test-helpers 監査の low の発見・寄せないと決めた範囲・外した候補の記録

起票日: 2026-12-05

## 概要

test-helpers 監査 (2026-12-05。forge Minimum+。swift-language-expert・architecture-reviewer・swiftui-test-expert の 3 体 + クロスレビュー) のうち、単独の issue にしなかったものの記録。対象は `Tests/SMBeeTests` (88 ファイル)。監査は共通化をしておらず、build・test も回していない。

全数: 統合の出力は high 0・medium 6・low 8・外した候補 7・意見が割れた点 3。

| 統合の出力 | 行き先 |
|---|---|
| medium-1 (性能のテストの写しと directory entry)・low-8 (gate の手順) | [216](216-test-perf-fixture-directory-entry-unreadable-by-production-decoder.md) |
| medium-2 (handshake の写し)・medium-3 (置き場)・medium-5 (frame の分割)・low-7 (再発防止の lint)・割れた点 1・2 | [217](217-refactor-test-wire-builders-copied-across-files-with-divergent-bytes.md) |
| medium-4 (hang guard の寄せの残り)・low-3 (`waitForOutboundFrameCount`) | [218](218-test-hang-guard-implemented-five-ways-with-one-self-check.md) |
| medium-6 (E2E の環境変数) | [219](219-test-e2e-target-env-parsing-copied-and-bad-port-skips-green.md) |
| low-1・2・4・5・6 (5 件) と割れた点 3 | この issue の記録 1〜5 |
| 外した候補 7 | この issue の「外した候補」の 6 項目と、「寄せないと決めた範囲」(統合の出力の 6 番目。別の節に書いた) |

## 記録

### 1. fake の transport の受信の状態機械が、fake ごとに手で書かれている

- 該当: `M1WireTransport` (`SMBeeWireCharacterizationTests.swift`)、`M2ReceiveTransport` (`SMBeePendingResponseStateTests.swift`)、`SMBContinuationScriptTransport` (`SMBClientCloseReconnectTestSupport.swift`)、`SMBWireDiagnosticsTests.swift`・`SMBOperationDeadlineTests.swift`・`SMBUnsentRequestActivationTests.swift` の中の fake。参照にする実装は `ControlledReceiveTransport` (`SMBeeTestSupport.swift`)。監査は 8 つ以上と報告した
- `docs/testing.md` は fake の receive について「lock の中で取り消しを最初に見る」と書いている。写しの中に、この順を守らないもの・close の後も読めるもの (`SMBContinuationScriptTransport`) がある、という報告
- 単独の issue にしなかった理由: それが意図か (派生のテストがその挙動を前提にしているか) を読んでおらず、影響するテストがあるかも分かっていない
- 再提起に要る証拠: 写しの receive を参照の実装の順に直す変異を当てて、赤になるテストの数。または、close の後に読める fake のせいで、本番では通らない経路を通って緑になっているテストの例
- 進めるなら: 受信の部品を 1 つの型にし、新しい fake はそれを使うと `docs/testing.md` に書く。既存の fake は触るときに移す

### 2. 手動の sleeper が約 10 種あり、取り消しを見る順が写しごとに違う

- 該当: `ManualSMBSleeper` (`SMBWireDiagnosticsTests.swift`)、`RequestTimeoutSleeperGate` (`SMBeeTestSupport.swift`)、`SMBContinuationSleeperGate` (`SMBClientCloseReconnectTestSupport.swift`) ほか
- 最初の報告は「`ManualSMBSleeper` は取り消し済みの task からの sleep も数える」だったが、クロスレビューで崩れた: lock の前に `Task.checkCancellation` を呼ぶので、取り消し済みの task からの呼び出しは数えない。数えうるのは、その検査の後から lock を取るまでの短い間に取り消された場合だけ
- `RequestTimeoutSleeperGate`・`SMBContinuationSleeperGate` も同じ形 (反証レビューが読んだ): 3 つとも、lock の外で `Task.checkCancellation` を呼び、lock の中では数えて signal してから `isCancelled` を見る。`docs/testing.md` が fake の receive について書く順 (lock の中で取り消しを最初に見る) とは食い違う。sleeper にもその順を求めるかは、判断が要る
- 再提起に要る証拠: 取り消し済みの task から呼ぶ自己検査を各 sleeper に足して、数え方が違うものを示す

### 3. M1 と M2 のテストのファイルが、待ち・結果の取り出しの helper を接頭辞だけ変えて写している

- 該当: `SMBeeWireCharacterizationTests.swift` の `m1PollLimit`・`M1WaitError`・`M1ResultBox`・`m1Start`・`m1WaitUntil`・`m1WaitForResult` と、`SMBeePendingResponseStateTests.swift` の `m2` の同じ組 (本体は同じ、という報告)
- 進めるなら、2 ファイルで共有する helper を support に 1 つ置くだけにする。待ち方 (yield を上限つきで繰り返す) を別の仕組みに替える案は外した (下の「外した候補」2)

### 4. 作った transport を順に渡す factory が 4 つあり、尽きたときの挙動が違う

- 該当: `TransportFactorySequence` (`SMBeeTestSupport.swift`)、`SMBTestTransportQueue` (`SMBNegotiateValidationTests`)、`SMBDeadlineTransportSequence` (`SMBOperationDeadlineTests`)、`SMBContinuationTransportFactory` (`SMBClientCloseReconnectTestSupport.swift`)
- 尽きたとき: trap するものと、新しい空の transport を返すものがある。trap はテストのプロセスごと落ちる
- 単独の issue にしなかった理由: 1 つに寄せて「尽きたら失敗を記録し、閉じた transport を返す」形にすると、下流の別の error として赤が出て原因が分かりにくくなる、という反対がクロスレビューで出た。`SMBTestTransportQueue` の「尽きたら空の `InMemoryTransport`」は 1 つのテストの前提になっている
- 進めるなら: 記録した失敗を tearDown で必ず assert する設計を含める

### 5. 数を待つ待ち手を、共通の `SMBContinuationCountBarrier` を使わずに自前で持つ型が 7 つある

- 該当: `SMBUnsentRequestActivationTests.swift`・`SMBClientCloseReconnectTestSupport.swift`・`SMBWireDiagnosticsTests.swift`・`SMBeeTestSupport.swift` の中の型 (報告。型の名前の一覧は残っていない)
- 意見が割れた: 値型 (append・ready・remove) に寄せる案と、寄せずに「取り消し済みの task から呼ぶ」テストを各型に足す案。寄せる部分が数行で、各型が lock の中での呼び方を守る必要は残るので、複雑性が下がるか疑わしい。テストを足す案を先に比べる
- [013](../013-linux-ci-intermittent-hang.md) の決定 (上限は 1 件ずつ付けず、テストごとの見張りで持つ) は、寄せる理由にしない

## 外した候補

1. **数を待つ待ち手を値型に寄せることを、候補として推すこと**: 記録 5 のとおり。参考の案として残す
2. **M1・M2 の helper の待ち方を `SMBContinuationCountBarrier` や `smbIssue102AwaitWithTimeout` の上に組み直す**: flaky を観測しておらず、characterization の変異の表 ([done/010](010-bug-linux-unit-suite-hang-multiflight-demux.md)) を取り直す手間に見合わない。再提起に要るのは、この待ち方が原因の flaky の記録
3. **共有の negotiate の応答の SecurityBufferOffset を独立の issue にすること**: 反証レビューで、値の違いではなく書く位置の違い (共有は 116 の位置、本番が読むのは 120) で、共有が誤りだと分かった。独立の issue にはせず、217 の対応方針 1 で直す
4. **fake の受信の状態機械が「本番に無い経路を通しうる」という重さの断定**: 記録 1 のとおり、影響するテストの数が出るまで上げない
5. **`ManualSMBSleeper` が取り消し済みの task からの sleep も数えるという主張**: 記録 2 のとおり崩れた
6. **既存の issue と重なる項目**: CREATE の応答の fake 8 か所 ([202](202-perf-create-response-attributes-discarded-then-requeried.md))、`BlockingReceiveTransport` ([213](213-test-cleanup-candidates-fake-only-duplicate-and-weak-oracle-tests.md))、`creditWindowChunkSize` ほか ([143](143-test-credit-payload-capacity-rule-copied-test-only-helper.md)・[185](185-cleanup-test-only-copies-of-production-formulas.md))、brace の深さの loop ([214](214-chore-test-cleanup-audit-kept-tests-and-rejections.md))、`InMemoryTransport` の置き場 ([136](../136-chore-responsibility-audit-low-findings-and-rejections.md)・[151](../151-chore-leaky-abstraction-audit-low-findings-and-rejections.md))、`dispatchReceivedPacket` ([182](182-test-receive-dispatch-tests-bypass-production-frame-path.md))

## 寄せないと決めた範囲

3 体とも同じ線を引いた。寄せても複雑性が下がらないか、差が意図したもの。

- `makeSession` の写し 6 つ (テストごとに引数の組が違う)
- 仮想の時計 (`*VirtualClock` が 4 つ。`SMBActivationTestClock` を数えると 5)
- 一時ディレクトリを作る 3 行
- little-endian の読み書き、`hexBytes`
- echo の応答の写し
- async の error の取り出し
- fake の receive の止め方 (`docs/testing.md` が、fake ごとの順を残すと決めている)

再提起に要る証拠: 写しどうしの差が原因で、テストが誤った緑・赤になった例。

## 未確認のまま残した点

- `awaitWithDeadlineHangGuard` が guard の Task を待つ意図 (218)
  → 218 で決着 (2026-12-12): 入れた commit (cdc2c48) に理由の記録は無く、guard の Task は sleep しか await しないので、正本への委譲にして待ちを外した
- `SMBPathSeparatorE2ETests` の frame の分割が途中で打ち切る意図と、`directTCPFrames` が `[]` を返す意図 (217)
- 記録 1 の、影響するテストの数

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

216〜220 をまとめて 1 体に反証させた。P1 は 6 件で、216 (gate には影響しない)・218 (3 件)・219 (1 件) と 217 (16 byte の写しの読み方) に反映した。この issue に反映したのは、sleeper 3 つが同じ形であること、対応表の件数の対応、SecurityBufferOffset の読み方、仮想の時計の数。
崩せなかった主張: 記録 2 の「取り消し済みの task からの sleep は数えない」、記録 4 の factory が 4 つで尽きたときの挙動が違うこと。

## 進捗

- [x] 記録 (2026-12-05)
- 2026-12-10: 213 で解消 (6 の `BlockingReceiveTransport` を消した)。216 で解消 (perf の directory entry の fixture)
- 2026-12-10: 217 で解消 (wire の組み立てと frame の分割を SMBTestWire に寄せ、写しの定義を lint で止めた)

- 2026-12-11: 219 は done (E2E の環境変数の読み取りを `requireE2E` に寄せ、port が読めないときは失敗にした)

- 2026-12-11: 182 は done (テスト用の受信の入口も本番と同じ commitReceivedFrame を通す)

- 2026-12-11: 185 は done (NTProofStr・writeChunk・balanceAfterSending の写しを消した)

- 2026-12-16 (この issue を閉じる): 記録 3 を直した。M1・M2 の待ちと結果の取り出しの写し (`m1`/`m2` の接頭辞の 6 つずつ。接頭辞の他は同じだった) を `Tests/SMBeeTests/SMBYieldPollingSupport.swift` の 1 組 (`smbStartTask`・`smbYieldUntil`・`smbYieldForResult`・`SMBTaskResultBox`・`SMBYieldPollTimeout`・`smbYieldPollLimit`) にし、2 つのファイルはそれを使う。待ち方 (`Task.yield` を回数で上限) は変えていない (外した候補 2 のまま)。記録 1・2・4・5 は「再提起に要る証拠」つきの見送りで、今の作業は無い

## 検証 (2026-12-17)

- 手元: Linux の container の unit 全体 (1335 本・0 failures) と、Apple container の Samba 4.19 (smb311-signing-required) に当てた `SMBeeE2ETests` (29 本・0 failures)。新しいテストは、直す前の形に戻す変異で赤になることを Linux で確かめた (256 のテストは macOS だけなので CI で通ったことだけを確かめた)
- CI: f97bb5a の Test の run (49839263237) は macos-15 で 1359 本・0 failures (所要の上限の検査だけが赤で、beaa9db で直した)、E2E・Performance・Issues は success。beaa9db の run は (49848684769 ほか) で Test・E2E・Performance・Issues が success (Test は runner が割り当てられず 15 分で cancelled になった job を 2 回再実行した)。Performance の regression gate は PASS で、read_stream・write_stream の throughput と CPU はどれも within noise
