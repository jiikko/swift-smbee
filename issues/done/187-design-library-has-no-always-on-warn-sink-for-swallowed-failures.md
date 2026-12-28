# 187 design: ライブラリに常に出る warn の出口が無く、握り潰した失敗が SMBEE_PERF / SMBEE_DEBUG のときしか見えない

起票日: 2026-12-05
関連: [131](131-chore-design-audit-low-findings-and-rejections.md), [139](139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md), [174](174-chore-resource-leaks-audit-low-findings-and-rejections.md), [188](188-bug-self-initiated-transport-close-cause-never-reaches-waiters.md), [195](195-chore-error-handling-audit-low-findings-and-rejections.md)

## 概要

ライブラリ (`Sources/SMBee`) のログの出口は `SMBPerfLog` (`SMBEE_PERF=1`) と `SMBDebug` (`SMBEE_DEBUG`) だけで、どちらも環境変数を立てたときしか出ない。
処理を続けてよい失敗 (best-effort) を捨てる箇所は、ふだんは何も残さない。131 と 174 の記録 4 が「error-handling の監査で判定する」とした点の答えは、**出口が無い** (3 体一致)。

捨てている失敗 (監査の報告。件数は b48b265 で `grep` したもの):

- `SMBSession.bestEffortClose` の CLOSE の失敗: 呼び出し 91 か所 (`grep -rn 'bestEffortClose(' Sources` から宣言を除く)
- `withFileLock` の UNLOCK の失敗 2 か所、`lookupSIDs` の LsarClose、`disconnect` の TREE_DISCONNECT / LOGOFF
- keepalive の ECHO の失敗 (transport を閉じる原因になるが、原因は `SMBEE_PERF=1` のときの `[wire] close_transport` の行にしか出ない。188)
- `TCP_NODELAY` の設定の失敗、一時ファイルの削除の失敗、`performClose` の drain の未完了
- `withTree` で body と後片付けの両方が失敗したときの、後片付けの側の失敗 (優先順位は仕様。捨てた方が出ない)
- `performDemuxSend` の送信の失敗 (元の error が `wireFailure ?? connectionClosed` に置き換わる)
- `POSIXSocketTransport` の descriptor の lease の不変条件の破れ (`assertionFailure` だけで、release では何も出ない)

## 発火条件

- 利用者の環境で、handle が閉じられずに残る・接続が理由なく切れる・後片付けが失敗する、のどれかが起きたとき、ログからは何も分からない。再現させてから
  環境変数を立て直す必要がある (断続的な失敗では再現を待つことになる)
- 170・171 の修正は後始末を `bestEffortClose` に頼る経路を増やすので、捨てる失敗の数は増える
- `bestEffortClose` が失敗した FileId は retirement の ledger に残り (done/069 の M1)、64 件を超えると `cleanup_ledger_limit` で session ごと閉じる。
  そこへ向かっていることが、閉じるまで利用者に見えない
  (送ったばかりの CLOSE も数えていたのは、→ [0353](../0353-bug-many-operations-at-once-close-a-healthy-connection.md) で直した。2026-12-28)

## 対応方針 (出力先はユーザーの判断)

**ユーザー決定 (2026-12-06): 案 1** (client / session の init に sink を渡せるようにし、渡さなければ何も出さない。smbcli は stderr へ出す sink を渡す)。

内部の warn の口を 1 つ置く点は 3 体一致。**どこへ出すか**で割れた。131 は公開の log handler を「consumer の需要が出てから」としている。

1. **client / session の init に sink を渡せるようにし、渡さなければ何も出さない** (smbcli は stderr へ出す sink を渡す)。
   失うもの: 公開の API が 1 つ増える (131 の「需要が出てから」を今に前倒しする)。渡さない利用者には今と同じく何も出ない
2. 内部の口だけを置き、何も指定しなければ Darwin は `os.Logger`、Linux は stderr へ出す。
   失うもの: 組み込んだアプリの stderr に内部の warn が混ざる (smbcli の利用者には、コマンドの出力と別に warn の行が出るようになる)。GUI のアプリでは stderr は読まれない
3. 内部の口だけを置き、環境変数 (`SMBEE_WARN=1` など) を立てたときだけ出す。失うもの: 「ふだんから残る」が満たされず、今と同じく再現待ちになる

どれを採っても決めること:

- **テストの差し込み口は session の instance に持たせる** (`SMBPerfLog.testSink` と同じ static にすると、並列のテストで記録が混ざる)
- PerfLog・Debug・warn の 3 つが並ぶので、同じ事象をどれに出すかを決める
- どの失敗を warn にするかの分類は 139 (接続の断の分類) を先に決める。取り消しと、接続が切れた後の CLOSE の失敗は正常に起きる分岐なので warn にしない
- 理由ごとに reason を分け、loop の中は件数をまとめる。FileId は全部を出さない。認証情報と path の扱いは `SMBDebug` の redaction に合わせる
- **再発防止**: 握り潰しの形を止める SwiftLint の custom rule を同じ変更で足す (意図して捨てる箇所は理由つきのコメントで許す)。
  止める形は `_ = try?` だけでは足りない: `try? ` は Sources に 32 行あり (`grep -rn 'try? ' Sources`。SMBee に 26 行)、UNLOCK の `try? await session.lock(...)` や
  `try? handle.close()` には `_ =` が付かない。本文が空の `catch` は 3 か所 (2 つの `makeRemoteParentDirectories` と、watch の `catch is CancellationError {}`)。
  規則は「結果を使わない `try?`」と「空の `catch`」の両方を対象にする

## テスト

- sink を差し替えて、失敗ごとに reason が出ることを assert する。warn の呼び出しを外す変異で赤
- wire は変わらないので `make test` と `make lint-analyze`

## 進捗

- [x] 出力先をユーザーに伺う (ユーザー決定の節)
- [x] one-shot の経路へ sink を渡す道を決める: T1 (下の「決定 (2026-12-06)」)。188 の判断 (2026-12-06) が、これを 188・191 の「原因は warn へ」の前提にした
- [x] T1 を実装する: 「feat(api): セッションが握った失敗を SMBWarning で知らせる (issue 187)」
  - `SMBWarning` (reason・message) と `SMBWarningHandler`。入口は `connect` / `connectFollowingDFS` の 6 つの末尾の `warningHandler:` と、one-shot を囲む `SMBClient.withWarningHandler` / `SMBee.withWarningHandler`
  - handler は session を作る 1 か所 (`SMBClient.resolvedWarningHandler`: 引数 ?? TaskLocal) で決め、`SMBSession` が持つ。`ReconnectInfo` が運び、DFS の referral の hop には引数で通す (決定の 1・2・4・6)
  - reason (docs/api-stability.md の「Wire diagnostics」に一覧): `cleanup_close_failed` (`bestEffortClose`)・`unlock_failed` (`withFileLock`)・`disconnect_failed` (`SMBSession.disconnect(treeId:)` の TREE_DISCONNECT / LOGOFF。session を閉じる・one-shot の終わり)・`keepalive_failed`・`cleanup_ledger_limit`・`close_barrier_timeout` (`SMBClientSession.close` の barrier の待ち切れ)・`lsar_close_failed`・`upload_cleanup_incomplete` / `upload_cleanup_unexpected`
  - 取り消し・接続の切断 (`connectionClosed` / `socketFailure`) は `Error.isExpectedDuringCleanup` で知らせない。timeout は知らせる
  - smbcli は main を `withWarningHandler` で囲み、`Warning: <message>` を stderr に出す
  - DocC: ErrorsAndCancellation の「Warnings」、SMBee.md の Main API
  - 再発防止 (SwiftLint の custom rule、error): `unused_try_optional` (文頭の `try?` と `_ = try?`)・`empty_catch_all` (型を指定しない空の `catch {}`)。
    型を指定した空の catch (`catch is CancellationError {}`) は許す (捨てる型を名指ししていて、理由が型で読める)。
    検出しない形は .swiftlint.yml の rule の直前のコメント (複数行にまたがる式の途中の `try?` など)。canary の一時ファイルで 5 件中 5 件を検出し、`let x = try?` と文字列の中は通ることを確かめて消した
  - ローカルの後片付け (一時ファイル・backup の削除、`FileHandle` の close) は `smbRemoveLocalItemIgnoringFailure` / `smbCloseIgnoringFailure` (SMBLocalTransferHelpers.swift) に寄せた。知らせるのは 253
  - 検証: Linux container で全体のテスト 1047 本 (失敗 0)、strict lint 0 件、macOS の `swift build`。smoke は不要 (wire に送るものは変わらない)
- 対象にしなかったもの (253 へ):
  - transport の層 (`TCP_NODELAY` の設定・descriptor の lease の不変条件の破れ): transport は session より先に作られ handler を持たない (決定の 3。`POSIXSocketTransport.applyTCPNoDelayIfNeeded` にコメント)
  - ローカルの後片付けの失敗 (上の 2 つの helper)
  - `withTree` で body が失敗した・timeout した・取り消されたときに捨てる tree の後片付けの失敗と、`SMBClientTreeSession.close()` が捨てる `closeReporting()` の結果:
    結果が `SMBOperationCloseOutcome.failed(String)` で、取り消し・接続の切断と区別できない。捨てる側で warn にすると、取り消した `withTree` のたびに警告が出る
  - `performClose` の drain の未完了: drain が投げるのは `CancellationError` だけで、warn にする失敗が無い (足した warn は届かないので外した)
  - `performDemuxSend` の元の error の置き換えは 188 (原因が待ち手に届かない) で扱う
- [x] 反証レビューの指摘を直す: 「fix(api): 接続が切れた後の後片付けは警告にせず、reason の一覧を文書と照合する (issue 187)」
  - wire が先に失敗していると、後の要求はその最初の失敗 (受信の timeout・署名の誤り) を投げ、`isExpectedDuringCleanup` を素通りしていた。
    判定を `SMBSession.warnRequestFailure(_:_:error:wireWasLive:)` の 1 か所に寄せ、要求の前に読んだ `isWireLive` が偽なら知らせない。
    後片付けの CLOSE・UNLOCK・TREE_DISCONNECT / LOGOFF・LSAR の close・keepalive の ECHO の 5 か所がこれを通る
    (keepalive は reconnect の後も閉じた古い session を握っているので、その ECHO の失敗も知らせなくなる。loop が止まる件は 172)
  - reason を internal の `SMBWarningReason` (enum) にし、`warn` はそれだけを受け取る。docs/api-stability.md の一覧と `allCases` の一致をテストで見る
  - smbcli の `--json` の error は 1 回の書き込みにした (別の thread の `Warning:` の行が JSON と改行の間に入らない)
  - `empty_catch_all` は `catch _ {}`・`catch var e {}`・`catch let e as any Error {}` も拾う
  - DocC: LSA の handle と upload の一時ファイルを列挙に足し、`nil` を渡しても囲みの handler から外れないこと、upload の一時ファイルは理由を問わず知らせることを書いた
  - テスト: `testCleanupAfterTheWireFailedDoesNotWarn` (wire を timeout で失敗させてから CLOSE・UNLOCK・close)・`testConnectedSessionKeepsTheHandlerAcrossAReconnect` (`connect` の ReconnectInfo)・`testEveryReasonIsListedInTheStabilityDoc`

## 決定 (2026-12-06): one-shot の経路へ sink を渡す道は T1

ユーザー指示 (「先回りで回答するものは opus で敵対レビューをさせた上で推奨を選択してよい」) に従い、opus の read-only サブエージェント 1 体に反証させてから推奨を選んだ。
`SMBClientSession` の init は internal で、公開の入口は static の `connect` / `connectFollowingDFS` (SMBee と SMBClient に 3 つずつ) と、session を持たない one-shot の static (SMBee.swift に 68、SMBClientAPI.swift に 60)。

| 案 | 何が起きるか | 今から失われるもの |
|---|---|---|
| **T1. `connect` / `connectFollowingDFS` の既存のシグネチャの末尾に `warningHandler:` (省略すると nil) を足し、one-shot は `SMBee.withWarningHandler(_:operation:)` (@TaskLocal) で囲んだ範囲が拾う** [採用] | session を作る 1 か所で handler を 1 回決め、instance に持つ。detached の後片付けも instance を読む | connect を関数の値として参照する形が変わる (保証の外)。handler は「呼んだ時点」でなく「session を作った時点」で決まる (doc comment に書く) |
| T2. TaskLocal だけ | 道が 1 つになる | ユーザー決定の「init に渡す」から一番離れる |
| T3. one-shot を含む全 overload に引数を足す | 道が引数だけになる | 128 の static に引数が増え、overload の解決が変わるおそれを全部が負う (issue 118 で `securityPolicy` を one-shot に足さなかったのと同じ理由) |

反証レビューで採った修正 (実装で入れる):

1. `ReconnectInfo` に handler を持たせ、`performReconnect` で引き継ぐ (無いと、watch の再接続の後の session は何も出さない)
2. `connectFollowingDFS` → `resolveDFSPath` → `cachedDFSReferral` → `dfsReferral` → `connect` に、解決した handler を internal の引数で通す (無いと、referral の hop の session が何も出さない)
3. transport の層 (`POSIXSocketTransport` の `TCP_NODELAY`・descriptor の lease) は transport が session より前に作られ、detached の thread で走るので、instance を通る道が無い。internal の capability の protocol で session から渡すか、対象外と明記する
4. `SMBClientSession` は handler を持たず、`session` (`SMBSession`) から読む (one-shot の中で作る `SMBClientSession` に写しを持たせると nil のまま)
5. connect の 6 つの入口は overload を増やさず、既存のシグネチャの末尾に足す。SMBee から SMBClient への転送も足す
6. warn を出す関数の中では TaskLocal を読まない (読むと、detached の `bestEffortClose` の失敗が全部 nil に落ちる)。読むのは session を作る 1 か所だけ
7. doc comment に、handler は session を作った時点で決まること・引数が TaskLocal より優先されること・handler は任意の thread から同期で呼ばれるので短く済ませること、を書く

壊せなかった主張: one-shot の経路で session を作る前に detached の task を挟む箇所は無い (`withSession` / `listShares` / `lookupSIDs` の `makeOneShotSession` は呼び出し元の task の上で走り、手前は `SMBOperationDeadline.run` の task group だけ)。既存の @TaskLocal (`SMBOperationTaskContext.ancestry`) と衝突しない。smbcli の各コマンドは `Task {}` の中で走るので、main で 1 回囲めば全部に届く。

## 実装の反証レビュー (2026-12-06、opus の read-only サブエージェント)

1 周目 (da43918 に対して、壊す・素通り・回帰の 3 観点を 1 体で。指摘 8 件):

- 採用 (直した): 1. wire が先に失敗した後の後片付けが警告になる (`wireFailure` の最初の失敗を投げるので `isExpectedDuringCleanup` を素通り) /
  2. reconnect の後の古い session の keepalive の ECHO が `connectionClosed` で警告になる / 4. `connect` が組む `ReconnectInfo` の handler を見るテストが無い /
  7. smbcli の `--json` の error と改行の間に別の thread の `Warning:` の行が入りうる / 8. 「引数が勝つ」は nil でない引数のときだけ (DocC を直した) /
  6 の一部. `catch _ {}`・`catch var e {}`・`catch let e as any Error {}` を拾う
- 採用 (文書を合わせた): 3. upload の一時ファイルの警告は失敗の種類を問わず出る。一時ファイルはサーバに残るので出すのが正しく、DocC に例外として書いた
- 記録 (未テスト): 5. `close_barrier_timeout`・`cleanup_ledger_limit`・`upload_cleanup_*` の warn を外す変異と、公開の `dfsReferral` / `resolveDFSPath(maxHops:)` の
  `resolvedWarningHandler(nil)` を nil にする変異を捕まえるテストが無い。ledger の上限は 64 件の CLOSE の失敗を積む fixture が、barrier の待ち切れは close の barrier を止める差し込み口が要る。
  呼び出し側ごとの `isExpectedDuringCleanup` の判定は `warnRequestFailure` の 1 か所に寄せ、その guard を外す変異は red
- 却下: 6 の残り. `unused_try_optional` が単一式の closure (`.compactMap { try? decode($0) }`) と、前の行が `=` で終わる続きの行を拾う。
  `{` の直後を拾うのは `defer { try? handle.close() }` を捕まえるためで、外すとその形を見逃す。拾われた側は `return try?` か 1 行に書けば通り、error なので気づかずに残ることは無い。
  `in` や `case …:` の後の `try?`、`_ = (try? f())` は拾わない (.swiftlint.yml のコメントに書いた。今の Sources に 0 件)

2 周目 (33cc4b4 に対して。指摘 6 件):

- 採用 (直した。「fix(api): keepalive は wire が生きている間の失敗を種類を問わず知らせる (issue 187)」): 1. keepalive を `warnRequestFailure` に通したため、
  wire が生きている間に相手が切った接続 (`connectionClosed`) を keepalive が見つけても知らせなくなっていた。ECHO の失敗はどの呼び出し元の操作にも届かないので、
  keepalive は `wireWasLive` だけで判定する。テスト `testKeepaliveEchoLostOnALiveWireIsReported` (ECHO の送信だけを `connectionClosed` で失敗させる transport)
- 採用 (文書を直した): 2. 窓は「`isWireLive` を読んでから要求まで」より広い。wire が失敗した瞬間に飛んでいた UNLOCK・TREE_DISCONNECT / LOGOFF・LSAR の close は
  `failAllPendingResponses` で最初の失敗を受けて知らせる (CLOSE は、飛んでいる CLOSE があると reader が `connectionClosed` で wire を終えるので知らせない)。
  直すには、要求ごとに「自分の応答が wire を壊したか」を区別する必要があり、今回は doc comment に書いて残す /
  4. upload の後片付けは一時ファイルのほかに作った宛先の削除も扱い、何も残らなかったときも `upload_cleanup_unexpected` を出す (DocC を合わせた) /
  5. `empty_catch_all` が拾わない形 (`catch is Error {}`・`catch _ as Error {}`・`catch let e as Swift.Error {}`・`catch let e as (any Error) {}`) を規則のコメントに書いた (今の Sources に 0 件)
- 記録 (未テスト): 3. LSAR の close と keepalive の `wireWasLive` を外しても緑のまま (wire が失敗した後の LSAR の close と、reconnect の後の古い session の keepalive を作るテストが無い)。keepalive の側は 3 周目でテストを足した (変異 kaquiet が赤)。LSAR の close の側は未テストのまま。
  `isWireLive` の `wireFailure == nil` の項もテストは区別しない (production の `failWire` は同じ actor の turn で terminate と組になるので害は無い)
- 記録 (253 へ): 6. smbcli の進捗の行は改行なしの `\r` で書くので、別の thread の `Warning:` の行がその行の末尾に続く (前からある表示)

3 周目 (ce120ac に対して。指摘 4 件):

- 採用 (直した。「test(api): 既に切れた wire の keepalive が警告を出さないことを確かめ、DocC の警告の範囲を直す (issue 187)」):
  3. keepalive の「wire が先に切れていれば黙る」側を守るテストが無かった (`if wireWasLive` を外しても緑)。
  `testKeepaliveOnAWireThatWasAlreadyGoneStaysQuiet` を足した。wire を timeout で失敗させて閉じてから keepalive を起こし、ECHO の失敗で loop が自分で終わるのを待つ /
  4. DocC の「取り消し・接続の断で止まった後片付けは警告しない」が広すぎた。wire が生きている間に送った後片付けが最初の失敗を受けると警告すること (1 つの断が error と警告の両方に出る) と、
  keepalive は取り消し以外の失敗を全部知らせることを書いた
- 記録 (見送り。keepalive のコメントに書いた): 1. `isWireLive` を読んでから ECHO の応答までの間に session が自分で wire を閉じると
  (`reconnect_old_session`。watch が `networkNameDeleted` で再接続する経路。`cleanup_ledger_limit` では `cleanup_ledger_limit` と並んで出る)、keepalive の警告が 1 回余計に出る /
  2. 同じ間に別の操作が先に最初の失敗 (`socketFailure`・timeout・署名) を受けると、その操作の呼び出し元が受けた失敗を keepalive も知らせる。
  どちらも窓は 1 往復で、loop はそこで終わるので session につき最大 1 回。区別するには wire が終わった理由を `cause:` の文字列でなく値で持つ必要があり、
  「session が自分で閉じたか」を `terminateTransportWithoutJoin` の入口の `wireFailure == nil` で判定する案は、送信の失敗 (`send_failure`)・drain の時間切れが `failWire` を通らずに閉じるので、
  ECHO 自身の送信の失敗まで黙らせる (`failPendingResponse` の後の `closeTransport(cause: "send_failure")` が同じ actor の turn で印を立て、keepalive の catch はその後に読む。コードを読んだ判断で未実測)。188 (wire を閉じた原因を待ち手へ運ぶ) で原因を値にしたときに見直す
- 壊せなかった主張: `close()` と keepalive の競合 (close は keepalive を transport より先に取り消し、飛んでいる ECHO は `CancellationError` を受ける)、
  `testKeepaliveEchoLostOnALiveWireIsReported` の経路 (接続の後の reader は `.dormant` で `isWireLive` が真、ECHO の送信の失敗は `connectionClosed` を ECHO 自身に返す)、警告が 1 回だけになること
- 前からある別件 (記録): reconnect の後、keepalive は古い session を持ち続け、次の tick で黙って失敗して止まる。新しい session には keepalive が無いまま走る (172)
- 253 の反証レビューの指摘 (187 に当たるもの): DocC の Warnings が「TREE_DISCONNECT / LOGOFF の失敗は警告する」と書いていたが、警告するのは `SMBSession.disconnect(treeId:)` (session を閉じる・one-shot の終わり) だけで、
  `withTree` と `SMBClientTreeSession.close()` の TREE_DISCONNECT (`performTreeCleanup`) は警告しない。「docs(api): 警告する TREE_DISCONNECT は session を終える経路だけだと DocC に書く (issue 187)」で直した

## 検証 (2026-12-06、最後の commit の木)

- 変異 18 本すべて red (list187: 12 本、list187b: nolive・connectri・closelive・enumadd、kafilter (ce120ac と 59e078b で 2 回)、kaquiet。kaquiet は `if wireWasLive` を `|| true` にする形で、`testKeepaliveOnAWireThatWasAlreadyGoneStaysQuiet` の assert が `["keepalive_failed"]` で落ちる)
- Linux container (CI と同じ image) で全体のテスト 1052 本 (失敗 0・skip 31。skip が 1 本増えたのは環境で skip する `testPOSIXConnectNilTimeoutCloseInterruptsLiveBlackholeConnect`)、strict lint 146 ファイルで 0 件、macOS の `swift build`。smoke は不要 (wire に送るものは変わらない)
