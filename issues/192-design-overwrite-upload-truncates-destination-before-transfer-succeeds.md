# 192 design: 上書きの upload / copy は CREATE で宛先を切り詰めるので、途中の失敗で元の内容を失う

起票日: 2026-12-05
関連: [173](done/173-bug-smbcli-transfers-leave-temp-files-on-ctrl-c.md), [170](170-bug-upload-resume-leaks-file-id-when-query-info-fails.md), [163](163-chore-entry-parity-audit-low-findings-and-rejections.md), [195](195-chore-error-handling-audit-low-findings-and-rejections.md)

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

## 進捗

- [x] CREATE の disposition と resume の続きの決め方を実コードで確かめた (反証レビュー 2026-12-05)
- [ ] 方針をユーザーに伺う
- 2026-12-06: 173 は done (smbcli の Ctrl-C で転送を取り消し、一時ファイルを片付けて SIGINT で終わる)。この issue の残りは継続
