# 184 test: executor の観測点 6 つ (記録 14 か所) をどのテストも読んでいない

起票日: 2026-12-05

## 概要

`SMBSessionExecutorProbePoint` の一部は記録されるだけで、`cleanupTreeDisconnectTask` は宣言だけが残っている。

(本文は反証レビューの後に入れる。2026-12-05 の dead-code 監査の発見)
