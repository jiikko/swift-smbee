# 185 cleanup: 本番が呼ばない式の写し (nextWriteRange・ntProofStr・balanceAfterSending) をテストが検査している

起票日: 2026-12-05

## 概要

本番は同じ計算を別の場所に持ち、テストは呼ばれない方だけを守っている (143 と同じ形)。

(本文は反証レビューの後に入れる。2026-12-05 の dead-code 監査の発見)
