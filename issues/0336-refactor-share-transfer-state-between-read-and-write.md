# 0336 (refactor): READ と WRITE の転送に共通の状態を `SMBSessionTransfer` にまとめる (0326 の候補 7)

起票日: 2026-12-23

## 概要

READ と WRITE の転送が別々に持っていた、止め方・drain・終わらせ方の状態と規則を、1 つの型にまとめる。
親は [0326](0326-refactor-extract-domains-from-large-types.md)。本文は 0326 から移す。
