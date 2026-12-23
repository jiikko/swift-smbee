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

    /// The UNLOCK fails when the open and its lock did not survive the body, so the body may have run without the lock:
    /// `withFileLock` reports it as the result instead of returning the body's value (issue 209).
    func testFailedUnlockAfterASuccessfulLockBodyThrowsCleanupFailed() async throws {
        let recorder = WarningRecorder()
        let transport = try unlockFailingLockTransport()
        let session = try await SMBClient.connect(
            host: "server", share: "share", credential: .anonymous, makeTransport: { transport }, warningHandler: recorder.record
        )
        do {
            _ = try await session.withFileLock(path: "a", offset: 0, length: 1) { 42 }
            XCTFail("a failed UNLOCK must not return the body's result")
        } catch SMBError.cleanupFailed(resource: .file(treeId: Self.treeId, fileId: Self.fileId), underlying: let underlying) {
            XCTAssertTrue(underlying.contains("UNLOCK"), underlying)
            // The sentence a person reads, not the case dump (issue 302).
            XCTAssertFalse(underlying.contains("(status:"), underlying)
        }
        await session.close()

        XCTAssertEqual(recorder.warnings.map(\.reason), [], "the failure is the result, not a warning")
    }

    func testFailedUnlockAfterAThrowingLockBodyKeepsTheBodyErrorAndIsReported() async throws {
        struct BodyFailure: Error {}
        let recorder = WarningRecorder()
        let transport = try unlockFailingLockTransport()
        let session = try await SMBClient.connect(
            host: "server", share: "share", credential: .anonymous, makeTransport: { transport }, warningHandler: recorder.record
        )
        do {
            _ = try await session.withFileLock(path: "a", offset: 0, length: 1) { () async throws -> Int in throw BodyFailure() }
            XCTFail("the body's error must be thrown")
        } catch is BodyFailure {
        }
        await session.close()

        XCTAssertEqual(recorder.warnings.map(\.reason), ["unlock_failed"])
    }

    /// The session closes while the body runs: the server drops the open and its lock with the TREE_DISCONNECT, and the
    /// body is not told. `withFileLock` must not report it as having run under the lock (issue 209).
    func testSessionClosedDuringTheLockBodyThrowsCleanupFailed() async throws {
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2CreateResponse(fileId: Self.fileId, messageId: 4, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.lock, messageId: 5, treeId: Self.treeId) + [4, 0, 0, 0],
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 6, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 7, treeId: 0)
        ]), credential: .anonymous)
        let session = try await SMBClient.connect(host: "server", share: "share", credential: .anonymous, makeTransport: { transport })
        do {
            _ = try await session.withFileLock(path: "a", offset: 0, length: 1) {
                await session.close()
                return 42
            }
            XCTFail("a lock lost with the session must not return the body's result")
        } catch SMBError.cleanupFailed(resource: .file(treeId: Self.treeId, fileId: Self.fileId), underlying: _) {
        }
    }

    /// A cancellation that stops the UNLOCK leaves the lock's fate unknown, so the body's result is not returned either.
    func testCancellationAfterTheLockBodyDoesNotReturnTheResult() async throws {
        let transport = try unlockFailingLockTransport()
        let session = try await SMBClient.connect(host: "server", share: "share", credential: .anonymous, makeTransport: { transport })
        let locked = Task {
            try await session.withFileLock(path: "a", offset: 0, length: 1) { () async throws -> Int in
                withUnsafeCurrentTask { $0?.cancel() }
                return 42
            }
        }
        do {
            _ = try await locked.value
            XCTFail("a cancelled UNLOCK must not return the body's result")
        } catch is CancellationError {
        }
        await session.close()
    }

    /// A reconnect during the body replaces the session. The UNLOCK must still go to the open the lock was taken on, not
    /// to the new connection, where the old FileId may name another open and the UNLOCK would succeed (issue 209).
    func testReconnectDuringTheLockBodyThrowsCleanupFailed() async throws {
        let first = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2CreateResponse(fileId: Self.fileId, messageId: 4, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.lock, messageId: 5, treeId: Self.treeId) + [4, 0, 0, 0]
        ]), credential: .anonymous)
        let second = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.lock, messageId: 4, treeId: Self.treeId) + [4, 0, 0, 0],
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 5, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 6, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 7, treeId: 0)
        ]), credential: .anonymous)
        let transports = SMBContinuationTransportFactory(transports: [first, second])
        let session = try await SMBClient.connect(
            host: "server", share: "share", credential: .anonymous, makeTransport: { transports.makeTransport() }
        )
        do {
            _ = try await session.withFileLock(path: "a", offset: 0, length: 1) {
                try await session.reconnectForTesting(onRequest: {})
                return 42
            }
            XCTFail("a lock lost with the old connection must not return the body's result")
        } catch SMBError.cleanupFailed(resource: .file(treeId: Self.treeId, fileId: Self.fileId), underlying: _) {
        }
        XCTAssertEqual(transports.makeCount, 2)
        let sentOnTheNewConnection = try unframed(second.outbound).map { try SMB2Header.decode($0).command }
        XCTAssertFalse(sentOnTheNewConnection.contains(SMB2Commands.lock), "the old open's UNLOCK went to the new connection")
        XCTAssertFalse(sentOnTheNewConnection.contains(SMB2Commands.close), "the old open's CLOSE went to the new connection")
        await session.close()
    }

    private func unlockFailingLockTransport() throws -> SMBValidateNegotiateScriptTransport {
        SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2CreateResponse(fileId: Self.fileId, messageId: 4, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.lock, messageId: 5, treeId: Self.treeId) + [4, 0, 0, 0],
            smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.lock, messageId: 6, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]), credential: .anonymous)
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
        let keepAlive = try await startCountedKeepAlive(on: await session.wireSessionForTesting())
        try await keepAlive.waitForTickAfterTheFirst()
        await keepAlive.client.close()
        await session.close()

        XCTAssertEqual(recorder.warnings.map(\.reason), ["keepalive_failed"])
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

    /// A keepalive tick on a wire that is already gone sends no ECHO and warns nothing: the loss reached the caller's
    /// operation, and the next operation reconnects (issue 172).
    func testKeepaliveSkipsAWireThatIsAlreadyGone() async throws {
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

        let keepAlive = try await startCountedKeepAlive(on: wire)
        try await keepAlive.waitForTickAfterTheFirst()
        await keepAlive.client.close()
        await session.close()

        XCTAssertEqual(recorder.warnings.map(\.reason), [])
        let commands = try SMBTestWire.unframed(transport.outbound).compactMap { try? SMB2Header.decode($0).command }
        XCTAssertFalse(commands.contains(SMB2Commands.echo), "\(commands)")
    }

    /// A reconnect builds a new wire session from `ReconnectInfo`, which carries the handler.
    func testReconnectedSessionKeepsTheHandler() async throws {
        let recorder = WarningRecorder()
        let reconnectTransport = SMBValidateNegotiateScriptTransport(
            inbound: try SMBTestWire.framed(SMBIssue102WireFixtures.anonymousSessionResponses()),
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

        after.diagnostics.warn(.keepaliveFailed)
        XCTAssertEqual(recorder.warnings.map(\.reason), ["keepalive_failed"])
        await after.closeTransport(cause: "test_cleanup")
    }

    /// `connectFollowingDFS` gives its handler to the session of each referral hop, not only to the session it returns.
    func testReferralHopSessionReportsToTheConnectHandler() async throws {
        let recorder = WarningRecorder()
        let referralTreeId: UInt32 = 0x5566
        let hop = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            SMBTestWire.smb2TreeConnectResponse(treeId: referralTreeId, shareType: 1, shareFlags: 0, capabilities: 0, maximalAccess: 0x001f_01ff, messageId: 4),
            smb2StatusResponse(status: SMB2Status.notFound, command: SMB2Commands.ioctl, messageId: 5, treeId: referralTreeId),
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

        after.diagnostics.warn(.keepaliveFailed)
        XCTAssertEqual(recorder.warnings.map(\.reason), ["keepalive_failed"])
        await after.closeTransport(cause: "test_cleanup")
    }

    /// A request timeout ends the wire, and the other requests get `connectionClosed` (issue 188): the warning is the one
    /// place the timeout shows for them.
    func testRequestTimeoutReportsOnceThatTheSessionClosedTheWire() async throws {
        let recorder = WarningRecorder()
        let transport = ControlledReceiveTransport()
        let sleeper = RequestTimeoutSleeperGate()
        let clock = SMBActivationTestClock()
        let session = timedSession(transport: transport, sleeper: sleeper, clock: clock, recorder: recorder)
        defer { sleeper.reset() }
        let requests = (0..<2).map { offset in
            Task { try await session.readChunk(treeId: Self.treeId, fileId: Self.fileId, offset: UInt64(offset), length: 1) }
        }
        defer { requests.forEach { $0.cancel() } }
        try await waitForOutboundFrameCount(2, transport: transport)
        try await awaitWithTimeout("both READ timeouts installed") {
            await session.waitForRequestSentCountForTesting(atLeast: 2)
            try await sleeper.waitUntilCallCount(atLeast: 2)
        }

        clock.advance(by: .milliseconds(300), resumeDueSleeps: false)
        sleeper.fireNext()
        var errors: [SMBTransportError] = []
        for request in requests {
            do {
                _ = try await awaitWithTimeout("a READ ends") { try await request.value }
                XCTFail("a READ completed")
            } catch let error as SMBTransportError {
                errors.append(error)
            }
        }
        await session.closeTransportAndWait(cause: "test_close")

        XCTAssertEqual(errors.sorted { "\($0)" < "\($1)" }, [.connectionClosed, .timedOut])
        XCTAssertEqual(recorder.warnings.map(\.reason), ["session_closed_on_fault"])
        let message = try XCTUnwrap(recorder.warnings.first?.message)
        XCTAssertTrue(message.contains("cause=request_timeout"), message)
        XCTAssertTrue(message.contains("SMBTransportError: timedOut"), message)
    }

    /// A keepalive ECHO that times out ends the wire: the session's warning says so, and the keepalive's own
    /// `keepalive_failed` would only repeat it.
    func testKeepaliveEchoTimeoutReportsOnlyThatTheSessionClosedTheWire() async throws {
        let recorder = WarningRecorder()
        let transport = ControlledReceiveTransport()
        let sleeper = RequestTimeoutSleeperGate()
        let clock = SMBActivationTestClock()
        defer { sleeper.reset() }
        let keepAlive = try await startCountedKeepAlive(
            on: timedSession(transport: transport, sleeper: sleeper, clock: clock, recorder: recorder)
        )
        let client = keepAlive.client
        try await waitForOutboundFrameCount(1, transport: transport)
        try await awaitWithTimeout("the ECHO timeout installed") { try await sleeper.waitUntilCallCount(atLeast: 1) }

        clock.advance(by: .milliseconds(300), resumeDueSleeps: false)
        sleeper.fireNext()
        // `close()` would cancel the loop before the ECHO fails, so wait for the tick that follows the failure.
        try await keepAlive.waitForTickAfterTheFirst()
        await client.close()

        XCTAssertEqual(recorder.warnings.map(\.reason), ["session_closed_on_fault"])
        let message = try XCTUnwrap(recorder.warnings.first?.message)
        XCTAssertTrue(message.contains("cause=request_timeout"), message)
        XCTAssertTrue(message.contains("SMBTransportError: timedOut"), message)
    }

    /// A cleanup request that times out ends the wire like any other request, and still warns on its own: its warning
    /// names the file whose lock may be left, which `session_closed_on_fault` does not.
    func testCleanupUnlockThatTimesOutWarnsBesideTheSessionClose() async throws {
        let recorder = WarningRecorder()
        let transport = ControlledReceiveTransport()
        let sleeper = RequestTimeoutSleeperGate()
        let clock = SMBActivationTestClock()
        let session = timedSession(transport: transport, sleeper: sleeper, clock: clock, recorder: recorder)
        defer { sleeper.reset() }
        let treeId = Self.treeId, fileId = Self.fileId
        let unlock = Task { [session] in await session.bestEffortUnlock(treeId: treeId, fileId: fileId, offset: 0, length: 1) }
        defer { unlock.cancel() }
        try await waitForOutboundFrameCount(1, transport: transport)
        try await awaitWithTimeout("the UNLOCK timeout installed") { try await sleeper.waitUntilCallCount(atLeast: 1) }

        clock.advance(by: .milliseconds(300), resumeDueSleeps: false)
        sleeper.fireNext()
        try await awaitWithTimeout("the UNLOCK ends") { await unlock.value }
        await session.closeTransportAndWait(cause: "test_close")

        XCTAssertEqual(recorder.warnings.map(\.reason), ["session_closed_on_fault", "unlock_failed"])
        let message = try XCTUnwrap(recorder.warnings.first?.message)
        XCTAssertTrue(message.contains("cause=request_timeout"), message)
    }

    /// A drain deadline ends the wire without a request of its own to fail: the warning is the only place it shows.
    func testWireDrainDeadlineReportsThatTheSessionClosedTheWire() async throws {
        let recorder = WarningRecorder()
        let transport = ControlledReceiveTransport()
        let sleeper = RequestTimeoutSleeperGate()
        let session = timedSession(transport: transport, sleeper: sleeper, clock: SMBActivationTestClock(), recorder: recorder)
        defer { sleeper.reset() }
        let treeId = Self.treeId, fileId = Self.fileId
        let request = Task { [session] in try await session.readChunk(treeId: treeId, fileId: fileId, offset: 0, length: 1) }
        defer { request.cancel() }
        try await waitForOutboundFrameCount(1, transport: transport)

        await session.beginWireDrainTerminalizationForTesting()
        let result = try await awaitWithTimeout("the READ ends") { await request.result }
        guard case .failure(let error) = result else { return XCTFail("the READ completed") }
        XCTAssertEqual(error as? SMBTransportError, .connectionClosed)
        await session.closeTransportAndWait(cause: "test_close")

        XCTAssertEqual(recorder.warnings.map(\.reason), ["session_closed_on_fault"])
        let message = try XCTUnwrap(recorder.warnings.first?.message)
        XCTAssertTrue(message.contains("cause=test_wire_drain_terminalization"), message)
    }

    func testATransferWhoseDrainTimerFiresThrowsTheTimeoutAndReportsIt() async throws {
        for direction in [SMBTransferDirection.read, .write] {
            try await assertDrainDeadlineEndsARefusedTransfer(direction) { _, drainSleeper in
                drainSleeper.fire(for: .seconds(30))
            }
        }
    }

    func testATransferWhoseLastAnswerComesAtTheDrainDeadlineThrowsTheTimeoutAndReportsIt() async throws {
        for direction in [SMBTransferDirection.read, .write] {
            try await assertDrainDeadlineEndsARefusedTransfer(direction) { transfer, _ in try transfer.respond(to: 1) }
        }
    }

    /// Of a transfer's two requests the first is refused, and the second is still unanswered when the clock reaches the
    /// drain deadline. The caller gets the timeout, not the refusal, because the session closed the wire.
    private func assertDrainDeadlineEndsARefusedTransfer(
        _ direction: SMBTransferDirection,
        atTheDeadline: (SMBScriptedTransfer, SMBKeyedManualSleeper) throws -> Void
    ) async throws {
        let recorder = WarningRecorder()
        let transport = SMBWritePipelineScriptTransport()
        let clock = SMBActivationTestClock()
        let drainSleeper = SMBKeyedManualSleeper()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 81,
            cleanupTimeout: .seconds(30),
            sessionTime: clock.source,
            cleanupTimeoutSleeper: { try await drainSleeper.sleep(for: $0) },
            warningHandler: recorder.record
        )
        defer { transport.failConnection() }
        let transfer = SMBScriptedTransfer(direction, chunks: 2, session: session, transport: transport)
        try await transfer.completeCreate()
        try await transfer.waitForRequests(2)
        try transfer.respond(to: 0, status: SMB2Status.accessDenied)
        try await awaitWithTimeout("\(direction) drain timer") { await drainSleeper.waitUntilSleeping(for: .seconds(30)) }

        clock.advance(by: .seconds(30), resumeDueSleeps: false)
        try atTheDeadline(transfer, drainSleeper)
        do {
            try await transfer.waitForEnd()
            XCTFail("the \(direction) completed")
        } catch {
            XCTAssertEqual(error as? SMBTransportError, .timedOut, "\(direction): \(error)")
        }
        XCTAssertEqual(transport.closeCount, 1, "\(direction)")
        await session.closeTransportAndWait(cause: "test_close")

        XCTAssertEqual(recorder.warnings.map(\.reason), ["session_closed_on_fault"], "\(direction)")
        let message = try XCTUnwrap(recorder.warnings.first?.message)
        XCTAssertTrue(message.contains("cause=\(direction)_transfer_drain_timeout"), message)
        XCTAssertTrue(message.contains("SMBTransportError: timedOut"), message)
    }

    /// A send that fails with something other than a lost connection ends the wire with a cause the other requests do
    /// not get; it warns once, and the keepalive does not warn again.
    func testKeepaliveEchoSendTimeoutReportsOnlyThatTheSessionClosedTheWire() async throws {
        let recorder = WarningRecorder()
        let transport = EchoSendFailingTransport(SMBValidateNegotiateScriptTransport(
            inbound: try framed(authenticatedTreeResponses(credential: .anonymous)),
            credential: .anonymous
        ), error: SMBTransportError.timedOut)
        let session = try await SMBClient.connect(
            host: "server", share: "share", credential: .anonymous, makeTransport: { transport }, warningHandler: recorder.record
        )
        let keepAlive = try await startCountedKeepAlive(on: await session.wireSessionForTesting())
        try await keepAlive.waitForTickAfterTheFirst()
        await keepAlive.client.close()
        await session.close()

        XCTAssertEqual(recorder.warnings.map(\.reason), ["session_closed_on_fault"])
        let message = try XCTUnwrap(recorder.warnings.first?.message)
        XCTAssertTrue(message.contains("cause=send_failure"), message)
        XCTAssertTrue(message.contains("SMBTransportError: timedOut"), message)
    }

    /// A receive failure is the wire's first fault, and every waiter gets it as its own error: nothing to warn about.
    func testReceiveFailureDoesNotWarn() async throws {
        let recorder = WarningRecorder()
        let transport = ControlledReceiveTransport()
        let sleeper = RequestTimeoutSleeperGate()
        let session = timedSession(
            transport: ReceiveFailingTransport(transport, error: SMBTransportError.timedOut),
            sleeper: sleeper,
            clock: SMBActivationTestClock(),
            recorder: recorder
        )
        defer { sleeper.reset() }

        do {
            _ = try await awaitWithTimeout("the READ ends") {
                try await session.readChunk(treeId: Self.treeId, fileId: Self.fileId, offset: 0, length: 1)
            }
            XCTFail("the READ completed")
        } catch SMBTransportError.timedOut {}
        await session.closeTransportAndWait(cause: "test_close")

        XCTAssertEqual(recorder.warnings.map(\.reason), [])
    }

    /// A caller that closes the session gets no warning for the requests the close ends.
    func testClosingDuringAPendingRequestDoesNotWarn() async throws {
        let recorder = WarningRecorder()
        let transport = ControlledReceiveTransport()
        let sleeper = RequestTimeoutSleeperGate()
        let clock = SMBActivationTestClock()
        let session = timedSession(transport: transport, sleeper: sleeper, clock: clock, recorder: recorder)
        defer { sleeper.reset() }
        let treeId = Self.treeId, fileId = Self.fileId
        let request = Task { [session] in try await session.readChunk(treeId: treeId, fileId: fileId, offset: 0, length: 1) }
        defer { request.cancel() }
        try await waitForOutboundFrameCount(1, transport: transport)

        await session.closeTransportAndWait(cause: "test_close", diagnosticError: SMBTransportError.timedOut)
        let result = try await awaitWithTimeout("the READ ends") { await request.result }
        guard case .failure(let error) = result else { return XCTFail("the READ completed") }
        XCTAssertEqual(error as? SMBTransportError, .connectionClosed)

        XCTAssertEqual(recorder.warnings.map(\.reason), [])
    }

    /// A session without SESSION_SETUP whose requests time out through `sleeper`, as in `SMBRequestTimeoutTests`.
    private func timedSession(
        transport: some SMBTransport,
        sleeper: RequestTimeoutSleeperGate,
        clock: SMBActivationTestClock,
        recorder: WarningRecorder
    ) -> SMBSession {
        SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey,
            initialCredits: 2,
            requestTimeout: .milliseconds(300),
            sessionTime: clock.source,
            requestTimeoutSleeper: { try await sleeper.sleep(for: $0) },
            warningHandler: recorder.record
        )
    }

    /// A facade on `wire` whose keepalive counts its sleeps. The loop goes on after a failed ECHO (issue 172), so the
    /// second sleep is the point where the first tick, and whatever it did about a failure, is over.
    private func startCountedKeepAlive(on wire: SMBSession) async throws -> CountedKeepAlive {
        let sleeps = SMBContinuationCountBarrier()
        let client = SMBClientSession(session: wire, treeId: Self.treeId, keepAliveSleeper: { interval in
            sleeps.signal()
            try await Task.sleep(for: interval)
        })
        try await client.startKeepAlive(interval: .milliseconds(1))
        return CountedKeepAlive(client: client, sleeps: sleeps)
    }

    private struct CountedKeepAlive {
        let client: SMBClientSession
        let sleeps: SMBContinuationCountBarrier

        func waitForTickAfterTheFirst() async throws {
            try await sleeps.waitForCount(2, timeout: .seconds(5), sleeper: { try await Task.sleep(for: $0) })
        }
    }

    // MARK: - The tree cleanup of withTree (issue 253)

    func testWithTreeThatThrowsTheBodyErrorWarnsThatItsTreeCleanupFailed() async throws {
        let recorder = WarningRecorder()
        let (transport, session, client) = await scopedTreeClient(recorder: recorder)
        let bodyFailure = SMBError.notFound(status: SMB2Status.objectNameNotFound, operation: "BODY")
        let withTree: Task<Int, Error> = Task { try await client.withTree(share: "other") { _ in throw bodyFailure } }

        try await completeScopedTree(transport, treeId: 0x6677, disconnectStatus: SMB2Status.accessDenied)

        do {
            _ = try await smbIssue102AwaitWithTimeout("withTree returns the body error") { try await withTree.value }
            XCTFail("expected the body failure")
        } catch let error as SMBError {
            XCTAssertEqual(error, bodyFailure)
        }
        let warnings = recorder.warnings
        XCTAssertEqual(warnings.map(\.reason), ["tree_cleanup_failed"])
        XCTAssertTrue(warnings.first?.message.contains("tree=0x00006677 error=") == true, "\(warnings)")
        await session.closeTransportAndWait(cause: "with_tree_cleanup_warning_test_complete")
    }

    func testWithTreeAfterABodyThatSucceededThrowsTheCleanupFailureWithoutAWarning() async throws {
        let recorder = WarningRecorder()
        let (transport, session, client) = await scopedTreeClient(recorder: recorder)
        let withTree: Task<Int, Error> = Task { try await client.withTree(share: "other") { _ in 42 } }

        try await completeScopedTree(transport, treeId: 0x5566, disconnectStatus: SMB2Status.accessDenied)

        do {
            _ = try await smbIssue102AwaitWithTimeout("withTree reports the cleanup failure") { try await withTree.value }
            XCTFail("a successful body must report its TREE_DISCONNECT failure")
        } catch SMBError.cleanupFailed(resource: .tree(treeId: 0x5566), underlying: _) {}
        XCTAssertEqual(recorder.warnings, [], "the caller gets the failure as the error")
        await session.closeTransportAndWait(cause: "with_tree_cleanup_error_test_complete")
    }

    func testClosingTheTreeInsideTheWithTreeBodyReportsTheCleanupFailureOnce() async throws {
        let recorder = WarningRecorder()
        let (transport, session, client) = await scopedTreeClient(recorder: recorder)
        let bodyFailure = SMBError.notFound(status: SMB2Status.objectNameNotFound, operation: "BODY")
        let withTree: Task<Int, Error> = Task {
            try await client.withTree(share: "other") { tree in
                await tree.close()
                throw bodyFailure
            }
        }

        try await completeScopedTree(transport, treeId: 0x7788, disconnectStatus: SMB2Status.accessDenied)

        do {
            _ = try await smbIssue102AwaitWithTimeout("withTree returns the body error") { try await withTree.value }
            XCTFail("expected the body failure")
        } catch let error as SMBError {
            XCTAssertEqual(error, bodyFailure)
        }
        XCTAssertEqual(recorder.warnings.map(\.reason), ["tree_cleanup_failed"])
        await session.closeTransportAndWait(cause: "with_tree_close_inside_body_test_complete")
    }

    func testWithTreeWhoseWireEndedDuringTheTreeCleanupDoesNotWarnAboutTheTree() async throws {
        let recorder = WarningRecorder()
        let (transport, session, client) = await scopedTreeClient(recorder: recorder)
        let bodyFailure = SMBError.notFound(status: SMB2Status.objectNameNotFound, operation: "BODY")
        let withTree: Task<Int, Error> = Task { try await client.withTree(share: "other") { _ in throw bodyFailure } }

        try await smbIssue102AwaitWithTimeout("scoped TREE_CONNECT") { try await transport.waitForCommand(SMB2Commands.treeConnect) }
        try transport.completeTreeConnect(treeId: 0x99aa)
        try await smbIssue102AwaitWithTimeout("scoped TREE_DISCONNECT") { try await transport.waitForCommand(SMB2Commands.treeDisconnect) }
        // A receive timeout is not an error that cleanup expects, so only the wire's end can keep the tree quiet.
        transport.failConnection(with: SMBTransportError.timedOut)

        do {
            _ = try await smbIssue102AwaitWithTimeout("withTree returns the body error") { try await withTree.value }
            XCTFail("expected the body failure")
        } catch let error as SMBError {
            XCTAssertEqual(error, bodyFailure)
        }
        XCTAssertFalse(recorder.warnings.map(\.reason).contains("tree_cleanup_failed"), "\(recorder.warnings)")
        await session.closeTransportAndWait(cause: "with_tree_wire_end_test_complete")
    }

    private func scopedTreeClient(
        recorder: WarningRecorder
    ) async -> (SMBContinuationWatchTransport, SMBSession, SMBClientSession) {
        let transport = SMBContinuationWatchTransport()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 8,
            warningHandler: recorder.record
        )
        await session.installSenderLoopStateForTesting(sessionId: 0x1122_3344_5566_7788, firstMessageId: 10)
        return (transport, session, SMBClientSession(session: session, treeId: 1))
    }

    private func completeScopedTree(_ transport: SMBContinuationWatchTransport, treeId: UInt32, disconnectStatus: UInt32) async throws {
        try await smbIssue102AwaitWithTimeout("scoped TREE_CONNECT") { try await transport.waitForCommand(SMB2Commands.treeConnect) }
        try transport.completeTreeConnect(treeId: treeId)
        try await smbIssue102AwaitWithTimeout("scoped TREE_DISCONNECT") { try await transport.waitForCommand(SMB2Commands.treeDisconnect) }
        try transport.completeTreeDisconnect(status: disconnectStatus)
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

final class WarningRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SMBWarning] = []

    var warnings: [SMBWarning] {
        lock.withLock { storage }
    }

    func record(_ warning: SMBWarning) {
        lock.withLock { storage.append(warning) }
    }
}

/// Fails the send of an ECHO with `error` (`connectionClosed` unless given: a socket that breaks under the keepalive)
/// and passes the rest to `base`, so the wire is live when the ECHO starts.
private final class EchoSendFailingTransport: SMBTransport, @unchecked Sendable {
    private let base: SMBValidateNegotiateScriptTransport
    private let error: Error

    init(_ base: SMBValidateNegotiateScriptTransport, error: Error = SMBTransportError.connectionClosed) {
        self.base = base
        self.error = error
    }

    func connect(host: String, port: UInt16) async throws {
        try await base.connect(host: host, port: port)
    }

    func send(_ bytes: [UInt8]) async throws {
        let commandOffset = 4 + 12
        if bytes.count >= commandOffset + 2,
           UInt16(bytes[commandOffset]) | UInt16(bytes[commandOffset + 1]) << 8 == SMB2Commands.echo {
            throw error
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

/// Fails every receive with `error` and passes the rest to `base`.
private final class ReceiveFailingTransport: SMBTransport, @unchecked Sendable {
    private let base: ControlledReceiveTransport
    private let error: Error

    init(_ base: ControlledReceiveTransport, error: Error) {
        self.base = base
        self.error = error
    }

    func connect(host: String, port: UInt16) async throws {
        try await base.connect(host: host, port: port)
    }

    func send(_ bytes: [UInt8]) async throws {
        try await base.send(bytes)
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        throw error
    }

    func close() {
        base.close()
    }
}
