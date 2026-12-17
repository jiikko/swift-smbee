# 303 (design): ローカルの宛先の失敗 (既にある・ディレクトリ・resume の先頭の不一致) を型で見分けられない

起票日: 2026-12-18

## 概要

288 の G6 (ux) の検出 (G6B-02・G6B-10)。download の宛先の事前条件の違反が、全部 `SMBCodecError.invalidValue("…")` の文字列だけで分かれる。
docs/api-stability.md は「人向けの関連値の文字列を解析しない」と書くので、利用者は「既にあるなら skip」「resume をやめて最初から取る」を型で分けられない。

## 詳細

- 文字列だけが違う 3 つ: "local destination already exists" (`SMBClientAPI.swift` の `downloadCore`・`SMBClientSession.swift` の `downloadCore`・`SMBLocalDownloadInstallation.swift`)、
  "local destination is a directory" (`SMBLocalDownloadInstallation.swift`。280)、"local resume prefix does not match remote file" (`SMBClientAPI.swift` の resume の枝)。
- リモート側の同じ状況 (upload の宛先がある) は `SMBError.nameCollision` で型が付いている。
- ライブラリ自身は内部の分岐に型を使っている: internal の `SMBDownloadDestinationCollision` を `downloadSkippingExisting` で catch する。外の利用者には同じ手段が無い。
- G6B-10: resume の download で、ローカルがリモートより長いと、リモートが 64 KiB 以上で先頭 64 KiB が一致するとき (典型はローカルがリモートの後ろに追記されたもの) `SMBReadRange.bounds` の "read range starts past end of file" になり、
  一致しないか 64 KiB 未満なら "local resume prefix does not match" になる (`resumePrefixMatches` は先頭 `min(existingSize, 64 KiB)` だけを比べる)。同じ原因が大きさで 2 つの文に分かれ、前者は range を渡していない利用者に range の文を見せる。

## 対応方針

案を比べて決める (公開の API の判断):

- 案 a: `SMBError` にローカルの case を足す (`localDestinationExists(path:)` など)。0.x の「case を足してよい」の範囲。
- 案 b: `SMBCodecError` に case を足す。
- 案 c: 今のまま。文字列を変えないことを api-stability に約束する。

どれを採っても、resume の枝で `existingSize > remote size` を先に判定し、G6B-10 の 2 つの文を 1 つにする。
api-stability の Breaking changes の表に 1 行要る。159 が「パスの検査は invalidValue」を受け入れているが、これはパスの文字ではなく宛先の状態の分岐なので別の論点。

## 関連

280 (宛先がディレクトリ)・160・159・125 (resume の照合が先頭 64 KiB だけ)・288 (監査の記録。G6)
