# 221 (bug): smbcli の引数の誤りで、ArgumentParser の CommandError が型の中身のまま出て usage が出ない

起票日: 2026-12-05

## 概要

引数が足りない・範囲外のとき、stderr に CommandError(commandStack: …) がそのまま出る。

(ux 監査の発見。本文は反証レビューの後に入れる)
