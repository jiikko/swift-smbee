# 174 chore: resource-leaks 監査 (2026-12-05) の low の発見と、外した候補の記録

起票日: 2026-12-05
関連: [170](done/170-bug-upload-resume-leaks-file-id-when-query-info-fails.md), [171](done/171-bug-dfs-referral-does-not-close-session-on-failure.md), [172](done/172-bug-keepalive-task-outlives-dropped-client-session.md), [173](done/173-bug-smbcli-transfers-leave-temp-files-on-ctrl-c.md), [131](131-chore-design-audit-low-findings-and-rejections.md), [132](132-bug-client-session-operation-continues-on-new-connection-after-reconnect.md), [148](done/148-bug-nwconnection-transport-errors-bypass-connection-loss-classification.md), [done/105](done/105-risk-m3-resident-reader-idle-pool-and-rcvtimeo.md)

## 概要

2026-12-05 の resource-leaks 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合。読んだ木は 0a76f2d) の全数勘定と、個別の issue に
しなかった発見・外した候補を記録する。監査は done/123・124〜169 と done/018・019・040・041・065・066・070・073・077 を読んだ上で回した。
どの発見もコードを読んで導いたもので、実行では再現していない。
**読んでいない範囲**: `SMBClient.swift` の credit・pending・ledger の内部と `SMBTransferWindow` などは、どの体も精読していない (統合の申告)。
この範囲の漏れは「無い」ではなく「未点検」。concurrency の監査で読む。
同日の反証レビュー (opus) が 170〜174 を実コードと突き合わせた。骨子を崩す指摘は無く、170 の `notFound` の枝の条件と CREATE の数、171 の「送られないもの」と
テストの assert (修正の前から通る形だった)、172 の 132 の読み違い、173 の一時ファイルの名前、下の記録 1・2 と外した候補の 1 項を直した。

## 全数勘定

統合の出力: high 0 / medium 6 / low 7 / 外した候補 3 / 評価が割れた点 4。

| 統合の項 | 行き先 |
|---|---|
| medium: `upload(resume:)` の FileId | 170 |
| medium: `SMBClient.dfsReferral` の close 漏れ | 171 |
| medium: 手放した `SMBClientSession` の keepalive | 172 (2026-12-10 に解消) |
| medium: smbcli の Ctrl-C と一時ファイル | 173 |
| medium: CREATE から CLOSE までを 1 つの関数に寄せる | 170 (対応方針) |
| medium: [未確認] POSIX transport の blocking recv とスレッドプール | 下の記録 1 |
| low: [未確認] `NWConnectionTransport.connect` の `.waiting` | 148 と重なる (下の記録 2) |
| low: upload の失敗の経路で `progress.finish()` を呼ばない | 下の記録 3 |
| low: 取り消し中の `close()` の挙動 | 171 (あわせて確かめること) |
| low: `close()` の契約を DocC に書く | 172 (2026-12-10 に解消。`SessionsAndTrees.md`) |
| low: `bestEffortClose` の失敗の記録 | 下の記録 4 |
| low: FileId を素の `[UInt8]` で持つ | 170 (記録だけ) |
| low: resume の `notFound` の競合のテスト | 170 (テスト) |

評価が割れた点 4: keepalive の直し方 (172)・keepalive のテストに差し替えられる sleeper があるか (172)・`dfsReferral` の直し方 (171)・
重要度 (171・172・173 に書いた)。

## 記録 (個別の issue にしなかった発見)

1. **[未確認] POSIX transport の受信が、協調スレッドプールのスレッドを blocking の `recv` で占める**
   (`POSIXSocketTransport` の `receive` が `Task.detached` の中で blocking の受信を呼ぶ。`SMBSession` の reader がそれを待つ)。
   CHANGE_NOTIFY の長い待ちを持つ session がプールの幅だけ並ぶと、他の Task が進まなくなりうる。1 体だけが挙げ、他の 2 体は見ていない。再現も測定もしていない。
   done/105 が同じ領域 (常駐の reader とプール) を扱い、別プロセスでの再現を予定していた。`POSIXSocketTransport` は macOS でも何も渡さないときの transport なので、
   対象は Linux に限らない。条件: 多数の watch を同時に張る利用が出たとき、または
   performance / concurrency の監査で測るとき。測り方: プールの幅 + 1 本の watch の session を、応答しない loopback のサーバへ張り、別の session の ECHO が
   上限つきで完了するかを見る。再現したら、専用の thread で受ける・readiness の通知 (kqueue / epoll) を使う (`NWConnectionTransport` を案内する手は macOS だけ)
2. **[未確認] `NWConnectionTransport.connect` が `.waiting` を扱わず、経路が無いと取り消しまで戻らない可能性**。148 の「`.waiting` は未実測」と同じ箇所。
   `NWConnectionTransport` に timeout の引数は無く、`makeTransport` を渡すと `timeout:` は接続に使われない (148 も同じことを書いている)。上限になるのは操作の deadline の
   取り消しだけ。148 に残す
3. **upload は失敗の経路で `progress.finish()` を呼ばない** (`SMBClientSession` の `SMBTransferProgressEmitter` を使う 2 つの upload)。
   download の側 (`downloadCore`) は error の経路でも進捗の通知の完了を待つ。upload では throw の後に `onProgress` が届きうる (漏れではなく入口の間の不一致)。
   直すなら両方の upload の catch で throw の前に `await progress.finish()` を呼ぶ。「error の後に callback を呼ばない」を契約として DocC に書くかを決める。
   条件: upload の進捗を触るとき、または error-handling の監査
4. **`SMBSession.bestEffortClose` は CLOSE の失敗を `SMBPerfLog` が有効なときしか記録しない**。`SMBClientSession.withFileLock` の UNLOCK と
   `lookupSIDs` の LsarClose の `try?` も同じ。170・171 の修正は後始末をこの関数に頼る経路を増やす。warn を理由つきで出すかは error-handling の監査で扱う

## 外した候補 (再提起の条件つき)

- **既にある issue と重なるもの**: Linux の `smbReplaceItem` の backup 名 (149)・
  ワンショットに request timeout が無い (124)・tree identity の問い合わせごとの登録 (153)・再帰の転送の接続し直し (126)・`bestEffortTreeDisconnect` の facade (152)・
  `UnsentRequestRecord` (135)。出し直さない。統合は「keepalive が reconnect の前の session に固定される」も 132 と重なるとしたが、132 にその記述は無かった
  (反証レビューの指摘)。reconnect の後に keepalive が止まる件は 172 に書いた
- **`withTree` の `childTrees` が close と競合して、閉じた `SMBClientSession` に 1 件残る**: transport ごと閉じるので wire の資源は残らない。
  挙げた体が自分で外した。再提起するなら: 閉じた後の `SMBClientSession` が長く生き、件数が増え続ける経路を示す
- **done で対応済みのもの**: 取り消し・close の後に残る continuation、cleanup の CLOSE、fd の close の競合、prefix-stream の寿命
  (done/018・019・040・041・065・066・070・073・077)。新しい発見は無かった

## 進捗

- 2026-12-05: [171](done/171-bug-dfs-referral-does-not-close-session-on-failure.md) で解消 (one-shot の dfsReferral は失敗しても接続した session を閉じるようになった)。この issue は継続
- 2026-12-06: 173 は done (smbcli の Ctrl-C で転送を取り消し、一時ファイルを片付けて SIGINT で終わる)。この issue の残りは継続
- 2026-12-10: [170](done/170-bug-upload-resume-leaks-file-id-when-query-info-fails.md) は done。全数勘定の medium「CREATE から CLOSE までを 1 つの関数に寄せる」は `withOpenedHandle` と SwiftLint `no_unscoped_smb_create` で解消。low「FileId を素の `[UInt8]` で持つ」は記録のまま。この issue は継続

- 148 で解消 (2026-12-10): 記録 2 の `.waiting` は実測した。ECONNREFUSED と名前が無いときは失敗を返し、ほかの理由の `.waiting` と応答しないアドレスの `.preparing` は cancel か deadline まで待つ (上限なし。`TransportRequirements.md` に書いた)

## 結果 (2026-12-11)

| 記録 | 結果 |
|---|---|
| 1 POSIX の blocking の受信とプール | 再現して直した。`POSIXSocketTransport` の `connect`・`receive` の blocking の呼び出しを `Task.detached` から、transport ごとの serial の `DispatchQueue` (`runBlocking`) へ移した |
| 2 `.waiting` | 148 で解消済み (上の進捗) |
| 3 upload の失敗の経路の `progress.finish()` | 直した。`SMBClientSession` の 2 つの upload と `SMBSession.write(data:)` (195 の記録 1 が挙げた 3 つ目) の失敗の経路で、throw の前に `finish()` を待つ。DocC の `Callbacks` に「失敗した転送も、積んだ進捗を届けてから throw する」を書いた |
| 4 `bestEffortClose` の失敗の記録 | 187 で解消済み。`SMBWarning` の reason `cleanup_close_failed` / `unlock_failed` / `lsar_close_failed` で、`SMBPerfLog` と関係なく warning を出す (`SMBClient.bestEffortClose`・`withFileLock`・`lookupSIDs`) |

- 記録 1 の再現: `POSIXSocketTransportReceiveTests.testBlockedReceivesLeaveTheCooperativePoolFree`。CPU 数 + 2 本の receive を応答しない reader で止め、
  別の Task が走るかを GCD のスレッドから見る。直す前 (Linux container、7 CPU) は、9 本のうち 7 本しか reader に入らず、別の Task も 10 秒走らなかった。
  反証レビュー (opus) の P2: 最初は共有の並行の queue に移したが、並行の queue が使えるのは GCD の overcommit でないスレッドで (この Mac の `kern.wq_max_constrained_threads` は 70、
  アプリの `DispatchQueue.global()` の仕事とも共有)、本数を 96 にしたテストで Linux は 96 本のうち 25 本しか入らず赤になった。transport ごとの serial の queue
  (overcommit。Darwin の `kern.wq_max_threads` は 512) に替え、96 本で 3 回続けて緑。macOS の実行は CI の job で見る (この Mac の CommandLineTools には XCTest が無い)
- 残る上限 (2 周目の反証レビュー): overcommit のスレッドにもプロセス全体の上限があり (Darwin 512・Linux の libdispatch 255。Linux の値はレビュアーの記憶で未実測)、
  `sendQueue` と session の executor も同じ所から取る。CHANGE_NOTIFY で待つ session が数百並ぶと尽きる。前の上限 (CPU 数) よりは遠い。
  条件: 数百の watch を同時に張る利用が出たとき、受信を readiness の通知 (epoll / kqueue) に替える。`runBlocking` の直上のコメントにも書いた
- 記録 3 のテスト: `SMBClientSessionTests.testClientSession{,File,Data}UploadFailureWaitsForThePendingProgressCallbackBeforeThrowing`。進捗の callback を止めたまま
  upload を失敗させ、callback を放すより先に失敗が返らないことを見る (失敗の後の callback は、返ってから最大 1 秒待って確かめる否定の待ち)。
  3 か所の `finish()` を 1 つずつ外す変異で、それぞれのテストだけが赤になった。反証レビューの P3 (callback が止まると、失敗・取り消しも止まる) は、成功の経路と download が
  既に同じ振る舞いなので受け入れ、DocC の `Callbacks` に書いた。テストが callback に入る前に放す形の偽の赤 (P3) は、callback に入ったのを待ってから否定の待ちに入る形で直した
- 検証: Linux の全体と E2E 2 profile (smb302-encrypted-required・smb311-signing-required)。数は commit message
