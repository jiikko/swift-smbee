# 0316 (bug): Linux の swift test --skip が渡すテスト名の 1 引数が 128 KiB を超え、テストが走らない

起票日: 2026-12-22

## 概要

Linux で `swift test --skip SMBeeE2ETests` を打つと、SwiftPM が残りの全テストの名前を 1 つの引数にまとめて xctest に渡し、その長さが Linux の 1 引数の上限 (MAX_ARG_STRLEN = 131072) を超えると `posix_spawn error: Argument list too long` で 1 本も走らずに落ちる。
