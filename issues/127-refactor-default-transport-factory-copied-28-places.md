# 127 refactor: 既定の transport を作る式が 28 か所に写され、timeout の渡し方が揃わない

起票日: 2026-12-04

## 概要

default 引数の closure 27 か所と resolvedTransportFactory が別々に既定の transport を決めている。

(本文は反証レビューの後に入れる。2026-12-04 の design 監査の発見)
