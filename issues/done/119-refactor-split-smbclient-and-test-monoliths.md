# 119 refactor: SMBClient.swift（18,159 行）と SMBeeTests.swift（15,751 行）の段階的分割

起票日: 2026-12-03
反証・セルフレビュー: 2026-12-03（3 観点レビュー実施・反映済み）
関連: [done/102-task-architecture-review-2026-10-01.md](102-task-architecture-review-2026-10-01.md), [../docs/architecture.md](../../docs/architecture.md), [../.swiftlint.yml](../../.swiftlint.yml), [../scripts/check-code-coverage.sh](../../scripts/check-code-coverage.sh), [../scripts/check-test-discovery.sh](../../scripts/check-test-discovery.sh), [116-bug-smb311-crypto-negotiation-rejects-cmac-and-ccm.md](116-bug-smb311-crypto-negotiation-rejects-cmac-and-ccm.md), [117-feat-aes256-cipher-negotiation.md](117-feat-aes256-cipher-negotiation.md), [118-feat-security-policy-and-negotiated-state-api.md](118-feat-security-policy-and-negotiated-state-api.md)

## 背景

`Sources/SMBee/` 全体（30,907 行）の約 59% にあたる **18,159 行**が `Sources/SMBee/SMBClient.swift` 1 ファイルに集中している。
同様に `Tests/SMBeeTests/` 全体（53,073 行）のうち **15,751 行（テストメソッド 412 本）**が `Tests/SMBeeTests/SMBeeTests.swift` 1 ファイルに残っている。

過去の全体構成レビュー（[done/102](102-task-architecture-review-2026-10-01.md)）時点では `SMBClient.swift` は 6,448 行であり、
当時は「`SMBSession` の command 処理と wire 処理が密接なため、単純なファイル移動だけの分割は勧めない」と判断された。
しかしその後、unsent request retirement（106）や読み書きパイプライン（M1–M4）が加わって約 2.8 倍に膨張し、現在では
`SMBSession` 内部だけでなく、**互いに独立した公開モデル型・公開ファサード・プロトコル定数・ローカル転送ヘルパー・状態機械型まで同じ 1 ファイルに同居**している。

## 現状のコード構成（2026-12-03 時点の行マップ）

### `Sources/SMBee/SMBClient.swift`（18,159 行）

| 行範囲 | 含まれる主な型・責務 | 行数目安 |
|---|---|---|
| L1–L856 | テストシーム（`SMBDownloadTestSeams`）、ローカルファイル/glob ヘルパー、公開モデル型（`SMBDirectoryEntry`, `SMBFileStat`, `SMBReparsePoint`, `SMBVolumeInfo`, `SMBSecurityInfo`, `SMBWellKnownSID`, `SMBFileMetadataUpdate`, `SMBShareInfo`, `SMBReadRange` 等）、`SMBTransferLimits`, `SMBChunkedTransfer`, `SMBDfsReferralCache`, 進捗/蓄積ヘルパー | ~856 行 |
| L857–L2352 | `public actor SMBClientSession`、`SMBDirectoryEntrySelection`, `SMBDirectoryPageFingerprint` | ~1,496 行 |
| L2353–L2554 | `public actor SMBClientTreeSession`、`SMBReadTransferShortRead` | ~202 行 |
| L2564–L5194 | `public enum SMBClient`（静的接続・ワンショット操作・DFS 解決/追従 API） | ~2,631 行 |
| L5195–L6660 | `Error` 拡張、`SMBSession` 周辺の状態モデル群（`SMBRequestIdentity`, `SMBUnsentRequestRecord`, `SMBCleanupLedgerEntry`, `SMBTransferRequestOwner`, `SMBSessionActiveRequestRecord`, `SMBReaderLifecycle`, `SMBSessionReadTransfer`, `SMBSessionWriteTransfer` 等） | ~1,466 行 |
| L6661–L17908 | `actor SMBSession` 本体（~8,525 行）＋既存の `extension SMBSession`（L15187–L17908, ~2,721 行） | ~11,247 行 |
| L17910–L18086 | `SMBWriteTransferSourceBox` とトップレベル関数 `smbWriteTransfer` | ~177 行 |
| L18088–L18159 | `SMB2Status`, `SMB2Flags`, `SMB2AsyncInterim`, copy-chunk 定数 | ~72 行 |

### `Tests/SMBeeTests/SMBeeTests.swift`（15,751 行 / 412 テストメソッド）

すでに機能別のテストファイル（`POSIXSocketTransportReceiveTests.swift`, `SMBUnsentRequestActivationTests.swift`, `SMBReadPipelineTests.swift`, `SMBWritePipelineTests.swift` 等）への分離が進んでいる一方、`SMBeeTests.swift` には以下が混在したまま残っている:

- テスト用モック / Fake Transport / `LoopbackNWServer` 等の補助型群（L1–L2206、2,206 行）
- `SMBSession` reader / generation / credit / tombstone テスト（L2242–L3855 付近）
- `POSIXSocketTransport` の connect / send / receive / close テスト（L3856–L4834 付近）
- `#if canImport(Network)` 配下の `NWConnectionTransport` loopback テスト（L5630 付近）
- `SMBCrypto` / `AESCCM` / `AESCMAC` / `NTLM` / `SMBNegotiateCodec` / `SMB2ReadCodecs` / `SMBAcl` / `SMBDfs` の単体テスト群（L4835–L15751 の残余）

## 設計方針（[done/102](102-task-architecture-review-2026-10-01.md) の制約を引き継ぐ）

1. **挙動・公開 API・性能を一切変えない（Pure Structural Refactor）**:
   - リファクタリングの各フェーズではロジック変更や最適化を混ぜない。
   - `SMBSession` のホットパス（署名・暗号化・demux・READ/WRITE パイプライン）に余計な actor hop、クロージャ生成、コピー、間接参照を追加しない。
2. **「意味のある境界」から順に切り出す**:
   - `SMBSession` の stored property を単純に `internal` 化して `extension SMBSession` を乱立させるだけの分割は避ける（102 の指摘通り依存を減らさないため）。
   - 先に **別型として完全に独立している公開 API 層・モデル層・定数層**（Phase 1）と **独立した状態機械型**（Phase 2a）を分離し、`SMBSession` 内部の分離（Phase 2b）はその上で stored property に触れない高レベル操作か閉じ込め可能な collaborator だけを対象にする。
3. **可視性昇格の最小化・条件コンパイル・CI スクリプト制約の遵守**:
   - `SMBClient.swift` には `private` / `fileprivate` 宣言が約 585 箇所存在する。ファイル移動により `private` が効かなくなる型・ヘルパーは `internal` へ上げるが、範囲を最小限に留める。
   - `#if DEBUG` や `#if canImport(CryptoExtras) && !canImport(CommonCrypto)` 配下のテストフック／コンテキストを別ファイルへ跨がせる場合は、同じ `#if` ガードを揃えて Linux / Release ビルドの欠落や警告を防ぐ。
   - `.swiftlint.yml` は `file_length` / `type_body_length` を無効化している一方、`bin/ci/lint-analyze`（`swiftlint analyze` の `unused_declaration`）と custom rules（`no_character_based_smb_path_separator` 等）が走る。`private` → `internal` 昇格で `unused_declaration` が新規反応しないか各段階で検証する。
   - **カバレッジフロア（`scripts/check-code-coverage.sh`）への配慮**: `CRITICAL_FILE_FLOORS` が `SMBClient.swift=65` をファイル名固定で監視している。`SMBClient.swift` から unit カバレッジの高い `SMBSession` 側を外し、unit で測りにくい公開ファサード glue（`docs/testing` 上も E2E 担保の層）だけを残すと `SMBClient.swift` 単体のカバレッジが 65% を割って CI が落ちる。そのため **① `SMBClient.swift` に `SMBSession` 側を残して公開ファサード（`SMBClient`）側を別ファイル（`SMBClientAPI.swift` 等）へ移す** か、**② 分割と同時に `CRITICAL_FILE_FLOORS` を分割後ファイル（例: `SMBSession.swift`）へ更新し、ratchet 水準を下げずに維持する** のどちらかを必ず取る。
4. **並行変更とのコンフリクト回避**:
   - [116](116-bug-smb311-crypto-negotiation-rejects-cmac-and-ccm.md)・[117](117-feat-aes256-cipher-negotiation.md)・[118](118-feat-security-policy-and-negotiated-state-api.md) はいずれも `SMBClient.swift`（`connect()` / `SMBClient.connect` / `SMBClientSession`）と `SMBeeTests.swift` を変更する。大規模ファイル移動を並行させると広範囲のコンフリクトになるため、**116〜118（少なくとも 116 と 118）の着地後、または Phase 間の静かなタイミングで直列に実施する**。

## 詳細分割設計

### Phase 1: 公開モデル・定数・ファサード層の分離（低リスク、挙動不変）

`SMBSession` の内部実装を一切触らずに、L1–L5194 および L18088–L18159 を以下の単位へ移動する（`SMBClient.swift` を約 5,270 行削減）。

1. `Sources/SMBee/SMB2Constants.swift`
   - 対象: `SMB2Status`, `SMB2Flags`, `SMB2AsyncInterim`, `SMBTreeConnectConstants`, `SMBTreeConnectResult`, `SMB2CopyChunkLimits` 系（L486–L502, L18088–L18159）。
   - 可視性影響: いずれも既に `internal` 相当（または `private` error enum）。`SMBServerSideCopyFallback` / `SMBCopyChunkLimitError` は利用箇所の `SMBSession` 側へ残すか `internal` 化。
2. `Sources/SMBee/SMBFilesystemModels.swift`
   - 対象: 公開モデル型群（`SMBDirectoryEntry`, `SMBFileStat`, `SMBReparsePoint`, `SMBReparseKind`, `SMBVolumeInfo`, `SMBSecurityInfo`, `SMBAccessControlEntry`, `SMBWellKnownSID`, `SMBFileAttributes`, `SMBReparseTags`, `SMBFileMetadataUpdate`, `SMBShareInfo`, `SMBReadRange`）。
   - 可視性影響: 既に `public` のため影響なし。
3. `Sources/SMBee/SMBLocalTransferHelpers.swift`
   - 対象: `SMBDownloadTestSeams`, `SMBLocalFileSnapshot`, `SMBLocalUploadSource`, `smbFileSizeValue`, `smbReplaceItem`, `makeSMBDownloadTemporaryFile`, `smbGlobMatches` / `recursiveEntryIsIncluded` 等、`SMBTransferLimits`, `SMBChunkedTransfer`, `SMBReadStreamProgress`, `SMBPrefixReadSink`, `SMBTransferProgressEmitter`, `SMBWriteTransferProgressDelivery`, `SMBRecursiveActionReporter`, `SMBDirectoryEntryCollector`, `SMBReadAccumulator`, `SMBDownloadSink`。
   - 可視性影響: 現在 `private` な型・関数は `SMBClientSession` と `SMBClient` の両方から使われるため `internal` 化する（ただし `SMBDownloadTestSeams` 等は既に `internal`）。
4. `Sources/SMBee/SMBClientSession.swift`（および `SMBClientTreeSession.swift`）
   - 対象: `SMBClientCloseEvent`, `public actor SMBClientSession`, `SMBDirectoryEntrySelection`, `SMBDirectoryPageFingerprint`, `public actor SMBClientTreeSession`, `SMBReadTransferShortRead`。
   - 補足: `SMBClientSession` が呼ぶ `SMBSession` のメソッドは既に `internal` のため、`SMBSession` 側の可視性変更は不要。
5. `Sources/SMBee/SMBClientAPI.swift`（または `SMBClient.swift` のスリム化）
   - `public enum SMBClient`（L2564–L5194）と `Error` 拡張（L5195–L5208）を扱う。
   - 注意: 上記 `CRITICAL_FILE_FLOORS` の `SMBClient.swift=65` との兼ね合いで、Phase 1 時点では **`SMBClient` ファサード側を `SMBClientAPI.swift`（+ 必要なら `SMBClient+DFS.swift`）へ分離して `SMBSession` 側を `SMBClient.swift` に残す**方がスクリプト無変更で通りやすい。`SMBSession` を `SMBSession.swift` へ移す場合は `scripts/check-code-coverage.sh` の対象ファイル名更新を同時に行う。

### Phase 2: `SMBSession` 周辺状態機械と内部責務の分離（中リスク）

Phase 1 完了後に別 PR として実施する（残る約 12,880 行を整理）。

1. **Phase 2a — 独立した状態型・actor の分離**:
   - `Sources/SMBee/SMBUnsentRequestRecord.swift`: `SMBRequestIdentity`, `SMBSessionMonotonicTime`, `SMBRequest*State`, `SMBRetirementReceipt*`, `SMBTransferRequestHandle`, `SMBOneShotCreditRefundToken`, `actor SMBUnsentRequestRecord`（L5221–L5808）。既に大半が `internal` で独立性が高く、テスト（`SMBUnsentRequestActivationTests.swift`）とも 1対1 に対応する。
   - `Sources/SMBee/SMBTransferSessionState.swift`: `SMBTransferAdmissionScope`, `SMBTransferAdmissionRefusal`, `SMBTransferRecordReclamation`, `SMBTransferRetiringSlotRelease`, `SMBTransferRetirementReceiptReadiness`, `SMBTransferRequestOwnershipSnapshot`, `SMBTransferRequestOwner`, `SMBSessionReadTransfer`, `SMBSessionWriteTransfer` 等（L5933–L6624 の状態機械系）。現在 `private` な型を `internal` へ上げる。
2. **Phase 2b — `SMBSession` 内部の境界整理**:
   - `SMBSession` には `private` stored property が約 70 個ある（L6661–L6822）ため、Swift のアクセス制御上、別ファイルの `extension SMBSession` は `private` stored property に触れない。
   - **採る方針（深追いしない歯止め）**:
     1. **stored property に触れない高レベル SMB 操作**（`createForMetadata`, `deleteNonRecursive`, `copyFile`, `copyDirectory`, `listShares`, `lookupSIDs`, `dfsReferral`, `reparsePoint`, `setSymbolicLinkReparsePoint` 等、主に `signedWireTransaction` / `create` / `ioctl` / `closeCreatedHandle` 等のメソッドを呼ぶだけの群）は、`SMBSession+Operations.swift` へ切り出す（それら下位メソッドのみ最小限 `internal` 化、stored property は `private` のまま維持）。
     2. **`SMBWriteTransferSourceBox` と `smbWriteTransfer`（L17910–L18086）** は既に独立したドライバー関数であり、`SMBSession+WriteDriver.swift` または `SMBTransferSessionState.swift` へ移せる。
     3. **`SMBSession` の `private` stored property（約 70 個）を大量に `internal` 化してコア wire / transfer driver を細かく切り分ける作業は 119 の対象外とする**（102 の指摘通り、責務を本当に減らす collaborator 設計なしにファイルだけ分けるとカプセル化を壊すため）。Phase 1 + Phase 2a + 上記 1・2 だけで `SMBClient.swift`（`SMBSession`）は ~8,000 行規模まで圧縮できる。

### Phase 3: `Tests/SMBeeTests/SMBeeTests.swift`（15,751 行）の分割

機能別の既存ファイル配置に揃えて、単一巨大ファイルをドメインごとに解体する。

1. `Tests/SMBeeTests/SMBTestSupportHelpers.swift`: `SMBeeTests.swift` L1–L2206 の共通 mock transport / packet builder / `LoopbackNWServer` 群を集約（既存の `SMBTestWireBytes.swift` との重複整理を含む）。**テストファイルではないため末尾は `*Tests.swift` にしない**。
2. `Tests/SMBeeTests/SMBSessionReaderLifecycleTests.swift`: L2242–L3855 付近の reader lifecycle / orphan replay / tombstone / credit waiter テスト群。
3. `Tests/SMBeeTests/POSIXSocketTransportConnectAndSendTests.swift`: L3856–L4834 付近の POSIX transport テスト群（既存の `POSIXSocketTransportReceiveTests.swift` の隣へ揃える）。
4. `NWConnectionTransport` テストの整理: L5630 付近の `#if canImport(Network)` テストは既存の `NWConnectionTransportTests.swift` へ統合するか、独立ファイルにする場合はファイル内クラスごと `#if canImport(Network)` で囲み `scripts/check-test-discovery.sh` の `#if` depth ルールに適合させる。
5. `Tests/SMBeeTests/SMBNegotiateAndCryptoTests.swift` / `SMBNTLMTests.swift` / `SMB2CodecTests.swift`: `SMBNegotiateCodec`, `SMBCrypto`, `AESCCM`, `AESCMAC`, `NTLM`, `SMB2Header`, `SMB2ReadCodecs` 等のテスト群をドメイン単位へ移設。
6. **CI フィルタ・テスト発見・stress 実行との整合**:
   - `scripts/check-test-discovery.sh` が `*Tests.swift` のファイル名と unconditional `XCTestCase` クラスが `swift test --list-tests` に載ることを検証する。新規テストファイルは必ず末尾を `Tests.swift` にする。
   - `.github/workflows/test.yml` の `--skip SMBeeE2ETests` や `--filter 'KeepAlive|Cancel'` に影響しないよう、新クラス名に `SMBeeE2ETests` を含めず、既存テストメソッド名も維持する。
   - 分割前に `.github/workflows/` と `bin/` を `--filter` / `require-xctest-passed` で grep し、クラス名固定依存が無いことを再確認する。

## 検証条件と完了基準

- 各 Phase ごとに PR / commit を分け、1 回の変更範囲をレビュー可能な大きさに保つ。
- 必須チェック:
  - `swift build` / `swift test`（macOS および Linux arm64 コンテナ）が全パスすること。
  - `bin/ci/lint-analyze`（`swiftlint analyze`）で `unused_declaration` / `unused_import` 違反が増えないこと。
  - `bin/ci/verify-agent-push` の Performance ゲート（20-pair 統計比較）で性能退行が起きないこと（特に Phase 2 の `SMBSession` 分離時）。
- 完了時に `docs/architecture.md` と `docs/coverage.md` 内のファイルパス参照（`SMBClient.swift` 等）を実態へ合わせて更新する。

## 進捗

### Phase 1（2026-12-04）

- [x] 1・2: 公開モデル型 → `SMBFilesystemModels.swift`、SMB2 定数（`SMB2Status` / `SMB2Flags` / `SMB2AsyncInterim` / `SMBTreeConnectResult` / `SMBTreeConnectConstants`）→ `SMB2Constants.swift`
  （commit「refactor: SMBClient.swift の公開モデル型と SMB2 定数を別ファイルへ移す (issue 119 Phase 1)」）。
  private の copy-chunk 型（`SMBServerSideCopyFallback` / `SMBCopyChunkLimitError` / `SMB2CopyChunkLimits`）は使う側の `SMBSession` と同じファイルに残し、可視性は上げていない。
- [x] 3〜5（commit「refactor: SMBClientSession / SMBClientTreeSession / SMBClient とローカル転送のヘルパーを別ファイルへ移す (issue 119 Phase 1)」）: ローカル転送ヘルパー → `SMBLocalTransferHelpers.swift`、`SMBClientSession` 一式 → `SMBClientSession.swift`、
  `SMBClientTreeSession` / `SMBReadTransferShortRead` → `SMBClientTreeSession.swift`、`public enum SMBClient` と `extension Error` と `SMBDfsReferralCache` → `SMBClientAPI.swift`。
  - 可視性を上げたもの: ヘルパーのトップレベルの `private`（関数 7・型 10）を internal に、`SMBClient.readAll` / `prefixRead` と `SMBSession.write` を `fileprivate` から internal に。
  - **`SMBClient.streamRead` は `SMBClient.swift` の `extension SMBClient` に残した**。`SMBSession` の private な read transfer の型
    （`SMBReadTransferDriverFinish` / `SMBReadTransferRetirementFinish` 等）と fileprivate な `beginReadTransfer` 系を使うため、
    移すとそれらを全部 internal に上げることになる。Phase 2a でそれらの型を移すときに `SMBClientAPI.swift` へ戻せる。
  - 移動の確認: 移動の前後で、空行を除き行頭の `private ` を外した行の集合が一致（増えたのは各ファイルの import だけ）。
- 行数（Phase 1 後）: `SMBClient.swift` 13,147 / `SMBClientAPI.swift` 2,551 / `SMBClientSession.swift` 1,514 / `SMBLocalTransferHelpers.swift` 483 /
  `SMBFilesystemModels.swift` 296 / `SMBClientTreeSession.swift` 212 / `SMB2Constants.swift` 63。
- 確認: Linux コンテナの unit 922 件（skip 27）失敗 0、swiftlint --strict 違反 0、macOS の `swift build` で SMBee / smbcli に error・warning 0。
  `swiftlint analyze`（unused_declaration / unused_import）はこの host に XCTest が無く手元では走らないので、push 後の CI の `swiftlint-analyze` job で見る。
- `CRITICAL_FILE_FLOORS` の `SMBClient.swift=65` はファイル名を変えずに済む形（`SMBSession` を残す）を取った。分割後の値は CI の code-coverage job で確認する。
- `docs/architecture.md` にはファイルパスの参照が無い。`docs/coverage.md` の `SMBClient.swift` はどれも `SMBSession` が持つプロトコル処理を指しており、Phase 1 の後も正しい（Phase 2 で `SMBSession` を動かすときに見直す）。

### Phase 2a（2026-12-04）

- [x] `SMBUnsentRequestRecord.swift`: `SMBRequestIdentity` から `actor SMBUnsentRequestRecord` まで（589 行）
  （commit「refactor: 未送信リクエストの記録と受領証の型を SMBUnsentRequestRecord.swift へ移す (issue 119 Phase 2a)」）。
  `SMBRetirementReceipt` の fileprivate のメンバー 3 つと、トップレベルの private 2 つを internal に上げた。
- [x] `SMBTransferSessionState.swift`: `SMBTransferAdmissionScope` / `Refusal`、`SMBTransferDeliveryState`〜`SMBSessionActiveRequestRecord`、
  `SMBReadTransferHandle`〜`SMBSessionReadTransfer`（513 行）
  （commit「refactor: transfer の状態機械の型を SMBTransferSessionState.swift へ移す (issue 119 Phase 2a)」）。
  移した型が使う `SMBReceivedFrame` / `SMBRequestTimeoutPolicy` も internal に上げた。
  `SMBReaderLifecycle`・cleanup ledger・pending response の型は `SMBSession` だけが使うので残した。
  - ソースの形を見るテスト 2 本は移した enum の本文も見るので、`SMBClient.swift` の後ろに `SMBTransferSessionState.swift` をつないで読む形に直した
    （`SMBUnsentRequestActivationTests.sessionAndTransferStateSource`）。`&& !supplierOwned` を消す変異で red を確認。
- `SMBClient.swift`: 12,050 行（Phase 1 前 18,252 行。driver のコメントを書き直した後）。

### Phase 2b の判断

- **見送り: transfer の driver（`SMBClient.streamRead` / `smbWriteTransfer` / `SMBWriteTransferSourceBox`）は `SMBClient.swift` に置いたまま。**
  driver は `SMBSession` の fileprivate な step の口 11 個（`beginReadTransfer` / `stepReadTransfer` / `beginWriteTransfer` / `stepWriteTransfer` 等）を呼ぶ。
  fileprivate は「step の順番を守る driver だけが呼ぶ」を compiler に守らせており、口は private な stored property に触るので `SMBSession` と同じファイルから動かせない。
  driver を移すと 11 個を internal に上げることになり、設計方針 3（可視性昇格の最小化）に反する。理由は `SMBClient.swift` の `extension SMBClient`（streamRead）の直前のコメントに書いた。
  再提起の条件: step の口を private な状態に触らない collaborator へ切り出せたとき。
- [x] 2b-1: stored property に触らない高レベル操作 18 個 → `SMBSession+Operations.swift`（528 行）
  （commit「refactor: SMBSession の高レベル操作 18 個を SMBSession+Operations.swift へ移す (issue 119 Phase 2b)」）。
  呼ばれる下位のメソッド 4 つ（`ioctl` / `writeChunk` / `readNamedPipeChunk` / `joinSMBPath`）だけを private から internal に上げた。
  `rename` / `setBasicInfo` / `setSecurityInfo` は `sessionId` / `nextMessageId` に直接触るので残した（移すと stored property を internal に上げることになる）。
  copy-chunk の private な型 3 つは使う側と一緒に移し、private のまま。`SMBClient.swift` は 11,527 行。
- [x] 3a: 共通の fake transport・記録の型 → `Tests/SMBeeTests/SMBeeTestSupport.swift`
  （commit「test: SMBeeTests.swift の共通の fake transport・記録の型を SMBeeTestSupport.swift へ移す (issue 119 Phase 3)」）。
  `RecursiveActionRecorder` は `SMBReparsePointE2ETests` に同名の private 型があるので `SMBeeTests.swift` に private のまま残した。
- [x] 3b: POSIXSocketTransport の connect / send / receive のテスト 28 本 → `POSIXSocketTransportConnectAndSendTests.swift`。
- [x] 3c: 暗号の基本処理 13 本 / NTLM 12 本 / negotiate codec 10 本 → `SMBCryptoPrimitiveTests.swift` / `SMBNTLMTests.swift` / `SMBNegotiateCodecTests.swift`。
  共有の helper は `protocol SMBeeTestHelpers` の extension に置いた（他のテストファイルに同名の private helper があり、free function にすると衝突する）。
  各段とも Linux container で 922 本実行・失敗 0（移す前と同数）。`SMBeeTests.swift` は 11,654 行。
- [x] CI の swiftlint-analyze の指摘 4 件（d87b4f8 で検出: 分割で未使用になった import 3 件、issue 118 の `SMBDialect.wireValue` の参照 0 件）を直した
  （commit「fix(lint): swiftlint-analyze の unused_import / unused_declaration 4 件を直す」）。
  手元は XCTest が無く analyzer を回せないので、新しく作ったファイルの import は push の前に目で確かめた（`SMBSession+Operations.swift` の Foundation を外した）。
- [x] 3d: 残りのテストをドメインごとに 18 クラスへ移した（各 commit の subject は「test: … を … へ移す (issue 119 Phase 3)」）。
  `SMBFileInfoCodecTests` / `SMBClientSessionTests` / `SMBSessionCopyTests` / `SMBDirectoryTransferTests` /
  `SMBRequestCodecTests` / `SMBIoctlCodecTests` / `SMBRPCCodecTests` / `SMBPathAndURLTests` / `SMBeeFacadeTests` /
  `SMBeeOperationTimeoutTests` / `SMBTestTransportTests` / `SMBChangeNotifyTests` / `SMBAsyncResponseTests` /
  `SMBRequestTimeoutTests` / `SMBSessionReaderLifecycleTests` / `SMBCreditWindowTests` / `SMBDirectoryListingTests` /
  `SMBWireTraceRedactionTests`（と 3c までの 4 クラス）。`SMBeeTests.swift` は 1,351 行・44 本。
  - 各 commit で、`SMBeeTests.swift` の新しい中身が古い中身の部分列であること（行を抜いただけ）と、
    抜いた行と新しいファイル・support に足した行が（`private` を外す差を除いて）一致することを機械で確かめた。
    一致しなかったのは意図した 3 か所だけ: `negotiatedServerCredits` を計算プロパティにした、
    `SMBReparsePointE2ETests` の同じ機能の private な `RecursiveActionRecorder` を共通の 1 つに寄せた、
    下の probe のテスト名を直した。
  - `testDefaultEnvironmentTraceUsesRealStderrAndKeepsFullTracePositiveControls` は自分自身を子プロセスとして起こし、
    テスト名を「SMBeeTests/…」と文字列で持っていた（移した直後は Linux で 5 件の assert が落ちた）。
    probe の helper を `SMBWireTraceRedactionTests` の private にして名前を直した。macOS の `xcrun xctest` の経路は手元では未実行。
  - `scripts/check-test-discovery.sh` を container の clean な写しで実行: discovered_tests 937 / classes 70 / missing 0。
  - Foundation を参照しない新しいファイルは `import Foundation` を付けない（`swiftlint-analyze` の unused_import。手元では analyzer を回せない）。
  - `docs/coverage.md` の実装ファイルの列を分割後の場所に直した（READ / WRITE / mkdir・rename・delete / recursive / copychunk）。
- [x] 3e: session setup と暗号・署名の交渉のテスト 13 本 → `SMBSessionSetupSecurityTests.swift`。
  あわせて、`SMBeeTestHelpers` の extension に集めた helper のうち、使うテストファイルが 1 つだけで extension の中から呼ばれないもの 13 個を、
  そのファイルのクラスの private に戻した（commit「test: session setup と暗号・署名の交渉のテスト 13 本を移し、…」）。`SMBeeTestSupport.swift` は 2,817 行。
- [x] 3f: `SMBeeTests.swift` に残った 31 本を分けた（commit「test: SMBeeTests.swift に残ったテストを 4 クラスへ移し、…」）。
  `SMBCancellationCorrelationTests` 6 本 / `SMBSessionReadWriteDemuxTests` 7 本 / `SMBSessionOperationTests` 9 本 / `SMBDownloadTests` 5 本。
  `#if canImport(Network)` の中の NWConnection のテスト 3 本は、設計 4 のとおり既存の `NWConnectionTransportLoopbackTests`（ファイル全体が `#if canImport(Network)` の中）へ寄せた。
  Linux では compile されないので、手元では確かめておらず、CI の macOS で確かめる。
  `SMBeeTests.swift` は version のテスト 1 本（8 行）だけになった。Linux container で 922 本実行・失敗 0（移す前と同数）。
  あわせて 3e と同じ手順で 1 ファイルでしか使わない helper を private に戻し、`SMBeeTestSupport.swift` は 2,802 行。
  CI（`bin/ci/verify-agent-push 97b641d`）で Test / E2E / Performance が通った。手元で回せない `swiftlint-analyze` と、macOS でだけ compile される NWConnection のテストもここで通った。

## 決着（2026-12-04）

着手する作業は残っていないので done にする。行数は 2026-12-04 に `wc -l` で測った。

- `SMBClient.swift`: 18,252 行 → 11,521 行。残りは `SMBSession` 本体と transport の driver で、Phase 2b の判断どおり据え置いた（driver が呼ぶ fileprivate な step の口を internal に上げないため）。
  再提起の条件: step の口を、private な状態に触らない collaborator へ切り出せたとき。
- `SMBeeTests.swift`: 15,751 行 → 8 行（version のテスト 1 本）。テストはドメインごとのクラスへ移した。
- `SMBeeTestSupport.swift`（2,802 行）: 共通の fake transport と、2 つ以上のテストファイルが使う応答の fixture。
  応答の fixture を別ファイルの extension に分けるかは、次に fixture を足すときに判断する（今分けても、探す場所が 1 つ増えるだけで責務は変わらない）。
