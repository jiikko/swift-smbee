# 194 bug: smbcli mput -r のローカルの走査が、読めない directory を何も出さずに飛ばして成功にする

起票日: 2026-12-05

## 概要

`localRecursiveBatchGlobEntries` の enumerator に errorHandler が無い。

(本文は反証レビューの後に入れる。2026-12-05 の error-handling 監査の発見)
