import XCTest
@testable import SMBee

final class SMBChangeNotifyTests: SMBeeTestCase, SMBeeTestHelpers {
    func testChangeNotifyRequestShape() throws {
        let fileId = (0..<16).map(UInt8.init)
        let request = try SMB2ChangeNotify.encodeRequest(
            messageId: 12,
            sessionId: 0x1122_3344,
            treeId: 0x5566_7788,
            fileId: fileId,
            completionFilter: [.fileName, .dirName, .lastWrite],
            watchTree: true,
            outputBufferLength: 4096
        )

        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.command, SMB2Commands.changeNotify)
        XCTAssertEqual(header.messageId, 12)
        XCTAssertEqual(header.treeId, 0x5566_7788)
        XCTAssertEqual(header.sessionId, 0x1122_3344)
        XCTAssertEqual(request.count, 96)
        XCTAssertEqual(readUInt16LE(request, at: 64), 32)
        XCTAssertEqual(readUInt16LE(request, at: 66), 0x0001)
        XCTAssertEqual(readUInt32LE(request, at: 68), 4096)
        XCTAssertEqual(Array(request[72..<88]), fileId)
        XCTAssertEqual(readUInt32LE(request, at: 88), 0x0000_0013)
        XCTAssertEqual(readUInt32LE(request, at: 92), 0)
    }

    func testChangeNotifyResponseDecodesFileNotifyInformationEntries() throws {
        let response = try smb2ChangeNotifyResponse(
            entries: [
                makeFileNotifyEntry(action: 1, name: "new.txt", nextOffset: 32),
                makeFileNotifyEntry(action: 2, name: "old.txt", nextOffset: 0)
            ],
            messageId: 12,
            treeId: 0x3344
        )

        let changes = try SMB2ChangeNotify.decodeResponse(response).changes

        XCTAssertEqual(changes, [
            SMBFileChange(action: .added, name: "new.txt"),
            SMBFileChange(action: .removed, name: "old.txt")
        ])
    }

    func testChangeNotifyResponseRejectsTruncatedFileNotifyInformation() throws {
        var response = try smb2ChangeNotifyResponse(
            entries: [makeFileNotifyEntry(action: 3, name: "bad.txt", nextOffset: 0)],
            messageId: 12,
            treeId: 0x3344
        )
        writeUInt32LE(10_000, to: &response, at: 80)

        XCTAssertThrowsError(try SMB2ChangeNotify.decodeResponse(response)) { error in
            XCTAssertEqual(error as? SMBCodecError, .truncated)
        }
    }

    func testChangeNotifyOverflowStatusMapsToOverflowEvent() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2StatusResponse(status: SMB2Status.notifyEnumDir, command: SMB2Commands.changeNotify, messageId: 0, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        let collector = ChangeNotifyCollector()
        let changeCallbackExecution = SMBCallbackExecutionRecorder()
        let task = Task {
            try await session.changeNotify(treeId: 0x3344, fileId: fileId, filter: .default, watchTree: false) { event in
                changeCallbackExecution.record(on: session.sessionExecutor)
                collector.append(event)
                throw CancellationError()
            }
        }
        do {
            try await awaitWithTimeout("CHANGE_NOTIFY overflow") {
                try await task.value
            }
        } catch is CancellationError {
        }

        XCTAssertEqual(collector.events, [.overflow])
        let changeCallbackContext = try XCTUnwrap(changeCallbackExecution.observation)
        XCTAssertTrue(changeCallbackContext.isOnExecutorQueue)
        XCTAssertTrue(changeCallbackContext.taskExecutorMatches)
    }

    /// A change whose name holds an unpaired surrogate cannot be named, so the whole page is reported as an overflow
    /// (a rescan) with a warning, instead of a change list that looks complete (issue 195 記録 9).
    func testAChangeWithAnUndecodableNameIsReportedAsAnOverflowWithAWarning() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2ChangeNotifyResponse(
                entries: [
                    makeFileNotifyEntry(action: 1, name: "new.txt", nextOffset: 28),
                    makeFileNotifyEntry(action: 1, name: "", nextOffset: 0, rawName: [0x00, 0xDC, 0x61, 0x00])
                ],
                messageId: 0,
                treeId: 0x3344
            )
        ])
        let warnings = WarningRecorder()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(InMemoryTransport(inbound: inbound)),
            signingKey: testSessionSigningKey,
            warningHandler: warnings.record
        )

        let collector = ChangeNotifyCollector()
        let task = Task {
            try await session.changeNotify(treeId: 0x3344, fileId: fileId, filter: .default, watchTree: false) { event in
                collector.append(event)
                throw CancellationError()
            }
        }
        do {
            try await awaitWithTimeout("CHANGE_NOTIFY with an undecodable name") { try await task.value }
        } catch is CancellationError {
        }

        XCTAssertEqual(collector.events, [.overflow])
        XCTAssertEqual(warnings.warnings.map(\.reason), ["entry_name_undecodable"])
        XCTAssertTrue(warnings.warnings.first?.message.contains("CHANGE_NOTIFY: entries left out because their names cannot be decoded as UTF-16: 1") == true)
    }

    func testChangeNotifyCancellationSendsSMB2Cancel() async throws {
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
            try await session.changeNotify(treeId: 0x3344, fileId: fileId, filter: .default, watchTree: false) { _ in
                XCTFail("cancelled CHANGE_NOTIFY should not deliver an event")
            }
        }

        try await waitForOutboundFrameCount(1, transport: transport)
        task.cancel()
        try await waitForOutboundFrameCount(2, transport: transport)

        let requests = try unframed(transport.outbound)
        let changeHeader = try SMB2Header.decode(requests[0])
        let cancelHeader = try SMB2Header.decode(requests[1])
        XCTAssertEqual(changeHeader.command, SMB2Commands.changeNotify)
        XCTAssertEqual(cancelHeader.command, SMB2Commands.cancel)
        XCTAssertEqual(cancelHeader.messageId, changeHeader.messageId)
        // Pre-interim cancellation uses the sync CANCEL form with TreeId 0 (MS-SMB2 §2.2.1.2).
        XCTAssertEqual(cancelHeader.treeId, 0)
        XCTAssertNil(cancelHeader.asyncId)

        transport.enqueueInbound(try framed([
            try smb2StatusResponse(
                status: SMB2Status.cancelled,
                command: SMB2Commands.changeNotify,
                messageId: changeHeader.messageId,
                treeId: changeHeader.treeId
            )
        ]))

        do {
            try await awaitWithTimeout("cancel CHANGE_NOTIFY") {
                try await task.value
            }
            XCTFail("cancelled CHANGE_NOTIFY unexpectedly completed")
        } catch is CancellationError {
        }
    }

    func testChangeNotifyEventConvenienceProperties() {
        let changes = [
            SMBFileChange(action: .added, name: "new.txt")
        ]
        let changeEvent = SMBChangeNotifyEvent.changes(changes)
        let overflowEvent = SMBChangeNotifyEvent.overflow

        XCTAssertEqual(changeEvent.changes, changes)
        XCTAssertFalse(changeEvent.requiresRescan)
        XCTAssertNil(overflowEvent.changes)
        XCTAssertTrue(overflowEvent.requiresRescan)
    }
}
