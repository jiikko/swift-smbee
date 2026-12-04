# 154 bug: SMBRecursiveAction.path が操作によってローカルのパスにもリモートのパスにもなり、docs の例と食い違う

起票日: 2026-12-05

## 概要

path の意味が kind で変わる (2026-12-05 の encapsulation 監査の発見。本文は反証レビューの後に入れる)
