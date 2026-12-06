# 255 (ci): `#if DEBUG` の中だけにある名前を DEBUG の外から参照する所を push の前に見つける

起票日: 2026-12-06
関連: [188](done/188-bug-self-initiated-transport-close-cause-never-reaches-waiters.md), [106](done/106-feat-unsent-request-retirement-primitive.md), [186](186-chore-dead-code-audit-low-findings-and-rejections.md), [119](done/119-refactor-split-smbclient-and-test-monoliths.md), [100](done/100-retro-098-091-097-2026-09-30.md), [101](done/101-retro-075-2026-10-01.md)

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
