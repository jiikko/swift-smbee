# 223 (bug): 表に無い NTSTATUS が全部 .unsupported になる

起票日: 2026-12-05

## 概要

`SMBErrorMapper.map` は、表に無い status を全部 `SMBError.unsupported(status:operation:)` に写す。share の名前の誤り (MS-SMB2 では STATUS_BAD_NETWORK_NAME 0xC00000CC) や、アカウントの状態による認証の失敗 (ロック・期限切れ・無効) も「未対応」になり、`smbcli` は exit 1 (other) で `Error: unsupported(status: …, operation: "TREE_CONNECT")` と出す。
利用者は、機能が未対応なのか、入力を誤ったのかを区別できない。

ux 監査 (2026-12-05。forge Minimum+) の発見。3 体が独立に報告した。**実サーバが返す status は実測していない** (MS-SMB2 からの見込み)。

## 詳細

### 該当箇所

- `Sources/SMBee/SMBError.swift` の `SMBErrorMapper.map`: `default: .unsupported(status: status, operation: operation)`。名指しで写す status は 17 個 (switch の case の中の `SMB2Status.` を数えた)
- `SMB2Status` に BAD_NETWORK_NAME の定数は無い (`grep -rni 'badNetworkName\|0xC00000CC\|0xC000_00CC' Sources` が 0 件)
- `Sources/SMBee/SMBCLIOutput.swift` の `SMBCLIExitCode.code(for:)`: `.unsupported` は other (1)。`.logonFailure`・`.accessDenied` は authentication (3)、`.notFound` は notFound (4)
- `.unsupported` を合図に使っている場所がある: [150](../waiting/150-bug-dfs-fallback-treats-any-unmapped-status-as-non-dfs.md) (DFS の fallback が、写されなかった status を全部「DFS ではない」と読む)

### 発火条件

- 存在しない share を指定する (`smbcli ls smb://user@host/typo`)
- アカウントがロック・無効・password の期限切れのサーバに接続する

どちらも、サーバが表に無い status を返したときに `.unsupported` になる。Samba が実際にどの status を返すかは、container の Samba で実測してから写し方を決める。

## 対応方針

1. **先に実測する**: container の Samba に、存在しない share・無効にしたアカウントで接続し、返る status を採る (`bin/e2e/container-samba.sh` の profile。wire の trace で読む)
2. 写し方を決める (ユーザー判断。監査の中で割れた):

| 案 | 何が起きるか | 今から失われるもの・懸念 |
|---|---|---|
| a. `SMBErrorMapper` で既にある case へ写す (BAD_NETWORK_NAME → `.notFound`、アカウントの状態 → `.logonFailure`) | 公開の enum は増えない。CLI の終了コードは 4・3 になる | `.notFound` を「ファイルが無い」と読んで分岐している利用者が、share が無い場合も同じ枝に入る。150 の fallback の挙動も変わる (今は referral の取得中の認証の失敗が `.unsupported` で、fallback が受けている) |
| b. ライブラリの写しは変えず、CLI の分類の関数が status を見て終了コードと文を決める | ライブラリの利用者には何も変わらない | ライブラリの利用者は `.unsupported` のまま。status の値を自分で見る必要が残る |
| c. `.unmapped(status:operation:)` を足し、`.unsupported` を本当に未対応の機能に限る | 「未対応」と「知らない status」が分かれる | 公開の enum に case が増える (`docs/api-stability.md` の Error contract は「0.x の間は case を足しうる。利用者は fallback の枝を持つこと」と書いているので、方針の範囲)。`.unsupported` を合図にしている 150 の作業と同時に行う必要がある |

3. `.unsupported` の DocC に、今の意味 (表に無い status は全部ここに入る) を書く。どの案でも先に入れられる
4. wire の error の写しを変えるので、`make test` に加えて `bin/e2e/smoke-all` を回す。実測した status を E2E のテストに足す (存在しない share に接続して、決めた error になること)

## 実測 (2026-12-09)

container の Samba (`bin/e2e/container-samba.sh` の smb302-encrypted-required、Samba 4.19.5-Ubuntu) に、手元の `smbcli` (222 の説明の文が入った木) で繋いだ。アカウントは `container exec` の `smbpasswd` / `pdbedit` で変え、測った後に戻して container を消した。

| 状態 | 返った status | 今の写し | smbcli の exit |
|---|---|---|---|
| 存在しない share (`ls smb://smbee@…/typo-share`) | TREE_CONNECT: 0xC00000CC (STATUS_BAD_NETWORK_NAME) | `.unsupported` | 1 |
| password の誤り | SESSION_SETUP: 0xC000006D | `.logonFailure` | 3 |
| 無効にしたアカウント (`smbpasswd -d`) | SESSION_SETUP: 0xC0000072 (STATUS_ACCOUNT_DISABLED) | `.unsupported` | 1 |
| ロックしたアカウント (policy「bad lockout attempt」= 2 で 3 回誤る) | SESSION_SETUP: 0xC0000234 (STATUS_ACCOUNT_LOCKED_OUT) | `.unsupported` | 1 |
| 期限切れのアカウント・password | 測れなかった (この pdbedit に `--pwd-must-change-time` が無く、`-K 0` では接続が通った) | — | — |

監査の見込み (MS-SMB2 からの読み) は、測った 3 つについて当たっていた。

## 関連

- [181-chore-broken-code-audit-low-findings-and-rejections.md](181-chore-broken-code-audit-low-findings-and-rejections.md) の記録 11 (`STATUS_USER_SESSION_DELETED`・`NETWORK_SESSION_EXPIRED` が `.unsupported` になる) と記録 12 (SRVSVC の WERROR が `.unsupported` に入る): 同じ根。写し方を決めるときに一緒に扱う
- [150-bug-dfs-fallback-treats-any-unmapped-status-as-non-dfs.md](../waiting/150-bug-dfs-fallback-treats-any-unmapped-status-as-non-dfs.md): `.unsupported` を合図に使う fallback。先に直すか、同じ作業にする
- [222-ux-public-errors-have-no-readable-description.md](222-ux-public-errors-have-no-readable-description.md): status の名前の表
- [139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md](139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md)

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

P1 は無し。P2 2 件を反映した: 案 c の懸念は `docs/api-stability.md` の方針の範囲、181 の記録 11・12 が同じ根。P3: 案 a は 150 の fallback の挙動も変える。
崩せなかった主張: 名指しで写す status は 17 個、BAD_NETWORK_NAME の定数は無い、TREE_CONNECT と SESSION_SETUP の失敗は `throwIfFailure` から `map` に入る、`.unsupported` を捕まえるのは DFS の解決だけ。
確かめていない: Samba が実際に返す status。

## 進捗

- [x] Samba で status を実測する (下の「実測」)
- [x] 写し方の決定 (案 b。下の「写し方の決定」)
- [x] 実装と E2E (下の「実装」「E2E」)
- 139 で継続 (2026-12-06): error の分類は `SMBFailureKind` 1 か所になり、smbcli の終了コードはそれで決まる。写していない NTSTATUS の扱いはこの issue に残る
- [x] 実測 (2026-12-09): 上の「実測」
- [x] 方針 3 (2026-12-09): `.unsupported` の DocC に、表に無い failure の status が全部入ること・share の名前の誤りとアカウントの状態も入ること・NetrShareEnum の WERROR も入ることを書いた
- [x] 名前 (2026-12-09、222 の表に足した): BAD_NETWORK_NAME・ACCOUNT_RESTRICTION・PASSWORD_EXPIRED・ACCOUNT_DISABLED・ACCOUNT_EXPIRED・PASSWORD_MUST_CHANGE・ACCOUNT_LOCKED_OUT の定数と名前。写しは変えていないが、`smbcli` の文は `… (TREE_CONNECT: 0xC00000CC STATUS_BAD_NETWORK_NAME)` になり、何が起きたかは読める。終了コードは 1 のまま
- [x] 写し方の決定 (2026-12-09): 案 b。ユーザーが「反証レビューをしたのち、おすすめで」と指示し、opus の read-only の反証レビュー 1 体を通した
  - レビューの P1 (採った): smbcli の分類 (`cliErrorOutcome`) だけで分けると、公開の `SMBCLIExitCode.code(for:)` と smbcli の終了コードが食い違う (issue 139 の「終了コードの出所は 1 つ」を `SMBFailureKindTests.assertPolicies` が固定している)。分ける場所を `SMBFailureKind.init(_ error: SMBError)` にした。BAD_NETWORK_NAME は `.notFound` (exit 4)、アカウントの 6 つの status は `.authentication` (exit 3)。ライブラリの `SMBError` の値は `.unsupported` のまま。ほかの方針 (再接続・1 回の再試行・後片付けで黙るか) は `.operationFailed` と同じ答え
  - P2 (採った): 公開の `code(for:)` の答えが変わるので、`docs/api-stability.md` の Breaking changes に行を足した。repo の外の利用者は grep で 0 件 (obaket が `/Users/koji/src` の下にあるかは未確認)
  - P2 (案 a を採らない理由): DFS の fallback (`resolveDFSPath`) は `.unsupported` を「DFS でない」と読む ([150](../waiting/150-bug-dfs-fallback-treats-any-unmapped-status-as-non-dfs.md))。非 DFS の referral が返す status が未実測のうちに BAD_NETWORK_NAME を `.notFound` にすると、DFS をたどる呼び出しが非 DFS の path で全部落ちうる。案 c (`.unmapped`) は公開の enum を変えるので 150 と同時に決める
  - P3 (記録): `watch --reconnect` で share が消されると、再接続が尽きた後の error が BAD_NETWORK_NAME になり exit 4 (`--reconnect` 無しは最初の喪失で 5)。`docs/smbcli-exit-codes.md` に書いた。`get -r --continue-on-error` の各ファイルの BAD_NETWORK_NAME は `recursiveOperationIncomplete` に集まり exit 1 (既存の注記どおり)。`smbcli shares` で IPC$ が無いと exit 4 (まれ)
  - 崩せなかった主張: smbcli のほかの分類の経路 (全部 `cliErrorOutcome` を通る)・WERROR との衝突 (値が小さく、アカウントの status と重ならない)・既存の決定 (issues/・todo2.md・docs に無い)
- [x] 実装 (2026-12-09): `SMBFailureKind`・`SMBFailureKindTests.testUnsupportedStatusesAUserReadsAsNotFoundOrCannotLogOn` (status を表から読まずに書いた)。変異: アカウントの枝を外す → 12 の assert が赤 (Linux container)。全体 1177 本 (skip 30) 失敗 0
- [x] E2E: `testMissingShareIsUnsupportedBadNetworkNameAndExitsNotFound` が CI の E2E (run 48264440026、job `API E2E / smb302-encrypted-required / full / Swift 6.2`) で passed。`bin/ci/verify-agent-push 935715d` rc=0 (Test・E2E・Performance・Issues が success、gate は PASS)。ほかの profile の job はこのテストを走らせていない

