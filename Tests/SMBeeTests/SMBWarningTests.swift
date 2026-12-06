import Foundation
@testable import SMBee
import XCTest

/// The failures that a session absorbs reach the ``SMBWarningHandler`` it was built with (issue 187): the handler passed
/// to `connect`, or else the one of an enclosing `withWarningHandler`, kept by the session for its lifetime.
final class SMBWarningTests: SMBeeTestCase, SMBeeTestHelpers {
    private static let fileId: [UInt8] = Array(0..<16)
    private static let treeId: UInt32 = 0x3344

    func testConnectHandlerReceivesAFailedCleanupClose() async throws {
        let recorder = WarningRecorder()
        let transport = try renameTransport(closeStatus: SMB2Status.accessDenied)
        let session = try await SMBClient.connect(
            host: "server", share: "share", credential: .anonymous, makeTransport: { transport }, warningHandler: recorder.record
        )
        try await session.rename(fromPath: "a", toPath: "b")
        await session.close()

        let warnings = recorder.warnings
        XCTAssertEqual(warnings.map(\.reason), ["cleanup_close_failed"])
        XCTAssertTrue(warnings.first?.message.hasPrefix("cleanup_close_failed session=") == true, "\(warnings)")
        XCTAssertTrue(warnings.first?.message.contains(" error=") == true, "\(warnings)")
    }

    func testOneShotCallReportsToTheEnclosingHandler() async throws {
        let recorder = WarningRecorder()
        let factory = TransportFactorySequence([try renameTransport(closeStatus: SMB2Status.accessDenied)])
        SMBTransportTestOverride.factory = factory.make
        defer { SMBTransportTestOverride.factory = nil }

        try await SMBee.withWarningHandler(recorder.record) {
            try await SMBee.rename(host: "server", credential: .anonymous, share: "share", fromPath: "a", toPath: "b")
        }

        XCTAssertEqual(factory.makeCount, 1)
        XCTAssertEqual(recorder.warnings.map(\.reason), ["cleanup_close_failed"])
    }

    func testConnectHandlerWinsOverTheEnclosingHandler() async throws {
        let enclosing = WarningRecorder()
        let passed = WarningRecorder()
        let transport = try renameTransport(closeStatus: SMB2Status.accessDenied)
        try await SMBClient.withWarningHandler(enclosing.record) {
            let session = try await SMBClient.connect(
                host: "server", share: "share", credential: .anonymous, makeTransport: { transport }, warningHandler: passed.record
            )
            try await session.rename(fromPath: "a", toPath: "b")
            await session.close()
        }

        XCTAssertEqual(passed.warnings.map(\.reason), ["cleanup_close_failed"])
        XCTAssertEqual(enclosing.warnings.map(\.reason), [])
    }

    /// The handler is taken when the session is built, so the calls made after `withWarningHandler` returns still
    /// report to it.
    func testSessionKeepsTheEnclosingHandlerAfterTheScopeEnds() async throws {
        let recorder = WarningRecorder()
        let transport = try renameTransport(closeStatus: SMB2Status.accessDenied)
        let session = try await SMBClient.withWarningHandler(recorder.record) {
            try await SMBClient.connect(host: "server", share: "share", credential: .anonymous, makeTransport: { transport })
        }
        try await session.rename(fromPath: "a", toPath: "b")
        await session.close()

        XCTAssertEqual(recorder.warnings.map(\.reason), ["cleanup_close_failed"])
    }

    func testFailedUnlockAfterTheLockBodyIsReported() async throws {
        let recorder = WarningRecorder()
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2CreateResponse(fileId: Self.fileId, messageId: 4, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.lock, messageId: 5, treeId: Self.treeId) + [4, 0, 0, 0],
            smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.lock, messageId: 6, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]), credential: .anonymous)
        let session = try await SMBClient.connect(
            host: "server", share: "share", credential: .anonymous, makeTransport: { transport }, warningHandler: recorder.record
        )
        let result = try await session.withFileLock(path: "a", offset: 0, length: 1) { 42 }
        await session.close()

        XCTAssertEqual(result, 42, "the failed UNLOCK does not replace the body's result")
        XCTAssertEqual(recorder.warnings.map(\.reason), ["unlock_failed"])
    }

    func testFailedTreeDisconnectAtCloseIsReported() async throws {
        let recorder = WarningRecorder()
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.treeDisconnect, messageId: 4, treeId: Self.treeId)
        ]), credential: .anonymous)
        let session = try await SMBClient.connect(
            host: "server", share: "share", credential: .anonymous, makeTransport: { transport }, warningHandler: recorder.record
        )
        await session.close()

        XCTAssertEqual(recorder.warnings.map(\.reason), ["disconnect_failed"])
    }

    func testFailedKeepaliveEchoIsReported() async throws {
        let recorder = WarningRecorder()
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.echo, messageId: 4, treeId: 0)
        ]), credential: .anonymous)
        let session = try await SMBClient.connect(
            host: "server", share: "share", credential: .anonymous, makeTransport: { transport }, warningHandler: recorder.record
        )
        try await session.startKeepAlive(interval: .milliseconds(1))
        try await awaitWithTimeout("the keepalive warning") {
            while recorder.warnings.isEmpty {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        await session.close()

        XCTAssertEqual(recorder.warnings.first?.reason, "keepalive_failed")
    }

    /// No caller's operation sees a failed ECHO, so a connection lost while the wire was live warns, unlike a cleanup.
    func testKeepaliveEchoLostOnALiveWireIsReported() async throws {
        let recorder = WarningRecorder()
        let transport = EchoSendFailingTransport(SMBValidateNegotiateScriptTransport(
            inbound: try framed(authenticatedTreeResponses(credential: .anonymous)),
            credential: .anonymous
        ))
        let session = try await SMBClient.connect(
            host: "server", share: "share", credential: .anonymous, makeTransport: { transport }, warningHandler: recorder.record
        )
        try await session.startKeepAlive(interval: .milliseconds(1))
        try await awaitWithTimeout("the keepalive warning") {
            while recorder.warnings.isEmpty {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        await session.close()

        XCTAssertEqual(recorder.warnings.map(\.reason), ["keepalive_failed"])
    }

    /// A keepalive on a wire that was already gone (the closed session it still holds after a reconnect, issue 172)
    /// fails its ECHO without a warning: the loss reached the caller's operation.
    func testKeepaliveOnAWireThatWasAlreadyGoneStaysQuiet() async throws {
        let recorder = WarningRecorder()
        let transport = SMBValidateNegotiateScriptTransport(
            inbound: try framed(authenticatedTreeResponses(credential: .anonymous)),
            credential: .anonymous
        )
        let session = try await SMBClient.connect(
            host: "server", share: "share", credential: .anonymous, makeTransport: { transport }, warningHandler: recorder.record
        )
        let wire = await session.wireSessionForTesting()
        await wire.failWireForTesting(error: SMBTransportError.timedOut)
        await wire.closeTransport(cause: "test_receive_timeout")

        try await session.startKeepAlive(interval: .milliseconds(1))
        let startedKeepAlive = await session.keepAliveTaskForTesting()
        let keepAlive = try XCTUnwrap(startedKeepAlive)
        // The loop ends on its own only through the failed ECHO; `close()` would cancel it before the ECHO.
        try await awaitWithTimeout("the keepalive ends after its failed ECHO") { await keepAlive.value }
        await session.close()

        XCTAssertEqual(recorder.warnings.map(\.reason), [])
    }

    /// A reconnect builds a new wire session from `ReconnectInfo`, which carries the handler.
    func testReconnectedSessionKeepsTheHandler() async throws {
        let recorder = WarningRecorder()
        let reconnectTransport = SMBValidateNegotiateScriptTransport(
            inbound: try SMBIssue102WireFixtures.framed(SMBIssue102WireFixtures.anonymousSessionResponses()),
            credential: .anonymous
        )
        let client = SMBClientSession(
            session: SMBSession(host: "server", port: 445, credential: .anonymous, transport: InMemoryTransport()),
            treeId: Self.treeId,
            reconnectInfo: SMBClientSession.ReconnectInfo(
                host: "server",
                port: 445,
                share: "share",
                credentialProvider: { .anonymous },
                makeTransport: { reconnectTransport },
                requestTimeout: nil,
                requestTimeoutSleeper: { try await Task.sleep(for: $0) },
                securityPolicy: SMBSecurityPolicy(),
                warningHandler: recorder.record
            )
        )
        let before = await client.wireSessionForTesting()
        try await client.reconnectForTesting(onRequest: {})
        let after = await client.wireSessionForTesting()
        XCTAssertFalse(before === after, "the reconnect built a new wire session")

        after.warn(.keepaliveFailed)
        XCTAssertEqual(recorder.warnings.map(\.reason), ["keepalive_failed"])
        await after.closeTransport(cause: "test_cleanup")
    }

    /// `connectFollowingDFS` gives its handler to the session of each referral hop, not only to the session it returns.
    func testReferralHopSessionReportsToTheConnectHandler() async throws {
        let recorder = WarningRecorder()
        let referralTreeId: UInt32 = 0x5566
        let hop = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2TreeConnectResponse(treeId: referralTreeId, shareType: 1, shareFlags: 0, capabilities: 0, maximalAccess: 0x001f_01ff, messageId: 4),
            smb2StatusResponse(status: SMB2Status.notSupported, command: SMB2Commands.ioctl, messageId: 5, treeId: referralTreeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 6, treeId: referralTreeId),
            smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: Self.treeId)
        ]), credential: .anonymous)
        let target = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 4, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 5, treeId: 0)
        ]), credential: .anonymous)
        let factory = TransportFactorySequence([hop, target])

        let connection = try await SMBClient.connectFollowingDFS(
            host: "server", credential: .anonymous, path: "\\\\server\\share\\link",
            makeTransport: factory.make, warningHandler: recorder.record
        )
        await connection.session.close()

        XCTAssertEqual(factory.makeCount, 2)
        XCTAssertEqual(recorder.warnings.map(\.reason), ["disconnect_failed"])
    }

    /// Once the wire has failed, every request fails with its first fault (here a receive timeout), which the caller
    /// already got from its own operation; the CLOSE, the UNLOCK and the TREE_DISCONNECT that follow do not warn again.
    func testCleanupAfterTheWireFailedDoesNotWarn() async throws {
        let recorder = WarningRecorder()
        let transport = SMBValidateNegotiateScriptTransport(
            inbound: try framed(authenticatedTreeResponses(credential: .anonymous)),
            credential: .anonymous
        )
        let session = try await SMBClient.connect(
            host: "server", share: "share", credential: .anonymous, makeTransport: { transport }, warningHandler: recorder.record
        )
        let wire = await session.wireSessionForTesting()
        await wire.failWireForTesting(error: SMBTransportError.timedOut)
        await wire.closeTransport(cause: "test_receive_timeout")

        await wire.bestEffortClose(treeId: Self.treeId, fileId: Self.fileId)
        await wire.bestEffortUnlock(treeId: Self.treeId, fileId: Self.fileId, offset: 0, length: 1)
        await session.close()

        XCTAssertEqual(recorder.warnings.map(\.reason), [])
    }

    /// `connect` gives `ReconnectInfo` the handler it resolved, so the session that a reconnect builds reports to it.
    func testConnectedSessionKeepsTheHandlerAcrossAReconnect() async throws {
        let recorder = WarningRecorder()
        let factory = TransportFactorySequence([
            SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous)), credential: .anonymous),
            SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous)), credential: .anonymous)
        ])
        let session = try await SMBClient.connect(
            host: "server", share: "share", credential: .anonymous, makeTransport: factory.make, warningHandler: recorder.record
        )
        let before = await session.wireSessionForTesting()
        try await session.reconnectForTesting(onRequest: {})
        let after = await session.wireSessionForTesting()
        XCTAssertFalse(before === after, "the reconnect built a new wire session")
        XCTAssertEqual(factory.makeCount, 2)

        after.warn(.keepaliveFailed)
        XCTAssertEqual(recorder.warnings.map(\.reason), ["keepalive_failed"])
        await after.closeTransport(cause: "test_cleanup")
    }

    /// docs/api-stability.md promises the reasons are stable, so its list is the set the code can send.
    func testEveryReasonIsListedInTheStabilityDoc() throws {
        let projectRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let doc = try String(contentsOf: projectRoot.appendingPathComponent("docs/api-stability.md"), encoding: .utf8)
        let paragraph = try XCTUnwrap(doc.components(separatedBy: "\n\n").first { $0.hasPrefix("`SMBWarning`") })
        let regex = try NSRegularExpression(pattern: "`([a-z]+(?:_[a-z]+)+)`")
        let listed = regex.matches(in: paragraph, range: NSRange(paragraph.startIndex..., in: paragraph)).compactMap {
            Range($0.range(at: 1), in: paragraph).map { String(paragraph[$0]) }
        }
        XCTAssertEqual(listed.count, Set(listed).count, "a reason is listed twice: \(listed)")
        XCTAssertEqual(Set(listed), Set(SMBWarningReason.allCases.map(\.rawValue)))
    }

    func testCancellationAndALostConnectionAreExpectedDuringCleanupButATimeoutIsNot() {
        XCTAssertTrue(CancellationError().isExpectedDuringCleanup)
        XCTAssertTrue(SMBTransportError.connectionClosed.isExpectedDuringCleanup)
        XCTAssertTrue(SMBTransportError.socketFailure("reset").isExpectedDuringCleanup)
        XCTAssertFalse(SMBTransportError.timedOut.isExpectedDuringCleanup)
        XCTAssertFalse(SMBError.accessDenied(status: SMB2Status.accessDenied, operation: "CLOSE").isExpectedDuringCleanup)
    }

    /// Answers one rename: CREATE, SET_INFO, a CLOSE with `closeStatus`, then the teardown of `SMBClientSession.close`
    /// or of a one-shot call.
    private func renameTransport(closeStatus: UInt32) throws -> SMBValidateNegotiateScriptTransport {
        SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2CreateResponse(fileId: Self.fileId, messageId: 4, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.setInfo, messageId: 5, treeId: Self.treeId),
            smb2StatusResponse(status: closeStatus, command: SMB2Commands.close, messageId: 6, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]), credential: .anonymous)
    }
}

private final class WarningRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SMBWarning] = []

    var warnings: [SMBWarning] {
        lock.withLock { storage }
    }

    func record(_ warning: SMBWarning) {
        lock.withLock { storage.append(warning) }
    }
}

/// Fails the send of an ECHO with `connectionClosed`, as a socket that breaks under the keepalive does, and passes the
/// rest to `base`, so the wire is live when the ECHO starts.
private final class EchoSendFailingTransport: SMBTransport, @unchecked Sendable {
    private let base: SMBValidateNegotiateScriptTransport

    init(_ base: SMBValidateNegotiateScriptTransport) {
        self.base = base
    }

    func connect(host: String, port: UInt16) async throws {
        try await base.connect(host: host, port: port)
    }

    func send(_ bytes: [UInt8]) async throws {
        let commandOffset = 4 + 12
        if bytes.count >= commandOffset + 2,
           UInt16(bytes[commandOffset]) | UInt16(bytes[commandOffset + 1]) << 8 == SMB2Commands.echo {
            throw SMBTransportError.connectionClosed
        }
        try await base.send(bytes)
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        try await base.receive(maxLength: maxLength)
    }

    func close() {
        base.close()
    }
}
