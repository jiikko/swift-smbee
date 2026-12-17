# 150 bug: DFS の解決が、表に無い status を全部「DFS ではない」として扱う

起票日: 2026-12-05

> **待っているもの** (2026-12-11 に waiting へ移した): DFS の referral を返さないサーバ (Windows・macOS SMBX・NAS) に対して SMBee が出す
> 警告 `dfs_fallback_unexpected_status` の観測。手元の Samba 以外のサーバはこちらから用意できない。
> **それが来たとき分かること**: そのサーバが「DFS ではない」を何の status で答えるか。分かったら、`SMBDfsResolver.nonDFSStatuses` の集合を
> 名前を挙げた一覧にし (対応方針 3 の残り)、`STATUS_BUFFER_OVERFLOW` を大きい buffer で取り直すかを決める。64 KiB を超える referral の一覧を、
> E2E の namespace で作れたときも再開する。
関連: [134](../done/134-refactor-dfs-resolution-embedded-in-one-shot-client.md), [131](../done/131-chore-design-audit-low-findings-and-rejections.md), [151](../done/151-chore-leaky-abstraction-audit-low-findings-and-rejections.md)

## 概要

`SMBClient.resolveDFSPath` (`SMBClientAPI.swift`) は、referral の取得 (`cachedDFSReferral`。接続・認証・tree connect・IOCTL を含む) が `SMBError.unsupported` を投げたとき、「このサーバは DFS ではない」と読んで、今のパスをそのまま返す。
`SMBError.unsupported` は `SMBErrorMapper.map` の `default:` の値で、表に無い status は全部これになる。
そのため、DFS と関係の無い失敗 (表に無い status を返した一時的な失敗) も「DFS ではない」に入り、referral を辿らないまま本来の操作へ進む。

2026-12-05 の leaky-abstraction 監査 (forge Minimum+) の発見 (L5 暗黙契約: 下の層の「分類できなかった」を、上の層が特定の意味として読む)。
main が `resolveDFSPath` の `if case .unsupported = error` と `SMBErrorMapper.map` の `default:` を読んで確かめた。

## 詳細

- `SMBErrorMapper.map` が名前の付いた error に写す status は 17 個 (`objectNameNotFound`・`accessDenied`・`networkNameDeleted`・`logonFailure` など)。それ以外は `.unsupported(status:operation:)`
- `resolveDFSPath` は `.unsupported` の中の status を見ない
- 同じ repo に、fallback を許す status を名指しで持つ前例がある: `SMBServerSideCopyFallback.allowedStatuses` (`SMBSession+Operations.swift` が使う)

### 発火条件

DFS の namespace のパスに対する操作で、referral の取得が、表に無い status で失敗する (例: `STATUS_INSUFFICIENT_RESOURCES`・`STATUS_USER_SESSION_DELETED`・`STATUS_NETWORK_SESSION_EXPIRED`。どれも `SMBErrorMapper.map` の表に無い)。
`resolveDFSPath` は namespace のサーバとパスをそのまま返し、後の操作は referral の先ではなく namespace のサーバに対して走る。
後の操作がどの error で終わるかは未確認 (`STATUS_PATH_NOT_COVERED` などになるはずで、元の失敗は利用者に届かない)。silent ではないが、原因と違う error になる。
**`STATUS_BUFFER_OVERFLOW` も入る** (反証レビューが読み、main が `dfsReferral` の引数を確かめた): `SMBSession+Operations.swift` の `dfsReferral` は `maxOutputResponse: 65_536`・`allowedStatuses: []` で IOCTL を呼ぶ。`SMB2Ioctl.decodeResponseWithStatus` は許されていない status を `SMBErrorMapper` に渡し、0x80000005 は `.unsupported` になる。
referral の一覧が 64 KiB を超える namespace は、知らせずに「DFS ではない」として扱われる。上の 3 つの status より起きやすい。

非 DFS のサーバが返す status の値は、どこにも記録が無い (テスト・コメント・docs・issue)。container の Samba については、`SMBDfsReferralE2ETests` が fallback を通る (`chain-link\known.txt` の解決が `hops == 2` で、3 回目の取得が非 DFS の share `public` で `.unsupported` になる) ので、表に無い status であることだけが分かっている。Windows・macOS の SMBX は E2E に無い。

### 関連: 失敗したときに session を閉じない

`SMBClient.dfsReferral(host:…)` (`SMBClientAPI.swift`) は `let result = try await session.dfsReferral(…); await session.close()` の形で、IOCTL が失敗すると `close()` を呼ばない。fallback は非 DFS の hop のたびにこの経路を通るので、毎回 LOGOFF を送らずに終わる。transport が閉じるのは actor の deinit のとき (すぐ走るかは未確認)。反証レビューの指摘で、main が該当の 2 行を読んだ。後の resource-leaks 監査で扱いを決める (ここで直すなら `defer` ではなく、成功・失敗の両方で close を待つ形)。

## 対応方針

監査の中で 2 つの案が対立した。段階を踏む案 B を採る。

- 案 A: 「DFS ではない」を表す status の集合 (`notSupported`・`invalidDeviceRequest`・`NOT_FOUND`・`FS_DRIVER_REQUIRED` など) を名指しで持ち、それ以外は error にする
- 案 B: 先に、集合に無い status で fallback に入ったときに warn のログ (status つき) を出す。観測した status で集合を決めてから、案 A へ進む

理由: 集合をすぐに狭めると、測っていない非 DFS のサーバ (集合に無い status を返すもの) で、今は動いている操作が error になる。

0. `SMBDfsReferralE2ETests` で、container の Samba が非 DFS の share に返す status の値を記録する (warn の「想定の集合」に入れる。入れないと通常の E2E で毎回 warn が出る)
1. 今の fallback の入口に warn を足す (`.unsupported` の status が、想定の集合に無いとき。`warn-log-on-unexpected-behavior.md`)。ログの sink を差し替えて warn が出ることをテストで確かめる
2. status ごとの扱いを表のテストで固定する (fake の referral の取得が要る。134 の対応方針 1 の「取得を closure で注入する」と同じ作業)
3. 集合を名指しにして、session の失効などを error にする。`bufferOverflow` は「DFS ではない」に入れず、error にするか大きい buffer で取り直す。受け入れる応答が変わるので、smoke 3 profile と DFS の E2E を回す

## 関連ファイル

- `Sources/SMBee/SMBClientAPI.swift`: `resolveDFSPath` / `cachedDFSReferral`
- `Sources/SMBee/SMBError.swift`: `SMBErrorMapper.map`
- `Tests/SMBeeTests/SMBDfsReferralE2ETests.swift`

## 進捗

- [x] Samba の非 DFS の status の記録 (2026-12-10、Samba 4.22 の msdfs profile): DFS でない share (`\\<IP>\public`・`\\<IP>\public\known.txt`) と、
  UNC の server 名が Samba の知らない名前のときは `STATUS_NOT_FOUND` (0xC0000225)。DFS の link が無い path は `STATUS_OBJECT_PATH_NOT_FOUND` 系 (0xC000003A) で、
  `.unsupported` でなく `notFound` として投げる (fallback に入らない)
- [x] warn とそのテスト: `SMBDfsResolver.nonDFSStatuses` = {NOT_FOUND (実測), FS_DRIVER_REQUIRED (MS-SMB2 3.3.5.15.2。未実測)} の外の `.unsupported` で
  `SMBWarning` (`dfs_fallback_unexpected_status`。message に status・問い合わせ先・path)。`SMBDfsResolverTests` の 2 本、変異で red
- [x] status の表のテスト (134 と一緒に): 既知の 2 つは警告しない・外の status は警告する・`.unsupported` 以外は投げる
- [x] 対応方針 3 のうち、他のサーバの観測を待たずに決められる部分 (2026-12-11、commit「fix: DFS の解決は、session・アカウント・share 名の失敗と STATUS_BUFFER_OVERFLOW を「DFS ではない」に入れない (issue 150)」)。
  `SMBDfsResolver.isReadAsNotDFS(status:)`: `SMBFailureKind` が `.operationFailed` でない status (session の失効 USER_SESSION_DELETED・NETWORK_SESSION_EXPIRED は `.connectionLost`、
  アカウントの status は `.authentication`、BAD_NETWORK_NAME は `.notFound`) と `STATUS_BUFFER_OVERFLOW` は、fallback に入れずに呼び出し側へ投げる。
  どれも「DFS ではない」という答えではなく、fallback に入ると後の操作が別の error で落ちて原因が届かない。
  `bufferOverflow` は大きい buffer で取り直さず error にした (64 KiB を超える referral の一覧はまだ観測していない。取り直しは観測してから)。
  テスト `SMBDfsResolverTests.testAFailureThatIsNotAnAnswerAboutDFSIsThrown` (5 つの status)。変異 3 本 (`where` を外す・overflow の条件を外す・kind の条件を外す) で、それぞれ外した status が赤。
  msdfs の E2E はこの Mac では回せない (link の行き先 `127.0.0.1` が Swift の container の中を指し connect が refused)。CI の E2E の msdfs の job で確かめる
  - 反証レビュー (opus、2026-12-11) の P2: fallback が `SMBFailureKind` の写し方に頼り、既知の「DFS ではない」status を守るものが無かった →
    `nonDFSStatuses` は `SMBFailureKind` を見る前に fallback に入れ、`testTheAnswersOfAServerWithoutDFSFallBack` (NOT_FOUND・FS_DRIVER_REQUIRED・NOT_SUPPORTED・INVALID_DEVICE_REQUEST) で守る
    (`SMBFailureKind` が NOT_SUPPORTED を `.notFound` に写す変異で赤)。`SMBFailureKind` のコメント (issue 223 の節) が逆の前提を書いていた → 直した
  - P3 (記録、未確認): Samba は 64 KiB を超える referral の一覧に BUFFER_OVERFLOW でなく別の status (INVALID_PARAMETER か BUFFER_TOO_SMALL) を返すかもしれない
    (レビュアーの記憶。smbd の `smb2_ioctl_dfs.c` は読んでいない)。そうなら `.operationFailed` なので、今も警告つきで「DFS ではない」に入る。大きい namespace を E2E に作れたら確かめる
  - P3 (記録): BUFFER_OVERFLOW で投げる error は `.unsupported(0x80000005, "IOCTL")` のままで、referral の一覧が 64 KiB を超えたことは書いていない
  - P3 (記録、前から): referral は IPC$ でなく path の share で取る (`SMBClient.dfsReferral` の `dfsShare(from:)`)。MS-DFSC の client は IPC$ で送る。`msdfs proxy` の share は
    tree connect が BAD_NETWORK_NAME になるかもしれない (未確認)。この変更の前から失敗する経路で、今は BAD_NETWORK_NAME が referral の取得から届く
- [ ] 集合を名指しにする (対応方針 3 の残り)。他のサーバ (Windows・macOS SMBX・NAS) でどの status が出るかを警告で観測してから。
  `STATUS_NOT_SUPPORTED`・`STATUS_INVALID_DEVICE_REQUEST` は今は集合に無いので、それを返すサーバでは解決のたびに警告が出る (失敗は cache しない)。
  `bufferOverflow` の扱いも未着手

## 追記 (2026-12-05。dead-code 監査)

- TREE_CONNECT の応答の `capabilities` と `SMBTreeConnectConstants.shareCapDFS` は decode・宣言されているが、本番は読んでいない。直し方を決めるときに、
  share の `SHARE_CAP_DFS` を見て referral を試すかを決める形を候補に入れる。詳細は [186](../done/186-chore-dead-code-audit-low-findings-and-rejections.md) の記録 4
- 2026-12-11: 131 は done (L1〜L9 は決着。L8 の残り (DFS の cache のリセットと注入の口・向き先の allowlist) は利用者の需要が出たときに新しい issue で扱う)。この issue への影響は無い
- 2026-12-17: 関連の 151 は done になった (残りの条件はコードの直近のコメントと 136 へ移した)。この issue の扱いは変わらない
- 2026-12-17: 関連の 186 は done になった (残りの記録 11 は 269 へ移した)。この issue の扱いは変わらない
