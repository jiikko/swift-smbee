# 308 (ux): resume した upload と download で progress の数え方が逆で、upload の速さに既存の分が入る

起票日: 2026-12-18

## 概要

288 の G6 (ux) の検出 (G6D-04)。

- resume した upload (`SMBClientSession.upload(path:fileURL:…resume:)`) は、`SMBLocalUploadSource` を `initialOffset: remoteSize` で作り、emitter は `totalBytes` だけで prefix の照合より前に作る。
  最初の emit は `remoteSize + 最初の chunk`。progress の `totalBytes` はファイル全体、`bytesTransferred` はサーバに既にある分から始まる。
- resume した download (one-shot の `downloadCore` の resume。`range: SMBReadRange(offset: existingSize, …)`) は、`totalBytes` が残りの分、`bytesTransferred` が 0 から始まる。
- smbcli の percent の表示は、upload が 90%→100%、download が 0%→100% と動きが違う。
- upload の `bytesPerSecond` (`SMBTransferProgressEmitter.emit`: `bytesTransferred / 作ってからの経過`) は、(既にあった byte + 今回の byte) / (prefix の照合を含む経過) になる。
  照合の READ (`streamRead(offset: 0, length: remoteSize)`。サーバに既にある分を全部読む) の間は progress が 1 回も出ない。
- `SMBTransferProgress` の 3 つの欄に doc が無い (`bytesPerSecond` が開始からの平均であること、resume でどこから数えるか、`totalBytes` が nil になる場面)。

## 対応方針

- どちらの意味に揃えるか (ファイル全体に対する位置か、今回の転送か) を決める。判断が要る。
- 速さは、今回送った byte と、送り始めてからの経過で出す。
- `SMBTransferProgress` に doc を足す。
- テスト: resume の upload と download で、最初の snapshot の `bytesTransferred`・`totalBytes`・`bytesPerSecond` の起点を assert する。
- 関連して未確認: upload は `progress.finish()` を FLUSH と commit の前に呼ぶ。FLUSH が長いサーバでは、100% が出てから呼び出しが戻るまで時間が空く。

## 判断 (2026-12-18、opus の反証レビューの上で)

- **「今回の転送」に揃える**: resume の upload も、`totalBytes` を残りの byte 数、`bytesTransferred` を今回送った byte 数にする (download の resume と同じ)。
  理由: 範囲を指定した read と `withReadStream(range:)` は同じ `SMBReadStreamProgress` で範囲に対して数える。ファイル全体に対する位置に揃えると、resume の download だけが範囲に対して数えない read になる。
  Callbacks.md と 225 はどちらの意味も決めていない (`SMBTransferProgress` に doc が無い)。今の download の意味を固定するテストは無い。smbcli は progress を文で出すだけで、`--json` の契約に progress は無い。
- 速さは今回の byte と、その起点からの経過で出す。起点はどの転送でも同じ点にする (今の `SMBTransferProgressEmitter` は作った時点が起点で、CREATE と upload の prefix の照合を含む)。
- `SMBTransferProgress` の 3 つの欄に doc を足し、範囲・resume で何に対して数えるかを書く。

## 関連

225 (resume の 3 値の判定)・204・125・288 (監査の記録。G6)

## 進捗

- [x] commit「fix: resume した upload の progress を今回の転送で数える (issue 308)」。`SMBLocalUploadSource` は既にサーバにある分を引いて出し、
  `SMBClientSession.upload(path:fileURL:…)` は emitter を prefix の照合の後 (最初の WRITE の直前) に作り、`totalBytes` を残りの byte 数にする。
  `SMBTransferProgress` の 3 つの欄に doc を足した。api-stability の Breaking changes に行を足した (`smbcli put --resume` の percent も 0 から始まる)。
- テスト: `testClientSessionStreamingUploadResumeWritesFromRemoteSize` が snapshot を `[5]` / `[5]` と見る (直す前は `[11]` / `[11]` で red)。
  `SMBDownloadTests.testDownloadResumeAppendsFromExistingLocalSize` に、今の download の数え方 (残りの 5 byte) を固定する assert を足した。
- 速さの起点 (prefix の照合を含まない) は壁時計の値なのでテストで assert していない (`avoid-wall-clock-assertions`)。
- 調べて直さなかったもの: `uploadDirectory(resume: true)` は各ファイルを `resume: true` でなく `atomicReplace` で送り直すので、この変更の外。
  `totalBytes` が nil になる経路は無い (emitter の作り手は全部値を渡す)。doc にそう書いた。
- 未確認のまま残すもの: upload が FLUSH と commit の前に `progress.finish()` を呼ぶので、FLUSH の長いサーバでは 100% の後に呼び出しが戻るまで間が空く。実測していない。
