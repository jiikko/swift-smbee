# 253 (bug): ローカルの後片付けの失敗が、一時ファイル・backup を残しても警告に出ない

起票日: 2026-12-06

## 概要

download・upload のローカルの後片付け (一時ファイルの削除・handle の close・Linux の backup の戻し) の失敗は、187 の警告 (`SMBWarning`) に出ない。本文は 187 の実装の commit の後に書く。
