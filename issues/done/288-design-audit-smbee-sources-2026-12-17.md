# 288 (design): Sources/SMBee 全タイプ監査と対応の記録（2026-12-17）

起票日: 2026-12-17

## 概要

all-audit-on-diy で `Sources/SMBee` に audit skill の全タイプをかけ、見つけたものをこのセッションで直す・起票する・却下する記録。

- 起点: c68a19e
- 母集合: `git ls-files Sources/SMBee` のファイル (Swift 58 本・34,324 行、DocC 6 本。起票時は Swift を 57 本と数え違えていた。行数は数え直していない)。関連として `Tests/` (126 ファイル)・`docs/` (13 ファイル)・root の CLAUDE.md を読む
- 前回の監査: 260 (2026-12-14、repo 全体)。各タイプの却下理由は done の 131〜247 の chore issue

## タイプごとの結果

(タイプを終えるごとに追記する)

### 進め方

- 検出: タイプのまとまりごとに opus の read-only サブエージェントへ母集合を読ませ、file:line と発火条件つきの候補を出させる (1 体ずつ直列)。読み残した範囲は別の体で読み直す
- 採否: main が実コードで確かめて決める。直すのも main。反証レビューは opus (このマシンでは codex を使わない)
- dependency・ci・lint-from-done は main が直接回した

### dependency (2026-12-17、main が直接)

- 見た範囲: `Package.swift`・`Package.resolved` と `Sources/SMBee` の import (rg で数えた: Foundation 32・Crypto 4・Dispatch 3・CommonCrypto 2・CryptoExtras 2・Darwin 2・Glibc 2・Network 1。DocC の `import SMBee` 1)。未使用・重複の依存は 0 件
- 発見 0 件
- 233 の記録 2 (下限で build できるかは未実測) の swift-crypto の分を実測した: `exact: "4.0.0"` に書き換えたコピーで `swift build --target SMBee` が macOS (CommandLineTools) と Linux の container の両方で rc=0 (2026-12-17)。swift-argument-parser (`from: "1.8.1"`) は smbcli だけの依存なので対象外。SwiftLintPlugins の下限は見ていない
- 却下: 下限 4.0.0 が advisory の範囲のバージョン (GHSA-8q93・c24m・rch3・jwv7・9m44) を許す点。どれも SMBee が使わない API (RSA の公開鍵の parse・Scrypt・X25519・VOPRF・X-Wing) の不具合で、固定している 5.2.0 はどれの範囲にも入らない (2026-12-17 に `gh api repos/apple/swift-crypto/security-advisories` で確かめた)。SMBee がこれらの API を使い始めたら下限を上げる
- 更新の経路が無いことは open の 231 のまま

### ci (2026-12-17、main が直接)

- 見た範囲: `.github/workflows/` の 10 本の起動条件と、Sources/SMBee の変更で起動する Test・E2E・Performance。C1 (b) として直近の成功した Test の run (50062419903) と E2E の run (50069613970) のログから skip されたテスト 39 本を集め、どの run でも passed にならなかった 12 本を 1 本ずつ他の経路と突き合わせた
- 発見 1 件 (直した):
  - `SMBPathSeparatorE2ETests` (issue 103 の、結合文字で隠した `..` の実サーバでの扱い) が CI のどこでも走らない → commit `ci: 結合文字の前の区切りを実サーバで測る E2E を CI の smb311-signing-required で回す (issue 288)`。done/200 の記録 3 が「183 の範囲」と回し、183 が OperationDeadline だけで閉じたので落ちていた
- 却下 (他の経路で走る・手で回すと決めてある): `SMBeeResourcePerformanceTests` 4 本 (`bin/ci/resource-performance-container`)、`SMBeeNetworkPerformanceE2ETests` (performance.yml)、`SMBeeSmallReadPerformanceE2ETests` (network-performance-study.yml)、`SMBeeWireStressE2ETests` 2 本 (wire-stress-e2e.yml)、`testReadStreamCountsFileLargerThan4GiB` (`SMBEE_E2E_LARGE`。docs/coverage.md の READ の行に手動と書いてある)、`testSharedSessionRangedReadsHaveMultipleWireResponsesInFlight` (`SMBEE_E2E_WIRE_MULTIFLIGHT`。080 で手元だけと決めた)、`AESCCMBenchmarkTests` (手で回すベンチ。183 が数えないと決めた)
- C2〜C4 は 237・260 の後に構成の変更が 278・287 (並行して作業中) にあるので見ていない

### lint-from-done (2026-12-17、main が直接)

- 見た範囲: 241 (2026-12-05) の後に done になった不具合のうち Sources/SMBee を直したもの 10 本 (242・243・249・250・253・261・262・263・265・267) の原因の節と、`.swiftlint.yml` の custom rule 18 本
- 発見 0 件
- 却下: 262・265・267 (利用側の callback の error を型だけで接続断と分類する) は 3 回続いたが、271 で `SMBDelivery` に寄せて呼び出し側が持ち主を名指しする型になった。lint より強い型で止まっている。ほかの 7 本は 1 か所の判定の誤り (242・249・250・261)・プラットフォームの差 (243)・長さの上限 (263)・後始末の warn (253。`empty_catch_all` が既にある) で、字句で拾える形を持たない

### 設計系 (design / responsibility / duplication / polymorphism / leaky-abstraction / encapsulation / entry-parity)

検出は opus の 3 本。1 本目は入口の層と SMBSession+Operations などの 27 本を読み、2 本目は `SMBClient.swift` の 11,529 行を全部読んだ。
3 本目は残りの crypto・codec・transport・credit・`SMBLocalTransferHelpers.swift` などの 34 本を本文まで読んだ (ファイルごとの「発見 / 候補なし」の表は 295 の起票の元にした作業ノートにある。
数え方は 1 本目と重なるファイルを含む。監査した木 (837a375) の 58 本は、どれも少なくとも 1 本が本文まで読んだ。その後に #24 が分けた
`SMBLocalDownloadInstallation.swift` の中身は、分ける前の `SMBLocalTransferHelpers.swift` として読んだ)。ui-components は対象外 (SwiftUI・AppKit・UIKit を import するファイルが 0 本)。

直した (4 commit):

- 「refactor: 入口と SMBSession に写した規則を 1 か所に寄せる (issue 288)」
  - パスの連結の 2 実装 (SMBClientAPI の `joinSMBPath` と `SMBSession.joinSMBPath`、字面が同じ) を `SMBPathSeparator.joiningSMBChild(_:to:)` 1 つに。131 が「125 の中で扱う」とした写しで、125 は触れずに done になっていた
  - delete の振り分け (recursive / dryRun / 非再帰) が one-shot と session の入口に写されていた (entry-parity)。`SMBSession.delete` に寄せた
  - copyDirectory の入口 2 か所の `validateDirectoryCopyTarget` が本体の検査と重複。入口を外した
  - 所有フラグ 4 つの OR (3 か所) と、send の状態から tree の仕事を持ち続けるかの switch (2 か所) を record の `ownsSendWork` / `holdsTreeWork` に
  - CLOSE の cleanup ledger を始める 4 段 (2 か所) を `beginCleanupAttempt` に
  - `SMBURLParser` の scheme / host / port と userinfo の写しを private helper に。`SMBProbe.swift` から別のファイルへ移す案は採らない (移すだけでは写しも結合も減らない)
- 「fix: treeUnavailable の operation を拒んだ位置によらず同じ名前にする (issue 288)」: 同じ CREATE が拒まれた位置で "CREATE" にも "CREATE response" にもなり、テストが両方を固定していた。転送も "READ" / "READ transfer" / "READ transfer response" に分かれていた。`docs/api-stability.md` に行を足した

- 「refactor: 監査で見つけた小さな写しと古いコメントを直す (issue 288)」(3 本目の発見): テスト用の sleeper を選ぶ式の写し (`SMBOperationDeadline`)・同じ本文の
  `isBlocked` と `isReferenced`・自動で作られる実装と同じ手書きの `==` / `hash` 3 つ・`SMBLocalTransferHelpers.swift` の冒頭の古い群の一覧
- 「ci: E2E の job e2e-api の段を bin/e2e/client-steps.sh に寄せる (issue 288)」: CI の e2e-api の段がローカルの `client-steps.sh` の段の並びを写していた
  (下の ci の節の修正で、片方にだけ足した)。matrix の `required_test` も `test/e2e/required-tests/` へ移した。opus の反証は P1・P2 なし、P3 の 3 件を同じ commit で直した

反証レビュー (opus、1 本): 寄せの 6 項目は壊せなかった。転送の名前の食い違い (enqueue の検査が転送でも label から名前を作る) を見つけ、fix の commit で直した。

起票した:

- 293: `SMBSession` の送信と cleanup の経路に残る写し 8 種 (FileId の拒否の規則・cleanup のタイマーの選び方・caller state の分類・wire drain の終端のブロック・ledger と lifecycle の組の遷移・request identity を作る手順・関数の中の局所の写し・cleanup の hard grace の固定)。121 の候補 3 と同じ trigger で寄せる
- 294: one-shot の `listShares` / `lookupSIDs` が `withSession` を通らず、接続の喪失が `SMBTransportError` のまま出る (entry-parity)。直すと公開の error の型が変わるので、選択肢を書いた
- 121 に書き足した: タイマーの状態の持ち主が 2〜3 ある・read と write の transfer engine の 19 組の写しと 3 つの差
- 295: 3 本目の発見のうち、`SMBSession` の外の写し 7 件 (credit の予約の前段・lifecycle の数え方・回収の述語・NTLM の配置・NEGOTIATE の snapshot・IOCTL の encoder・
  POSIX の差し替え口の errno) と、意味を決める 2 件 (2 つの transport の ETIMEDOUT の写像・DFS の path の解析と error の文)
- 293・294・295 の本文は opus の反証レビューを通した (293・294 は 1 本、295 は 1 本。P1・P2 を本文で直した)

却下した (理由):

- `disconnect(treeId:)` → `treeDisconnect` が ledger と intent を通らない (entry-parity の候補): logoff と transport の close が続くセッション終了の経路で、ledger の状態ごと捨てられる。tree の退役の入口 (`closeReporting`) と並ぶ入口ではない
- 約 15 の操作の encode → `signedWireTransaction` → decode → `throwIfFailure` の繰り返し: decoder と応答の型が操作ごとに違い、寄せても薄い委譲が増えるだけ
- readTransfers / writeTransfers の分岐を polymorphism にする: 集合は read と write の 2 つで閉じている (実装の写しは 121 に書いた)
- `orphanResponseCountForTesting` が 0 を返す: テスト用の口で設計系の対象外
- `AESCCMCryptoExtras` が CCM の組み立てと CMAC の subkey の倍化を写している: Linux の CCM の性能のための backend (075) で、互いに依存させない方を採る。理由と、直すときの条件は 295 の「採らないもの」
- 3 本目の 34 本のうち 21 本は候補なし。既に決めた記録のあるもの (136・138・146・147・151・155・189・191 ほか) は再提出していない
- queuedRequestOwned を見ない 3 フラグの判定 2 か所 (wire drain の完了の判定) を `ownsSendWork` に寄せる: fullySent の後の判定で、queued の所有は既に外れている別の規則

未確認:

- `SMBClientSession.upload(data:)` が error の経路で `progress.finish()` を呼ばない (174 の範囲。resource-leaks で見る)
- `SMBClientTreeSession.list` が `.callerUnclassified` を渡す
- 293 の B (intent の `timeoutTask == nil` の状態) に production から届くか
- `SMBSessionSecurityContext` の `signingRequired` / `signingAlgorithm` / `encryptionAlgorithm` が internal の var で、`installSessionKeys` が algorithm を NEGOTIATE の後に読む順序を呼び出し元が守っているだけ (本番で書くのは connect の 1 か所)
- `NWConnectionTransport.receive` が data なし・未完了・error なしで `[]` (EOF の意味) を返す組に、`minimumIncompleteLength: 1` の下で届くか (測っていない)
- 使わない引数 2 つ (`POSIXSocketTransport.socketError` の `descriptor`・`POSIXSendOperation.complete(with:)` の `error`): dead-code の型で見る → G2 で直した


### security / broken-code / dead-code (2026-12-18、opus の検出 3 本: SMBClient.swift・残りの 58 本・その読み残し 4 本)

見た範囲: 監査した木 (ddbe94b) の Swift 59 本を全部 (3 本目は 2 本目が時間切れで読み残した SMBClientAPI.swift・SMBClientSession.swift・SMBTransferWindow.swift・SMBee.swift の区間)。
発見 7 件 (直した 6・未確認へ回した 1・起票 0・却下 0)。設計系の回で dead-code に回した使わない引数 2 つも直した。攻めたが見つからなかった範囲: codec の上限の検査 (READ の過大応答・DFS referral・DCE/RPC・transform header)、
credit の飽和、path の正規化と share 名の検査、一時ファイルの作り方、署名と暗号の nonce、秘密のログへの出力。

直した (commit「fix: 監査の G2 で見つけた到達しない文・古い doc・テスト専用の名前を直す (issue 288)」):

- `SMBErrorMapper.throwIfFailure` の後の到達しない文 3 か所 (READ の転送の 2 か所の「成功なら空のデータ」と WRITE の "was not successful")。失敗の error を返す `SMBErrorMapper.failure` に寄せた
- `finishReadTransferRetirement` の `_ = callbackError`
- `resumeSatisfiedTestingCountWaiters` を呼ぶだけの private の関数 5 つ (`resumePendingCountWaiters` ほか)
- `SMBee.setSecurityInfo` の doc の「read-modify-write: owner/group are preserved」(c087726 で読みを消した後も残っていた)
- テストだけが読む `SMBDfsReferralCache.count` → `countForTesting`
- 設計系の回から回した使わない引数 2 つ: `POSIXSocketTransport.socketError` の `descriptor`、`POSIXSendOperation.complete(with:)` の `error` (`completeWithFailure()` にした。commit「refactor: POSIXSocketTransport の使わない引数 2 つを消す (issue 288)」)

samba-compat の段も `bin/e2e/client-steps.sh` に寄せた (commit「ci: samba-compat の段も bin/e2e/client-steps.sh に寄せる (issue 288)」。ユーザーの依頼。ci の型の続き)。
反証 (opus) を 2 周。直さずに残したもの: 古い Samba で新しく走る suite (Unicode・profile ごとの追加) を必須にしていない (前は走らせていなかったので、弱くはなっていない)、
flow style (`- { ... }`) の matrix の行は自己テストの数え方から外れる (block style のうちは数え方の食い違いで落ちる)。

未確認 (直さなかった):

- **G2C-02: one-shot の `operationTimeout` が READ の転送の途中で切れたとき、`withSession` が `SMBTransportError.timedOut` を `isSMBConnectionLoss` と読み、`oneShotConnectionLost` を警告して 2 回目の接続を試みる**。
  `withTree` は「operation の deadline が過ぎて task が取り消された」を先に分けているが、`withSession`・`withReadStream` / prefix のストリーム・probe の喪失の判定には無い。
  再現を 2 回試して、どちらも deadline の経路まで届かなかった: (1) `SMBDeadlineTransport` に応答の無い READ を渡すと、fake が send を `invalidValue("unexpected SMB request")` で拒み、
  本物の喪失 (`connectionLost(operation: "READ")`) になった。(2) READ を受けて応答しない形にすると、deadline の後の転送が戻らず、テストの hang guard (3 秒) に当たった。
  committed の READ の drain が one-shot の session の実時間の sleep を待っているかを観測してから直す (`isSMBConnectionLoss` に deadline の判定を入れる案は、効果を確かめられないので revert した)
- `SMB2CreditWindow.resumeReadyWaiters` が `removeFirst` の後の `reserveForWaiter` の nil で、取り出した waiter を resume せずに捨てる形 (drain の間は `servicingWaiters` が fast path を塞ぐので届かないと読んだ。nil を作る unit test が無い)
- `sendFramedPacket` の catch が、sender loop の commit 済みの charge を CancellationError のときに返金する (102 が取り消しを除外している。transport が sender loop の取り消し無しに CancellationError を投げる経路を示せていない)
- interim の STATUS_PENDING を保護なしで受けて AsyncId を結び付ける (MITM が要り、できるのは DoS だけ。MS-SMB2 の条番号を確かめていない)
- `SMBClientSession.withTree` の await の間に close の setup の deadline (5 秒) が切れると、child が `childTrees` に入った後で connectionLost になり、`closeForParentClose` を通らない (止める差し込み口が無い)
- `SMBTransferWindow.stop` の後に準備中の slot が `.reservationPending` で wire の仕事に変わると `drainDeadlineHasWireWork` が古いまま (production から届くかを追い切れていない)
- SET_INFO の security descriptor の control に `SE_DACL_PROTECTED` / `AUTO_INHERITED` を書かない (593fe06 から同じ。サーバの解釈は未確認)
- 大小を区別しないローカルの FS での再帰 download (`Foo` と `foo`) は、設置の衝突の失敗になると読んだ (未実測)
- `parkCleanupPendingForTesting` が FileId の 16 byte を確かめない (テストからしか呼ばれない)

却下 (検出役の判断を確かめた): `treeConnect` の UNC の組み立て (`SMB2TreeConnect.treeConnectPath` が部分の数と `SMBShareName` を検査する)、
`SMBFileIdLedgerKey.init(bytes:)` の precondition (production の呼び出し元は全部 16 byte を先に検査する)、`cancelPostAuthRequest` の precondition (transaction の取り消しからしか呼ばれない)、
悪意のあるサーバの credit の grant による overflow (`SMB2CreditWindow.applyGrant` が `UInt32.max` で飽和する)、要求より大きい READ の応答 (どの decode も要求長と比べる)。
既に記録のあるもの (102・117・131・144・146・149・150・151・160・164・169・181・195・201・263・280〜282・293・295 ほか) は再提出していない。

### error-handling / false-green (2026-12-18、opus の検出 4 本: SMBClient.swift・大きいファイル 10 本・読み残しを 25 本と 24 本 + DocC の 2 つに分けた 2 本)

見た範囲: 監査した木 (8027cd3) の Swift 59 本と DocC 6 本を全部 (2 本目は 61 本を担当して時間切れになり、本文まで読んだ 10 本以外を 3・4 本目に回した)。
発見 3 件 (直した 1・起票 1・既存の issue に足した 1・却下 0)。false-green (F1〜F5) は 0 件: このライブラリの合否の経路 (署名・暗号の検証、`validateResponse*`、
`verifyTransformResponseSessionId`、`SMBTransferVerification`、probe、`SMBCLIOutput` の終了コード) は判定できないときも投げるか 0 以外を返す。
攻めたが見つからなかった範囲: codec の decode の throw の漏れ、POSIX / NW の transport の catch、upload の後始末の失敗の記録 (`noteUploadCleanup`)、download の設置の restore・permissions の警告、
recursive の continueOnError の分類、warning の reason と DocC の一覧の対応。

- **直した** G3D-01: DFS の referral に読める target が無いとき、decoder が飛ばした version (3 / 4 以外) と name list を理由に入れる
  (commit「fix: DFS の referral に読める target が無いとき、読まない version と name list を理由に入れる (issue 288)」)
- **起票** G3B-01: atomic でないストリームの upload が、供給された byte 数と totalBytes の食い違いを知らせない → 296
- **293 に足した** G3A-01: 隔離中の tree への request の失敗を、取り消し・切断も含めて `treeUnavailable` に置き換える → 293 の I

未確認 (直さなかった):

- `SMB2_FLAGS_SERVER_TO_REDIR` を応答で確かめる所が無い。3.0.x の CMAC の署名は両方向で同じ鍵なので、暗号化の無い署名だけの session で、MITM が client 自身の request
  (StructureSize が request と response で同じ 4 の ECHO・LOGOFF・TREE_DISCONNECT) を送り返すと、署名の検証を通って成功の応答として受け取られうる。3.1.1 の GMAC は nonce に送り手の bit を入れ、
  暗号化は方向ごとに鍵が違うので当たらない。demux の経路を全部は辿っておらず、MS-SMB2 の該当の MUST も確かめていない (security の型。次の監査で見る)
- `NWConnectionTransport.send` が frame を送り終えた後の `Task.checkCancellation()` で `CancellationError` を投げ、session は取り消しとして credit を返金する (POSIX は成功か poison の 2 通り)。
  送信中の request の task を session が生きたまま取り消す呼び出し元が見つからない (G2 の未確認「sendFramedPacket の返金」の前提側)
- `withTree` の body が失敗したとき、TREE_DISCONNECT の `.notAttempted` / `.startedOnly` を `warnTreeCleanupFailure` が警告しない (`prepareTreeCleanupIntent` が nil を返す原因のうち `makeRequestIdentity` の nil だけ、別の所で報告されるかを確かめられない。UInt64 の要求番号を使い切ったときだけ)
- `SMBOperationDeadline.runRecursiveItem` で、項目の中の request の timeout と項目の timer が同時に起きると、`timedOut` が `SMBRecursiveItemTimedOut` に読み替わり、次の項目が閉じた session で connectionClosed になる (窓を作る手順が無い)
- credit の予約の token の不一致・二重登録を `CancellationError` で返し (`isExpectedDuringCleanup` なので警告も出ない)、`registerFacade` が cycle になる parent を何も言わずに無視する。production から届く経路を示せない
- NEGOTIATE の応答の PREAUTH context の HashAlgorithmCount が 2 以上でも先頭を採る (ENCRYPTION / SIGNING は count != 1 を拒否する。仕様が count 1 を MUST にしているかは確かめていない)
- `SRVSVC.decodeNetrShareEnumResponse` が entriesRead と conformant count の食い違いを少ない方で読む (形の壊れた応答だけ)
- `SMBClient.existingLocalFileSize` の `try?` が ENOENT 以外 (EACCES) も nil にし、resume の skip の判定が「サイズ違い」になる (後の download が同じ error を投げると読んだが辿り切っていない)
- `SMBTransferVerification.remoteSHA256Hex` が読んだ byte 数をサイズと照合しない (短い読み取りは `withReadStream` 側で投げると読んだが、担当の範囲で確かめていない)
- `finishWriteTransferAfterDrain` の `terminallyClosed && wireFailure == nil && selectedError == nil` の `.finished(nil)` には届かないと読んだ (stop の理由の優先順位は確かめていない)

既に記録のあるもの (009・065・117・125・146・148・150・151・165・181・188・195・201・204・225・256・281・288 の G2・293・294・295 ほか) は再提出していない。

### resource-leaks / concurrency (2026-12-18、opus の検出 4 本: SMBClient.swift・大きいファイル 9 本・残りの 25 本・残りの 24 本 + DocC 6 つ)

見た範囲: 監査した木 (fb2866b) の Swift 59 本と DocC 6 つを全部。
発見 2 件 (直した 0・起票 2・却下 0)。どちらも直し方に判断が要るので、その場では直さず起票した。

- **起票** G4A-01 / G4B-01 / G4C-01 (3 体が同じものを見つけた): TREE_CONNECT が成功した後に暗号化の鍵が無いことで断ると、サーバの tree を切らずに残す。
  長く使う session の `withTree` だけで残る → 297 (done。withTree が断った tree を本番の退役の経路で切ってから投げる)。`withTree` のほかの 2 つの guard は、反証レビューで外した (transport が閉じている / 本番で届かない)
- **起票** G4D-01: tree の lease の中から detached の Task で `tree.close()` を待つと、soft の期限まで止まり、TREE_DISCONNECT を送らずに失敗する。
  DocC の「callback の中の close は待たない」と食い違う → 298 (done。方針 (a): DocC に書き、再現テストで固めた。session の close も同じ)。検出は「期限が無いので永久に止まる」と書いていたが、反証レビューで soft の期限の `expireClose` が解くことを確かめて直した

攻めたが見つからなかった範囲:

- transfer の credit の予約と返金。どの throw の経路も返金を通る。
- read / write の drain timer。張り替えのたびに cancel し、identity で照合している。
- `prepareTreeCleanupIntent` の waiter、`scheduleCancel` の登録の順。どちらも同じ executor の上で起きる。
- POSIX の lease の数え方と `POSIXSendOperation` の install / cancel / activate の競合。
- NW の send gate と resumer の二重 resume。
- temporary file の removal の遷移。
- `SMB2CreditWindow` の waiter の resume の全経路と、cancel と grant の token の調停。
- `withOpenedHandle` の全経路の close。copyDirectory / deleteRecursively の handle の close。
- reconnect の waiter と candidate の後片付け。
- `SMBOperationDeadline` の task group の子の待ち方。
- `AESCCM` の `CCCryptorRelease`。

未確認 (直さなかった):

- `stopKeepAlive()` の後、または `startKeepAlive` を 2 回目に呼んだ後に `close()` すると、取り消した古い keepalive の Task を待たない。
  その Task の ECHO が応答待ちのまま TREE_DISCONNECT / LOGOFF が送られると、`keepaliveFailed` の警告が余分に 1 件出るかもしれない。順序を作る手順が無い。289 の範囲と見る。
- `smbDownloadThroughTemporaryFile` (SMBLocalTransferHelpers.swift) で `handle.close()` が throw すると、catch の `smbCloseIgnoringFailure` がもう一度 close する。
  FileHandle が、失敗した close の後に fd を無効にするか (別の thread が再利用した番号を閉じないか) は確かめていない。
- `SMBLocalFileIO` が、共有の concurrent queue で blocking のローカル I/O をする。応答しないネットワークのマウント先へ多数の download を並べると、GCD の thread を占めうる。
  174 の記録 1 (socket) と同じ仕組みで、測っていない。
- `cancelPostAuthRequest` が、record があって messageId も queue の entry も無いときに、`cancelledBeforeEnqueue` へ insert して caller を `.cancelled` にする。
  sender loop が precommit で断ってから record を回収するまでの間に、await を挟む経路があるかは確かめていない。
  → ある (2026-12-23、121 の「候補 3 の設計」)。`runSenderLoop` の catch が `refundCredit` を待つ間に取り消しが入る。`enqueuePostAuthRequest` の catch が集合から外すので、害は無い。この集合は、121 の S1b で消した (2026-12-24)。
- `streamRead` の driver が不変条件の違反 ("READ payload reached retirement before decode") で throw すると、`readTransfers` の entry を消さずに出る。
  到達には `SMBTransferWindow` の不変条件が破れている必要がある。
- G3 から引き継いだもの:
  - 失敗した upload の catch の `progress.finish()` と callback の順。emitter の serial queue の barrier で、throw より前の emit は届く。throw の後に emit が来るかは追い切れていない。
  - NW の send が、送った後に CancellationError を返す形。post-auth の送信は sender loop で、取り消すのは close だけ。届く呼び出し元は見つからない。
  - `runRecursiveItem` の timedOut と fired の競合。窓はあるが、作る手順が無い。被害は error の型が変わることだけ。

既に記録のあるもの (073・124・148・172・174・186・192・207・210・211・256・288 の G2 と G3・289・295) は再提出していない。

### performance (2026-12-18、opus の検出 4 本: SMBClient.swift・大きいファイル 9 本・残りの 25 本・残りの 24 本 + DocC 6 つ)

見た範囲: 監査した木 (59dddf3) の Swift 59 本と DocC 6 つを全部。各候補に「1 回の費用 × 回数」の見積もりを付けさせ、小さいものは発見にしていない。
発見 3 件 (直した 0・起票 2・却下 1)。

- **起票** G5B-01: `uploadDirectory` の resume が、ローカルのファイルごとに宛先へ stat (CREATE + CLOSE) を送る → 299。
  done/140 が列挙での照合をやめた理由 (大文字小文字・正規化・ACCESS_DENIED・SHARING_VIOLATION) と食い違わない照合の決め方が要る
- **起票** G5D-01: atomic の `downloadDirectory` が、木の差し替えと削除を `SMBClientSession` の actor の上で同期に回す
  (10 万ファイルで 1〜5 秒の見積もり。その間 `close()` も待つ) → 301。282 で入った確定の順序と一緒に決める
- **却下** G5C-01: Linux の AES-CCM が CBC-MAC の入力を byte 単位のループで詰め直し、全量を何度も写す。
  075 の再開の trigger (実 Linux 利用で CCM read が 25 MiB/s 未満かつ CPU 律速) を満たさず (CI の fix-ab で 136.3 MiB/s・CPU ÷ wall 0.71)、
  061 の起票の条件 (実測で全体の 10% 以上) も満たさない → done/300 に却下の理由と再提起の条件を残した

「見積もりが小さい」で外したもの:

- sender loop の列の `removeFirst`: 列の長さは credit の 256 で上限がある。
- `pendingResponses` の走査: in-flight の数で上限がある。
- slot の上限 4 の範囲の走査。
- stop と終了の経路でだけ走る O(records) の走査。
- progress の emit の頻度: chunk ごとに 1 回で、coalesce されている。
- `SMB2CreditWindow` の待ち行列の `removeFirst`: 1,000 件でも 1 回の grant につき約 120 KB の memmove。
- `SMBCLIOutput.dateString` の formatter の生成: stat の JSON でだけ使う。
- GCM / GMAC の frame ごとの鍵の展開: µs の単位。

増え続ける集合が無いことも確かめた。対象は `softExpiredCleanupOwners`・`terminalWireDrainTimerIdentities`・`cancelledBeforeEnqueue` で、それぞれ remove する経路がある。

未確認 (直さなかった):

- credit の付与と refund のたびに、`signalRead/WriteTransfersForCreditAvailability` が同じ session の全 transfer を起こす。
  T=16 本の並行で 1 応答あたり数十 µs、1% 未満の見積もり。1 session で多数の転送を並行させる経路と、転送 1 本あたりの CPU の計測が揃ったら再評価する (279 と同じ関数)
- resume の prefix の照合の `Data.elementsEqual([UInt8])` が memcmp にならず、1 byte ずつ回る。1 MiB あたり 0.5〜2 ms の見積もり。204 は「前後の実測は無い」と書いている
- `SMBSessionReadTransfer.pendingReadDecodes` が Dictionary で、`nextReadTransferDecode` が `.first` (順序が決まらない) を取る。frontier の decode が後に回りうる。効果は小さいと読んだ
- `registerPendingResponse` が request ごとに `UUID()` を作る。`SMBRequestIdentity` のコメントは「Linux では request ごとの UUID() が性能の関門に出る (010)」と書く。この経路が毎回の post-auth の経路かは確かめていない
- one-shot の download の resume の `resumePrefixMatches` が、64 KiB を呼び出し側の Task で同期に読む。量は小さいが、DocC Callbacks.md の「local file reads and writes on independent I/O queues」は全経路では成り立たない

既に記録のあるもの (012・014・017・061・068・075・097・126・179・203・204・205・206・225・279・288 の G4) は再提出していない。

### ux / general (2026-12-18、opus の検出 4 本: SMBClient.swift・大きいファイル 9 本・残りの 25 本・残りの 24 本 + DocC 6 つ)

見た範囲: 監査した木 (5149125) の Swift 59 本と DocC 6 つ。全文を読まなかった範囲: SMBClient.swift の transfer の状態機械 (`extension SMBSession` の後半) は throw・doc・宣言を
抜き出しで全部見て、本文は一部だけ。AESCMAC の S-box の表、AESCCM の 140 行より後、AESCCMCryptoExtras・MD4・DCERPC の一部は throw と関数だけ。
発見 33 件 (G6A 2・G6B 13・G6C 10・G6D 8)。直した 9・起票 7 本 (22 件)・却下 2 件 (+ 起票しなかった 305)。

直した (「fix: GCM の tag の失敗を SMBCodecError に写し、文書の食い違いを直す (issue 288 の G6)」):

- G6C-01: GCM の tag の失敗が swift-crypto の `CryptoKitError` のまま届いた (CCM は `SMBCodecError`)。`SMBCrypto.aesGCMOpen` で写した。Linux の swift-crypto は tag の不一致を
  `authenticationFailure` でなく `underlyingCoreCryptoError` で返すので、open の失敗は全部 tag の失敗として写す
- G6A-02: 下限を下回る dialect の `securityPolicyNotMet` の文に下限が無く、値が `0x302` だった。選ばれた dialect と下限を名前で出す
- G6C-07: `SMBCLIOutput.hex` が UInt64 の 2^63 以上で trap した (`Int(value)`)
- G6B-01・G6B-08・G6D-05・G6C-05: doc の食い違い (`withPrefixReadStream` の「withReadStream にも timeout が無い」、`cleanupFailed` の `.session`、
  `SMBWarning` の「warning が唯一の場所」と「session の診断 ID」、`SMBFailureKind` と docs/smbcli-exit-codes.md の「SMBCodecError は解析できなかった応答」)

起票:

- 302: 利用者に届くエラー文 (G6A-01・G6D-02・G6C-04・G6C-06・G6D-08・G6C-10・G6B-11)
- 303: ローカルの宛先の失敗を型で見分けられない (G6B-02・G6B-10)
- 304: 共通の dialect が無い NEGOTIATE の STATUS_NOT_SUPPORTED が「対応づけていない status」になる (G6D-01。実サーバの status は未実測)
- 306: 公開 API の引数の順・overload の欠け (G6B-04・G6B-05・G6B-06・G6B-12)
- 307: withTree が lease を取る前に close に負けると body を走らせずに cleanupFailed を投げる (G6D-03)
- 308: resume の progress の数え方が upload と download で逆 (G6D-04)
- 309: 公開の DocC の欠け (G6B-03 の doc・G6B-07・G6B-09・G6B-13・G6C-08・G6C-09・G6D-06・G6D-07)

却下:

- G6C-02 (`.unsupported` の文が分類済みの status でも "SMBee does not map"): 223 の案 b が写しを残すと決め、文に status 名が出るので読める、と判断した
- G6C-03 (connect の失敗の文の重複と case 名・errno): 222 の P3 が受容した
- G6B-03 (`SMBProbe.probe` に時間の上限が無い) は起票しなかった: `SMBOperationDeadline.run` で包めば戻り、smbcli は `--timeout` を通している → done/305。doc の欠けだけ 309 へ

未確認 (直さなかった):

- 内部の語を含む `SMBCodecError.invalidValue` の文 ("SMB FileId is unresolved after CLOSE" など 11 種): 不変条件が破れたときにしか届かないと読んだ
- "SMB session authentication credential is unavailable"・"SMB negotiated write size is zero" の到達
- `.startedOnly` の "TREE_DISCONNECT cleanup started" が withTree まで届くか
- upload の `progress.finish()` が FLUSH の前に出る (FLUSH の長いサーバで 100% の後に待つ)

既に記録のあるもの (063・118・125・128・136・139・144・146・147・148・150・151・155・159・160・181・189・193・195・201・222・223・229・267・280・284・288 の G2〜G5・294・295・298) は再提出していない。

### test-cleanup / test-helpers

飛ばした: 監査の対象は `Sources/SMBee` で、テストは対象の外。

## 起票した issue の対応 (2026-12-18、同じセッションで順に)

ユーザーの指示「作った issue はこのセッションで順次修正していって」で、起票した issue を順に直した。epic にはまとめていない (`issues/README.md` が `issues/epic/` を採用しないと決めている)。

| issue | 状態 | 対応 |
|---|---|---|
| 293 | open | F・G・H・I・A・E を直した。B・C・D は 121 の候補 3 と一緒に寄せる (2026-12-24 に再開)。E の lifecycle の `.retireUnknown` はどのテストも見ていない (本文に記録) |
| 294 | done | one-shot の listShares / lookupSIDs の接続の喪失を `connectionLost` に |
| 295 | open | 寄せ (B・C・E・G と A の前段・F の request) は済んだ。残りは D (147 D1 と一緒に)・F の encoder (実サーバの確認が要る)・A の後段・H・I (意味を決める) |
| 296 | done | atomic でないストリームの upload も byte 数を照合 |
| 297 | done | TREE_CONNECT の断りでサーバに残る tree |
| 298 | done | detached task からの tree の close が自分を待つ |
| 299 | pending | upload の resume の stat。trigger は本文の冒頭 |
| 300 | done | 却下 (Linux の CCM) |
| 301 | done | atomic な downloadDirectory の後片付けを actor の外へ |
| 302 | open | 1・2・4 を直した (cleanupFailed の文・socket の語・名前の検査と数値)。3 (`truncated` の文脈) と 5 (`operation` の語彙) は方針を決めてから |
| 303 | open | ローカルの宛先の失敗の型の分類を決める必要がある (判断待ち) |
| 304 | done | NEGOTIATE の STATUS_NOT_SUPPORTED を、minimum が 3.0 より上なら `securityPolicyNotMet` に (Samba で実測。opus の反証の P3 2 件を直した) |
| 305 | done | 起票しなかった (既にある) |
| 306 | pending | session の lookupSIDs・provider の overload・onProgress を足した。引数の並びは 1.0 の前に |
| 307 | done | withTree が lease の前に close に負けたとき |
| 308 | done | resume した upload の progress を今回の転送で数える |
| 309 | open | DocC の穴は一部埋めた。公開の API の判断が残る |

判断が要るもの (ユーザーへ): 303 の error の分類・302 の 3 と 5・309 の API・295 の H と I・306 の並び (1.0)。

## 全数勘定

| タイプ | 発見 | 直した | 起票 | 却下・その他 |
|---|---|---|---|---|
| dependency | 0 | 0 | 0 | 0 |
| ci | 1 | 1 | 0 | 0 |
| lint-from-done | 0 | 0 | 0 | 0 |
| 設計系 (7 タイプ) | 本文の節 | 4 commit | 293・294・295 (+121 に追記) | 本文の「却下した」 |
| security / broken-code / dead-code | 7 | 6 | 0 | 未確認 1 |
| error-handling / false-green | 3 | 1 | 296 | 293 に追記 1 |
| resource-leaks / concurrency | 2 | 0 | 297・298 | 0 |
| performance | 3 | 0 | 299・301 | 却下 1 (300) |
| ux / general | 33 | 9 | 302・303・304・306・307・308・309 (22 件) | 却下 2・305 |
| test-cleanup / test-helpers | 飛ばした (対象の外) | | | |
