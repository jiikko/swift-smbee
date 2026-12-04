# 157 bug: 再帰の delete に share の root (空の path) を渡すと、どの入口も断らずに中身を消しにいく

起票日: 2026-12-05

## 概要

copyDirectory は空のコピー元を断るが、delete は断らない (2026-12-05 の entry-parity 監査の発見。本文は反証レビューの後に入れる)
