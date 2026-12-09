# 256 (test): macos-tsan で testNWConnectionTransportConnectCancellationDoesNotCrash が 5 秒の待ちを超えて落ちた

起票日: 2026-12-09

## 概要

3a89d23 の Test の run (https://github.com/jiikko/swift-smbee/actions/runs/48246502575) の job `macos-tsan` で、`NWConnectionTransportLoopbackTests.testNWConnectionTransportConnectCancellationDoesNotCrash` が `expected CancellationError, got test await 'cancel NWConnectionTransport connect' timed out after 5.0s` で落ちた (8.9 秒)。この run の差分は docs と CI の設定だけで、`NWConnectionTransport` とこのテストは触っていない。本文は反証レビューの後に書く。
