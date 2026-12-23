# 0339 (refactor): SMB コマンドの関数を `SMBSession+Commands.swift` へ移す (0326 の候補 10)

起票日: 2026-12-23

## 概要

READ と WRITE のほかの SMB コマンドを送る関数を、`SMBClient.swift` から別のファイルへ移した。
親は [0326](../0326-refactor-extract-domains-from-large-types.md)。本文は 0326 から移す。
