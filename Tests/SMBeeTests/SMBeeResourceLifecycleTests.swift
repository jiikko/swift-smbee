import XCTest
@testable import SMBee

final class SMBeeResourceLifecycleTests: SMBeeTestCase, SMBeeTestHelpers {
    private let sessionId: UInt64 = 0x1122_3344_5566_7788
    private let treeId: UInt32 = 0x3344

    func testOneShotSuccessClosesTransportAfterGracefulTeardown() async throws {
        var echoResponse = try SMB2Header(
            command: SMB2Commands.echo,
            messageId: 4,
            treeId: treeId,
            sessionId: sessionId
        ).encode()
        echoResponse.append(contentsOf: [4, 0, 0, 0])

        let transport = SMBValidateNegotiateScriptTransport(
            inbound: try SMBTestWire.framed(
                SMBIssue102WireFixtures.anonymousSessionResponses() + [
                    echoResponse,
                    try statusResponse(command: SMB2Commands.treeDisconnect, messageId: 5, treeId: treeId),
                    try statusResponse(command: SMB2Commands.logoff, messageId: 6, treeId: 0)
                ]
            ),
            credential: .anonymous
        )

        try await SMBClient.echo(
            host: "server",
            share: "share",
            credential: .anonymous,
            makeTransport: { transport }
        )

        XCTAssertEqual(transport.closeCount, 1, "a successful one-shot operation closes its transport")
        XCTAssertEqual(
            try SMBTestWire.commands(transport.outbound).suffix(3),
            [SMB2Commands.echo, SMB2Commands.treeDisconnect, SMB2Commands.logoff]
        )
    }

    func testOperationAfterSessionCloseFailsExplicitly() async throws {
        let transport = SMBValidateNegotiateScriptTransport(
            inbound: try SMBTestWire.framed(
                SMBIssue102WireFixtures.anonymousReconnectResponsesWithCleanup()
            ),
            credential: .anonymous
        )
        let session = try await SMBClient.connect(
            host: "server",
            share: "share",
            credential: .anonymous,
            makeTransport: { transport }
        )

        await session.close()
        XCTAssertEqual(transport.closeCount, 1)
        let outboundAfterClose = transport.outbound

        do {
            _ = try await session.stat(path: "after-close.txt")
            XCTFail("stat unexpectedly succeeded after SMBClientSession.close()")
        } catch SMBError.connectionLost(operation: "SESSION") {
            // Closed-session operations fail before sending another SMB request.
        } catch {
            XCTFail("expected connectionLost(operation: SESSION), got \(error)")
        }

        XCTAssertEqual(transport.outbound, outboundAfterClose)
        XCTAssertEqual(transport.closeCount, 1)
    }

    /// A non-DFS hop answers the referral IOCTL with an error, and the one-shot dfsReferral must still tear down
    /// the session it connected: the TREE_DISCONNECT of its own tree (the inner `withTree` disconnects only the
    /// second tree), the LOGOFF and the transport close (issue 171).
    func testOneShotDFSReferralFailureClosesTheConnectedSession() async throws {
        let referralTreeId: UInt32 = 0x5566
        var referralTreeConnect = try SMB2Header(
            command: SMB2Commands.treeConnect,
            messageId: 4,
            treeId: referralTreeId,
            sessionId: sessionId
        ).encode()
        referralTreeConnect.append(contentsOf: Array(repeating: 0, count: 16))
        writeUInt16LE(16, to: &referralTreeConnect, at: 64)
        referralTreeConnect[66] = 1
        writeUInt32LE(0x001f_01ff, to: &referralTreeConnect, at: 76)
        let transport = SMBValidateNegotiateScriptTransport(
            inbound: try SMBTestWire.framed(
                SMBIssue102WireFixtures.anonymousSessionResponses() + [
                    referralTreeConnect,
                    try statusResponse(command: SMB2Commands.ioctl, messageId: 5, treeId: referralTreeId, status: SMB2Status.notSupported),
                    try statusResponse(command: SMB2Commands.treeDisconnect, messageId: 6, treeId: referralTreeId),
                    try statusResponse(command: SMB2Commands.treeDisconnect, messageId: 7, treeId: treeId),
                    try statusResponse(command: SMB2Commands.logoff, messageId: 8, treeId: 0)
                ]
            ),
            credential: .anonymous
        )

        do {
            _ = try await SMBClient.dfsReferral(host: "server", credential: .anonymous, path: "\\\\server\\share\\link", makeTransport: { transport })
            XCTFail("dfsReferral unexpectedly succeeded")
        } catch SMBError.unsupported {
            // A non-DFS share answers STATUS_NOT_SUPPORTED.
        }

        try await awaitWithTimeout("the failed one-shot closes its transport") {
            while transport.closeCount < 1 {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let packets = try SMBTestWire.unframed(transport.outbound)
        XCTAssertEqual(packets.suffix(4).map { try? SMB2Header.decode($0).command }, [
            SMB2Commands.ioctl, SMB2Commands.treeDisconnect, SMB2Commands.treeDisconnect, SMB2Commands.logoff
        ])
        XCTAssertEqual(packets.suffix(3).first.map { try? SMB2Header.decode($0).treeId }, referralTreeId)
        XCTAssertEqual(packets.suffix(2).first.map { try? SMB2Header.decode($0).treeId }, treeId)
    }

    /// The session owns its transport and the client session keeps the transport factory, so a cycle through any of them keeps
    /// the transport alive after its last user is gone (issue 094).
    func testClosedClientSessionReleasesItsSessionAndTransport() async throws {
        let references = try await connectAndRelease(responses: SMBIssue102WireFixtures.anonymousReconnectResponsesWithCleanup()) { session, _ in
            await session.close()
        }
        try await assertReleased(references)
    }

    func testClientSessionDroppedWithoutCloseReleasesItsSessionAndTransport() async throws {
        let references = try await connectAndRelease(responses: SMBIssue102WireFixtures.anonymousSessionResponses()) { _, _ in }
        try await assertReleased(references)
    }

    func testClientSessionClosedAfterACancelledOperationReleasesItsSessionAndTransport() async throws {
        let unanswered = SMBWireRequestIdentity(messageId: 4, command: SMB2Commands.create)
        let references = try await connectAndRelease(
            responses: SMBIssue102WireFixtures.anonymousSessionResponses() + [
                try statusResponse(command: SMB2Commands.treeDisconnect, messageId: 5, treeId: treeId),
                try statusResponse(command: SMB2Commands.logoff, messageId: 6, treeId: 0)
            ],
            unansweredRequests: [unanswered]
        ) { session, transport in
            let operation = Task { try await session.stat(path: "never-answered.txt") }
            try await smbIssue102AwaitWithTimeout("the CREATE is on the wire") {
                while try !SMBTestWire.commands(transport.outbound).contains(SMB2Commands.create) {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            operation.cancel()
            do {
                _ = try await operation.value
                XCTFail("the cancelled stat unexpectedly succeeded")
            } catch is CancellationError {
            }
            await session.close()
        }
        try await assertReleased(references)
    }

    func testFailedConnectReleasesItsSessionAndTransport() async throws {
        try await assertReleased(failToConnect())
    }

    private func failToConnect() async throws -> LifecycleReferences {
        let transport = SMBValidateNegotiateScriptTransport(
            inbound: try SMBTestWire.framed(SMBIssue102WireFixtures.anonymousReconnectCancelledAtSessionSetupResponses()),
            credential: .anonymous
        )
        do {
            _ = try await SMBClient.connect(host: "server", share: "share", credential: .anonymous, makeTransport: { transport })
            XCTFail("connect unexpectedly succeeded")
        } catch {
            XCTAssertEqual(try SMBTestWire.commands(transport.outbound).last, SMB2Commands.sessionSetup, "connect failed elsewhere: \(error)")
        }
        return LifecycleReferences(session: nil, transport: transport)
    }

    /// Connects over a scripted transport, runs `body`, and returns with no strong reference of its own left.
    private func connectAndRelease(
        responses: [[UInt8]],
        unansweredRequests: Set<SMBWireRequestIdentity> = [],
        _ body: (SMBClientSession, SMBValidateNegotiateScriptTransport) async throws -> Void
    ) async throws -> LifecycleReferences {
        let transport = SMBValidateNegotiateScriptTransport(
            inbound: try SMBTestWire.framed(responses),
            credential: .anonymous,
            unansweredRequests: unansweredRequests,
            answersCancelOfUnansweredRequests: true
        )
        let session = try await SMBClient.connect(
            host: "server",
            share: "share",
            credential: .anonymous,
            makeTransport: { transport }
        )
        try await body(session, transport)
        return LifecycleReferences(session: session, transport: transport)
    }

    /// Polls because tasks that outlive the last call (a reader ending, a deadline being cancelled) may still hold the session.
    private func assertReleased(_ references: LifecycleReferences, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<1_000 where references.session != nil || references.transport != nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNil(references.session, "the client session is still retained", file: file, line: line)
        XCTAssertNil(references.transport, "the session or its transport is still retained", file: file, line: line)
    }

    private func statusResponse(command: UInt16, messageId: UInt64, treeId: UInt32, status: UInt32 = SMB2Status.success) throws -> [UInt8] {
        var response = try SMB2Header(
            status: status,
            command: command,
            messageId: messageId,
            treeId: treeId,
            sessionId: sessionId
        ).encode()
        response.append(contentsOf: status == SMB2Status.success ? [4, 0, 0, 0] : [9, 0, 0, 0, 0, 0, 0, 0, 0])
        return response
    }
}

private final class LifecycleReferences {
    weak var session: SMBClientSession?
    weak var transport: SMBValidateNegotiateScriptTransport?

    init(session: SMBClientSession?, transport: SMBValidateNegotiateScriptTransport) {
        self.session = session
        self.transport = transport
    }
}
