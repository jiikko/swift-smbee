# 215 bug: named pipe の RPC の応答待ちが requestTimeout の対象から外れていて、listShares / lookupSIDs が戻らないことがある

起票日: 2026-12-05

## 概要

`pipeTransceive` と `readNamedPipeChunk` が `.excluded(.namedPipeReadOrTransceive)` を指定しているので、サーバが RPC の途中で止まると `listShares` / `lookupSIDs` が戻らない (issue 124 の 3b から切り出した。本文は反証レビューの後に入れる)。
