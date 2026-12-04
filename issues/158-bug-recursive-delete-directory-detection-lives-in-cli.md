# 158 bug: 再帰の delete で対象が directory かを決める判断が CLI にしか無い

起票日: 2026-12-05

## 概要

ライブラリの recursive: true は directory を省くと中身を辿らない (2026-12-05 の entry-parity 監査の発見。本文は反証レビューの後に入れる)
