# 0338 (refactor): 送信待ちの列を型に出す (0326 の候補 9)

起票日: 2026-12-23

> 着手の条件: [121](121-refactor-smbsession-state-collaborators.md) の候補 3 の S7 で、送信の経路が 1 本になったとき。

## 概要

送信待ちの列 (`queuedPostAuthRequests`・`queuedControlSends`) と、列から取り出して送る処理を、`SMBSession` から型に出す。
親は [0326](../0326-refactor-extract-domains-from-large-types.md)。本文は 0326 から移す。
