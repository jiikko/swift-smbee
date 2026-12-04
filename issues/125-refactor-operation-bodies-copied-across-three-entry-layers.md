# 125 refactor: CREATE → 操作 → CLOSE の本体が 3 つの入口に写されている

起票日: 2026-12-04

## 概要

one-shot・SMBClientSession・SMBClientTreeSession が同じ操作の本体を別々に持ち、挙動が食い違い始めている。

(本文は反証レビューの後に入れる。2026-12-04 の design 監査の発見)
