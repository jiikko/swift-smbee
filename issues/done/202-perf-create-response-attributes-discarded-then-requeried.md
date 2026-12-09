# 202 (perf): CREATE の応答の大きさ・時刻・属性を捨て、直後に QUERY_INFO で取り直している

起票日: 2026-12-05

## 概要

SMB2 の CREATE の応答 (MS-SMB2 2.2.14) は、開いたファイルの作成・更新などの時刻、割り当ての大きさ、EndofFile、属性を返す。
`SMB2Create.decodeFileId` は応答から FileId の 16 byte だけを取り出し、残りを捨てる。stat・read・copy の経路は、同じ handle に QUERY_INFO をもう 1 往復打って同じ情報を取り直している。

performance 監査 (forge Minimum+。2026-12-05) の発見。調査の 3 体が挙げた中で、往復を減らす幅が最も大きい。**効果は全部見積もりで、実測は無い** (この監査は build・test を回していない)。

## 詳細

該当: `Sources/SMBee/SMB2ReadCodecs.swift` の `SMB2Create.decodeFileId`。
`decodeFileId` を呼ぶのは `SMBSession.create(treeId:request:)` (`SMBClient.swift`) の 1 か所で、全部の CREATE がここを通る。
CREATE の直後に同じ handle へ QUERY_INFO を打つ経路 (反証レビューが実物で確かめた): `SMBClientSession` の stat / read / `withReadStreamCore` (private の `resolvedSize` を通る)・`SMBClientTreeSession.stat`・`SMBClient` の stat / read / `withReadStreamCore`・`SMBSession.copyFile`・`SMBClientSession.upload(resume:)` の最初の QUERY_INFO (`remoteSize`)。
CREATE の応答の値を既に使っている経路は無い。

- `decodeFileId` は header の status を確かめた後、`responseFileIdOffset` から 16 byte を返すだけ (読み直した)
- 応答の欄の位置 (MS-SMB2 2.2.14): 時刻 4 つが 8〜32、AllocationSize が 40、EndofFile が 48、FileAttributes が 56、FileId が 64。`responseFileIdOffset` (header + 64) と合う。reparse tag は無い
- 見積もり: ファイルの stat は CREATE → QUERY_INFO → CLOSE の 3 往復が 2 往復になる。全体の read は 4 往復が 3 往復になる。
  ディレクトリの stat は `createForMetadata` が CREATE を打ち直すので今は 4 往復、reparse point は tag の QUERY_INFO でさらに 1 往復
- 割合が大きいのは session の API (小さいファイルを多数扱う操作: 列挙の後の stat・サムネイル)。one-shot の API は接続・認証・tree connect を毎回含むので、1 往復の割合は小さい
- 性能の関門 (`docs/agent-performance-verification.md`) との関係: `SMBeePerformanceRegressionTests` の `testPrefixReadUsesThreeCommandsAndExistingReadUsesFour`・`testRangedReadStreamSkipsQueryInfoWhenSizeIsKnown` が、今の command の数を契約として固定している。直すとこの契約を書き換えることになる

### 発火条件

大きさを知らない状態で stat・read・copy を呼ぶたび (毎回)。大きさを渡した ranged read は既に QUERY_INFO を打たない (上の 2 つ目のテストが固定している)。

## 対応方針

着手の順 (調査の相互の反証で出た前提を含む):

1. **前提の実測**: CREATE の応答の値が、同じ handle の QUERY_INFO (FILE_NETWORK_OPEN 相当) の値と一致することを、実サーバで確かめる E2E を先に足す (`SMBeeWireCharacterizationTests` か `SMBeeE2ETests`)。
   Samba の 3 profile で通ることを見てから先へ進む。macOS の SMBX と Windows は Tier 3 の手動の確認 (EndofFile を 0 で返すサーバがあるかは未確認)
2. **テストの fake を先に寄せる**: CREATE の応答を 0 埋めで組む所が 6 ファイルに 8 か所ある (`grep -rn 'count: 88)' Tests`): `SMBeeTestSupport.swift` の `smb2CreateResponse`・`SMBeePerformanceRegressionTests.swift` の `smb2CreateResponse` (private)・
   `SMBOperationDeadlineTests.swift`・`SMBChangeNotifyReceiveTimeoutTests.swift`・`SMBClientCloseReconnectTestSupport.swift` (3 か所)・`SMBRequestCodecTests.swift`。
   関門に関わる最初の 2 つは必ず先に寄せる。残りをどこまで寄せるかは着手のときに決める。寄せる先は、大きさ・属性・時刻を引数に取り、省いたときは今と同じ 0 埋めの wire を返す関数。片方だけ直すと、関門の側の fake が 0 埋めのまま残り、QUERY_INFO を打たなくなった変更が「大きさ 0 の読み」で通ってしまう
3. **codec**: 応答を 1 つの構造体に decode する関数を足し、`decodeFileId` はそれを呼ぶ薄い関数として残す ([146](../146-chore-duplication-audit-low-findings-and-rejections.md) の codec の扱いと同じ向き)。
   決めるのは `SMBSession.create` の戻り値の型を変えるかどうか (FileId だけを要る呼び出し元が多い)。
   reparse tag は CREATE の応答に無い。FileAttributes に reparse の bit があるので、tag の QUERY_INFO はその bit が立つときだけ打てばよい
4. **呼び出し側**: 大きさ・時刻の出所を create の結果 1 か所にする。経路ごとに出所が食い違わないようにする。
   書いた後の取り直し (`copyFileServerSide` の後の検証・upload の再開の `verifiedSize`) は QUERY_INFO のまま残す (CREATE の時点の値は古い)。upload の再開の最初の `remoteSize` は CREATE の応答で足りる
5. 関門の command の数の契約を、同じ変更で書き換える

create が FileId と `SMBFileStat` の両方を返す形にするか、3 の形にするかは、調査の中で割れた。3 の形を推す (codec を 2 つに写さない)。

### 採らなかった案

- copy がコピー元の QUERY_INFO を省いて、列挙で得た大きさを使う: 列挙から open までの間にファイルが変わると古い値になる。開いた handle の値 (CREATE の応答) を使う
- CLOSE の `SMB2_CLOSE_FLAG_POSTQUERY_ATTRIB` で、書いた後の大きさを CLOSE の応答から取る: 着想だけで、サーバの対応は未確認。この issue が済んでから検討する

## テスト

- 1 の E2E (CREATE の応答と QUERY_INFO の一致)
- unit: 大きさを持つ CREATE の応答の fake で、stat・read が QUERY_INFO を打たないこと。QUERY_INFO を戻す変異で red を見る
- wire の挙動を変えるので `make test` → `bin/e2e/container-samba.sh` → `make smoke`

## 関連ファイル

- `Sources/SMBee/SMB2ReadCodecs.swift`・`Sources/SMBee/SMBClient.swift`・`Sources/SMBee/SMBClientSession.swift`・`Sources/SMBee/SMBSession+Operations.swift`
- `Tests/SMBeeTests/SMBeePerformanceRegressionTests.swift`・`Tests/SMBeeTests/SMBeeTestSupport.swift`
- [067](../067-perf-partial-read-api-for-thumbnails.md) (CREATE + READ + CLOSE の compound の案は 067 の側。この issue は compound にせず往復を 1 つ減らす)

## 進捗

- [x] CREATE の応答と QUERY_INFO の一致の E2E (2026-12-09): `SMB2Create.decodeOpenedFile` が応答の 8 byte 目から stat を読む (`SMB2QueryInfo.networkOpenStat` を QUERY_INFO の decode と共有)。まだ production の経路では使わない。E2E `testCreateResponseReportsTheSameStatAsQueryInfo` が、テストの入口 `SMBClientSession.createAndQueryInfoStatsForTesting` で同じ handle の 2 つの stat を比べる (stat と同じ `readMetadata` の CREATE。lastAccessTime は比べず出力だけ)
  - 実測 (Samba、smb302-encrypted-required・smb311-signing-required): 70001 byte のファイル・空のファイル・ディレクトリのどれも、大きさ・AllocationSize・属性・時刻 3 つが一致した (lastAccessTime も出力上は同じ値)。macOS SMBX・Windows は測っていない
  - 実測 (smb422-reparse、Samba 4.22 / debian:13-slim): symlink の reparse point も、tag を除いて一致した。CREATE の応答の属性に reparse の bit (0x400) が立つ (属性 1056 = 0x420)。tag は QUERY_INFO の FileAttributeTagInformation でしか取れない。E2E `SMBReparsePointE2ETests.testCreateResponseOfAReparsePointReportsTheSameStatAsQueryInfo`
  - codec の unit `testCreateResponseDecodesTheStatFieldsBeforeTheFileId`: 読む位置を 8 byte ずらす変異で赤
- [x] fake の CREATE の応答を 1 つに寄せる (2026-12-09): `SMBeeTestSupport.swift` の自由関数 `makeSMB2CreateResponse(fileId:messageId:treeId:sessionId:credits:createAction:size:attributes:)` が EndofFile (応答の 112 byte 目) と属性 (120 byte 目) を書く。protocol の `smb2CreateResponse` と、関門の `SMBeePerformanceRegressionTests` (private の写しを消した)・`SMBOperationDeadlineTests` の `deadlineCreateResponse` はこれを呼ぶ。
  `SMBClientCloseReconnectTestSupport.swift` の 3 か所 (`createResponse(for:fileSize:)`・`respondToCreate(_:credits:fileSize:)`) は大きさを書くようにしたが、header の credits・FileId の作り方が違うので関数は寄せていない。`SMBChangeNotifyReceiveTimeoutTests`・`SMBRequestCodecTests` は大きさを読まない経路なので 0 埋めのまま
  - fixture の書き換え: CREATE の直後の `smb2QueryInfoResponse(size:)` を CREATE の `size:` に畳み、後ろの messageId を 1 つずつ詰めた (48 か所・8 ファイル)。command の列・`requests[i]` の添字・件数の assert も同じだけ詰めた
- [x] codec と呼び出し側 (2026-12-09): `SMBOpenedHandle` (FileId と CREATE の応答の stat) を `SMBSession.openHandle(treeId:request:)`・`openForMetadata(treeId:path:)` が返す。stat (`stat(treeId:path:)`。one-shot・tree・client session の 3 つの入口が呼ぶ)・read・`withReadStream`・copy のコピー元・upload の再開の `remoteSize` が、CREATE の応答の大きさを使い QUERY_INFO を打たない。
  reparse point (属性の 0x400) だけ `completedStat` が FileAttributeTagInformation を 1 回打って tag を足す。書いた後の取り直し (copy の後の検証・upload の再開の `verifiedSize`) は QUERY_INFO のまま
  - 消したテスト: `SMBClientSessionTests.testClientSessionUploadResumeClosesTheHandleWhenQueryInfoFails`。upload の再開は CREATE の後に QUERY_INFO を打たなくなり、「QUERY_INFO が失敗したら handle を閉じる」経路が無くなった (失敗の後の CLOSE は `verifiedSize` の側の既存の経路が持つ)
  - unit `SMBSessionOperationTests.testStatOfAFileSendsOnlyCreateAndClose`・`testStatOfAReparsePointQueriesOnlyItsTag`。変異: stat が QUERY_INFO で大きさを取り直す → 2 本とも赤。tag の QUERY_INFO を打たない → reparse の 1 本が赤
- [x] 関門の契約の書き換え (2026-12-09): `testPrefixReadUsesThreeCommandsAndExistingReadUsesFour` → `testPrefixReadAndExistingReadEachUseThreeCommands` (read の QUERY_INFO 1 → 0)、`testRangedReadStreamSkipsQueryInfoWhenSizeIsKnown` → `testRangedReadStreamUsesThreeCommandsWithOrWithoutKnownSize` (大きさを渡さない ranged read も QUERY_INFO 0)、`testReadStreamingUsesExpectedReadCommandChunkAndByteCounts` は CREATE の応答に大きさを入れた。
  変異: read が QUERY_INFO で大きさを取り直す → 関門の 4 本が赤
  - 検査: Linux の unit 全 1203 本 (`--parallel`、E2E を除く) 緑。`make lint` 緑。macOS の `swift build` 緑 (この Mac の CommandLineTools には XCTest が無く、テストの build は Linux だけ)
- [x] 反証レビュー (opus 1 体、2026-12-09。生存 1 + P3 4 / 却下 0):
  - P1 (直した): `SMBeeResourcePerformanceTests.measureRead` (release でだけ走る。debug の全体の run は飛ばしていた) の fixture が CREATE の後に QUERY_INFO を残し、CREATE に大きさが無かった。今の実装では大きさ 0 で READ を打たず、CI の Performance の job が赤になるはずだった。CREATE に大きさを入れ、QUERY_INFO を消して id を詰めた。Linux の release で `SMBee(PerformanceRegression|ResourcePerformance)Tests` 12 本が緑 (直す前の赤は再実行していない)
  - P3 (直した): 呼ばれなくなった `SMBContinuationWatchTransport.completeQueryInfo(fileSize:)` と、関門の file の private な `smb2QueryInfoResponse` を消した。テストの文言 2 か所を CREATE の応答に直した
  - P3 (記録): `SMBStaticReadRetryScriptTransport` の QUERY_INFO の枝は read では通らなくなったが、届いた QUERY_INFO に答える fake として残す
  - P3 (記録): `testTreeDisconnectSoftExpiryKeepsOtherTreeOperationsAliveThroughDrain` が別の tree の drain の間に持つ要求は、開いた handle の QUERY_INFO から CREATE に変わった。開いた FileId に結びつく要求が drain を越えることを他のテストが見ているかは未確認
  - P3 (記録): 比べたのは Samba だけで、`readMetadata` の CREATE (FILE_OPEN_REPARSE_POINT) だけ。read・copy・再開の `.read` / `.uploadResume` の CREATE の値を QUERY_INFO と比べる E2E は無い。macOS SMBX・Windows・NAS で EndOfFile が古い・0 なら read は error でなく短い結果で終わる。前の QUERY_INFO も同じ handle の 1 往復後の値で、新しさは変わらない。サーバの癖の危険として Tier 3 の確認に残す
- [x] E2E (2026-12-09、d298b52): smb302-encrypted-required 27 本 (skip 3)・smb311-signing-required 27 本 (skip 11)・smb422-reparse の `SMBReparsePointE2ETests` 2 本が緑。skip の数は変更の前の run と同じ
- [x] 前後の実測 (2026-12-10): 往復の数は unit が固定した (ファイルの stat 3 → 2・read 4 → 3)。時間は
  Performance の run https://github.com/jiikko/swift-smbee/actions/runs/48333328551 (56df199 と前の master f251df2。202 の d298b52 はこの間に入る)。
  同じ runner で 20 ペアを交互に測った結果、gate は PASS:
  - read_stream の throughput: +1.81% (95% CI -0.21% 〜 +3.97%、Holm p=0.67)。user CPU -1.54% (-3.70% 〜 +0.62%、p=0.97)
  - write_stream の throughput: -0.21% (-1.74% 〜 +1.39%、p=1.00)
  - 最大 RSS: どちらも +0.68% (+0.07% 〜 +1.87%、p=0.0018)。中央値は 131898 KiB と 131734 KiB で、差は 164 KiB
  - 改善とも悪化とも言えない。この計測は大きいファイル 1 本の stream (`InMemoryTransport`) で、開く 1 回あたり往復が 1 つ減る効果は全体の時間に比べて小さく、ネットワークの遅延も含まない。
    開く回数の多い操作 (小さいファイルの多い copy・stat の連続) で実ネットワークの時間を比べる計測は無く、未実測。
    trigger: 小さいファイルを多く扱う計測を Performance に足すとき
  - 同じ run の Samba の計測 (1 MiB、100 回、ペアでない参考値): read の p50 10.728 ms・93.5 MiB/s、write の p50 11.639 ms・85.6 MiB/s
