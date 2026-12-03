import XCTest
@testable import SMBee

final class SMBRequestTimeoutTests: XCTestCase, SMBeeTestHelpers {
    func testDefaultRequestTimeoutSleeperTimesOutSilentTransportAfterSend() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            requestTimeout: .milliseconds(150)
        )
        let echo = Task { try await session.echo() }
        defer { echo.cancel() }

        try await waitForOutboundFrameCount(1, transport: transport)
        do {
            try await awaitWithTimeout(seconds: 3, "default request-timeout sleeper") {
                try await echo.value
            }
            XCTFail("silent ECHO unexpectedly completed")
        } catch SMBTransportError.timedOut {
        } catch {
            XCTFail("expected timedOut, got \(error)")
        }
        XCTAssertEqual(transport.closeCount, 1)
    }

    func testSMBClientConnectPropagatesRequestTimeoutToConnectedSession() async throws {
        let transport = SMBValidateNegotiateScriptTransport(
            inbound: try framed(authenticatedTreeResponses()),
            blockWhenDrained: true
        )
        let requestTimeout = Duration.seconds(2)
        let client = try await SMBClient.connect(
            host: "server",
            share: "share",
            credential: SMBCredential(username: "user", password: "pass"),
            requestTimeout: requestTimeout,
            makeTransport: { transport }
        )
        let wireSession = await client.wireSessionForTesting()
        let installedTimeout = await wireSession.requestTimeoutDurationForTesting()
        XCTAssertEqual(installedTimeout, requestTimeout)
        await wireSession.closeTransportAndWait(cause: "credential_connect_timeout_propagation_test")
        XCTAssertEqual(transport.closeCount, 1)
    }

    func testSMBClientCredentialProviderConnectPropagatesRequestTimeout() async throws {
        let transport = SMBValidateNegotiateScriptTransport(
            inbound: try framed(authenticatedTreeResponses()),
            blockWhenDrained: true
        )
        let requestTimeout = Duration.milliseconds(150)
        let client = try await SMBClient.connect(
            host: "server",
            share: "share",
            credentialProvider: { SMBCredential(username: "user", password: "pass") },
            requestTimeout: requestTimeout,
            makeTransport: { transport }
        )
        let wireSession = await client.wireSessionForTesting()
        let installedTimeout = await wireSession.requestTimeoutDurationForTesting()
        XCTAssertEqual(installedTimeout, requestTimeout)
        await wireSession.closeTransportAndWait(cause: "credential_provider_timeout_propagation_test")
        XCTAssertEqual(transport.closeCount, 1)
    }

    func testRequestTimeoutDoesNotStartUntilBlockedTransportSendCompletes() async throws {
        let transport = BlockingSendTransport(inbound: [])
        let sleeper = RequestTimeoutSleeperGate()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            requestTimeout: .milliseconds(100),
            requestTimeoutSleeper: { try await sleeper.sleep(for: $0) }
        )
        let echo = Task { try await session.echo() }
        defer {
            echo.cancel()
            transport.releaseBlockedSend()
        }

        try await awaitWithTimeout("blocked transport send start") {
            while !transport.isSendStarted {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        XCTAssertTrue(transport.outbound.isEmpty)
        let timersDuringSend = await session.requestTimeoutTaskCountForTesting()
        XCTAssertEqual(timersDuringSend, 0)
        XCTAssertEqual(sleeper.callCount, 0)

        transport.releaseBlockedSend()
        try await awaitWithTimeout("request timeout starts after send completion") {
            while await session.requestSentCountForTesting() < 1 || sleeper.callCount < 1 {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let request = try XCTUnwrap(try unframed(transport.outbound).first)
        let header = try SMB2Header.decode(request)
        let timersAfterSend = await session.requestTimeoutTaskCountForTesting()
        XCTAssertEqual(timersAfterSend, 1)
        transport.appendInbound(try framed([smb2EchoResponse(messageId: header.messageId)]))

        try await awaitWithTimeout("blocked-send ECHO response") {
            try await echo.value
        }
        XCTAssertEqual(sleeper.callCount, 1)
    }

    /// 既定値の契約を pin する (issue 010 §修正方針 3 / obaket issue 453)。
    /// 「公開エントリの省略時に response 待ちが unbounded に戻る」退行 (= 呼び忘れた
    /// consumer が無言ハングする footgun の再導入) を、値の変更が意図的な diff として
    /// 現れる形で検出する。
    func testDefaultRequestTimeoutIsSixtySecondsAndOptOutIsExplicitNil() {
        XCTAssertEqual(SMBClient.defaultRequestTimeout, .seconds(60))
    }

    func testNilRequestTimeoutNeverInvokesSleeperForSentOrdinaryRequest() async throws {
        let transport = ControlledReceiveTransport()
        let sleeper = RequestTimeoutSleeperGate()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            requestTimeout: nil,
            requestTimeoutSleeper: { try await sleeper.sleep(for: $0) }
        )
        let echo = Task { try await session.echo() }
        defer { echo.cancel() }

        try await waitForOutboundFrameCount(1, transport: transport)
        try await awaitWithTimeout("nil request-timeout sent barrier") {
            while await session.requestSentCountForTesting() < 1 {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let timersAfterSend = await session.requestTimeoutTaskCountForTesting()
        XCTAssertEqual(timersAfterSend, 0)
        XCTAssertEqual(sleeper.callCount, 0)

        let request = try XCTUnwrap(try unframed(transport.outbound).first)
        let header = try SMB2Header.decode(request)
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: header.messageId)]))
        try await awaitWithTimeout("nil request-timeout ECHO response") {
            try await echo.value
        }
        XCTAssertEqual(sleeper.callCount, 0)
    }

    func testFailImmediatelyLockStartsAndFiresRequestTimeout() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let sleeper = RequestTimeoutSleeperGate()
        let clock = SMBActivationTestClock()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: Array(repeating: UInt8(0x11), count: 16),
            requestTimeout: .milliseconds(100),
            sessionTime: clock.source,
            requestTimeoutSleeper: { try await sleeper.sleep(for: $0) }
        )
        let lock = Task {
            try await session.lock(
                treeId: 0x3344,
                fileId: fileId,
                elements: [.lock(offset: 0, length: 1, shared: false, failImmediately: true)]
            )
        }
        defer { lock.cancel() }

        try await waitForOutboundFrameCount(1, transport: transport)
        try await awaitWithTimeout("fail-immediately LOCK timeout installation") {
            while await session.requestSentCountForTesting() < 1 || sleeper.callCount < 1 {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let request = try XCTUnwrap(try unframed(transport.outbound).first)
        XCTAssertEqual(try SMB2Header.decode(request).command, SMB2Commands.lock)
        let timersAfterSend = await session.requestTimeoutTaskCountForTesting()
        XCTAssertEqual(timersAfterSend, 1)

        clock.advance(by: .milliseconds(100), resumeDueSleeps: false)
        sleeper.fireNext()
        do {
            try await awaitWithTimeout("fail-immediately LOCK request timeout") {
                try await lock.value
            }
            XCTFail("silent fail-immediately LOCK unexpectedly completed")
        } catch SMBTransportError.timedOut {
        } catch {
            XCTFail("expected timedOut, got \(error)")
        }
        XCTAssertEqual(transport.closeCount, 1)
    }

    func testNamedPipeFragmentFollowUpReadDoesNotStartRequestTimeout() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let stub = makeShareEnumStub([("public", 0, "Public share")])
        let split = stub.count / 2
        let firstFragment = try dcerpcResponsePDU(
            stub: Array(stub[..<split]),
            flags: DCERPC.pfcFirstFrag
        )
        let lastFragment = try dcerpcResponsePDU(
            stub: Array(stub[split...]),
            flags: DCERPC.pfcLastFrag
        )
        let transport = ControlledReceiveTransport()
        let sleeper = RequestTimeoutSleeperGate()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: Array(repeating: UInt8(0x11), count: 16),
            requestTimeout: .milliseconds(100),
            requestTimeoutSleeper: { try await sleeper.sleep(for: $0) }
        )
        let transceive = Task {
            try await session.pipeTransceive(
                treeId: 0x3344,
                fileId: fileId,
                input: [0xaa],
                maxOutputResponse: 16
            )
        }
        defer { transceive.cancel() }

        try await waitForOutboundFrameCount(1, transport: transport)
        let ioctlRequest = try XCTUnwrap(try unframed(transport.outbound).first)
        let ioctlHeader = try SMB2Header.decode(ioctlRequest)
        XCTAssertEqual(ioctlHeader.command, SMB2Commands.ioctl)
        transport.enqueueInbound(try framed([
            smb2IoctlResponse(
                output: firstFragment,
                status: SMB2Status.bufferOverflow,
                messageId: ioctlHeader.messageId,
                treeId: 0x3344,
                fileId: fileId
            )
        ]))

        try await waitForOutboundFrameCount(2, transport: transport)
        try await awaitWithTimeout("named-pipe follow-up READ sent barrier") {
            while await session.requestSentCountForTesting() < 2 {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let requests = try unframed(transport.outbound)
        let readHeader = try SMB2Header.decode(requests[1])
        XCTAssertEqual(readHeader.command, SMB2Commands.read)
        let timersAfterReadSend = await session.requestTimeoutTaskCountForTesting()
        XCTAssertEqual(timersAfterReadSend, 0)
        XCTAssertEqual(sleeper.callCount, 0)

        transport.enqueueInbound(try framed([
            smb2ReadResponse(lastFragment, messageId: readHeader.messageId, treeId: 0x3344)
        ]))
        let response = try await awaitWithTimeout("named-pipe fragmented response") {
            try await transceive.value
        }
        XCTAssertEqual(response, firstFragment + lastFragment)
        XCTAssertEqual(sleeper.callCount, 0)
    }

    func testSentRequestTimeoutIsSessionFatalAndDrainsPendingAndCreditWaiters() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let sleeper = RequestTimeoutSleeperGate()
        let clock = SMBActivationTestClock()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: Array(repeating: UInt8(0x11), count: 16),
            initialCredits: 2,
            requestTimeout: .milliseconds(300),
            sessionTime: clock.source,
            requestTimeoutSleeper: { try await sleeper.sleep(for: $0) }
        )
        defer { sleeper.reset() }

        let first = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 1)
        }
        let second = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 1, length: 1)
        }
        let creditParked = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 2, length: 1)
        }
        let requests = [first, second, creditParked]
        defer { requests.forEach { $0.cancel() } }

        try await waitForOutboundFrameCount(2, transport: transport)
        try await awaitWithTimeout("third READ parked on credits") {
            while await session.creditWaiterCountForTesting() != 1 {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        try await awaitWithTimeout("sent READ timeout installation") {
            await session.waitForRequestSentCountForTesting(atLeast: 2)
            try await sleeper.waitUntilCallCount(
                atLeast: 2,
                timeout: .seconds(1),
                sleeper: { try await ManualSMBSleeper().sleep(for: $0) }
            )
        }
        let pendingBeforeTimeout = await session.pendingCountForTesting()
        let timersBeforeTimeout = await session.requestTimeoutTaskCountForTesting()
        XCTAssertEqual(pendingBeforeTimeout, 2, "a credit waiter has no response record until its charge is reserved")
        XCTAssertEqual(timersBeforeTimeout, 2)
        clock.advance(by: .milliseconds(300), resumeDueSleeps: false)
        sleeper.fireNext()
        try await awaitWithTimeout("request timeout processing") {
            while await session.requestTimeoutCompletionCountForTesting() < 1 {
                try Task.checkCancellation()
                await Task.yield()
            }
        }

        var timedOutCount = 0
        var connectionClosedCount = 0
        for (index, request) in requests.enumerated() {
            do {
                _ = try await awaitWithTimeout("request timeout victim \(index)") {
                    try await request.value
                }
                XCTFail("request \(index) unexpectedly completed")
            } catch SMBTransportError.timedOut {
                timedOutCount += 1
            } catch SMBTransportError.connectionClosed {
                connectionClosedCount += 1
            }
        }

        XCTAssertEqual(timedOutCount, 1)
        XCTAssertEqual(connectionClosedCount, 2)
        XCTAssertEqual(transport.closeCount, 1)
        try await awaitWithTimeout("request-timeout drain") {
            while true {
                let pendingCount = await session.pendingCountForTesting()
                let waiterCount = await session.creditWaiterCountForTesting()
                if pendingCount == 0, waiterCount == 0 { break }
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let timersAfterTimeout = await session.requestTimeoutTaskCountForTesting()
        XCTAssertEqual(timersAfterTimeout, 0)
        await session.closeTransportAndWait(cause: "test_request_timeout_reader_join")
        let readerRunningAfterTimeout = await session.receiveLoopRunningForTesting()
        XCTAssertFalse(readerRunningAfterTimeout)
        XCTAssertEqual(sleeper.pendingCount, 0)
    }

    func testRequestResponseCancelsTimeoutWithoutClosingTransport() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let sleeper = RequestTimeoutSleeperGate()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: Array(repeating: UInt8(0x11), count: 16),
            requestTimeout: .milliseconds(100),
            requestTimeoutSleeper: { try await sleeper.sleep(for: $0) }
        )
        let read = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 2)
        }
        defer { read.cancel() }

        try await waitForOutboundFrameCount(1, transport: transport)
        try await awaitWithTimeout("READ timeout installation") {
            while await session.requestSentCountForTesting() < 1 || sleeper.callCount < 1 {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let timersWhilePending = await session.requestTimeoutTaskCountForTesting()
        XCTAssertEqual(timersWhilePending, 1)
        let request = try XCTUnwrap(try unframed(transport.outbound).first)
        let header = try SMB2Header.decode(request)
        transport.enqueueInbound(try framed([
            smb2ReadResponse(Array("ok".utf8), messageId: header.messageId, treeId: 0x3344)
        ]))

        let result = try await awaitWithTimeout("READ response beats request timeout") {
            try await read.value
        }
        XCTAssertEqual(result, Array("ok".utf8))
        let pendingAfterResponse = await session.pendingCountForTesting()
        let timersAfterResponse = await session.requestTimeoutTaskCountForTesting()
        XCTAssertEqual(pendingAfterResponse, 0)
        XCTAssertEqual(timersAfterResponse, 0)
        try await awaitWithTimeout("cancelled READ timeout sleeper") {
            while sleeper.pendingCount != 0 {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        XCTAssertEqual(transport.closeCount, 0)
    }

    func testCreditParkedRequestDoesNotStartRequestTimeout() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let sleeper = RequestTimeoutSleeperGate()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: Array(repeating: UInt8(0x11), count: 16),
            initialCredits: 0,
            requestTimeout: .milliseconds(100),
            requestTimeoutSleeper: { try await sleeper.sleep(for: $0) }
        )
        let read = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 1)
        }
        defer { read.cancel() }

        try await awaitWithTimeout("READ parked before wire send") {
            await session.waitForCreditWaiterCountForTesting(atLeast: 1)
        }
        let pendingWhileCreditParked = await session.pendingCountForTesting()
        XCTAssertEqual(pendingWhileCreditParked, 0, "MessageId and pending response are assigned after variable charge reservation")
        XCTAssertTrue(transport.outbound.isEmpty)
        let timersBeforeElapsedTimeout = await session.requestTimeoutTaskCountForTesting()
        XCTAssertEqual(timersBeforeElapsedTimeout, 0)
        let pendingAfterElapsedTimeout = await session.pendingCountForTesting()
        let waitersAfterElapsedTimeout = await session.creditWaiterCountForTesting()
        let timersAfterElapsedTimeout = await session.requestTimeoutTaskCountForTesting()
        XCTAssertEqual(pendingAfterElapsedTimeout, 0)
        XCTAssertEqual(waitersAfterElapsedTimeout, 1)
        XCTAssertEqual(timersAfterElapsedTimeout, 0)
        XCTAssertEqual(sleeper.callCount, 0)
        XCTAssertEqual(transport.closeCount, 0)

        read.cancel()
        do {
            _ = try await awaitWithTimeout("cancel credit-parked READ") { try await read.value }
            XCTFail("cancelled READ unexpectedly completed")
        } catch is CancellationError {
        }
        try await awaitWithTimeout("cancelled credit waiter drain") {
            while true {
                let pendingCount = await session.pendingCountForTesting()
                let waiterCount = await session.creditWaiterCountForTesting()
                if pendingCount == 0, waiterCount == 0 { break }
                try Task.checkCancellation()
                await Task.yield()
            }
        }
    }

    func testLongPollDoesNotStartRequestTimeout() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let sleeper = RequestTimeoutSleeperGate()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: Array(repeating: UInt8(0x11), count: 16),
            requestTimeout: .milliseconds(100),
            requestTimeoutSleeper: { try await sleeper.sleep(for: $0) }
        )
        let notify = Task {
            try await session.changeNotify(
                treeId: 0x3344,
                fileId: fileId,
                filter: .default,
                watchTree: false
            ) { _ in
                XCTFail("cancelled CHANGE_NOTIFY should not deliver an event")
            }
        }
        defer { notify.cancel() }

        try await waitForOutboundFrameCount(1, transport: transport)
        try await awaitWithTimeout("CHANGE_NOTIFY sent barrier") {
            while await session.requestSentCountForTesting() < 1 {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let timersBeforeLongPollWait = await session.requestTimeoutTaskCountForTesting()
        XCTAssertEqual(timersBeforeLongPollWait, 0)
        let pendingAfterLongPollWait = await session.pendingCountForTesting()
        let timersAfterLongPollWait = await session.requestTimeoutTaskCountForTesting()
        XCTAssertEqual(pendingAfterLongPollWait, 1)
        XCTAssertEqual(timersAfterLongPollWait, 0)
        XCTAssertEqual(sleeper.callCount, 0)
        XCTAssertEqual(transport.closeCount, 0)

        let request = try XCTUnwrap(try unframed(transport.outbound).first)
        let header = try SMB2Header.decode(request)
        notify.cancel()
        try await waitForOutboundFrameCount(2, transport: transport)
        transport.enqueueInbound(try framed([
            smb2StatusResponse(
                status: SMB2Status.cancelled,
                command: SMB2Commands.changeNotify,
                messageId: header.messageId,
                treeId: header.treeId
            )
        ]))
        do {
            try await awaitWithTimeout("cancel request-timeout-exempt CHANGE_NOTIFY") {
                try await notify.value
            }
            XCTFail("cancelled CHANGE_NOTIFY unexpectedly completed")
        } catch is CancellationError {
        }
    }

    func testBlockingLockAndNamedPipeTransactionsDoNotStartRequestTimeout() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let sleeper = RequestTimeoutSleeperGate()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: Array(repeating: UInt8(0x11), count: 16),
            initialCredits: 2,
            requestTimeout: .milliseconds(100),
            requestTimeoutSleeper: { try await sleeper.sleep(for: $0) }
        )
        let blockingLock = Task {
            try await session.lock(
                treeId: 0x3344,
                fileId: fileId,
                elements: [.lock(offset: 0, length: 1, shared: false, failImmediately: false)]
            )
        }
        let pipeIO = Task {
            try await session.pipeTransceive(
                treeId: 0x3344,
                fileId: fileId,
                input: [UInt8](repeating: 0, count: 16)
            )
        }
        defer {
            blockingLock.cancel()
            pipeIO.cancel()
        }

        try await waitForOutboundFrameCount(2, transport: transport)
        try await awaitWithTimeout("timeout-exempt requests sent barrier") {
            while await session.requestSentCountForTesting() < 2 {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let requests = try unframed(transport.outbound)
        let requestHeaders = try requests.map(SMB2Header.decode)
        XCTAssertEqual(Set(requestHeaders.map(\.command)), [SMB2Commands.lock, SMB2Commands.ioctl])
        let timersBeforeWait = await session.requestTimeoutTaskCountForTesting()
        XCTAssertEqual(timersBeforeWait, 0)
        let pendingAfterWait = await session.pendingCountForTesting()
        let timersAfterWait = await session.requestTimeoutTaskCountForTesting()
        XCTAssertEqual(pendingAfterWait, 2)
        XCTAssertEqual(timersAfterWait, 0)
        XCTAssertEqual(sleeper.callCount, 0)
        XCTAssertEqual(transport.closeCount, 0)

        blockingLock.cancel()
        pipeIO.cancel()
        try await waitForOutboundFrameCount(4, transport: transport)
        do {
            try await awaitWithTimeout("cancel timeout-exempt blocking LOCK") {
                try await blockingLock.value
            }
            XCTFail("cancelled LOCK unexpectedly completed")
        } catch is CancellationError {
        }
        do {
            _ = try await awaitWithTimeout("cancel timeout-exempt named-pipe I/O") {
                try await pipeIO.value
            }
            XCTFail("cancelled named-pipe I/O unexpectedly completed")
        } catch is CancellationError {
        }
        transport.enqueueInbound(try framed(requestHeaders.map { header in
            try smb2StatusResponse(
                status: SMB2Status.cancelled,
                command: header.command,
                messageId: header.messageId,
                treeId: header.treeId
            )
        }))
        try await awaitWithTimeout("timeout-exempt cancellation responses") {
            while await session.pendingCountForTesting() != 0 {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
    }

    func testLateResponseAfterRequestTimeoutDoesNotResumeTwice() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let sleeper = RequestTimeoutSleeperGate()
        let clock = SMBActivationTestClock()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: Array(repeating: UInt8(0x11), count: 16),
            requestTimeout: .milliseconds(100),
            sessionTime: clock.source,
            requestTimeoutSleeper: { try await sleeper.sleep(for: $0) }
        )
        let read = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 1)
        }
        defer { read.cancel() }

        try await waitForOutboundFrameCount(1, transport: transport)
        try await awaitWithTimeout("late-response READ timeout installation") {
            while await session.requestSentCountForTesting() < 1 || sleeper.callCount < 1 {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let request = try XCTUnwrap(try unframed(transport.outbound).first)
        let header = try SMB2Header.decode(request)
        clock.advance(by: .milliseconds(100), resumeDueSleeps: false)
        sleeper.fireNext()
        do {
            _ = try await awaitWithTimeout("READ request timeout") { try await read.value }
            XCTFail("READ unexpectedly completed")
        } catch SMBTransportError.timedOut {
        }
        try await awaitWithTimeout("late-response timeout processing") {
            while await session.requestTimeoutCompletionCountForTesting() < 1 {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        XCTAssertEqual(transport.closeCount, 1)
        await session.closeTransportAndWait(cause: "test_late_response_reader_join")
        let readerRunningAfterLateTimeout = await session.receiveLoopRunningForTesting()
        XCTAssertFalse(readerRunningAfterLateTimeout)

        let dispatchesBeforeLateResponse = await session.receivedPacketDispatchCountForTesting()
        try await session.dispatchReceivedPacketForTesting(
            smb2ReadResponse([0x2a], messageId: header.messageId, treeId: 0x3344)
        )
        let dispatchesAfterLateResponse = await session.receivedPacketDispatchCountForTesting()
        let pendingAfterLateResponse = await session.pendingCountForTesting()
        let timersAfterLateResponse = await session.requestTimeoutTaskCountForTesting()
        XCTAssertEqual(pendingAfterLateResponse, 0)
        XCTAssertEqual(timersAfterLateResponse, 0)
        XCTAssertEqual(dispatchesAfterLateResponse, dispatchesBeforeLateResponse, "a terminal generation discards late responses")
        XCTAssertEqual(transport.closeCount, 1)
    }
}
