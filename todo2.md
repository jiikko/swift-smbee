# todo2: current Linux/macOS smbclient backlog

この文書は、SMBee を **Linux / macOS で使う smbclient 相当の SMB2/3 クライアント**として育てるための、現在の未解決 backlog である。

この文書を現在の実装・互換性 backlog の正本とする。完了済みの旧要約は [`issues/done/todo.md`](issues/done/todo.md) に保存し、詳細な調査ログや履歴は issue / commit / docs に寄せる。

## 監査時点

- 最終更新: 2026-07-30
- 対象 branch: `master`
- 対象 commit: `096fc4b22813a1a6e89d862d88457b449b0e1bcb`
- 正本仕様:
  - MS-SMB2: SMB2/3 command、dialect、signing/encryption、credit、durable handle、CHANGE_NOTIFY
  - MS-FSCC: file info / filesystem info / FSCTL / reparse point / security descriptor
  - MS-NLMP: NTLM / NTLMv2
  - MS-SPNG: SPNEGO
  - MS-DFSC: DFS referral
  - MS-SRVS / MS-RPCE / MS-DTYP / MS-ERREF: share enum、DCE/RPC、SID/FILETIME、NTSTATUS

## 状態ラベル

- `implemented`: 実装済み。unit または E2E の証拠がある。
- `implemented-but-underverified`: 実装済みだが、実サーバ・CI・互換 matrix の裏取りが足りない。
- `partial`: 一部実装済み。smbclient として期待される挙動にはまだ足りない。
- `missing`: 実装がない、または public API / CLI として露出していない。
- `explicitly-unsupported`: 現時点では対応しない。README / docs に制限として明記する。

## 現在の active backlog 要約

| 優先度 | 項目 | 現在の残作業 |
|---|---|---|
| P0 | compatibility matrix | Windows SMB Server、NAS、macOS SMBXのrepresentative smokeを記録する。 |
| P1 | offload copychunk | Samba 4.19 では E2E で確認済み (issue 320)。macOS SMBX / Windows / NAS で実経路を確認する。 |
| P1 | prefix read の往復削減 続き（issue 067 B/C/D） | B: CREATE+READ+CLOSE の compound（3→1 往復の本命）、C: READ パイプライン、D: 同時 open handle 上限。実測レイテンシと consumer 実害を見てから着手判断。 |
| P1 | Kerberos / GSS | 0.1では非対応。将来実装する場合はauth backend、SPNEGO、session key、実サーバ検証が必要。 |
| P1 | durable / persistent handle | 現在は非対応。実装する場合は切断・復旧state machineと実サーバE2Eが必要。 |
| ✅ | Linux AES-CCM throughput（issue 075） | 2026-10-01: Linux の nonce 11 byte を swift-crypto の公開 API（AES.CMAC + AES.GCM + AES.permute）で組み立て、micro-bench 約 15 倍、実転送 64 MiB read 15.1 → 136.3 MiB/s（CPU 律速から外れた）。4 GiB 全読は手元 Linux arm64 で約 38 秒。CI への全読の復活は未決（毎回 ~4.3 GB の転送が増える）。 |
| P3 | fd close race の残リスク（issue 073） | 2026-08-01 に `timeout==nil` connect の未解決経路を nonblocking connect + 100ms poll heartbeat で解消。残りは getaddrinfo の停止不能・send/recv の shutdown wake 依存・将来 parallel connect 時の (generation,fd)。 |
| P2 | 実サーバ固有機能 | Unicode、share/volume、ACL/SID、reparse、sparse、deadline、keepalive、lockをmatrixで確認する。 |
| P3 | WRITE 競合時の prefix read 遅延（issue 068 で切り分け済み） | 2026-12-24 に release build で測り直すと、p50 +20〜43 ms で実害 gate（+16.7ms）を超えた。増分の約 3 分の 2 はサーバの応答待ち、約 4 分の 1 は client の中。対応は未定（068 の追記）。2026-08-01 の測定では p50 +10 ms 前後で gate 未達、増分は全てサーバの応答待ちだった。consumer 実害が出たら CREDIT_FIFO_HOL_READ_TIMING を実環境で再実行。 |
| P3 | optional protocol surface | compression、multichannel、QUIC、RDMA、SMB1、POSIX extensions等は明示的非対応を維持する。 |

## 既にカバーしている範囲

ここは再実装しない。追加作業がある場合も「互換確認」「API安定化」「CI昇格」として扱う。

| 領域 | 状態 | メモ |
|---|---|---|
| direct TCP 445 transport | implemented | direct TCP 445 + 4 byte length framing。SMB1 / NetBIOS は出さない。 |
| SMB 3.0 / 3.0.2 / 3.1.1 authenticated dialect | implemented | authenticated path は SMB 3.x only。SMB 2.0.2 / 2.1 は probe-only。 |
| NTLMv2 password auth | implemented | MIC、KEY_EXCH、NT hash 派生あり。 |
| NT hash credential | implemented | `SMBCredential(username:ntHash:domain:)`、CLI `--nt-hash` / `SMB_NT_HASH`。 |
| anonymous / guest auth | implemented | `SMBCredential.anonymous`、CLI `--anonymous` / `--guest`。 |
| SPNEGO NTLM wrapping | implemented | NTLM OID 前提。Kerberos mech は未実装。 |
| SMB 3.0.2 signing/encryption | implemented | AES-CMAC / AES-128-CCM。Samba encrypted-required E2E + macOS SMBX smoke 記録あり。 |
| SMB 3.1.1 signing/encryption | implemented-but-underverified | AES-CMAC / AES-128-GCM (GMAC は提示しない。issue 311)。Samba 3.1.1 signing/encrypted profile は green。Windows/NAS 実サーバ smoke は未実施。 |
| 基本 SMB operations | implemented | NEGOTIATE / SESSION_SETUP / TREE_CONNECT / CREATE / CLOSE / FLUSH / READ / WRITE / QUERY_DIRECTORY / QUERY_INFO / SET_INFO / IOCTL / CHANGE_NOTIFY / TREE_DISCONNECT / LOGOFF。 |
| ls / stat / cat / range read / streaming read | implemented | `SMBee.list` / `stat` / `read` / `withReadStream`、`smbcli ls/stat/cat`。 |
| put / get / mkdir / mv / rm / cp | implemented | `SMBee.upload` / `download` / `makeDirectory` / `rename` / `delete` / `copy`、CLI サブコマンド。 |
| recursive get / put / cp / rm | implemented | `continueOnError` / `skipExisting` / `dryRun` / resume / verify / include-exclude / per-file-timeout あり。 |
| share discovery | implemented-but-underverified | IPC$ + SRVSVC `NetrShareEnum`。Samba では実測済み。macOS SMBX / Windows / NAS smoke が残る。 |
| volume / filesystem info | implemented-but-underverified | `SMBee.volumeInfo` / `smbcli df`。Samba E2E 済み。macOS SMBX / Windows / NAS smoke が残る。 |
| path validation | implemented-but-underverified | `SMBPath` / `SMBShareName` で validation 済み。Samba の decomposed Unicode path E2E 済み。macOS SMBX / Windows / NAS の実測が残る。 |
| metadata read/write | implemented | file attributes、creation/access/modified/change time、`SMBFileMetadataUpdate`、`updateMetadata`。 |
| security descriptor read / DACL / owner / group write | implemented-but-underverified | `securityInfo` / `setSecurityInfo` / `smbcli acl` / `smbcli setacl`。SACL は scope 外。AD / Samba AD 実測が残る。 |
| SID name resolution | implemented-but-underverified | well-known SID table + LSARPC `LsarLookupSids`。AD / Samba AD 実測と issue 整理が残る。 |
| change notification | implemented-but-underverified | `withChangeNotifications(autoReconnect:)` / `smbcli watch --json --reconnect`。Samba E2E + reconnect unit あり。Windows/NAS 実測が残る。 |
| DFS referral metadata | implemented-but-underverified | `SMBee.dfsReferral` / `smbcli dfs`、multi-hop `resolveDFS` / `connectFollowingDFS` / `listFollowingDFS` / `readFollowingDFS`。loop detection、credential-scoped / bounded TTL cache、suffix rewrite は unit + Samba msdfs E2E 済み。Windows DFS 実測が残る。 |
| reparse target resolution | implemented-but-underverified | `readlink` で symlink / mount point / LX symlink target decode。DFS/NFS reparse data は opaque。Samba 4.22 の実reparse E2E済み。Windows / macOS SMBX smokeが残る。 |
| byte-level resume / transfer verification | implemented | single-file get/put resume、recursive verify size/hash、SHA-256 read-back 実装済み。 |
| sparse file operations | implemented-but-underverified | FSCTL_SET_SPARSE / SET_ZERO_DATA / QUERY_ALLOCATED_RANGES と `smbcli sparse`、allocation size stat 表示、Samba FSCTL E2E は実装済み。通常 transfer は logical-content policy で、hole topology preservation は未対応。 |
| ECHO / keepalive | implemented-but-underverified | `echo` / `smbcli ping` / opt-in keepalive と session invalidation policy は実装・unit test 済み。Windows / NAS smoke が残る。 |
| SMB CANCEL / shared-session READ cancellation | implemented-but-underverified | watch / READ / IOCTL 等の通常 transaction cancellation で SMB2 CANCEL を送る。送信中 task を cancel せず response を drain する修正は blocking-send unit、PR/push必須のSamba cancel-storm E2E、実 NAS の確認で固定済み。Windows / 他 NAS matrix は残る。 |
| byte-range lock | implemented-but-underverified | library API `SMBClientSession.withFileLock` と `smbcli lock`。Windows 実測は matrix 側。 |

## P0: 0.1.0 前の release blocker

2026-07-30 時点で、repo とローカル Apple Container の Samba だけで完結する主要な 0.1 機能実装は完了している。残るのは実 Windows / NAS / macOS SMBX または offload-capable server を必要とする互換検証。Windows 対応は pending とする。`explicitly-unsupported` の項目は 0.1 の実装残件には数えない。

### P0-0. scheduled Large-file E2E（クローズ: workflow 廃止・全読検証は issue 075 へ deferred）

状態: `closed`（2026-07-30。境界横断検証のみ PR/push E2E に置換。offset 0 からの通読・
累積 byte count の UInt32.max 超過・実 EOF 到達の検証は CI から外れ、issue 075 で追跡）

- fixture 作成回帰は commit `febd147` で修正したが、その後の run
  [30509016532](https://github.com/jiikko/swift-smbee/actions/runs/30509016532) で
  Linux pure-Swift AES-CCM fallback の実効 throughput が約 0.30 MiB/s（27 分で約 487 MiB）と
  実測され、4GiB 全読は外挿で約 3.8 時間。30 分の job timeout に収まらず、週次 4 時間級の
  runner 占有は scheduled E2E として非現実的と判断した。
- 対応: scheduled `Large-file E2E` workflow を廃止し、PR/push E2E の
  `testReadRangesAround4GiBBoundary` に `UInt32.max − 64KiB` から 2MiB の境界横断
  streaming read を追加して置換した。全読テスト
  `testReadStreamCountsFileLargerThan4GiB` は `SMBEE_E2E_LARGE=1` gate で温存。
- CCM throughput の高速化と scheduled 全読 E2E の復活判断は
  `issues/done/075-perf-linux-aes-ccm-pure-swift-throughput.md` で追跡する。

### P0-1. 互換 matrix を実サーバで埋める

状態: `partial` / `implemented-but-underverified`

Windows SMB Server 対応: **pending**（実サーバ smoke 環境待ち）。現時点では Windows クライアント対応を意味せず、Linux/macOS client からの server interoperability を確認する作業を指す。

現状:

- Samba は CI / compat workflow でかなり確認済み。
- macOS SMBX は 3.0.2 の基本 smoke 記録あり。
- Windows SMB Server / Windows Pro / Synology / QNAP / 古い Samba 系 NAS は未実測。
- `docs/compatibility-matrix.md` と `bin/e2e/smoke-real-server.sh` は追加済み。
- real-server smoke は representative file operation に加えて ECHO、byte-range lock、
  CHANGE_NOTIFY の実イベントを一括検証する。
- `SMBEE_SMOKE_REPORT` を指定すると、pass/fail、失敗step、client/server metadata、
  NEGOTIATE JSONをpasswordなしのMarkdown証跡として保存できる。
- SMBee を `smbclient` 相当と名乗る前に、Samba green だけでは不足。

やること:

- `docs/compatibility-matrix.md` に次を埋める:
  - Linux client -> Samba
  - Linux client -> Windows SMB Server
  - Linux client -> Synology/QNAP/古い Samba 系 NAS
  - macOS client -> macOS SMBX
  - macOS client -> Samba
  - macOS client -> Windows SMB Server
- 各対象で次を記録する:
  - OS / Samba / Windows / NAS firmware version
  - negotiated dialect
  - signing required / signing algorithm
  - encryption required / cipher
  - auth method: password / NT hash / anonymous / Kerberos if implemented
  - path encoding / Unicode normalization behavior
  - file / directory / ACL / metadata / recursive transfer / share discovery / watch / sparse / lock の可否

完了条件:

- `smbcli probe/shares/ls/stat/cat/get/put/mkdir/mv/cp/rm/df/acl/watch` の representative smoke が、少なくとも Samba / macOS SMBX / Windows SMB Server で通る。
- Windows / NAS で失敗する項目は `known-issues` として matrix に残す。

### P0-2. API stability / packaging

状態: `implemented`

現状:

- SwiftPM library と CLI は動く。
- 0.1 public API freeze、通常のsource compatibility、Sendable / actor isolation、public error taxonomy、cooperative cancellation / timeout semanticsを`docs/api-stability.md`に固定済み。
- `SMBCredential.password`の段階的deprecation planはissue 063、DocC catalogとpublic-import compile examplesは追加済み。
- pre-1.0 / 1.0 の source・binary artifact 配布方針は本 backlog の対象外。
- tag は打たない。利用者が手を入れる必要のある変更は、`docs/api-stability.md`の「Breaking changes」の表に issue と日付で書く (issue 244)。

残: なし。

完了条件:

- `0.1.0` 用の public API freeze noteがREADME / docsにあり、public-import regressionで主要contractをcompileできる。
- credential breaking change予定がissue化され、consumer向けmigration順序を説明できる。

## P1: smbclient として実装すべき中核残件

### P1-1. SMB2 credit accounting / multi-credit large IO E2E

状態: `implemented`（実サーバ固有の offload 経路は compatibility matrix で継続検証）

更新: SMB 3.1.1 encrypted の 2MiB+ READ/WRITE と multi-credit WRITE は push CI E2E で検証済み。copychunk 実測と性能回帰監視は継続検証へ移した。

現状:

- READ/WRITE の CreditCharge / CreditRequest、response grant tracking、credit-aware chunk planner は実装済み。
- `SMB2CreditWindow` actor と messageId keyed demux は実装済み。
- multi-credit READ/WRITE で messageId が CreditCharge 分進まないバグは修正済み。
- local read/write chunk cap は 1 MiB へ引き上げ済み。
- PR/push には 4GiB 境界 range-read E2E（境界前後の点読み + `UInt32.max − 64KiB` から 2MiB の境界横断 streaming read）がある。週次の 4GiB 全読 workflow は Linux pure-Swift CCM の throughput（issue 075、外挿約 3.8 時間）が現実的な job 時間に収まらないため廃止した（P0-0 参照）。 issue 075 の高速化（2026-10-01）後は手元 Linux arm64 で約 38 秒で、CI への復活は未決。
- SMB 3.1.1 encrypted session の 2MiB+ READ/WRITE は push CI E2E で検証済み（1MiB 境界超過の multi-credit WRITE を含む）。

継続検証:

- Samba 以外の server で copychunk 実経路を compatibility matrix に記録する。Samba の実経路は E2E、非対応サーバでの read/write fallback は unit だけでカバーしている (issue 320)。
- throughput regression は command count / byte count / chunk countに加え、pushごとにcurrentと直前の
  successful masterを同一runner上で実行順AB/BAを交互に20ペア測定する。中央値とspreadに加えて、paired geometric
  effect、bootstrap 95% CI、sign-flip permutation testのHolm補正p値を照合する。read/write throughput
  -15%、user CPU +25%、process RSS +20%を超え、補正後p<0.05の退行はPerformance jobを失敗させる。
  比較不能時はskip理由をsummaryへ出す。

完了条件:

- large transfer で credit 不足・不正 CreditCharge が出ない。
- SMB 3.1.1 encrypted session の large READ/WRITE が安定する。

### P1-2. multi-share / multi-tree session model

状態: `implemented`（scoped tree API を採用）

更新: `SMBClientSession.listShares()` と `SMBClientTreeSession.listShares()` を追加し、IPC$ share discovery を同一認証 session の scoped tree として実行できるようにした。`withTree(share:)` で public / 別 share も同一 session 上で扱え、child tree tracking と session close 時の全 tree 切断にも対応した。DFS referral は scoped DFS-root tree 上で実行する。

現状:

- `SMBClientSession.withTree(share:)` と `SMBClientTreeSession` は実装済み。
- 同じ authenticated session 上で追加 TREE_CONNECT し、closure 終了時に tree 単位で disconnect できる。
- share discovery は scoped IPC$ tree、DFS referral は scoped DFS-root tree を使用する。
- full `SMBServerSession` / `SMBTreeSession` 型分離は未実装（現 API の scoped tree で要件を満たす）。

判断:

- 0.1 API は既存の `SMBClientSession` / `SMBClientTreeSession` と scoped `withTree` を採用する。full server/tree 型分離は必須残件にしない。
- IPC$ / data share / DFS helper の `withTree` 統合と、tree/session 単位の graceful teardown は実装・unit coverage 済み。

完了条件:

- 同じ session 上で `IPC$` + `public` + 別 share を扱える。
- session close 時に全 tree を best-effort disconnect する。

### P1-3. DFS referral の実サーバ E2E と auto-follow

状態: `implemented-but-underverified`（Windows DFSのみpending）

現状:

- `SMBee.dfsReferral` / `smbcli dfs` はある。
- Samba msdfs link の実 wire E2E を push CI と Apple Container ローカル E2E で確認した。
- `resolveDFS` / `connectFollowingDFS` / `listFollowingDFS` / `readFollowingDFS` は target 再接続、multi-hop、loop detection、credential-scoped / bounded TTL cache、path suffix rewrite を行う。`connectFollowingDFS` は session と最終 relative path を `SMBDfsConnection` で返す。Samba chain link の list/read E2E 済み。

完了条件:

- Samba msdfs で referral metadata と chain link の read が実 wire で通る。
- Windows DFS は compatibility matrix の pending として実測する。

### P1-4. Kerberos / GSS / SPNEGO(Kerberos mech)

状態: `explicitly-unsupported`（0.1。将来roadmap）

現状:

- 現在は NTLMv2 / NT hash / anonymous が中心。
- SPNEGO は NTLM OID 前提。
- `SMBAuthenticator` のような auth backend 抽象化は未実装。
- CLIにKerberos auth modeはなく、未対応modeが暗黙にNTLMへfallbackする経路はない。README limitationを0.1の契約とする。

Linux/macOS smbclient として必要な理由:

- Active Directory / enterprise NAS / macOS Finder 相当認証では Kerberos / GSS が必要になる場面がある。
- Kerberos 非対応のままでもよいが、その場合は README limitations と runtime error を明確にする。

やること:

- `SMBAuthenticator` protocol を設計する。
- NTLM backend を既存実装から切り出す。
- GSS backend を別実装にする:
  - macOS: GSS.framework / Security.framework
  - Linux: GSSAPI / krb5。SwiftPM optional feature または別 target にする。
- SPNEGO mech list を NTLM only から NTLM / Kerberos 切替へ拡張する。
- GSS token exchange 後に SMB signing/encryption 用 session key material を得られるか検証する。
- AD / Samba AD / macOS SMBX で実測する。

完了条件:

- `smbcli --kerberos` または同等の auth mode で `SESSION_SETUP` が通る。
- Kerberos session でも signing/encryption が動く。
- 失敗時は NTLM fallback するか、明示エラーにするかを documented policy にする。

### P1-5. durable handle / persistent handle / reconnect policy

状態: `explicitly-unsupported`

判断:

- durable / persistent handle は、接続断をまたいで file handle を復元する状態機械であり、実サーバでの切断シミュレーション E2E なしには検証しきれない大タスク。
- 現時点では **明示的に unsupported** とする。
- CREATE は durable / lease / oplock context を送らない。
- README / docs/coverage.md の limitations に載せる。

完了条件:

- 非対応のままなら、README / docs/coverage.md / runtime limitation に載る。
- 対応するなら、transfer 中の接続断 simulation で再開できる。

### P1-6. macOS metadata / resource fork / alternate data stream policy

状態: `implemented`（data fork only policy を固定）

現状:

- named stream / alternate data stream / resource fork を扱う public API はない。
- 通常の data fork と基本 metadata が中心。

Linux/macOS smbclient として必要な理由:

- macOS の Finder 相当コピーでは、拡張属性・resource fork・Finder info が問題になる。
- CLI copy として「data fork だけコピー」なのか「macOS metadata も保つ」のかを明示しないと事故る。

方針:

- SMBee core と CLI の get/put/mget/mput は **data fork only**。resource fork、Finder metadata、extended attributes、SMB alternate data streams は保存・列挙しない。
- Finder 相当コピーは保証しない。named stream API / xattr mapping は将来の明示的な opt-in 機能として扱う。
- 通常 transfer の byte content 回帰は unit と Samba CLI smoke でカバー済み。resource fork / ADS の実サーバ matrix は API を追加するまで対象外。
- 将来実装する場合:
  - named stream enumeration / read / write を調査する。
  - macOS resource fork / AFP_AfpInfo 相当の互換性を実測する。

完了条件:

- README limitations に data fork only か metadata preservation 対応かを明記する。
- 対応するなら macOS SMBX と Samba fruit module で smoke を通す。

## P2: 実用性・管理系 smbclient として欲しい残件

### P2-1. path handling / Unicode normalization smoke

状態: `implemented-but-underverified`

現状:

- CLI URL parser と public API の validation は `SMBPath` / `SMBShareName` に寄せた。
- `.` / `..` / decoded separator / 空 share などは拒否する。

残:

- macOS Finder / Samba / Windows / NAS で Unicode normalization 差を実測する。
- matrix に path encoding / normalization の観測結果を残す。
- `bin/e2e/smoke-real-server.sh` は decomposed Unicode 名の put/cat/list を実行し、
  spelling が保存されたか normalized / escaped されたかを Markdown report に記録する。

### P2-2. share discovery / volume / metadata / ACL の実サーバ smoke

状態: `implemented-but-underverified`

残:

- SRVSVC share discovery の macOS SMBX / Windows / NAS smoke。
- volume info の macOS SMBX / Windows / NAS smoke。
- ACL / owner / group / SID lookup の AD / Samba AD 実測。
- Samba POSIX backend の正規化差分を docs に残す。
- real-server smoke は `shares`、`df --json`、`stat --json`、`acl --resolve-sids --json`
  を必須検証し、filesystem 名・allocation size・DACL/SID 解決経路を一括確認する。

### P2-3. reparse / readlink 実サーバ smoke

状態: `implemented-but-underverified`

残:

- Windows、macOS SMBX で `smbcli readlink` smoke を取る。通常の POSIX symlink を透過 follow する構成はこの検証の代替にならない。

済:

- Samba 4.22 専用profileで、SMB経由の`FSCTL_SET_REPARSE_POINT`によりrelative symlink reparse fixtureを作成し、`stat` / `FSCTL_GET_REPARSE_POINT` (`readlink`) をPR/push必須E2Eで検証した。
- 同じSamba 4.22 profileをローカル`make smoke`のpre-push gateにも組み込み、CIへpushする前に実reparse回帰を検出する。
- recursive operationはtargetをfollowしない。copyはreparse entryをskipし、deleteは`FILE_OPEN_REPARSE_POINT`でlink自体を削除する。外部targetが残ることも同じ実サーバE2Eで固定済み。

### P2-4. sparse file preservation / allocation size

状態: `implemented-but-underverified`（logical-content policy を固定）

現状:

- `FSCTL_SET_SPARSE` / `FSCTL_SET_ZERO_DATA` / `FSCTL_QUERY_ALLOCATED_RANGES` は実装済み。
- `smbcli sparse` はある。

残:

- `SMBFileStat.allocationSize` と `stat --json` の `allocationSize` は実装済み。実サーバごとの差異確認は残る。
- 通常の get/put/copy は file size と byte content を保証する **logical-content policy** とする。ローカル APFS 等の hole topology と SMB server の allocation topology は API 契約に含めない。これにより、sparse 非対応 filesystem / SMB server でも転送結果の内容が一貫する。
- hole topology を意図して操作する利用者は `setSparse` / `zeroRange` / `allocatedRanges`（CLI は `smbcli sparse`）を明示的に使う。自動 preservation は未対応として README limitation に残す。
- 実サーバごとの allocation size / allocated ranges の差異確認は継続する。
- real-server smoke は `allocationSize` の存在を必須確認し、SET_SPARSE /
  QUERY_ALLOCATED_RANGES は filesystem 非対応を許容する capability probe として
  Markdown report に supported / unsupported を記録する。

### P2-5. operation-level deadline の public API 方針

状態: `implemented-but-underverified`

現状:

- socket-level `timeout` は配線済み。
- CLI は `--operation-timeout` と recursive transfer の `--per-file-timeout` を持つ。

- `SMBee.read(...)`、単一/再帰 upload、recursive download/copy/delete の credential / credential-provider overload に `operationTimeout` を公開済み。provider 版は `operationTimeout` 明示overloadと旧非escaping overloadを分け、ソース互換性を維持する。
- `operationTimeout` は credential provider・接続・再帰 traversal を含む操作全体、`perFileTimeout` は再帰転送の各ファイル、`timeout` は socket send/receive に適用する。
- deadline 超過の error taxonomy は `SMBTransportError.timedOut` に固定。deadline は cooperative な client-side cancellation で、operation task の終了を待つため指定時間を超えて返る場合がある。完了済みの local / remote side effect は rollback しない。
- unit で provider 解決中と認証後 blocking receive の deadline（単一 / 再帰 upload を含む）、Samba E2E で再帰操作の成功経路と delete 後の不存在をカバーする。
- Windows / NAS の blocking receive cancellation 実測は pending。

### P2-6. keepalive と reconnect policy の統合

状態: `implemented-but-underverified`（invalidation policy を固定）

現状:

- `SMBClientSession.echo()` / `SMBee.echo(...)` / `smbcli ping` はある。
- `SMBClientSession.startKeepAlive(interval:)` / `stopKeepAlive()` はある。

残:

- keepalive は ECHO 失敗時に transport を閉じて session を invalid にする。透過的な reconnect / handle replay は行わない。次の操作が reconnect した後は新しい接続で ECHO を続ける (issue 172)。
- watch の再接続は `withChangeNotifications(autoReconnect:)` / `smbcli watch --reconnect` に限定する。keepalive は watch の resubscribe を行わない。
- Windows / NAS での ECHO failure と invalidation の matrix は残る。

### P2-7. CLI surface follow-up

状態: `implemented-but-underverified`（byte-range lock / batch dry-run / JSON surface は実装済み）

残:

- byte-range lock CLI (`smbcli lock`) は実装済み。実サーバ matrix での CLI smoke は残る。
- `mget` / `mput` は非対話で使えるよう確認 prompt を設けず、`--dry-run` を明示的な確認手段とする。`--json` は item action と summary の NDJSON を出力する。unit + Samba CLI smoke で回帰をカバー済み。
- JSON / NDJSONの0.x互換ルールとschema変更checklistは`docs/smbcli-json.md`に固定済み。既存key/type/orderは維持し、additiveなoptional keyを許可する。

## P3: optional / advanced / 明示的に後回し

### P3-1. SMB compression

状態: `explicitly-unsupported`（0.1）

SMB 3.1.1 compression は未実装。WAN 越しや大ファイル転送では有効な場合があるが、ローカル NAS / obaket MVP では後回し。

完了条件:

- NEGOTIATE compression capabilities を実装するか、unsupported と明記する。

### P3-2. SMB multichannel

状態: `explicitly-unsupported`（0.1）

複数 NIC / Wi-Fi + Ethernet / 高速 NAS で効くが、実装規模が大きい。Linux/macOS userspace client としては optional。

完了条件:

- unsupported と明記する。
- 対応する場合は channel binding / session binding / credit handling を再設計する。

### P3-3. SMB over QUIC

状態: `explicitly-unsupported`（0.1）

Windows 系の新しい構成向け。Linux/macOS の汎用 smbclient MVP では scope 外。

完了条件:

- unsupported と明記する。

### P3-4. SMB Direct / RDMA

状態: `explicitly-unsupported`

userspace Swift SMB client の範囲外。

### P3-5. printer / print share support

状態: `explicitly-unsupported`

MS-SMB2 は file / print resource sharing を含むが、SMBee の用途は file browser / object storage backend。printer share は scope 外。

### P3-6. SMB1 / NetBIOS session service / port 139

状態: `explicitly-unsupported`

SMB1 / CIFS は scope 外。transport は direct TCP 445 のみ。

### P3-7. POSIX / UNIX extensions

状態: `explicitly-unsupported`（0.1）

Linux client としては mode/uid/gid/symlink/xattr の期待が出るが、SMB2/3 標準互換との境界が難しい。まず metadata/resource fork/ADS policy を決めた後に扱う。

### P3-8. quotas / named streams / extended attributes

状態: `explicitly-unsupported`（0.1）

file browser / backup / macOS metadata preservation を本格的にやるなら必要。MVP では data fork only として明示する方が安全。

## stale note cleanup

下記は古い未実装記述が残りやすいので、現在の扱いを固定する。

- SMB 3.1.1 CMAC/GCM: 実装済み (GMAC の署名は実装を残して提示しない。issue 311)。Samba E2E green。残件は Windows/NAS smoke。
- CHANGE_NOTIFY reconnect: 実装済み。残件は実サーバ互換 matrix。
- SID lookup: LSARPC lookup 実装済み。残件は AD / Samba AD 実測と issue 更新。
- owner/group write: 実装済み。SACL は scope 外。
- byte-level resume / verify: 実装済み。sparse transfer は logical-content policy を採用し、allocation topology は保持しない。
- operation timeout: CLI と `SMBee.read(...)`、upload、recursive download/upload/copy/delete に実装済み。残件は Windows / NAS の cancellation 実測。
- durable handle: 現時点では unsupported として明記する。
- shared-session READ cancel: 送信中 task を cancel せず response を drain する修正済み。blocking-send unit / Samba E2E / 実 NAS 確認あり。Windows / 他 NAS の互換確認は残る。
- prefix read (issue 067 A): 実装済み。`SMBClientSession.readPrefix` / `withPrefixReadStream`。QUERY_INFO を出さず 3 コマンド。static facade 未公開。B/C/D は未着手。
- POSIX transport 並列 send: issue 072 で送信 executor による frame 直列化を実装済み（並列 send の byte 交錯がスクロール中セッション断の根因だった）。既定 transport は全プラットフォームで POSIX。
- fd close race (issue 073): descriptor lease で physical close を drain 後に遅延、実装済み。`timeout==nil` connect 未復帰の未解決経路が残る。
- wire 診断 (issue 069/074): `SMBEE_PERF=1` で session ID 付き `[wire]` イベント。credit 待ちは実 waiter ベース (2026-07-30 修正)。
- credit FIFO HoL (issue 068): 2026-08-01 done。実 waiter 診断 + request ts_ns で再計測し、credit HoL 未観測・遅延はサーバ応答待ちと確定（issues/done/068）。FIFO 意味論は unit で決定論固定済み。

## README に書くべき limitations

`smbclient` として過大に見せないため、README には次を明記する。

- SMB 3.x only。SMB 2.1 authenticated fallback は非対応。SMB 2.1 は probe-only。
- Kerberos / GSS は未対応。現状は NTLMv2 / NT hash / anonymous。
- Windows SMB Server / NAS は smoke 未完了。
- durable / persistent handle は未対応。lease / oplock は要求しない。byte-range lock は library API / CLI ともに実装済み。
- DFS referral は multi-hop auto-follow、loop detection、TTL cache、path suffix rewrite と Samba msdfs E2E まで実装済み。Windows DFS は matrix pending。
- symlink / mount point / LX symlink は `readlink` で target 解決可。DFS/NFS reparse data は opaque。
- byte-level resume と `--verify size|hash` は対応済み。
- sparse FSCTL と allocation size 表示は対応済み。通常 transfer は logical-content policy、hole topology preservation は未対応。
- macOS resource fork / xattr / named stream preservation は data fork only policy により対象外。
- SMB1 / NetBIOS / port 139 / printer / RDMA / QUIC / multichannel / compression は未対応。

## 推奨実装順

1. P0-1 compatibility matrix の実サーバ結果埋め。Windows は環境待ち pending、NAS / macOS SMBX は継続実測。
2. offload-capable server の copychunk と各実サーバ固有機能の smoke。
3. P1-4 Kerberos / GSS。0.1 では unsupported を明示し、実ユーザー要件と AD / GSS 検証環境が揃った段階で着手。
4. P3 optional features は roadmap として維持し、実装までは unsupported を明記する。

## 完了の定義

SMBee を Linux/macOS smbclient として `0.1.0` にする最低条件:

- Samba / macOS SMBX / Windows SMB Server の smoke matrix がある。
- README に unsupported features が明記されている。
- 3.0.2 encrypted と 3.1.1 signing/encrypted の authenticated path が CI または scheduled compat で継続検証される。
- PR/push の 4GiB 境界横断 range-read E2E が skip されず green である（4GiB 全読の自動化は issue 075 の解決後に判断する deferred 項目）。
- `docs/coverage.md` で spec feature と実装・テスト・未実装を辿れる。
- 未対応項目は runtime error / CLI error / README limitation のどれかで明示され、暗黙に失敗しない。

SMBee を `1.0.0` に近づける条件:

- Windows / NAS の互換 matrix が埋まる。
- credit accounting と large IO が安定する。
- DFS / reparse / lock / durable handle / Kerberos について、対応または非対応の判断が固まる。
- public API / error taxonomy / cancellation / timeout semantics が凍結される。
