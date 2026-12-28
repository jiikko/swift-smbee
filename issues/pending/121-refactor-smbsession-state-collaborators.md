# 121 refactor: SMBSession の状態を collaborator (struct) へ切り出す

起票日: 2026-12-04

> **保留 (2026-12-24)**: 候補 1〜3 は済んだ。残りは次の 2 つで、送信の経路・応答の照合・transfer の engine のどれかに機能を足すときに再開する。
>
> - 候補 4 (`SMBReaderEpoch`)
> - transfer の step を「同期の決定」と「await する効果」に分ける作業。READ の応答を受け入れる規則が 4 か所に写されているのも、このときに 1 つにする
>
> 2026-12-28 に [067](../done/067-perf-partial-read-api-for-thumbnails.md) の B で送信の経路に機能を足したが、2 つとも行わなかった。理由は「進捗」の最後にある。
>
> 候補 3 (`SMBWireRequestTable`) は、2026-12-16 から同じ条件で保留にしていた。2026-12-24 に、機能を足すのを待たずに行った。
> きっかけは、[0326](../done/0326-refactor-extract-domains-from-large-types.md) の子 issue を処理していくというユーザー指示。子のうち 3 つに、候補 3 が先に要った。設計・段階・記録は「候補 3 の設計」にある。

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
要求の表 (`wireRequests`) に記録を足すのは engine で、本体の sender loop と reader が同じ記録を更新する。`admitReadTransferRequest` などは状態の更新と await が交互に並び、struct に載らない。
やるなら前提は: 候補 3（record の生成と回収を表の操作にする）→ 送信の経路を 1 本にする（`usesSenderLoop` の分岐）→ transfer の step を「同期の決定」と「await する効果」に分ける。
3 つとも hot path の作り替えなので、transfer の engine を次に機能追加で触るときまで待つとしていた。前の 2 つは候補 3 の S1〜S7 として済ませた (2026-12-24)。step を分ける作業は、今も待つ。

## 候補 3 の設計 (2026-12-23 の調査)

[0326](../done/0326-refactor-extract-domains-from-large-types.md) の判断 2 (候補 3 を、機能を足すのを待たずに始めるか) の材料にするための調査。
opus のサブエージェントに `02b612a` を読ませて設計させ、別の opus のサブエージェントに反証させた。設計の段では、わざと壊す確認も、命令の数の計測もしていない。
その後で S0 と S1 を行った (下の「S1 の記録」)。「今の形」と「段階」の数は、S1 の前のコードを指す。
`02b612a` は 0326 の候補 7 より前だが、下の「今の形」の数は候補 7・10 の後も同じ (違う所はその場に書いた)。
関数の名前だけを書いたものは `Sources/SMBee/SMBClient.swift` にある。record は `SMBSessionActiveRequestRecord`、pending は `SMBPendingResponse`。

### 結論

| 作業 | 中身 | 推奨 |
|---|---|---|
| 本体 (S2〜S5・S7) | record と pending を 1 つの型にし、索引を struct に入れ、送信の経路を 1 本にする | 待つ → 行う。済み (2026-12-24) |
| S0 | 今の挙動を固定するテスト 3 本。製品のコードは変えない | 済み (2026-12-23) |
| S1 | 写しを消す commit 3 本 | 本体を待たずに行う。済み (2026-12-24) |
| S6 | 応答の検証を外へ出す ([0333](../done/0333-refactor-extract-response-validator.md)、0326 の候補 4) | S5 の後に行う。済み (2026-12-24) |

本体は、いったん待つと決め、次の日に行うと決め直した。経緯は下の「決めたこと」の 2 に書いた。

[067](../done/067-perf-partial-read-api-for-thumbnails.md) の B (CREATE・READ・CLOSE を 1 往復で送る) も、送信の経路に機能を足す。B にするか、読みを同時に出す D にするかは決まっていない。B を選ぶなら、本体の後に行う。
→ 2026-12-28 に、本体の後で B を行った。

### 今の形

- pending の property は 40 個。11 個は record と同じ値で変わらない。10 個は record も同じ事実を持つ。2 個は要らない。2 個は接続前の経路だけが使う。15 個は pending にしか無い
- 同じ事実を record と pending の両方へ書く所は、15 関数の 27 か所
- 片方を書き忘れると、`completeOrdinaryDrainIfReady` と `finishAcceptedFinal` が log を出さずに戻る。応答の期限のタイマーがある要求では、`requestDidTimeOut` が接続ごと閉じる。タイマーの無い要求 (long poll・送り切る前に最終応答が来たものなど) では、呼び出し元が戻らない
- 2026-12-04 以降に、この 15 関数のどれかを変えた commit は 12 本ある (0326 の候補 7 を含む。その関数だけを変えたのは `194c74c` の 1 本)。片方だけの更新が原因で利用者に届いた不具合は、その中に見つからなかった。
  近いのは 319 で、pending 1 件が「応答待ち」と「送信の所有が残る」の 2 つの意味を持っていた

### 出す型

要求 1 つをオブジェクト 1 つ (`final class SMBWireRequest`) にし、identity と MessageId の 2 つの索引を持つ struct (`SMBWireRequestTable`) を `SMBSession` が `private var` で持つ。

採らない案:

| 案 | 理由 | 再提起に要るもの |
|---|---|---|
| 今の 2 つの型をそのまま struct に入れる | 54 関数を触っても、二重に持つ事実が 1 つも減らない | S1 の後に残る組の更新を 1 か所に集めるだけで足りると示す、実際の失敗の例 |
| 要求 1 つを値の型にする | chunk ごとに struct を写す形は、この経路で 2 回遅くなった (106 の owner、0326 の `SMBNegotiatedSession`) | 命令の数の差が、オブジェクトの案と比べて READ・WRITE とも 0.1% 以内。Linux と macOS の両方で数える |
| `FileId` の索引か、配列の slot を足す | 前者は `beginFileCleanupIntent` のコメントが断っている。後者は 106 で効果が小さかった | CLOSE が多く、同時に飛ぶ要求も多い場面の計測 |

### 段階

各段階は 1 commit で、単独で build とテストを通す。

| 段階 | 中身 | 先に要るもの | 減るもの |
|---|---|---|---|
| S0 (済み) | テスト 3 本 (下) | 無し | |
| S1a (済み) | `pendingMessageIdByIdentity` を消す。`pendingResponses` と必ず一緒に動く写し | 無し | 表 1 つ |
| S1b (済み) | `cancelledBeforeEnqueue` を消し、record の `caller` から導く | 再現テストを同じ commit に入れる | 集合 1 つ |
| S1c (済み) | wire drain のタイマーを record だけに持たせる | 無し | 集合 1 つ・pending の 5 個・組の更新 8 か所・[293](../done/293-refactor-smbsession-send-cleanup-duplicated-rules.md) の D |
| S2 (済み) | cleanup の soft のタイマーを、identity で引く辞書 1 つにする | S0 の 3 本目 | 2 個・組の更新 2 か所・293 の B |
| S4a〜d (済み) | pending を record へ移し、pending の型を消す | S1c・S2。S4c の前に、`transitionTransferRequest` の `.acceptFinal` を直す (S4 の記録の「決めたこと」) | 16 個 (record と同じ値 11・record も持つ事実 5)・組の更新 17 か所 |
| S5 (済み) | 索引 2 つを `SMBWireRequestTable` に入れる | S0 の 2 本目・S4d | 表を直に書く口・293 の C |
| S6 (済み) | 応答の検証を外へ出す | S0 の 1 本目・S5 | actor の 4 関数・276 行 |
| S3 (済み) | 認証の前の送り方でしか通らないテスト 27 本を直す。前の送り方を通るテストは、数えると約 190 本あった。ほかはどちらの送り方でも通るので、書き換えない | S7 の直前に行う | |
| S7 (済み) | 送信の経路を 1 本にする (`usesSenderLoop` を無くす) | S3 | 送り方を見て分かれていた 13 か所・`SMBSession` の 663 行 |

- この issue の候補 1・2 は「包んでから中を整える」順だった。ここでは写しを先に減らす。先に包むと、二重に持つ事実を減らさないまま 54 関数を変えることになる
- S4b〜d は遅くなりうる。class の property は触るたびに排他の検査が走る。106 の Commit 5 では、この検査が増えた命令の上位にあった。命令は約 6.8% 増え、arm64 の CI の読む速さは 8.5% 下がった
- 段階ごとに push を分け、命令の数と CI の 20 組の両方で見る。命令の数だけでは足りない。106 の Commit 3 は、命令の増え方が 4.9% (手元の arm64) なのに、CI の読む速さが 19.2% 下がった (当時の x86 の runner)。
  106 は、thread を起こす回数が増えたためと見ている。ただし context switch の数は、速さの向きを示さなかった (106 の実験 E1〜E5)。見るのは速さと CPU 時間
- 命令の数は、64 KiB あたり READ でも WRITE でも、段階の前の commit より 0.1% を超えて増えないことを、Linux と macOS の両方で確かめる (0326 の候補 7 と同じ幅)。
  段階ごとに相手を替えると、小さい増え方が積み重なっても通る。そこで S2 の前の commit とも比べる。
  CI の 20 組の目安は 0326 と同じで、読む速さは −3.45%、書く速さは −2.43% まで
- S4a〜c の間は、record と pending の両方の費用を払う。途中は値を記録するだけにし、条件は S4d の後に、S4a の前の commit と比べて当てる
- 数え方: Linux は `bin/linux-test instructions` が数える (署名だけの転送)。macOS の道具は repo に無い。benchmark の転送だけを release で build し、`/usr/bin/time -l` の命令の数を前後で交互に数える。0326 で見つけた増え方は、macOS で READ +0.21%・WRITE +0.48%、Linux では +0.03%・+0.08% だった

S0 の 3 本 (2026-12-23 に足した。2 と 3 は、規則を壊すと足した 1 本だけが落ちる):

1. 知らない MessageId への、署名の合わない応答は接続を閉じる: `testAResponseForNoRequestWithAWrongSignatureEndsTheConnection`。
   仕様の順に変えると、前からある `testCleanupDispatchSignatureFailureClosesTransportAndClearsLedger` も落ちる (まだ送っていない要求への応答を見るテスト)
2. credit を待つ間に捨てられた READ が、tree の barrier を完了させる (`settleAbandonedCreditPreparation`): `testTreeCloseDisconnectsBeforeItsDeadlineWhileAShareListingWaitsForCredit`
3. 期限で諦めた tree の cleanup が `.retiredUnknown` を残す (`SMBResourceRetirementLedger.retireTreeCleanupUnsentForDeadline`): `testATreeCleanupGivenUpAtItsDeadlineStaysUnresolvedAndEndsTheQuarantine`

### S1 の記録 (2026-12-23)

写しを消した commit 3 本。1 本ずつ push し、性能も 1 本ずつ測った (2026-12-24)。

- S1a: 表 `pendingMessageIdByIdentity` と、その出し入れだけの関数 2 つ (`storePendingResponse`・`messageId(for:)`) を消した。
  - 表に入るのは、接続前の要求だけだった。接続後の要求について尋ねても、record があるかどうかを問わず、答えはいつも「無い」だった。接続前に送る転送 (テストだけ) には record があり、その `messageId` に同じ番号が入っている。どちらも、消しても答えが変わらない
- S1b: 集合 `cancelledBeforeEnqueue` を消した。`enqueuePostAuthRequest` は、`Task.isCancelled` と、record の `caller` が `.timedOut` かを見る。
  - 設計は、record の `caller` の `.cancelled` も見る形だった。取り消しは、判定をするのと同じ task の `onCancel` からしか来ないので、`Task.isCancelled` だけで足りる。取り消しで `caller` を書き換える文も消した
  - `.localRefusal` (tree を閉じる処理が断った要求) は見ない。拾うと、返す error が `CancellationError` に変わりうる
  - record が無いときは、前と同じく、諦めていないものとして扱う。設計は「諦めた扱いにする」と書いていたが、その枝に届く順が無いので足していない
  - 記録の値は 1 か所で変わる。答えを返した要求や送る前に断った要求が後から取り消されても、`caller` は `.success` や `.localRefusal` のまま残る。前は `.cancelled` に変わり、identity が接続の終わりまで集合に残った。呼び出し元に見える違いは無い
- S1c: 取り消した要求の応答を待つ期限とタイマーを、record だけに書く。集合 `terminalWireDrainTimerIdentities` と、pending の `wireDrain…` の property 5 個を消した。
  - 期限を過ぎたら接続を終わらせる 5 つの関数は、理由だけを渡して `beginWireDrainTerminalization(cause:)` を呼ぶ ([293](../done/293-refactor-smbsession-send-cleanup-duplicated-rules.md) の D)
  - record の `wire` を `.sessionTerminal` にする文は書かない。`failAllPendingResponses` が、同じ turn のうちに、転送以外の全部の record に書く
  - `applyResponseEffect` の期限の判定から、転送の枝を消した。転送の要求はこの期限を持たない
  - 106 の 4.1 は、join が終わるまでタイマーの identity を保つと決めている。record の `wireDrainTimerIdentity` が join の終わりまで残るので満たす

| 段階 | テスト (Linux の container) | Linux の命令の数 (1 つ前との差、READ / WRITE) | macOS の命令の数 (1 つ前との差、READ / WRITE) | CI の 20 組 (1 つ前との差、READ / WRITE の速さ) |
|---|---|---|---|---|
| S1a | 1,568 本 (skip 66) | −0.117% / −0.122% | −0.09% / −0.18% | −1.11% / −2.31% |
| S1b | 1,570 本 (skip 66) | +0.014% / +0.005% | −0.11% / −0.06% | −0.57% / −1.66% |
| S1c | 1,573 本 (skip 66) | −0.961% / −1.013% | −1.57% / −1.56% | +0.42% / +0.49% |

命令の数は 64 KiB あたり。macOS では 4 つの build を 30 回ずつ交互に測り、中央値を比べた。3 本を合わせた差は、macOS で READ −1.77%・WRITE −1.79%。

CI の run と、CPU 時間の差は次のとおり。かっこの中は、コードが同じ 2 つの commit を比べた run で出た幅。速さの幅は READ ±3.45%・WRITE ±2.43%。

| 段階 | run | user CPU (±3.74% / ±4.29%) | system CPU (±5.11% / ±3.97%) |
|---|---|---|---|
| S1a | 51389556365 | +1.35% / +2.85% | −1.73% / +0.43% |
| S1b | 51398339833 | +0.46% / −0.38% | +0.77% / +10.04% |
| S1c | 51402298314 | −0.61% / −0.72% | +3.21% / −0.10% |

幅の外に出たのは、S1b の WRITE の system CPU だけ。95% 信頼区間が −2.97%〜+35.30% で 0 をまたぐので、変更のせいとは読まない。

macOS の job は、runner が割り当てられずに始まらないことがあった。S1a と S1b の Test の run では `macos-tsan` が、S1c の run では `macos-tsan` と `build-test` が動いていない。
3 本を含む 0335 の push の run (51406284096) では、この 2 つの job のテストが通った。

E2E (container Samba の `smb302-encrypted-required`・`smb311-signing-required`) は、3 本とも通った。macOS の `make lint`・lint の規則の自己テスト・debug の build・release の build も通った。
S1c の後の木では、macOS で build した `smbcli` を 8 つのプロファイルの Samba へつないだ。`bin/e2e/smbcli-smoke.sh` と 32 MiB の put / get が、どれも通った。

わざと壊して確かめた。S1a は表を消しただけで、壊せる判定が無い。

- S1b: 5 通りに壊すと、全部のテストのうち 1〜3 本が落ちた。壊し方は、遅れた取り消しで結果を書き換える・後片付けの期限を見ない・`Task.isCancelled` を見ない・この 2 つを両方見ない・転送を断る
- S1c: 17 通りに壊すと、この経路のテスト 101 本のどれかが落ちた。壊した所は、期限ちょうどと期限の後の判定・早く起きたタイマー・応答が済んだ後のタイマーの始末・session を閉じるときの待ち・閉じる理由の文言 4 つ
  - 外してもテストが落ちない所は 4 つある。今の呼び出し元からは届かない枝 3 つと、`wireDrainTimerIdentity` の照合。理由は下に書いた

反証は opus のサブエージェント 1 体に頼んだ。P1 は 0 件、P2 は 2 件、P3 は 9 件。利用者に見える動きは壊せなかった。

- P2 は 2 件ともテストの抜けで、足した
  - 列に入れる前の判定は、転送を除いている。この条件を外すと、転送を取り消しただけで接続が閉じうる。どのテストも落ちなかった
  - 期限切れで接続を閉じる理由の文言は、入れ違えてもどのテストも落ちなかった
- 消せる写しがほかに 2 つ見つかり、消した。取り消しのときに `caller` を `.cancelled` にする文と、接続が失敗したときに待ちのタイマーを取り消す文。session を閉じる処理が、同じタイマーを取り消して終わりを待つ
- 今の呼び出し元からは届かない枝が 3 つある。`sendQueuedControl` の「最終応答を見た後」の枝、`completeOrdinaryDrainIfReady` の期限の比較、`finishAcceptedFinal` の `wireDrainDeadline == nil`。
  どれも、今の呼び出し元は、先に同じことを確かめているか、条件が揃う前にしか来ない。確かめ忘れた呼び出し元が増えたときに働くので残した。本体で記録を 1 つの型へまとめる変更で、確かめる所も 1 つにして消す
- `wireDrainTimerIdentity` は、期限と Task と一緒に入り、一緒に消える。照合を外してもテストは落ちない。次に消せる写しで、消すときは 106 の 4.1 も直す
- 起こせなかった順が 1 つある。`enqueuePostAuthRequest` は、接続の終わり・期限・取り消しを確かめてから、要求を列に足す。この間に接続の終わりが挟まると、呼び出し元は待ったままになる。取り消しが挟まると、その取り消しは失われる (S1b の前は、これも待ったままになった)。確かめた結果は、下の 2 周目の反証に書いた
- 残りは message とこの記録の言い方・数え方で、直した

直した後に、もう 1 周の反証を通した (opus のサブエージェント 1 体)。P1 と P2 は 0 件、P3 は 5 件。
P3 のうち 4 件は、コメント・message・この記録の文の誤りで、直した。残りの 1 件は、上の「起こせなかった順」が Swift 6.4 より前で起きうるという指摘で、動かして確かめた。

- 指摘の中身: Swift 6.2.4 の古い object では、取り消しを確かめてから continuation を作るまでに `swift_task_switch` がある。そこで task が session の列に並び直せば、別の job が挟まる
- 結果: 「挟まらない」と書いていたが、誤りだった (2026-12-24 に訂正)。Swift 6.2.4 では、executor を優先しない task は、ここで session の列を必ず 1 周譲る。その間に接続が終わると、呼び出し元は戻らない。[0341](../done/0341-bug-request-never-returns-when-the-connection-ends-at-the-queue.md) で直した
- 誤った理由: 接続の終わりと取り消しを、確かめた直後に積んだつもりで、1 周遅く積んでいた。積む task も、actor に入るまでに 1 周かかる。
  対照では、同じ所に `await Task.yield()` か async の関数の呼び出しを足した。待ちが 1 周増えるので、対照では遅れて積んだものも間に合い、実験は働いているように見えた
- macOS の Swift 6.4 では、同じ作りの actor の小さなプログラムで測り直した。SDK 27.0 では挟まらず、SDK 26.5 では毎回挟まる
- 間に待ちを足さないことをコメントに書いていた。0341 で、確かめる・列に足す・continuation を登録する、を同期の関数 1 つにまとめたので、要らなくなった

取り下げられた指摘は 4 件ある。

- S1b で、取り消された task の CLOSE が新しく断られる: 前の条件にも同じ確認があった
- S1c で、期限切れの枝が pending を書き戻さない: 枝の前に変えた値は無く、同じ turn で pending は全部空になる
- S1b のコメントの「driver が列から外す」: 外す処理は driver の step か `onCancel` から呼ばれる。言い方が緩いだけ
- S1a を検査した木が commit と違う: 違いはコメントと、テストの偽の transport の直しだけ

### S2 の記録 (2026-12-24)

CLOSE と TREE_DISCONNECT の soft の期限を待つタイマーを、要求の identity で引く辞書 1 つ (`cleanupSoftTimers`) に集めた。
前は同じタイマーの Task と identity を、record・pending・tree の intent の 3 か所に書いていた。

- 起こす関数は `startCleanupSoftTimer(for:deadlines:)` の 1 つ。tree のタイマーは、intent を作るときに 1 度だけ起こす。要求を登録する 2 つの関数は、tree の要求ではタイマーに触らない。
  [293](../done/293-refactor-smbsession-send-cleanup-duplicated-rules.md) の B の写し (intent のタイマーを使うか、新しく起こすかの選び方) は消えた
- 外す所は 5 つ。record の回収・tree の後片付けの終わり・要求の無いまま期限を過ぎた tree・pending を外すとき・接続の失敗。最後の 1 つで外すのは、認証の前に送った要求だけ
- 期限が来ても、答えが決まった要求と、辞書に無いタイマーでは何もしない。前は、タイマーの identity を 3 か所と比べていた
- 応答ごとに辞書を引かないように、引くのは `cleanupDeadlines` のある要求だけにした

動きが変わったのは、soft の期限が、接続の失敗か tree の断りと重なる順だけ。

| 順 | 前 | 今 |
|---|---|---|
| 接続の失敗が決まった後、呼び出し元が受け取る前に期限が来た | タイマーが先に走ると、CLOSE と TREE_DISCONNECT の失敗は `timedOut` に変わる | 接続の失敗のまま返す |
| tree の要求が送る前に断られるか失敗した後で、タイマーが届いた | 期限切れとして扱い、`timedOut` を返す | 何もしない。元の失敗を返す |
| 接続が失敗した後に、tree の後片付けが終わった | `closeTransportAndWait` は、取り消したタイマーの終わりを待つ | 待たない |

期限が来た後も、要求がある間は辞書の項目を残す。接続の失敗ではタイマーを取り消さない。取り消して終わりを待つのは session を閉じる処理だけで、待つのは record が残っている要求のタイマーだけ。

前の形にあった不具合も 2 つ無くなった。どちらも利用者には見えない。

- 接続の失敗の後に、起きていたタイマーが届くと、送った要求の record の `send` が `.neverSubmitted` に変わった。その record は、session を閉じる処理でも回収されなかった
- タイマーが CLOSE の catch より後に届くと、`softExpiredCleanupOwners` に identity が残った

検査:

| 検査 | 結果 |
|---|---|
| Linux の全部のテスト (container) | 1,593 本 (skip 66) を 3 回。どれも成功 |
| container Samba の E2E (`smb302-encrypted-required`・`smb311-signing-required`) | 2 本とも通った |
| macOS | `make lint` 0 件、lint の規則の自己テスト、debug と release の build |
| `unused_declaration` | 0 件 |
| 命令の数 (0335 の後との差、READ / WRITE) | macOS −0.704% / −0.661%、Linux −0.414% / −0.413%。要求が無い tree のタイマーを外す 1 行を足す前に数えた |
| CI の 20 組 (0340 の後との差、READ / WRITE の速さ) | −2.30% / −1.04%。3 回測った (下) |

CI の値のうち、同じコードの幅を外れたのは READ の system CPU だけ (+5.37%、95% 信頼区間 +1.36〜+9.72)。測り直す前に「3 回のうち 2 回以上で幅を外れたら変更のせいとする」と決め、同じ 2 つの commit をあと 2 回測った。外れたのは 1 回目だけなので、揺れとみなした。

| run | READ の速さ | READ の system CPU | WRITE の速さ | WRITE の system CPU |
|---|---|---|---|---|
| 51452020853 (push) | −2.30% | +5.37% | −1.04% | +0.73% |
| 51457970682 | +0.39% | −2.35% | +0.85% | −5.32% (減る向きに外れた) |
| 51460762196 | +2.02% | −3.15% | +0.95% | +1.42% |

わざと 18 通りに壊すと、どれもテストが落ちるか、止まった。壊した所は、外す 5 か所・答えが決まった要求の判定・早く起きたタイマーの待ち直し・session を閉じるときの待ち・タイマーを起こす 3 か所など。
次の 4 つは、壊してもテストが落ちない。テストは足していない。

- 期限を扱った後に、タイマーが自分を取り消す: 終わりかけの Task を取り消すだけで、動きは同じ
- 送った CLOSE のタイマーを、session を閉じた後も辞書に残す: 残るのは終わった Task だけ
- TREE_DISCONNECT で、上の表の 1 行目と 3 行目を前の動きに戻す: 見える違いは `cleanupFailed` の理由の文だけ。CLOSE の側はテストが見ている
- `performTreeCleanup` が、期限を過ぎたときに `cleanupSoftDeadlineDidFire` を呼ばない: 後から届くタイマーが同じ処理をする

記録を持たない要求 (認証の前に送ったもの) のための枝が 1 つある。`failAllPendingResponses` の `usesSenderLoop` の判定で、製品の後片付けの要求は通らない。S7 で一緒に消した。

反証は opus のサブエージェントに 5 回頼んだ。P1 と P2 は 0 件で、P3 はどれも直した。最後の 1 回は S4 と一緒に頼み、直したのはコメントと commit message だけ。
途中で、期限切れで session を終わらせた要求が `connectionClosed` を受け取る不具合が見つかった。前からあるもので、先に [0340](../done/0340-bug-cleanup-request-past-its-deadline-gets-connection-closed.md) で直した。

取り下げられた疑い:

- session を閉じる処理が、答えの決まった CLOSE のタイマーも待つようになって止まる: 製品のタイマーは、取り消すと戻る。タイマーが自分を待つ順も無い
- 期限の前に終わった要求で、期限が働く: 最後の応答を扱う処理が、同じ turn で pending を外す
- 同じ要求に 2 つ目のタイマーが起きる: 起こすのは、CLOSE の登録と tree の intent の 1 回ずつ
- credit を待つ CLOSE が tree に断られると、record とタイマーが残る: 断られた要求は grant を受け取らない。`credit` が `.refunded` になり、一緒に外れる
- 接続の失敗の後は、CLOSE のタイマーも待たなくなる: 送った CLOSE の record は、session を閉じる処理がタイマーを待った後に回収する
- error が接続の失敗に変わると、削除や作成が 2 回走る: 再試行の判定は、`timedOut` と接続の失敗を分けない。`makeDirectory` と `delete` は再試行しない
- 取り消した CLOSE で期限が働かない: `onCancel` は、後片付けの要求では何もせずに戻る
- 答えの決まった tree の要求で `expireClose` を呼ばず、close が止まる: 要求の record があるのは barrier を過ぎた後で、待つ相手がいない

### S4 の記録 (2026-12-24)

応答待ちの記録の型 (`SMBPendingResponse`) を消し、送った要求の状態を、要求の記録だけに持たせた。MessageId で引く辞書と送信待ちの列も、同じ記録を指す。commit は 9 本に分けた。

動きか記録が変わったのは次の所。呼び出し元が受け取る結果は変わらない。

- 接続の終わりで失敗した転送の要求の `wire` は、`.finalAccepted` でなく `.sessionTerminal` と書く。tree の後片付けは、失敗したときでなく、session の task が全部終わったときに、その要求を待ち終える
- 認証の前に送った要求も、取り消しと成功と自分の失敗を `caller` に書く。接続の終わりで失敗したときは書かない。その後に読む所は無い
- 最終応答の後は AsyncId を読めない。読むのは、最終応答を受け入れるまでの照合と、CANCEL を作るとき。どちらも最終応答の後には来ない
- 性能の log の `victim` の行の `detail` は、要求 1 つを `MessageId:command` と書く。いつも 0 だった 3 つ目の値を消した

決めたこと:

- `markRequestSent` の順は変えていない。転送の window の `sendPhase` を `.sent` にしてから barrier を確かめ、その後で `send` を `.fullySent` にする
- 応答の無い失敗の `wire` は、`transitionTransferRequest` の `.acceptFinal` で書き分ける。`.callerTerminal` の `wire` で渡す案は採らない。`failTransferRequest` は続けて `.acceptFinal` を呼び、書いた値を上書きする
- 預かった最終応答は、応答待ちの索引から外すときに捨てる。転送の要求の記録は、データを渡し終えるまで残るので、そこまで frame を持たせない
- S1 の記録が「本体で消す」と書いた、今の呼び出し元からは届かない枝 3 つは、S4 では残した。`sendQueuedControl` の「最終応答を見た後」・`completeOrdinaryDrainIfReady` の期限の比較・`finishAcceptedFinal` の `wireDrainTimer == nil`。
  確かめ忘れた呼び出し元が増えたときに働く。S7 で 2 つを消し、期限の比較を残した

消した欄を残し、読むたびに新しい値と比べる写しを作って、全部のテストと E2E を回した。32,906 回比べて、食い違いは 0 件だった。

検査:

| 検査 | 結果 |
|---|---|
| Linux の全部のテスト (container、commit ごと) | どれも成功。先端は 1,595 本 (skip 66) |
| container Samba の E2E (`smb302-encrypted-required`・`smb311-signing-required`) | 2 本とも通った |
| macOS | `make lint` 0 件、lint の規則の自己テスト、debug と release の build |
| `unused_declaration` | 0 件 |
| 命令の数 (S2 との差、READ / WRITE) | macOS −10.084% / −9.937%、Linux −5.496% / −5.697% |
| CI の 20 組 (S2 との差、READ / WRITE) | 速さ +6.81% / +5.29%、user CPU −6.80% / −6.20% (4 つとも、同じコードの幅の外で p < 0.001)。system CPU −1.97% / −2.53% は幅の中。run 51464648847 |

わざと 8 通りに壊すと、5 通りはテストが落ちるか止まる。残る 3 通りは次のとおり。

- 取り消した要求の数に、転送の要求を入れない条件: 転送の要求は、取り消すと索引から外れる。この条件で結果は変わらないので消した
- 預かった最終応答を捨てる所: S5 で足したテスト (`testTheFrameOfAResponseDoesNotStayWithARequestThatStays`) が見る
- 期限切れを `caller` に書く 1 行: S4 の前からあり、この値を読む所が無い。テストは足していない

反証は opus のサブエージェント 2 体に頼んだ。1 体は送信・応答・転送、もう 1 体は期限・取り消し・後片付けと接続の終わりを見た。
P1 と P2 は 0 件。P3 は、重なりを除いて 10 件。どれもコメント・commit message・issue の文の誤りで、直した。

message に書いていない削除も見つかった。動きは同じ。

- tree の後片付けが要求を選ぶときの、TreeId の比較: 記録の `treeIdentity` は同じ header から作り、TreeId を含む
- `cancelPostAuthRequest` の `usesSenderLoop` と世代の確認: 応答待ちにいる認証の後の要求は、必ず送信の loop を通る
- `runSenderLoop`・`applyResponseEffect`・`finishAcceptedFinal` などで、記録を表から引き直す所: 列にいる要求と応答待ちの要求は、回収の条件を満たさない。必ず表にある

`enqueuePostAuthRequest` は、要求を列に足してから continuation を作る。前は continuation の中で足していた。Swift 6.2.4 では、中で足すと領域の検査に通らない (0341 では、クロージャの中で要求の表から記録を引き直して通した)。
間に別の job が挟まると、呼び出し元は戻らなくなる。S1 の実験から挟まらないと読んでいたが、誤りだった。前の形でも、接続の終わりが挟まると戻らなかった。[0341](../done/0341-bug-request-never-returns-when-the-connection-ends-at-the-queue.md) で直した。

壊せなかった順:

- 呼び出し元に 2 回返すか、返し忘れる: continuation は、取り出すと無くなる。取り出すのは `failCaller` と `finishAcceptedFinal` だけ。要求を列か応答待ちから外す経路は、このどちらかを呼ぶ
- credit を待つ間に記録が回収され、continuation を入れる相手がいない: 回収できるのは、credit が要らない要求・返した要求・接続の終わりで捨てた要求だけ。そうなった要求の待ちは error で終わる
- 送った転送の失敗が、送る前の断りとして扱われる: 断りの error を作るのは、MessageId を割り当てる前だけ
- 預かった最終応答を 2 度取り出す: 取り出す前に、必ず応答待ちの索引を引く
- `wire` を `.sessionTerminal` と書いた転送を、tree の後片付けが待ち続ける: session を閉じる処理は、task が全部終わった後に barrier を全部閉じる。閉じる処理の側は barrier を待たない
- 期限と取り消しが前後する: 先に来た方が `caller` を書く。後の方は `.pending` でないのを見て戻る
- 期限切れや取り消しの後に届いた最終応答で、結果が変わる: `caller` は変わらない。CANCEL が送られていなければ捨てる

### S5 の記録 (2026-12-24)

要求の記録を `SMBWireRequest` に、identity と MessageId の 2 つの索引を `SMBWireRequestTable` にした。どちらも `SMBWireRequest.swift` にある。
要求の欄を組で書き換える所と、欄を 10 個ほど読んで決める判定も、要求のメソッドとプロパティに移した。commit は 3 本。動きは変えていない。
続けて、error から `caller` の値を決める規則を `SMBRequestCallerState` の初期化 2 つにまとめた ([293](../done/293-refactor-smbsession-send-cleanup-duplicated-rules.md) の C)。記録の値だけが変わる要求は、その commit の message に書いた。

actor に残したもの:

- 応答の来ていない要求があるか・取り消した要求がいくつあるかを数える所。読む欄は 1 つずつで、表の側に置いても session が読む量は減らない
- 準備中の credit (`treeCreditPreparations`) の確認。要求は知らない
- 転送の要求が送らずに終わる 3 か所。`wire` も書く別の組なので 0337 で扱った

検査:

| 検査 | 結果 |
|---|---|
| Linux の全部のテスト (container、commit ごと) | どれも成功。先端は 1,613 本 (skip 66) |
| container Samba の E2E (S4 と同じ 2 つ) | 2 本とも通った |
| macOS・`unused_declaration` | S4 と同じ。0 件 |
| 命令の数 (S4 との差、READ / WRITE) | macOS −0.457% / −0.298%、Linux −0.014% / −0.021% |
| CI の 20 組 (S4 との差、READ / WRITE) | 速さ −0.52% / +0.05%。READ の system CPU だけが、同じコードの幅 (±5.11%) を外れた (+5.33%、95% 信頼区間 −2.04〜+12.56)。run 51471283457 |

CI の値のうち READ の system CPU は、同じコードの幅を少し外れた。0333 と 0337 を push した後に、S4 の commit と比べて 2 回測り直した。2 回とも幅の中なら揺れとみなすと、測り直す前の 2026-12-24 に決めていた。結果は −0.95% (run 51503862631) と −2.75% (run 51509567224) で、どちらも幅の中に入ったので、揺れとみなす。

CI の Test の `build-test` は、S4 と S5 の push では走らなかった。GitHub が macOS の runner を割り当てられなかった。0333 の push の run (51474384730) で、S4・S5・0333 の変更をまとめて確かめた。

足したメソッドと判定を、わざと 51 通りに壊した。落ちなかった 5 通りのうち 4 通りは、テストを足して落ちるようにした。残る 1 通りは、`isAwaitingResponse(_:)` の「同じ要求か」を「MessageId があるか」に変えるもの。同じ接続で MessageId は使い回さないので、動きは同じ。
293 の C は 7 通りに壊した。落ちなかった 4 通りのうち 1 通りはテストを足した。残る 3 通りで変わるのは、製品が読まない記録の値だけ。

反証は opus のサブエージェント 1 体に頼んだ。P1 と P2 は 0 件、P3 は 7 件、細かい指摘は 9 件。
P3 は全部直した。1 件はテストの抜けで、受け取りの記録を session の表に持たせないことを見る検査が、新しいファイルを読んでいなかった。残りの 6 件はコメント・message・issue の文の誤り。

細かい指摘のうち、直していないもの:

- 「認証の前の要求は MessageId だけで見つかる」というコメントは、認証の前の転送に当たらない: 通るのはテストだけで、S7 で無くなった
- 要求の表をまとめて空にする関数を足しても、検査が見つけない: 今その関数は無い
- 送信の経路の検査が `SMBWireRequest.swift` を読まない: 今そこに Task も executor の移動も無い
- `testActiveRecordRemovalUsesReclaimerAndTerminalJoinNormalization` が見つけるのは、転送の要求の側の呼び出し: 転送でない側は別の検査が見ている
- テスト用の数え方の名前 `pendingResponses`・`requestReclaimWaiters` が前のまま: 数えるものは変わっていない

壊せなかった順:

- 1 つの要求を 2 回回収する・回収を待つ相手とすれ違う: 回収の途中に await が無い。待ちを登録する所も、回収できるかを同じ turn で確かめる
- 表を書き換えている間に、起こした待ち手が走る: 起こしても session の列に並ぶだけで、その場では走らない
- 表から外れた CLOSE が送信待ちの列に入る: soft の期限と credit の受け取りがどの順で重なっても、CLOSE は error で終わる。列には入らない
- 表を変数に写して書き換え、本体が変わらない: 写す所は無い

### S7 の記録 (2026-12-24)

送信の経路を 1 本にした。session に 1 つの送信の loop が、NEGOTIATE と 2 つの SESSION_SETUP も送る。SMB CANCEL を送るのも、この loop だけになった。
`usesSenderLoop` と、それを見て分かれていた 13 か所 (製品の 12 か所とテスト用の 1 か所) は無くなった。`SMBSession` は 9,453 行から 8,790 行になった。

commit は 4 本で、1 つの push にまとめた。S7-1 だけでは、呼ばれない関数が残って `make lint-analyze` が落ちる。

| commit | 中身 | 製品の動き |
|---|---|---|
| S7-0 | 送らない要求を作るテストの入口を、loop が作る形に揃える | 同じ |
| S7-1 | 認証の 3 つの要求も loop で送る | 下の表 |
| S7-2 | 認証の前の送り方だけが使っていたものと、結果を決めない確認を消す | 性能の log の文字だけが変わる |
| S7-3 | 全部の要求が通るものの名前から `PostAuth` を外す | 同じ |

認証だけの小さい送受信を別に持つ案は採らなかった。受信・期限・失敗の処理がもう 1 組要り、受信の loop との調整も要る。
再提起に要るもの: 認証の要求だけに要る送り方があり、送信の loop に足せないと分かる例。

S7-1 で変わった動き。送る bytes は同じ。

| 場面 | 前 | 後 |
|---|---|---|
| 接続が済んだ後、最後の SESSION_SETUP を列に入れる前に、`connect()` を呼んだ task を取り消す | 認証を最後まで続ける。サーバが受け入れれば次の TREE_CONNECT が `CancellationError` で終わり、断れば `logonFailure` で終わる | 残りの要求を送らずに `CancellationError` で終わる |
| credit が 0 で待つ間に取り消す | 待ち続ける | 待つのをやめて終わる |
| 受信を始める時 | 送り終えた後 | 送る直前 |
| 送信の失敗と受信の失敗が重なり、受信の失敗が先に届く | 起きない。送信の失敗がいつも先で、`connectionClosed` を返す。理由が `timedOut` などなら warning (`session_closed_on_fault`) も出る | 受信のエラー (`connectionClosed`・`socketFailure`・`timedOut`) を返す。送信が落ちた理由の warning は出ない |
| 性能の log の、認証の要求の行 | `pending`・`sent` | `queued`・`commit`・`sender_frame`・`sender_wake`・`sender_exit` |

接続を待つ間に取り消すと `CancellationError` で終わることと、送信の途中か応答待ちの間に取り消しても応答か期限まで待つことは、変わらない。最後の SESSION_SETUP を列に入れた後の取り消しは、終わり方も前と同じで、サーバの答えで決まる。
失敗が重なったときのエラーが変わっても、再試行・再接続をするかどうかと `smbcli` の終了コードは変わらない。認証の後の要求は、前からこの動きだった。

S7 で決めると書いてあったこと:

- 届かない枝 3 つ (S4 の記録): `sendQueuedControl` の「最終応答を見た後」と `finishAcceptedFinal` の確認は消した。前者が見る CANCEL は、最終応答を受け取る処理が列から外す。後者は呼び出し元が 1 つになり、そこで確かめた要求を渡す。
  `completeOrdinaryDrainIfReady` の期限の比較は残した。4 か所の呼び出し元は、どれも先に時刻を比べる。比べ忘れた呼び出し元が増えたときに働く
- `reserveCredit` の `cancellationToken`: 消した
- 記録だけを書く event を、転送でない要求の書き込みとまとめるか ([0337](../done/0337-refactor-extract-transfer-request-ownership.md) の「残り」): まとめない。転送の要求の記録を書く入口を 1 つにするのは 106 の決定で、送信の経路の数とは関係が無い
- 列へ入れる前の断りで、転送の要求の credit を返す形 (同じ「残り」): 今は起きない。長さは予約した credit に合わせて決めるので、余りは出ない。`.commit` から列へ入れるまでに待ちが無い。断りの枝ごと外せるかは [0338](../done/0338-refactor-extract-send-queue.md) で決める

消した確認のうち、上に書いていないもの:

- 送る直前に、session の終わりと取り消しをもう 1 度見る所: loop が見てから送るまでに待ちが無い。session が終わると transport も閉じる。閉じた transport への送信が失敗することは `SMBTransport.close()` の契約
- loop の終わりで、列に残りがあれば loop を起こす所: loop が終わるのは、列が空だと見た直後か、session が終わったときだけ
- 取り消した要求が片付くかを、CANCEL を積んだ後に見る所: 最終応答と送信の終わりは、それぞれが届いたときに見ている
- 最終応答を受けた CLOSE のタイマーを、応答待ちから外すときに止める所: 応答の後に鳴ったタイマーは `cleanupSoftDeadlineDidFire` の `isAnswered` で捨てられる。要求の記録を消すときに止まる

結果を決めないが、残した確認が 1 つあった。`SMBWireRequest.canFinishFinalResponse` の `isFullySent` で、S7 では `ownsSendWork` が同じことを見ていた。
→ 0338 が `ownsSendWork` を消したので、送信中かを見るのは `isFullySent` だけになった (2026-12-24)。

送信の loop は、要求を列から取り出してから MessageId を付けるまで待たない。待つ所を入れると、その間に session が終わった要求の呼び出し元へ、誰も答えない。
`failAllPendingResponses` が答えるのは、列にある要求と応答待ちの要求だけ。テスト用の hook でここを待たせると、壊していないコードでも呼び出し元が戻らなかった。この理由は `runSenderLoop` のコメントに書いた。

検査:

| 検査 | 結果 |
|---|---|
| Linux の全部のテスト (container、commit ごと) | どれも成功。先端は 1,644 本 (skip 66) |
| container Samba の E2E (S4 と同じ 2 つ) | 2 本とも通った |
| macOS・`unused_declaration` | S4 と同じ。0 件 |
| 命令の数 (S3 との差、READ / WRITE) | macOS −2.15% / −2.17%、Linux −0.64% / −0.95% |
| 命令の数 (S2 の前との差、READ / WRITE) | macOS −17.57% / −16.77%、Linux −7.26% / −7.73% |
| CI の 20 組 (S3 の push との差、READ / WRITE) | 0341 の直しと一緒の push。速さ +2.61% / +2.01%、user CPU −0.59% / −1.90% で、同じコードの幅の中。READ の system CPU だけが幅の外で −37.36% (減る向き。理由は調べていない)。run 51526706613 |
| 同じ、S3 の push (候補 8 の push との差) | 速さ −0.21% / −0.34%。8 行とも、同じコードの幅の中。run 51514951003 |

S7-1 を 8 通り、S7-2 を 23 通りに、わざと壊した。回したのは全部のテストでなく、関わるクラスのテスト。29 通りで落ちた。落ちなかった 2 通りは、壊しても結果が同じになる。

- 認証の要求の送信の失敗を loop が捨てる: `sendFramedPacket` が先に session を終わらせる。両方を外すとテストが落ちる
- close が送信の task を取り消さない: 閉じた transport が送信を終わらせる

途中で壊したときに分かったことは 3 つ。

- close が、残った要求を片付ける前に送信の loop の終わりを待つことは、見るテストが無かった。足した (`testTheEndOfTheSessionWaitsForTheSenderLoop`)
- loop の終わりで loop を起こす所は、結果を決めない。製品からも消した (上)
- 認証の packet を署名つきの送り方で送っても、認証が終わるまで鍵が無いので結果は同じ

消したテストは 4 本。どれも、もう作れない形の要求を見ていた。S7-0 で消した 3 本は、消す前と後を同じ 18 通りに壊して比べた。関わる 5 つのクラスでは、どちらも同じ 14 通りでテストが落ちた。S7-2 で消した 1 本は、その形の要求を作る関数ごと消えた。

| テスト | 見ていた形 | 今も要ることを見るテスト |
|---|---|---|
| `testRetiredPendingFullSendDoesNotStartAnIdleReceive` | 送り終える前に、応答待ちから外れた要求 | |
| `testUnsentResponseIsDiscardedAndReaderRemainsSingle` | MessageId があるのに、まだ送り始めていない要求 | 知らない番号の応答を捨てる: `testUnknownMessageIdIsDiscardedBeforeLaterRequestReusesIt`。応答を待つ要求が 2 つあっても受信の task は 1 つ: 足した `testTheRequestsThatWaitForTheirResponsesShareOneReader` |
| `testTheTimerOfACloseSentBeforeAuthenticationLeavesWithItsConnection` | 認証の前に送った CLOSE | |
| `testARequestSentBeforeAuthenticationIsFoundByItsMessageIdOnly` | MessageId でだけ引ける要求 | |

`SMBResponseValidatorTests` の「まだ送っていない要求への応答」の 2 つの場合も、S7-2 で同じ理由で消した。

設計は、opus のサブエージェント 1 体に反証を頼んだ。P1 は 0 件、P2 は 2 件、P3 は 7 件で、1 つの直し方を除いて採った。

- 採らなかった直し方: 送信の loop が付ける番号と packet の番号を比べ、違えば error にする。番号がずれる順は見つからず、比べる処理は送るたびに走る。代わりに、認証の packet には番号を書き込まない。ずれると認証のテストが落ちる
- P2 のもう 1 件: 送信と受信の失敗が重なる場面を、設計は書いていなかった。上の表に足した

実装の反証は、製品の動きとテストに分けて、opus のサブエージェント 2 体に頼んだ。P1 は 0 件、P2 は 3 件、P3 は 22 件 (2 体で重なるものを含む)。全部採った。製品の動きを変える直しは無い。

- P2 は、取り消しの場面の書き漏らしと言い過ぎ、失敗が重なったときに warning が出なくなることの書き漏らし、`unused_declaration` を途中の commit の結果で書いていたこと。上の表と「検査」を直した
- テストは、close が loop を待たなくても通ることがあった 1 本を直し、受信の task が 1 つであることを見る 1 本を足した
- 直したものを、もう 1 体に見せた。P1 は 0 件、P2 は 1 件、P3 は 5 件。どれも記録の文とテストの説明の誤りで、全部直した
- 反証の中で取り下げられたもの: transport が自分から `CancellationError` を投げる場合。呼び出し元のエラーと warning は前と同じで、性能の log の `close_transport` の `cause=` だけが変わる

### 反証の結果

依頼は「この設計は誤りだという前提で壊す」。指摘は 19 件 (P1 1・P2 7・P3 11) で、18 件を取り入れた。設計の細かい所だけを直したものは、ここには書いていない。
残る 1 件は数え方への異論で、数は変えていない。組の更新の 27 か所のうち `applyCleanupDeadlineEvent` の 1 か所には、pending の側に対応する事実が無い。

- P1: 設計は、S6 を「本体を待つ理由が無い」として切り離すよう勧めていた。0326 に、待つ理由 (先に境界を決めると作り直しになりうる。今は 0333 にある) を書いてあった。その心配は、設計が書いた signature で実際に起きていた (0333 の「保つこと」の `finalSeen`)。推奨を「本体と一緒に行う (S5 の後)」に変えた
- P2: 命令の数を Linux だけで見る条件・「この領域だけを変えた commit は 0」という数・067 の B の近さ・決め直す時期・接続前の転送の索引・`docs/smb-protocol.md` に入れる文の案
- 壊せなかったもの: S1 の 3 本が今と同じに動くこと (取り消し・期限・接続の終わりが重なる順を並べて読んだ)、上の数、「片方だけの更新が原因の不具合は見つからない」、S0 の 3 本が組めること

調べる途中で見つけた食い違い:

- `docs/smb-protocol.md` は、知らない MessageId への応答を署名を確かめる前に捨てると書いていた。コードは署名を先に確かめる (署名を確かめないのは、平文の STATUS_PENDING・署名フラグの無い frame・署名の鍵が無い session)。文書の側を直した
- `transitionTransferRequest` の `.acceptFinal` は `wire` の `.sessionTerminal` を上書きしうる。終端の join が元に戻すので、今は害が見つからない。S4 で上書きしなくなった
- `closeTransportAndWait` は、pending の `timeoutTask` と `cleanupDrainTask` を取り消すだけで待たない。どちらも起きた後に世代か表を見て戻るので、害は見つからない
- 288 が未確認で残した「sender loop が断ってから record を回収するまでに、取り消しが入るか」の答えは「入る」。`runSenderLoop` の catch が `refundCredit` を待つ間に入る。`enqueuePostAuthRequest` の catch が集合から外すので、害は無い

### 決めたこと (2026-12-23)

3 つとも、ユーザー許可 (2026-12-06。判断待ちの問いは、推奨が opus の反証を通れば選んで進めてよい) により、レビューの上で推奨を採った。ユーザーが選んだ決定ではない。2 は、次の日のユーザー指示を受けて変えた。

1. S1 (写しを消す commit 3 本) は、本体を待たずに入れる
   - 得るもの: 表 1 つ・集合 2 つ・pending の property 5 個・組の更新 8 か所と、293 の D が消える
   - 失うもの: 送信と応答の経路に触る push とレビューが 3 本増える。3 本とも chunk ごとに通る所を変えるので、1 本ずつ性能を測る。S1b は取り消しと期限の経路も変える
   - 入れないと、本体を始めるときの変更が、19 関数の分だけ大きいまま残る。それまでにこの領域を触る変更は、写しの分も書く
   - 変えた前の決定は 3 つ。どれにもユーザー決定の印は無い
     - 「先回りしない」(2026-12-18)。例外は、0326 の候補 7 に続いて 2 つ目になる
     - この issue の「候補 3・4 を待つ条件は変えない」(2026-12-23)。S1 は候補 3 の一部
     - 293 の冒頭の、B・C・D を 121 の候補 3 と一緒に再開するという決定。S1c は D を消したので、293 も直した
2. 本体は待つ → 行う (2026-12-24 に変えた)
   - 変えた理由: ユーザー指示「つぎの5hリセットのタイミングでそれらのsub issueをやりやすい順番で処理していって」(2026-12-24)。「それら」は 0326 の子 issue で、そのうち 0333・0337・0338 に本体が先に要る。
     指示は 121 を名指ししていない。含まれると読み、ユーザーにそう伝えた
   - 待つなら、組の更新が 19 か所残る。失うもの: 067 の B を選んだとき、本体の分だけ B の着手が遅れる
   - 始めると、残る 19 か所も無くなり、0326 の候補 4・8・9 と、293 の B・C を続けられる。失うもの: 今の経路が通ってきたテストと実績。すべての要求が通る所の作り替えなので、壊れたときの範囲は 0326 のどの候補よりも広い。
     テスト約 155 本を移す間に、そのテストが守っていたものを落としうる。速さも落ちうる。大きい動画を読む速さが数 % 落ちても CI の gate (−15%) では止まらないので、段階ごとに命令の数と 20 組の値を読む
3. S6 (応答の検証) は、S5 より先に出さない
   - 検証は actor の中に残る。失うもの: 検証が状態を書かないことをコンパイラが守る利点と、応答 1 つの検証を session なしでテストできる利点を、S5 まで待つ
   - 先に出すと、上の 2 つの利点を先に得る。失うもの: S5 までの変更のたびに、値の写しを作る所を書き直す手間。応答ごとに通る所を変えるので、性能の計測も 1 回要る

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
- [x] 候補 3（S0〜S7。記録は「候補 3 の設計」にある）
- 候補 4 と、transfer の step を分ける作業は未着手（trigger: 送信の経路か transfer の engine に機能を足すとき）
- 201 から継続した 2 つは済んだ (2026-12-24)。record の `responseProtectionPolicy` は、S5 で要求の記録 (`SMBWireRequest`) に入れた。接続前 (pre-auth) の枝は、S7 で経路ごと無くなった。テストの `SMBSession(signingKey:)` は直さずに済んだ
- 214 から継続したものは済んだ (2026-12-24)。ソースの字面を読む検査のうち、書く場所を型で限れるものを、可視性で守る形に替えると決めていた。
  要求の 2 つの索引と、転送の owner の欄は、宣言したファイルの外から書けない。字面の検査に残したのは、可視性では守れないもの。要求を表から外す所・転送の要求を引く所・送信の loop に Task を足していないかなど
- 195 から継続 (2026-12-24): `SMBSessionSecurityContext` の `init` は、署名の準備の失敗を握り潰す (195 の記録 5)。本番では鍵が nil なので、握り潰す失敗は無い。鍵を渡すのはテストだけ。`SMBSession` の鍵つきの `init` を次に変えるときに直すとしていた。S3 で直すつもりだったが、移したテストも鍵つきの `init` を使い続けるので、変える理由が無かった。直す条件は `SMBSessionSecurityContext.init` のコメントに残してある
- 146 から継続 (2026-12-24): READ の応答を受け入れる規則が、`SMBSession` の 4 か所に写されている (`readChunkReportingRequestedLength`・`stopReadTransferForEarlyFinal`・`completeReadTransferRequest`・転送の driver の `.decode`)。
  146 は、この issue の着手の条件まで待つとしていた。候補 3 では扱わず、transfer の step を分ける作業と一緒に待つ
- 288 から継続 (2026-12-18): 候補 3 と transfer の engine に、288 の監査 (設計系) の 2 件を含める。同じ trigger で行い、先回りしないとしていた。2 つとも済んだ (2026-12-24)
  - タイマーの状態の持ち主が 2〜3 ある。wire drain の deadline・task・identity は record と `SMBPendingResponse` の両方に、cleanup のタイマーの task・identity は record・pending・tree の intent の 3 か所にあり、組で書かれている (片方だけを更新すると cancel が古いタイマーを見る)。候補 3 で持ち主を 1 つにする
    - → した (2026-12-24)。wire drain のものは record だけが持ち (S1c)、cleanup の soft のタイマーは辞書 1 つが持つ (S2)
  - read と write の transfer engine は、名前の X を Read / Write に変えると同じになる関数が 19 組ある (`extension SMBSession` の転送の部分を `func` の名前で数えた。名前の違う写しは数えていない)。写しの間の差は 3 つで、どれも差を分ける理由は commit にも本文にも無い: drain タイマーを write は同じか早い deadline なら張り直さない (read は毎回張り直す。274 は、テストを直す範囲として製品のタイマーを変えないと決めている) / `discardCompleted…Slots` は read だけが変化を signal する / `failTransferRequest` は read を関数に任せ write は inline。共通の状態と手順を 1 つにする
    - 2026-12-23: この写しを 1 つにする作業だけは、機能を足すのを待たずに進める。[0326](../done/0326-refactor-extract-domains-from-large-types.md) の候補 7 で行う。候補 3・4 を待つ条件は変えない
    - → 0326 の候補 7 で解消 (2026-12-23)。共通の状態は `SMBSessionTransfer` が持つ。写しの間の差のうち `failTransferRequest` は無くなり、残りの 2 つ (drain のタイマーの張り直し・捨てた slot の後の signal) も、後の commit で WRITE の書き方に揃えた
  - 送信と cleanup の経路のほかの写し (FileId の拒否の規則・cleanup のタイマーの選び方・caller state の分類・wire drain の終端のブロック・ledger と lifecycle の組の遷移・request identity を作る手順・関数の中の局所の写し・cleanup の hard grace の固定、の 8 種) は 293 に書いた。候補 3 と一緒に寄せる
- 0326 を起票 (2026-12-23): `SMBSession` など大きい型から出せる候補を並べた。候補 3 を待たずに出せるのは、接続の確立・tree の受け入れ判定・診断の 3 つで、`SMBSession` の製品のメソッドの 4% ほど。応答の検証・転送の所有権の遷移・送信待ちの列は、ここの候補 3 を待つ。[0326](../done/0326-refactor-extract-domains-from-large-types.md)
  - 接続の確立は出した (2026-12-23)。上の記録にある `negotiateRequestSnapshot`・`negotiateResponseResult` は `SMBNegotiatedSession` の `offer`・`answer` になった。`SMBSessionSetupOutcome` と `requireEncryptionKeyIfDemanded` は `SMBSessionHandshake.swift` にある
- 2026-12-28: [067](../done/067-perf-partial-read-api-for-thumbnails.md) の B (CREATE と READ を 1 つのフレームで送る) は、再開の条件 (送信の経路に機能を足す) に当たった。2 つとも行わず、保留を続ける
  - 候補 4 (`SMBReaderEpoch`): B は reader の状態を書かない。`readerLifecycle.activeGeneration` を 2 か所で読むだけで、今までの読み方と同じ
  - transfer の step: B の READ は転送の engine を通らない
  - READ の応答を受け入れる規則: 4 か所のうち `readChunkReportingRequestedLength` のものを `SMB2Read.data(in:requestedLength:)` に移し、B も同じものを呼ぶ。転送の側の 3 か所は残っている
  - B が足した「2 つの要求で 1 つの結果を返す」状態は `SMBCompoundedRead` が持ち、`SMBWireRequest` から見える口は、呼び出し元の設定・取り出し・応答待ちかの 3 つにした
