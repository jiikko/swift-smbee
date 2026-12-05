import XCTest
@testable import SMBee

final class SMBSessionReadWriteDemuxTests: SMBeeTestCase, SMBeeTestHelpers {
    func testSessionReadChunkReadsOneResponseAtRequestedOffset() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2ReadResponse(Array("hel".utf8), messageId: 0, treeId: 0x3344),
            try smb2ReadResponse(Array("lo".utf8), messageId: 1, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        let first = try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 10, length: 5)
        let second = try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 13, length: 2)

        XCTAssertEqual(first, Array("hel".utf8))
        XCTAssertEqual(second, Array("lo".utf8))
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(try SMB2Header.decode(requests[0]).command, SMB2Commands.read)
        XCTAssertEqual(readUInt64LE(requests[0], at: 72), 10)
        XCTAssertEqual(readUInt32LE(requests[0], at: 68), 5)
        XCTAssertEqual(try SMB2Header.decode(requests[1]).command, SMB2Commands.read)
        XCTAssertEqual(readUInt64LE(requests[1], at: 72), 13)
        XCTAssertEqual(readUInt32LE(requests[1], at: 68), 2)
    }

    func testSessionReadChunkDoesNotReplayPreviousChunkAfterConnectionLoss() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )
        let firstRead = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 5)
        }
        try await awaitWithTimeout("first read request sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let firstRequest = try XCTUnwrap(try unframed(transport.outbound).first)
        let firstRequestHeader = try SMB2Header.decode(firstRequest)
        transport.enqueueInbound(try DirectTCPFraming.frame(
            smb2ReadResponse(Array("hel".utf8), messageId: firstRequestHeader.messageId, treeId: 0x3344)
        ))
        let first = try await awaitWithTimeout("first read response") { try await firstRead.value }
        XCTAssertEqual(first, Array("hel".utf8))

        let secondRead = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 3, length: 2)
        }
        try await awaitWithTimeout("second read request sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 2)
        }
        await session.closeTransport(cause: "test_connection_loss_after_partial_read")

        do {
            _ = try await awaitWithTimeout("second read fails after connection loss") { try await secondRead.value }
            XCTFail("expected connectionClosed")
        } catch SMBTransportError.connectionClosed {
            let requests = try unframed(transport.outbound)
            XCTAssertEqual(requests.count, 2)
            XCTAssertEqual(readUInt64LE(requests[1], at: 72), 3)
        } catch {
            XCTFail("expected connectionClosed, got \(error)")
        }
    }

    func testRequestAfterReceiveLoopFailureFailsWithoutCreditWait() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        let firstRead = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 3)
        }
        try await awaitWithTimeout("first read before peer EOF") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let firstRequest = try XCTUnwrap(try unframed(transport.outbound).first)
        let firstRequestHeader = try SMB2Header.decode(firstRequest)
        transport.enqueueInbound(try DirectTCPFraming.frame(
            smb2ReadResponse(Array("hel".utf8), messageId: firstRequestHeader.messageId, treeId: 0x3344)
        ))
        _ = try await awaitWithTimeout("first read response before peer EOF") { try await firstRead.value }
        transport.finishInput()
        do {
            _ = try await awaitWithTimeout("request after receive failure") {
                try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 3, length: 2)
            }
            XCTFail("expected connectionClosed")
        } catch SMBTransportError.connectionClosed {
            // Expected: the second request must not park on the exhausted credit window.
        } catch {
            XCTFail("expected connectionClosed, got \(error)")
        }
    }

    func testOperationsAfterClosedTransportFailWithExistingWireFailureWithoutPendingResponse() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(InMemoryTransport()),
            signingKey: testSessionSigningKey
        )

        await session.failWireForTesting(error: SMBTransportError.timedOut)
        await session.closeTransport(cause: "unit_test")

        do {
            try await awaitWithTimeout("ECHO after closed transport") {
                try await session.echo()
            }
            XCTFail("ECHO unexpectedly completed after transport close")
        } catch SMBTransportError.timedOut {
            // The first wire failure remains the terminal session error.
        } catch {
            XCTFail("expected timedOut, got \(error)")
        }
        let pendingAfterEcho = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterEcho, 0)

        do {
            _ = try await awaitWithTimeout("READ after closed transport") {
                try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 1)
            }
            XCTFail("READ unexpectedly completed after transport close")
        } catch SMBTransportError.timedOut {
            // The operation must fail before installing a pending continuation.
        } catch {
            XCTFail("expected timedOut, got \(error)")
        }
        let pendingAfterRead = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterRead, 0)
    }

    func testConcurrentReadChunksDemuxOutOfOrderResponses() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey,
            initialCredits: 2
        )

        let first = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 3)
        }
        let second = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 3, length: 2)
        }

        try await waitForOutboundFrameCount(2, transport: transport)
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 2)
        // messageId assignment follows actor arrival order, which is scheduler dependent:
        // do NOT assume `first` got messageId 0 (issues/010 — the old assumption made the
        // Linux global executor hang the suite when `second` arrived first). Map each
        // request's messageId by its read offset instead, and answer out of order.
        let headersByOffset = Dictionary(uniqueKeysWithValues: try requests.map { request in
            (readUInt64LE(request, at: 72), try SMB2Header.decode(request))
        })
        guard let firstHeader = headersByOffset[0], let secondHeader = headersByOffset[3] else {
            XCTFail("expected READ requests for offsets 0 and 3, got \(headersByOffset.keys.sorted())")
            return
        }

        transport.enqueueInbound(try framed([smb2ReadResponse(Array("lo".utf8), messageId: secondHeader.messageId, treeId: 0x3344)]))
        let secondData = try await awaitWithTimeout("second.readChunk") { try await second.value }
        XCTAssertEqual(secondData, Array("lo".utf8))

        transport.enqueueInbound(try framed([smb2ReadResponse(Array("hel".utf8), messageId: firstHeader.messageId, treeId: 0x3344)]))
        let firstData = try await awaitWithTimeout("first.readChunk") { try await first.value }
        XCTAssertEqual(firstData, Array("hel".utf8))
    }

    func testUnsolicitedOplockBreakNotificationIsIgnoredByDemux() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        let read = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 5)
        }
        try await waitForOutboundFrameCount(1, transport: transport)

        // Server-initiated break notification: MessageId = 0xFFFF... / command = OPLOCK_BREAK.
        // It must be dropped, not queued as an orphan or delivered to the pending read.
        let breakNotification = try smb2StatusResponse(
            status: SMB2Status.success,
            command: SMB2Commands.oplockBreak,
            messageId: UInt64.max,
            treeId: 0x3344
        )
        transport.enqueueInbound(try framed([breakNotification]))
        transport.enqueueInbound(try framed([smb2ReadResponse(Array("hello".utf8), messageId: 0, treeId: 0x3344)]))

        let data = try await awaitWithTimeout("read.readChunk") { try await read.value }
        XCTAssertEqual(data, Array("hello".utf8))
    }

    func testSessionWriteWithOneCreditSplitsMultiCreditPayload() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2WriteResponse(count: 65_536, messageId: 0, treeId: 0x3344),
            try smb2WriteResponse(count: 65_536, messageId: 1, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            initialCredits: 1
        )

        try await session.write(
            treeId: 0x3344,
            fileId: fileId,
            data: Array(repeating: 0x41, count: 128 * 1024)
        )

        let writes = try unframed(transport.outbound).filter {
            try SMB2Header.decode($0).command == SMB2Commands.write
        }
        XCTAssertEqual(try writes.map { try writePayload(from: $0).count }, [65_536, 65_536])
    }
}
