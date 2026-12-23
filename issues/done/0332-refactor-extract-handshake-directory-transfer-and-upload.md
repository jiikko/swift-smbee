# 0332 (refactor): 接続の確立・ディレクトリの再帰転送・ファイル 1 つの upload を型に出す (0326 の候補 1〜3)

起票日: 2026-12-23

## 概要

`SMBSession` の接続の確立、`SMBClient` のディレクトリの再帰転送、`SMBClientSession` のファイル 1 つの upload を、それぞれ型に出した。
親は [0326](../0326-refactor-extract-domains-from-large-types.md)。本文は 0326 から移す。
