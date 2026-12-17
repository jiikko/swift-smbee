# 0287 (perf): CI の push から検証が終わるまでを縮める (性能の job の起動と build・macOS の runner の待ち)

起票日: 2026-12-17

## 概要

push 1 回の CI の時間は Performance の `resource-performance` (18〜28 分) で決まっている。計測そのものは 7.7 分で、残りは計測ごとの
コンテナの起動・`apt-get` と、前の master の Release build。あわせて、1 分で終わる SwiftLint (strict) が macOS の runner を別に待っている。
本文は反証レビューの後に書く。
