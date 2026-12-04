# 153 refactor: TreeId の生の値から identity を引くたびに、無ければ登録する (ensureTreeIdentity)

起票日: 2026-12-05

## 概要

問い合わせが登録を兼ねている (2026-12-05 の encapsulation 監査の発見。本文は反証レビューの後に入れる)
