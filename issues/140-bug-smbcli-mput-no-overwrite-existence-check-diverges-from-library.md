# 140 bug: smbcli の mput --no-overwrite の「リモートに同名があるか」の判定がライブラリと食い違い、stat の失敗を「無い」と読む

起票日: 2026-12-05

## 概要

2026-12-05 の duplication 監査 (forge Minimum+) の発見。本文は反証レビューの後に入れる (採番の確保)。
