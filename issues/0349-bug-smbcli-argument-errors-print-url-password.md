# 0349 (bug): smbcli の引数を間違えると、URL に書いた password がエラーに出る

起票日: 2026-12-27

## 概要

`smbcli stat <URL> <余分な URL>` のように引数を間違えると、ArgumentParser が引数の値をそのままエラーの文に入れるので、`smb://user:password@host/…` の password が stderr に出る。

(番号を取るための骨組み。本文はこの後に書く)
