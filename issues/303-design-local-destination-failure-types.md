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

## 方針の反証 (opus, 2026-12-18)

案 a (SMBError に case を足す) への指摘。判断は残る (公開の error の分類なので 1.0 の前にまとめて決める候補):
- case を足すのは 0.x の間は許される (api-stability「New cases may be added during 0.x」)。ただし今 `SMBCodecError.invalidValue` を投げる呼び出しが別の型を投げるのは「既存の呼び出しの挙動の変更」で、Breaking changes に行が要る。
- P2: 分類に収まらない。`SMBError` は「対応づけた SMB の status・再帰の操作・session の error」、`SMBCodecError` は「ローカルの整合の検査」と定義され、
  `SMBFailureKind.operationFailed` は「サーバが操作そのものを断った」。ローカルの宛先の失敗はどれにも当たらない。DocC・kind の対応・場合によっては `SMBFailureKind` の新しい case (公開の enum。smbcli の終了コードに響く) を一緒に決める。
- 網羅の switch がある所 (`SMBRecursiveOperation.endsTheOperation`・`SMBWarning`・`SMBWatchReconnectPolicy`・`SMBCLIOutput`・smbcli の `RemoteVerificationReadback` など) で新しい case の扱いを決める。smbcli の `cliFailureLines` は `underlying is SMBCodecError` を特別に扱うので、文が変わる。
- `downloadSkippingExisting` は、internal の `SMBDownloadDestinationCollision` を別の型のまま残せば影響しない。
- 「`existingSize > remoteSize` を先に判定する」には prefix の照合より前にリモートの大きさが要るが、`resumePrefixMatches` は `readFile` 経由で CREATE の大きさを出さない。余分な open か helper の作り替えが要る。
- 残る非対称: upload の resume の食い違い (`SMBUploadResumePrefixComparer.mismatch`) は `invalidValue` のまま。

## 関連

280 (宛先がディレクトリ)・160・159・125 (resume の照合が先頭 64 KiB だけ)・288 (監査の記録。G6)
- 2026-12-18: 280 を done にした (宛先がディレクトリのときに断る修正)。この issue の失敗の型の設計は継続

## 決定と対応 (2026-12-18。ユーザー指示で fable に判断を聞いて決めた)

- 案 b を採った: `SMBCodecError` に `localDestination(SMBLocalDestinationProblem)` を足し、`alreadyExists` / `isDirectory` / `resumeMismatch` で見分ける。
  api-stability の Error contract は `SMBCodecError` を「ローカルの整合の検査」と定義し、宛先の状態はここに収まる。型が `SMBCodecError` のままなので、
  `SMBFailureKind` (`.unclassified`)・smbcli の `cliFailureLines` の `underlying is SMBCodecError`・`SMBClient.swift` の `is SMBCodecError` の分岐は変わらない。
  文 (`errorDescription`) は前と同じ。internal の `SMBDownloadDestinationCollision` は残す。
- G6B-10: 余分な open を足さず、resume の枝で「range が EOF を越える」を `resumeMismatch` に写す (`SMBReadRange.startsPastEndOfFile(_:)`。文の頭は `bounds` と 1 つの定数)。
- `SMBRecursiveFailure.message` (`String(describing:)`) は `localDestination(…)` になる。Breaking changes に書いた。
- 範囲外で残すもの: upload の resume の食い違い (`SMBUploadResumePrefixComparer.mismatch`) は `invalidValue` のまま。
- commit「feat: download のローカルの宛先の失敗を SMBCodecError.localDestination の case で見分けられるようにする (issue 303)」。
  変異で red を確認: resume の枝の写しを外す (G6B-10 のテストが range の文で落ちる)・`isDirectory` を元の `invalidValue` に戻す (2 本)。
