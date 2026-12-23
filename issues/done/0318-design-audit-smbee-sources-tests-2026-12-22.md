# 0318 (design): Sources と Tests の品質・テスト監査の記録（2026-12-22）

起票日: 2026-12-22

## 概要

audit skill の品質 10 タイプ (security・resource-leaks・broken-code・dead-code・comment-cleanup・error-handling・false-green・performance・concurrency・operation-lifecycle) を `Sources` 全体に、テスト 2 タイプ (test-cleanup・test-helpers) を `Tests` にかけた記録。見つかったものは、テストも含めて直す (ユーザー指示 2026-12-22)。

- 起点: 6243113
- 母集合: `git ls-files Sources` の 73 本 (Swift 67 本と DocC 6 本、合わせて 39,137 行) と、`git ls-files Tests` の Swift 130 本
- 検出は fable の読み取り専用のサブエージェント (Sources は 6 本の担当をほぼ 1 体ずつ、最後の 1 体と Tests の 4 体は並べて)。採否は main が実コードで確かめて決める。codex は使わない
- 前回の監査: 288 (2026-12-17〜18)。comment-cleanup と operation-lifecycle はこの repo で初めて回す

## タイプごとの結果

| タイプ | 発見 | 行き先 |
|---|---|---|
| operation-lifecycle | medium 1 (A1) | [0319](0319-bug-cancel-send-late-final-lets-reader-cancel-close-the-connection.md) |
| broken-code | medium 1 (A43) | [0320](0320-bug-server-side-copy-uses-wrong-copychunk-write-code-and-trusts-server-limits.md) |
| security | medium 2 (B21・B8) | [0320](0320-bug-server-side-copy-uses-wrong-copychunk-write-code-and-trusts-server-limits.md)・[0322](0322-risk-response-without-server-to-redir-flag-is-accepted.md) |
| comment-cleanup | medium 2 (B22・B23)・low 9 (B1〜B5・B24・B25・B41・B43) と、直す間に見つけた low 1 (B9) | [0321](0321-cleanup-comments-that-contradict-the-code-and-unreachable-branch.md) |
| dead-code | low 3 (B6・B7・B42) | [0321](0321-cleanup-comments-that-contradict-the-code-and-unreachable-branch.md) |
| resource-leaks・error-handling・concurrency・performance・false-green | 0 件 | — |
| test-cleanup・test-helpers | medium 2 (C22・C41)・low 44 | [0323](0323-test-assertions-that-pass-when-broken-and-duplicated-helpers.md) |

high は無い。

### operation-lifecycle / concurrency / resource-leaks / error-handling / broken-code

担当を 3 つに分けた: G1 = `SMBClient.swift` (11,502 行)、G2 = session と転送の 12 本 (11,069 行)、G3 = 残りの 60 本 (16,566 行)。

#### G1・G2 の結果 (2026-12-22、全部読んだ。未読なし)

発見 1 件。

- **A1** (operation-lifecycle O3、medium): 取り消した request の CANCEL を送っている間に元の request の final が届くと、`hasReaderEligibleResponseOutstanding` が
  `.sent` で `finalSeen` の pending を数えるので、reader が応答待ちの無いまま `transport.receive` に入る。CANCEL の送信が終わった turn の `makeReaderDormantIfIdle` がその reader を cancel し、
  transport の `onCancel` が接続を閉じる。session は `.dormant` のままで、次の request が `connectionClosed` で落ちる。main がコードで成立を確かめ、テストで再現した。
  148 の「再提起するなら、receive で待っている reader を止める経路を先に示す」に当たる

未確認 (発火条件を示せていない。どれも low):

- `cancelPostAuthRequest` の `cancelledBeforeEnqueue` に、credit grant の ack 待ちの間の遅い取り消しで 1 件 (数十 byte) が session の終わりまで残る
  → 残っていた。121 の S1b で、集合ごと消した (2026-12-24)
- `performTreeCleanup` の soft 期限切れの枝で `treeCleanupIntents` と `softExpiredCleanupOwners` の entry が残るように読める (admission を止め続ける意図かは未確認)
- `prepareTreeCleanupIntent` の準備の途中の intent を 2 本目の呼び出しが受け取る入口 (示せていない)
- `SMBClientTreeSession.closeReporting` を 2 本重ねると、成功した `closeOutcome` を `.notAttempted` で上書きしうる (その順を作る await が見つからない)
- `SMBClientSession.withTree` で `treeIdentity(treeId:)` が nil のとき tree を切らずに `protocolError` を投げる (nil になる経路が見つからない)

却下 (検出役の判断。防いでいる仕組み):

- `closeTransportAndWait` の retirement pump の待ちが回り続ける: pump は抜ける前に自分を nil に戻し、worklist が残っていれば起こし直す
- `runSenderLoop` が `caller` の済んだ item を resume せずに捨てる: `caller` を変える経路は全部、queue から外して呼び出し元を返している
- transfer の drain timer の付け替え・自己 join: 古い timer は `drainTimerIdentity` の照合で捨てる。join は driver から timer への向きだけ
- `performClose` が drain の失敗で transport を残す: reader が terminal なら自分で閉じてから false を返す。待ちの取り消しは、close の worker が detached で誰も cancel しないので起きない
- `close()` の待ちが返らない: 取り消した要求には取り消しの時点で `wireDrainGrace` の期限が付く
- reconnect の古い結果が新しい session を差し替える・候補の session が漏れる: `reconnectTaskID` の照合と、`close()` / task の catch の両方が候補を閉じる
- `SMBTransferWindow.stop` の期限の判定・`reclaimSlotsAfterTerminalJoin`・`waitForBarrier`: 準備の遷移までに await が無い / 持ち主の戻りで slot が空く / barrier の開始は close の前に終わっている
- atomicReplace の upload で応答を失うと失敗で返る・`SMBOperationDeadline.run` が成功の後に `timedOut` を返しうる: どちらも doc comment に書いた決めた仕様
- resume download の再試行で同じバイトを 2 回追記する: `progress.markYielding()` が引き渡しの前に呼ばれ、引き渡し後は再試行しない
- upload の `defer` の close が読み取り中の handle を閉じる: `write` は supplier が戻ってから返る

#### G3 の結果 (2026-12-22。60 本を全部読んだ。`SMBCLI.swift` は `@OptionGroup` の行を、長い行は末尾を省いて読んだ)

発見 1 件。

- **A43** (broken-code、medium): `SMB2Ioctl.fsctlSrvCopychunkWrite` の値が `0x001440f4` で、正しい `0x001480F2` と違う (f502d96 から)。server-side copy は一度も使われない。
  NOT_SUPPORTED などで断るサーバでは `SMBServerSideCopyFallback` が手元を経由する copy に落とすので、copy は成功し、warn も出ない。
  main が Linux カーネルの `fs/smb/common/smbfsctl.h` (`FSCTL_SRV_COPYCHUNK` = `0x001440F2`、`FSCTL_SRV_COPYCHUNK_WRITE` = `0x001480F2`) と照合して確かめた (2026-12-22)。同じヘッダに在るほかの FSCTL 8 個
  (pipe transceive・DFS referral・reparse の get / set・resume key・sparse・zero data・allocated ranges) と `0x00140204` は一致した。
  `SMBSessionCopyTests` は定数を自分自身と比べるので落ちない。259 が「Samba 4.19 が COPYCHUNK_WRITE を断る」と読んだ実測は、誤った値を送った結果。
  直した後は Samba 4.19 が受けることを E2E で確かめた (0320)

未確認 (どれも low):

- smbcli の stdout / stderr への `FileHandle.write(_:)` が ENOSPC / EPIPE で落ち、終了コードの規約を通らない懸念 (`smbcli ls … > /dev/full` で確かめる)
- パスワードの入力待ちは Ctrl-C の cancel で戻らず 5 秒後の強制終了になる。Linux で端末の echo が戻らない可能性 (pty での実行が要る)
- `DCERPC.decodeResponseStub` が alloc_hint = 0 (C706 では未指定) の応答で stub を空にする (そう返すサーバは示せていない)
- `LSARPC.decodeLookupSidsResponse` が domain の SID の referent が NULL でも SID を読み飛ばす (そう返すサーバは示せていない)

却下 (検出役の判断。過去の issue で決めたものの再掲を除く):

- POSIX の descriptor の二重 close・番号の再利用: `DescriptorLeaseRecord` の `closeClaimed` と `claimCloseIfEligible` が、lease が 0 になるまで close を止める
- NW の `NWConnectionSendGate` が cancel で取り残される: `Task.checkCancellation()` の catch 節が release する
- `SMB2CreditWindow.resumeReadyWaiters` が queue から外した waiter を resume せずに抜ける: 直前の残高の検査と同じ actor の手の中なので `reserveForWaiter` は nil を返さない
- `reserveCredits` の cancel が waiter の登録より先に来る: continuation の中の `Task.isCancelled` で即 resume する
- `formatTransferProgress` の `UInt64(Double)` の trap: 実際の転送の速さでは届かない
- `RemoteVerifyConnection.run` の再接続の後に古い session が残る: deadline は構造化されていて操作の終了を待つ

### security / dead-code / comment-cleanup / false-green / performance (Sources の 73 本を全部読んだ。未読なし)

脅威モデル (main が決めた):

- 入れる: SMB サーバが返す全バイト (乗っ取られたサーバを含む)・経路上の攻撃者 (署名と暗号の確立の前後)・同じマシンの別の uid・他人から受け取った `smb://` URL
- 入れない: ライブラリを呼ぶアプリの引数と設定 (同じ信頼の境界の中)・同じ uid の別プロセス (その uid のファイルと認証情報を既に読める)・テストと CI だけで使う鍵

発見は上の表のとおり。未確認 (どれも low):

- `validateFileIdAdmission` と、`requireEncryptionKeyIfDemanded` を呼ぶ順を、壊したら落ちるテストがあるか
  - 後者は 0326 で確かめた (2026-12-23): guest の断りの後か、署名の検査の後へ動かすと、`testRequireEncryptionRejectsEveryPlaintextOutcome` と `testReconnectIsHeldToTheSecurityPolicy` が落ちる。前者は未確認のまま
- DocC の ``Callbacks`` という参照が、記事 `Callbacks.md` へのリンクになるか (docs の build を回していない)
- `SMBRequestIdentity` の doc の「legacy transaction path … yet」が今も成り立つか
- session の close の期限切れでも、tree の切断と読める文になるか
- `POSIXSocketTransport.sendBlocking` が、書き込みの戻り値 0 のときに前の `errno` を読んで `timedOut` に分類しうるか (0 が返る条件を示せていない)

却下 (防いでいる仕組み。過去の issue で決めたものの再掲を除く):

- 最後の SESSION_SETUP の応答で、署名を要求しない session と AES-256 のとき署名の照合を飛ばす: 201 と 117 で決めた。再評価の条件はコードのコメントにある
- `runSenderLoop` の「Synchronous on purpose」と直後の await: await の後に caller と send をもう一度検査する
- `ordinaryCancellationTombstoneCount` などの全走査: N は同時に出している request の数で、転送 1 本あたり 4 まで
- false-green: `Sources` に合否を返す検査の経路は無い。常に同じ値を返すテスト用の口は B6 の 1 つだけだった

### test-cleanup / test-helpers (Swift 130 本を全部読んだ。`SMBRequestTimeoutTests`〜`SMBWarningTests` の 33 本は、長い行の末尾を省いて読んだ)

発見と、直さないものの理由は [0323](0323-test-assertions-that-pass-when-broken-and-duplicated-helpers.md)。未確認 (どれも low):

- `testNWConnectionTransportConnectCancellationDoesNotCrash` が、NWConnection の state handler まで進んでから取り消しているか
- `testCancellingBlockedSendDoesNotCancelSharedSessionSendTask` の上限 0.1 秒の待ちが、負荷の高いマシンで先に抜けるか
- `SMBCreditWindowTests` の上限の無い yield の待ち 4 か所 (013 の決定の範囲)
- `testLocalRecursiveBatchGlobEntriesPreservesRelativePaths` が cwd の `tmp/` に作るものを、全部の経路で消すか
- `SMBeeFacadeTests` の 3 本 (送った frame の数だけを見る) が、別の command を送る退行を落とすか
- `SMBDownloadTests`・`SMBDirectoryTransferTests`・`SMBeeE2ETests` にある似た準備と後始末の、行ごとの差
- wire ログの行を読めないとき、wire-stress の E2E が赤にするか、0 件として通すか
- `testSMB302EncryptionKeyDerivationLabels` の最後の assert と、`testTimerCleanupAndTerminalizerTasksUseSessionExecutor` の最後の loop が、ほかの assert と重なるだけか

却下: 214・217・220 で「残す」「寄せない」と決めた群 (ハーネスの自己検査・`makeSession` の写し・仮想の時計・待ち手の型・一時ディレクトリの 3 行・echo の応答)、ソースの形を読むテスト (214)、入口が違うだけの対のテスト。

## CI の結果 (2026-12-23、3fc0e7c)

- [Test](https://github.com/jiikko/swift-smbee/actions/runs/51112673884)・[E2E](https://github.com/jiikko/swift-smbee/actions/runs/51112673617)・[Performance](https://github.com/jiikko/swift-smbee/actions/runs/51112673996)・[Issues](https://github.com/jiikko/swift-smbee/actions/runs/51112673585) がすべて成功。`macos-15` の unit は 1,449 本 (skip 34)、失敗 0
- Test は macOS の runner が割り当てられず (step 0 のまま cancelled)、割り当てられなかった job の再実行を重ねて 6 回目の attempt で全部通った。テストの失敗ではない
- 1 つ前の e7d6b36 の Test は SwiftLint analyzer の unused_import 1 件で赤になり、3fc0e7c で直した (0323)
- 修正をまとめて push した e7d6b36 の [Performance](https://github.com/jiikko/swift-smbee/actions/runs/51085914313) は、20 ペアの比較で regression gate PASS。throughput は read_stream +0.51% (95% CI −0.52〜+1.47%、Holm p=1.0)、write_stream −0.09% (−1.47〜+1.26%、p=1.0)。user CPU・system CPU・RSS も揺れの範囲。`copy` は測定に含まれない

## 担当の外で気づいたこと

- 単一ファイルの `smbcli get` / `put` が `--skip-existing`・`--continue-on-error` を受け取って使わない → [0324](0324-ux-single-file-get-put-ignore-skip-existing-and-overwrite.md)
- 却下: `cliFailureReport` の JSON の fallback に `exitCode` と `category` が無い。String と Int だけの構造の encode は失敗しないので、この分岐には届かない (195 で決めた)
- テストの後始末とコメントの 3 件 → [0323](0323-test-assertions-that-pass-when-broken-and-duplicated-helpers.md) の「直さないもの」
