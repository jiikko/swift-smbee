import XCTest
@testable import SMBee

/// A prefix read in one round trip (issue 067): CREATE and READ go out in one frame, and nobody waits for the CLOSE.
final class SMBCompoundedReadTests: SMBeeTestCase, SMBeeTestHelpers {
    private let fileId = SMBTestWire.hexBytes("00112233445566778899aabbccddeeff")
    private let treeId: UInt32 = 0x3344
    private let sessionId: UInt64 = 0x1122_3344_5566_7788
    private let encryptionKey = [UInt8](repeating: 0x6D, count: 16)
    private let hello = Array("hello".utf8)

    private static let openAndRead = [SMB2Commands.create, SMB2Commands.read]
    private static let open = [SMB2Commands.create]
    private static let read = [SMB2Commands.read]
    private static let close = [SMB2Commands.close]
    private static let echo = [SMB2Commands.echo]
    private static let cancel = [SMB2Commands.cancel]

    // MARK: The frame

    func testTheReadFollowsTheCreateInOneFrameAndNamesItsFile() async throws {
        let wire = await makeExchange()
        await wire.session.setSessionIdForTesting(sessionId)
        let read = Task { [client = wire.client] in try await client.readPrefix(path: "head.bin", maxLength: 65_536) }
        try await waitForOutboundFrameCount(1, transport: wire.transport)

        let requests = try SMBTestWire.uncompounded(try unframed(wire.transport.outbound)[0])
        let headers = try requests.map(SMB2Header.decode)
        XCTAssertEqual(headers.map(\.command), Self.openAndRead)
        XCTAssertEqual(headers.map(\.messageId), [0, 1])
        XCTAssertEqual(headers.map(\.treeId), [treeId, treeId])
        XCTAssertEqual(headers.map(\.sessionId), [sessionId, sessionId])
        XCTAssertEqual(headers.map { $0.flags & SMB2Flags.relatedOperations }, [0, SMB2Flags.relatedOperations])
        XCTAssertEqual(try createRequestName(requests[0]), "head.bin")
        XCTAssertEqual(readUInt32LE(requests[1], at: 68), 65_536)
        XCTAssertEqual(readUInt64LE(requests[1], at: 72), 0)
        XCTAssertEqual(Array(requests[1][80..<96]), [UInt8](repeating: 0xFF, count: 16))
        for request in requests {
            XCTAssertEqual(
                request,
                try signedTestPacket(request, algorithm: .aesCMAC, key: testSessionSigningKey, sender: .client),
                "each request is signed by itself"
            )
        }

        try answer(wire, [[createResponse(sessionId: sessionId), readResponse(hello, sessionId: sessionId)]])
        let data = try await awaitWithTimeout("prefix read") { try await read.value }
        XCTAssertEqual(data, hello)

        try await waitForOutboundFrameCount(2, transport: wire.transport)
        let close = try unframed(wire.transport.outbound)[1]
        XCTAssertEqual(try SMB2Header.decode(close).command, SMB2Commands.close)
        XCTAssertEqual(try SMB2Header.decode(close).messageId, 2)
        XCTAssertEqual(Array(close[72..<88]), fileId)
        await wire.session.closeTransportAndWait(cause: "compounded_read_test_complete")
    }

    func testOneTransformCarriesBothRequestsOfAnEncryptedSession() async throws {
        for algorithm in [SMBSessionEncryptionAlgorithm.aes128CCM, .aes128GCM] {
            let transport = ControlledReceiveTransport()
            let (session, client) = await makeEncryptedClient(on: transport, algorithm: algorithm)

            let read = Task { try await client.readPrefix(path: "head.bin", maxLength: 16) }
            try await waitForOutboundFrameCount(1, transport: transport)
            let frame = try unframed(transport.outbound)[0]
            let requests = try SMBTestWire.uncompounded(try openTestTransform(frame, key: encryptionKey, algorithm: algorithm))
                .map(SMB2Header.decode)
            XCTAssertEqual(requests.map(\.command), Self.openAndRead)
            XCTAssertEqual(requests.map(\.messageId), [0, 1])
            XCTAssertEqual(requests.map { $0.flags & SMB2Flags.signed }, [0, 0])

            let responses = SMBTestWire.compounded([try createResponse(sessionId: sessionId), try readResponse(hello, sessionId: sessionId)])
            transport.enqueueInbound(try framed([try sealed(responses, algorithm: algorithm)]))
            let data = try await awaitWithTimeout("encrypted prefix read") { try await read.value }
            XCTAssertEqual(data, hello)
            await session.closeTransportAndWait(cause: "encrypted_compounded_read_test_complete")
        }
    }

    // MARK: What the caller gets

    func testTheDataIsTheStartOfTheFileForEverySizeAndLength() async throws {
        for size in [0, 1, 65_535, 65_536, 65_537, 100_000] {
            let content = (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 7) }
            for length in [1, 65_535, 65_536, 65_537, 131_072] {
                for credits: UInt32 in [1, 2, 8] {
                    let label = "size=\(size) length=\(length) credits=\(credits)"
                    let server = OneFileServer(content: content)
                    let (session, client) = await makeClient(on: server, credits: credits)

                    let data = try await awaitWithTimeout("prefix read \(label)") {
                        try await client.readPrefix(path: "head.bin", maxLength: UInt64(length))
                    }
                    XCTAssertTrue(data == Array(content.prefix(length)), "\(label): got \(data.count) bytes")

                    await session.waitForBackgroundClosesForTesting()
                    let frames = try server.frames
                    let inOneFrame = length <= 65_536 && credits >= 2
                    XCTAssertEqual(frames.first, inOneFrame ? Self.openAndRead : Self.open, label)
                    if inOneFrame { XCTAssertEqual(frames, [Self.openAndRead, Self.close], label) }
                    let balance = await session.creditBalanceForTesting()
                    XCTAssertEqual(balance, credits, label)
                }
            }
        }
    }

    func testAPrefixLongerThanTheServersMaxReadSizeIsReadAfterTheCreate() async throws {
        for (length, frames) in [(32_768, [Self.openAndRead]), (32_769, [Self.open, Self.read])] {
            let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(
                authenticatedTreeResponses(credential: .anonymous, maxReadSize: 32_768) + [
                    try smb2CreateResponse(fileId: fileId, messageId: 4, treeId: treeId, size: 5),
                    try smb2ReadResponse(hello, messageId: 5, treeId: treeId),
                    closeResponse(messageId: 6)
                ]
            ), credential: .anonymous)
            let client = try await SMBClient.connect(host: "server", share: "share", credential: .anonymous, makeTransport: { transport })
            let session = await client.wireSessionForTesting()
            await session.grantCreditsForTesting(8)

            let data = try await client.readPrefix(path: "head.bin", maxLength: UInt64(length))

            XCTAssertEqual(data, hello)
            await session.waitForBackgroundClosesForTesting()
            XCTAssertEqual(Array(try commandsByFrame(transport.outbound).dropFirst(4)), frames + [Self.close], "length=\(length)")
        }
    }

    func testTheStreamGivesTheSameBytesAndNoChunkForAnEmptyFile() async throws {
        for content in [hello, []] {
            let server = OneFileServer(content: content)
            let (session, client) = await makeClient(on: server)
            let chunks = ChunkRecorder()

            try await client.withPrefixReadStream(path: "head.bin", maxLength: 65_536) { chunks.append($0) }

            XCTAssertEqual(chunks.values, content.isEmpty ? [] : [content])
            await session.waitForBackgroundClosesForTesting()
            XCTAssertEqual(try server.frames, [Self.openAndRead, Self.close])
        }
    }

    func testReadsAtTheSameTimeAllTakeOneRoundTrip() async throws {
        let server = OneFileServer(content: hello)
        // Enough for the two requests of every read and for its CLOSE.
        let (session, client) = await makeClient(on: server, credits: 128)

        try await withThrowingTaskGroup(of: [UInt8].self) { group in
            for _ in 0..<40 { group.addTask { try await client.readPrefix(path: "head.bin", maxLength: 65_536) } }
            for try await data in group { XCTAssertEqual(data, hello) }
        }

        await session.waitForBackgroundClosesForTesting()
        let frames = try server.frames
        XCTAssertEqual(frames.filter { $0 == Self.openAndRead }.count, 40)
        XCTAssertEqual(frames.filter { $0 == Self.close }.count, 40)
        let balance = await session.creditBalanceForTesting()
        let requests = await session.requestRecordCountForTesting()
        XCTAssertEqual(balance, 128)
        XCTAssertEqual(requests, 0)
    }

    func testANameThatDoesNotFitInARequestSendsNothingAndGivesBackTheCredits() async throws {
        let server = OneFileServer(content: hello)
        let (session, client) = await makeClient(on: server)

        do {
            _ = try await client.readPrefix(path: String(repeating: "a", count: 40_000), maxLength: 16)
            XCTFail("the name is longer than a CREATE can say")
        } catch SMBCodecError.invalidValue {
        }

        XCTAssertEqual(try server.frames, [])
        let balance = await session.creditBalanceForTesting()
        let requests = await session.requestRecordCountForTesting()
        XCTAssertEqual(balance, 8)
        XCTAssertEqual(requests, 0)
    }

    // MARK: Responses in several frames

    func testTheResponsesMayComeInOneFrameOrInTwoAndInAnyOrder() async throws {
        let (create, read) = (try createResponse(), try readResponse(hello))
        for frames in [[[create, read]], [[create], [read]], [[read], [create]]] {
            let wire = await makeExchange()
            let task = Task { [client = wire.client] in try await client.readPrefix(path: "head.bin", maxLength: 16) }
            try await waitForOutboundFrameCount(1, transport: wire.transport)

            for (index, frame) in frames.enumerated() {
                let unanswered = await wire.session.pendingCountForTesting()
                XCTAssertEqual(unanswered, 2 - index, "the caller waits for both")
                try answer(wire, [frame])
                await wire.session.waitForReceivedPacketDispatchCountForTesting(atLeast: index + 1)
            }

            let data = try await awaitWithTimeout("prefix read") { try await task.value }
            XCTAssertEqual(data, hello)
            await wire.session.closeTransportAndWait(cause: "compounded_read_order_test_complete")
        }
    }

    func testAReadThatTheServerHoldsAnswersAfterItsInterimResponse() async throws {
        let wire = await makeExchange()
        let task = Task { [client = wire.client] in try await client.readPrefix(path: "head.bin", maxLength: 16) }
        try await waitForOutboundFrameCount(1, transport: wire.transport)

        try answer(wire, [
            [createResponse()],
            [smb2AsyncPendingResponse(command: SMB2Commands.read, messageId: 1, asyncId: 8)],
            [asynchronous(readResponse(hello), asyncId: 8)]
        ])

        let data = try await awaitWithTimeout("prefix read") { try await task.value }
        XCTAssertEqual(data, hello)
        await wire.session.closeTransportAndWait(cause: "held_compounded_read_test_complete")
    }

    /// MS-SMB2 3.3.5.2.7.2: the requests after an asynchronous one are asynchronous too, and only that one has an interim response.
    func testACreateThatTheServerHoldsMakesTheReadAsynchronousToo() async throws {
        let wire = await makeExchange()
        let task = Task { [client = wire.client] in try await client.readPrefix(path: "head.bin", maxLength: 16) }
        try await waitForOutboundFrameCount(1, transport: wire.transport)

        try answer(wire, [
            [smb2AsyncPendingResponse(command: SMB2Commands.create, messageId: 0, asyncId: 7)],
            [asynchronous(createResponse(), asyncId: 7), asynchronous(readResponse(hello), asyncId: 8)]
        ])

        let data = try await awaitWithTimeout("prefix read") { try await task.value }
        XCTAssertEqual(data, hello)
        await wire.session.closeTransportAndWait(cause: "asynchronous_compounded_read_test_complete")
    }

    func testAnAsynchronousAnswerThatNoInterimResponseAnnouncedIsRefused() async throws {
        let (create, read) = (try createResponse(), try readResponse(hello))
        let interim = try smb2AsyncPendingResponse(command: SMB2Commands.read, messageId: 1, asyncId: 8)
        for (frames, mismatch) in [
            ([[create], [interim], [try asynchronous(read, asyncId: 9)]], "9/8"),
            ([[try asynchronous(create, asyncId: 7), try asynchronous(read, asyncId: 8)]], "7/no interim")
        ] {
            let wire = await makeExchange()
            let task = Task { [client = wire.client] in try await client.readPrefix(path: "head.bin", maxLength: 16) }
            try await waitForOutboundFrameCount(1, transport: wire.transport)

            try answer(wire, frames)

            do {
                _ = try await awaitWithTimeout("prefix read") { try await task.value }
                XCTFail("no request has this AsyncId")
            } catch SMBCodecError.invalidValue(let message) {
                XCTAssertTrue(message.hasPrefix("SMB2 async final AsyncId mismatch \(mismatch)"), message)
            }
            await wire.session.closeTransportAndWait(cause: "mismatched_compounded_read_test_complete")
        }
    }

    func testAnAnswerToTheReadFromAnotherSessionOrTreeIsRefused() async throws {
        let create = try createResponse(sessionId: sessionId)
        for (read, mismatch) in [
            (try readResponse(hello, sessionId: sessionId + 1), "session=\(sessionId + 1)/\(sessionId)"),
            (try smb2ReadResponse(hello, messageId: 1, treeId: treeId + 1, sessionId: sessionId), "tree=\(treeId + 1)/\(treeId)")
        ] {
            let wire = await makeExchange()
            await wire.session.setWireStateForTesting(sessionId: sessionId)
            let task = Task { [client = wire.client] in try await client.readPrefix(path: "head.bin", maxLength: 16) }
            try await waitForOutboundFrameCount(1, transport: wire.transport)

            try answer(wire, [[create], [read]])

            do {
                _ = try await awaitWithTimeout("prefix read") { try await task.value }
                XCTFail("this is not the answer to the request")
            } catch SMBCodecError.invalidValue(let message) {
                XCTAssertTrue(message.hasPrefix("SMB response correlation mismatch \(mismatch)"), message)
            }
            await wire.session.closeTransportAndWait(cause: "uncorrelated_compounded_read_test_complete")
        }
    }

    // MARK: The protection of the responses

    func testAnAnswerToTheReadThatIsNotSignedIsRefused() async throws {
        let (create, read) = (try createResponse(), try readResponse(hello))
        func signed(_ response: [UInt8]) throws -> [UInt8] {
            try signedTestPacket(response, algorithm: .aesCMAC, key: testSessionSigningKey, sender: .server)
        }
        let inOneFrame = try SMBTestWire.uncompounded(SMBTestWire.compounded([create, read]))
        for frames in [[try signed(inOneFrame[0]) + inOneFrame[1]], [try signed(create), read]] {
            let transport = ControlledReceiveTransport()
            let session = SMBSession(
                host: "server", port: 445, credential: .anonymous, transport: transport,
                signingKey: testSessionSigningKey, initialCredits: 8
            )
            let client = SMBClientSession(session: session, treeId: treeId)
            let task = Task { try await client.readPrefix(path: "head.bin", maxLength: 16) }
            try await waitForOutboundFrameCount(1, transport: transport)

            transport.enqueueInbound(try framed(frames))

            do {
                _ = try await awaitWithTimeout("prefix read") { try await task.value }
                XCTFail("nothing says that the server sent this data")
            } catch SMBCodecError.invalidValue(let message) {
                XCTAssertTrue(message.hasPrefix("SMB response missing required signature MessageId 1"), message)
            }
            await session.closeTransportAndWait(cause: "unsigned_compounded_read_test_complete")
        }
    }

    func testAnAnswerToTheReadThatIsNotEncryptedIsRefused() async throws {
        let transport = ControlledReceiveTransport()
        let (session, client) = await makeEncryptedClient(on: transport, algorithm: .aes128GCM)
        let task = Task { try await client.readPrefix(path: "head.bin", maxLength: 16) }
        try await waitForOutboundFrameCount(1, transport: transport)

        transport.enqueueInbound(try framed([
            try sealed(try createResponse(sessionId: sessionId), algorithm: .aes128GCM),
            try readResponse(hello, sessionId: sessionId)
        ]))

        do {
            _ = try await awaitWithTimeout("prefix read") { try await task.value }
            XCTFail("the data came in the clear")
        } catch SMBCodecError.invalidValue(let message) {
            XCTAssertTrue(message.hasPrefix("plaintext SMB response to an encrypted request MessageId 1"), message)
        }
        await session.closeTransportAndWait(cause: "plaintext_compounded_read_test_complete")
    }

    // MARK: Failures of the file

    func testAFileThatCannotBeOpenedFailsWithTheErrorOfTheCreate() async throws {
        for readStatus in [SMB2Status.objectNameNotFound, SMB2Status.invalidParameter] {
            let warnings = WarningRecorder()
            let server = OneFileServer(content: hello) { request in
                request.command == SMB2Commands.create ? SMB2Status.objectNameNotFound : request.isRelated ? readStatus : nil
            }
            let (session, client) = await makeClient(on: server, warnings: warnings)

            for _ in 0..<2 {
                do {
                    _ = try await client.readPrefix(path: "missing.bin", maxLength: 16)
                    XCTFail("the file does not exist")
                } catch SMBError.notFound {
                }
            }

            await session.waitForBackgroundClosesForTesting()
            XCTAssertEqual(try server.frames, [Self.openAndRead, Self.openAndRead], "there is no handle to close")
            XCTAssertEqual(warnings.warnings, [])
            let balance = await session.creditBalanceForTesting()
            XCTAssertEqual(balance, 8)
        }
    }

    func testAReadThatFailedIsSentOnceMoreByItselfAndDecides() async throws {
        for (isStillLocked, tooLong) in [(true, false), (false, false), (false, true)] {
            let warnings = WarningRecorder()
            let server = OneFileServer(content: hello, excess: tooLong ? 100 : 0) { request in
                guard request.command == SMB2Commands.read, !tooLong else { return nil }
                return request.isRelated || isStillLocked ? SMB2Status.fileLockConflict : nil
            }
            let (session, client) = await makeClient(on: server, warnings: warnings)

            for _ in 0..<2 {
                do {
                    let data = try await client.readPrefix(path: "locked.bin", maxLength: 16)
                    XCTAssertFalse(isStillLocked)
                    XCTAssertEqual(data, hello)
                } catch SMBError.lockConflict {
                    XCTAssertTrue(isStillLocked)
                }
            }

            await session.waitForBackgroundClosesForTesting()
            let once = [Self.openAndRead, Self.read, Self.close]
            XCTAssertEqual(try server.frames, once + once, "one failed READ says nothing about the next file")
            XCTAssertEqual(warnings.warnings, [])
        }
    }

    func testTheReadThatIsSentAgainNamesTheHandleOfTheCreate() async throws {
        let server = OneFileServer(content: hello) { $0.isRelated ? SMB2Status.fileLockConflict : nil }
        let (session, client) = await makeClient(on: server)

        _ = try await client.readPrefix(path: "locked.bin", maxLength: 16)

        await session.waitForBackgroundClosesForTesting()
        let requests = try unframed(server.wire.outbound)
        XCTAssertEqual(Array(requests[1][80..<96]), server.lastFileId)
        XCTAssertEqual(Array(requests[2][72..<88]), server.lastFileId)
    }

    func testTheDataIsReturnedWhenTheCloseFails() async throws {
        let warnings = WarningRecorder()
        let server = OneFileServer(content: hello) { $0.command == SMB2Commands.close ? SMB2Status.accessDenied : nil }
        let (session, client) = await makeClient(on: server, warnings: warnings)

        let data = try await client.readPrefix(path: "head.bin", maxLength: 16)

        XCTAssertEqual(data, hello)
        await session.waitForBackgroundClosesForTesting()
        XCTAssertEqual(warnings.warnings.map(\.reason), ["cleanup_close_failed"])
    }

    // MARK: Servers that do not take the frame

    func testAServerThatRefusesTheRelatedReadGetsItSeparatelyFromThenOn() async throws {
        for status in [SMB2Status.invalidParameter, SMB2Status.notSupported] {
            let warnings = WarningRecorder()
            let server = OneFileServer(content: hello) { $0.isRelated ? status : nil }
            let (session, client) = await makeClient(on: server, warnings: warnings)

            for _ in 0..<2 {
                let data = try await client.readPrefix(path: "head.bin", maxLength: 16)
                XCTAssertEqual(data, hello)
                await session.waitForBackgroundClosesForTesting()
            }

            XCTAssertEqual(try server.frames, [
                Self.openAndRead, Self.read, Self.close,
                Self.open, Self.read, Self.close
            ])
            XCTAssertEqual(warnings.warnings.map(\.reason), ["compounded_read_refused"])
        }
    }

    func testAServerThatRefusesTheWholeFrameGetsTheTwoSeparatelyFromThenOn() async throws {
        for status in [SMB2Status.invalidParameter, SMB2Status.notSupported] {
            let warnings = WarningRecorder()
            let server = OneFileServer(content: hello) { $0.isRelated || $0.header.nextCommand != 0 ? status : nil }
            let (session, client) = await makeClient(on: server, warnings: warnings)

            for _ in 0..<2 {
                let data = try await client.readPrefix(path: "head.bin", maxLength: 16)
                XCTAssertEqual(data, hello)
                await session.waitForBackgroundClosesForTesting()
            }

            XCTAssertEqual(try server.frames, [
                Self.openAndRead, Self.open, Self.read, Self.close,
                Self.open, Self.read, Self.close
            ])
            XCTAssertEqual(warnings.warnings.map(\.reason), ["compounded_read_refused"])
        }
    }

    func testARequestThatFailsByItselfAsWellIsNoReasonToSendTheTwoSeparately() async throws {
        for (command, name, once) in [
            (SMB2Commands.create, "CREATE", [Self.openAndRead, Self.open]),
            (SMB2Commands.read, "READ", [Self.openAndRead, Self.read, Self.close])
        ] {
            let warnings = WarningRecorder()
            let server = OneFileServer(content: hello) { request in
                request.command == command || request.isRelated ? SMB2Status.invalidParameter : nil
            }
            let (session, client) = await makeClient(on: server, warnings: warnings)

            for _ in 0..<2 {
                do {
                    _ = try await client.readPrefix(path: "bad.bin", maxLength: 16)
                    XCTFail("the server refuses the \(name)")
                } catch let error as SMBError {
                    XCTAssertEqual(error, SMBErrorMapper.map(status: SMB2Status.invalidParameter, operation: name))
                }
                await session.waitForBackgroundClosesForTesting()
            }

            XCTAssertEqual(try server.frames, once + once)
            XCTAssertEqual(warnings.warnings, [])
        }
    }

    func testAServerThatHasTakenTheFrameOnceIsNotTakenForOneThatRefusesIt() async throws {
        let warnings = WarningRecorder()
        let server = OneFileServer(content: hello) { request in
            switch request.name {
            case "odd-create.bin" where request.isRelated || request.header.nextCommand != 0: SMB2Status.invalidParameter
            case "odd-read.bin" where request.isRelated: SMB2Status.invalidParameter
            default: nil
            }
        }
        let (session, client) = await makeClient(on: server, warnings: warnings)

        for path in ["head.bin", "odd-create.bin", "odd-read.bin", "head.bin"] {
            let data = try await client.readPrefix(path: path, maxLength: 16)
            XCTAssertEqual(data, hello)
            await session.waitForBackgroundClosesForTesting()
        }

        XCTAssertEqual(try server.frames, [
            Self.openAndRead, Self.close,
            Self.openAndRead, Self.open, Self.read, Self.close,
            Self.openAndRead, Self.read, Self.close,
            Self.openAndRead, Self.close
        ])
        XCTAssertEqual(warnings.warnings, [])
    }

    /// MS-SMB2 note <266>: Windows fails a request that has another one behind it and would have to wait (for anything but an oplock break)
    /// with INTERNAL_ERROR.
    func testAFileWhoseCreateHasToWaitIsOpenedByItselfAndTheNextOneIsNot() async throws {
        let warnings = WarningRecorder()
        let server = OneFileServer(content: hello) { request in
            request.name == "held.bin" && (request.isRelated || request.header.nextCommand != 0) ? SMB2Status.internalError : nil
        }
        let (session, client) = await makeClient(on: server, warnings: warnings)

        for path in ["held.bin", "head.bin", "held.bin"] {
            let data = try await client.readPrefix(path: path, maxLength: 16)
            XCTAssertEqual(data, hello)
            await session.waitForBackgroundClosesForTesting()
        }

        let held = [Self.openAndRead, Self.open, Self.read, Self.close]
        XCTAssertEqual(try server.frames, held + [Self.openAndRead, Self.close] + held)
        XCTAssertEqual(warnings.warnings, [])
    }

    func testOfReadsAtTheSameTimeTheFirstOneToEndDecides() async throws {
        for refusalComesFirst in [true, false] {
            // Nothing answers the CLOSEs, and one that waits for 5 seconds is a warning too.
            let wire = await makeExchange(clock: SMBActivationTestClock())
            var reads: [Task<[UInt8], Error>] = []
            for index in 0..<2 {
                reads.append(Task { [client = wire.client] in try await client.readPrefix(path: "head.bin", maxLength: 16) })
                try await waitForOutboundFrameCount(index + 1, transport: wire.transport)
            }

            for (index, isRefused) in [refusalComesFirst, !refusalComesFirst].enumerated() {
                let messageId = UInt64(index * 2)
                let sent = try unframed(wire.transport.outbound).count
                try answer(wire, [[
                    createResponse(messageId: messageId, fileId: [UInt8](repeating: UInt8(index), count: 16)),
                    isRefused
                        ? smb2StatusResponse(status: SMB2Status.invalidParameter, command: SMB2Commands.read, messageId: messageId + 1, treeId: treeId)
                        : readResponse(hello, messageId: messageId + 1)
                ]])
                if isRefused {
                    try await waitForOutboundFrameCount(sent + 1, transport: wire.transport)
                    let read = try SMB2Header.decode(try XCTUnwrap(try unframed(wire.transport.outbound).last))
                    XCTAssertEqual(read.command, SMB2Commands.read)
                    try answer(wire, [[readResponse(hello, messageId: read.messageId)]])
                }
                let data = try await awaitWithTimeout("prefix read \(index)") { [read = reads[index]] in try await read.value }
                XCTAssertEqual(data, hello)
                try await waitForOutboundFrameCount(sent + (isRefused ? 2 : 1), transport: wire.transport)
            }

            let sent = try unframed(wire.transport.outbound).count
            let next = Task { [client = wire.client] in try await client.readPrefix(path: "head.bin", maxLength: 16) }
            try await waitForOutboundFrameCount(sent + 1, transport: wire.transport)
            XCTAssertEqual(try commandsByFrame(wire.transport.outbound).last, refusalComesFirst ? Self.open : Self.openAndRead)
            XCTAssertEqual(wire.warnings.warnings.map(\.reason), refusalComesFirst ? ["compounded_read_refused"] : [])
            await wire.session.closeTransportAndWait(cause: "first_answer_decides_test_complete")
            _ = await next.result
        }
    }

    // MARK: Cancellation

    func testAReadCancelledInTheQueueIsNotSentAndGivesBackTheCreditsOfBothRequests() async throws {
        let wire = await makeExchange()
        wire.transport.blockNextSend()
        let echo = Task { [session = wire.session] in try await session.echo() }
        try await awaitWithTimeout("the ECHO holds the sender") { [transport = wire.transport] in
            try await transport.waitForBlockedSendCount(atLeast: 1, timeout: .seconds(10), sleeper: { try await Task.sleep(for: $0) })
        }
        let read = Task { [client = wire.client] in try await client.readPrefix(path: "head.bin", maxLength: 16) }
        await wire.session.waitForQueuedRequestCountForTesting(atLeast: 1)
        let whileQueued = await wire.session.creditBalanceForTesting()
        XCTAssertEqual(whileQueued, 5)

        read.cancel()
        try await assertCancelled(read)
        let afterwards = await wire.session.creditBalanceForTesting()
        XCTAssertEqual(afterwards, 7)

        wire.transport.releaseBlockedSend()
        try await waitForOutboundFrameCount(1, transport: wire.transport)
        try answer(wire, [[smb2EchoResponse(messageId: 0)]])
        try await awaitWithTimeout("ECHO") { try await echo.value }
        XCTAssertEqual(try commandsByFrame(wire.transport.outbound), [Self.echo])
        await wire.session.closeTransportAndWait(cause: "queued_compounded_read_cancel_test_complete")
    }

    func testTheHandleThatComesAfterTheCallerWasCancelledIsClosed() async throws {
        let (create, read) = (try createResponse(), try readResponse(hello))
        for (before, after) in [([], [[create, read]]), ([], [[create], [read]]), ([[create]], [[read]]), ([[read]], [[create]])] {
            let wire = await makeExchange()
            let task = Task { [client = wire.client] in try await client.readPrefix(path: "head.bin", maxLength: 16) }
            try await waitForOutboundFrameCount(1, transport: wire.transport)
            try answer(wire, before)
            await wire.session.waitForReceivedPacketDispatchCountForTesting(atLeast: before.count)

            task.cancel()
            try await assertCancelled(task)
            let unanswered = 2 - before.count
            try await waitForOutboundFrameCount(1 + unanswered, transport: wire.transport)
            let cancels = try unframed(wire.transport.outbound).dropFirst().map(SMB2Header.decode)
            XCTAssertEqual(cancels.map(\.command), Array(repeating: SMB2Commands.cancel, count: unanswered))
            XCTAssertEqual(
                Set(cancels.map(\.messageId)),
                Set([UInt64(0), 1]).subtracting(try before.flatMap { $0 }.map { try SMB2Header.decode($0).messageId })
            )

            try answer(wire, after)
            try await waitForOutboundFrameCount(2 + unanswered, transport: wire.transport)
            let close = try XCTUnwrap(try unframed(wire.transport.outbound).last)
            XCTAssertEqual(try SMB2Header.decode(close).command, SMB2Commands.close)
            XCTAssertEqual(Array(close[72..<88]), fileId)
            try answer(wire, [[closeResponse(messageId: 2)]])

            await wire.session.waitForBackgroundClosesForTesting()
            let balance = await wire.session.creditBalanceForTesting()
            let requests = await wire.session.requestRecordCountForTesting()
            XCTAssertEqual(balance, 8)
            XCTAssertEqual(requests, 0)
            XCTAssertEqual(wire.warnings.warnings, [])
            await wire.session.closeTransportAndWait(cause: "late_handle_test_complete")
        }
    }

    func testACancelledReadWhoseCreateFailsClosesNothing() async throws {
        let wire = await makeExchange()
        let task = Task { [client = wire.client] in try await client.readPrefix(path: "head.bin", maxLength: 16) }
        try await waitForOutboundFrameCount(1, transport: wire.transport)
        task.cancel()
        try await assertCancelled(task)
        try await waitForOutboundFrameCount(3, transport: wire.transport)

        try answer(wire, [[
            smb2StatusResponse(status: SMB2Status.cancelled, command: SMB2Commands.create, messageId: 0, treeId: treeId),
            smb2StatusResponse(status: SMB2Status.cancelled, command: SMB2Commands.read, messageId: 1, treeId: treeId)
        ]])
        await wire.session.waitForReceivedPacketDispatchCountForTesting(atLeast: 1)

        await wire.session.waitForBackgroundClosesForTesting()
        XCTAssertEqual(try commandsByFrame(wire.transport.outbound), [Self.openAndRead, Self.cancel, Self.cancel])
        XCTAssertEqual(wire.warnings.warnings, [])
        await wire.session.closeTransportAndWait(cause: "cancelled_compounded_read_test_complete")
    }

    func testALateHandleThatCannotBeReadIsReported() async throws {
        let wire = await makeExchange()
        let task = Task { [client = wire.client] in try await client.readPrefix(path: "head.bin", maxLength: 16) }
        try await waitForOutboundFrameCount(1, transport: wire.transport)
        task.cancel()
        try await assertCancelled(task)
        try await waitForOutboundFrameCount(3, transport: wire.transport)

        // It ends where the FileId would be.
        try answer(wire, [[Array(createResponse().prefix(SMB2Header.encodedSize + 64)), readResponse(hello)]])
        await wire.session.waitForReceivedPacketDispatchCountForTesting(atLeast: 1)

        await wire.session.waitForBackgroundClosesForTesting()
        XCTAssertEqual(try commandsByFrame(wire.transport.outbound), [Self.openAndRead, Self.cancel, Self.cancel])
        XCTAssertEqual(wire.warnings.warnings.map(\.reason), ["cleanup_close_failed"])
        await wire.session.closeTransportAndWait(cause: "unreadable_late_handle_test_complete")
    }

    func testTheDeadlineOfTheOperationBoundsTheAnswersToBothRequests() async throws {
        let clock = SMBActivationTestClock()
        let wire = await makeExchange(clock: clock)
        let deadline = clock.source.now().advanced(by: .seconds(3))
        let task = Task { [client = wire.client] in
            try await SMBOperationDeadline.$operationContext.withValue(SMBOperationContext(now: clock.source.now, deadline: deadline)) {
                try await client.readPrefix(path: "head.bin", maxLength: 16)
            }
        }
        try await waitForOutboundFrameCount(1, transport: wire.transport)

        task.cancel()
        try await assertCancelled(task)

        try await waitForOutboundFrameCount(3, transport: wire.transport)
        for messageId: UInt64 in [0, 1] {
            let drainDeadline = await wire.session.wireDrainDeadlineForTesting(messageId: messageId)
            XCTAssertEqual(drainDeadline, deadline, "MessageId \(messageId)")
        }
        await wire.session.closeTransportAndWait(cause: "operation_deadline_compounded_read_test_complete")
    }

    // MARK: The end of the session

    func testAConnectionThatEndsOrStaysSilentFailsTheReadWhateverWasAnswered() async throws {
        let (create, read) = (try createResponse(), try readResponse(hello))
        for (answered, isTimeout) in [([], false), ([create], false), ([read], false), ([], true), ([create], true), ([read], true)] {
            let label = "answered=\(answered.count) isTimeout=\(isTimeout)"
            let clock = SMBActivationTestClock()
            let wire = await makeExchange(clock: clock)
            let task = Task { [client = wire.client] in try await client.readPrefix(path: "head.bin", maxLength: 16) }
            try await awaitWithTimeout("both requests are sent") { [session = wire.session] in
                await session.waitForRequestSentCountForTesting(atLeast: 2)
            }
            if !answered.isEmpty { try answer(wire, [answered]) }
            await wire.session.waitForReceivedPacketDispatchCountForTesting(atLeast: answered.count)

            if isTimeout {
                try await awaitWithTimeout("\(label): both answers have a deadline") { await clock.waitForSleepCount(atLeast: 2) }
                clock.advance(by: .seconds(5), resumeDueSleeps: true)
            } else {
                wire.transport.close()
            }

            do {
                _ = try await awaitWithTimeout("prefix read \(label)") { try await task.value }
                XCTFail("\(label): the read has no answer")
            } catch let error as SMBTransportError {
                XCTAssertEqual(error, isTimeout ? .timedOut : .connectionClosed, label)
            }
            let records = await wire.session.wirePendingRecordCountForTesting()
            XCTAssertEqual(records, 0, label)
            await wire.session.closeTransportAndWait(cause: "ended_compounded_read_test_complete")
        }
    }

    // MARK: The CLOSE that nobody waits for

    func testWhatTheCallerSendsNextGoesOutAfterTheClose() async throws {
        let server = OneFileServer(content: hello)
        let (session, client) = await makeClient(on: server)

        for _ in 0..<50 {
            _ = try await client.readPrefix(path: "head.bin", maxLength: 16)
            try await client.echo()
        }

        await session.waitForBackgroundClosesForTesting()
        XCTAssertEqual(try server.frames, Array(repeating: [Self.openAndRead, Self.close, Self.echo], count: 50).flatMap { $0 })
    }

    func testTheReadReturnsWhenItsCloseHasLeftForTheQueueOrCannot() async throws {
        for connectionEnds in [false, true] {
            let wire = await makeExchange(credits: 3)
            let returned = LockedCounter()
            let task = Task { [client = wire.client] in
                defer { returned.increment() }
                return try await client.readPrefix(path: "head.bin", maxLength: 16)
            }
            try await waitForOutboundFrameCount(1, transport: wire.transport)
            let echo = Task { [session = wire.session] in try await session.echo() }
            try await waitForOutboundFrameCount(2, transport: wire.transport)
            try answer(wire, [[createResponse(credits: 0), readResponse(hello, credits: 0)]])
            try await awaitWithTimeout("the CLOSE waits for the credit of the ECHO") { [session = wire.session] in
                await session.waitForCreditWaiterCountForTesting(atLeast: 1)
            }
            // A read that did not wait for the queue would be back by now.
            for _ in 0..<100 { _ = await wire.session.creditBalanceForTesting() }
            XCTAssertEqual(returned.value, 0)

            if connectionEnds {
                wire.transport.close()
            } else {
                try answer(wire, [[smb2EchoResponse(messageId: 2)]])
            }

            let data = try await awaitWithTimeout("prefix read") { try await task.value }
            XCTAssertEqual(data, hello)
            let echoed = await echo.result
            XCTAssertEqual((try? echoed.get()) == nil, connectionEnds)
            if !connectionEnds { try await waitForOutboundFrameCount(3, transport: wire.transport) }
            XCTAssertEqual(try commandsByFrame(wire.transport.outbound), [Self.openAndRead, Self.echo] + (connectionEnds ? [] : [Self.close]))
            await wire.session.closeTransportAndWait(cause: "close_in_the_queue_test_complete")
            await wire.session.waitForBackgroundClosesForTesting()
            XCTAssertEqual(wire.warnings.warnings, [])
        }
    }

    func testCloseOfTheSessionWaitsForTheCloseOfTheHandle() async throws {
        for isCancelled in [false, true] {
            let wire = await makeExchange()
            let task = Task { [client = wire.client] in try await client.readPrefix(path: "head.bin", maxLength: 16) }
            try await waitForOutboundFrameCount(1, transport: wire.transport)
            let responses = [try createResponse(), try readResponse(hello)]
            var sent = [Self.openAndRead]
            if isCancelled {
                task.cancel()
                try await assertCancelled(task)
                sent += [Self.cancel, Self.cancel]
                try await waitForOutboundFrameCount(sent.count, transport: wire.transport)
            } else {
                try answer(wire, [responses])
                _ = try await awaitWithTimeout("prefix read") { try await task.value }
            }

            let closing = Task { [client = wire.client] in await client.close() }
            try await awaitWithTimeout("close() waits") { [session = wire.session] in
                await session.waitForRequestDrainWaiterCountForTesting(atLeast: 1)
            }
            if isCancelled { try answer(wire, [responses]) }
            sent += [Self.close]
            try await waitForOutboundFrameCount(sent.count, transport: wire.transport)
            for _ in 0..<100 { _ = await wire.session.creditBalanceForTesting() }
            XCTAssertEqual(try commandsByFrame(wire.transport.outbound), sent, "the tree must outlive the handle")

            for command in [SMB2Commands.treeDisconnect, SMB2Commands.logoff] {
                let last = try SMB2Header.decode(try XCTUnwrap(try unframed(wire.transport.outbound).last))
                try answer(wire, [[smb2StatusResponse(
                    status: SMB2Status.success, command: last.command, messageId: last.messageId, treeId: last.treeId
                )]])
                sent += [[command]]
                try await waitForOutboundFrameCount(sent.count, transport: wire.transport)
            }
            let logoff = try SMB2Header.decode(try XCTUnwrap(try unframed(wire.transport.outbound).last))
            try answer(wire, [[smb2StatusResponse(
                status: SMB2Status.success, command: SMB2Commands.logoff, messageId: logoff.messageId, treeId: 0
            )]])
            try await awaitWithTimeout("close()") { await closing.value }
            XCTAssertEqual(try commandsByFrame(wire.transport.outbound), sent)
            XCTAssertEqual(wire.warnings.warnings, [])
        }
    }

    // MARK: Fixtures

    private struct Exchange {
        let transport: ControlledReceiveTransport
        let session: SMBSession
        let client: SMBClientSession
        let warnings: WarningRecorder
    }

    private func makeExchange(credits: UInt32 = 8, clock: SMBActivationTestClock? = nil) async -> Exchange {
        let transport = ControlledReceiveTransport()
        let warnings = WarningRecorder()
        let (session, client) = await makeClient(on: transport, credits: credits, clock: clock, warnings: warnings)
        return Exchange(transport: transport, session: session, client: client, warnings: warnings)
    }

    private func makeClient(
        on transport: SMBTransport,
        credits: UInt32 = 8,
        clock: SMBActivationTestClock? = nil,
        warnings: WarningRecorder = WarningRecorder()
    ) async -> (SMBSession, SMBClientSession) {
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey,
            initialCredits: credits,
            requestTimeout: clock == nil ? nil : .seconds(5),
            sessionTime: clock?.source ?? .production(),
            warningHandler: warnings.record
        )
        return (session, SMBClientSession(session: session, treeId: treeId))
    }

    private func makeEncryptedClient(
        on transport: SMBTransport,
        algorithm: SMBSessionEncryptionAlgorithm
    ) async -> (SMBSession, SMBClientSession) {
        let session = SMBSession(host: "server", port: 445, credential: .anonymous, transport: transport, initialCredits: 8)
        await session.installEncryptionStateForTesting(
            encryptionKey: encryptionKey, decryptionKey: encryptionKey, sessionId: sessionId, algorithm: algorithm
        )
        return (session, SMBClientSession(session: session, treeId: treeId))
    }

    private func sealed(_ responses: [UInt8], algorithm: SMBSessionEncryptionAlgorithm) throws -> [UInt8] {
        try sealTestTransform(
            responses, key: encryptionKey, algorithm: algorithm,
            nonce: [UInt8](repeating: 0x41, count: algorithm.mode == .ccm ? 11 : 12), sessionId: sessionId
        )
    }

    private func answer(_ wire: Exchange, _ frames: [[[UInt8]]]) throws {
        // The session would take an empty chunk for the end of the connection.
        guard !frames.isEmpty else { return }
        wire.transport.enqueueInbound(try framed(frames.map(SMBTestWire.compounded)))
    }

    private func createResponse(
        messageId: UInt64 = 0,
        fileId: [UInt8]? = nil,
        credits: UInt16 = 1,
        sessionId: UInt64 = 0
    ) throws -> [UInt8] {
        try makeSMB2CreateResponse(
            fileId: fileId ?? self.fileId, messageId: messageId, treeId: treeId, sessionId: sessionId,
            credits: credits, size: UInt64(hello.count)
        )
    }

    private func readResponse(_ data: [UInt8], messageId: UInt64 = 1, credits: UInt16 = 1, sessionId: UInt64 = 0) throws -> [UInt8] {
        try smb2ReadResponse(data, messageId: messageId, treeId: treeId, credits: credits, sessionId: sessionId)
    }

    private func closeResponse(messageId: UInt64) throws -> [UInt8] {
        try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: messageId, treeId: treeId)
    }

    private func asynchronous(_ response: [UInt8], asyncId: UInt64) throws -> [UInt8] {
        let header = try SMB2Header.decode(response)
        return try SMB2Header.asyncHeader(
            status: header.status,
            command: header.command,
            credits: header.credits,
            messageId: header.messageId,
            asyncId: asyncId,
            sessionId: header.sessionId
        ).encode() + response.dropFirst(SMB2Header.encodedSize)
    }

    private func assertCancelled(_ task: Task<[UInt8], Error>, file: StaticString = #filePath, line: UInt = #line) async throws {
        do {
            _ = try await awaitWithTimeout("the cancelled read") { try await task.value }
            XCTFail("the read was cancelled", file: file, line: line)
        } catch is CancellationError {
        }
    }
}

/// The commands of each frame that was sent.
private func commandsByFrame(_ sent: [UInt8]) throws -> [[UInt16]] {
    try SMBTestWire.unframed(sent).map { try SMBTestWire.uncompounded($0).map { try SMB2Header.decode($0).command } }
}

private final class ChunkRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [[UInt8]] = []

    var values: [[UInt8]] { lock.withLock { storage } }

    func append(_ chunk: [UInt8]) { lock.withLock { storage.append(chunk) } }
}

/// Answers every frame at once, in one frame, as a server that has one file. Each response grants the credits its request took.
private final class OneFileServer: SMBTransport, SMBeeTestHelpers, @unchecked Sendable {
    struct Request {
        let header: SMB2Header
        /// The path of the CREATE that opened the file, also for the other requests.
        let name: String

        var command: UInt16 { header.command }
        var isRelated: Bool { header.flags & SMB2Flags.relatedOperations != 0 }
    }

    let wire = ControlledReceiveTransport()
    private let content: [UInt8]
    private let excess: Int
    private let failure: @Sendable (Request) -> UInt32?
    private let lock = NSLock()
    private var name = ""
    private var openCount: UInt8 = 0

    /// - Parameter excess: How many bytes a related READ answers with beyond the length it asked for.
    /// - Parameter failure: The status of a request that is to fail.
    init(content: [UInt8], excess: Int = 0, failure: @escaping @Sendable (Request) -> UInt32? = { _ in nil }) {
        self.content = content
        self.excess = excess
        self.failure = failure
    }

    var frames: [[UInt16]] { get throws { try commandsByFrame(wire.outbound) } }

    var lastFileId: [UInt8] { [UInt8](repeating: lock.withLock { openCount }, count: 16) }

    func connect(host: String, port: UInt16) async throws { try await wire.connect(host: host, port: port) }

    func send(_ bytes: [UInt8]) async throws {
        try await wire.send(bytes)
        for frame in try SMBTestWire.unframed(bytes) {
            let responses = try SMBTestWire.uncompounded(frame).map(response)
            wire.enqueueInbound(try SMBTestWire.framed([SMBTestWire.compounded(responses)]))
        }
    }

    func receive(maxLength: Int) async throws -> [UInt8] { try await wire.receive(maxLength: maxLength) }

    func close() { wire.close() }

    private func response(to packet: [UInt8]) throws -> [UInt8] {
        let header = try SMB2Header.decode(packet)
        if header.command == SMB2Commands.create {
            let created = try createRequestName(packet)
            lock.withLock { name = created }
        }
        let credits = max(1, header.creditCharge)
        func status(_ status: UInt32) throws -> [UInt8] {
            try SMB2Header(
                status: status, command: header.command, credits: credits, messageId: header.messageId,
                treeId: header.treeId, sessionId: header.sessionId
            ).encode() + (status == SMB2Status.success ? [] : [9, 0, 0, 0, 0, 0, 0, 0])
        }
        if let failure = failure(Request(header: header, name: lock.withLock { name })) { return try status(failure) }
        switch header.command {
        case SMB2Commands.create:
            lock.withLock { openCount += 1 }
            return try makeSMB2CreateResponse(
                fileId: lastFileId, messageId: header.messageId, treeId: header.treeId, sessionId: header.sessionId,
                credits: credits, size: UInt64(content.count)
            )
        case SMB2Commands.read:
            let isRelated = header.flags & SMB2Flags.relatedOperations != 0
            let (length, offset) = (Int(readUInt32LE(packet, at: 68)), Int(readUInt64LE(packet, at: 72)))
            let isTooLong = isRelated && excess > 0
            guard isTooLong || offset < content.count else { return try status(SMB2Status.endOfFile) }
            let data = isTooLong ? [UInt8](repeating: 0x61, count: length + excess) : Array(content[offset...].prefix(length))
            return try smb2ReadResponse(data, messageId: header.messageId, treeId: header.treeId, credits: credits, sessionId: header.sessionId)
        case SMB2Commands.echo:
            return try status(SMB2Status.success) + [4, 0, 0, 0]
        default:
            return try status(SMB2Status.success)
        }
    }
}
