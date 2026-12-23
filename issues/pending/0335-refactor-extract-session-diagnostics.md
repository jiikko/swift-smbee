# 0335 (refactor): 診断の 3 つの値を `SMBSessionDiagnostics` にまとめる (0326 の候補 6)

起票日: 2026-12-23

> 着手の条件: log か warning の出し方を次に変えるとき。単独で行うと、得るものが小さい。

## 概要

log と warning に使う `diagnosticSessionId`・`debugLogger`・`warningHandler` を、1 つの型にまとめる。
親は [0326](../0326-refactor-extract-domains-from-large-types.md)。本文は 0326 から移す。
