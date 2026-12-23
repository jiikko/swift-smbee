# 094 ci: リソースライフサイクル退行を静的lintと実行時contractで検出する

> **旧番号 004**: 本 issue は元は `004-ci-resource-lifecycle-regression.md` だった。`004` が 3 ファイルで衝突していたため 094 へ寄せた (2026-09-08)。過去のメモで「issue 004」が resource lifecycle の話ならこの issue。

起票: 2026-06-30
関連: `.github/workflows/ci.yml` / `Tests/SMBeeTests` / `Sources/SMBee/POSIXSocketTransport.swift` / `Sources/SMBee/SMBClient.swift`
GitHub Issue: https://github.com/jiikko/swift-smbee/issues/1

## 背景

`smbcli` / `SMBee` は socket fd、transport、`FileHandle`、`Task`、`CheckedContinuation` など、Swift の ARC だけでは安全性を表現しきれないリソースを扱う。

通常の unit / E2E では機能的に成功していても、以下のようなリソースライフサイクル退行を見落としやすい。

- 成功時は動くが、throw / cancellation 経路で `transport.close()` が呼ばれない
- `POSIXSocketTransport` の socket fd が失敗経路で close されない
- `FileHandle` が error 経路で close されない
- `withCheckedContinuation` / `withCheckedThrowingContinuation` の pending continuation が close / cancel 時に resume されない
- `Task.detached { ... self ... }` が想定より長く `self` / transport / session を保持する
- `SMBClientSession.close()` 後の二重 close / use-after-close が不安定になる

SwiftLint の通常 rule だけでは、こうした所有権・ライフサイクル退行を十分には検出できない。そのため、静的lintだけに寄せず、実行時 contract test と補助的な sanitizer job を組み合わせる。

## 方針

優先順位は以下。

1. 実行時 contract test
2. Semgrep custom rules
3. ASan / LSan smoke
4. TSan smoke
5. SwiftLint analyzer / custom regex rule

最初から sanitizer を CI gate にしない。まず、repo 内のリソース所有境界を deterministic に検証する。

## Phase 1 — 実行時 contract test を追加する

`Tests/SMBeeTests/SMBeeResourceLifecycleTests.swift` を追加する。

### test helper

- `CloseCountingTransport`
  - `closeCallCount`
  - `connectCallCount`
  - `sendCallCount`
  - `receiveCallCount`
  - `close()` が複数回呼ばれても安全かを検証できるようにする。
- `LeakTrackingTransport`
  - `deinit` 時に tracker へ通知する。
  - weak reference / expectation で解放可能性を確認する。
- `ContinuationTrackingTransport`
  - pending receive continuation を持つ。
  - `close()` / cancellation 時に continuation が resume されることを確認する。
- `FailingAfterConnectTransport`
  - connect 成功後、send / receive / protocol response の途中で throw する fixture 用。

### 検証対象

- success path
  - `SMBClient.list/read/stat/delete` などが成功した後、transport が close されること。
- throw path
  - connect 後の `SESSION_SETUP` / `TREE_CONNECT` / `CREATE` / `READ` / `WRITE` 失敗でも close されること。
- cancellation path
  - pending receive 中の task cancellation で continuation が resume され、transport が close されること。
- persistent session
  - `SMBClient.connect(...) -> SMBClientSession` では、operation ごとに close されないこと。
  - `SMBClientSession.close()` で close が 1 回だけ呼ばれること。
  - `close()` 後の operation が `connectionLost(operation: "SESSION")` 相当で失敗すること。
  - `close()` の二重呼び出しが idempotent であること。
- object lifetime
  - operation 完了後に transport / session を保持する不要な強参照が残らないこと。

### CI job

`.github/workflows/ci.yml` に専用 job を追加する。

```yaml
resource-lifecycle:
  runs-on: ubuntu-latest
  steps:
    - uses: actions/checkout@v4
    - uses: swift-actions/setup-swift@v2
      with:
        swift-version: "6.0"
    - name: Resource lifecycle tests
      run: swift test --filter SMBeeResourceLifecycleTests
```

通常 unit test と分ける理由は、失敗時に「機能不具合」ではなく「リソースライフサイクル contract 破壊」と分かるようにするため。

## Phase 2 — Semgrep custom rules を追加する

SwiftLint だけでは所有権解析が弱いため、リソースリークの静的検出は Semgrep custom rules を優先する。

### rules 例

- `FileHandle(forWritingTo:)` / `FileHandle(forReadingFrom:)` を作った関数で `close()` / `defer close()` が見当たらない。
- `socket(...)` を作った後、失敗経路に `close(...)` がない。
- `withCheckedContinuation` / `withCheckedThrowingContinuation` の continuation を field に保持する型で、`close()` / `cancel()` / `deinit` に resume 経路がない。
- `Task.detached { ... self ... }` で transport / session owner を長く捕まえる。
- `SMBClient.connect(...)` の戻り値 `SMBClientSession` を捨てる、または `close()` なしで scope を抜ける疑いがある箇所。

### CI job

最初は advisory 扱いにする。

```yaml
semgrep-resource-lint:
  runs-on: ubuntu-latest
  continue-on-error: true
  steps:
    - uses: actions/checkout@v4
    - name: Run Semgrep resource lifecycle rules
      uses: semgrep/semgrep-action@v1
      with:
        config: .semgrep/resource-lifecycle.yml
```

誤検知が落ち着いたら required job 化する。

## Phase 3 — Sanitizer smoke job を追加する

ASan / LSan は native memory / C interoperability / fd 周辺の補助検出として使う。

### ASan / LSan

最初は `workflow_dispatch` または `continue-on-error: true` にする。

```yaml
sanitizer-smoke:
  runs-on: ubuntu-latest
  continue-on-error: true
  steps:
    - uses: actions/checkout@v4
    - uses: swift-actions/setup-swift@v2
      with:
        swift-version: "6.0"
    - name: Address sanitizer smoke
      run: swift test --sanitize=address
      env:
        ASAN_OPTIONS: detect_leaks=1
```

### TSan

ThreadSanitizer は重いため、PR必須jobではなく手動/定期実行から始める。

```yaml
thread-sanitizer-smoke:
  runs-on: ubuntu-latest
  if: github.event_name == 'workflow_dispatch'
  steps:
    - uses: actions/checkout@v4
    - uses: swift-actions/setup-swift@v2
      with:
        swift-version: "6.0"
    - name: Thread sanitizer smoke
      run: swift test --sanitize=thread
```

## 完了条件

### Phase 1 完了条件

- [x] `SMBeeResourceLifecycleTests.swift` を追加する。（2026-10-12）
- [x] ~~`CloseCountingTransport` を追加する。~~ 不要: 既存の `SMBValidateNegotiateScriptTransport.closeCount` で数えられるので、fake を重複させない
- [x] success path で `transport.close()` が呼ばれることを assert する。（`testOneShotSuccessClosesTransportAfterGracefulTeardown`、2026-10-12）
- [x] throw path で `transport.close()` が呼ばれることを assert する。（既存: `testValidateNegotiateRejectsDowngradedNegotiateSecurityModeFixture`、`testSessionSendFailureClosesTransportAndFailsOtherPendingRequests`）
- [x] cancellation path で pending continuation が resume されることを assert する。（既存: `testClientSessionStreamDeadlineWaitsForCloseCompletion`、`testCallerCancellationDrainsCommittedReadsWithoutCancelPackets`、`testVNITransportReceiveTokensAndTerminalClose`）
- [x] `SMBClientSession.close()` が idempotent であることを assert する。（既存: `testClientSessionCloseSendsTreeDisconnectAndLogoff` が close を 2 回呼ぶ）
- [x] `SMBClientSession.close()` 後の operation が明示的に失敗することを assert する。（`testOperationAfterSessionCloseFailsExplicitly`、2026-10-12）
- [x] ~~CI に `resource-lifecycle` job を追加する。~~ 不要: 通常の Test job の `swift test` で走る。専用の job は macOS runner の費用が増えるだけ

### Phase 2 完了条件

Semgrep は採らず、SwiftLint の規則 1 本と実行時の検査に置き換えた（2026-12-23。理由は末尾の節）。

- [x] ~~`.semgrep/resource-lifecycle.yml` を追加する。~~ 不採用: `SMBClientAPI.swift` を読めないまま rc=0 で終わる
- [x] `FileHandle`: SwiftLint `file_handle_closed_by_defer`（必須。fixture つき）
- [x] ~~`socket` の規則~~ 作る所が 1 か所なので実行時のテストで見る。接続に失敗した socket を閉じることの assert を足した
- [x] ~~`CheckedContinuation` の規則~~ `bin/ci/check-no-leaked-continuation`（必須）。field に残ったままの continuation は見えない
- [x] ~~`Task.detached` と、`connect` の戻り値を閉じない形の規則~~ 解放のテストで見る（`SMBeeResourceLifecycleTests`）
- [x] ~~CI に `semgrep-resource-lint` job を advisory として追加する。~~ 上の検査は既存の必須の job で走る

### Phase 3 完了条件

- [x] `sanitizer-smoke` job を追加する。（`e2e.yml` の `e2e-cli-leaks`。advisory）
- [x] `ASAN_OPTIONS=detect_leaks=1` で実行する。（unit ではなく `smbcli` の smoke）
- [x] SwiftPM / runner / dependency の都合で安定しない場合は `workflow_dispatch` に落とす。（手元の 5 回は報告 0 件。CI での安定は 0327 で見る）
- [x] TSan は手動/定期実行にするか判断する。（足さない。`test.yml` の `macos-tsan` が既に必須で走っている）

## やらないこと

- SwiftLint 通常 rule だけでリソースリーク検出を完結させること。
- wall-clock time やRSSの固定値を leak 判定に使うこと。
- sanitizer smoke を最初から required job にすること。
- Semgrep custom rule の初回導入時から誤検知ゼロを要求すること。

## 注意点

- ASan / LSan は Swift ARC の論理的な循環参照をすべて検出できるわけではない。
- Semgrep custom rule は所有権移譲を完全には理解できないため、誤検知を前提にする。
- 実行時 contract test はテストした経路しか保証しない。
- それでも、この repo では socket fd / transport / continuation / session close の境界が明確なので、まず contract test を入れる費用対効果が高い。

## 2026-10-12: Phase 1 を閉じ、残りの判断を書く

- Phase 1 の各項目を今のコードと突き合わせた（上の完了条件に根拠を書いた）。未着手だった 2 つを足した。commit
  `test(lifecycle): issue 094 — 公開 API の成功時の後始末と、close 後の操作の失敗を固定する`（成功時の teardown を外す・`ensureOpen` を no-op にする変異で red）
- Phase 2（Semgrep）と Phase 3（sanitizer）は未着手。CI の費用と運用の判断が要るので、ユーザーの判断を待つ:
  - 今ある sanitizer: `test.yml` の `linux-asan`（`detect_leaks=0`。LeakSanitizer は XCTest / Swift の runtime 側の leak を拾うため）と `macos-tsan`（通常の Test workflow の中）
  - Phase 3 の `detect_leaks=1` を進めるなら、harness 側の leak の切り分けと、ASan を手動・advisory・必須のどれで回すかを決める
  - Phase 2 を進めるなら、rule の対象と正例・負例の fixture、誤検知の整理、advisory の期間の後に必須にするかを決める

## 2026-12-23: Phase 2・3 の決着

ユーザー許可 (2026-12-06) により、案を opus の反証レビューに通した上で推奨を採った。反証で骨格は崩れず、下の「レビューで直した点」を反映した。

### Semgrep を採らない理由（実測）

- Semgrep 1.190.0 で Sources の 67 ファイルを走査すると、`SMBClientAPI.swift` を構文解析の失敗で丸ごと読み飛ばし、ほかに 4 ファイルを一部だけ読めない。それでも rc=0
- `FileHandle` を開く 4 か所のうち 2 か所がそのファイルにあり、直すべき 1 か所（`resumePrefixMatches`）もそこにあった
- 再検討の条件: Semgrep の Swift parser が、1 つの関数の中の `catch … where` と `if …, try await !f()` の組を読めるようになること

### LeakSanitizer を unit で回さない理由（実測、Linux の container、Swift 6.2）

- unit 全体で 15,432 件・約 2.3 MB。session を使わないテスト 1 本でも 505 block 出る
- 残った `SMBSession` 27 個のうち `SMBUnsentRequestActivationTests` と `SMBWireDiagnosticsTests` の分は、`addTeardownBlock` が session を捕まえるテストとほぼ一致する
  （XCTest が block を離さないためと見ている。同じ形の対照 1 クラスでは再現せず、原因は確定していない）。
  `SMBSessionOperationTests` の数本は、テストの hook が session を捕まえる形と見ている（未確認）
- 本体の `SMBSession` は、close・解放だけ・受信待ちのままの close のどれでも解放された

### 入れたもの

- `SMBeeResourceLifecycleTests` に 4 本: 公開の `connect` から作った session と transport が、close・close なしの解放・取り消した操作の後の close・`connect` の失敗の後に解放される。
  `connect` で自分を捕まえる closure を持たせる変異で 4 本とも赤
- `file_handle_closed_by_defer` と、`resumePrefixMatches` の読み取りを `defer` で閉じる変更。`FileHandle` は解放時にも閉じる見込みなので、fd のリークの修正とは言わない（閉じる時点を決めた）
- `check-no-leaked-continuation`: 起動のたびに、わざと漏らすプログラムで runtime の文言を較正する
- `smbcli-leak-smoke.sh` と `e2e-cli-leaks`。漏れを報告するプログラムで LeakSanitizer が働くことと、`smbcli` に ASan が入っていることを先に確かめる

### 残る限界

- LeakSanitizer の検知力は弱い。全部の session に循環を作る変異でも、smoke の `smbcli` の起動のうち報告が出たのは 2 回だけ。同じ変異は既存の `SMBTransportWarningTests` が必ず赤にする
- `watch` は signal で終わるので、終了時の検査を通らない

### レビューで直した点

- 漏れの終了コードを 99 にした（ASan が指定なしで使う 1 は、smoke の `rm --directory` が期待する 1 と区別できず、漏れても緑になる）
- advisory は job ではなく漏れの判定だけに付けた（`continue-on-error` だとビルドや較正の失敗も隠れる）
- continuation の検査を、取り消しを最も多く回す stress の step にも入れた

### CI (2026-12-23)

`4c9b3dd` の Test・E2E・Performance・Issues が成功（Test は macOS の runner が割り当てられず、3 回目の attempt で成功）。
continuation の検査は macos-26・macos-15 の unit と取り消しの stress 20 回で 0 件、`e2e-cli-leaks` は報告 0 件。
