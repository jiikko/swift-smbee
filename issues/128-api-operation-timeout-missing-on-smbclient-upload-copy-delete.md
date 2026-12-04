# 128 api: SMBClient の upload / copyDirectory / delete に operationTimeout が無い

起票日: 2026-12-04

## 概要

全体の期限を当てる層が facade と SMBClient に分かれ、transport を注入する利用者は期限を付けられない。

(本文は反証レビューの後に入れる。2026-12-04 の design 監査の発見)
