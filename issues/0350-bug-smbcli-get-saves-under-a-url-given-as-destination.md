# 0350 (bug): smbcli get の保存先に URL を打つと、その名前のディレクトリに保存して成功と答える

起票日: 2026-12-27

## 概要

`smbcli get <URL> <URL>` は、2 つ目の URL を手元の名前と読み、`./smb:/user:password@nas/share/` に保存して rc=0 で終わる。サーバには何も写らない。保存先が URL なら、引数の誤りとして断る。
[0349](done/0349-bug-smbcli-argument-errors-print-url-password.md) の「残っていること」から起こした。
