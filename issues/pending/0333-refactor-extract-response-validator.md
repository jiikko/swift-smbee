# 0333 (refactor): 応答の検証を `SMBResponseValidator` に出す (0326 の候補 4)

起票日: 2026-12-23

> 着手の条件: [121](121-refactor-smbsession-state-collaborators.md) の候補 3 の本体を始めるとき。検証の境界は、その設計の中で決める。

## 概要

サーバの応答を受け取る前に行う検証 (`validateResponseSlice` など 7 メソッド) を、`SMBSession` から型に出す。
親は [0326](../0326-refactor-extract-domains-from-large-types.md)。本文は 0326 から移す。
