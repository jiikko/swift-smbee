# 296 (bug): atomic でないストリームの upload が、供給された byte 数と totalBytes の食い違いを知らせない

起票日: 2026-12-18

## 概要

288 の監査 (error-handling、発見 G3B-01) で見つけた。`SMBClientSession.upload(path:overwrite:atomicReplace:totalBytes:nextChunk:onProgress:)` は、
`nextChunk` が供給した byte 数と `totalBytes` を照合するのが `atomicReplace: true` のときだけで、atomic でない upload (`atomicReplace` を指定しないとき) は
供給が `totalBytes` より少なくても多くても、error も警告も出さずに成功する。`overwrite: true` (指定しないとき) では CREATE が宛先を切り詰めた後なので、
宛先には供給された分だけが残る。

## 詳細

- 照合は `SMBSuppliedByteCount` で、`let supplied = atomicReplace ? SMBSuppliedByteCount() : nil` の後の `supplied.value != totalBytes` で投げる。
  doc comment は「A stream that supplies a byte count other than `totalBytes` throws ... instead of being renamed」と、照合を atomic の rename の説明の中に書いている
- 同じ型の `upload(fileURL:)` は atomic かどうかに関わらず、ファイルが `totalBytes` より早く終われば "local source file ended before its initial size" を投げる。入口によって判定が違う
- 192 (done) の P3「ストリーミングの atomic な upload が、途中で終わったストリームを確定する」で atomic の照合を足した (7189c69)。atomic でない側を外した明示の理由は、192・その commit の message・docs・DocC・todo2.md に無い。
  `SMBSuppliedByteCount` の doc が照合を「rename しない」ためと書いているので、atomic の約束を守る範囲に絞った、という暗黙の理由だけがある
- 進捗 (`SMBTransferProgress`) は `totalBytes` に届かないまま `finish` される
- 製品の中にこの API の呼び出し元は無い (`SMBClient` の one-shot の upload は別の経路)。影響するのはライブラリの利用者

再現の素案: `InMemoryTransport` の session で `upload(path: "a", totalBytes: 10, nextChunk:)` を、1 回目に 4 byte、2 回目に `[]` を返す supplier で呼ぶ。
今は成功し、WRITE は 4 byte の 1 本だけ。`totalBytes: 0` で `[]` を返すテスト (`SMBClientSessionTests` の empty.bin) は一致するので影響しない。

## 対応方針 (決める)

1. **atomic でなくても照合し、食い違えば投げる**。投げると catch の `abandonUpload` が走るので、結果は宛先で 2 通りに分かれる:
   新しく作った宛先は `cleanUpAbandonedUploadTarget` の `deleteCreatedDestinationIfUnchanged` が消す (api-stability の 86〜87 行目と E2E の
   "the destination the failed upload created was deleted again" が約束している挙動)。既にあった宛先は途中まで書いたまま残るが、呼び出し元は途中で終わったことを知る。
   `totalBytes` を目安として渡していた利用者は error を受けるようになるので、`docs/api-stability.md` にこの 2 通りを書いた行を足す
2. **投げずに警告する** (`SMBWarning` に理由を足す。0.x では理由を足してよいと api-stability に書いてある)。`totalBytes` を目安とする使い方を残す
3. **今のままにして、atomic でないときの `totalBytes` は進捗の分母だけだと doc に書く**

推奨は 1。2 つの upload の入口で「宛先が途中までの内容になったのに成功する」形が無くなる。判定の中身は `upload(fileURL:)` と同じではない:
`SMBLocalUploadSource.nextChunk` は `totalBytes` で頭打ちにして、足りなければ自分で投げ、後の `bytesTransferred == totalBytes` は保険で、多すぎる側はファイルの snapshot の比較で捕まえる。
ストリームには頭打ちも snapshot も無いので、多い側も少ない側も件数の照合 (`SMBSuppliedByteCount`) で捕まえる。

## 関連

- 192 (done): atomic の照合を足した
- 288: この発見を出した監査の記録

## 決定

方針 1 (atomic でなくても照合し、食い違えば投げる) を採った。ユーザー許可 (2026-12-06) により、起票時の opus の反証レビューの上で推奨を採った。

## 進捗

- [x] commit「fix: atomic でないストリームの upload も、供給された byte 数を totalBytes と照合する (issue 296)」
  - `SMBClientSession.upload(…totalBytes:nextChunk:…)` が `atomicReplace` に関わらず `SMBSuppliedByteCount` で数え、WRITE の後に食い違えば
    `SMBCodecError.invalidValue("upload stream supplied N of M bytes")` を投げる。catch の `abandonUpload` が走るので、作った宛先は消え、既にあった宛先は書いたところまで残る
  - doc comment・`SMBSuppliedByteCount` の doc・`docs/api-stability.md` (Cancellation の節の後) に 2 通りの結果を書いた
  - テスト: `SMBUploadTargetTests` の `testStreamingUploadThatEndsEarlyFailsAndDeletesTheDestinationItCreated` (少ない側。作った宛先を消す命令列まで見る) と
    `testStreamingUploadThatSuppliesMoreThanTotalBytesFails` (多い側)。変異で red: 照合を `atomicReplace` のときだけに戻す (2 本とも FLUSH へ進み落ちる)
  - E2E の呼び出し (`SMBeeE2ETests` の `failingChunks`) は supplier が投げる形だけで、照合に届かない
