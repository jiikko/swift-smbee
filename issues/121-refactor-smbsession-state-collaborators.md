# 121 refactor: SMBSession の状態を collaborator (struct) へ切り出す

起票日: 2026-12-04

## 概要

`SMBSession`（`SMBClient.swift`）の状態のうち、同期で閉じるまとまりを actor が持つ struct へ切り出し、責務と状態の共有を減らす（本文は反証レビューの後に入れる）。
