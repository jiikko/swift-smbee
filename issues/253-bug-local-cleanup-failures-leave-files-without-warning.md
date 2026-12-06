# 253 (bug): 187 の警告 (SMBWarning) が届かない失敗: ローカルの後片付け・transport の層・tree の後片付け

起票日: 2026-12-06
関連: [187](done/187-design-library-has-no-always-on-warn-sink-for-swallowed-failures.md), [149](149-bug-linux-replace-item-backup-name-is-fixed-literal.md), [188](done/188-bug-self-initiated-transport-close-cause-never-reaches-waiters.md), [189](189-bug-watch-auto-reconnect-has-no-backoff-and-retries-non-connection-errors.md)

## 概要

187 で、セッションが処理を続けるために捨てる失敗を `SMBWarning` で handler に渡すようにした。次の 3 つは handler に届かないまま残した (4 は smbcli の表示)。どれも、失敗が起きても利用者のログに何も出ない。

1. **ローカルの後片付け**: download の一時ファイルの削除・`downloadDirectory(atomic:)` の staging の削除・`FileHandle` の close・Linux の backup の削除と戻し。
   失敗すると一時ファイルや backup がディスクに残る。backup の戻し (`moveItem(at: backup, to: destination)`) が失敗すると、destination が消えたままになる
2. **transport の層**: `POSIXSocketTransport.applyTCPNoDelayIfNeeded` の `setsockopt` の失敗 (`SMBEE_DEBUG` のときだけ stderr に出る)、descriptor の lease の不変条件の破れ
   (`assertionFailure` だけで、release では何も出ない)、`close` / `shutdown` の戻り値の破棄 (`_ = Glibc.close(fd)` / `_ = Darwin.close(fd)`。EBADF は二重 close の兆候)
3. **tree の後片付け**: `SMBClientSession.withTree` が body の失敗・timeout・取り消しを投げるときに捨てる tree の後片付けの結果と、
   `SMBClientTreeSession.close()` と `closeIfMatching` (`SMBClientSession.close` が残った子の tree を閉じる経路) が捨てる `closeReporting()` の結果
4. **smbcli の表示**: 進捗の行は改行なしの `\r` で書くので、転送中に出た `Warning:` の行と、転送が失敗したときの `Error:` の行が、その行の末尾に続いて読みにくい
   (187 の 2 周目の反証レビュー)

watch の自動再接続の試行ごとの失敗が残らない件は 189 (試行ごとの失敗を warn に出す) が扱う。

## 詳細

- 1 は 187 の commit で 2 つの helper (`smbRemoveLocalItemIgnoringFailure` / `smbCloseIgnoringFailure`、SMBLocalTransferHelpers.swift のトップレベルの関数) に寄せた。呼び出しは
  SMBTransferVerification・SMBLocalTransferHelpers・SMBClientAPI・SMBClientSession にある。backup の戻しは `try?` のまま、理由のコメントつき。
  helper は session を持たない
  - **ふだんの成功の経路でも失敗する呼び出しがある**: `SMBClientSession.downloadCore` は一時ファイルの削除と handle の close を `defer` に置き、成功の経路では先に
    `try handle.close()` と `smbInstallDownloadedItem` (一時ファイルを宛先へ move) が走るので、`defer` の削除は消えたパスに当たる (ENOENT)。close も 2 回目になる。
    失敗の経路でも catch の削除・close の後に `defer` がもう一度走る。SMBClientAPI でも `removal.removeOnCancel()` が先に消していれば catch の削除は ENOENT。
    helper のコメントも「the item is often already gone」と書いている
  - **SMBClientAPI の 3 か所 (download の resume の catch・一時ファイルの catch・`downloadDirectory` の staging の catch) は static な one-shot の中で、catch の時点で session が無い**
    (session は `withReadStreamCore` → `withSession` の中で作られて閉じる)。`SMBTransferVerification.localSHA256Hex` はローカルだけの関数で、session に関わらない
  - Linux の backup の削除の失敗は 149 の発火条件 3 と同じ失敗。149 は backup の名前が固定の文字列のままで、backup が残るとその dir で上書きする download が以後毎回失敗する
- 2 は transport が session より先に作られ (`makeTransport` の closure)、handler を持たない (187 の「決定 (2026-12-06)」の 3)
- 3 は `SMBOperationCloseOutcome` が `success` / `failed(String)` の 2 つで、`.failed` には error でないものも入る:
  開始しただけ (`.startedOnly` → `.failed("TREE_DISCONNECT cleanup started")`。`withTree` の body の中で公開の `close()` を呼ぶと、active な lease の中なのでこの経路に入り、
  本当の結果 (worker の中の `performTreeCleanup`) は誰にも見えない)・持ち主が変わった (`"TREE_DISCONNECT cleanup owner is no longer current"`)・intent を登録できない・
  soft deadline の時間切れ (`String(describing: SMBTransportError.timedOut)`)。取り消し・接続の切断 (`Error.isExpectedDuringCleanup`) とも区別できない。
  捨てる側で warn にすると、取り消した `withTree` のたびに警告が出る。`SMBSession.performTreeCleanup` の catch で warn にすると、
  `withTree` が成功の後に `SMBError.cleanupFailed` を投げる経路では、同じ失敗が警告と error の両方で届く
- 4 の各コマンドの `progressWriter?.finish()` は `defer` でなく成功の経路の最後にある。`TransferProgressWriter` はコマンドごとの instance (自分の lock を持つ) で、
  `SMBCLI.reportWarning` は main で渡す static の関数

## 対応方針

- 1:
  - 先に「既に無い」(ENOENT・close 済み) を失敗に数えない判定を helper に入れるか、呼び出しの重複 (`defer` と catch の二重) を取り除く。どちらも無いまま warn にすると、download が成功するたびに警告が出る
  - handler の届け方: SMBClientSession は session から読む。SMBClientAPI の one-shot は入口で 1 回 `SMBClient.resolvedWarningHandler(nil)` を読み、`SMBDownloadTemporaryFileRemoval` を作るときに持たせる
    (`withTaskCancellationHandler` の `onCancel` は取り消した側の thread で同期に走るので、そこで TaskLocal を読むと取り消した側の値になる。187 の決定 6 と同じ罠)。
    `localSHA256Hex` の close は対象外にするか、呼び出し元から handler を渡す
  - reason は `local_cleanup_failed` (仮)。backup の戻しの失敗は destination が消える損失なので、知らせるだけで足りるかを先に決める。149 (backup の名前を一意にする) を先に直すと、
    残った backup で次の download が失敗する形は消えるので、149 を先に入れる
- 2: transport に handler を渡す internal の口 (session が transport を受け取った時点で渡す) を置くか、対象外と決めて DocC に書く
- 3: `SMBOperationCloseOutcome` に「結果が分からない (開始しただけ・持ち主が変わった)」を別の case として持たせ、`.failed` には error の分類 (想定内か) を持たせて、想定外だけを捨てる側で warn にする。
  開始しただけのときの本当の失敗は捨てる側では拾えず、worker (`performTreeCleanup`) の中で warn にする必要がある (その経路の呼び出し元に error が届かないことを確かめてから)
- 4: 進捗の行が開いているかをプロセス全体で 1 つの状態として持ち、`Warning:` と `Error:` の行を出す前に改行する (進捗の書き手・`SMBCLI.reportWarning`・`printError` が stderr への 1 つの口を通る)
- どれも、決まったら DocC の ErrorsAndCancellation「Warnings」の「not reported yet」の文と、docs/api-stability.md の reason の一覧を直す

## テスト

- 1: 今は差し替え口が無い (SMBClientAPI は `FileManager.default` を直に渡し、`FileHandle` は具象のクラスで close を失敗させられない)。差し替え口を作ってから、削除・close が失敗したときに reason が出ることと、
  download が成功した経路で警告が出ないことを assert する
- 3: 取り消した `withTree` で警告が出ないこと、body が失敗し tree の後片付けも失敗したときに 1 回出ること、`withTree` の中で `close()` を呼んだときに二重に出ないこと

## 決めたこと (2026-12-06)

ユーザー許可 (2026-12-06) により、opus の反証レビューの上で推奨を採った。設計は part ごとに 1 体ずつ、計 4 体の opus に反証させ、採った指摘を下に書いた。

- 4 (smbcli の表示): `Sources/smbcli/SMBCLIStandardError.swift` を stderr の唯一の書き手にする。
  - 進捗の行が開いているかをプロセスで 1 つの状態として持つ。開いている間に書く行は、先頭に改行を付けて 1 回の書き込みで出す (lock の中)。
  - `writeRecursiveAction` (stdout) も同じ lock の中で書く。行を閉じるのは、fd 1 と 2 が同じファイル (`fstat` の dev と ino が同じ) のときだけ。stdout をファイルへ向けたときに進捗の行が 1 ファイルごとに改行されないようにするため。
  - `TransferProgressWriter` は `finish()` の後の進捗を捨てる。各コマンドは `defer` で失敗の経路でも `finish()` する (`mput` の session の upload は投げた後にも進捗を届けうる)。
  - 単一ファイルの `get` / `put` は、成功の JSON を出す前に `finish()` する。
  - SwiftLint の `smbcli_stderr_through_shared_writer` が `Sources/smbcli` の `FileHandle.standardError` / `fputs(` / `FileHandle(fileDescriptor: 2` を止める。
  - `isatty` で分ける案は採らない (テストできない枝が残る)。
- 3 (tree の後片付け): 報告するのは `withTree` だけにする。`close()` と `closeIfMatching` では warn にしない。
  - `SMBOperationCloseOutcome` を `.success` / `.failed(SMBCleanupFailure)` / `.notAttempted(String)` / `.startedOnly` に分ける。
  - `withTree` が body の失敗・時間切れ・取り消しを投げるときに、想定外の `.failed` を `tree_cleanup_failed` で知らせる。条件は、報告の時点で wire がまだ生きていること。
  - `guard !isClosed` の経路は報告しない (実装で変えた。下の「進捗」)。
- 1 (ローカルの後片付け): 既存の `SMBDownloadTemporaryFileRemoval` を広げる (新しい状態機械は作らない)。session の `downloadCore` の 2 つの `defer` は消す。
  - 削除に失敗し、`lstat` でまだ在るときだけ `local_cleanup_failed` を出す。
  - 削除と `lstat` は lock の中で行い、handler は unlock の後に呼ぶ。
  - 名前は SMBee が付けた部分 (`smbee-<UUID>.tmp` など) だけを出し、dir と宛先の名前は出さない。error は `<domain>:<code>` で出し、説明の文字列 (パスを含む) は出さない。
  - close の失敗は warn にしない。失敗の経路ではその直後に一時ファイルを消し、成功の経路の close は呼び出し元へ投げ、読み取りの handle はディスクに何も残さない。
  - Linux の backup の戻しの失敗は `local_restore_failed` で知らせ、元の error はそのまま投げる。
- 2 (transport の層): `SMBSession.init` が、組み込みの `POSIXSocketTransport` に internal の口で sink を渡す。最初に渡したものを使う。
  - `setsockopt(TCP_NODELAY)` の失敗は `socket_option_failed`。
  - close / shutdown の戻り値は、EBADF と ENOTSOCK (shutdown) と EBADF (close) だけを `socket_close_failed` で、transport ごとに 1 回出す。ECONNRESET・ENOTCONN・EINVAL・EINTR は相手の切断で起きるので数えない。
  - lease の不変条件の破れは `transport_invariant_broken` で transport ごとに 1 回出す。lock の中では印だけを付け、報告は unlock の後に行う。
  - 包んだ transport と自作の transport は何も報告しない (DocC に書く)。

### 反証レビュー (設計、2026-12-06、opus 4 体)

採った指摘:
- 4 (P2 2 件・P3 2 件): stdout の書き込みが lock の外で進捗と競合する。stdout を別のファイルへ向けると進捗が書き換わらなくなる。失敗の後の進捗が行を開き直す。stdout 側の変更にテストが無い。
- 3 (P2 1 件・P3 3 件): 接続が既に切れた後の barrier の時間切れが `tree_cleanup_failed` になり、`close_barrier_timeout` と二重に出る (報告の時点で wire が生きているかで決める)。変異とテストの対応の誤り。api-stability の TreeId の書き方。`String(format:)`。
- 1 (P2 2 件・P3 4 件): 取り消しの経路の削除を lock の外に出すと、投げた後に一時ファイルが残る。`error=` がパスを含む。149 の修正を使う。戻しの失敗の文言 (宛先は「無い」とは限らず、途中まで書かれていることがある)。macOS では落ちないテスト。close の警告は新しい事実を足さない。
- 2 (P2 3 件・P3 2 件): Darwin の `close` は相手の reset の後に ECONNRESET を返しうる (未実測)。外から閉じられた fd が shutdown と close の 2 回の警告になる。lock の中から報告すると自己 deadlock する。TCP_NODELAY は「接続ごとに 1 回」ではなく「候補の descriptor ごとに 1 回」。同じ transport を 2 つの session が受け取ったら最初の sink を使う。

採らなかった指摘と理由:
- 4: 強制終了の経路で `lock.try()` を使う案は採らない。stderr が詰まっていれば今も `write(2)` で止まるので、lock を足しても新しい止まり方は増えない (レビューも「許容できる」と判定)。
- 3: `closeReporting` の再入の競合 (後から来た呼び出しが `.notAttempted` を受け取り、本当の失敗を見ない) は直さない。187 より前からある形で、`withTree` が後から来る側になる狭い時間差でだけ起きる。この警告を取りこぼすだけで、error の伝わり方は変わらない。
- 3: `SMBOperationCloseOutcome.startedOnly` の名前の重複は残す。disposition と outcome は別の層の型で、片方から作る 1 か所でしか対応しない。

## 進捗

- [x] 1 / 2 / 3 / 4 の方針を決める
- [x] 4: 「fix(cli): 進捗の行が開いている間に出す Warning / Error の行を、新しい行から始める (issue 253)」
- [x] 3: 「fix(session): withTree が投げる error の陰で失敗した tree の後片付けを tree_cleanup_failed で知らせる (issue 253)」
  - `guard !isClosed` の経路を join に変える案は採らなかった。`SMBClientCloseReconnectRaceTests.testCloseWaitsForScopedTreeSetupAndOwnsPublishedChild` が、
    close が子の tree を引き取り、`withTree` が TREE_DISCONNECT の完了を待たずに `connectionLost` を返す形を決まりとして守っている (join にすると 3 秒の時間切れで落ちた)。
    この経路の TREE_DISCONNECT は `performClose` の `closeIfMatching` が結果を捨てるので報告されない。session が接続を閉じる途中で起きるので、
    失敗の多くは接続の終わりで、報告しても close の警告と重なる。理由は `withTree` のコメントに書いた
  - `SMBClientSession.close` が body の実行中に走る経路のテストは足していない。`close()` で warn にする退行は
    `testClosingTheTreeInsideTheWithTreeBodyReportsTheCleanupFailureOnce` が捕まえるが、`closeIfMatching` で warn にする退行を捕まえるテストは無い
- [x] 1: 「fix(local): download が消せずに残した一時ファイル・staging・backup を local_cleanup_failed で知らせる (issue 253)」と
  「fix(local): 取り消しで消せなかった一時ファイルを close の後にもう一度消し、そのときだけ警告する (issue 253)」
  - 変異 (Linux の container、`mutate-verify`) で赤を確かめた: 取り消しで install 中のファイルも消す・報告を lock の中へ移す・lstat を外す・
    宛先の名前ごと出す・戻しの失敗を報告しない・session の download に `defer` の削除を戻す (6 本、想定したテストで赤)。
    修正の分は 2 周目の節に書く
  - 反証レビュー (opus 1 体、36a7d3b): P1 なし。採った指摘は 2 つ目の commit の message に書いた
    (取り消しの削除が失敗した後に消し直さない回帰 (P2)・lstat の errno・session の handler と task-local の区別・`smbee-` を含む宛先・Linux の配線・one-shot の警告の形・コメントの誤り)
  - 採らなかった指摘 (範囲外。前からある形):
    - atomic な `downloadDirectory` の staging は取り消しの時点では消さず、catch (transport の後片付けの後) で消す。smbcli が Ctrl-C から 5 秒で終わると、staging は警告なしで残る
    - macOS の `replaceItemAt` が失敗して元の宛先を一時の場所に残す形 (`NSFileOriginalItemLocationKey`) は `local_restore_failed` の対象外。DocC は戻しの警告を Linux に限って書いている。macOS の実際の挙動は未確認
    - atomic で staging の中の一時ファイルも staging も消せないとき、警告が 2 件出る (名前はそれぞれ違うので、別の残骸として読める)
  - 1 周目の修正 (61c32af) の変異 5 本 (取り消しの失敗を消し直さない・前から名前を探す・handler を報告の時点で読む・Linux の配線に何もしない cleanup・
    session の download を one-shot の cleanup に替える) は、どれも想定したテストで赤
  - 2 周目の反証レビュー (opus 1 体、61c32af): 本番の挙動を壊す順序は見つからなかった。テストの素通り 2 件 (P2) と文書のずれを
    「test(local): 開いたファイルの削除を断る FS を模して、close の後の消し直しと取り消した install を固定する (issue 253)」で直した。
    1 周目の commit に書いた「lstat の判定はテストできない」は誤りで、ELOOP と ENOTDIR で固定した
  - 取り消しの削除が失敗した後、error の経路が走る前にプロセスが終わると警告なしで残る (`SMBDownloadTemporaryFileRemoval` のコメントと DocC に書いた)
  - 採らなかった: download の途中で宛先の親ディレクトリを移すと、移した先の一時ファイルは警告なしで残る (path で lstat するので ENOENT になる)。
    前からある形で、利用者が自分で移したディレクトリの取りこぼし
- [x] 2: 「fix(transport): POSIXSocketTransport が捨てていた失敗を、その session の警告として知らせる (issue 253)」と
  「fix(transport): Darwin の EINVAL で TCP_NODELAY の警告を出さず、session が消えた後の close の警告も届ける (issue 253)」
  - 変異 4 本 (errno を絞らない・1 回の印を外す・sink を後から上書きする・TCP_NODELAY の警告を消す) は、どれも想定したテストで赤
  - 反証レビュー (opus 1 体、b478d00): lock の中から sink を呼ぶ経路と、印を付けて報告しない経路は無かった。採った指摘は 2 つ目の commit の message に書いた。
    Darwin の `setsockopt(TCP_NODELAY)` は自分の shutdown の後と相手の RST の後に EINVAL を返す (macOS 27.0.1 で 2026-12-07 に実測。
    loopback の TCP、相手の FIN の後は成功)。これを数えないことにした。ECONNRESET は観測していないので足していない
  - 報告するのは「知らない descriptor」の 4 か所 (release_unknown_lease・finish_unknown_candidate・terminal_unknown_descriptor・shutdown_unknown_descriptor)。
    「決めたこと」の「lease の不変条件の破れ」より狭い。`assert(record.leaseCount > 0)` (release と finish) と `assert(record.shutdownRequired)` は release ビルドでは黙ったまま
  - 採らなかった:
    - session を通らない transport (`SMBProbe` が作るもの) は何も報告しない。以前は `SMBEE_DEBUG` のとき TCP_NODELAY の失敗を stderr に出していた。DocC に書いた
    - `connectBlocking` の `installConnectingDescriptor` が失敗する枝のテストは無い (起きる頻度が低い)
    - shutdown が EBADF / ENOTSOCK を返した fd も直後に close する (前からある形)。再利用された他人の fd を閉じうる。今は警告で気づけるようになった。直すなら別の issue
- 3 周目の反証レビュー (opus 1 体、0231384 と 6eed686): P1・P2 は無く、P3 だけ。
  「docs(warning): handler が session の deinit から呼ばれることを書き、transport の警告のテストの待ちに上限を付ける (issue 253)」で直した
  (handler が手放した session の deinit から呼ばれること・待ちの上限・fd 番号の再利用・doc のずれ)
  - 2 周目の修正の変異 (Linux の container): close の前に消し直す・取り消しの削除が断られた後に install へ進む・lstat の失敗を全部「無い」と読む・ENOTDIR を外す・
    TCP_NODELAY の EINVAL も報告する・sink を `[weak self]` に戻す・sink を lock の中で呼ぶ・live の close が 0 を返す・shutdown の ENOTSOCK を外す
  - 採らなかった: handler の再入のテストは shutdown の失敗の経路だけを通る。どの経路も同じ private の `warn` を通るので、`warn` を lock の中に入れる退行は捕まえる
- CI (eaaaf3d) の `swiftlint-analyze` (unused_import) が、2 の commit で足した `Tests/SMBeeTests/SMBTransportWarningTests.swift` の `import Darwin` を落とした
  (macOS では XCTest が Foundation を通じて Darwin を再 export する)。「fix(test): SMBTransportWarningTests の使われない import Darwin を外す (issue 253)」で
  `#if canImport(Glibc)` の形にした。verify-agent-push eaaaf3d (issues だけの commit なので 781463a の run を使う) で落ちたのはこの job だけで、E2E・Performance は緑。analyzer はこの Mac で動かないので CI で確かめる

## 反証レビュー (2026-12-06、opus の read-only サブエージェント 1 体)

187 の HEAD (ce120ac) に対して。指摘 12 件: 1 の成功の経路の ENOENT (P1)・SMBClientAPI の catch に session が無い・staging は download のもの・`.failed` に error でない値が入る・
DocC が 187 の時点で TREE_DISCONNECT について誤っている・`closeIfMatching` の漏れ・`close` / `shutdown` の戻り値・149 との重なり・4 の `Error:` の行と前提・テストの差し替え口・再接続の試行の失敗・「static な関数」の誤り。
全部を本文に反映した (DocC の誤りは 187 の commit で直した。再接続の試行の失敗は 189 が既に「試行ごとの失敗を warn に出す」を持つので、そちらを指した)。
壊せなかった主張: helper の呼び出し元の 4 ファイル (Tests は 0 件)、backup の戻しが `try?` のまま、`SMBOperationCloseOutcome` の 2 つの case、`withTree` が後片付けの結果を捨てる経路と成功の経路の `cleanupFailed`、
`performTreeCleanup` の catch で warn にすると二重になること、transport の lease の `assertionFailure` が 4 か所、進捗の `\r`、187・188・149 の参照、列挙した箇所が HEAD に全部残っていること。
- 187 は 2026-12-06 に done (verify-agent-push db56d00 rc=0、Test・E2E・Performance は 90ffe67)。ここに挙げた失敗は 187 の外
- 188 は 2026-12-06 に done (verify-agent-push 3c0701a rc=0)。ここに挙げた失敗は 188 の外
