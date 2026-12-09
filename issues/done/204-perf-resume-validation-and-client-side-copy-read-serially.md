# 204 (perf): upload の再開の照合と client 側の copy が 1 MiB ずつ直列に往復する

起票日: 2026-12-05

## 概要

ふつうの read と upload は、複数の要求を同時に出す window の仕組み (`streamRead` など) に載っている。次の 2 つは載っておらず、要求 1 つの応答を待ってから次を出す。

- A. `upload(resume: true)` の、既に書いた分をローカルと比べる照合
- B. server 側の copy (COPYCHUNK) が使えないときの `copyFileClientSide`

performance 監査 (forge Minimum+。2026-12-05) の発見。**効果は見積もりで、実測は無い**。B は着手するかで調査の 3 体が割れた。

## 詳細

### A. 再開の照合

該当: `Sources/SMBee/SMBClientSession.swift` の `upload` の、`remoteSize > 0` のときの `while compared < remoteSize` のループ

- `session.readChunk` を 1 つずつ await し、`handle.read` で同じ長さをローカルから読み、`Array(local) == remote` で比べる (読み直した)。`Array(local)` は chunk ごとに `Data` を配列へ写す
- [done/036](036-data-integrity-upload-resume-does-not-verify-remote-prefix.md) の方針は「remote の prefix か、境界の overlap を読んで比べる」で、全部の byte を比べるのは upload の実装が選んだ形 (one-shot の download の再開は先頭 64 KiB だけを比べる)。
  この issue は比べる範囲を変えない。範囲を overlap に縮めれば照合はほぼ無くなるが、それはデータの保全の判断で、別に決める
- 見積もり (調査の報告): RTT 20 ms で直列だと約 50 MiB/s が上限。9 GiB まで書いた後の再開で、照合に約 3 分
- 発火条件: 大きいファイルの upload を再開するたび。途中まで書いた量に比例する

### B. client 側の copy

該当: `Sources/SMBee/SMBSession+Operations.swift` の `copyFileClientSide` (`readChunk` → `writeChunk` を 1 つずつ。読み直した)、同じファイルの `copyFile`・`copyDirectory`

- 見積もり (調査の報告): RTT 20 ms で約 25 MiB/s が上限 (READ と WRITE で 2 往復)
- 発火条件: resume key の要求か COPYCHUNK_WRITE の応答が `STATUS_NOT_SUPPORTED` か `STATUS_INVALID_DEVICE_REQUEST` のとき (`SMBServerSideCopyFallback.allowedStatuses`。反証レビューの報告)。ほかの status は error になり、client 側へは落ちない。
  **どの実サーバでこの 2 つが返るかは未確認** (Samba の profile では server 側の copy が通っている見込み)
- `copyDirectory` は、大きさが 0 でないファイルごとに resume key の IOCTL を打ってから落ちる。server 側の copy が途中で落ちたときは、client 側の copy が offset 0 から全体をやり直す

## 対応方針

1. A: 読み方だけを `streamRead` の window に載せる。比較は `withUnsafeBytes` で行い、`Array(local)` の写しを消す
   - ローカルのファイルの同期の読みを、session の直列の executor の上の callback の中で行わない (下の「関連する形」)。読みと比較は別の queue へ渡す
2. B: 着手は見送り、関数の直近に「直列であること・見送った理由・再提起の条件」をコメントで残す、を推す
   - 理由: 落ちる実サーバが未確認で、効果も未実測。READ と WRITE の window が同じ credit を取り合うので、credit が 1 のときに互いを待って止まらないかを先に確かめる必要がある
   - 再提起の条件: client 側へ落ちる実サーバの名前と、その経路の転送の速さの実測
   - COPYCHUNK が使えないと分かった tree を覚えて IOCTL を省く案: 今の落ちる条件は上の 2 つの status だけなので、覚えるのもその 2 つに限る (落ちる条件を広げるときに、一時的な失敗まで覚えないようにする)
   - [192](192-design-overwrite-upload-truncates-destination-before-transfer-succeeds.md)・[159](159-bug-file-copy-does-not-reject-same-source-and-destination.md) と同じ関数なので、順番を先に決める

### 関連する形: callback を session の executor の上で走らせる扱いが入口ごとに違う

- `SMBClientAPI.swift` の read stream の doc は「`onChunk` は session の直列の executor の上で走る。短く保つ」と書いている (読み直した)
- 調査の報告では、one-shot の download と `smbcli cat` は `onChunk` の中でファイル・標準出力へ同期で書き、`SMBClientSession` の download は `SMBDownloadSink` で別の queue へ渡している
- 利用者の I/O を伴う callback を executor の外へ出す部品を 1 つに決め、download・cat・A の比較を全部それに載せる。[125](../125-refactor-operation-bodies-copied-across-three-entry-layers.md) で入口を寄せるときの前提にする
- 未確認: 出力先のパイプが 60 秒を超えて止まったとき、届いていた応答より先に要求の時間切れの処理が走るか

## テスト

- A: 台本の transport で、照合の間に READ が 2 本以上同時に出ていることを assert する。食い違う byte が 1 つあれば失敗することは今のテストを残す。直列へ戻す変異で red を見る
- wire の挙動 (要求の出し方) を変えるので `make test` → `bin/e2e/container-samba.sh`

## 関連ファイル

- `Sources/SMBee/SMBClientSession.swift`・`Sources/SMBee/SMBSession+Operations.swift`・`Sources/SMBee/SMBClientAPI.swift`
- `Sources/SMBee/SMBLocalTransferHelpers.swift` (`SMBDownloadSink`)

## 進捗

- [x] A を window に載せる (2026-12-09): 照合を `SMBClient.streamRead` (`onChunkIsUserCallback: false`、`allowsShortRead: true`) に載せ、ローカルの読みと比較は `SMBUploadResumePrefixComparer` が `SMBLocalFileIO` の queue で行う (`Data.elementsEqual` で、`Array(local)` の写しは無い)。届いた量が `remoteSize` に足りないときと 1 byte でも違うときは、今までと同じ `invalidValue("remote upload resume prefix does not match local source")`
  - テスト: `SMBReadPipelineTests.testUploadResumeComparesTheRemotePrefixWithPipelinedReads` (READ に 1 本も答えないうちに offset 0 と 1 MiB の 2 本が出る)。3 回続けて緑。直列の `readChunk` のループに戻す変異で赤 (2 本目の READ が出ない)。今までの照合のテスト (`SMBClientSessionTests` の再開・食い違い) は変えずに緑
  - E2E: `SMBeeE2ETests.testUploadResumeComparesTheRemotePrefixAgainstRealServer` を足した (今まで upload の再開を実サーバで通すテストが無かった)。4 MiB + 17 byte のうち 3 MiB + 5 byte まで書いた後の再開で読み戻しが一致し、最後の 1 byte を変えた prefix では断る。smb302-encrypted-required で緑
  - **前後の実測は無い**: Performance の計測は read_stream・write_stream だけで再開の照合を含まず、手元の container Samba は RTT が小さく直列と window の差が出ない。再提起・計測の trigger: RTT のある回線 (実 NAS・Tier 3) で大きいファイルの再開を測る機会
  - 全体 1198 本 (skip 31) 失敗 0 (Linux container)、E2E 2 プロファイル 失敗 0、make lint rc=0、macOS の swift build rc=0
  - 反証レビュー (opus、2026-12-09): P1 なし。onChunk は offset の順に 1 本ずつ呼ばれ、照合が終わるまで streamRead は戻らない (concurrent の queue でも重ならない)・食い違いの error は形を変えずに返る・長いサーバが length を超えて渡すことは無い、を壊せなかった
    - P2 (採った): unit テストが READ に答えず照合を一度も走らせていなかった → 実データで答え、2 本目の chunk の 1 byte の食い違いと、最後の chunk が短く残りの READ が END_OF_FILE になる場合に断ることを確かめる形にした。照合を外す変異・`received == remoteSize` を `<=` に緩める変異の両方で赤、3 回続けて緑。E2E のデータは 128 KiB で繰り返す式だったので、xorshift の列にし、食い違いを最初の chunk と最後の chunk の 2 か所に置いた (smb302-encrypted-required で緑)
    - P3 (採った): E2E のテストを issue 159 の doc コメントと copy のテストの間に入れていた → コメントを copy のテストへ戻した
    - P3 (記録だけ): 食い違いの後の drain が `cleanupTimeout` を超えると、`SMBTransferWindow.selectedStopReason` が期限切れを offset の失敗より上に置くので、利用者には食い違いでなく `timedOut` が返る。直列のときは起きなかった。drain が期限を超えるのは接続が詰まっているときで、そのとき再開を断る結果は同じなので直さない。再提起の条件: 食い違いの後に timedOut が返った実例
- [x] B は見送り (2026-12-09、推奨どおり): `copyFileClientSide` の直近に、直列であること・見送った理由 (落ちる実サーバが未確認・READ と WRITE の window が同じ credit を取り合う)・再提起の条件 (落ちる実サーバの名前と転送の速さの実測) を書いた
- [x] callback を executor の外へ出す部品を 1 つにする: 一部済み (2026-12-09)。upload の source・download の sink に写されていた「queue + continuation」を `SMBLocalFileIO.run` に寄せ、照合もそれを使う。one-shot の download と `smbcli cat` が `onChunk` の中で同期に書く形は残る (125 で入口を寄せるときに載せる)
  - 残りの 2 か所は [125](../125-refactor-operation-bodies-copied-across-three-entry-layers.md) の進捗へ移した (2026-12-09)。この issue の残りは無い
- 2026-12-06: 159 で解消 (同じファイルへの copy を断る検査が入った)。この issue の順番の判断は 192 と残る。継続
- 2026-12-06: 192 で解消 (同じ関数の開き方を `SMBUploadTarget` に寄せた。A を window に載せるときは 192 の後の形の上で測る)。継続
