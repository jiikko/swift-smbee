# 301 (perf): atomic の downloadDirectory が、木の差し替えと削除を SMBClientSession の actor の上で同期に回す

起票日: 2026-12-18

## 概要

本文は反証レビューの後に入れる (288 の G5 で見つけたもの)。
