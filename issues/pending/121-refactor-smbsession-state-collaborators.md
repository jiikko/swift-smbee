# 121 refactor: SMBSession の状態を collaborator (struct) へ切り出す

起票日: 2026-12-04

> **pending (2026-12-16)**: 候補 1・2 は済み (下の進捗)。残る候補 3 (`SMBWireRequestTable`)・4 (`SMBReaderEpoch`) と transfer の engine は reader と送信の hot path の作り替えで、この issue 自身が「送信の経路か transfer の engine に機能を足すとき」を着手の条件にしている。先回りで作り替えない (`verify-design-intent-before-refactor.md` の trigger 待ち)。
> 再開の条件: 送信の経路 (sender loop・`sendFramedPacket`)・応答の照合 (`pendingResponses`)・transfer の engine のどれかに機能を足す issue が起きたとき。そのときこの issue を `issues/` へ戻し、候補 3 から始める
関連: [done/102-task-architecture-review-2026-10-01.md](../done/102-task-architecture-review-2026-10-01.md), [done/106-feat-unsent-request-retirement-primitive.md](../done/106-feat-unsent-request-retirement-primitive.md), [done/119-refactor-split-smbclient-and-test-monoliths.md](../done/119-refactor-split-smbclient-and-test-monoliths.md), [../docs/architecture.md](../../docs/architecture.md)

## 概要

119 でファイルを移すだけの分割は終わった。`SMBClient.swift`（11,521 行）に残るのは `actor SMBSession` の本体（357〜8447 行、stored property は 116〜119 個。数え方で変わる）、
transfer の engine の `extension SMBSession`（8449〜11162 行）、driver（11170 行からの `extension SMBClient` の streamRead と `smbWriteTransfer`）で、どれも `SMBSession` の private な状態に触る。
102 の結論のとおり、ここから責務を減らすには、状態の持ち主を別の型にする必要がある。

この issue では、**同期で閉じ、他の状態を読まずに自分の不変条件を守れる状態のまとまり**を、actor が `private var` で持つ struct（collaborator）へ切り出す。
actor・protocol・別の executor は足さない。行数だけが減る案は採らない。

設計は Fable（swift-architecture-designer）に読み取りだけで相談し、main agent が主要な主張を実コードで確かめた。本文は観点を分けた反証レビュー 3 本に通した（末尾の「反証レビュー」）。

## 守る不変条件

- reader は frame ごとに actor をまたがない（`docs/architecture.md` の session の reader の節）
- 送信の順序と、credit の返金の順序
- transform の nonce は一意（`transformNonceCounter` を進めるのは `nextTransformNonce` だけで、呼ぶのは `sendEncrypted` の 1 か所。seal まで await を挟まない）
- 署名してから暗号化する（`sendValidateNegotiateSigned` のコメント、MS-SMB2 §3.2.5.5）
- 送信の hot path に入れ子の Task と global executor への移りが無い（`SMBUnsentRequestActivationTests.testSourceShapeSenderHotPathHasNoNestedTasksOrGlobalExecutorHops`）
- Linux でビルドできる（`#if canImport(CryptoExtras) && !canImport(CommonCrypto)` の CMAC context を含む）

## 候補と順位

| 順 | collaborator | 移す状態 | 価値 | リスク |
|---|---|---|---|---|
| 1 | `SMBSessionSecurityContext` | `signingKey` / `signingCMACContext` / `signingRequired` / `signingAlgorithm` / `encryptionKey` / `decryptionKey` / `encryptionAlgorithm` / `transformNonceCounter`（401〜413 行。署名・暗号の鍵・algorithm・nonce の stored property はこれで全部） | 鍵が actor の他の部分から読めなくなる。鍵の有無で分ける判定（`encryptionKey == nil` が 13 か所）が 1 つの型の問い合わせになる | 低（同期の値型。hot path なので性能を測る） |
| 2 | `SMBResourceRetirementLedger` | `cleanupLedger` / `treeCleanupLedger` / `treeLifecycle` / `treeIdentityByTreeId` / `nextTreeIncarnationSequence` | file と tree の遷移（`transitionCleanupLedger` / `transitionTreeCleanupLedger`）の中心の `switch` を 1 つにし、harness（下の「候補 2 の前提」）を消す | 低〜中 |
| 3 | `SMBWireRequestTable` | `pendingResponses` / `pendingMessageIdByIdentity` / `activePostAuthRequestRecords` | 最大（102 の「wire lifecycle の所有者」） | 高（reader が毎 frame 通る。`validateResponseSlice` の二段の commit を表せる API が要る） |
| 4 | `SMBReaderEpoch` | `readerLifecycle` / `readerTasks` / `readerHandle` | 中 | 中（判定が `pendingResponses` に依存するので 3 の後） |

102 が本命として挙げたのは 3。1 を先にするのは、3 が hot path の作り替えでリスクが高く、1 は同期の値型で挙動を変えずに入れられるから。1 で struct の置き方とテストの付け替えの手順を固めてから 2・3 へ進む。

## 1 手目: 候補 1（`SMBSessionSecurityContext`）

`SMBSessionCrypto.swift` に置く internal な struct。公開面はすべて同期で、actor の stored property の上で直接呼ぶ（コピーして書き戻さない。nonce が重なる）。

- 署名の計算の中心は既に `enum SMBSessionSigning`（`signatureForNormalizedPacket` / `signature` / `gmacNonce`、同じファイル）にある。struct はそれを呼ぶ側で、置き換えない。
  struct が新しく持つのは、鍵と algorithm の組・CMAC context の `#if` の分岐（`signedPacket`）・応答の検証・transform の seal / open・nonce の採番
- メソッド（案）: `selectAlgorithms`（NEGOTIATE の後）/ `installKeys` / `sign(_ packet: inout [UInt8])` / `seal(_ packet:, sessionId:)`（nonce を進める mutating）/ `open(transformFrame:, sessionId:)` /
  `verify(...) -> SMBVerifiedResponseProtection` / `canSign` / `canEncrypt` / `transformOverhead` / `responseProtectionPolicy`。
  ほかに、`validateResponseFrame` の `signingRequired, signingKey != nil`、`negotiatedSecurity()` の鍵の有無と algorithm、`logNegotiatePerf` の `signingAlgorithm` を読む accessor が要る
- `seal` は「鍵があれば暗号化する」判定を持たない。暗号化するかは呼び出し元が決める（VALIDATE_NEGOTIATE は securityPolicy・share の flag・`sessionFlags` で決める。914〜915 行）
- `open` は復号だけをする。`decryptTransform` の `SMBPerfLog.line` と `debugDump`（`debugLogger` を読む）は actor に残す
- 鍵を入れる経路は 3 つあり、挙動が違う。1 つの `installKeys` に寄せるときは違いを引数で残す
  - init: CMAC context を `try?` で作り、失敗すると nil のまま進む（554 行）
  - `connect`: `try` で作り、失敗すると throw する（767 行）
  - テスト用の `installEncryptionStateForTesting` / `installValidateNegotiateStateForTesting`: 暗号の鍵だけを上書きし、署名の鍵・`signingRequired`・nonce の counter は残す
    （`SMBNegotiateValidationTests` は init で署名の鍵を入れてからこれを呼ぶ）。struct を作り直す実装にしない
- 動かさないもの: `sessionId`（全コマンドの encode が読む。引数で渡す）、`sessionFlags`・`negotiateRequestSnapshot`・`negotiateResponseResult`・`maxReadSize` / `maxWriteSize`（交渉の結果という別のまとまり）。
  `sessionFlags` と鍵の有無を組み合わせる判定（`requireEncryptionKeyIfDemanded` など、885・6013・6018 行）は actor に残し、鍵の有無だけを struct に問い合わせる
- 可視性: `SMBSession` の stored property は 1 つも上げない。`private enum SMBVerifiedResponseProtection`（91 行）は型ごと `SMBSessionCrypto.swift` へ移って internal になる。
  struct は internal のまま、Sendable でない field を持たせない（3168 行は `@Sendable` の closure の中から `encryptionKey` を読んでおり、`security.…` にすると struct が actor の外へコピーされる）

### commit の順（各 commit が単独でビルドとテストを通す。1〜4 は挙動を変えない）

1. test: 足りない固定のテストを足す。production は触らない。
   今あるテスト（`SMBSessionSetupSecurityTests`・`SMBTransformCipherTests`・`SMBNegotiateValidationTests`・`SMBWireDiagnosticsTests` の署名・暗号の検査）は 1 回の送信しか見ていない。
   連続する 2 回の暗号化送信で nonce が重ならないことを `SMBSession` を通して確かめるテストを足す
2. refactor: struct を足し、8 つの property を `private var security` 1 つに置き換える。メソッドは動かさず、参照を `security.…` に書き換えるだけ（compiler が全参照を挙げる）。
   init の引数（`signingKey:` / `signingAlgorithm:` / `signingRequired:`）は変えない
3. refactor: `sign` / `seal` / `open` / `verify` と nonce の採番を struct へ移し、field を `private` にする。`SMBSessionSecurityContextTests` を足す（sign → verify の往復（CMAC / GMAC）、seal → open の往復（4 つの cipher）、nonce が進むこと、鍵が無いときの error の文言）。
   同じ commit で、関数の名前を文字列で読むテストを直す:
   - `SMBVerifySignedConstantTimeTests`: 読む先を新しい `verify` の本文へ。比較を `==` に書き換えて落ちることを確かめる
   - `testSourceShapeSenderHotPathHasNoNestedTasksOrGlobalExecutorHops`: `private func signedPacket(` を終わりの目印に使っている（2190 行）。移した先の本文も範囲に入れる
   - `SMBCryptoPrimitiveTests` の `SMBSession.transformNonce(counter:length:)` の呼び出し（240・244 行）
4. refactor: `sendPlaintext` と `sendEncrypted` の後半（credit の確保から返金まで）を 1 本の関数に寄せる。違いを引数で残す:
   送る segments（`[packet]` と `[try header.encode(), sealed.ciphertext]`）、`claimOrReserveCredit` に渡す平文の packet、`sendEncrypted` だけが credit の確保の前に打つ `try Task.checkCancellation()`（6239 行）、
   `header.encode()` を `do` の中で行う（失敗が terminalize と返金を通る）こと。
   `encryptionKey == nil ? .sessionDefault : .encryptedRequest` の 7 か所（3168 / 3306 / 8493 / 9763 / 9796 / 10205 / 10238 行。同じ式で同じ意味。3233 行と 2608 行は別の方針で対象外）を `security.responseProtectionPolicy` にする。
   同じ commit で `testSourceShapeSenderHotPathHasNoNestedTasksOrGlobalExecutorHops` の目印の組（`sendPlaintext` / `sendEncrypted` / `terminalizeSendFailureBeforeCreditRefund`）に新しい関数を足す。足さないと、`transport.send` を含む本文が検査の範囲から外れて緑のまま通る。
   hot path なので、この commit を単独で push して `bin/ci/verify-agent-push` の Performance を見る
5. （任意・別の push）鍵の導出（`connect` の dialect の分岐）を struct の static へ

2〜4 は `Sources/SMBee` を変えるので、commit してから smoke（`bin/e2e/smoke-all`）を回すのが repo の手順。この host は XCTest が無く gate を回せないので、
E2E は push の後の CI（`verify-agent-push` の E2E）で確かめる（119 と同じ扱い）。unit は Linux の container（`bin/ci/swift-image`）で回す。

### 受け入れ条件（候補 1）

- [x] 8 つの property が `SMBSession` の stored property から消え、`SMBClient.swift` から鍵（`signingKey` / `encryptionKey` / `decryptionKey` / `signingCMACContext`）を直接読む式が 0 件（field が `private` なので compiler が止める）
- [x] 送信の後半が 1 本になり、`sendPlaintext` と `sendEncrypted` に credit の確保・`markSendStarted`・`transport.send`・返金の文が残らない
- [x] 関数の名前を文字列で読むテスト（上の 3 本）が、移した先の本文を検査している。それぞれ実装をわざと壊して落ちることを確かめた
- [x] nonce が重ならないことのテストと `SMBSessionSecurityContextTests` が、実装を壊すと落ちる
- [x] `verify-agent-push` の Test / E2E / Performance が通る（Performance は既存の regression gate の判定のまま）
- [x] `make lint-analyze`（CI の `swiftlint-analyze`）と code-coverage の job が通る

### 未決の点（1 手目の中で決める）

- `verifySigned` と `verifyResponseProtection` の扱い。`verifySigned` を呼ぶのは `verifySignedForTesting` だけで、それを呼ぶテストは `SMBVerifySignedConstantTimeTests` の 2 本（3 本目はソースを読む）。
  意味も違う: `verifySigned` は署名が必須なのに署名が無いと throw する。`verifyResponseProtection` は `.unprotected` を返し、要否は request ごとの規則が後で判定する。
  struct の `verify` は本番の `verifyResponseProtection` の意味に揃え、2 本は本番の経路（応答の受け入れ）で同じことを見る形に直すか、`verify` の戻り値を見る形に直す。commit 3 で決める
- ~~性能の gate~~（決着 2026-12-04）: CI が合否を決める測定は `bin/ci/resource-performance-container` の `swift test -c release --filter "SMBee(PerformanceRegression|ResourcePerformance)Tests"` で、
  `SMBeePerformanceRegressionTests` は署名つきの session（CMAC）を通る（暗号化の経路は通らない）。`bin/ci/run-performance-regression` は workflow から呼ばれない手動の道具。
  release の SwiftPM は module 全体を最適化するので、別ファイルへ移しても inline は妨げられない
- `scripts/check-code-coverage.sh` の `SMBClient.swift=65`: 移すのは unit で通りやすい部分なので、`SMBClient.swift` の割合が下がりうる（未計測。commit 3 の push の後に CI の code-coverage job で見る）

## 候補 2 の前提: harness 2 つは残骸

`SMBPreparedCleanupLedger` と `SMBTreeLifecycleHarness`（`SMBCleanupPreparation.swift`）を使うのは `SMBCleanupPreparationTests` だけで、
コメントは「production cleanup continues to use its existing adapter until the atomic activation milestone」と書く。
done/106 によれば、harness は準備段（P1 / P2）で入れたもので、有効化（A）は production の既存の遷移（`SMBSession.transitionCleanupLedger` / `transitionTreeCleanupLedger`）で済んでいる。
harness は production に接続されずに残り、本物と別の遷移表をテストしている（`SMBCleanupPreparationTests` の SourceShape のテストは harness の `func transitionCleanupLedger(` を読む）。

候補 2 では、struct に本物の遷移を移し、harness のテストを struct に向け直してから harness を消す（テストを消すのではなく、検査の対象を本物にする）。
file と tree の遷移は中心の `switch`（`beginAttempt` / `retireUnsentForDeadline` / `abandonUnsent` / `beginDrain` / `finalResponse`）だけが同じで、周りは違う:
file の遷移だけが `.treeDisconnected` と `.terminal` を先に扱う・`currentEntry == nil` で `beginAttempt` 以外を断る・変化のたびに `resumeCleanupLedgerCountWaiters()` を呼ぶ。`.terminal` の次の状態も違う（file は `current`、tree は `nil`）。
共通にするのは中心の `switch` だけで、周りの差は残す。関数の名前を文字列で読むテスト（`SMBUnsentRequestActivationTests` の 1818 / 1830 / 1855 / 1873 / 1981 / 2090 行、`SMBCleanupPreparationTests` の 892 / 921 行）を同じ commit で直す。

## 確かめた事実（main agent、2026-12-04）

- `verifySigned` を呼ぶのは `verifySignedForTesting` の 1 か所だけ。reader の経路は `verifyResponseProtection`
- `SMBVerifySignedConstantTimeTests.testVerifySignedCallsTheConstantTimeComparisonPrimitive` は `verifySigned` の本文だけを読んでいた。
  本番の比較を `==` に書き換えても緑だった → 両方を読む形に直した（commit「test: 定数時間の署名比較の検査を、本番の verifyResponseProtection にも向ける」。本番の比較を `==` に書き換えて落ちることを確認）
- `bin/ci/network-performance-study-arm` の `apply_098_backport` は `cmac-before` / `cmac-after` の arm（古い commit の worktree）だけが呼ぶ。HEAD の鍵の導出には当たらないので、commit 5 で直す必要は無い

## 採らない案

| 案 | 理由 |
|---|---|
| テスト用の hook を 1 つの struct に束ねる | `ForTesting` か `Hook` を名前に含む stored property は 46 個（`grep`）。どれも共有の状態ではなく、束ねても使う所は減らず、property の数が減るだけ。hook は、その hook が見ている collaborator を切り出すときに一緒に動かす |
| stored property を internal に上げて `extension SMBSession` をファイルに分ける | 102 と 119 で判断済み。状態の共有が減らない |
| collaborator を actor にする | frame ごと・request ごとに actor をまたぐ。issue 010 の probe 3 は、reader の Task が actor の外で始まるだけで frame ごとの起床が 0.0085 → 0.995 に増えたことを測った（collaborator の actor そのものは測っていない。類推） |
| collaborator ごとに protocol を切る | 実装は 1 つで、hot path が existential を経由する |
| `SMBSessionSecurityContext` に transport や credit を持たせて送信まで任せる | 暗号の型が wire の順序（credit の返金・`markSendStarted`）に依存し、責務が混ざり直す |
| transfer の driver を別ファイルへ移すためだけに step のメソッドを internal にする | 119 Phase 2b の判断のまま |

## transfer の engine を collaborator にできるか（119 の再提起の条件）

今はできない。engine と本体の間の呼び出しが両方向にある（Fable の数え: engine から本体のメソッドを 27 種類、本体から engine のメソッドを 25 種類呼ぶ）。
`transitionTransferRequest(` の呼び出しは 93 回で、engine の中が 71 回、本体の中が 22 回（定義は engine の中の 1 か所）。
`activePostAuthRequestRecords` を engine が作り、本体の sender loop と reader が同じ record を更新する。`admitReadTransferRequest` などは状態の更新と await が交互に並び、struct に載らない。
やるなら前提は: 候補 3（record の生成と回収を表の操作にする）→ 送信の経路を 1 本にする（`usesSenderLoop` の分岐）→ transfer の step を「同期の決定」と「await する効果」に分ける。
どれも hot path の作り替えなので、transfer の engine を次に機能追加で触るときまで待つ。

## 反証レビュー（2026-12-04、read-only のサブエージェント 3 本: 事実 / commit の計画 / 過去の決定）

採った指摘（本文に反映済み）:
- commit 3・4 が `testSourceShapeSenderHotPathHasNoNestedTasksOrGlobalExecutorHops` の目印を壊す・範囲から外す（2 本が独立に指摘）
- 「atomic activation」の計画は done/106 の有効化 A で済んでおり、harness は残骸（当初は「ユーザーの判断が要る」と書いていた）
- 鍵を入れる経路 3 つの違い・`open` の副作用・accessor の不足・`SMBCryptoPrimitiveTests` の `transformNonce`・送信の後半の違い（`checkCancellation` と `encode` の位置）
- 署名の計算の中心は既存の `SMBSessionSigning` にある。file と tree の遷移は中心の `switch` だけが同じ
- 受け入れ条件の欠落、`transitionTransferRequest` を数えた範囲、102 と優先順位が違う理由、`encryptionKey == nil` が 7 か所のほかに 6 か所ある
- 数の誤り: `verifySignedForTesting` を呼ぶテストは 2 本、engine の extension は 11162 行で閉じる

採らなかった指摘: なし。commit 5 の「anchor を直す」は指摘のとおり前提が誤りだったので消した。

反証できなかった主張: commit 2 は単独でビルドできる（init の引数を残せる・`nonisolated` からの参照が無い・`inout` のまま await をまたぐ所が無い）、nonce を進めるのは await の前の 1 か所だけ、
7 か所の式は同じ意味、ファイルの行数と `actor SMBSession` の範囲、harness 2 つが Sources とテストの 1 組にしか出てこないこと。

## 進捗

- [x] 定数時間の比較の検査を本番の `verifyResponseProtection` に向けた（上の「確かめた事実」）
- [x] 候補 1（commit 1〜5）
  - [x] commit 1「test: 連続する 2 回の暗号化送信で transform の nonce が重ならないことを SMBSession を通して確かめる」（counter を進めないと落ちることを確認）
  - [x] commit 2「refactor: SMBSession の署名・暗号の鍵 8 つを SMBSessionSecurityContext 1 つにまとめる」（Linux unit 923 件 0 failures）
  - [x] commit 3「refactor: 署名・seal・open・応答の検証と nonce の採番を SMBSessionSecurityContext へ移し、鍵を private にする」（Linux unit 929 件 0 failures。比較を `==`・nonce を固定・seal に `Task {` の 3 通りに壊して、狙ったテストが落ちることを確認）。
    `verifySigned` はテストからしか呼ばれていなかったので消し、2 本のテストは本番の `verify` を通す形にした（未決の点の 1 つ目の決着）
  - commit 2・3 の敵対的レビュー（旧実装 57256c1 と並べて振る舞いの差を探す、read-only 1 本）: P1・P2 なし。P3 が 2 件。
    `SMBSessionSecurityContextTests` の署名の照合は本番と同じ `SMBSessionSigning` を通る（コメントが「独立した実装と比べる」と書きすぎていた → 直した）。
    `@Sendable` の closure（2 か所）が struct 全体をコピーする（挙動は同じ。commit 4 の後も closure は `security.responseProtectionPolicy` を読むので、コピーが消えたかは確かめていない）
  - [x] commit 4「refactor: sendPlaintext と sendEncrypted の後半を sendFramedPacket 1 本にまとめ、応答の保護の方針を security.responseProtectionPolicy に寄せる」
    （Linux unit 929 件 0 failures。`sendFramedPacket` に `Task { }` を足すと hot path の形のテストが落ちることを確認）。
    敵対的レビュー（旧実装 5edec2f と並べる、read-only 1 本）: P1・P2 なし。P3 は 1 件で、1 回の送信ごとに async の呼び出しが 1 段増える（割り当てとコピーは増えない）。
    bc388bc の `verify-agent-push`: Test / E2E / Performance とも通った。Performance の regression gate は PASS。
    A/B の差は、read_stream・write_stream の throughput と user CPU のどれも within noise（-1.8%〜+2.6%）。
    1 回目は SwiftLint の 2 job が runner を割り当てられないまま 15 分で cancelled になり、失敗した job だけを再実行して通った
  - 5edec2f（commit 1〜3）の `verify-agent-push`: Test / E2E / Performance とも通った（regression gate PASS）。
    その前の c02a08e の Test では、待ちに頼る競合のテストが 2 本落ちていた。
    Linux では `testWithTreeHasFiniteHardDeadlineWhenRequestTimeoutIsNil` が落ち、その後 10 分の時間切れになった。
    TSan では `testTreeWireBarrierWaitsUntilFinalCreditGrantAcknowledgement` が `CancellationError` で落ちた。
    97b641d から `Sources/` の変更はコメントだけで、5edec2f では通ったので、121 とは関係のない flaky と見ている。再現は試していない
  - [x] commit 5「refactor: connect の鍵の導出 (dialect の分岐) を SMBSessionSecurityContext.installSessionKeys へ移す」。
    issue の案の「static」ではなく mutating のメソッドにした。鍵の field は private なので、static で鍵の組を返すと、外から鍵を入れる口が別に要る。
    `connect` は `installSessionKeys` → `requireEncryptionKeyIfDemanded` → `prepareSigningContext` の順で呼び、順番は変えていない。
    `SMBSessionSecurityContextTests` に 2 本を足した（3.0.x はサーバが暗号化に対応するときだけ暗号の鍵を作る / 3.1.1 は preauth の hash と cipher の鍵長を使う）。
    Linux unit 934 件 0 failures。4 通りに壊して、どれも狙ったテストが落ちることを確認した。
    壊し方は、3.0.x で常に暗号の鍵を作る / 3.1.1 の鍵長を 16 に固定 / 3.1.1 を 3.0.x の分岐で扱う / 3.1.1 で常に暗号の鍵を作る。
    1 回目の Linux の全件の run は `SMBUnsentRequestActivationTests` の途中で 22 分止まった（013 に記録）。同じ木で回し直すと通った。
    敵対的レビュー（旧実装 68f33f7 と並べる、read-only 1 本）: 振る舞いの差は見つからなかった。P3 が 2 件で、どちらも記録だけにした。
    P3: 3.0.x のテストは cipher を指定していない（3.0.x の cipher は AES-128-CCM だけなので実害なし）。
    P3: 3.0.x で `preauthMessages` を読まないこと、`serverSupportsEncryption` が false のとき既存の鍵を消さないことを、コメントに書いていない（`connect` は鍵の無い状態から呼ぶ。旧実装と同じ挙動）
  - 817d5d9（commit 5）の `verify-agent-push`: Test / E2E / Performance / Issues の 4 本とも通った。Performance の regression gate は PASS。
    A/B の差は、read_stream・write_stream の throughput と user CPU のどれも within noise（-3.3%〜+1.8%）。
    1 回目の Test では macOS の `build-test` が 946 件中 1 件だけ落ちた。
    落ちたのは `SMBClientCloseReconnectRaceTests.testPublicParentCloseQuarantinesChildBeforeWaitingForItsCreditWaiter` で、
    「quarantine の準備の合図を受けた直後に credit の待ち手が 0」の assert が 1 を見た。
    同じ run の Linux・TSan・ASan・coverage では通った。このテストは `connect` を通らない（`installSenderLoopStateForTesting` で session を組む）ので、commit 5 の経路には届かない。
    落ちた job だけを同じ commit で再実行すると通った。合図と待ち手を外す処理の順序に依存する不安定なテストと見ている。再現は試していない。
    → 122 で解消（原因はテストの数え方。合図の後に始まる子の TREE_DISCONNECT の credit の待ち手まで数えていた）
- [x] 候補 2（harness のテストを本物へ向け直してから harness を消す）
  - [x] 1 本目「refactor: cleanup の ledger・Tree の lifecycle・TreeId の対応を SMBResourceRetirementLedger へ移し、file と tree の中心の遷移を 1 つにする」。
    5 つの stored property を `SMBResourceRetirementLedger`（`SMBResourceRetirementLedger.swift`）1 つにし、中心の `switch` を `nextAttemptState(after:_:)` 1 つにした。
    `.terminal` の次の状態の差（file は先に全件を消す・tree は `nil`）と `.treeDisconnected` の扱いは、file の遷移が中心の `switch` の前で扱う形で残した。
    `SMBSession.transitionCleanupLedger` は、ledger の待ち手を起こす（`resumeCleanupLedgerCountWaiters()`）だけの包みになった。
    Linux unit 929 件 0 failures。壊す確認は 3 通りで、どれも狙ったテストが落ちた。
    FileId の ledger へ遷移の外から書くと `testSourceShapeCleanupLedgerIsMutatedOnlyThroughTransitionFunction`、
    Tree の lifecycle へ遷移の外から書くと `testSourceShapeTreeCleanupStatesStayInsideOwnerTransitions`、
    `abandonUnsent` が `sending` を残すと `testM3AbandonedCloseIntentDoesNotRewriteLaterCommittedRequestError` が落ちる
  - [x] 2 本目「refactor: production に接続していない cleanup と Tree の harness を消し、そのテストを SMBResourceRetirementLedger へ向け直す」。
    `SMBPreparedCleanupLedger`・`SMBTreeLifecycleHarness` と、それだけが使っていた型（`SMBScopedFileIdLedgerKey` など）を消した。
    `SMBScopedFileIdLedgerKey` は本物の `SMBFileIdLedgerKey` と同じ形の写しだった。
    harness を検査していたテストは `SMBResourceRetirementLedgerTests`（7 本: 遷移表の全件・FileId の owner の柵・terminal・Tree の切断の範囲・Tree の lifecycle の owner と忘却・新しい incarnation を残すこと・Tree の cleanup の owner と terminal）に置き換えた。
    Linux unit 932 件 0 failures。FileId の owner の柵を外す・どの incarnation の TreeId の対応も忘れる・どの owner の切断も受ける、の 3 通りに壊して、新しいテストが落ちることを確認
  - [x] 1 本目の敵対的レビュー（旧実装と並べる、read-only 1 本）: 振る舞いの差は見つからなかった。P2 が 1 件、P3 が 3 件。
    P2: `SMBSession` が ledger を丸ごと代入し直す・`await` の前の写しを書き戻す・`inout` で渡す形を、どの検査も止めていなかった。
    P3: property の名前 `retirement` が転送の retirement のローカル変数と同じ綴りだった。
    P3: 関数の終わりを探す正規表現が `init`・`private(set) var`・struct の閉じ括弧を区切りに数えず、最後の遷移の関数の後ろに足した書き込みを遷移の中と読んでいた。
    P3（記録だけ）: 移した型が private から internal になった（テストが ledger を直接作るのに要る）。
    3 件目「refactor: SMBSession の ledger を retirementLedger と呼び、丸ごとの置き換えと関数の区切りの取りこぼしを検査で止める」で、記録だけのもの以外の 3 件を直した。
    Linux unit 932 件 0 failures。`SMBSession` で ledger を作り直す・struct の最後に足した `init` で書く、の 2 通りに壊して、それぞれ狙ったテストが落ちることを確認
  - a2ea6db の `verify-agent-push`: Test / E2E / Performance / Issues の 4 本とも success。ただし script は rc=1 で終わった。
    GitHub Actions が degraded の間、API が job の step を 0 件か `pending` で返し、必須の step を確かめる段で止まったため。
    job のログでは、計測・artifact の作成・regression gate・upload の step が全部走っていた。
    script の残りの段は手で回した: 20 ペアの AB/BA の順・CPU の一致・raw artifact からの比較（regression gate PASS）・network の read と write の sample 100 件ずつ。
    A/B の差は、read_stream・write_stream の throughput と user CPU のどれも within noise（-1.1%〜+0.9%）
- 候補 3・4 と transfer の engine は未着手（trigger: 送信の経路か transfer の engine に機能を足すとき）
- 201 から継続 (2026-12-10): 候補 3 で、record の `responseProtectionPolicy` を表の操作に寄せることと、接続前 (pre-auth) の枝を NEGOTIATE・SESSION_SETUP だけに限ること (テストの `SMBSession(signingKey:)` を最大 150 前後直す) も一緒に行う。201 は省略時の policy を外し、`SMBPostAuthEnqueueTarget` と `SMBSessionSetupOutcome` を入れたところまで
- 288 から継続 (2026-12-18): 候補 3 と transfer の engine に、288 の監査 (設計系) の 2 件を含める。同じ trigger で行い、先回りしない
  - タイマーの状態の持ち主が 2〜3 ある。wire drain の deadline・task・identity は record と `SMBPendingResponse` の両方に、cleanup のタイマーの task・identity は record・pending・tree の intent の 3 か所にあり、組で書かれている (片方だけを更新すると cancel が古いタイマーを見る)。候補 3 で持ち主を 1 つにする
  - read と write の transfer engine は、名前の X を Read / Write に変えると同じになる関数が 19 組ある (`extension SMBSession` の転送の部分を `func` の名前で数えた。名前の違う写しは数えていない)。写しの間の差は 3 つで、どれも差を分ける理由は commit にも本文にも無い: drain タイマーを write は同じか早い deadline なら張り直さない (read は毎回張り直す。274 は製品のタイマーを変えないと決めている) / `discardCompleted…Slots` は read だけが変化を signal する / `failTransferRequest` は read を関数に任せ write は inline。共通の状態と手順を 1 つにする
    - 2026-12-23: この写しを 1 つにする作業だけは、機能を足すのを待たずに進める。[0326](../0326-refactor-extract-domains-from-large-types.md) の候補 7 で行う。候補 3・4 を待つ条件は変えない
    - → 0326 の候補 7 で解消 (2026-12-23)。共通の状態は `SMBSessionTransfer` が持つ。写しの間の差のうち `failTransferRequest` は無くなり、残りの 2 つ (drain のタイマーの張り直し・捨てた slot の後の signal) は `direction` を見て分けている
  - 送信と cleanup の経路のほかの写し (FileId の拒否の規則・cleanup のタイマーの選び方・caller state の分類・wire drain の終端のブロック・ledger と lifecycle の組の遷移・request identity を作る手順・関数の中の局所の写し・cleanup の hard grace の固定、の 8 種) は 293 に書いた。候補 3 と一緒に寄せる
- 0326 を起票 (2026-12-23): `SMBSession` など大きい型から出せる候補を並べた。候補 3 を待たずに出せるのは、接続の確立・tree の受け入れ判定・診断の 3 つで、`SMBSession` の製品のメソッドの 4% ほど。応答の検証・転送の所有権の遷移・送信待ちの列は、ここの候補 3 を待つ。[0326](../0326-refactor-extract-domains-from-large-types.md)
  - 接続の確立は出した (2026-12-23)。上の記録にある `negotiateRequestSnapshot`・`negotiateResponseResult` は `SMBNegotiatedSession` の `offer`・`answer` になった。`SMBSessionSetupOutcome` と `requireEncryptionKeyIfDemanded` は `SMBSessionHandshake.swift` にある
