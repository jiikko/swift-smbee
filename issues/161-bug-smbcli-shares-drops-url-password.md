# 161 bug: smbcli shares だけが URL の password を捨てる

起票日: 2026-12-05

## 概要

makeCredential に password: nil を渡す (2026-12-05 の entry-parity 監査の発見。本文は反証レビューの後に入れる)
