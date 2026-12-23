# 0337 (refactor): 転送の要求の所有権の遷移を `SMBSessionTransfer` へ移す (0326 の候補 8)

起票日: 2026-12-23

> 着手の条件: [121](121-refactor-smbsession-state-collaborators.md) の候補 3 の本体が済んだとき。遷移が書く要求の記録を、ほかの関数も書いている間は、型へ移しても守れない。

## 概要

転送の要求の所有を変える関数 (`transitionTransferRequest` と補助) を、`SMBSession` から転送の型へ移す。
親は [0326](../0326-refactor-extract-domains-from-large-types.md)。本文は 0326 から移す。
