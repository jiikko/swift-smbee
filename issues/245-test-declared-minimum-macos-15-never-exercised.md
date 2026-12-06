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
- [x] 結果で方針を決める: test.yml に macos-15 の job を足し、push ごとに回す (下の「残し方の判断」)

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

5 回目: run https://github.com/jiikko/swift-smbee/actions/runs/47679464819 (commit 202019d、filter なし、success)。
`Using /Applications/Xcode_26.3.0.app (Swift 6.2.4)`、`Executed 1151 tests, with 31 tests skipped and 0 failures`。前に落ちた `testActiveLeaseCallbackDoesNotJoinAnotherFacadeClose` と `SMBSessionExecutorTests` (nil の指定を含む) も passed。

### 残し方の判断 (2026-12-07)

ユーザー許可 (2026-12-06) により、opus の反証レビューの上で推奨を採った。

- 採った案: test.yml に `macos15-build-test` (runs-on macos-15) を足し、push ごとに回す。`bin/ci/verify-agent-push` は Test の workflow の結論を見るので、この job が落ちれば push の検証も落ちる
- 対応方針の「push のたびに回す必要は薄い」を変えた理由: probe が見つけた 2 件 (Swift 6.2.4 の型の検査の時間切れ・nil の `executorPreference` の SIGSEGV) は、どちらも macos-26 と Linux の CI では緑のまま通った。master は直接 push で、branch protection は無く、verify-agent-push が唯一の門。週次の schedule (案 b) では、退行が master に載ってから最長 1 週間見えない
- 費用: public repo なので macOS の runner は無料。job は約 4 分で、Test の workflow の中の最長の job (約 16 分) より短い。macOS の job が 5 本になり、runner の空き待ちは増えうる (無料の枠の同時数。GitHub の文書では確かめていない)。Performance (約 30 分) が検証の待ちを決めるので、待ちは延びない見込み
- 形: Xcode の選び方を `bin/ci/select-xcode-for-swift-version` に出した。今の Swift が `.swift-version` を満たせば何も切り替えない (macos-26 の image にある beta の Xcode を選ばないため)。build-test・macos-tsan・probe もこれを使う。unit test の見張り (480 秒・`sample`・テストごとの上限) は `bin/ci/macos-unit-tests` に出し、build-test と macos-15 の job が使う (テストごとの上限は 4 秒。2 周目の反証レビューで 3 秒から上げた)。cancel / teardown の stress は macos-15 では回さない
- 寿命: `.swift-version` を 6.3 に上げる ([232](232-ci-swift-toolchain-version-declared-in-three-places.md) の場面) と、macos-15 の image に Swift 6.3 の Xcode が無ければ job が落ちる。image から Swift 6.2 系の Xcode が消えたときも落ちる (`--same-minor`)。落ちたときの文言は、迫られる判断 (最低の macOS を上げるか、job を外すか) を書く。`macos-15` の label の廃止の予告 (brownout) でも赤くなる
- 範囲: runner の macOS 15.x と、`.swift-version` と同じ major.minor の Xcode のうち最も新しいもの (今は 26.3 / Swift 6.2.4) だけを見る。15.x の全部の release と、利用者の新しい compiler は見ない
- probe (`macos15-probe.yml`) は、落ちたテストを調べる手動の道具として残した (`test_filter`・`lldb_test`・crash report の回収)
- `bin/ci/verify-agent-push` の失敗の抜き出しに `signal code` を足した (signal での終了の行を出す)

### 反証レビューの結果 (2026-12-07)

opus に新しい job と 2 つの script を壊させた (実行はせず、diff・script・run 47679464819 と 47673953389 のログを読んだ)。P2 2 件・P3 5 件。

- 採った (P2): 満たす中で最も新しい Xcode を選ぶと、image に Swift 6.3 の Xcode が入ったときに job が気づかないうちに 6.3 へ移り、6.2.4 でしか出なかった型の検査の時間切れを見なくなる。`--same-minor` を足し、macos-15 の job と probe は `.swift-version` と同じ major.minor の Swift を選ぶ。beta と release candidate の Xcode は選ばない
- 採った (P2): テストごとの 3 秒の上限に対し、最も遅いテスト (`SMBReadPipelineTests.testEarlyShortFinalStopsReadAdmissionBeforeSendReturns`) が macos-26 で 2.049 秒・macos-15 で 2.205 秒かかる。script のコメントの「~0.4s」は job を足す前から古かった。コメントを実測に直し、macos-15 の job は `--case-limit 4` (狙う最短の待ちの 5 秒より短い)。このテストが約 2 秒かかる理由は調べていない
- 採った (P3): build-test と macos-tsan で、Xcode を選ぶ手順が Resolve の後にあった (切り替えると、解決と build が別の toolchain になる)。checkout の直後へ移し、名前を「Select an Xcode whose Swift satisfies .swift-version」にした。docs の「macOS の job は最初に通す」を、対象の job を名指す文に直した。空の `.swift-version` を rc=2 で拒む
- 確かめる (P3): script はまだ CI で一度も走っていない (probe の run 5 は前の inline の手順)。push の後の verify で、macos-15 の job が `Using /Applications/Xcode_26.3.0.app` を出して緑になることを見る
- 記録だけ (P3): runner の空き待ちが延びない見込みは未実測。run 47673953389 では 4 本の macOS の job のうち 3 本が run の開始から約 10 分後に始まった
- 壊せなかった: `set -euo pipefail` の下の `macos-unit-tests` は前の inline の手順と同じ挙動 (pipe が無い・`|| true` と `wait … || test_status=$?` の扱いが同じ)。SIGSEGV は `swift test` の非 0 で赤くなる (probe の run 2)。型の検査の時間切れは `--skip` しても test の file を compile するので赤くなる。`xcode-select` は後の step にも残る (probe の run 2 の Build が 6.2.4 で compile した)。verify の `signal code` は source と test の文字列に無く、雑音を足さない
- 手元で確かめたこと: 偽の swift を PATH に置いて 10 通り (満たす / 満たさない / `--same-minor` で 6.3.3 と 6.20.1 を拒む / 空の `.swift-version` / 引数 2 つ / swift が失敗する) で期待の rc と文言。Xcode を探す枝はこの Mac に Xcode が無いので CI でだけ通る

### 反証レビューの結果 (2 周目、2026-12-07)

直した差分に opus をもう一度当てた (読み取りだけ。過去の run のログと runner-images の README を読んだ)。P2 1 件・P3 8 件。

- 採った (P2): macos-26 の build-test に残した 3 秒にも余裕が無い。最新の run 47679465032 (202019d) で最も遅いテストは 2.322 秒で、macos-15 の 2.205 秒より遅い (「macos-15 だけ遅い」は逆だった)。中身は 1 MiB の payload を組む CPU の仕事で、runner の速さで揺れる。`macos-unit-tests` の上限を指定しなければ 4 秒にし、macos-15 の job の `--case-limit 4` を外した (狙う最短の実際の待ちは 5 秒のまま)
- 採った (P3): `xcode-select` の後に Swift を読み直して判定し、満たさなければ rc=1。
  `DEVELOPER_DIR` や PATH の前の swift のせいで切り替わらないまま緑になる形を止める。
  `Xcode_26.4_RC.app` のような RC の名前も除く。`--same-minor` で見つからないときの文言を、`.swift-version` を上げた直後と image が系統を落としたときの両方に合わせた。test.yml の job のコメントを「6.2 系で最も新しい Xcode (今は 6.2.4)」に直した。`macos-unit-tests` の rc 2 の説明に「log にテストが 0 件」を足し、`--case-limit 0` を最初に拒む。docs に RC を書いた
- 記録だけ (P3): 除外は名前で見るので、beta の本体を指す名前に beta の無い symlink は除けない。今の 2 つの image の README に beta の Xcode は載っていない。`find -type d` で実体だけを見る案は採らない: 今選んでいる `Xcode_26.3.0.app` が symlink で、選べなくなる
- 記録だけ (P3): swiftlint と swiftlint-analyze の job も macos-26 で build するが、Swift のバージョンを確かめる段を持たない。前から持っていない (今回の回帰ではない)
- 壊せなかった:
  - `accepts` の比較。`sort -V` で 6.2.10 を受け、`--same-minor` で 6.20.1・6.3・6.10・7.0 を拒む
  - macos-15 の README の path で、`sort -rV` が最初に `Xcode_26.3.0.app` を出す
  - errexit と pipefail の下の失敗の扱い。`check-xctest-durations` は 0 件で赤になる
  - swift-testing のテストが無いので、duration の検査に取りこぼしが無い
  - build-test と macos-tsan の挙動、verify-agent-push が新しい job を見ること
- 手元で確かめたこと: `--case-limit` の 0・0.0・00・x は rc=2、0.5・4・1.5 は受ける。
  除外の正規表現は `Xcode_26.4_RC.app`・`Xcode_26.4-rc2.app`・`Xcode_26.1_Release_Candidate.app`・`Xcode-beta.app` を除く。
  `Xcode_26.3.0.app`・`Xcode_16.4.app`・`Xcode_26.2.app` は残す


### 反証レビューの結果 (3 周目、2026-12-07)

2 周目の直しに opus をもう一度当てた (読み取りだけ)。P1 なし・P2 1 件・P3 5 件。偽の緑と、正規の Xcode を除く形は見つからなかった。

- 採った (P2): build-test の Test step のコメントに「3s per-case budget」が残っていた。上限は 4 秒になったので「per-case limit」に直した (数字はスクリプトだけに置く)
- 採った (P3): 切り替えた後の素の `swift --version` が errexit の下にあり、失敗すると案内を出さずに swift の rc で終わった。出力を 1 回だけ取って表示と判定に使う形にした
- 採った (P3): ヘッダと `--help` に「切り替えても反映されない」ときの rc=1 と、RC を除くことを足した
- 採った (P3): RC の除外が `Xcode_26.4.RC.app`・`Xcode_26.4rc.app`・`Xcode_26.4 RC.app` を取りこぼした。
  `rc` の前後が英字でないときに除く形 (`(^|[^a-z])rc[0-9]*([^a-z]|$)`、`release[_ -]?candidate`) にした。
  macOS の grep で、上の 3 つと 2 周目の名前を除き、`Xcode_26.3.0.app`・`Xcode_16.4.app`・`Xcode.app`・`Xcode_26.0.1.app`・`Xcode_26.4_arc.app`・`Xcode_26.4_ARC.app` を残すことを確かめた
- 採った (P3): `--case-limit` に上限が無く、5 以上を渡すと 5 秒の cleanup の時間切れを待ったテストを通した。5 未満だけを受ける (5・5.0・600 は rc=2)
- 採った (P3): 見つからないときの文言。`--same-minor` なしでは「job を外す」を勧めず、runner の image を移す (最小の macOS の job なら Package.swift の最小も上げる) と書く。
  `--same-minor` でパッチだけを上げたときの場合を足した
- 確かめていない: runner の image の Xcode の実際の名前の付け方、`xcode-select` の後の読み直しが CI で通るか (push の後の run で見る)
