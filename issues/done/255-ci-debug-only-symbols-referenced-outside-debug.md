# 255 (ci): `#if DEBUG` の中だけにある名前を DEBUG の外から参照する所を push の前に見つける

起票日: 2026-12-06
関連: [188](188-bug-self-initiated-transport-close-cause-never-reaches-waiters.md), [106](106-feat-unsent-request-retirement-primitive.md), [186](../186-chore-dead-code-audit-low-findings-and-rejections.md), [119](119-refactor-split-smbclient-and-test-monoliths.md), [100](100-retro-098-091-097-2026-09-30.md), [101](101-retro-075-2026-10-01.md)

## 概要

テストが `#if DEBUG` の中にしか無い production の関数を guard 無しで呼ぶと、`make test`・Test workflow・E2E は緑のまま、
push の後に Performance の Release のテストの build だけが compile error で落ちる。同じ事故が 2 回あった:

- done/106: 988bcba (issue 106 Commit 5 の M1+M2) が WRITE のテストから `senderTaskCountForTesting` / `transferLifecycleCountsForTesting` を
  guard 無しで呼んだ。cd6355c でそのテストを `#if DEBUG` に入れた。988bcba と cd6355c は、後に性能の gate を超えて e8e248c で戻した
- 188: dece707 の `testWireDrainDeadlineReportsThatTheSessionClosedTheWire` が `beginWireDrainTerminalizationForTesting` を呼んだ
  (3c0701a で `#if DEBUG` に入れた。verify-agent-push rc=1 で push の後に分かった)

今は書いた文 (repo の CLAUDE.md の「変更したら『その箇所をどうカバーするか』」節の末尾と、docs/testing.md
「Performance はテストを Release で build する」。どちらもこの issue と同じ日に入れた) でしか止めていない。
push の前に機械で止める検査を足すかを決める。

## 今ある検査 (どれも push の前には止めない)

- `bin/hooks/pre-push`: push する範囲に `Sources/SMBee/` の変更があるときだけ E2E の印のファイルを見る。テストだけの push では何もしない。
  しかも hook は `make setup-hooks` (`core.hooksPath` を設定する) を打った checkout でしか走らない。この Mac の本体の checkout では
  `git config --get core.hooksPath` が rc=1 で、走っていない (2026-12-06 に確かめた)
- `make test` / `make lint-analyze` / `make smoke`: どれも debug でしか build しない
- `.swiftlint.yml` の custom_rules: 該当する規則なし (宣言の場所と参照を突き合わせる必要があり、1 行の正規表現の規則では書けない)
- Release でテストを build するのは CI の Performance (`bin/ci/resource-performance-container` の `swift test -c release` と、
  `performance.yml` の `swift test -c release --filter SMBeeNetworkPerformanceE2ETests`) と、手で起こす `network-performance-study.yml`
  (`bin/ci/network-performance-study-run`) だけ。test.yml の job (`swiftlint`・`swiftlint-analyze` など) はどれも debug

## 案

**A. 字句の検査スクリプト**

1. `Sources/SMBee` と `Tests/` の `#if DEBUG … #else … #endif` を入れ子を追って読み、DEBUG の枝の中でだけ宣言された名前 (func / var / let / 型) を集める。
   Tests にも DEBUG の中だけの helper がある (`SMBTransferM4Tests.swift` の `waitForRecovery`・`SMBM4VirtualClock` など)。
   DEBUG の外にも同じ名前の宣言があるものは外す。外す単位は名前だけでなく、宣言を囲む型も含めて決める (下の見落とし)。
   関数の中の局所の `let` / `var` は集めない (`SMBClient.swift` の `cancellationHook` のような局所名が、別の所の引数ラベルや語と当たって誤検出になる)
2. `Tests/` と `Sources/` で、DEBUG の外の行からその名前を参照している所を、コメントを除いて探す。1 件でもあれば失敗
3. 置き場所は「決めること」で選ぶ

今の対象は `#if DEBUG` を持つ Sources の 5 ファイル (SMBClient.swift 16 か所・SMBTransferWindow.swift 3・SMBDebug.swift 3・SMBPerfLog.swift 2・
SMBSessionExecutor.swift 2) と、`#if DEBUG` を使うテストの 7 本。Sources の DEBUG の区画に入れ子の `#if` は無く、`#else` を持つのは
SMBDebug・SMBPerfLog・SMBSessionExecutor。

見落とすもの (脅威モデルとして先に書く):
- 同じ名前が別の型で DEBUG の外にもあると、外す処理のせいで見逃す。実例: `SMBClient.swift` の `executionContextForTesting()` は DEBUG の中にあり、
  `SMBSessionExecutor.swift` の `executionContextForTesting(_:)` は DEBUG の外にある。名前だけで外すと、SMBClient 側を DEBUG の外から呼んでも気づかない。
  外す処理そのものは要る (`SMBSessionExecutor` の DEBUG の名前の一部は `#else` 側にも宣言がある)
- `#if DEBUG && …`・`#if !DEBUG`・`#elseif`・独自の `-D` の条件は扱わない (今 Sources には無い。Tests の `#if !DEBUG` は
  AESCCMBenchmarkTests.swift に 1 か所)
- key path・文字列・`@dynamicMemberLookup` 経由の参照
- 字句だけで見るので、文字列の中の名前で誤検出しうる

**B. Release でテストを build する**

コンパイラが判定するので正確。テストを走らせない build だけの形にする: `swift build -c release --build-tests -Xswiftc -enable-testing`
(done/100・done/101: `-enable-testing` が無いと `@testable import` が Release で通らない。done/106 と cd6355c は macOS と Linux でこの形が通ったと記録している)。
費用の見積もり: CI の Linux で cache 無しの Release の build は 194.21 秒 (done/052)・194.44 秒 (docs/performance-resource-baseline.md)・
251.54 秒 (issue 234 の current)。手元の pre-push で毎回払うには重い。この Mac は CommandLineTools だけで XCTest が無いので、
build-tests を通すには Linux container で回すことになる (XCTest のある macOS なら手元で通る)。
未確認の候補: `-c release -Xswiftc -Onone` で最適化を待たずに compile だけを通す形 (時間と、同じ誤りを拾えるかは測っていない)。

**C. 何もしない (書いた文のまま)**

push の後なら Performance が止める (verify-agent-push が rc=1 を返す)。失うのは push 1 回分の往復と、master が赤い間の時間。
master に直接 push する運用なので、赤い間は他の作業者の push の CI も同じ赤を踏み、直す push は `cancel-in-progress` で前の run を取り消す。
頻度は、Tests の `#if DEBUG` の行に関わる事故として git log で見た限り 2 回 (2026-10 の 988bcba → cd6355c と、2026-12-06 の dece707 → 3c0701a)。

## 決めること

- どれを採るか (A / B / C)
- A か B を pre-push に入れるなら、hook の配線 (`make setup-hooks`) を前提にしてよいか。今のこの Mac の本体の checkout のように配線していない
  checkout では、pre-push に入れても止まらない。test.yml に入れるのは push の後で、Performance が数分で落ちるのと得るものがほぼ変わらない
- A の誤検出を逃がす印 (理由付きのコメント) を用意するか
- A を作るなら、186 の案 (a) (Sources の宣言と、参照元が `*ForTesting` だけのものを突き合わせる検査) と字句の読み取りを共通にするか

## 受け入れ条件 (A を入れる場合)

- 壊した入力で赤を確かめる。最低でも次の形を含める (SMBClient.swift だけを読む検査が通ってしまわないように):
  - 188 の dece707 の `SMBWarningTests.swift` (囲む前) を今の Sources に当てたもの
  - SMBClient.swift 以外のファイルの DEBUG にだけある宣言を DEBUG の外から呼ぶもの (`SMBTransferWindow` の `slotSnapshotForTesting` など)
  - Tests の DEBUG の中だけの helper を、同じファイルの DEBUG の外から呼ぶもの
  - 型の違う同名の宣言 (`executionContextForTesting`) の DEBUG の側を DEBUG の外から呼ぶもの (外す単位を型まで含めたことの確かめ)
- 赤にしてはいけない入力も確かめる: `#else` と対になった名前を DEBUG の外から呼ぶもの、入れ子の `#if` の中の参照
- 今の master で 0 件 (誤検出が無い)。DEBUG の外に同名の宣言がある名前の一覧を出して、見逃しの範囲を記録する
  (186 の、Performance のテストが呼ぶ setter が一覧に入るかも書く)
- 検査が走ったことが出力で分かる (見た区画の数・名前の数を出す。0 区画は失敗)
- 自作の検査なので opus の敵対的レビューを通す

## 反証レビュー (2026-12-06、opus 3 体: 事実・設計・重複) で採らなかったもの

- 「196 (performance.yml の network 計測の step が tee で rc を失う) のせいで、C の『Performance が止める』は resource の側だけで成り立つ」:
  performance.yml の該当の step は `shell: bash` (pipefail) になっていて、tee が rc を隠す形は今は無い。resource の計測の job も同じ Release の build で落ちる
- 188 で継続 (2026-12-06): 188 は done (dece707 の Release の build の失敗は 3c0701a で直した)。再発を止める検査はここで決める

## 決定 (2026-12-06)

ユーザー許可 (2026-12-06) によりレビューの上で推奨を採った: A・B・C のどれでもなく、**D (検査を作らずに済む構造に変える)** を採った。
A の設計を opus 2 体で反証したところ、「A の前に、debug でだけ在る宣言そのものを無くす構造を比べていない」と崩された
(rule adversarial-review-own-safeguards §0)。事故の 2 回はどちらも「Tests が Sources の debug でしか無い宣言を呼ぶ」形で、
宣言を全部の build に置けば、この形は compile error にならず起きなくなる。186 (「`#if DEBUG` で囲む案は採らない」) と同じ向き。

- `Sources` の private / fileprivate でない宣言は `#if DEBUG` の外に置く。debug でだけ持つ storage を触る行だけを宣言の中で
  `#if DEBUG` に入れ、`#else` は `preconditionFailure` か何もしない形にする
- `#if DEBUG` と `#else` に同じ宣言を 1 つずつ置く形 (対) も採らない。最初の実装は対を許し、修飾子・引数と戻り値の型・`async` /
  `throws` を字面で照合していたが、2 周目の反証で属性・型のメンバー・setter・推論される型・他の条件との組みの違いを取りこぼすと
  崩された。照合を足すほど検査が大きくなるので、対を無くした (SMBDebug の `SMBCallbackDurationMeasurement.init(logger:sessionID:label:)` /
  `finish()`、SMBSessionExecutor の `setExecutionObserverForTesting(_:)` / `recordExecutionContextForTesting(_:)` を 1 つの宣言にした)
- Tests には `#if DEBUG` も `#if !DEBUG` も書かない
- 戻らないようにする検査は 2 つ。どちらも `make test` と CI の Test workflow で走る:
  - (a) `SMBDebugOnlyDeclarationTests` (`make test` に入る):
    - `Sources/*` の全部の dir を読み、`#if DEBUG` の区画 (`#if !DEBUG` の `#else` を含む) の中の、型か file の scope にある
      private でない宣言 (func / init / subscript / var / let / case / typealias / associatedtype / 型 / 準拠を足す extension /
      operator / precedencegroup) を挙げて失敗する。見た区画・宣言の数を出し、どちらかが 0 なら失敗
    - 読めない形は推測せず `unsupported` として失敗にする: `DEBUG` と他の条件の組み・`#elseif` と DEBUG の組み・次の行へ続く
      `#if` の条件・行の途中の `#if` / `#elseif` / `#else` / `#endif` (`static let a = 1; #if DEBUG` は compile が通る)・
      `#if` の枝をまたいで開いたままの括弧・ファイルの終わりで閉じていない括弧・一部の build にしか無い属性や修飾子
      (`#if !DEBUG` の中の `@available(*, unavailable)`・`@_Concurrency.MainActor`。`@inline` など compile のしかただけを変える
      属性は除く)・宣言と結び付けられない `{` (知らない形の型の頭) の中の `#if DEBUG`・`#endif` の無い `#if`・閉じないコメントや文字列・
      行をまたぐ 1 行の文字列 (bare の regex literal `/"/` がこう読める)・regex literal (`#/…/#`)・改行の無い `\r`
    - `#if !DEBUG` の中 (Release にだけ在る) の private でない宣言も違反にする (Release でだけ protocol の要件が増えると、
      debug で準拠するテストの fake が Release で準拠しなくなる)
  - (b) SwiftLint `no_debug_only_tests` (Tests): `#if` / `#elseif` の行に `DEBUG` (`SMBEE_DEBUG` は除く) があれば error
- pre-push の hook の配線 (決めることの 2 つ目) は要らなくなった: (a) は `make test`、(b) は SwiftLint の build tool plugin で、どちらも
  手元の build で走る
- 誤検出を逃がす印 (決めることの 3 つ目) は作らない。逃がしたい宣言は private にするか、宣言を外に出す
- 186 の案 (a) と字句の読み取りを共通にするか (決めることの 4 つ目): 今は共通にしない。scanner は Tests の中にあり、186 の案 (a) を
  作るときに読み取りを使い回せるかをそこで決める
- scanner の自己テスト (`SMBDebugOnlyDeclarationScannerSelfTests`) は `make test` から外し、`make test-self` と Test workflow で回す
  (dotfiles の rule self-tests-not-in-push-gate。ユーザー指示 2026-12-06)

### 検出しないもの (脅威モデル)

- 関数の本体の中の `#if DEBUG` で宣言した局所を、外で使う形 (SMBClient.swift の `cancellationHook` / `timerIdentity` の形)
- 同じファイルの private / fileprivate の debug でだけ在る宣言を、`#if DEBUG` の外で使う形
- 上の 2 つは Sources を `swift build -c release` すると compile error になる (XCTest は要らないので macOS で回せる)。ただし push の前の検査
  (`make test`・pre-push) はこれを回さず、回さなければ今までどおり push の後の Performance で落ちる。CLAUDE.md と docs/testing.md に
  「Sources の `#if DEBUG` を書き換えたら push の前に `swift build -c release`」を書いた
- `DEBUG` 以外の `-D` の条件 (`SMBEE_LEGACY_TRANSPORT_API` など) の中の宣言
- 字句で読むので、型を解決しない。次の形は見ない (反証で挙がり、今の Sources に無く、型を解決しない字句の読み取りでは閉じられない):
  - 本体の中の `#if DEBUG` で推論される型が変わる形 (`static let limit = { #if DEBUG return 1 #else return UInt8(1) #endif }()`、
    初期値の後置の `#if` (SE-0308))。宣言の行は全部の build に在るので、違反にも unsupported にもならない
  - `macro` の宣言・`@_exported import`・`@_spi`・`#sourceLocation`・NUL の byte
  - bare の regex literal (`/…/`)。`{` も `"` も含まないもの (`/a/`) は読み飛ばせるが、`/x\/*/` (コメントの始まりと読む)・
    `/"""/` (複数行の文字列と読む)・`/\{/ … /\}/` (括弧が釣り合う) は読み違えたまま素通りする。字句だけでは `/` が割り算か
    regex かを決められない
  - 修飾子と同じ名前の型 (`class lazy<T> where T.Element == Int`)・generic の属性 (`@W<T>`)・同じ宣言の `=` の後に続く知らない形の
    頭 (macro の展開など。`=` から次の宣言の keyword か `;` までの間。関数の本体が始まるとそこで切る)・空白の無い `#if(DEBUG)`
    (compile は通るが unsupported と読む。誤検出なので push は止まり、空白を入れれば読める)
  - accessor (`get` / `set` / `didSet`)。Swift は accessor の block の中の `#if` を compile しない (swiftc で debug・release の
    両方が error になるのを確かめた) ので読まない
  - private な宣言が Release にだけ在ることで memberwise init が変わる形 (`#if !DEBUG private init(...)`)
- 宣言はあっても、Release で中身が `preconditionFailure` の関数をテストが Release で呼ぶと実行時に止まる。今は Performance の suite から
  呼ばない (docs/testing.md に書いた)。compile が通るかだけを守り、Release で走るかは守らない

## 実装

- Sources: SMBClient.swift の 15 本と SMBTransferWindow.swift の 3 本を `#if DEBUG` の外へ出した。storage を触る 4 本
  (`setReadTransferDrainTimerCancellationHookForTesting`・`setReadTransferDrainTimerWillJoinHookForTesting`・
  `setPostAuthPacketMutationHookForTesting`・`transferRetirementEffectPumpStartCountForTesting`) は本体の中だけ `#if DEBUG` /
  `#else preconditionFailure`。storage と hot path の読み取りは `#if DEBUG` のまま (Release の wire と性能は変えない)。
  SMBDebug.swift の `enqueueLine` は同じファイルの DEBUG の中からしか呼ばれないので `fileprivate` にした。SMBDebug の
  `SMBCallbackDurationMeasurement` と SMBSessionExecutor の 2 本は対を 1 つの宣言にし、Release の本体は引数を捨てるだけにした
  (`@inline(__always)`)
- Tests: 7 ファイルの `#if DEBUG` 25 区画 (入れ子を含む) を外した。AESCCMBenchmarkTests の `#if !DEBUG` は
  `_isDebugAssertConfiguration()` (SMBeePerformanceRegressionTests と同じ) にした
- 検査: `Tests/SMBeeTests/SMBDebugOnlyDeclarationScanner.swift` (字句の読み取り。コメントと文字列を空白にしてから `#if` と宣言を読む)、
  `Tests/SMBeeTests/SMBDebugOnlyDeclarationTests.swift` (gate 1 本・自己テスト 13 本)、`.swiftlint.yml` の `no_debug_only_tests`、
  Makefile の `test-all` の `--skip` と `test-self`
- 文書: CLAUDE.md の `#if DEBUG` の段落・`make test` の行、docs/testing.md「Performance はテストを Release で build する」、
  scripts/check-test-discovery.sh の `#if DEBUG` のコメント

## テストで守っているもの

- gate: 今の Sources (`Sources/SMBee`・`Sources/smbcli` の 55 ファイル) で違反 0・unsupported 0・区画 24・debug でだけ在る宣言 12
  (どれも private)。変更の前の master (a888b38) の Sources に当てると違反 27 (外へ出した 18 本・`enqueueLine`・対だった 4 本の debug 側と Release 側)。
  Tests (98 ファイル) は区画 0・unsupported 0 (gate には入れていない。下の採らなかったもの)。driver (tmp の使い捨て。commit していない) で確かめた
- 自己テスト (13 本): 報告する形 (型のメンバー・file scope の func・型・準拠の extension・`private(set)`・static・typealias・init・
  subscript・`var a = 0, b = 0` の両方・operator の func とその次の宣言・`extension [UInt8]` のメンバー・`where Element == UInt8` の
  extension の中と外・値の generic の型の中・`#else` に同じ宣言がある DEBUG の宣言とその `#else` 側・`#if !DEBUG … #else` の両側・
  Release にだけ在る protocol の要件)、報告しない形 (private / fileprivate・private extension・private な型の中・関数・`deinit`・
  closure の初期値の本体の中)、modifier と宣言の読み違い (`= .private`・`` `private` `` の次の宣言・`Box.init()`・`` `init` ``)、入れ子 (`os(Linux)` の中の
  `#if DEBUG`)、無視する条件 (`!SMBEE_LEGACY_TRANSPORT_API`・`SMBEE_DEBUG`)、CRLF の行、コメントと文字列 (入れ子の補間・
  raw string・複数行・入れ子のブロックコメント)、誤検出しない形 (同じ初期値の 2 つ目の closure の中の `#if DEBUG`・
  `#if DEBUG @inline(never) #else @inline(__always)`・getter の中の `set(…)` の呼び出し・`case open` / `case final(Int)` の
  次の行の `#if DEBUG case`・`case idle,` の次の行の `open`・1 行の raw value の enum・`FileKind(extension:)` のような宣言の keyword のラベル・束縛を持つ
  `if` 式の初期値)、判定しない形 19 個 (行の途中の `#if`・`#if !DEBUG` の中の `@_Concurrency.MainActor`・修飾子だけの行の
  上の `#if !DEBUG` の属性を含む)

## 検証 (2026-12-06)

- Linux container (`bin/ci/swift-image`): `make test` と同じ範囲 (`SMBeeE2ETests` を除く全部) で 1097 本・失敗 0・skip 30。
  scanner の自己テストを含む (Test workflow と同じ)
- テストの target を `-c release` で build して `SMBeePerformanceRegressionTests` 7 本: 失敗 0 (Performance と同じ build)
- macOS: `swift build` と `swift build -c release` が rc=0 (CommandLineTools)
- strict SwiftLint (CI と同じ `lint --strict`): 153 ファイルで違反 0
- driver (tmp の使い捨て) で scanner を今の Sources に当てて、違反 0・unsupported 0・区画 24・debug でだけ在る宣言 12。
  master (a888b38) の Sources では違反 27 (debug 23・Release の対 4)
- 変異 29 本 (mutate-verify-list): 全部が `--expect` の名指ししたテストで赤。途中の run で緑のまま通った 5 本
  (`.private` / `` `private` `` を keyword と読む・単独の `\r`・行の途中の `#if`・関数の本体で式を切らない) は、後の直しで別の
  検査が先に止めるようになり fixture が狙いに届いていなかった。fixture を狙いの検査だけが止める形に替えて、直しに関係する 12 本を回し直した
- E2E (Samba) は回していない: wire の経路は変えていない (Release で呼ばれない `preconditionFailure` と、引数を捨てるだけの本体を
  足しただけで、storage と hot path は `#if DEBUG` のまま)

## 反証レビュー

1 周目 (設計 D、opus 2 体): 採ったもの
- P2: 脅威モデルが「検出しない形も push の前に止まる」と書いていた → `make test` も pre-push も Release の build を回さないと書き直し、
  「Sources の `#if DEBUG` を書き換えたら push の前に `swift build -c release`」を CLAUDE.md と docs/testing.md に書いた
- P2: SwiftLint の規則が `#if !DEBUG … #else` を通す → `#if !DEBUG` も止める (正規表現は `DEBUG` を名指す `#if` / `#elseif` の行)
- P2: 引数のラベルだけで対を取るのは緩い → 照合を足した (2 周目で対そのものを無くした)

2 周目 (実装、opus 2 体): 採ったもの
- P1-1 型の対が取れると debug にしか無いメンバーが丸ごと見えない・P2-1 保存プロパティ / 推論された型 / typealias の右辺を比べない・
  P2-2 `#else` 側の対が別の条件の中でも対と数える・P2-5 改行の後ろの `async` / `throws` / 戻り値を比べない → 照合を個々に足すのを
  やめ、`#else` の対を認めない規則にした (Sources の対 4 本を 1 つの宣言にした)
- P2-3 `extension [UInt8]`・P2-4 accessor の単位の `#if DEBUG`・P2-6 読み取りが途中で崩れても黙る (unsupported を増やし、
  無限ループの guard を足した)・P3 の大半 (operator の名前・複数の名前の `var`・`= .private` と `` `private` `` の読み違い・CRLF・
  閉じないコメント・regex literal・dir の列挙を `Sources/*` に)
- P2-7 gate の所要が未計測 → Linux で 0.19〜0.36 秒 (macOS CI の 1 ケース 3 秒の上限に対し約 8 倍の余裕。macOS の runner では未計測)

2 周目の追い (回帰・配線、opus 1 体): P1 / P2 なし。P3 で採ったもの: CLAUDE.md の `#else` の書き方が docs より狭い・scanner の
コメントが issue に無い節を指す (この節で解消)・`make test-self` が serial-run を通らない・observer を待つテストは Release で
時間切れになる (docs に一言)・Sources から `#if DEBUG` が無くなると gate の下限で落ちる (gate のコメントに外し方を書いた)

2 周目の追い (素通り、opus 1 体): 6 つとも driver と swiftc で再現した (debug・release の両方で compile が通り、scanner は違反 0・
unsupported 0) → 全部直した: P1 `where Element == UInt8` の型の頭で `=` が読み取りを切って中身が見えない・値の generic
`<let count: Int>`・P2 `#if !DEBUG` で属性だけを囲む形・Release にだけ在る宣言を見ない・単独の `\r`・bare の regex literal
(`/\{/` と `/"/`)。加えて、知らない形の型の頭を通さないために、宣言と結び付けられない `{` の中の `#if DEBUG` を unsupported にした。
accessor の `get throws` と、後ろが `}` の `set` も見るようにした (3 周目で accessor の読み取りごと外した)

採らなかったもの:
- (2 周目 P3-6) gate で `Tests` も読み、`DEBUG` の区画 0 を確かめる: 一度入れたが外した。SwiftLint が拾えない形として想定した
  複数行の `#if` の条件は、Swift が compile error (`incomplete condition in conditional compilation directive`) にする
  (変異で確かめた)。1 行の `#if` / `#elseif` の DEBUG は SwiftLint が全部止めるので、新しく検出するものが無い
- (追い P3-d) AESCCMBenchmarkTests の `config=` が `DEBUG` ではなく `_isDebugAssertConfiguration()` の値になり、
  `-c release -Xswiftc -Onone` で `debug` と出る: `SMBEE_BENCH_CCM=1` のときだけ出る表示で、CI は読まない。直さない
- (素通り P3) 本体の `#if DEBUG` で推論される型が変わる形・`macro` の宣言・NUL・`@_exported import`・
  private な Release 専用の init: 「検出しないもの」に書いた (行の途中の `#if` は 3 周目で unsupported にした)

3 周目 (直した scanner、opus 1 体。誤検出と素通りの両方を探させた): 採ったもの
- 素通り P1 行の途中の directive (`static let a = 1; #if DEBUG` … `func b() {} #endif`。swiftc で両方の build が通る) が見えない →
  unsupported にした
- 素通り P2/P3 修飾した属性 (`@_Concurrency.MainActor`) で修飾子の読み取りが止まり、`#if !DEBUG` で囲んでも見えない → `@A.B` を読む
- 誤検出: 同じ初期値の 2 つ目の closure (`= a.map { … }.filter { #if DEBUG … }`) を結び付けられない `{` と読む → `=` の後を
  `;` か次の宣言まで式として扱い、その間の `{` は closure と読む
- 誤検出: `case open` / `case final(Int)` の行の次の `#if DEBUG case traced` で、前の行の `open` / `final` を修飾子と読み
  unsupported にする (Sources の SMBTransport.swift の `State`・`SMBValidatedResponseEffect.Kind` に case を 1 つ足すと踏む) →
  修飾子は次の字句と同じ行のときだけ数える
- 誤検出: `#if DEBUG @inline(never) #else @inline(__always) #endif` を一部の build にしか無い属性と読む → compile のしかただけを
  変える属性 (`inline`・`_optimize`・`_effects`・`discardableResult`・`inlinable`・`usableFromInline`) は比べない
- 誤検出: getter の中の `#if DEBUG` の `set(…)` の呼び出しを accessor と読む → accessor の読み取りを外した (accessor の block の
  中の `#if` は Swift が compile しないので、読んでも誤検出しか生まない)

採らなかったもの (「検出しないもの」に書いた): bare の regex literal の 3 形 (`/x\/*/ … /y*/`・`/"""/`・`/\{/ … /\}/`)、
`class lazy<T> where T.Element == Int`。どれも今の Sources に無く、型と演算子を解決しない字句の読み取りでは閉じられない

4 周目 (3 周目の直しの後、opus 1 体): 採ったもの (どれも driver と swiftc で再現した。両方の build で compile が通る)
- 素通り P2: 3 周目の「修飾子は次の字句と同じ行のときだけ」で、修飾子だけの行 (`nonisolated(unsafe)`・`public`) の所で読み取りが
  止まり、その上の `#if !DEBUG` の `@available(*, unavailable)` を見ない → 行の中で前にあるのが修飾子と属性だけなら、行の終わりの
  修飾子も数える (`case open` は前が `case` なので数えない)。前の行に書いた `private` の誤検出も一緒に消えた
- 誤検出と素通り P2: 1 行の raw value の enum (`enum E: UInt8 { case a = 1, b = 2 }`) で、raw value の読み飛ばしが行の終わりまで
  `}` を食べ、enum の scope が開いたままになる (後ろの宣言を enum のメンバーと読み、debug でだけ在る型の中なら丸ごと見えない) →
  `,`・`;`・`{`・`}` でも止める
- 誤検出 P3: 初期値の中の `FileKind(extension: "txt")`・`Foo(class: 1) { … }` のラベルを宣言の keyword と読む → 後ろが `:` の語は
  keyword と読まない。unsupported の文に file の path が出ない (extension の読み取りの local が `path` を隠していた) も直した
- 誤検出 P3: 初期値の `if case let .a(v) = e { … }` の `case` を enum の case と読む → 式の中の `if` は本体の `{` まで読み飛ばす
- P3 (文言): `func f(x: Int = 0)` や `where T == U` の `=` の後の式の扱いが関数の本体の後まで続く → 本体の `{` で切る

採らなかったもの: `#if(DEBUG)` (空白なし) を unsupported と読む誤検出 (「検出しないもの」に書いた。止まる側の誤りで、空白を入れれば
読める)

5 周目 (4 周目の直しだけ、opus 1 体): 素通りは無し。ラベル・1 行の raw value・`if` 式の読み飛ばし・本体で式を切る、の 4 つは
壊せなかった (理由: 宣言の keyword と修飾子で後ろが `:` になる正しい形が無い・`if` 式は初期値の全体で本体の `{` が必ずある)
- 誤検出 P3 (採った): 行の終わりの修飾子の判定が、前の行の終わりが `,`・`+`・`=` の場合 (`case idle,` の次の行の `open`、
  `"x" +` の次の行の `prefix`) も「修飾子だけの行」と読み、次の `#if DEBUG` のメンバーを unsupported にする → 前の行の終わりが
  式やリストの続き (`,` `=` と演算子・`.` `:` `(` `[`) なら修飾子と読まない。修飾子と読み違えても違反を見落とす向きには
  ならない (private かどうかは予約語の `private` / `fileprivate` だけで決まる) ことも確かめた

6 周目は回していない: 5 周目の直しは 1 つの述語 (`startsModifierLine`) の中の 4 行で、誤読は止まる側 (unsupported) にしか
働かない (上の確かめ)。直しの効き目は自己テストと変異で固定した (rule adversarial-review-own-safeguards §8 の stopping rule)

## 進捗

- [x] D の設計・実装・文書 (fix(test): debug でだけ在る宣言を Sources から無くし、Tests の #if DEBUG を禁じて検査で止める (issue 255))
- [x] opus の敵対的レビュー 5 周 (設計 1・実装 4)
- [x] push の後の verify-agent-push: 4835ca9 (fix(test) の後に refresh-on-session のコメントの直しを積んだ tip) で rc=0。Test・E2E・
  Performance・Issues が success、Performance の regression gate は PASS (https://github.com/jiikko/swift-smbee/actions/runs/47636457197)。
  7d3dfa7 単独の verify は、コメントの直しを積むために途中で止めた (後の push が run を取り消すため)
- 残り: なし。186 の案 (a) は 186 で扱う
