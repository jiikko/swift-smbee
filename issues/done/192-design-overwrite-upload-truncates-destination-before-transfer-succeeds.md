# 192 design: 上書きの upload / copy は CREATE で宛先を切り詰めるので、途中の失敗で元の内容を失う

起票日: 2026-12-05
関連: [173](173-bug-smbcli-transfers-leave-temp-files-on-ctrl-c.md), [170](170-bug-upload-resume-leaks-file-id-when-query-info-fails.md), [163](163-chore-entry-parity-audit-low-findings-and-rejections.md), [195](195-chore-error-handling-audit-low-findings-and-rejections.md)

## 概要

上書きの upload (`SMBClientSession.upload(fileURL:)`・`upload(data:)`・one-shot の `SMBClient.upload`) と `copyFile` は、宛先を `SMB2CreateRequest.upload(path:overwrite:)` で CREATE してから書く
(disposition は `overwrite ? 0x5 (FILE_OVERWRITE_IF) : 0x2 (FILE_CREATE)`。`copyFile`・`upload(data:)`・`upload(totalBytes:nextChunk:)`・`upload(fileURL:)`・one-shot が同じ値)。CREATE の時点で宛先の元の内容は消えるので、途中で失敗する (接続の断・取り消し・容量不足・local の読み取りの失敗) と、
**元の内容は戻らず、途中まで書いた宛先が残る**。download の側は一時ファイルに書いてから入れ替える (173) ので、向きで扱いが違う。

## 発火条件

- 既にあるファイルへ上書きで upload している途中に接続が切れる・Ctrl-C する・サーバの容量が尽きる。宛先は元より短い (または壊れた) 内容になる
- 単一ファイルの `resume: true` は、残っている prefix を全 byte、local と比べてから続ける (合わなければ `remote upload resume prefix does not match local source`) ので、途中まで書いた宛先を続きに使うのは正しい。
  size だけで判定するのは directory の resume (`remoteFileMatchesSize`。DocC も size-based skip と書く) で、全 byte を書いた後に flush や検査で失敗して size が合ったまま残った宛先は、次の実行で飛ばされる
- 新しく作る宛先 (上書きでない) でも、失敗の後に途中までのファイルが残る
- 実行では再現していない (コードを読んで導いた)

## 対応方針 (設計の判断。実装の前にユーザーに伺う)

**ユーザー決定 (2026-12-06): 案 3** (一時の名前へ書いてから rename で入れ替える option を足し、指定しなければ案 2 の挙動と契約の記述)。

1. **一時の名前へ書いてから rename (置き換えあり) で入れ替える**。失うもの: rename の権限が無い share で上書きできなくなる。宛先の file ID・hard link・作成日時・ACL・
   alternate data stream が引き継がれない。CHANGE_NOTIFY で見ている側には書き換えではなく rename の通知が出る。失敗の後に一時ファイルが残る場面が増える
2. **今の形を残し、契約として書く**: 失敗の error か DocC に「宛先は途中の状態で残る」と書く。新しく作った宛先は失敗のときに消す (best-effort)。
   失うもの: 上書きの途中の失敗で元の内容を失う点は変わらない
3. 1 を option (`atomicReplace` など) として足し、指定しなければ 2 のまま。失うもの: 公開の API が増える

どれを採っても、directory の resume の size だけの判定が「失敗して残った宛先」を飛ばす点をどうするかを決める。

## テスト

- 上書きの upload の途中で WRITE を失敗させ、採った方針どおりの宛先の状態 (元の内容が残る / 新しく作った宛先が消える) を fake の台本で assert する
- wire が変わるので、commit してから `make test` → `bin/e2e/container-samba.sh` → `make smoke`

**ユーザー決定 (2026-12-06、反証レビューの後)**:
- directory の resume: resume のときだけ 1 file ずつ atomic (一時の名前へ書いて rename) で上げる。size が合う宛先は書き終えたものになる
- atomicReplace を足す入口: `SMBClientSession` の upload 3 つ・`copy` と、`SMBClient` / `SMBee` facade の one-shot upload。smbcli の `put` / `cp` の flag は別 issue
- atomicReplace を指定しないときに新しく作った宛先を消す方法: 閉じる前に自分の handle で FileInternalInformation を取り、開き直して同じ番号のときだけ消す (番号が 0 なら消さない)。単一ファイルの resume の経路は対象から外す

## 設計案の反証レビュー (2026-12-06、opus の read-only サブエージェント 1 体)

設計案: 内部の 1 つの核 (宛先を開く / flush の後に確定 / 失敗で捨てる) に upload 3 つ・copy・one-shot の data upload を寄せ、
atomic は同じ親 dir の一時の名前へ FILE_CREATE (WRITE_DATA | READ_ATTRIBUTES | DELETE) で書き、同じ handle の SET_INFO FileRenameInformation
(replaceIfExists = overwrite) で入れ替える。resume と atomicReplace は同時に指定できない。

崩れた点 (設計へ取り込む):
- 新しく作った宛先を失敗で消す処理は、単一ファイルの resume の経路 (`openForUploadResume` が宛先を FILE_CREATE で作る) を対象から外す。外さないと次の resume が 0 byte から始まる
- 「directory の resume の size だけの判定は DocC に書くだけ」の推奨は前提が誤り: size が合っても中身が欠けうる。
  (1) WRITE の pipelining で、前の offset が失敗し後ろの chunk が届くと、穴を残して size が total になる (`docs/api-stability.md` の WRITE pipelining の項)
  (2) `upload(fileURL:)` が `local source file changed during upload` で失敗したとき、全 byte を書いた後なので、混ざった内容が size 一致で残る
- 後片付け (一時ファイルの delete、照合の QUERY / SET_INFO) は、取り消された task の中で送ると取り消しに巻き込まれる (コードからの推定、実行は未確認)。
  `bestEffortClose` と同じく detached で走らせる
- 一時の名前は `.smbee-<UUID>.tmp` に固定する (宛先の名前を含めない)。含めると名前の長さの上限に早く当たり、`:` を含む名前が ADS の指定になり、`_` で始まる名前が `._` (AppleDouble) と重なる
- rename の後の close は best-effort にし、失敗しても捨てる処理へ回さない (rename の済んだ宛先を消さない)
- one-shot の `SMBClient.upload(fileURL:)` は session の upload を呼ぶだけなので、第 1 段の範囲を session だけに限る理由は弱い
- 「失うもの」に足す: 宛先を他の client が開いていると rename が ACCESS_DENIED / SHARING_VIOLATION になりうる (記憶による、未確認。E2E で確かめる)。
  親 dir への作成の権限と、一時的に元と同じだけの空き容量が要る。宛先が directory のときと overwrite: false の衝突は、転送を終えた後に分かる。symlink の宛先はリンク先でなくリンクそのものを置き換える
- 新しく作った宛先を消す照合 (FileInternalInformation の IndexNumber) は、両方 0 なら照合できないとして消さない

崩せなかった点: rename に DELETE が要る (既存の `.rename(path:)` と揃う)、share access 0x7 は自分の handle が rename と他の client の read を妨げない、
CreateAction は CREATE の応答の header + 4、UUID の一時の名前を path で消しても他の client の file を消さない、resume と atomic の同時指定を断る。

## 実装の反証レビュー (2026-12-06、opus の read-only サブエージェント 4 体: 壊す / 素通り / 回帰 / 仕様と文書)

全数: 29 件 (P1 1・P2 9・P3 19)。重複 (同じ指摘を別の観点が出したもの) 5 件を除くと 24 件。採る 22 件・一部だけ採る 1 件・記録だけ 1 件。

採る:
- **取り消しのテストが素通りだった (P1)**: `SMBUploadTargetTests` の session は認証していないので、取り消しを断る経路 (`enqueuePostAuthRequest` の
  `transferTicket == nil && Task.isCancelled`) を通らない。detached を外す変異が緑のままだったのはこのため。認証済みの session (`SMBClient.connect` + `SMBValidateNegotiateScriptTransport`) で取り消しのテストを組み直す
- **後片付けに期限が無い (P2)**: 新しい後片付けの要求 (QUERY_INFO・CREATE・SET_INFO・path での delete) は cleanup の期限 (5 秒) の外で、
  detached の task は `SMBOperationDeadline.operationContext` を引き継がない。`requestTimeout: nil` の session では止まった server を待ち続ける。
  `disconnect(treeId:)` と同じく `SMBOperationDeadline.run(timeout: cleanupTimeout, …)` で後片付け全体に 1 つの期限を付ける
- **「巻き戻さない」と書いた文書が 4 か所残る (P2)**: `docs/api-stability.md`・`SMBOperationDeadline` の doc・`ErrorsAndCancellation.md`・README。新しく作った宛先は失敗で消える、と直す
- **atomicReplace の DocC が失うものを書き落としている (P2)**: 後片付けは best-effort (接続が切れると `.smbee-<UUID>.tmp` や途中まで書いた新しいファイルが残り、ログにしか出ない)・
  rename の応答を失うと、入れ替えが済んだのに error になる・CHANGE_NOTIFY には rename が出る・単一ファイルの resume は消さない・atomicReplace を持つ入口の名前・
  失敗した resume でない upload の新しいファイルは消えるので、後の `resume: true` は 0 byte から始まる・directory の resume は作成と rename の権限が要り、一時ファイルが残りうる
- **copy・fileURL・ストリーミングの失敗の経路を通るテストが無い (P2)**: 既存の失敗のテストは CreateAction 0 (実 server は FILE_CREATE にこれを返さない) なので、新しく作った宛先を消す処理を通らない。
  CreateAction 2 で失敗するテストと、atomic な copy の失敗のテストを足す
- **E2E が取り消しと「既にある宛先を残す」を見ていない (P2・P3)**: 取り消し (atomic と新しいファイル)、既にある宛先への失敗、予期しない error で dir を残さない形を足す。
  宛先を別の session が開いているときの rename も E2E で測る
- **rename の応答を失うと `cleanup_incomplete` を誤って出す (P3)**: path での delete が not found なら、別の step 名 (`temporary_missing`) で出す
- **ストリーミングの atomic な upload が、途中で終わったストリームを確定する (P3)**: `atomicReplace` のときは、受け取った byte 数が `totalBytes` と違えば確定しない
- **ログに remote の path が平文で出る (P3)**: 既存の debug / perf のログは path を出さない。一時ファイルは名前 (`.smbee-<UUID>.tmp`) だけ、新しく作った宛先は file ID の先頭だけを出す
- **directory の resume のテストが SET_INFO の有無しか見ない (P3)**: 一時の名前・FileInfoClass 10・ReplaceIfExists・rename 先を見る
- **one-shot の upload が atomicReplace を渡すかを見るテストが無い (P3)**: `SMBClient.upload(data:)` で 1 本足す
- **IndexNumber が使い回されうる (P3)**: 照合の窓を閉じる (下)。コメントを、確かめていること (同じ file ID か) に直す
- **symlink の宛先と、開かれた宛先の rename の記述が未確認 (P3)**: 開かれた宛先は E2E で測る。symlink の文は消す
- **issue 251 の漏れ (P3)**: `mput` も `SMBClientSession.upload(fileURL:)` を使う。`get` の一時ファイルは 173 より前からある。`put -r --resume` の権限の変化を書く
- **README の selector が古い (P3)**

一部だけ採る:
- **IndexNumber の照合は、他の client が同じファイルをその場で上書きしたことを見分けられない (P2)**: 自分の handle を閉じてから開き直すまでの間に、
  他の client が消して作り直すと inode が使い回されて番号が一致しうる。この窓は、照合用の handle を自分の handle を閉じる前に開いて閉じる (自分の handle が開いている間は番号が使い回されない。
  CREATE は oplock を要求しないので、自分の 2 つ目の open が自分に oplock break を起こすこともない)。
  採らない部分: 他の client が自分の handle が開いている間に同じファイルへ書いた (FILE_OVERWRITE_IF で同じ inode を開いた) 場合は見分けられない。
  見分けるには upload の open で書き込みの共有を断る必要があり、upload 中に他の client が同じファイルを書けなくなる (全部の呼び出し元の挙動が変わる)。
  同じ新しい path へ 2 つの client が同時に書くと、消さなくても中身は混ざる。再提起するなら、同じ path への同時の upload で、片方の遅い失敗 (flush の後) がもう片方の完了したファイルを消すことを E2E で再現して添える

記録だけ:
- **既存の失敗のテストの fixture が CreateAction 0 のまま (P3)**: 既存のテストの意図 (宛先の close だけ) は変わらないので書き換えない。新しく作った宛先を消す経路は、上の CreateAction 2 のテストで通す

## 直した実装の反証レビュー (2026-12-06、opus の read-only サブエージェント 3 体: 壊す / 素通り / 回帰と文書)

全数: 22 件 (壊す 4・素通り 8・回帰と文書 10)。同じ指摘を別の観点が出したもの 2 件を除くと 20 件。採る 12 件・一部だけ採る 2 件・記録だけ 6 件。

採る:
- **期限で接続ごと切れる (壊す P2)**: 後片付けを `SMBOperationDeadline.run(timeout: cleanupTimeout, …)` で包むと、その期限が各要求の record に入り、
  期限を過ぎて取り消した要求は `wireDrainGrace` を待たずに接続を終わらせる (`cancelPostAuthRequest` の `min(graceDeadline, operationDeadline)`)。
  `SMBSession.runDetachedCleanup` は operation の期限を使わず、後片付けと `cleanupTimeoutSleeper` を task group で競わせ、期限なら後片付けを取り消す形にした。
  テスト `testCleanupThatGetsNoAnswerIsCancelledAtTheCleanupTimeout` が、期限を持つ record が 0 件なことと、期限の時点で接続が閉じていないことを見る
- **後片付けの待ちが cleanup timeout で終わらない (回帰 P2-1・壊す P3、同じ指摘)**: 取り消した要求の呼び出し元は、最終応答か `wireDrainGrace` の期限まで戻らない
  (operation barrier を待つ)。同じ FileId の CLOSE もその後ろで待つ。期限で待たずに返す形を一度入れたが、下の 3 回目のレビューの P2 で戻した。
  今は、期限で後片付けを取り消し (新しい要求は CLOSE のほかに出さない)、送った要求が最終応答を受けるか `wireDrainGrace` (60 秒) の期限で接続が終わるまで待ってから返す。
  DocC の「cleanup timeout で終わる」をこの形に直した
- **時間切れのテストが本番の時計の実装でも緑になりうる (素通り P2-1)・sleeper の登録の競争 (素通り P3-3)**: session の仮想の時計で `cleanupTimeout: 600 秒` にし、
  期限の sleep が登録されたことを待ってから進める。期限の timer を外す変異 (`notimer`) が赤
- **E2E の rename の場面で、失敗の枝の期待値 `[]` が「無傷」を確かめていない (素通り P2-2)**: 前の場面が宛先を空にしていた。場面の前に中身の分かる内容を書き、失敗ならそれが残ることを見る
- **E2E の取り消しの場面が 2 通りの形で緑になる (素通り P2-3・回帰 P3-6 の 3 点目)**: upload の結果が取り消しか接続の断であることを見る。接続が閉じたら、新しい接続で残ったものを出して消し、次の場面へ進む
- **「巻き戻さない」の例外が条件と一時ファイルを落としている (回帰 P3-1)**: `SMBOperationDeadline` の doc・`ErrorsAndCancellation.md`・`docs/api-stability.md` に、best effort と `atomicReplace` の一時ファイルを書いた
- **`SessionsAndTrees.md` の FLUSH の段落 (回帰 P3-2)**: 失敗の後、作った宛先は消え、`atomicReplace` なら宛先は元のまま、を足した
- **DocC が `SMBClientSession.copyDirectory` に触れていない (回帰 P3-3)**: 「both `copyDirectory`」にした
- **期限のログが、何も残さない target でも `cleanup_incomplete` (回帰 P3-4)**: 作った宛先か一時ファイルがあるときだけ `cleanup_incomplete`、それ以外は `cleanup_unexpected`。
  作った宛先の側はテストで見る。作っていない宛先の側は、後片付けの期限と CLOSE 自身の期限が同じ時刻に来て順番が決まらないので、テストを置いていない
- **CHANGE_NOTIFY の記述が足りない (回帰 P3-5)**: 一時ファイルの作成と書き込みの通知も出る、と書いた
- **CREATE の応答待ちで取り消すと、abandon が呼ばれずファイルが残る (素通り P2-4・壊す P3、同じ指摘)**: DocC に「空の新しいファイルか一時ファイルが残り、ログも出ない」と書いた。
  コードでは直さない: 応答を待たずに取り消した CREATE の FileId は呼び出し元に返らないので、消す対象を持てない。再提起するなら、取り消した CREATE の遅れて届いた応答の FileId を
  session が閉じる経路 (cleanup ledger) から、upload の後片付けへ渡す設計を添える

一部だけ採る:
- **時間切れのテストに期限の後の CLOSE・atomic の枝が映らない (素通り P3-2)**: 期限の後、`wireDrainGrace` の期限で接続が終わるまで upload が返らないこと、
  その間 CLOSE が出ていないこと、返った後のログが `query_created`・`deadline` の順になることを見る。atomic の枝は同じ `runDetachedCleanup` を通るので、別のテストは置かない
- **rename の結果を E2E が print だけしている (回帰 P3-6)**: rename の成否は server ごとに違ってよいので assert しない。結果に合う中身 (成功なら新しい内容、失敗なら前の内容) を assert する。
  DocC の「Samba let it through」は、container Samba (smb302-encrypted-required) の E2E の出力 `atomic rename over a destination another client holds open: succeeded` (2026-12-06) で確かめた

記録だけ:
- **(推測) Samba の IndexNumber は inode の下位 32 bit (壊す P3)**: 照合は、自分の handle が開いている間に同じ path を開いた 2 つの番号を比べる。path が自分のファイルを指していれば一致し、
  別のファイルを指していて番号の下位 32 bit まで一致する場合だけ誤って消す。再提起するなら、そう番号を付ける server と、その衝突を作る手順を添える
- **時計の区別 (素通り P3-1)**: operation の期限を使わなくなったので当たらない
- **`unansweredRequests` が `InMemoryTransport.allowedUnansweredRequests` と同じ概念 (素通り P3-4、nit)**: 認証済みの台本 (VALIDATE_NEGOTIATE を含む) は `SMBValidateNegotiateScriptTransport` にしか無い。
  2 つの transport を 1 つにまとめるのはこの issue の外
- **(未確認リスク) 作ったかの判定を CreateAction == 2 だけに頼る (回帰 P3-7)**: 既にあるファイルを FILE_OVERWRITE_IF で開いて FILE_CREATED を返す server では、失敗の後に既にあった宛先を消す。
  MS-SMB2 2.2.14 は FILE_OVERWRITTEN (3) を定める。確かめたのは Samba だけ (E2E の `observed10`)。macOS SMBX・Windows・NAS は未確認
- **directory の resume で宛先が directory のときの error の種類が変わる (回帰 P3-8)**: CREATE の `fileIsADirectory` から、転送の後の rename の失敗に変わる。
  DocC は「finds a directory at the destination only after the transfer」と書く。error の種類の違いは受け入れる (resume のときだけ atomic にする、のユーザー決定に伴う)
- **one-shot で resume と atomicReplace を同時に指定すると、接続してから断る (回帰 P3-9)**: 「before anything is sent」は session のメソッドの doc にしか書いていないので、文書と食い違わない

## 期限の返り方の反証レビュー (2026-12-06、opus の read-only サブエージェント 1 体)

期限で待たずに返す形 (`SMBFirstOutcome` で後片付けと期限を競わせ、期限なら後片付けを取り消して待たない) を攻めさせた。全数 5 件 (P2 1・P3 4)。

- **採る: 遅れて届いた SET_INFO の削除の予約が、やり直した upload のファイルを消す (P2)**: 作った宛先を消す SET_INFO の応答が cleanup timeout (5 秒) を越えると、呼び出し元は先に戻る。
  呼び出し元が FILE_OVERWRITE_IF で同じ path へやり直すと同じファイルを開くので、遅れて効いた削除の予約が、やり直しの書いたファイルを最後の handle を閉じたときに消す
  (やり直しが別の接続、または server が SET_INFO を非同期に処理するとき)。データを失う方が待ちより重いので、待つ形に戻した (上の「後片付けの待ち」の項)。
  変異 `earlyreturn` (待たずに返す形) が、期限の後 50 ms の間に `step=deadline` が出ないことを見る assert で赤になる
- **当たらなくなった: 同じ接続のやり直しが最大 60 秒 DELETE_PENDING で失敗する (P3)・`SMBFirstOutcome.value()` の 2 度呼び (P3)**: 待つ形では、呼び出し元が戻る前に SET_INFO が決着する。`SMBFirstOutcome` は消した
- **記録だけ: 照合用に開き直す CREATE を取り消すと、遅れて届いた応答の handle (DELETE の権限つき) が session の終わりまで残る (P3)**: 取り消した CREATE 全般の既存の穴
  (CREATE には FileId が無く、遅れた応答の handle を閉じる経路が無い)。共有は 0x7 なので誰も止めない。直すなら CREATE の遅れた応答を閉じる経路を session に足す (この issue の外)
  → 2026-12-28: [067](../067-perf-partial-read-api-for-thumbnails.md) で経路を足した。閉じるのは、CREATE と READ を 1 つのフレームで送る先頭の読み取りだけ。ほかの CREATE の handle は今も残る。
  広げなかったのは、読み取り以外の操作の挙動が変わるため (delete-on-close で開いた handle を閉じると、取り消したはずの削除が、session の終わりを待たずに実行される)
- **記録だけ: 期限の行 (`step=deadline`) は、期限の後に後片付けが済んだときも `cleanup_incomplete` と出る (P3)**: 期限の行は「期限に当たって取り消した」を表す。
  取り消した後に送ってあった SET_INFO が通ってファイルが消えることもある。成功の行を足すと、成功のたびにログが出るので足さない。残ったかは server の上で確かめる

## 進捗

- [x] CREATE の disposition と resume の続きの決め方を実コードで確かめた (反証レビュー 2026-12-05)
- [x] 方針をユーザーに伺う (上の「ユーザー決定」2 つ)
- 2026-12-06: 173 は done (smbcli の Ctrl-C で転送を取り消し、一時ファイルを片付けて SIGINT で終わる)。この issue の残りは継続
- [x] 実装: commit「feat(upload): atomicReplace と、失敗した upload が作った宛先・一時ファイルの後片付け (issue 192)」(2026-12-06 push)
  - `SMBUploadTarget` (開く・rename で確定・失敗で捨てる) に upload 3 つ・`copy`・one-shot の upload・directory の resume を寄せた
  - 後片付けは detached の task で、cleanup timeout で取り消し、送った要求の終わり (最終応答か wireDrainGrace) を待ってから返す
- [x] テスト: `SMBUploadTargetTests` 20 本 (3 回続けて緑)・full suite 1031 本 (skip 30) 失敗 0・strict lint 0 件・macOS の swift build
- [x] 変異 24 本すべて red (一覧は commit message)。期限の 3 本は予測した assert で落ちた: `earlyreturn` は「送った要求を待つ」、`opdeadline` は「期限を持つ record が 0 件」、`notimer` は「期限の sleep が始まる」
- [x] E2E (Linux container の Samba): `testAtomicReplaceAndFailedUploadCleanupAgainstRealServer` 緑。smoke の代わりに `SMBeeE2ETests` 全部を smb302-encrypted-required (22 本・skip 3) と smb311-signing-required (22 本・skip 9) で緑
  - `make smoke` はこの Mac に XCTest が無く回せない (SwiftLint の build plugin も sourcekitd を読めない)。smb422-reparse の profile (reparse point だけを見る) は回していない
- [x] CI: `bin/ci/verify-agent-push c4fda76` rc=0 (2026-12-06。Test / E2E / Performance / Issues すべて success・regression gate PASS)。c4fda76 は 7189c69 の実装に docs/coverage.md の 1 行を足した tip で、7189c69 の run は c4fda76 の push で取り消した
  - commit「docs(coverage): 失敗した upload の後片付けを best effort と atomicReplace の一時ファイルに合わせる (issue 192)」: refresh-on-session で見つけた docs の追従漏れ
- 残り: smbcli の `put` / `cp` の atomicReplace の flag は 251。lint-analyze は CI の `swiftlint-analyze` に任せる
