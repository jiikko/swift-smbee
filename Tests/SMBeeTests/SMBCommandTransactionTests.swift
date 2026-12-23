import XCTest
@testable import SMBee

/// `SMBSession.commandTransaction`, which the commands of the session go through (issue 0326). Two of the things it passes on
/// are covered elsewhere: the timeout policy by the LOCK tests of `SMBRequestTimeoutTests`, and the cleanup FileId of CLOSE by
/// `SMBWireDiagnosticsTests`.
final class SMBCommandTransactionTests: SMBeeTestCase, SMBeeTestHelpers {
    private let treeId: UInt32 = 0x3344
    private let fileId = Array(UInt8(0x20)..<UInt8(0x30))

    func testADirectoryPageTakesAsManyMessageIdsAsItsCreditCharge() async throws {
        let transport = InMemoryTransport(inbound: try framed([
            smb2QueryDirectoryResponse(
                entries: [SMBTestWire.makeDirectoryEntry(name: "a", isDirectory: false, nextOffset: 0)],
                messageId: 10,
                treeId: treeId
            ),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 14, treeId: treeId)
        ]))
        let session = await makeConnectedSession(transport, initialCredits: 4, firstMessageId: 10)

        try await session.queryDirectory(treeId: treeId, fileId: fileId, onUndecodableNames: SMBUndecodableNames.leaveOut) { _ in }

        let sent = try sentHeaders(transport)
        XCTAssertEqual(sent.map(\.messageId), [10, 14])
        XCTAssertEqual(sent.map(\.creditCharge), [4, 1])
    }

    func testACommandThatCannotBeEncodedTakesNoMessageId() async throws {
        let transport = InMemoryTransport(inbound: try framed([smb2EchoResponse(messageId: 10)]))
        let session = await makeConnectedSession(transport, firstMessageId: 10)

        do {
            try await session.flush(treeId: treeId, fileId: [0x20])
            XCTFail("a FileId of 1 byte was encoded")
        } catch SMBCodecError.invalidValue {
        }
        try await session.echo()

        XCTAssertEqual(try sentHeaders(transport).map(\.messageId), [10])
    }

    func testACommandCarriesTheSessionIdOfTheLogon() async throws {
        let transport = InMemoryTransport(inbound: try framed([smb2EchoResponse(messageId: 10)]))
        let session = await makeConnectedSession(transport, sessionId: 0x1122_3344_5566_7788, firstMessageId: 10)

        try await session.echo()

        XCTAssertEqual(try sentHeaders(transport).map(\.sessionId), [0x1122_3344_5566_7788])
    }

    func testTheErrorOfARefusedTreeNamesTheCommand() async throws {
        let transport = InMemoryTransport()
        let session = SMBClient.makeSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: transport,
            securityPolicy: SMBSecurityPolicy(),
            requestTimeout: .seconds(30),
            sessionTime: .production(),
            requestTimeoutSleeper: nil,
            debugLogger: .environment,
            warningHandler: nil
        )

        for command in commandsOnATree {
            do {
                try await command.run(session, treeId, fileId)
                XCTFail("\(command.name) succeeded on a tree that was never connected")
            } catch SMBError.treeUnavailable(treeId: treeId, let operation) {
                XCTAssertEqual(operation, command.name)
            }
        }
        XCTAssertTrue(transport.outbound.isEmpty)
    }

    func testTheErrorAndTheLogLineOfARefusedRequestNameTheCommand() async throws {
        let perfLog = capturePerfLog()
        let commands = commandsOnATree + [
            Command(name: "TREE_CONNECT", code: SMB2Commands.treeConnect) { session, _, _ in _ = try await session.connectTree(share: "share") },
            Command(name: "LOGOFF", code: SMB2Commands.logoff) { session, _, _ in try await session.logoff() },
            Command(name: "ECHO", code: SMB2Commands.echo) { session, _, _ in try await session.echo() }
        ]

        for command in commands {
            let refusal = try SMB2Header(
                status: SMB2Status.accessDenied, command: command.code, credits: 1, messageId: 10, treeId: treeId, sessionId: 1
            ).encode()
            let session = await makeConnectedSession(
                InMemoryTransport(inbound: try framed([refusal])),
                sessionId: 1,
                initialCredits: 4,
                firstMessageId: 10
            )
            do {
                try await command.run(session, treeId, fileId)
                XCTFail("\(command.name) succeeded although the server refused it")
            } catch SMBError.accessDenied(status: SMB2Status.accessDenied, let operation) {
                XCTAssertEqual(operation, command.nameWhenRefused ?? command.name)
            }
        }

        let labels = perfLog.messages.filter { $0.hasPrefix("[wire] commit ") }.map { line in
            line.range(of: " label=").map { String(line[$0.upperBound...]) }
        }
        XCTAssertEqual(labels, commands.map { "\($0.name) response" })
    }

    func testTheNameOfACommandLabelsItsLogLines() async throws {
        let debugLog = SMBTraceLogCapture()
        let perfLog = capturePerfLog()
        let session = await makeConnectedSession(
            InMemoryTransport(inbound: try framed([smb2EchoResponse(messageId: 10)])),
            firstMessageId: 10,
            debugLogger: SMBSessionDebugLogger(
                configuration: SMBSessionDebugConfiguration(enabled: true, traceWire: false, traceWireFull: false),
                sink: { debugLog.append($0) }
            )
        )

        _ = try await session.commandTransaction("SOME COMMAND") { messageId, sessionId in
            try SMB2Echo.encodeRequest(messageId: messageId, sessionId: sessionId)
        }

        XCTAssertEqual(debugLog.messages.filter { $0.hasPrefix("SOME COMMAND request (68 bytes): ") }.count, 1)
        XCTAssertEqual(
            perfLog.messages.filter { $0.hasPrefix("[wire] commit ") && $0.hasSuffix(" label=SOME COMMAND response") }.count,
            1
        )
    }

    func testTheCloseLinesOfThePerfLogNameTheSession() async throws {
        let perfLog = capturePerfLog()
        let logonId: UInt64 = 1
        // The answer to a cleanup CLOSE is refused if it names another session.
        func closeResponse(messageId: UInt64, status: UInt32) throws -> [UInt8] {
            try SMB2Header(
                status: status, command: SMB2Commands.close, credits: 1, messageId: messageId, treeId: treeId, sessionId: logonId
            ).encode()
        }
        let session = await makeConnectedSession(
            InMemoryTransport(inbound: try framed([
                closeResponse(messageId: 10, status: SMB2Status.success),
                closeResponse(messageId: 11, status: SMB2Status.accessDenied)
            ])),
            sessionId: logonId,
            firstMessageId: 10
        )

        try await session.close(treeId: treeId, fileId: fileId)
        await session.bestEffortClose(treeId: treeId, fileId: [UInt8](repeating: 0x31, count: 16))

        let commitLine = try XCTUnwrap(perfLog.messages.first { $0.hasPrefix("[wire] commit session=") })
        let sessionField = try XCTUnwrap(commitLine.split(separator: " ").first { $0.hasPrefix("session=") })
        XCTAssertEqual(
            perfLog.messages.filter { $0.hasPrefix("[wire] close_status ") },
            [
                "[wire] close_status \(sessionField) file=20212223 status=0x00000000",
                "[wire] close_status \(sessionField) file=31313131 status=0xc0000022"
            ]
        )
        let failures = perfLog.messages.filter { $0.hasPrefix("[wire] cleanup_close_failed \(sessionField) file=31313131 elapsed_ms=") }
        XCTAssertEqual(failures.count, 1)
        XCTAssertNotNil(failures.first?.range(of: #" elapsed_ms=[0-9.]+ error=\S.* timeout=false$"#, options: .regularExpression))
    }

    private struct Command {
        let name: String
        let code: UInt16
        /// Where the error of a request that the server refused gives it another name.
        var nameWhenRefused: String?
        let run: (_ session: SMBSession, _ treeId: UInt32, _ fileId: [UInt8]) async throws -> Void
    }

    private var commandsOnATree: [Command] {
        let link = SMBFileStat(size: 0, modifiedTime: nil, isDirectory: false, attributes: SMBFileAttributes.reparsePoint)
        return [
            Command(name: "CREATE", code: SMB2Commands.create) { session, tree, _ in
                _ = try await session.createOpenedFile(treeId: tree, request: .read(path: "a", directory: false))
            },
            Command(name: "QUERY_DIRECTORY", code: SMB2Commands.queryDirectory) { session, tree, file in
                try await session.queryDirectory(treeId: tree, fileId: file, onUndecodableNames: SMBUndecodableNames.leaveOut) { _ in }
            },
            Command(name: "QUERY_INFO", code: SMB2Commands.queryInfo) { session, tree, file in
                _ = try await session.queryInfo(treeId: tree, fileId: file)
            },
            Command(name: "QUERY_INFO attribute tag", code: SMB2Commands.queryInfo, nameWhenRefused: "QUERY_INFO") { session, tree, file in
                _ = try await session.completedStat(treeId: tree, fileId: file, created: link)
            },
            Command(name: "QUERY_INFO internal", code: SMB2Commands.queryInfo, nameWhenRefused: "QUERY_INFO") { session, tree, file in
                _ = try await session.queryInternalIndexNumber(treeId: tree, fileId: file)
            },
            Command(name: "QUERY_INFO security", code: SMB2Commands.queryInfo, nameWhenRefused: "QUERY_INFO") { session, tree, file in
                _ = try await session.querySecurityInfo(treeId: tree, fileId: file)
            },
            Command(name: "QUERY_INFO", code: SMB2Commands.queryInfo) { session, tree, file in
                _ = try await session.volumeInfo(treeId: tree, fileId: file)
            },
            Command(name: "IOCTL", code: SMB2Commands.ioctl) { session, tree, file in
                _ = try await session.ioctl(
                    treeId: tree, fileId: file, ctlCode: 0, input: [], maxOutputResponse: 0, allowedStatuses: []
                )
            },
            Command(name: "IOCTL FSCTL_PIPE_TRANSCEIVE", code: SMB2Commands.ioctl, nameWhenRefused: "IOCTL") { session, tree, file in
                _ = try await session.pipeTransceive(treeId: tree, fileId: file, input: [UInt8](repeating: 0, count: 16))
            },
            Command(name: "LOCK", code: SMB2Commands.lock) { session, tree, file in
                try await session.lock(treeId: tree, fileId: file, elements: [.unlock(offset: 0, length: 1)])
            },
            Command(name: "FLUSH", code: SMB2Commands.flush) { session, tree, file in try await session.flush(treeId: tree, fileId: file) },
            Command(name: "SET_INFO rename", code: SMB2Commands.setInfo) { session, tree, file in
                try await session.rename(treeId: tree, fileId: file, newPath: "b", replaceIfExists: false)
            },
            Command(name: "SET_INFO disposition", code: SMB2Commands.setInfo) { session, tree, file in
                try await session.setDeletePending(treeId: tree, fileId: file)
            },
            Command(name: "SET_INFO basic", code: SMB2Commands.setInfo) { session, tree, file in
                try await session.setBasicInfo(treeId: tree, fileId: file, update: SMBFileMetadataUpdate(attributes: 0x20))
            },
            Command(name: "SET_INFO security", code: SMB2Commands.setInfo) { session, tree, file in
                try await session.setSecurityInfo(
                    treeId: tree, fileId: file, ownerSID: "S-1-1-0", groupSID: nil, dacl: nil, force: false
                )
            },
            Command(name: "CLOSE", code: SMB2Commands.close) { session, tree, file in try await session.close(treeId: tree, fileId: file) },
            Command(name: "TREE_DISCONNECT", code: SMB2Commands.treeDisconnect) { session, tree, _ in
                try await session.treeDisconnect(treeId: tree)
            }
        ]
    }

    /// A session as `connect()` leaves it. From then on a request takes its message id from the sender loop, by the CreditCharge
    /// in the packet.
    private func makeConnectedSession(
        _ transport: InMemoryTransport,
        sessionId: UInt64 = 1,
        initialCredits: UInt32 = 1,
        firstMessageId: UInt64,
        debugLogger: SMBSessionDebugLogger = .environment
    ) async -> SMBSession {
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: initialCredits,
            debugLogger: debugLogger
        )
        await session.installSenderLoopStateForTesting(sessionId: sessionId, firstMessageId: firstMessageId)
        return session
    }

    private func sentHeaders(_ transport: InMemoryTransport) throws -> [SMB2Header] {
        try unframed(transport.outbound).map { try SMB2Header.decode($0) }
    }

    private func capturePerfLog() -> SMBTraceLogCapture {
        let capture = SMBTraceLogCapture()
        SMBPerfLog.testSink = { capture.append($0) }
        SMBPerfLog.enabledOverride = true
        addTeardownBlock {
            SMBPerfLog.enabledOverride = nil
            SMBPerfLog.testSink = nil
        }
        return capture
    }
}
