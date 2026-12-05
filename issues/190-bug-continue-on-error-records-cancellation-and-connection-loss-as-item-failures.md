# 190 bug: continueOnError の再帰操作が、取り消しと接続の断を項目ごとの失敗として記録して続ける

起票日: 2026-12-05

## 概要

`guard continueOnError` の catch がエラーの種類を見ない。

(本文は反証レビューの後に入れる。2026-12-05 の error-handling 監査の発見)
