import XCTest
@testable import SMBee

final class SMBCancellationCorrelationTests: SMBeeTestCase, SMBeeTestHelpers {
    func testReadCancellationSendsSMB2Cancel() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        let task = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 1024)
        }

        try await waitForOutboundFrameCount(1, transport: transport)
        task.cancel()
        try await waitForOutboundFrameCount(2, transport: transport)

        let requests = try unframed(transport.outbound)
        let readHeader = try SMB2Header.decode(requests[0])
        let cancelHeader = try SMB2Header.decode(requests[1])
        XCTAssertEqual(readHeader.command, SMB2Commands.read)
        XCTAssertEqual(cancelHeader.command, SMB2Commands.cancel)
        XCTAssertEqual(cancelHeader.messageId, readHeader.messageId)
        // Pre-interim cancellation uses the sync CANCEL form with TreeId 0 (MS-SMB2 §2.2.1.2).
        XCTAssertEqual(cancelHeader.treeId, 0)
        XCTAssertNil(cancelHeader.asyncId)

        transport.enqueueInbound(try framed([
            try smb2StatusResponse(
                status: SMB2Status.cancelled,
                command: SMB2Commands.read,
                messageId: readHeader.messageId,
                treeId: readHeader.treeId
            )
        ]))

        do {
            _ = try await awaitWithTimeout("cancel READ") {
                try await task.value
            }
            XCTFail("cancelled READ unexpectedly completed")
        } catch is CancellationError {
        }
    }

    func testCancelledEchoResponseReturnsCreditForNextRequest() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            initialCredits: 1
        )

        let first = Task { try await session.echo() }
        try await waitForOutboundFrameCount(1, transport: transport)
        let firstHeader = try SMB2Header.decode(try unframed(transport.outbound)[0])
        XCTAssertEqual(firstHeader.messageId, 0)
        first.cancel()
        try await waitForOutboundFrameCount(2, transport: transport)
        let cancelHeader = try SMB2Header.decode(try unframed(transport.outbound)[1])
        XCTAssertEqual(cancelHeader.command, SMB2Commands.cancel)
        XCTAssertEqual(cancelHeader.messageId, firstHeader.messageId, "CANCEL reuses the target MID")
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: firstHeader.messageId)]))

        do {
            try await awaitWithTimeout("cancelled ECHO") { try await first.value }
            XCTFail("cancelled ECHO unexpectedly completed")
        } catch is CancellationError {
        }

        let second = Task { try await session.echo() }
        try await waitForOutboundFrameCount(3, transport: transport)
        let secondHeader = try SMB2Header.decode(try unframed(transport.outbound)[2])
        XCTAssertEqual(secondHeader.messageId, firstHeader.messageId + 1)
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: secondHeader.messageId)]))
        try await awaitWithTimeout("ECHO after cancelled ECHO") { try await second.value }
    }

    func testEncryptedEchoRejectsPlaintextStatusPendingBeforeCorrelationOrGrant() async throws {
        let transport = ControlledReceiveTransport()
        let encryptionKey = [UInt8](repeating: 0x6D, count: 16)
        let sessionId: UInt64 = 0x8877_6655_4433_2211
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 2
        )
        await session.installEncryptionStateForTesting(
            encryptionKey: encryptionKey,
            decryptionKey: encryptionKey,
            sessionId: sessionId
        )

        let echo = Task { try await session.echo() }
        try await awaitWithTimeout("encrypted ECHO is sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let request = try XCTUnwrap(try unframed(transport.outbound).first)
        XCTAssertTrue(request.starts(with: SMB3TransformHeader.protocolId), "ECHO must be sent inside SMB3 transform")
        let messageId: UInt64 = 0
        let creditsBefore = await session.creditBalanceForTesting()
        let grantsBefore = await session.creditGrantReceiptCountForTesting()
        for innerSessionId in [sessionId, UInt64(0)] {
            let plainInterim = try smb2AsyncPendingResponse(
                command: SMB2Commands.echo,
                messageId: messageId,
                asyncId: 0x1234_5678,
                sessionId: innerSessionId,
                credits: UInt16.max
            )
            do {
                _ = try await session.processRawFrameForTesting(plainInterim, generation: 1)
                XCTFail("a plaintext STATUS_PENDING cannot answer an encrypted request")
            } catch SMBCodecError.invalidValue(let message) {
                XCTAssertTrue(message.contains("plaintext SMB response to an encrypted request"), message)
            }

            let asyncIdAfter = await session.pendingAsyncIdForTesting(messageId: messageId)
            let interimCountAfter = await session.pendingInterimCountForTesting(messageId: messageId)
            let pendingCountAfter = await session.pendingCountForTesting()
            let creditsAfter = await session.creditBalanceForTesting()
            let grantsAfter = await session.creditGrantReceiptCountForTesting()
            XCTAssertNil(asyncIdAfter)
            XCTAssertEqual(interimCountAfter, 0)
            XCTAssertEqual(pendingCountAfter, 1)
            XCTAssertEqual(creditsAfter, creditsBefore)
            XCTAssertEqual(grantsAfter, grantsBefore)
        }
        XCTAssertEqual(grantsBefore, 0)

        await session.closeTransportAndWait(cause: "test_encrypted_request_rejects_plaintext_interim")
        do {
            try await awaitWithTimeout("encrypted ECHO teardown") { try await echo.value }
            XCTFail("the rejected plaintext interim must not complete ECHO")
        } catch {
        }
    }

    func testEncryptedEarlyFinalDiscardsPlaintextFinalUntilSendCompletes() async throws {
        try await assertEncryptedEarlyFinalDiscardsPlaintextPostFinalFrame(isInterim: false)
    }

    func testEncryptedEarlyFinalDiscardsPlaintextStatusPendingUntilSendCompletes() async throws {
        try await assertEncryptedEarlyFinalDiscardsPlaintextPostFinalFrame(isInterim: true)
    }

    func testCancelledParkedEchoDoesNotSendStaleFrameAfterCreditGrant() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey,
            initialCredits: 1
        )

        let first = Task { try await session.echo() }
        try await waitForOutboundFrameCount(1, transport: transport)
        let firstHeader = try SMB2Header.decode(try unframed(transport.outbound)[0])
        let second = Task { try await session.echo() }
        try await awaitWithTimeout("second ECHO parks on the credit waiter") {
            await session.waitForCreditWaiterCountForTesting(atLeast: 1)
        }
        XCTAssertEqual(try unframed(transport.outbound).count, 1, "second ECHO should be parked on credits")
        second.cancel()
        do {
            _ = try await awaitWithTimeout("cancel parked ECHO") { try await second.value }
            XCTFail("cancelled parked ECHO unexpectedly completed")
        } catch is CancellationError {
        }

        transport.enqueueInbound(try framed([
            smb2EchoResponse(messageId: firstHeader.messageId, credits: 1)
        ]))
        try await awaitWithTimeout("first ECHO") { try await first.value }
        try await awaitWithTimeout("grant frame is fully dispatched after cancellation") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 1)
        }
        // Cancellation legitimately emits an SMB2 CANCEL frame; the regression under test
        // is a stale ECHO being replayed once the grant arrives, so count ECHO frames only.
        let echoFrames = try unframed(transport.outbound).filter {
            (try? SMB2Header.decode($0).command) == SMB2Commands.echo
        }
        XCTAssertEqual(echoFrames.count, 1)
    }

    private func assertEncryptedEarlyFinalDiscardsPlaintextPostFinalFrame(isInterim: Bool) async throws {
        let transport = ControlledReceiveTransport()
        let encryptionKey = [UInt8](repeating: 0x6D, count: 16)
        let sessionId: UInt64 = 0x8877_6655_4433_2211
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 4
        )
        await session.installEncryptionStateForTesting(
            encryptionKey: encryptionKey,
            decryptionKey: encryptionKey,
            sessionId: sessionId
        )
        var sessionJoined = false
        defer {
            if !sessionJoined {
                transport.releaseBlockedSend()
                Task { await session.closeTransportAndWait(cause: "encrypted_early_final_test_cleanup") }
            }
        }

        // R keeps the single reader alive while X is still inside transport.send.
        let unrelatedRequest = Task { try await session.echo() }
        try await awaitWithTimeout("unrelated encrypted ECHO sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let unrelatedRequestBytes = try XCTUnwrap(try unframed(transport.outbound).first)
        XCTAssertTrue(unrelatedRequestBytes.starts(with: SMB3TransformHeader.protocolId))
        let readerClock = ManualSMBSleeper()
        try await awaitWithTimeout("reader waits for R response") {
            try await transport.waitForReceiveCount(
                atLeast: 1,
                timeout: .seconds(1),
                sleeper: { try await readerClock.sleep(for: $0) }
            )
        }
        let readerRunningForR = await session.receiveLoopRunningForTesting()
        XCTAssertTrue(readerRunningForR)

        transport.blockNextSend()
        let earlyFinalRequest = Task { try await session.echo() }
        let sendClock = ManualSMBSleeper()
        try await awaitWithTimeout("encrypted X send is held") {
            try await transport.waitForBlockedSendCount(
                // The attempt counter is signalled before the blocked bytes are stored.
                atLeast: 1,
                timeout: .seconds(1),
                sleeper: { try await sendClock.sleep(for: $0) }
            )
        }
        let blockedSendBytes = try XCTUnwrap(transport.firstBlockedSendBytes)
        let blockedSendLength = try DirectTCPFraming.length(from: Array(blockedSendBytes.prefix(4)))
        XCTAssertEqual(
            Array(blockedSendBytes[4..<(4 + blockedSendLength)].prefix(4)),
            SMB3TransformHeader.protocolId,
            "X must be an encrypted request while its send completion is held"
        )
        let pendingRequests = await session.pendingCountForTesting()
        XCTAssertEqual(pendingRequests, 2)

        // The fresh session assigns R MID 0 and X MID 1. X's transform is authenticated,
        // with matching command, MID, and inner/outer SessionId.
        let xMessageId: UInt64 = 1
        let earlyFinal = try SMB2Header(
            command: SMB2Commands.echo,
            credits: 1,
            messageId: xMessageId,
            sessionId: sessionId
        ).encode() + [4, 0, 0, 0]
        let encryptedEarlyFinal = try smb3CCMTransform(
            earlyFinal,
            key: encryptionKey,
            nonce: Array(repeating: 0x41, count: 11),
            sessionId: sessionId
        )
        transport.enqueueInbound(try framed([encryptedEarlyFinal]))
        try await awaitWithTimeout("encrypted early final accepted for X") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 1)
        }
        let finalSeenBeforeSend = await session.pendingFinalSeenForTesting(messageId: xMessageId)
        let callerResumedBeforeSend = await session.pendingContinuationResumedForTesting(messageId: xMessageId)
        XCTAssertTrue(finalSeenBeforeSend)
        XCTAssertFalse(callerResumedBeforeSend)
        let sessionOpenAfterEarlyFinal = !(await session.isTransportClosedForTesting())
        XCTAssertTrue(sessionOpenAfterEarlyFinal)

        let plaintextPostFinal: [UInt8]
        if isInterim {
            plaintextPostFinal = try smb2AsyncPendingResponse(
                command: SMB2Commands.echo,
                messageId: xMessageId,
                asyncId: 0x1234_5678,
                sessionId: sessionId,
                credits: UInt16.max
            )
        } else {
            plaintextPostFinal = try SMB2Header(
                command: SMB2Commands.echo,
                credits: UInt16.max,
                messageId: xMessageId,
                sessionId: sessionId
            ).encode() + [4, 0, 0, 0]
        }
        let dispatchCountAfterEarlyFinal = await session.receivedPacketDispatchCountForTesting()
        transport.enqueueInbound(try framed([plaintextPostFinal]))
        try await awaitWithTimeout("plaintext post-final frame discarded while X send is held") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: dispatchCountAfterEarlyFinal + 1)
        }
        let sessionOpenWhileXSendHeld = !(await session.isTransportClosedForTesting())
        XCTAssertTrue(sessionOpenWhileXSendHeld)
        let readerRunningWhileXSendHeld = await session.receiveLoopRunningForTesting()
        XCTAssertTrue(readerRunningWhileXSendHeld)
        let finalStillSeenBeforeSend = await session.pendingFinalSeenForTesting(messageId: xMessageId)
        let callerStillBlocked = await session.pendingContinuationResumedForTesting(messageId: xMessageId)
        XCTAssertTrue(finalStillSeenBeforeSend)
        XCTAssertFalse(callerStillBlocked)

        let grantsBeforeSendRelease = await session.creditGrantReceiptCountForTesting()
        XCTAssertEqual(grantsBeforeSendRelease, 1, "the discarded plaintext frame grants no credits")
        transport.releaseBlockedSend()
        try await awaitWithTimeout("X succeeds after its full send") { try await earlyFinalRequest.value }
        let pendingAfterXCompletes = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterXCompletes, 1, "R remains outstanding after X completes")

        // Once X is retired, the same late plaintext frame is unknown and must also leave
        // the shared session and R's reader untouched.
        let dispatchCountAfterXCompletes = await session.receivedPacketDispatchCountForTesting()
        transport.enqueueInbound(try framed([plaintextPostFinal]))
        try await awaitWithTimeout("same plaintext frame discarded after X send completes") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: dispatchCountAfterXCompletes + 1)
        }
        let sessionOpenAfterPostSendDuplicate = !(await session.isTransportClosedForTesting())
        XCTAssertTrue(sessionOpenAfterPostSendDuplicate)

        let unrelatedFinal = try SMB2Header(
            command: SMB2Commands.echo,
            credits: 1,
            messageId: 0,
            sessionId: sessionId
        ).encode() + [4, 0, 0, 0]
        let encryptedUnrelatedFinal = try smb3CCMTransform(
            unrelatedFinal,
            key: encryptionKey,
            nonce: Array(repeating: 0x42, count: 11),
            sessionId: sessionId
        )
        transport.enqueueInbound(try framed([encryptedUnrelatedFinal]))
        try await awaitWithTimeout("R succeeds after X") { try await unrelatedRequest.value }
        let sessionOpenAfterBothRequests = !(await session.isTransportClosedForTesting())
        XCTAssertTrue(sessionOpenAfterBothRequests)
        XCTAssertEqual(transport.closeCount, 0)

        await session.closeTransportAndWait(cause: "encrypted_early_final_plaintext_post_final")
        sessionJoined = true
    }

    func testCancellingBlockedSendDoesNotCancelSharedSessionSendTask() async throws {
        let transport = BlockingSendTransport(inbound: [])
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            initialCredits: 2
        )

        let request = Task { try await session.echo() }
        for _ in 0..<100 where !transport.isSendStarted {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertTrue(transport.isSendStarted)

        request.cancel()
        XCTAssertTrue(transport.outbound.isEmpty, "cancel while transport.send is blocked must not emit a frame")
        do {
            try await awaitWithTimeout("cancelled blocked send") { try await request.value }
            XCTFail("expected CancellationError")
        } catch is CancellationError {
        }
        XCTAssertFalse(transport.didObserveSendCancellation)

        transport.releaseBlockedSend()
        for _ in 0..<100 where transport.outbound.isEmpty {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertFalse(transport.didObserveSendCancellation)

        var outboundFrames: [[UInt8]] = []
        for _ in 0..<100 {
            outboundFrames = try unframed(transport.outbound)
            if outboundFrames.count >= 2 { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertGreaterThanOrEqual(outboundFrames.count, 2)
        let requestHeader = try SMB2Header.decode(outboundFrames[0])
        let cancelHeader = try SMB2Header.decode(outboundFrames[1])
        XCTAssertEqual(requestHeader.command, SMB2Commands.echo)
        XCTAssertEqual(cancelHeader.command, SMB2Commands.cancel)
        XCTAssertEqual(cancelHeader.messageId, requestHeader.messageId)

        // Let the cancelled request's response drain, then satisfy the next request.
        transport.appendInbound(try framed([
            try smb2EchoResponse(messageId: requestHeader.messageId),
            try smb2EchoResponse(messageId: requestHeader.messageId + 1)
        ]))

        try await session.echo()
        XCTAssertFalse(transport.didObserveSendCancellation)
    }
}
