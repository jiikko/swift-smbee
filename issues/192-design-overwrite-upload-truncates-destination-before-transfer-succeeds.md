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

## 進捗

- [x] CREATE の disposition と resume の続きの決め方を実コードで確かめた (反証レビュー 2026-12-05)
- [ ] 方針をユーザーに伺う
