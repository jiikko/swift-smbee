# 186 chore: dead-code 監査 (2026-12-05) の low の発見と、外した候補の記録

起票日: 2026-12-05
関連: [182](182-test-receive-dispatch-tests-bypass-production-frame-path.md), [183](183-test-operation-deadline-e2e-class-never-runs.md), [184](184-test-executor-probe-points-recorded-but-never-asserted.md), [185](185-cleanup-test-only-copies-of-production-formulas.md), [121](../pending/121-refactor-smbsession-state-collaborators.md), [130](130-design-cli-only-types-in-library-public-api.md), [135](135-cleanup-unsent-request-record-actor-used-only-by-tests.md), [143](143-test-credit-payload-capacity-rule-copied-test-only-helper.md), [150](../waiting/150-bug-dfs-fallback-treats-any-unmapped-status-as-non-dfs.md), [172](172-bug-keepalive-task-outlives-dropped-client-session.md)

## 概要

2026-12-05 の dead-code 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合。読んだ木は b48b265) の全数勘定と、個別の issue にしなかった
発見・外した候補を記録する。監査は done/123・124〜181 を読んだ上で回した。どの発見もコードを読んで導いたもので、build も変異も当てていない。

監査が探したのは、CI の `swiftlint-analyze` (unused_declaration / unused_import) が構造上止められない 4 つの形:
テストと `*ForTesting` からの参照を使用と数える / public を対象にしない / enum の case を見ない / 書くだけで読まない stored property を見ない。

## 全数勘定

統合の出力: high 0 / medium 3 / low 14 / 外した候補 5 / 評価が割れた点 2 (統合の要約文は low を 13 件と書いたが、見出しは 14)。

| 統合の項 | 行き先 |
|---|---|
| medium-1: `dispatchReceivedPacket` を ForTesting だけが通る | 182 |
| medium-2: `SMBeeOperationDeadlineE2ETests` が実行されない | 183 |
| medium-3: executor の観測点を読むテストが無い | 184 |
| low-1〜3: `nextWriteRange`・`ntProofStr`・`balanceAfterSending` | 185 |
| low-4: public の `parseProbeURL` が未参照 | 130 に追記 (下の記録 1) |
| low-5: `stopKeepAlive` | 172 に追記 (下の記録 2) |
| low-7: TREE_CONNECT の応答の欄と `shareCapDFS` | 150 に追記 (下の記録 4) |
| low-6・8〜14 | 下の記録 3・5〜11 |

評価が割れた点 2: `dispatchReceivedPacket` の直し方 (182 の対応方針)・`stopKeepAlive` の重さ (記録 2)。

## 記録 (個別の issue にしなかった発見)

参照の数は 2026-12-05 に b48b265 で `grep -rnw` で数えた (「監査の報告」と書いたものは数え直していない)。

1. **public の `SMBURLParser.parseProbeURL` (`SMBProbe.swift`) が Sources・Tests・docs のどこからも参照されない** (宣言の 1 件だけ)。
   最後の呼び出し元 (smbcli) は c1b418c で `parseServerURL` に替わった。`parseServerURL` より検証が緩い (path つきの URL を受け付ける・userinfo を返さずに捨てる)。
   URL の検証を直すとき (144・161・163) に直し漏れる。条件: 130 の公開の面の整理と同じ作業で、`docs/api-stability.md` の方針に従って消すか deprecated を付ける。
   外の利用者 (obaket など) が使っているかは未確認なので先に確かめる
   → 2026-12-11 に 130 で消した (obaket はこのマシンに checkout が無く未確認。docs/api-stability.md の Breaking changes に書いた)。
     「先に確かめる」の条件は満たさずに消した。外の利用者は確かめられないまま、保証しない API として消す判断を採った (利用者が出たら Breaking changes の行から戻せる)
2. **[未確認] public の `SMBClientSession.stopKeepAlive` は Sources・Tests のどこからも呼ばれず、送信中の ECHO の終わりを待たない**。
   `keepAliveTask?.cancel()` の後すぐ `nil` にするので、その後の `close()` は keepalive の Task を待たずに teardown へ進む。loop の `catch` は `CancellationError` 以外を全部
   `closeTransportAndWait(cause: "keepalive_echo")` に流すので、取り消しが `echo()` の途中で届いて別の error として出ると、止めただけの session の transport が閉じうる。
   `startKeepAlive` を呼び直す経路 (前の Task が ECHO の途中のまま次の loop が始まる) も同じ形。取り消しが `echo()` を通ってどの error になるかは誰も確かめていない。
   条件: 172 の作業で、取り消しの伝わり方をコードで 1 回確かめる。transport が閉じると分かれば medium の bug として切り出す。
   直すなら stop と start の両方を「取り消した後に終わりを待つか、世代で照合する」形にし、`catch` の頭で `Task.isCancelled` を見る。テストは時刻ではなく ECHO の送信の回数で見る
   → 172 で確かめた (2026-12-10): 送信済みの ECHO の取り消しは `CancellationError` になり、transport は閉じない (`testStopKeepAliveDuringAnEchoLeavesTheConnectionOpen`)。切り出さない
3. **`SMBOperationLifecycle.isClosing` / `activeLeaseCount` / `activeBarrierCount` (`SMBOperationLease.swift`) は Sources の参照が 0 で、テストだけが読む** (Tests は 2・10・6 件)。
   この repo の `ForTesting` の名前の規約から外れていて、本番の API に見える。同じ型の doc コメント「without changing the public SMBClient close path」が今の実装と合うかは未確認。
   条件: 121 で `SMBCleanupPreparation` を触るときに、名前に `ForTesting` を付ける (挙動を変えない改名) のと doc の見直しを一緒に行う
   (2026-12-12 の codex のレビュー: 型は 0cf62e9 で `SMBOperationLease.swift` へ移り、doc コメントは 2815386 で書き直されて引用の文は今は無い。Tests の数は今 2・11・6)
4. **TREE_CONNECT の応答の `capabilities` / `shareType` / `maximalAccess` と `SMBTreeConnectConstants.shareCapDFS` を本番が読まない**。
   DFS かどうかは referral を試して決めている (150)。欄を残すのは妥当で、単独の発見にはしない。条件: 150 の直し方を決めるときに、share の `SHARE_CAP_DFS` を見て
   referral を試すかを決める形を候補に入れる (MS-SMB2 の条番号は未照合)
5. **symlink を作る wire の操作 (`setSymbolicLinkReparsePoint`・`SMB2CreateRequest.setReparsePoint`) には、`installSymbolicLinkReparsePointForTesting` からしか届かない**。
   呼ぶのは `SMBReparsePointE2ETests` の fixture 作りと codec のテストだけで、公開の API にも smbcli にも入口が無い。実害は無い。
   「テストの target へ移す」案は、wire の手順の写しをテストの側にもう 1 つ作るので採らない。条件: symlink の作成を公開する予定があるかをユーザーに聞いてから決める。
   公開しないなら、fixture を Samba の側 (container の初期化) で作る形に替えて消すか、宣言の直上に「E2E の fixture 専用」と書いて残す
   → 2026-12-11: ユーザー決定「symlink の作成は今のところしなくていい」(公開しない)。宣言の直上に「E2E の fixture 専用」と書いて残した
   (`installSymbolicLinkReparsePointForTesting`・`setSymbolicLinkReparsePoint`)。Samba の側で作る案は採らない: ディスク上の symlink は、Samba 4.22 が POSIX 拡張を使わない
   SMB2 の client には reparse point として見せず辿る見込みで (未実測)、テストが見る tag・substitute name・flags を確かめられなくなる。xattr を host で直接書く形は Samba の内部の形に依存する
6. **`SMBTransferRetirement.kind` / `SMBTransferRetirementKind` (`SMBTransferWindow.swift`) を Sources の中で読む箇所が無い**。`beginNextRetirement` が direction から入れるだけで、
   テストの 3 つの assert は同じ関数が direction から導いた値を見ている。退役の種類が検査されていると読める。条件: 121 か transfer window を触るときに、`kind` と enum を消し、
   assert を window の phase を見る形に替える
7. **`SMBOperationBarrierKind.setup` は本番で作られない** (監査の報告。本番が渡すのは `.wire` と `.retirement`、`.setup` を作るのはテストの 1 か所)。
   条件: 121 で `SMBOperationLifecycle` (2026-12-11 までの名前は `SMBOperationLeaseHarness`。2815386 で改名) を触るときに case を消し、テストは `.wire` に替える。`kind` ごと消すかは、診断のログに出す予定で決める
8. **`setSigningKey` / `setEncryptionKeys` (`SMBSessionCrypto.swift`) は、本番の入口 `installSessionKeys` を通らないテスト用の setter** (Sources で呼ぶのは
   `install…ForTesting` の 3 つ。Tests も `setEncryptionKeys` を 2 か所で直接呼ぶので、改名するとそこも変わる)。条件: 121 のときに名前へ `ForTesting` を付ける。**`#if DEBUG` で囲む案は採らない**: `installPerformanceSigningStateForTesting` を使う性能のテストには
   `swift test -c release` で走る経路 (`SMBeePerformanceRegressionTests` を回す `bin/ci/resource-performance-container`。`performance.yml` から呼ばれる) があり、release のテストの build から setter が消えて compile できなくなる
   - 255 で継続 (2026-12-06): 255 は「`Sources` の private でない宣言は `#if DEBUG` の外に置き、本体だけを `#if DEBUG` に入れる」を
     規則にし、`SMBDebugOnlyDeclarationTests` が違反を止める。この項の「`#if DEBUG` で囲む案は採らない」と同じ向きで、囲むと検査が落ちる。
     改名 (`ForTesting` を付ける) はこの項に残る
9. **`SMB2CreditWindow.reset(initialCredits:)` (と `SMB2CreditWindowFastState.reset`。fdfae6a で消した) は Sources からの呼び出しが無く、テストの 2 か所だけが呼ぶ。AESCMAC の `authenticationCode` の `#else` の枝は、対応する platform
   (macOS の CommonCrypto・Linux の CryptoExtras) のどちらでも compile されない** (支援する platform での話。Android・Windows なら唯一の枝になるが、今はどちらも build できない見込み)。`reset` は中身が本物の reset なので `ForTesting` への改名は合わない。
   `reset` は done/049 (a74f08f) で再接続のために入り、本番の呼び出しは b809c9b で消えた。条件: 本番で使う予定が無ければ消す。消すなら、done/049 の不変条件が「`connect()` は 1 回しか通らない」ことで満たされていると書く。`#else` の枝は消し、`pureSwiftAuthenticationCode` (テストが 2 か所で使う) の直上に「テストの oracle」と書く
10. **[未確認] 性能のテストの fixture 作りで `FileManager.createFile` の戻り値を捨てている** (`SMBeePerformanceRegressionTests`・`SMBeeNetworkPerformanceE2ETests`)。
    監査の報告では、直近の Test の run の compiler の警告はこの 2 ファイルの戻り値の未使用だけ。作成の失敗が表に出ないと、空の入力を測って緑になりうる (作成が失敗した例は確認していない)。
    条件: false-green の監査 (この後に回す) で、同じ形と合わせて扱う
    → 2026-12-05 の false-green 監査で扱った。どちらのファイルも `createFile` の直後に `try FileHandle(forWritingTo:)` があり、作成に失敗すれば throw で落ちる。発見に数えない ([200](200-chore-false-green-audit-low-findings-and-rejections.md) の外した候補 7)
11. **再発防止の検査の案**: 「本番が使わない写しをテストが検査する」形は 135・143・182・185 で出ている。
    案 (a) Sources の private / internal の宣言のうち、参照元が全部 `*ForTesting` の関数の中にあるものを挙げて落とす検査 (意図した差し込み口は理由つきの許可の一覧で持つ)。
    案 (b) テストの target を除いた build のログでもう 1 本 analyze を回す。**(b) は `dispatchReceivedPacket` のように ForTesting から呼ばれる private を未使用と数えない見込みが高い**ので、(a) の方が合う。
    条件: 採る前に、誤検出の量と CI の時間を測る ([done/083](083-ci-swiftlint-analyzer-unused-declaration.md) と同じ手順)

## 外した候補 (再提起の条件つき)

- **`smb311ApplicationKey` を公開するかを 130 へ回す**: 未使用の宣言の観点から外れ、根拠も薄い。提案した体も発見に数えていない
- **`shareCapDFS` を単独の発見にする**: 仕様の定数で、提案した体も「残してよい」と書いた (記録 4 の中で扱う)
- **記録 3・8 の改名を 185 と同じ issue にまとめる**: 名前が規約から外れているだけで重さが違う。分けた
- **既にある issue と重なるもの**: 135・143・152・129・148・136・151・130 の対象。3 体とも重なりを確かめて外した。
  このとき出た未確認の点: 129 の本文は未使用かを `make lint-analyze` で確かめると書くが、unused_declaration は再帰の呼び出しを参照に数える見込みで、確かめる手段にならない可能性がある (参照を手で数える)
- **意図した差し込み口**: `*ForTesting` の関数 (監査の報告で 190〜200 個)、`AESCCM.sealFallback` / `openFallback`、`SMBCLIMain.main`、理由つきの `swiftlint:disable`、
  `SMBSession.unownedExecutor`。設計上の差し込み口・公開の API・仕様の定数として 3 体が個別に確かめて外した

## 攻めたが見つからなかった範囲

- 未使用の import と、private / internal の宣言の単純な未使用 (CI の `swiftlint-analyze` が止めている範囲) は発見が無かった
- `SMBEE_E2E` を見る E2E のクラス 11 個のうち、runner の filter に当たらないのは 183 の 1 つだけだった (数え方は 183)

- 2026-12-11: 183 は done (E2E のクラスがどの runner にも当たらないことを `bin/ci/check-e2e-class-runners` が落とす)

- 2026-12-11: 182 は done (受信の確定を commitReceivedFrame に寄せ、dispatchReceivedPacket を消した)。184 は done (観測点を全件、置き場所の表で検査し、cleanupTreeDisconnectTask を消した)

- 2026-12-11 (記録 9): `SMB2CreditWindow.reset(initialCredits:)` と、それだけが呼んでいた `SMB2CreditWindowFastState.reset(initialCredits:)` を消した。本番で使う予定は無い
  (done/049 の再接続の不変条件は、今は `connect()` が 1 回しか通らないことで満たされている)。AES-CMAC の `authenticationCode` の `#else` の枝を消し、`pureSwiftAuthenticationCode` の直上に「テストの oracle」と書いた
  - 消したテスト: `SMBCreditWindowTests.testSMB2CreditWindowResetReactivatesWindowAndOldFailureCanWinRace` (失敗させた window を `reset` で戻すと reserve が通り、後から届いた古い失敗で再び失敗する) と、
    `SMBWireDiagnosticsTests` の 1 本の中の「`reset` が待ちの数の観測者を外す」部分。失ったカバレッジは本番から呼ばれない `reset` の分だけで、`failAllWaiters` と取り消しで観測者が外れる部分は残した
  - 確かめたこと: Linux で `SMBCreditWindowTests`・`SMBWireDiagnosticsTests`・`SMBCryptoPrimitiveTests` の 63 本が通った。macOS の `swift build` と `make lint` も通った。
    製品の target だけの analyze (unused_declaration) では、触ったファイルに新しく未使用になった宣言は出なかった (出たのはテストから参照される宣言と、前からあるものだけ)
- 残り: 記録 3・6・7・8 は 121 (進行中) で `SMBOperationLifecycle` と `SMBSessionCrypto` を触るときに行う。記録 11 は誤検出の量と CI の時間の実測が要る
- 2026-12-12 (codex のレビュー。luna-max・read-only・195 と 186 を 1 本): 指摘 P2 3・P3 2 (この issue の分)。全部採った
  - 記録 3・6・7・8 の条件「121 で触るとき」は過ぎていた: 121 の候補 1 (d91ca6e・817d5d9) が `SMBSessionCrypto` を、0cf62e9 (型を `SMBOperationLease.swift` へ移した)・2815386 (`SMBOperationLeaseHarness` から改名) が `SMBOperationLifecycle` を、
    131 (a59c6e7) が `SMBTransferWindow.swift` を触ったが、どれもこの記録を扱わなかった。121 の候補 2 (38caf04・df0ec29) が触ったのは cleanup と tree の ledger で、この型ではない。記録 3 の条件はファイル名 (`SMBCleanupPreparation.swift`) で書いていたので、
    df0ec29 がそのファイルを変えた時点で条件は来ていた (型は別のファイルへ移っていて、改名は見送られた)。
    121 の残り (候補 3・4) を待たずに行った (下)。候補 3 は `SMBSession(signingKey:)` のテストを変える計画なので、195 の記録 5 はそのときに見直す
    (この 3 行は 2026-12-12 の codex の 2 周目で直した。前は候補 2 がこの型を触ったと書き、候補 3・4 が触らないと断定していた)
  - 記録 1 は「外の利用者を先に確かめる」の条件を満たさずに消したことを明記した。記録 3 の古い型の名前と doc の引用を注記した。数は b48b265 の時点の値 (32 行目) で、今の数は記録 3 に足した
- 2026-12-12 (記録 3・6・7・8 を行った):
  - 記録 3: `SMBOperationLifecycle` の `isClosing`・`activeLeaseCount(for:)`・`activeBarrierCount(for:)` を `…ForTesting` に改名した (挙動は変えない)。doc の見直しは 2815386 で済んでいた
  - 記録 6: `SMBTransferRetirement.kind` と `SMBTransferRetirementKind` を消した。テストの 3 つの assert は `slotSnapshotForTesting(_:).phase` (`delivering` / `retiring`) を見る形にした。退役の種類は window の phase が持つ
  - 記録 7: `SMBOperationBarrierKind.setup` を消し、テストの 1 か所を `.wire` にした。`kind` は残す (診断に出す予定は決めていない)
  - 記録 8: `SMBSessionSecurityContext.setSigningKey`・`setEncryptionKeys` を `…ForTesting` に改名した。呼ぶのは `install…ForTesting` の 3 つとテストの 3 か所
  - 確かめたこと: Linux で関係する 6 クラス 90 本 (性能のテストの型を含む) が通った。macOS の `swift build` と `make lint` も通った。`make lint-analyze` はこの Mac では回らないので CI の analyzer の job で見る
  - 残り: 記録 11 (誤検出の量と CI の時間の実測)
- 2026-12-17 (ユーザー指示「これらを対応して」): 記録 11 は検査を新しく作る作業なので [269](269-test-detect-test-only-copies-of-production-code.md) に移して閉じた
- 2026-12-17: 269 で決着 (写しを 1 つ消し 1 つ改名。検査は足さず、監査の手順を 269 に残した)
