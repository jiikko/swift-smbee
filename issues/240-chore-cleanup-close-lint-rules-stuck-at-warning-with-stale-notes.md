# 240 (chore): 後片付けの close の custom rule 2 本が warning のままで、注記が古く、正規表現に取りこぼしがある

起票日: 2026-12-05

## 概要

`.swiftlint.yml` の `no_fire_and_forget_session_close` と `no_cancellable_cleanup_close` は、注記に「現存箇所は issues/040 (041) で追跡し、解消後に severity を error へ上げる」とある。040 と 041 はどちらも done に移っているのに、severity は warning のままで、注記も書いたときのまま。
あわせて、2 本の正規表現は止めたい形の変種に当たらない。Tests には、1 本目が止めたい形と同じ構造の後片付けが 20 か所ある。

lint-from-done の監査 (2026-12-05。forge Minimum+) の発見。3 体が同じ指摘を出した。

## 詳細

### 1. 注記と severity

- `no_fire_and_forget_session_close`: 注記「現存箇所はissues/040で追跡し、解消後にseverityをerrorへ上げる」、`severity: warning`。
- `no_cancellable_cleanup_close`: 注記「現存箇所はissues/041で追跡し、解消後にseverityをerrorへ上げる」、`severity: warning`。
- CI の strict lint は warning も落とすので、今も違反は CI で止まる。warning と error で変わるのは build tool plugin の側。手元の `swift build` で止まるかどうか ([238](238-chore-no-local-entry-for-ci-strict-swiftlint.md)) と、依存する側の build。2 本の rule には `included` が無く、SMBee の target の plugin は依存する側 (obaket) の build でも走るので、error にすると、Sources に違反が入ったときに obaket の build も落ちる ([233](233-chore-dependency-audit-low-findings-and-rejections.md) の記録 1)。今の Sources の違反は、どちらの形も 0 件。
- done/040 と done/041 に決着の節は無く、severity を上げるかどうかは issue に記録されていない。[done/042](done/042-ci-swiftlint-does-not-lint-test-target.md) の受け入れ条件に「warning運用中custom ruleをerrorへ段階的に昇格する」がある。

### 2. 正規表現の取りこぼし

- 1 本目の regex は `defer\s*\{\s*Task\s*\{\s*await\s+[^}]*\.close\(\)`。`.close()` だけを見るので、`closeTransport…` などの別名の後片付けや `Task.detached` に当たらない。
- 実物: `defer {` の中で `Task {` を起こす形を、複数行も含めて perl で数えた (`perl -0777 -ne 'my $n=()=/defer\s*\{[^{}]*?Task(\.detached)?\s*\{/g; …'`)。`Tests/SMBeeTests/SMBWireDiagnosticsTests.swift` 13、`Tests/SMBeeTests/SMBUnsentRequestActivationTests.swift` 7 の計 20 件。Sources は 0 件。どれも `defer` の中の `Task` で session の後片付け (`closeTransport…`) を起こし、完了を待たない。
- 1 行の grep (`'defer \{ Task \{'`) だと 13 件 (11 + 2) で、`defer {` の後に別の文を挟んでから `Task {` が来る 7 件を数え漏らす (最初にこの式で数え、反証レビューが訂正した)。
- 同じ式は `Tests/SMBeeTests/SMBeeE2ETests.swift` の 2 件にも当たる (`defer` の中の `Task` で `SMBee.delete` を呼ぶ)。close ではないが、後片付けを待たない同じ形。
- 2 本目の regex は `try\?\s+await\s+close\(treeId:`。`self.close(…)`・`session.close(…)` のような修飾つきの呼び出しと、`closeCreatedHandle(…)` に当たらない。修飾つきを外したのは意図した設計で、注記の 3 行目が「bestEffortClose helper内部の`self.close`はshielded Task内なので対象外」と書いている。ただし今の `SMBSession.bestEffortClose` は `do { try await self.close(…) } catch { … }` で `try?` を使っていないので、修飾つきに広げても当たらない。古くなっているのはこの注記の方。`SMBSession.closeCreatedHandle` は `close` を呼ぶ関数で、cancel を遮らない。今の木に `try? await` でこれらを呼ぶ行は無い (`grep -rnE 'try\? await (session\.|self\.)?(close|closeCreatedHandle)\(' Sources Tests` が 0 件。反証レビューが複数行の形と `_ = try?` の形も含めて確かめた)。

### 発火条件

- Tests の 20 件: テストが終わった後に後片付けの Task が残り、次のテストやプロセスの終了と重なる。flaky が起きた記録は見つかっていない (未確認リスク)。
- 取りこぼし: 後片付けの CLOSE を `try? await self.close(treeId:…)` や `try? await closeCreatedHandle(…)` で書いたとき。呼び出し元が cancel 済みだと CLOSE が送られず、サーバに handle が残る ([done/041](done/041-leak-direct-cancellable-close-remains-after-cleanup-helper-migration.md) と同じ不具合)。lint は当たらない。

## 対応方針

順序を守る ([239](239-test-swiftlint-custom-rules-have-no-fixture-tests.md) の fixture の検査が先)。

1. Tests の 20 件 (と E2E の 2 件) の後片付けの形を決める。同じ 2 つのファイルを [218](218-test-hang-guard-implemented-five-ways-with-one-self-check.md) も触るが、218 は hang guard の話で、この後片付けは扱っていない。案は、async の `tearDown` で待つ形に直すか、rule の `included` を Sources に絞るか。`override func tearDown() async throws` が Linux (swift-corelibs-xctest) で動くかは CI で確かめる。
2. regex を広げる。監査の案は `defer\s*\{\s*Task(?:\.detached)?\s*\{[^}]*\.close\w*\(` と `try\?\s+await\s+(?:[\w.]+\.)?close\w*\(treeId:`。どちらもまだ取りこぼす。1 本目は `defer {` の直後に `Task` が来る形だけで、上の 7 件に当たらない。2 本目は、`session` と `.close` の間の改行、`do { try await close(…) } catch {}` で失敗を捨てる形、wrapper の closure の中の呼び出しに当たらない。字句の rule で閉じられる範囲を fixture で決め、残る形は「検出しない形」として rule の注記に書く。広げた後に今の木で当たる行を全部読む (`bestEffortClose` は大文字の C で、中も `try?` でないので当たらない)。
3. 注記を今の状態に直す (040・041 の追跡の行と、`self.close` を対象外とする行)。severity を error に上げるかは、依存する側の build への影響 (上の 1) を踏まえて決める。rule に `included` を足して Sources / Tests に絞るかも同時に決める。

### 採らない案

「`SMBSession.close(treeId:fileId:)` を private にして、lint を役目を終えたものとして消す」。監査の 1 体が出し、別の 1 体が反証した。`closeCreatedHandle` は internal のままで cancel を遮らないので、`try? await closeCreatedHandle(…)` で同じ不具合が書ける。可視性では閉じない。構造で止めるなら、後片付けの CLOSE の入口を `bestEffortClose` だけにする形で、そうなるまで lint は残す。

## 関連ファイル

- `.swiftlint.yml` (`no_fire_and_forget_session_close`・`no_cancellable_cleanup_close`)
- `Sources/SMBee/SMBClient.swift` (`SMBSession.close(treeId:fileId:)`・`closeCreatedHandle`・`bestEffortClose`)
- `Tests/SMBeeTests/SMBWireDiagnosticsTests.swift`、`Tests/SMBeeTests/SMBUnsentRequestActivationTests.swift`
- [done/040](done/040-leak-batch-cli-session-close-is-fire-and-forget.md)、[done/041](done/041-leak-direct-cancellable-close-remains-after-cleanup-helper-migration.md)

## 進捗

- [x] 239 を先に入れる (同じ commit。fixture の検査を入れてから regex を広げた)
- [x] Tests の 20 件と E2E の 2 件の形を決める (2026-12-09): `defer` の中の同期の後始末は `defer` に残し、`Task { … }` の中身を `addTeardownBlock { … }` へ移した。XCTest はテストの関数が返った後、次のテストの前に teardown block を待つ。待ちは `SMBeeTestCase.invokeTest` の watchdog (120 秒) の内側にある。順序は前と同じ (同期の後始末 → close)。違うのは close の完了を待つようになったこと。
  - Linux container で `SMBWireDiagnosticsTests|SMBUnsentRequestActivationTests` の 103 件が通った (失敗 0、hang なし)。macOS の XCTest での compile は CI まで確かめられない (この Mac に XCTest が無い)。
  - 案の「rule の `included` を Sources に絞る」は採らなかった: Tests の 22 件は直せたので、絞る理由が無い。
- [x] regex を広げ、注記を直し、error に上げる
  - `no_fire_and_forget_session_close`: defer の中で、`{`・`}` を挟まずに Task を起こす形 (close に限らない)。`Task.detached`・`Task<Void, Never> {`・`Task(priority: .utility) {` も拾う。
  - `no_cancellable_cleanup_close`: `self.`・`session.`・`session?.`・改行を挟む `.close` と `closeCreatedHandle`。`do { try await close(…) } catch {}` は Sources なら `empty_catch_all` が拾う。
  - 注記の「現存箇所は 040 / 041 で追跡」と「`self.close` は対象外」を消し、検出する形と検出しない形を書いた。
  - severity は 2 本とも error。依存する側 (obaket) の build への影響: 今の Sources の当たりは 0 件なので、今は何も変わらない。Sources に違反が入ったときは依存する側の build も止まるが、その違反は CI の strict lint が先に落とす。
  - opus の反証レビュー (2026-12-09) の P3 で、`Task(priority:)`・`Task<…>`・`session?.close` の取りこぼしと、defer の無い clean の行が rule を試していないことが出た。regex を広げ、clean の行を「同じ行の defer の後に Task / addTeardownBlock を置く形」に替えた。広げる前の regex に戻すと、その 3 行が「not reported」で赤 (rc=1)。
  - 元の regex に戻す変異で、fixture の defer の 3 形のうち 2 形、close の 4 形のうち 3 形が「not reported」になり赤 (rc=1)。
