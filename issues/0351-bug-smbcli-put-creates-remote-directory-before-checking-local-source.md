# 0351 (bug): smbcli put が、手元に無いもののために、サーバにディレクトリを作ってから失敗する

起票日: 2026-12-28

## 概要

`smbcli put` は、送る元が手元に無いことを、サーバにディレクトリを作った後で知る。失敗した後に、空のディレクトリがサーバに残る。[0350](done/0350-bug-smbcli-get-saves-under-a-url-given-as-destination.md) の「見つけた別のこと」から起こした。
