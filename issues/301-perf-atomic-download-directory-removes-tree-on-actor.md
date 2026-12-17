# 301 (perf): atomic の downloadDirectory が、木の差し替えと削除を SMBClientSession の actor の上で同期に回す

起票日: 2026-12-18

## 概要

`SMBClientSession.downloadDirectory(atomic: true)` は次の 2 つを、`SMBClientSession` の actor の中で同期に呼ぶ。

- 成功したとき: `smbInstallDownloadedItem(stagingDirectory, at:overwrite:)` で staging の木を宛先と差し替える。
- 失敗・取り消しのとき: `cleanup.remove(stagingDirectory)` で staging の木を消す。

どちらも木のファイルの数に比例する削除を含む。その間 actor は塞がり、同じ `SMBClientSession` への別の呼び出し (`close()`・`list`・`read` など) は待たされる。
協調プールのスレッドも 1 本埋まる。288 の G5 (performance) で見つけた。

## 詳細

- 場所:
  - `SMBClientSession.downloadDirectory`
  - `SMBLocalDownloadInstallation.swift` の `smbReplaceItem`。Darwin は `replaceItemAt`、Linux は `smbReplaceItemByMoving` で、その中の `cleanup.remove(backup)` が古い木を消す。
  - `SMBLocalTransferHelpers.swift` の `SMBLocalCleanup.removeReportingLater`
- 発火条件:
  - (a) `atomic: true, overwrite: true` で、ファイルの多い既存のローカルディレクトリへ download する。Darwin の `replaceItemAt` が古い木を消してから戻るかは測っていない。
  - (b) `atomic: true` で多くのファイルを staging した後に、失敗・取り消し・`recursiveOperationIncomplete` で終わる。
- 見積もり (実測していない):
  - 1 ファイルの unlink を 10〜50 µs とみると、10 万ファイルで 1〜5 秒、actor が塞がる。
  - 起きるのは atomic の downloadDirectory 1 回につき 1 回。転送全体に占める割合は小さいが、その間は同じ session の他の呼び出しと `close()` が秒の単位で止まる。
- 木の差し替えと削除のほかに、ファイルごとの確定 (`smbInstallDownloadedItem` / `smbInstallDownloadedFileSkippingExisting` の rename) と、一時ファイルの削除
  (`SMBDownloadTemporaryFileRemoval.removeAfterFailure`) も actor の上で同期に走る (`downloadCore` は actor に isolated、`smbDownloadThroughTemporaryFile` は `#isolation`)。
  これらは 1 回が小さいので、所要を決めるのは木の削除。
- DocC の Callbacks.md は「SMBee also keeps local file reads and writes on independent I/O queues」と書く。204 が `SMBLocalFileIO` へ移したのは upload の source と download の sink の write だけで、
  上のローカルの操作は actor の上に残っている。
- one-shot の `SMBClient.downloadDirectory` も同じ関数を通るが、one-shot の actor は外から呼べないので、他の呼び出しと `close()` が止まる影響は無い。残るのは協調プールのスレッドを 1 本ふさぐことだけ。

## 対応方針 (未決。判断が要る)

- 差し替えと削除を `SMBLocalFileIO.run` (または actor の外の Task) へ移す。
- 282 で入った「確定が始まったら巻き戻さない」順序 (確定の直前の `Task.checkCancellation()`) を保つ必要がある。actor の外へ出すと、確定中の取り消しとの順序が今と変わるので、282・290 と一緒に決める。
- 再現テストの案:
  - `SMBDownloadTestSeams.$removeLocalItem` に、semaphore で止まる削除を入れる。
  - 一時ファイルを伴わない形で失敗させる (後のディレクトリの list の失敗、最後の `onAction` での取り消し)。
    `removeLocalItem` は同じ Task の中のローカルの削除を全部通すので、READ の失敗にすると、先にファイルごとの一時ファイルの削除で止まり、木の削除を見られない。
  - semaphore で協調プールのスレッドをふさぐので、core の少ない runner で `close()` を投げる側まで止まらないかを確かめる (未確認)。
  - 削除が止まっている間に、同じ `SMBClientSession` に別の Task から `close()` を投げ、それが戻らないことを確かめる。直した後は戻る。

## 関連

282 (取り消しの後の確定)・290・done/204 (ローカルの I/O を `SMBLocalFileIO` へ移した)・288 (監査の記録。G5)

## 進捗

- [ ] 282 と一緒に順序を決める
- [ ] 再現テストを書き、直して変異で red を確かめる

## 進捗

- 方針の反証 (opus, 2026-12-18): 「282・290 の順序が決まるまで止める」は誤り。282 (「配置に入った後の移動・置換は中断／ロールバックしない」) と 290 は済んでいて、
  残る決定は無い。`SMBLocalFileIO.run` は取り消しを見ない continuation なので、「取り消しを確かめてから配置し、巻き戻さない」順序はそのまま保てる。
- [x] commit「fix: atomic の downloadDirectory の木の差し替えと staging の削除を session の actor の外で回す (issue 301)」。
  `SMBClientSession.downloadDirectory` の `smbInstallDownloadedItem` と失敗時の `cleanup.remove(stagingDirectory)` を `SMBLocalFileIO.run` で回す。
  削除は投げないので、`SMBLocalFileIO.run` に投げない overload を足した (`unused_try_optional` が捨てる `try?` を止める)。
  差し替えの中で読む差し込み口は無い (`SMBLocalCleanup` は `removeLocalItem` を作るときに取る) ので、task-local の差し込み口は queue に移っても効く。
- テスト `SMBSessionDirectoryTransferTests.testRemovingAFailedAtomicStagingTreeLeavesTheSessionFreeForOtherCalls`: 根の CREATE を拒ませて失敗させ、
  staging の削除を semaphore で止め、その間に同じ session の `wireSessionForTesting()` を呼ぶ。直す前は 5 秒の待ちが切れて red。
- 残したもの (直さない): ファイルごとの確定の rename と一時ファイルの削除は 1 回が小さいので actor の上のまま。
