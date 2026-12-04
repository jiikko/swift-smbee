# 126 perf: ライブラリの再帰 upload / download がファイルごとに接続し直す

起票日: 2026-12-04

## 概要

uploadDirectoryRecursive / downloadDirectoryRecursive がファイル単位の one-shot を呼び、SMBClientSession に同等の API が無い。

(本文は反証レビューの後に入れる。2026-12-04 の design 監査の発見)
