# 307 (bug): withTree が lease を取る前に close に負けると、body を走らせずに cleanupFailed を投げる

起票日: 2026-12-18

## 概要

288 の G6 (ux) の検出。 (本文は反証レビューの後に入れる)
