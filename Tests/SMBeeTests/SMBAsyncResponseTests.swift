import XCTest
@testable import SMBee

final class SMBAsyncResponseTests: SMBeeTestCase, SMBeeTestHelpers {
    // AsyncId 上位 32bit が非 zero でも treeId 照合に落ちない (issues/078 の相関バグの直接回帰)。
    func testAsyncInterimThenMatchingAsyncFinalCompletes() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let session = makeAsyncCorrelationSession(transport)
        let asyncId: UInt64 = 0x5566_7788_0000_0001

        let task = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 3)
        }
        try await waitForOutboundFrameCount(1, transport: transport)
        let readHeader = try SMB2Header.decode(try unframed(transport.outbound)[0])

        transport.enqueueInbound(try framed([
            try smb2AsyncPendingResponse(command: SMB2Commands.read, messageId: readHeader.messageId, asyncId: asyncId)
        ]))
        try await waitForDispatchCount(1, session: session)
        transport.enqueueInbound(try framed([
            try smb2AsyncReadResponse(Array("abc".utf8), messageId: readHeader.messageId, asyncId: asyncId)
        ]))

        let data = try await awaitWithTimeout("async final read") { try await task.value }
        XCTAssertEqual(data, Array("abc".utf8))
        let pendingCount = await session.pendingCountForTesting()
        XCTAssertEqual(pendingCount, 0)
    }

    func testAsyncFinalWithMismatchedAsyncIdFailsRequest() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let session = makeAsyncCorrelationSession(transport)

        let task = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 3)
        }
        defer { task.cancel() }
        try await waitForOutboundFrameCount(1, transport: transport)
        let readHeader = try SMB2Header.decode(try unframed(transport.outbound)[0])

        transport.enqueueInbound(try framed([
            try smb2AsyncPendingResponse(command: SMB2Commands.read, messageId: readHeader.messageId, asyncId: 7)
        ]))
        try await waitForDispatchCount(1, session: session)
        transport.enqueueInbound(try framed([
            try smb2AsyncReadResponse([0x61], messageId: readHeader.messageId, asyncId: 8)
        ]))

        do {
            _ = try await awaitWithTimeout("mismatched async final") { try await task.value }
            XCTFail("mismatched AsyncId final unexpectedly completed")
        } catch is CancellationError {
            XCTFail("expected a correlation failure, got cancellation")
        } catch is SMBTestTimeoutError {
            XCTFail("expected a correlation failure, got a timeout (possible hang)")
        } catch {
        }
    }

    func testAsyncFinalWithoutInterimIsRejected() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let session = makeAsyncCorrelationSession(transport)

        let task = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 3)
        }
        defer { task.cancel() }
        try await waitForOutboundFrameCount(1, transport: transport)
        let readHeader = try SMB2Header.decode(try unframed(transport.outbound)[0])

        transport.enqueueInbound(try framed([
            try smb2AsyncReadResponse([0x61], messageId: readHeader.messageId, asyncId: 9)
        ]))

        do {
            _ = try await awaitWithTimeout("async final without interim") { try await task.value }
            XCTFail("async final without interim unexpectedly completed")
        } catch is CancellationError {
            XCTFail("expected a correlation failure, got cancellation")
        } catch is SMBTestTimeoutError {
            XCTFail("expected a correlation failure, got a timeout (possible hang)")
        } catch {
        }
    }

    func testSecondInterimWithDifferentAsyncIdIsRejected() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let session = makeAsyncCorrelationSession(transport)

        let task = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 3)
        }
        defer { task.cancel() }
        try await waitForOutboundFrameCount(1, transport: transport)
        let readHeader = try SMB2Header.decode(try unframed(transport.outbound)[0])

        transport.enqueueInbound(try framed([
            try smb2AsyncPendingResponse(command: SMB2Commands.read, messageId: readHeader.messageId, asyncId: 7)
        ]))
        try await waitForDispatchCount(1, session: session)
        transport.enqueueInbound(try framed([
            try smb2AsyncPendingResponse(command: SMB2Commands.read, messageId: readHeader.messageId, asyncId: 8)
        ]))

        do {
            _ = try await awaitWithTimeout("second interim mismatch") { try await task.value }
            XCTFail("AsyncId change across interims unexpectedly completed")
        } catch is CancellationError {
            XCTFail("expected a correlation failure, got cancellation")
        } catch is SMBTestTimeoutError {
            XCTFail("expected a correlation failure, got a timeout (possible hang)")
        } catch {
        }
    }

    func testSyncFinalAfterAsyncInterimIsRejected() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let session = makeAsyncCorrelationSession(transport)

        let task = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 3)
        }
        defer { task.cancel() }
        try await waitForOutboundFrameCount(1, transport: transport)
        let readHeader = try SMB2Header.decode(try unframed(transport.outbound)[0])

        transport.enqueueInbound(try framed([
            try smb2AsyncPendingResponse(command: SMB2Commands.read, messageId: readHeader.messageId, asyncId: 7)
        ]))
        try await waitForDispatchCount(1, session: session)
        transport.enqueueInbound(try framed([
            try smb2ReadResponse([0x61], messageId: readHeader.messageId, treeId: 0x3344)
        ]))

        do {
            _ = try await awaitWithTimeout("sync final after interim") { try await task.value }
            XCTFail("sync final after async interim unexpectedly completed")
        } catch is CancellationError {
            XCTFail("expected a correlation failure, got cancellation")
        } catch is SMBTestTimeoutError {
            XCTFail("expected a correlation failure, got a timeout (possible hang)")
        } catch {
        }
    }

    // interim を処理済みの request の cancel は async CANCEL (保存済み AsyncId + 元 MessageId)。
    func testCancellationAfterInterimSendsAsyncCancel() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let session = makeAsyncCorrelationSession(transport)
        let asyncId: UInt64 = 0xdead_beef_0000_0042

        let task = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 3)
        }
        try await waitForOutboundFrameCount(1, transport: transport)
        let readHeader = try SMB2Header.decode(try unframed(transport.outbound)[0])

        transport.enqueueInbound(try framed([
            try smb2AsyncPendingResponse(command: SMB2Commands.read, messageId: readHeader.messageId, asyncId: asyncId)
        ]))
        try await waitForDispatchCount(1, session: session)

        task.cancel()
        try await waitForOutboundFrameCount(2, transport: transport)
        let cancelHeader = try SMB2Header.decode(try unframed(transport.outbound)[1])
        XCTAssertEqual(cancelHeader.command, SMB2Commands.cancel)
        XCTAssertTrue(cancelHeader.isAsync)
        XCTAssertEqual(cancelHeader.asyncId, asyncId)
        XCTAssertEqual(cancelHeader.messageId, readHeader.messageId)

        do {
            _ = try await awaitWithTimeout("cancelled async read") { try await task.value }
            XCTFail("cancelled READ unexpectedly completed")
        } catch is CancellationError {
        }
    }

    // cancel 先着なら sync CANCEL を送り、後着 interim では 2 本目の CANCEL を送らない。
    // tombstone は interim の AsyncId を保存し、async final を相関検査のうえ drain する。
    func testCancelBeforeInterimDrainsTombstoneWithAsyncFinal() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let session = makeAsyncCorrelationSession(transport)
        let asyncId: UInt64 = 0x0bad_cafe_0000_0001

        let task = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 3)
        }
        try await waitForOutboundFrameCount(1, transport: transport)
        let readHeader = try SMB2Header.decode(try unframed(transport.outbound)[0])

        task.cancel()
        try await waitForOutboundFrameCount(2, transport: transport)
        let cancelHeader = try SMB2Header.decode(try unframed(transport.outbound)[1])
        XCTAssertEqual(cancelHeader.treeId, 0)
        XCTAssertNil(cancelHeader.asyncId)
        do {
            _ = try await awaitWithTimeout("cancelled read") { try await task.value }
            XCTFail("cancelled READ unexpectedly completed")
        } catch is CancellationError {
        }

        let dispatchBase = await session.receivedPacketDispatchCountForTesting()
        transport.enqueueInbound(try framed([
            try smb2AsyncPendingResponse(command: SMB2Commands.read, messageId: readHeader.messageId, asyncId: asyncId)
        ]))
        try await waitForDispatchCount(dispatchBase + 1, session: session)
        transport.enqueueInbound(try framed([
            try smb2AsyncReadResponse([0x61], messageId: readHeader.messageId, asyncId: asyncId)
        ]))
        try await waitForDispatchCount(dispatchBase + 2, session: session)

        // No second CANCEL was sent for the late interim, and the tombstone drained.
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 2)
        let pendingCount = await session.pendingCountForTesting()
        let wirePendingCount = await session.wirePendingRecordCountForTesting()
        XCTAssertEqual(pendingCount, 0)
        XCTAssertEqual(wirePendingCount, 0, "the cancellation tombstone is retired by its async final")
    }

    func testAsyncPendingInterimResponseIsDiscardedBeforeFinalResponse() throws {
        let pending = try SMB2Header.asyncHeader(
            status: SMB2Status.pending,
            command: SMB2Commands.flush,
            messageId: 17,
            asyncId: 0x5566_7788_0000_0001,
            sessionId: 0x1122_3344
        ).encode()
        let final = try SMB2Header(
            command: SMB2Commands.flush,
            messageId: 17,
            treeId: 0x5566_7788,
            sessionId: 0x1122_3344
        ).encode()
        var mockResponses = [pending, final]

        while try SMB2AsyncInterim.isInterim(SMB2Header.decode(mockResponses[0])) {
            mockResponses.removeFirst()
        }

        let header = try SMB2Header.decode(mockResponses[0])
        XCTAssertEqual(header.status, SMB2Status.success)
        XCTAssertEqual(header.command, SMB2Commands.flush)
        XCTAssertEqual(header.messageId, 17)
    }

    func testAsyncPendingRequiresAsyncCommandFlag() throws {
        let pending = try SMB2Header(
            status: SMB2Status.pending,
            command: SMB2Commands.write,
            messageId: 18
        ).encode()

        XCTAssertThrowsError(try SMB2AsyncInterim.isInterim(SMB2Header.decode(pending))) { error in
            XCTAssertEqual(error as? SMBCodecError, .invalidValue("SMB2 STATUS_PENDING response missing ASYNC_COMMAND flag"))
        }
    }

    private func smb2AsyncReadResponse(
        _ payload: [UInt8],
        messageId: UInt64,
        asyncId: UInt64,
        credits: UInt16 = 1
    ) throws -> [UInt8] {
        var response = try SMB2Header.asyncHeader(
            command: SMB2Commands.read,
            credits: credits,
            messageId: messageId,
            asyncId: asyncId
        ).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 16))
        writeUInt16LE(17, to: &response, at: 64)
        response[66] = 80
        writeUInt32LE(UInt32(payload.count), to: &response, at: 68)
        response.append(contentsOf: payload)
        return response
    }

    private func makeAsyncCorrelationSession(_ transport: ControlledReceiveTransport) -> SMBSession {
        SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )
    }

    private func waitForDispatchCount(_ expected: Int, session: SMBSession) async throws {
        try await awaitWithTimeout("dispatch count \(expected)") {
            while await session.receivedPacketDispatchCountForTesting() < expected {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
    }
}
