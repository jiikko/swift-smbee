# 256 (test): macos-tsan で testNWConnectionTransportConnectCancellationDoesNotCrash が 5 秒の待ちを超えて落ちた

起票日: 2026-12-09

## 概要

3a89d23 の Test の run (https://github.com/jiikko/swift-smbee/actions/runs/48246502575) の job `macos-tsan` で、`NWConnectionTransportLoopbackTests.testNWConnectionTransportConnectCancellationDoesNotCrash` が `expected CancellationError, got test await 'cancel NWConnectionTransport connect' timed out after 5.0s` で落ちた (8.9 秒)。この run の差分は docs と CI の設定だけで、`NWConnectionTransport` とこのテストは触っていない。本文は反証レビューの後に書く。

## 詳細

- 失敗の行: `NWConnectionTransportTests.swift` の `testNWConnectionTransportConnectCancellationDoesNotCrash` (`192.0.2.1:445` への connect を `Task` で始め、すぐ `task.cancel()`、`awaitWithTimeout` で 5 秒待つ)。`.timeLimit` の見張りではなく、テストの中の 5 秒の待ちが切れた
- 直近 30 本の Test の run (`gh run list --workflow Test --limit 30`、2026-12-09) の失敗は 4 本。どの test で落ちたかは 3a89d23 の 1 本しか読んでいない
- 同じ run の他の job (macOS の build-test・Linux) では、このテストは通った

## 仮説 (未確認)

`NWConnectionTransport.connect` (`Sources/SMBee/NWConnectionTransport.swift`) は、先頭の `Task.checkCancellation()` の後、`withTaskCancellationHandler` の `onCancel` で `connection.cancel()` を呼ぶ。取り消しが `stateUpdateHandler` を付けて `connection.start(queue:)` を呼ぶより前に届くと、start の前に cancel された接続が `.cancelled` の状態の知らせを出さないなら、continuation が resume されず待ちが残る。TSan で遅くなると、`task.cancel()` がこの窓に入りやすい。NWConnection が start の前の cancel で何を知らせるかは測っていない。

## 対応方針

1. 先に観測する: 失敗した 4 本の run の log を読み、同じテストかを数える (`gh run view <id> --log-failed`)
2. 窓を作るテストを書いて確かめる: `connectionFactory` を差し替えて、`install` の後・`start` の前に取り消しを入れ、待ちが残るかを見る (macOS だけ。Network.framework)
3. 残るなら、`onCancel` が start の前に来た場合も continuation を resume する形にする (取り消しの印を `NWContinuationResumer` 側に持たせ、handler を付けた直後に見る)
4. wire は変わらないが transport の変更なので、直したら `make test` と container の E2E を回す
