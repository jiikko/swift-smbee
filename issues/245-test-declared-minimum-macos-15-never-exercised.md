# 245 (test): 宣言した最低バージョンの macOS 15 で一度も build・test していない (iOS の扱いも未決)

起票日: 2026-12-05

## 概要

`Package.swift` は `platforms: [.macOS(.v15)]` を宣言し、README も「macOS 15 以降」と書いている。CI の macOS の job は全部 `macos-26` で、macOS 15 で build・test した記録が無い。
macOS 26 でだけ使える API や実行時の動作に依っていても、今の検査では分からない。

iOS は `platforms` に宣言が無い。一方で [done/071](done/071-bug-32bit-int-conversion-traps.md) は「consumer（obaket）は macOS / iOS の 64bit のみ」と書いていて、iOS の利用者がいる前提の記録が既にある。宣言と記録が食い違っている。

general の監査 (2026-12-05。forge Minimum+。読んだ木は master の 2a677cb) の発見。3 体が挙げた。重さは割れた (medium と、low の未確認リスク)。

## 詳細

- `Package.swift`: `platforms: [.macOS(.v15)]`。
- `.github/workflows/*.yml`: `macos-15` の指定は 0 件 (`grep -c 'macos-15'`)。macOS の job は `macos-26`。
- compile の時点では、deployment target より新しい API を `@available` 無しで使うと error になるので、API の有無は macOS 26 の runner の build でも守られている。守られていないのは、実行時の動作の差 (Swift の runtime は OS に入っているものを使う) と、toolchain が macOS 15 で動くか。
- 最低バージョンの経緯: [done/106](done/106-feat-unsent-request-retirement-primitive.md) に、2026-10-10 にユーザーが macOS 13 → 15 への引き上げを承認した記録がある (`TaskExecutor` が macOS 15 からの API で、利用側の obaket は macOS 15 以上が前提)。macOS 15 は意図して選んだ下限。
- iOS: `TaskExecutor` を `Sources/SMBee/SMBSessionExecutor.swift`・`SMBClient.swift`・`SMBLocalTransferHelpers.swift` の 3 つが使う (監査の報告では iOS 18 以降の API)。`platforms` に iOS が無いので、iOS から取り込むと SwiftPM が当てはめる古い最低バージョンで compile され、落ちる見込み (build していない)。

### 発火条件

- macOS 15 の利用者が、macOS 26 では出ない実行時の不具合を踏む (未確認リスク。具体的な不具合は見つかっていない)。
- iOS の target が SMBee を依存に足したとき。

## 対応方針

確かめることが先。

1. macOS 15: `workflow_dispatch` で 1 回だけ、`macos-15` の runner で今の toolchain (`.swift-version`) が動くかと、`swift test --skip SMBeeE2ETests` が通るかを見る。
   - 通るなら、schedule か dispatch の job として残すかを決める (push のたびに回す必要は薄い)。
   - runner に toolchain が無い・入れられないなら、常に赤か skip になる job は置かない。README に「CI は macOS 26。macOS 15 は deployment target として compile を通しているだけ」と書くか、最低バージョンを上げるかを決める (ユーザー判断)。
2. iOS: done/071 の記述 (利用者は macOS / iOS) が今も正しいかを、親の repo の iOS の target が SMBee を link しているかで確かめる (親の repo の実物は未確認)。
   - link しているなら、今は `platforms` の宣言なしで build が通っていることになる。どの最低バージョンで通っているかを確かめ、`.iOS(…)` の宣言と iOS 向けの build の検査を足す。宣言が無いことで既に build が落ちているなら bug として扱う。
   - link していないなら、done/071 の記述は古い。README に対応の範囲 (macOS だけ) を書く。

## 関連ファイル

- `Package.swift`、`README.md`、`.github/workflows/test.yml`
- `Sources/SMBee/SMBSessionExecutor.swift`、`Sources/SMBee/SMBClient.swift`、`Sources/SMBee/SMBLocalTransferHelpers.swift` (`TaskExecutor`)
- [done/106](done/106-feat-unsent-request-retirement-primitive.md) (macOS 15 への引き上げの承認)、[done/071](done/071-bug-32bit-int-conversion-traps.md) (利用者は macOS / iOS の 64bit)
- [232](232-ci-swift-toolchain-version-declared-in-three-places.md) (toolchain のバージョンの持ち方)

## 進捗

- [x] macos-15 の runner で 1 回回す (workflow「macOS 15 probe」。1 回目は test target の compile で落ちた。下の「probe の結果」)
- [x] iOS から link しているかを確かめる: link していない。README に iOS は対象外と書いた
- [ ] 結果で方針を決める

### 進め方の判断 (2026-12-07)

ユーザー許可 (2026-12-06) により、opus の反証レビューの上で推奨を採った。レビューは私の推奨を 2 点で直した。

- macos-15 で要るのは toolchain の導入ではない。test.yml の `build-test` は toolchain を入れず、runner の Xcode の Swift が `.swift-version` 以上かを見るだけ。
  macos-15 では「Swift 6.2 以上の Xcode がイメージにあり、選べるか」を見ることになる。
  そのため probe は、入っている Xcode と Swift を先に出し、`.swift-version` を満たす Xcode を選んでから build する。
- probe は test.yml に job として足さない。test.yml は `workflow_dispatch` と `cancel-in-progress` を持ち、master で dispatch すると push の run を取り消す。
  別のファイル (`.github/workflows/macos15-probe.yml`) にした。`bin/ci/verify-agent-push` は Test / E2E / Performance の push の run だけを見るので、判定に入らない。
- iOS は確かめられた。この機械には親の repo の checkout が無いが、レビューと私が `gh api` で obaket の `shared/Package.swift` を読んだ。
  `platforms` は macOS だけで、コメントに「`.iOS(.v17)` は aspirational な宣言だった」「iOS に着手するときに再追加」とある。
  done/071 の「macOS / iOS」は古い。対応方針の「link していないなら」の枝に当たるので、README に iOS は対象外と書き、done/071 に追記した。

### probe の結果 (2026-12-07)

1 回目: run https://github.com/jiikko/swift-smbee/actions/runs/47677211625 (commit ace65ac、failure)。

- runner の Xcode: 16.0〜16.4 と 26.0〜26.3。何も選ばないと Xcode 16.4 (Swift 6.1.2) が使われる。probe は `.swift-version` (6.2) を満たすものから `Using /Applications/Xcode_26.3.0.app (Swift 6.2.4)` を選んだ。toolchain は runner のイメージにあり、入れる必要は無い
- ライブラリの `SMBee` は error 0 で compile できた
- test target が compile で落ちた: `Tests/SMBeeTests/SMB311EncryptedLargeIOE2ETests.swift` の `let payload = (0..<(2 * 1024 * 1024 + 123)).map { UInt8($0 & 0xff) }` で `the compiler is unable to type-check this expression in reasonable time`。
  macos-26 の job の Swift 6.3.3 と、同じ 6.2.4 の Linux の `swift:6.2` の image では通っている (macOS の SDK と組んだときにだけ型の検査が長くなる。原因の内訳は調べていない)。同じ形で範囲の上限の演算が少ない式 (`SMBE2ETarget` の `(200 * 1024 + 7)`、`SMBeeE2ETests` の `(1024 * 1024)` と `(0..<2_097_153)`) は通った
- そのため unit test は走っておらず、「macOS 15 の実行時の差」はまだ確かめていない

直したこと: 数を `let payloadCount: Int` に出し、`payload` に `[UInt8]` と型を書いた。`.swift-version` の下限 (6.2) を上げる案は採らなかった。ライブラリは 6.2.4 で compile でき、落ちたのはテストの 1 式だけだったから。

直した後の検査: Linux container (Swift 6.2.4) で `swift build --build-tests` rc=0 (変えたファイルが compile された行をログで確かめた)、strict SwiftLint 違反 0。macOS の Swift 6.2.4 で通るかは 2 回目の probe で見る。

2 回目: run https://github.com/jiikko/swift-smbee/actions/runs/47677722696 (commit 9c9845a、failure)。

- `Using /Applications/Xcode_26.3.0.app (Swift 6.2.4)`、`Build complete! (144.99s)`。上の直しで test target も compile できた
- unit test の途中で test の process が `error: Exited with unexpected signal code 11` (SIGSEGV) で落ちた。始まったテスト 169 本のうち、結果が出ずに終わったのは
  `SMBCleanupPreparationTests.testActiveLeaseCallbackDoesNotJoinAnotherFacadeClose` (最後に始まったテスト)。同じテストは macos-26 と Linux では通っている
- このテストは task-local の lease (`SMBOperationTaskContext.withLease`) を持ったまま別の facade の close を呼び、close の worker を起こす。TaskExecutor は macOS 15 で入った runtime の機能で、macOS 15 では OS に入っている Swift の runtime が動く。原因は確かめていない (crash report を取っていない)
- 次の観測: probe に `test_filter` の入力と、落ちたときに crash report (`~/Library/Logs/DiagnosticReports/*.ips`) を artifact に上げる段を足した。落ちた suite だけを回して、毎回落ちるかと crash したスタックを見る

3 回目: run https://github.com/jiikko/swift-smbee/actions/runs/47678288473 (commit fb6b156、`test_filter=SMBCleanupPreparationTests`、failure)。

- 同じテスト (suite の最初のテスト) で、また signal 11 で落ちた。2 回続けて同じ位置なので、たまたまではない
- runner の `~/Library/Logs/DiagnosticReports` に checkout より新しい .ips は無かった (collected 0)。次は lldb の下でそのテスト 1 本を走らせ、全 thread のスタックを出す段 (入力 `lldb_test`) を足した

4 回目: run https://github.com/jiikko/swift-smbee/actions/runs/47678648514 (commit 97b11ef、そのテスト 1 本を lldb の下で)。

- 落ちた thread: `EXC_BAD_ACCESS (code=1, address=0x0)`、`libswiftCore swift_getObjectType + 40` ← `libswift_Concurrency swift_task_create_commonImpl + 280` ← `SMBOperationLeaseHarness.transitionOperationLifecycle(event=beginClose)` (`SMBCleanupPreparation.swift` の `Task.detached(executorPreference: executor)`)。register の x0 は 0
- `executor` は `facadeExecutors[owner]` で、このテストは facade を executor なしで登録するので nil。Swift 6.2.4 で build したコードを macOS 15 の OS の Concurrency runtime で動かすと、nil の `executorPreference` で task を作るときに落ちる (macos-26 の runtime と Linux では落ちない)

### 直したこと (2026-12-07)

- `SMBOperationLeaseHarness` の close の worker: executor があれば `Task.detached(executorPreference:)`、無ければ `Task.detached` で起こす。nil を渡さない。新しい runtime では、両者は同じ動き (優先度・task-local・executor の指定)
- production にも届く: 同じ tree の close が 2 本重なり、片方の `retireFacade` が、もう片方の `registerFacade` と `closeFacade` の間に入ると、`facadeExecutors[owner]` が消えた後に close が来る (opus の反証レビューが示した順序。再現はしていない)。直す前は macOS 15 で落ちていた。直した後は executor の指定なしで worker を起こす (2 回目の cleanup が走る挙動は前からあり、この変更の範囲の外)
- 他の `executorPreference:` / `withTaskExecutorPreference` の 44 か所は、宣言を読むと全部 non-optional の `SMBSessionExecutor` を渡している。Optional なのは harness の登録の引数だけ。テストの `withTaskExecutorPreference(nil, …)` は、stdlib の実装では task を作らずに抜ける (レビューの記憶。macOS 15 では未確認)
- 戻ってくるのを機械で止めるものは無い (macos-26 と Linux の CI では緑のまま)。守りはコードのコメントと、この probe
- 検証: Linux container で unit 1139 本 失敗 0 (skip 30)、macOS の swift build rc=0、strict SwiftLint 違反 0。smoke は回していない (wire に出るものは変わらない。push の E2E の workflow が回る)
- 残り: filter なしの probe で全体が macOS 15 で通るかを見る。suite の途中で落ちていたので、`SMBCleanupPreparationTests` より後の suite はまだ macOS 15 で走っていない
