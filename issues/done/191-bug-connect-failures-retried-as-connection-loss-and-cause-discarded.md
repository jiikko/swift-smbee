# 191 bug: 接続前の失敗が接続の断として再試行され、原因 (errno・名前解決の結果) が捨てられる

起票日: 2026-12-05
関連: [139](139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md), [124](124-bug-one-shot-api-has-no-request-timeout.md), [188](188-bug-self-initiated-transport-close-cause-never-reaches-waiters.md), [148](../148-bug-nwconnection-transport-errors-bypass-connection-loss-classification.md), [195](../195-chore-error-handling-audit-low-findings-and-rejections.md)

## 概要

2 つの層が、接続の失敗の原因を順に落としている。

**(1) `POSIXSocketTransport.connectBlocking`** (`Sources/SMBee/POSIXSocketTransport.swift`)

- `getaddrinfo` が 0 以外を返すと、戻り値を見ずに `SMBTransportError.invalidAddress` を投げる。一時的な名前解決の失敗 (`EAI_AGAIN`) も「不正なアドレス」になる
- 候補ごとの `socket()` / `connect()` の失敗は、時間切れ以外は捨てて次の候補へ進み、全部失敗すると `socketFailure("connect failed")` を投げる。
  `ECONNREFUSED`・`EHOSTUNREACH`・`ENETUNREACH`・`EMFILE` の区別は残らない。候補を 1 つも試せなかった場合 (全部の `socket()` が失敗) も同じ error になる

**(2) one-shot の `SMBClient.withSession`** (`Sources/SMBee/SMBClientAPI.swift`) と `Error.isSMBConnectionLoss`

- `isSMBConnectionLoss` は `connectionClosed`・`socketFailure`・`timedOut` を真、`invalidAddress` を偽にする
- `withSession` は `session.connect()` の失敗もこの判定に通す。真なら 1 回だけ作り直して再試行し、それも失敗すると **元の error を捨てて** `SMBError.connectionLost(operation:)` を投げる

組み合わせると、分類が逆になる: 接続を断られた (恒久の見込みが高い) は再試行され、名前解決の一時的な失敗は再試行されない。

## 発火条件

- 止まっているサーバ・閉じた port に one-shot の API を呼ぶ: 利用者は「`connectionLost`」だけを受け取る (断られたのか・届かないのか・時間切れかが分からない)。
  `withSession` の呼び出し 19 のうち、再試行つきの 9 (ECHO・READ・LIST・QUERY_INFO・QUERY_SECURITY・READLINK・STAT と、渡す前だけ再試行する 2) は接続を 2 回試みる。
  `.never` の 10 (UPLOAD・COPY・DELETE・MKDIR・RENAME・SET_METADATA・SET_SECURITY・CHANGE_NOTIFY) は 1 回だけ試し、最初の失敗をすぐ `connectionLost` に包む (原因を捨てる点は同じ)
- DNS が一時的に引けない: 再試行されず `invalidAddress` (利用者には host 名の誤りに見える)
- file descriptor が尽きている (`EMFILE`): 「connect failed」になり、再試行される
- 実行では再現していない (コードを読んで導いた)。`NWConnectionTransport` の側の分類は 148

## 対応方針

- `connectBlocking`: 候補ごとの失敗 (errno と、どの呼び出しか) を集めて、投げる error に入れる。`EAI_AGAIN` は一時的な失敗として `invalidAddress` にしない。
  `EMFILE` / `ENFILE` (手元の資源の枯渇) は再試行の対象にしない。errno を `socketFailure` の文字列に詰めると分類が文字列の照合になるので、
  **構造のある値 (errno の数値と操作) を持つ形にする**。`SMBTransportError` は公開の型なので `docs/api-stability.md` の判断が要る
- `withSession`: 接続が確立する前の失敗は「接続の断」ではないので、包まずに元の `SMBTransportError` を投げる。再試行するかは原因で決める
  (断られた・届かないは再試行しない。connect の時間切れを再試行するかは決める)。接続した後の断だけを `connectionLost` にし、包む前に原因を warn に出す (187)
- `connectionLost` に原因を持たせるかは、139 の案と 188 の方針 2 と同じ判断なので 1 回で決める
- 先に確かめる: `SMBOneShotListRetryTests.testListReportsConnectionLostWhenRetryAlsoDrops` (done/123) は、2 回の断で `connectionLost("LIST")` と作り直しの回数 2 を固定している。
  台本の断が接続の後なら衝突しない (未確認)

## テスト

- `POSIXSocketSyscalls` の差し込み口で `socket()` / `connect()` の errno を注入し、投げる error と `isSMBConnectionLoss` を assert する。分類を戻す変異で赤。
  `getaddrinfo` はこの差し込み口を通らず直接呼ばれているので、`EAI_AGAIN` を試すには名前解決の差し込み口を足す
- 接続を断る fake の transport で、`connect` が 1 回しか呼ばれず、元の error の型が出ること
- transport の挙動が変わるので `make test` → `bin/e2e/container-samba.sh` → `make smoke`

## 進捗

- [x] error の形を決める (139・188 と合わせる): `SMBTransportError.connectFailed(SMBConnectFailure)` (下の「実装」)
- [x] 実装・テスト・検証・反証レビュー (下の各節)

## ユーザー決定 (2026-12-06): 139 の案 A と一緒に入れる

接続が確立する前の失敗は包まずに `SMBTransportError` のまま投げ、smbcli は 139 の案 A で `SMBTransportError` も終了コード 5 に分類する。止まったサーバに `smbcli get/ls/stat` を打ったときの終了コード 5 と JSON の category は変えない (変わるなら同じ変更で docs/smbcli-exit-codes.md と smbcli-json.md を直す)。

opus の反証レビュー (2026-12-06) が挙げた条件:
- 「確立前」は `transport.connect` の失敗 (`transport_connect_failure`) に限る。`session.connect()` の全体にすると、NEGOTIATE の途中の一時的な断が再試行されなくなる
- `SMBProbe.probe` も同じ再試行と `connectionLost("PROBE")` に包む処理を持つ。同じ止まったサーバで probe と get の終了コードが割れないよう、probe も同じ分類に寄せる
- connect の時間切れが `SMBTransportError.timedOut` のまま出ると、`operationTimeout` の時間切れと見分けられなくなる (今は `connectionLost` なので見分けられる)。errno と操作を持つ構造のある値の形と一緒に決める
- `EAI_AGAIN` をどの case で返すかは公開の値の意味の変更になる。`NWConnectionTransport` と利用者の transport には内部の分類が効かない (148)
- 190 の `SMBRecursiveFailure.init(path:error:)` は `error as? SMBError` なので、one-shot の再帰の接続の失敗が素の `SMBTransportError` に変わると `error` が nil になる。190 の `SMBRecursiveFailure.error` の扱いを先に決める
- done/123 のテストの断りは QUERY_DIRECTORY の後 (`SMBStaticListRetryScriptTransport`) なので、この変更とは衝突しない (レビューが確かめた)
- 187 で継続 (2026-12-06): 包む前の原因の warn は `SMBSession.warn` に reason を足して出せる (one-shot は入口の `withWarningHandler` の handler が session に渡る)。reason は `SMBWarningReason` と docs/api-stability.md の一覧を揃える
- 139 で継続 (2026-12-06): 案 A が入った。smbcli は素の `SMBTransportError` も 5 / smb に分類する (`cliErrorOutcome`)。接続前の失敗を包まずに投げても、止まったサーバへの get / ls / stat の終了コード 5 は変わらない

## 実装 (2026-12-06、feat(transport): 確立できなかった接続を SMBTransportError.connectFailed で返し、one-shot は再試行も connectionLost への包みもしない)

- [x] error の形を決める: `SMBTransportError.connectFailed(SMBConnectFailure)`。`SMBConnectFailure` は `reason`
  (refused / timedOut / unreachable / nameResolution / localResources / notPermitted / other。case は増えうる)、
  失敗した呼び出しの `attempts` (`operation` は "getaddrinfo"・"socket"・"connect"・"poll (POLLNVAL)" などの診断用の名前、
  `code` はその呼び出しの errno か getaddrinfo の値で platform で違う)、transport の文 `detail`。どれも public init
- POSIX (`POSIXSocketTransport.connectBlocking`): 候補ごとの失敗を集める。時間切れでループが止まったら timedOut (候補ごとの
  締め切りなので次の候補へ進まない)、全部試したら refused > unreachable > notPermitted > localResources > other。
  errno: ECONNREFUSED→refused、ETIMEDOUT と自前の締め切り→timedOut、EHOSTUNREACH/ENETUNREACH/EHOSTDOWN/ENETDOWN→unreachable、
  EMFILE/ENFILE/ENOBUFS/ENOMEM/EADDRNOTAVAIL/EAGAIN→localResources、EPERM/EACCES→notPermitted、他→other。
  getaddrinfo: EAI_AGAIN/EAI_FAIL→nameResolution、EAI_MEMORY→localResources、EAI_SYSTEM→errno の reason (errno 0 は other)、
  それ以外は今のまま invalidAddress (EAI_NODATA などの GNU 拡張は名指ししない)。close() と競合したもの (名前解決の後・
  候補のループの後も含む) は今のまま connectionClosed。`getAddressInfo` / `freeAddressInfo` の差し込み口を足した
- transport を問わない入口: session の connect (`transport_connect_failure`、generation が活性のときだけ) と `SMBProbe.probeOnce` で
  `SMBTransportError.normalizingConnectError`。取り消されていれば CancellationError、`timedOut`→connectFailed(.timedOut)、
  `socketFailure(s)`→connectFailed(.other, detail: s)。`connectionClosed` と他の型 (NWError・利用者の error) は写さない
- 分類 (`SMBFailureKind.connectFailed`): isSMBConnectionLoss false (one-shot は再試行も包みもしない)、isReconnectable true、
  isExpectedDuringCleanup false、smbcli は 5 / smb
- 警告 `one_shot_connection_lost`: one-shot が確立後の断を再試行で吸収する (`retry=true`)・connectionLost に包む (`retry=false`)
  ときに `operation=<名前> retry=<…>` と元の error で出す。session が wire の終わりを報告済み (`session_closed_on_fault`) なら出さない
- docs: api-stability (reason の一覧と connectFailed の段落)・ErrorsAndCancellation・SessionsAndTrees・TransportRequirements・
  SMBee.md Topics・docs/smbcli-exit-codes.md

失うもの (ユーザー決定の範囲): 再試行つきの 9 つの one-shot は確立前の失敗を 1 回だけ再試行していた。一時的な connect の時間切れが
2 回目で通る場面は失敗になる。

## テスト

- SMBConnectFailureTests (17): resolver の値の表・差し込み口を通る EAI_AGAIN・名前解決の最中の close・接続中の候補が無いときの close・2 候補で各失敗を集める・
  最初の時間切れで止まる・全候補の socket() の失敗・reason の要約と errno の表・正規化 (取り消しを含む)・session の connect の時間切れ
  (transport 1 個)・断られた list (そのまま投げる・transport 1 個・警告なし)・確立後の断の stat (2 回・connectionLost・警告 2 つ)・
  session が報告済みの断で警告を重ねない・probe の正規化・description
- POSIXSocketTransportConnectAndSendTests: 締め切り・SO_ERROR の表・POLLNVAL・poll の EAGAIN は localResources・flag の戻しの失敗
- SMBFailureKindTests の表に connectFailed、SMBCLIConnectionLossExitCodeTests に断られた connect の 5 / smb (in-process と process)

## 検証

- 最後の編集の後: Linux 全体 (container) 1083 件・失敗 0 (skip 30) / strict lint 違反 0 / macOS swift build / Samba E2E 2 プロファイル (smb302-encrypted-required・
  smb311-signing-required、SMBeeE2ETests smb302 が 22 件中 skip 3・失敗 0、smb311 が 22 件中 skip 9・失敗 0)。make smoke はこの Mac で動かないので E2E で代えた
- 実装をわざと壊してテストが落ちることを確かめたもの (mutate-verify-list): isSMBConnectionLoss に connectFailed を入れる / session の connect の正規化を外す /
  probe の正規化を外す / ループの止まりを stoppedByTimeout false にする / EAGAIN を timedOut に戻す / 警告を消す / 警告を
  warnUnlessWireEndReported でなく warn にする / 正規化の取り消しの検査を外す / connectionClosed を connectFailed に写す /
  名前解決の失敗の close の検査を外す / failures を最後の 1 件にする / 時間切れでループを止めない / socket() の失敗を数えない /
  候補のループの後の close の検査を外す (14 本すべて赤)
- make lint-analyze は macOS に XCTest が無く --build-tests が通らないので、CI の swiftlint-analyze job で見る

## レビュー (opus の反証、設計 2 本・実装 2 本・直した差分 1 本)

設計 (採ったもの): 写すのは timedOut と socketFailure だけ / 写す前に取り消しを見る / 時間切れで止まったら timedOut /
attempt の operation は文字列・public init・detail / bucket の直し (EADDRNOTAVAIL・EAGAIN は localResources、EPERM/EACCES は
notPermitted、GNU 拡張の EAI は名指ししない) / 警告は session が報告済みなら出さない / SMBRecursiveFailure に欄を足さず 190 に回す。

実装の素通り (採って直したもの): 候補をまたぐ挙動 (時間切れで止まる・各失敗を集める・socket() の失敗) をテストが見ていなかった →
2 候補の fake と socket() の失敗のテスト / probe の正規化のテストが無かった / 警告の抑止を外してもテストが緑 → session が報告済みの
断のテスト / ENOMEM と要約の順の行。

実装の壊し (採って直したもの): 名前解決の失敗とループの後の throw が close() との競合を見ていなかった → isConnectionTerminal() を
見る (名前解決の最中の close と、名前解決の後に close が来て残りの候補が socket() で失敗する形をテストした) / nameResolution の doc の「for now」は EAI_FAIL と
合わない。

採らなかったもの・記録だけのもの:
- EAI_SYSTEM を常に localResources にする案: errno の reason の方が情報が多い。getaddrinfo は EAI_SYSTEM のとき errno を立てる
  契約で、差し込み口の関数は戻った直後に errno を読む。errno 0 なら other
- EADDRNOTAVAIL を localResources にすると、IPv6 を切った機械の ::1 だけの相手が「手元の資源」になる (推測・未実測)。
  localhost は IPv4 の refused が勝つ
- isReconnectable(.connectFailed)=true は実行時に観測できない: watch の reconnect の中の connect の失敗は isReconnectable を通らず
  回数を数えるだけ。分類のテーブルの行は将来 watch の本体が connectFailed を受け取ったときのため
- session.connect の generation が非活性の枝 (close の最中) は正規化しない
- one-shot の `retry=` が、データを渡した後の断で false になることはテストしていない (stat はデータを渡さない)
- `candidateFailure` の EBADF / EINTR → connectionClosed、有限の締め切りと close の競合のテストは無い (前からの穴)
- 本物の getAddressInfo の errno の受け渡しはテストが全部差し替えるので見ていない
- CLI: 断られた行は変更の前も 5 / smb で変化を検出しない。in-process の helper は transport の数を `>` で見るので、
  shares / mget / mput / lock / watch が connectFailed を再試行しても緑
- stream の包み・probe は警告を出さない

直した差分の 2 周目 (opus): 正しさ・メモリの誤りは見つからなかった (isConnectionTerminal() は close / poison でだけ真、
getaddrinfo の差し込み口の関数から close() を呼んでも lock を持たない、fake の addrinfo の確保と解放は両 platform で正しい、送信の失敗のテストは
決定的)。採ったもの: ループの後の close の検査のテスト / TransportBox を weak に / socket() の失敗のテストに解放の数の assert /
getAddressInfo の doc に「0 以外を返すなら result を nil のまま」。記録だけ: 2 候補の fake は同じ node なので候補の順は見ていない
(順は主張に含めない)。
- push の後 (2026-12-06): 5348b76 の CI は swiftlint-analyze だけが落ちた。`SMBConnectFailure.swift` の `import Foundation` と `import Darwin` を
  unused_import と報告した (このファイルが libc から使うのは errno の定数だけ)。45db9ac (fix(lint): errno から reason を決める init を
  POSIXSocketTransport へ移し、SMBConnectFailure.swift の import を外す) で直した。analyze はこの Mac では動かない (XCTest と
  sourcekitdInProc が無い)。`bin/ci/verify-agent-push 45db9ac…` は rc=0 (Test・E2E・Performance・Issues が成功)

## 残り

- macOS の offline の getaddrinfo は EAI_NONAME の見込み (online の存在しない名前は EAI_NONAME 8 を返した。offline は未実測)。
  そうなら DNS の一時的な失敗は macOS では今も invalidAddress (189 の前提)
- NWConnectionTransport は refused で .waiting のまま (148)。この変更の分類は NWError には当たらない
- one-shot の再帰 (download / upload の項目ごと) の接続の失敗は、記録の error が nil になる (SMBRecursiveFailure は SMBError だけを
  持つ)。190 で扱う
- smbcli のエラー文は `connect failed (refused): connect: 61` の形に変わる (終了コードと category は同じ)
- 188 で解消 (2026-12-06): session が自分で wire を閉じた原因は `session_closed_on_fault` の警告に出る。one-shot の `one_shot_connection_lost` はその後では出さない (`warnUnlessWireEndReported`)
