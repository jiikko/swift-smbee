# 122 (test): testPublicParentCloseQuarantinesChildBeforeWaitingForItsCreditWaiter が macOS の CI で時々落ちる

起票日: 2026-12-04

## 概要

`SMBClientCloseReconnectRaceTests.testPublicParentCloseQuarantinesChildBeforeWaitingForItsCreditWaiter` が 817d5d9 の Test（macOS の `build-test`）で 1 回落ち、同じ commit の再実行で通った。本文は調査の後に書く。
