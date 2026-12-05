# 210 (bug): tree の close が intent の準備中に重なると、2 本目が failed を返して facade を retire する (未再現)

起票日: 2026-12-05

## 概要

prepareTreeCleanupIntent が quarantine を始めてから intent を登録するまでに await がある。concurrency 監査 (2026-12-05) の発見。本文は反証レビューの後に入れる。
