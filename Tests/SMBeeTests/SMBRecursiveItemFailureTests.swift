import Foundation
import XCTest
@testable import SMBee

/// Under `continueOnError`, what one item of a recursive operation records and what ends the whole operation (issue 190).
final class SMBRecursiveItemFailureTests: SMBeeTestCase, SMBeeTestHelpers {
    func testAnItemFailureThatLeavesTheConnectionUsableIsRecorded() throws {
        let recorded: [Error] = [
            SMBError.accessDenied(status: SMB2Status.accessDenied, operation: "CREATE"),
            SMBError.notFound(status: SMB2Status.objectNameNotFound, operation: "CREATE"),
            SMBError.sharingViolation(status: SMB2Status.sharingViolation, operation: "CREATE"),
            SMBCodecError.invalidValue("reply")
        ]
        for error in recorded {
            let collector = SMBRecursiveFailureCollector()
            XCTAssertNoThrow(try collector.recordItemFailure(error, path: "a", continueOnError: true, connection: .sharedSession), "\(error)")
            XCTAssertEqual(collector.failures.map(\.path), ["a"], "\(error)")
        }
    }

    func testOnASharedSessionCancellationAndAFailureOfTheSessionOrShareEndTheOperation() {
        let ending: [Error] = [
            CancellationError(),
            SMBTransportError.connectionClosed,
            SMBTransportError.timedOut,
            SMBTransportError.invalidAddress,
            SMBError.connectionLost(operation: "READ"),
            SMBError.networkNameDeleted(status: SMB2Status.networkNameDeleted, operation: "READ")
        ]
        for error in ending {
            let collector = SMBRecursiveFailureCollector()
            XCTAssertThrowsError(try collector.recordItemFailure(error, path: "a", continueOnError: true, connection: .sharedSession), "\(error)")
            XCTAssertEqual(collector.failures.count, 0, "\(error)")
        }
    }

    /// Each file of a one-shot recursive transfer connects again, so only a cancellation stops the run; whether a lost
    /// connection should stop it waits for issue 126.
    func testWithAConnectionPerItemOnlyCancellationEndsTheOperation() {
        let recorded: [Error] = [
            SMBTransportError.connectionClosed,
            SMBError.connectionLost(operation: "READ"),
            SMBError.networkNameDeleted(status: SMB2Status.networkNameDeleted, operation: "READ")
        ]
        for error in recorded {
            let collector = SMBRecursiveFailureCollector()
            XCTAssertNoThrow(try collector.recordItemFailure(error, path: "a", continueOnError: true, connection: .perItem), "\(error)")
            XCTAssertEqual(collector.failures.count, 1, "\(error)")
        }
        let collector = SMBRecursiveFailureCollector()
        XCTAssertThrowsError(try collector.recordItemFailure(CancellationError(), path: "a", continueOnError: true, connection: .perItem)) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertEqual(collector.failures.count, 0)
    }

    func testThePerItemTimeoutIsRecordedAndOtherwiseThrownAsTimedOut() {
        let collector = SMBRecursiveFailureCollector()
        XCTAssertNoThrow(try collector.recordItemFailure(SMBRecursiveItemTimedOut(), path: "a", continueOnError: true, connection: .perItem))
        XCTAssertEqual(collector.failures, [SMBRecursiveFailure(path: "a", error: SMBTransportError.timedOut)])

        XCTAssertThrowsError(try collector.recordItemFailure(SMBRecursiveItemTimedOut(), path: "b", continueOnError: false, connection: .perItem)) { error in
            XCTAssertEqual(error as? SMBTransportError, .timedOut)
        }
    }

    func testTheItemDeadlineRunningOutIsAPerItemTimeout() async {
        do {
            let firesAtOnce: @Sendable (Duration) async throws -> Void = { _ in }
            _ = try await SMBOperationDeadline.$sleeperForTesting.withValue(firesAtOnce) {
                try await SMBOperationDeadline.runRecursiveItem(timeout: .seconds(5)) {
                    try await Task.sleep(for: .seconds(60))
                    return 0
                }
            }
            XCTFail("expected the item's deadline to run out")
        } catch {
            XCTAssertTrue(error is SMBRecursiveItemTimedOut, "\(error)")
        }
    }

    func testARequestTimeoutBeforeTheItemDeadlineStaysTimedOut() async {
        do {
            let neverFires: @Sendable (Duration) async throws -> Void = { _ in try await Task.sleep(for: .seconds(60)) }
            _ = try await SMBOperationDeadline.$sleeperForTesting.withValue(neverFires) {
                try await SMBOperationDeadline.runRecursiveItem(timeout: .seconds(30)) { () async throws -> Int in
                    throw SMBTransportError.timedOut
                }
            }
            XCTFail("expected the request timeout")
        } catch {
            XCTAssertEqual(error as? SMBTransportError, .timedOut)
        }
    }

    /// A request bounded by the item's deadline can throw `.timedOut` just before the item's own timer fires.
    func testATimedOutAfterTheItemDeadlinePassedIsAPerItemTimeout() async {
        let clock = SMBTestAdjustableNow()
        let context = SMBOperationContext(now: clock.now, deadline: clock.now().advanced(by: .seconds(3600)))
        let neverFires: @Sendable (Duration) async throws -> Void = { _ in try await Task.sleep(for: .seconds(60)) }
        do {
            _ = try await SMBOperationDeadline.$operationContext.withValue(context) {
                try await SMBOperationDeadline.$sleeperForTesting.withValue(neverFires) {
                    try await SMBOperationDeadline.runRecursiveItem(timeout: .seconds(30)) { () async throws -> Int in
                        clock.advance(by: .seconds(31))
                        throw SMBTransportError.timedOut
                    }
                }
            }
            XCTFail("expected the item's deadline to have run out")
        } catch {
            XCTAssertTrue(error is SMBRecursiveItemTimedOut, "\(error)")
        }
    }

    /// The connection for the last file is lost. The next file would connect again, so the loss is recorded (issue 126
    /// decides whether a per-file run stops instead).
    func testDownloadDirectoryRecordsAFileThatLostItsConnection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let listTransport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: hexBytes("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"), messageId: 4, treeId: 0x3344),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "ok.txt", isDirectory: false, fileSize: 2, nextOffset: 0)
            ], messageId: 5, treeId: 0x3344),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "lost.txt", isDirectory: false, fileSize: 3, nextOffset: 0)
            ], messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 9, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 10, treeId: 0)
        ]))
        let okTransport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: hexBytes("00112233445566778899aabbccddeeff"), messageId: 4, treeId: 0x3344, size: 2),
            smb2ReadResponse(Array("ok".utf8), messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]))
        let factory = TransportFactorySequence([listTransport, okTransport]) {
            SMBValidateNegotiateScriptTransport(inbound: [])
        }

        let destination = root.appendingPathComponent("downloaded")
        do {
            try await SMBClient.downloadDirectory(
                host: "server",
                share: "share",
                path: "remote",
                localDirectory: destination,
                continueOnError: true,
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: factory.make
            )
            XCTFail("expected recursiveOperationIncomplete")
        } catch SMBError.recursiveOperationIncomplete(let failures) {
            XCTAssertEqual(failures.map(\.path), ["remote\\lost.txt"])
        } catch {
            XCTFail("expected recursiveOperationIncomplete, got \(error)")
        }
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("ok.txt"), encoding: .utf8), "ok")
    }

    /// Cancelling while the last file is opened ends the download with `CancellationError`: the cancellation is not
    /// recorded as that file's failure, so the run does not end as `recursiveOperationIncomplete`. The CREATE is the
    /// request left waiting: a cancelled READ waits for its answer up to the cleanup timeout instead of sending CANCEL.
    func testCancellingTheLastFileOfADownloadDirectoryEndsItWithCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let listTransport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: hexBytes("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"), messageId: 4, treeId: 0x3344),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "last.txt", isDirectory: false, fileSize: 3, nextOffset: 0)
            ], messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]))
        let lastTransport = SMBValidateNegotiateScriptTransport(
            inbound: try framed(authenticatedTreeResponses() + [
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 5, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 6, treeId: 0)
            ]),
            // MessageId 5 on the wire: the scripted MessageIds leave out VALIDATE_NEGOTIATE.
            unansweredRequests: [SMBWireRequestIdentity(messageId: 5, command: SMB2Commands.create)],
            answersCancelOfUnansweredRequests: true
        )
        defer { lastTransport.close() }
        let factory = TransportFactorySequence([listTransport, lastTransport]) {
            SMBValidateNegotiateScriptTransport(inbound: [])
        }

        let destination = root.appendingPathComponent("downloaded")
        let download = Task {
            try await SMBClient.downloadDirectory(
                host: "server",
                share: "share",
                path: "remote",
                localDirectory: destination,
                continueOnError: true,
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: factory.make
            )
        }
        try await smbIssue102AwaitWithTimeout("the last file's CREATE is on the wire") {
            while try !SMBTestWire.unframed(lastTransport.outbound).contains(where: { try SMB2Header.decode($0).command == SMB2Commands.create }) {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        download.cancel()
        do {
            try await smbIssue102AwaitWithTimeout("the download ends") { try await download.value }
            XCTFail("expected CancellationError")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        XCTAssertTrue(try outboundFrames(lastTransport, containCommand: SMB2Commands.cancel), "the CREATE was cancelled on the wire")
    }

    /// A file whose CREATE gets no answer runs out of `perFileTimeout`. On one session that is recorded and the copy goes on
    /// to the next file, where a request time limit would end the copy.
    func testCopyDirectoryRecordsAFileThatRanOutOfThePerFileTimeoutAndGoesOn() async throws {
        let transport = SMBValidateNegotiateScriptTransport(
            inbound: try framed(authenticatedTreeResponses() + [
                smb2CreateResponse(fileId: hexBytes("00000000000000000000000000000011"), messageId: 4, treeId: 0x3344),
                smb2CreateResponse(fileId: hexBytes("00000000000000000000000000000012"), messageId: 5, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
                smb2QueryDirectoryResponse(entries: [
                    SMBTestWire.makeDirectoryEntry(name: "slow.txt", isDirectory: false, fileSize: 1, nextOffset: 128),
                    SMBTestWire.makeDirectoryEntry(name: "denied.txt", isDirectory: false, fileSize: 1, nextOffset: 0)
                ], messageId: 7, treeId: 0x3344),
                // The scripted MessageIds leave out VALIDATE_NEGOTIATE: 9 here is MessageId 10 on the wire.
                smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.create, messageId: 9, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 10, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 11, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 12, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 13, treeId: 0)
            ]),
            unansweredRequests: [SMBWireRequestIdentity(messageId: 9, command: SMB2Commands.create)],
            answersCancelOfUnansweredRequests: true
        )
        defer { transport.close() }
        let timers = SMBPerFileTimerScript(transport: transport)
        do {
            try await SMBOperationDeadline.$sleeperForTesting.withValue(timers.sleep) {
                try await smbIssue102AwaitWithTimeout("the copy ends") {
                    try await SMBClient.copyDirectory(
                        host: "server", share: "share", fromPath: "src", toPath: "dst",
                        continueOnError: true, perFileTimeout: .seconds(30),
                        credential: SMBCredential(username: "user", password: "pass"),
                        makeTransport: { transport }
                    )
                }
            }
            XCTFail("expected recursiveOperationIncomplete")
        } catch SMBError.recursiveOperationIncomplete(let failures) {
            XCTAssertEqual(failures.map(\.path), ["src\\slow.txt", "src\\denied.txt"])
            XCTAssertEqual(failures.first?.message, String(describing: SMBTransportError.timedOut))
        } catch {
            XCTFail("expected recursiveOperationIncomplete, got \(error)")
        }
        XCTAssertEqual(timers.callCount, 2, "the second file ran under its own per-file timer")
    }

    /// On one session a share the server dropped fails every remaining item, so the copy stops at the first one instead
    /// of recording it and asking for the next file.
    func testSessionCopyDirectoryStopsWhenTheShareIsDropped() async throws {
        let inbound = try framed([
            try smb2CreateResponse(fileId: hexBytes("00000000000000000000000000000011"), messageId: 0, treeId: 0x3344),
            try smb2CreateResponse(fileId: hexBytes("00000000000000000000000000000012"), messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344),
            try smb2QueryDirectoryResponse(
                entries: [
                    SMBTestWire.makeDirectoryEntry(name: "a.txt", isDirectory: false, fileSize: 0, nextOffset: 128),
                    SMBTestWire.makeDirectoryEntry(name: "b.txt", isDirectory: false, fileSize: 0, nextOffset: 0)
                ],
                messageId: 3,
                treeId: 0x3344
            ),
            try smb2StatusResponse(status: SMB2Status.networkNameDeleted, command: SMB2Commands.create, messageId: 4, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 5, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        do {
            try await session.copyDirectory(treeId: 0x3344, fromPath: "src", toPath: "dst", overwrite: false, continueOnError: true)
            XCTFail("expected networkNameDeleted")
        } catch SMBError.networkNameDeleted {
        } catch {
            XCTFail("expected networkNameDeleted, got \(error)")
        }
        let creates = try unframed(transport.outbound).filter { try SMB2Header.decode($0).command == SMB2Commands.create }
        XCTAssertEqual(creates.count, 3, "no CREATE for b.txt")
    }
}

private final class SMBTestAdjustableNow: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now

    var now: @Sendable () -> ContinuousClock.Instant {
        { [self] in
            lock.lock()
            defer { lock.unlock() }
            return instant
        }
    }

    func advance(by duration: Duration) {
        lock.lock()
        instant = instant.advanced(by: duration)
        lock.unlock()
    }
}

/// The per-file timer of the first file fires once that file's CREATE is on the wire; any later timer never fires.
private final class SMBPerFileTimerScript: @unchecked Sendable {
    private let transport: SMBValidateNegotiateScriptTransport
    private let lock = NSLock()
    private var calls = 0

    var callCount: Int {
        lock.withLock { calls }
    }

    init(transport: SMBValidateNegotiateScriptTransport) {
        self.transport = transport
    }

    @Sendable func sleep(_ duration: Duration) async throws {
        let call = lock.withLock { calls += 1; return calls }
        guard call == 1 else {
            try await Task.sleep(for: .seconds(3600))
            return
        }
        for _ in 0..<1_000 {
            let creates = try SMBTestWire.unframed(transport.outbound).filter { try SMB2Header.decode($0).command == SMB2Commands.create }
            if creates.count >= 3 { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw SMBTransportError.connectionClosed
    }
}
