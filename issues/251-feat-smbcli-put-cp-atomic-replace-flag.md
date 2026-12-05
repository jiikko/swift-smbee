# 251 (feat): smbcli の put / cp から atomicReplace を選べるようにする

起票日: 2026-12-06

## 概要

192 でライブラリの upload と copy に足した `atomicReplace` (一時の名前へ書いてから rename で入れ替える) を、smbcli の `put` / `cp` の flag で選べるようにする。
