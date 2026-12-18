# 295 (refactor): SMBSession の外の codec・crypto・transport・credit に残る写しと、2 つの transport の時間切れの食い違い

起票日: 2026-12-18

## 概要

288 の監査 (設計系) で最後に読んだ crypto・codec・transport・credit などのファイルで見つかった、`SMBSession` の外の写しをまとめる。どれも今は不具合を起こしていないが、
規則を 1 か所だけ直すと残りが知らせずに古いまま残る形になっている。1 つずつ単独で直せる。production の挙動を変えない寄せ (A〜G) と、意味を決める必要があるもの (H・I) に分ける。

## production の挙動を変えない寄せ (どのファイルも Sources/SMBee/。関数名で書く)

| 記号 | 写し | 場所 | 寄せ方 |
|---|---|---|---|
| A | tree スコープの credit の予約の前段 (token の照合 → `scopedReservationTokens` への登録と defer での削除 → 取り消しの検査) | `SMB2CreditWindow` の `reserve(charge:treeIdentity:…)`・`reserveUpTo(maximumCharge:treeIdentity:…)`・`reserveUpToWithBalance(…treeIdentity:…)` | private の 1 つの関数に。確定の前後は揃っていない。claim と accept の間のテストの hook は入口ごとに別 (`reserve` は `refundInterleavingHookForTesting`、`reserveUpToWithBalance` は `grantClaimedBeforeAcceptForTesting`)、`reservationAcquiredHookForTesting` は `reserve` では accept の後、ほかの 2 つでは accept の前に呼ばれる。`acceptGrant` を呼ぶ条件は `reserveUpToWithBalance` だけ `charge > 0` で、charge 0 (要求 0・待たない指定で claim しないとき) は `reserve` / `reserveUpTo` が CancellationError、`WithBalance` が `(0, balance)` を返す。production は 0 を渡さない (`effectiveCharge = max(1, …)`・`SMB2Credit.charge(forPayloadLength:)`) ので、差が出るのはテストだけ。寄せる前に、hook の順と charge 0 の結果をどれに揃えるかを決め、3 つの入口で「token を取り消してから grant が来る」ときに同じ結果 (CancellationError と返金 1 回) になるかをテストで固める |
| B | operation の lifecycle の subtree の数え方 (祖先を辿って lease と barrier の数を増減し、0 以下なら消す) | `SMBOperationLease.swift` の `transitionOperationLifecycle` の `.registerFacade` の付け替え・`.acquire`・`.release`・`.beginBarrier`・`.completeBarrier` | 増減を 1 つの関数にする。`SMBCleanupPreparationTests.testSourceShapeOperationLifecycleWritesStayInsideTransition` は、lifecycle の状態への書き込みが `transitionOperationLifecycle` の外に出たら落ちる不変条件の検査 (133) なので、緩めない。関数は `transitionOperationLifecycle` の中の入れ子の関数として置く (テストの範囲に入るので、テストを変えずに通る) |
| C | 回収の receipt を閉じる述語と slot を放す述語 | `SMBTransferSessionState.swift` の `SMBTransferRetiringSlotRelease` と `SMBTransferRetirementReceiptReadiness` | receipt の述語を「slot を放す述語 && slotReleased」にする。今の展開した形を文字列で固定しているテスト (`SMBUnsentRequestActivationTests`) と、`isReady` を 4 つの owner の引数で呼ぶテスト (`SMBTransferWindowTests.testTransferRetirementReceiptWaitsForSelectedPrecommitAndPacketOwners`) も直す |
| D | NTLM の AUTHENTICATE の配置 (security buffer 6 つ・flags・version) と version の bytes | `NTLM.swift` の `makeType3` と `makeAnonymousType3` (version の bytes は 3 か所) | 1 つの builder に寄せ、匿名かどうかの差だけを引数にする。2 つは KEY_EXCH の扱いが既に違う (181 の項 4。147 D1 に触るときに一緒に) |
| E | NEGOTIATE の request の snapshot (capabilities / securityMode) の組み立て | `SMBNegotiate.swift` の public の `encodeRequest(clientGuid:…)` (`SMBProbe` だけが使う) と `SMBClient.swift` の connect | 1 つの工場の関数にする。片方だけ変えると、`smbcli probe` が connect と違う能力を申告する |
| F | IOCTL の request の encoder と security の定数 | `SMB2ReadCodecs.swift` の `SMB2ValidateNegotiateInfo.encodeRequest` と `SMB2Ioctl.encodeRequest` (OutputOffset と、入力が空のときの詰め物が違う)・`infoTypeSecurity` などの定数 2 か所 | 定数は 1 か所に。encoder は、OutputOffset の違いが VALIDATE_NEGOTIATE に要るかを実サーバで確かめてから寄せる |
| G | POSIX の reader / writer の差し替え口だけが errno を結果と一緒に返さない (同じファイルの `POSIXSocketSyscalls` は一緒に返す規約) | `POSIXSocketTransport.swift` の `POSIXSocketWriter` / `POSIXSocketReader` | `POSIXSocketCallResult<Int>` を返す形に揃える (テストの `setPOSIXErrno` も) |

## 意味を決める必要があるもの

- **H. 確立した接続での kernel の ETIMEDOUT を、2 つの transport が別の error にする**。`POSIXSocketTransport` の `socketError` は EAGAIN / EWOULDBLOCK / ETIMEDOUT をまとめて `SMBTransportError.timedOut` にし、
  `NWConnectionTransport` の `ioError` は ECANCELED 以外の POSIX の error をすべて `.socketFailure` にする。同じ事象が POSIX では `SMBFailureKind.transportTimedOut`、NW では `.transportClosed` になる。
  再接続・再試行・CLI の終了コードは 2 つを同じ群で扱う。差が出るのは次の 3 つ: `isExpectedDuringCleanup` の警告、利用者が受ける error の文、
  `SMBClient.isAbandonedCallerError` (`.timedOut` を「呼び出し元が捨てた」として扱い、`awaitAbandonedFileIdUseOwners` が record の回収を待つ。受信の error は
  `failWire` がそのまま全部の待ちに渡すので、POSIX の ETIMEDOUT だけがこの経路に入る)。ほかに `bestEffortClose` の perf log の `timeout=` も分かれる。
  148 (done) は「接続を持ったままの send / receive の失敗は `socketFailure`」と決め、NW を POSIX と同じに読ませる意図で `ioError` を書いた (doc comment にもそう書いてある)。
  ETIMEDOUT が POSIX では `.timedOut` になることは見落としている。`SMBFailureKind` の doc (`.timedOut` は request か `SMBOperationDeadline` の時間切れ) と
  `docs/api-stability.md` の「established connection lost (`connectionClosed`, `socketFailure`) and an operation deadline (`timedOut`)」に照らすと、
  食い違っているのは POSIX の方。148 の決定に揃えるなら、POSIX は SO_RCVTIMEO の EAGAIN / EWOULDBLOCK だけを `.timedOut` にし、kernel の ETIMEDOUT を `socketFailure` にする。
  188 (done) の記録 (ETIMEDOUT / EAGAIN は `timedOut`) は 148 より前のもの。再現は macOS の unit でできる (`NWConnectionTransport.ioError` のテストは macOS でしか compile されない):
  `NWConnectionTransport.ioError(.posix(.ETIMEDOUT), …)` と、`POSIXReceiveReaderScript` に ETIMEDOUT を返させたものの `SMBFailureKind` を比べる
- **I. DFS の resolver が 1 hop の中で同じ path を何度も解析し、利用者の path の誤りを referral 先の誤りとして返す**。UNC を解析するのは `SMBClient.dfsTarget` (毎 hop)・
  `dfsShare(from:)` (`dfsReferral` の中、cache が当たらないとき)・`dfsRelativePath` (fallback の hop だけ) で、referral を辿る hop で 2 回、fallback の hop で最大 3 回になる。
  `dfsTarget` は `SMBDfsReferralTarget.parse` に転送するだけなので、形の悪い path では "DFS referral target must be in \\server\share form" が返る。
  hop ごとに UNC の path を 1 回だけ解析し、補助の関数を resolver 側へ移す (134 は規則を resolver に移したが、path の補助関数は `SMBClient` に残っている)。error の文が変わるので、`docs/api-stability.md` に書くかを決める

## 288 の中で直したもの

- commit「refactor: 監査で見つけた小さな写しと古いコメントを直す (issue 288)」: 冒頭のコメントが古かった `SMBLocalTransferHelpers.swift` の群の一覧、テスト用の sleeper を選ぶ処理が 2 か所にあり "exactly one place" と食い違っていた `SMBOperationDeadline`、
  同じ本文の `isBlocked` と `isReferenced` (`SMBOperationLease.swift`)、自動で作られる実装と同じ中身を手で書いていた `SMBTreeIdentity`・`SMBSessionIncarnationIdentity`・`SMBFacadeOwner` の `==` / `hash`

## 採らないもの

- `AESCCMCryptoExtras` が `AESCCM` / `AESCMAC` の CCM の組み立てと subkey の倍化を写していること: `AESCCMCryptoExtras` は Linux の CCM の性能のために足した backend (075)。
  CCM の 2 つの backend は `AESCCMBackendTests` が pyca の固定値で照合していて (CryptoExtras の部分は `#if canImport(CryptoExtras) && !canImport(CommonCrypto)` の中なので Linux でだけ走る。CI の `linux-build-test` / `linux-asan`)、
  CCM の組み立てを片方だけ直すとテストが止める。subkey の倍化 (`cmacSubkey` と `AESCMAC.dbl`) を同じ入力で比べるテストは無い (`SMBCryptoPrimitiveTests` の CMAC の照合は `AESCCMCryptoExtras` を通らない)。
  backend を互いに依存させないことを優先して寄せない。subkey の倍化を直すときは、2 つを同じ入力で比べるテストを先に足す

## 関連

- 288: この発見を出した監査の記録。121・293: `SMBSession` の中の写し
- 075・133・134・147・148・181・188 (done)

## 進捗

- [x] C: commit「refactor: 回収の receipt を閉じる述語を slot を放す述語の上に置く (issue 295)」。`SMBTransferRetirementReceiptReadiness` を消し、`canCloseRetirementReceipt` を `canReleaseRetiringSlot && slotReleased` にした。
  `SMBTransferWindowTests` のテストは、slot を放す述語が待つ持ち主 8 つと slot の解放のそれぞれを外して receipt が閉じないことを見る形に書き直した (変異 2 本で red: receipt の述語から `slotReleased` を外す / slot の述語から `!packetOwned` を外す)
- [x] B: commit「refactor: operation の lifecycle の subtree の数の増減を 1 つの関数に寄せる (issue 295)」。`transitionOperationLifecycle` の中の入れ子の関数 `adjustSubtree` にした (形の検査 `testSourceShapeOperationLifecycleWritesStayInsideTransition` は変えずに通る)。
  変異で red: 付け替えで古い祖先から lease の数を引く行を外す (`testReparentingFacadeMovesExistingLeaseAndBarrierCounts` が落ちる)
- [x] G: commit「refactor: POSIX の reader / writer の差し替え口も errno を結果と一緒に返す (issue 295)」。`POSIXSocketWriter` / `POSIXSocketReader` が `POSIXSocketCallResult<Int>` を返し、
  send / recv の EINTR の判定と `socketError` の errno は結果から読む。テストの fake は errno を結果で返し、`setPOSIXErrno` を消した。
  変異で red: send の EINTR の判定を大域の errno に戻す (`testPOSIXSocketTransportRetriesInterruptedWriter` ほか 1 本が落ちる)
- [x] E: commit「refactor: NEGOTIATE の request の申告を connect と probe で 1 つの工場に寄せる (issue 295)」。`SMBNegotiateRequestSnapshot.clientOffer(clientGuid:dialects:)` を足し、
  connect と公開の `encodeRequest(clientGuid:…)` の両方が使う。テスト `testProbeNegotiateRequestOffersWhatAConnectOffers` (変異で red: probe の能力だけを 0 にする)
- [x] F の定数: commit「refactor: QUERY_INFO と SET_INFO の security の定数を 1 か所に寄せる (issue 295)」。`SMB2SecurityInformation` (infoType・owner・group・dacl) に寄せ、
  `SMB2QueryInfo` と `SMB2SetInfo` の写しを消した。値は変わらない置き換えなので、新しいテストは足していない (既存の codec のテストが送る bytes を見る)
- [x] F の encoder (2026-12-18): commit「refactor: VALIDATE_NEGOTIATE の IOCTL の request を汎用の IOCTL の encoder で組む (issue 295 F)」。
  違いは OutputOffset だけだったので、`SMB2Ioctl.encodeRequest` に `outputOffset` を足し、VALIDATE_NEGOTIATE は 120 を渡す (送る bytes は同じなので実サーバの確認は要らない)。
  0 に揃えるかは smoke と Windows で確かめてから (宣言の直近のコメント)。変異で red: outputOffset を 0 にする
- [x] A の前段: commit「refactor: tree スコープの credit の予約の前段を 1 つの関数に寄せる (issue 295)」。token の照合・登録と defer での削除・取り消しの検査を
  `withScopedReservation` に寄せ、3 つの入口がそれを通る。前段は既存のテストで守られていなかった (二重登録の断り・defer・取り消しの検査を外す変異が 3 本とも緑) ので、
  テストを 2 本足した。前段の取り消しの検査だけを外す変異は緑のまま: `reserveCredits` が suspension を挟まずに同じ検査をするため (違いは window が失敗済みのときにどちらの error が先に出るかだけ)
- [x] A の後段 (2026-12-18): commit「refactor: tree スコープの credit の予約の受け取りを 3 つの入口で揃える (issue 295 A)」。`acceptScopedGrant` に寄せ、
  token の hook (claim と accept の間) → accept → `reservationAcquiredHookForTesting` の順にした。hook を accept の後に揃えたのは、session のテスト
  `testCleanupSoftRetirementKeepsRecordUntilCreditReservationSettles` が accept の後の保持を見ているため (前に揃えると落ちた)。charge 0 は何も claim しないので、どの入口も accept せずに返す。
  変異で red: accept を飛ばす・charge 0 の guard を外す・hook を accept の前に戻す
- [x] H (2026-12-18。ユーザー指示で fable に判断を聞いて決めた): 両方 `socketFailure` にした。POSIX の `socketError` は EAGAIN / EWOULDBLOCK だけを `timedOut` にし、
  確立した接続の ETIMEDOUT は `socketFailure("… errno 60")`。148 の決定 (接続を持ったままの send / receive の失敗は `socketFailure`) と api-stability の Error contract に揃えた。
  connect の ETIMEDOUT (`SMBConnectFailure.Reason.timedOut`) と EINTR の後の時間切れ (195) は変えない。commit「fix: POSIX の確立した接続の ETIMEDOUT を socketFailure にする (issue 295 H)」。
  テストは直す前に red (`timedOut` が返った)。Breaking changes に行を足した。
- [x] I (2026-12-18。fable に判断を聞いて決めた): `SMBDfsResolver` が hop の path を `SMBDfsUNCPath` で 1 回だけ解析し、endpoint と fallback の path をそこから取る。
  hop 0 (利用者の path) は "DFS path must be in \\server\share[\path] form" で、referral を聞く前に断る。"DFS referral target must be…" はサーバが返した path (hop 1 以降) だけで、
  文は `SMBDfsReferralTarget.referralTargetForm` 1 つ。`SMBClient.dfsTarget` / `dfsRelativePath` は消した (`dfsReferral` の `dfsShare` は残す)。
  commit「fix: DFS の hop の path を 1 回だけ解析し、利用者の path の誤りを利用者の誤りとして返す (issue 295 I)」。テストは直す前に red。文言だけの変更なので Breaking changes の行は足さない。
- [x] D (2026-12-18): commit「refactor: NTLM の AUTHENTICATE の配置と VERSION の bytes を 1 つの builder と定数に寄せる (issue 295 D)」。
  送る bytes は変えず、匿名かどうかの差 (flags・中身) は呼び出し元に残した。147 D1 (資格情報の種別) と 181 の項 4 (KEY_EXCH) は扱っていない (flags を決める側の話で、配置とは独立)。
  変異で red: MIC を予約するときの payload の始まりを 72 にする・VERSION の bytes を変える

## D・F・A の後段の反証レビュー (2026-12-18、opus 2 体、読み取りだけ)

- 観点 1 (A の後段の状態遷移): P1・P2 なし。hook が nil の production では claim と accept の間の中断点は前と同じ。charge 0 は production から届かない
  (`max(1, …)`、`reserveTransferCredit` は待たないとき token を作らない)。返金の二重・漏れも作れなかった。
- 観点 2 (D・F の bytes の同値と 292): bytes と投げる error の順は前と同じで、P1 なし。直した P2 が 2 つ:
  - AUTHENTICATE の VERSION の bytes を固定するテストが無かった (Type1 だけ)。匿名の Type3 のテストに 64..<72 を足した (変異: builder の VERSION だけを変えると red)。
  - 汎用の IOCTL の OutputOffset (と 0 の欄) を固定するテストが無く、引数の初期値を 120 にしても緑だった。`testSMB2IoctlPipeTransceiveRequestEncodesInputBuffer` に足した (その変異で red)。
- 記録だけの P3:
  - `testCancelAfterGrantBeforeAcknowledgementRefundsExactlyOnce` は fast path の claim だけを通る (`initialCredits: 1`)。waiter が resume されて claim する経路で `acceptScopedGrant` を飛ばす退行は見えない。この commit はその経路を変えていない。
  - `encodeAuthenticate` の 6 つの欄は `precondition` で守る (呼び出し元は 2 つとも配列のリテラル)。
