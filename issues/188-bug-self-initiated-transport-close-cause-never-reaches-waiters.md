# 188 bug: 自分で transport を閉じた原因 (diagnosticError) が、待っている操作に届かない

起票日: 2026-12-05

## 概要

`terminateTransportWithoutJoin` の `?? diagnosticError` には到達しない。

(本文は反証レビューの後に入れる。2026-12-05 の error-handling 監査の発見)
