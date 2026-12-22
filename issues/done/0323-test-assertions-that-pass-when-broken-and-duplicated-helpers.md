# 0323 (test): 壊れても通るテストを直し、差の無い写しを 1 つに寄せる

起票日: 2026-12-22

監査の記録: [0318](0318-design-audit-smbee-sources-tests-2026-12-22.md) の C 系 (test-cleanup・test-helpers)

## 概要

`Tests` の Swift 130 本を読み、壊れても通る assert と、中身に差の無い写しを探した。medium は 2 件 (C22・C41) で、ほかは low。
C41 は「定数を自分自身と比べる」テストで、[0320](0320-bug-server-side-copy-uses-wrong-copychunk-write-code-and-trusts-server-limits.md) の誤った値を見逃していた原因。

## 直したもの (2026-12-22)

壊れても通る assert:

| ID | テスト | 直し方 |
|---|---|---|
| C22・C41 | wire の値 (FSCTL・share の flag など) を production の定数と比べていた | 仕様の数値で固定した (`SMBIoctlCodecTests`) |
| C1 | `catch {}` がどの error でも通す (5 本) | error の型を見る |
| C2 | receive の取り消しで socket が閉じることを見ていない | recv の中に居る間に shutdown が呼ばれ、close は recv を抜けた後に呼ばれることを見る |
| C4 | `parseNTHash` の結果を自分自身と比べていた | 16 byte をリテラルで見る |
| C6 | 読めないディレクトリで、どの error でも通る | `CocoaError.fileReadNoPermission` を見る |
| C7 | keepalive の「周期」を見ていない | 仮想の時計を 3 回進め、間隔ごとに ECHO が 1 つずつ出ることを見る |
| C23 | SHA-256 の値を見ていない | 既知の hash と比べる |
| C24 | 一時ファイルの名前のテストの、production を通らない assert | 消して、名前を `testDownloadTemporaryFilesAreUnique` に変えた |
| C46 | 時間を進めていないのに「経過後」と名乗る | 重複した読みを消し、名前を直した。時間が経った後の状態は見ていない |
| C47 | Unicode の E2E が 1 通りだけ | 合成形と分解形の両方を通す |
| C63 | wire ログの parser を手書きの行だけで試す | 本物の session が出した行も読ませる |
| C69 | READ の大きさの期待値を production の定数から作る | 数値で固定した |
| C5・C76 | 直前の行で必ず真になる assert | 消した |
| C53 | 待ちの相手が来ないと suite ごと止まる 12 か所 | `withHangGuard` で包んだ |

寄せた写し: C8 の一部 (smbcli を起こす `runSmbcli`)・C9 (`requireURLCredential`)・C10 (`WarningRecorder`)・C27 (`TransferProgressCollector`)・C28 (暗号化した要求の decoder)・C30 (negotiate context)・C51 と C61 (送った command の列)。

## 消したテストと、残る検査

どれも同じ分岐を通る別のテストがある。

| 消したテスト | 残る検査 |
|---|---|
| `testMakeCredentialAnonymousRejectsUsername`・`testMakeCredentialPasswordProducesCredential` (C3) | `testMakeCredentialOverUserAnonymousAndSecretSources`。`username` を見ていたのは消した側だけだったので、残した側に足した |
| `testSetInfoBasicRequestRejectsDatesOutsideFILETIME` (C25) | `SMBFileInfoCodecTests` の境界のテスト |
| `testQueryDirectoryContinuationRequestClearsRestartScanFlag` (C26)・`testDirectoryEntryMatchingUsesLeafPatternAndReturnsCanonicalName` (C21) | `SMBDirectoryListingTests` |
| `testOperationDeadlineCancelsTimedOutOperation` (C62) | `SMBOperationDeadlineTests.testSessionDeadlinesStartBeforeActorAdmission` (同じ壊し方で落ちるかは未確認) |

## 検証

- unit 全体 (Linux の container): 1457 本 (skip 66)、失敗 0。`make lint` rc=0
- 直した・残したテストに対して実装をわざと壊し、赤になることを見たもの: C1・C3 (2 通り)・C4・C7・C21・C22・C23・C25・C26・C63・C69。ほかの行は壊して確かめていない
- C3 は、消した直後は「URL の password のとき username を空にする」壊し方で緑だった。`username` を見る assert を残した側に足して赤になった
- C47 の E2E を含む実サーバの E2E: `bin/linux-test e2e` の `smb302-encrypted-required` と `smb311-signing-required` が rc=0
- CI (3fc0e7c) の [Test](https://github.com/jiikko/swift-smbee/actions/runs/51112673884) が成功。`macos-15` の unit 1,449 本 (skip 34)、失敗 0。SwiftLint analyzer も成功

## 直さないもの

次は、寄せても減るのは行数だけ。同じ場所を次に変えるときに寄せる。

| ID | 中身 |
|---|---|
| C8 の残り | smbcli を起こす組み立て。端末・signal・環境変数がテストごとに違う 5 か所 (`SMBCLIAuthenticationTests`・`SMBCLIInterruptProcessTests` ほか) |
| C11 | POSIX の shutdown / close を記録する型が 2 つ (event の形が違う) |
| C29 | LSARPC の LookupSids の応答の組み立てが 2 か所 |
| C43 | 同じ引数の `SMBSession` の組み立て (数十か所) |
| C45・C75 | 既にある待ちの hook を使わない yield の loop |
| C50・C52・C65・C70・C72〜C74 | 1〜5 ファイルの間の数行〜数十行の写し |
| C68 | Performance のテストの応答の写し。前の master と同じ土台で測るために変えない |

次は弱い検査が残る。落とした退行はまだ見つかっていないので、近くを変えるときに直す。

| ID | 残るもの |
|---|---|
| C8 の一部 | `SMBCLIInterruptProcessTests` の smbcli は、環境の `SMB_PASSWORD` を受け継ぐ |
| C42 | `smb2StatusResponse` は body の無い header だけを返す。実物の error 応答は 9 byte の body を持つ。その形を通すテストは一部だけ |
| C44 | 発火しない timeout を手で渡す待ち (数十か所)。fixture の自己検査の 4 か所は hang guard の外で待つ |
| C48・C49 | `SMBTransferM4Tests` の `waitForRecovery` の後の必ず真になる assert・fake だけを動かす時間の軸 |
| 0318 から | `SMBReadPipelineTests` の 1 本が cwd に空の `tmp/c3` を残す |
| 0318 から | `SMBReparsePointE2ETests.testCreateResponseOfAReparsePointReportsTheSameStatAsQueryInfo` は、途中で落ちるとサーバのファイルと session を片付けない |
| 0318 から | `SMBDirectoryTransferTests` のコメント「An upload would need a second connection …」が今の fixture に合わない |
