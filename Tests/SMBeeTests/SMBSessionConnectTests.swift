import XCTest
@testable import SMBee

/// How `SMBSession.connect` sends NEGOTIATE and the two SESSION_SETUPs. `SMBSessionHandshakeTests` has what they say and how
/// their answers are judged.
final class SMBSessionConnectTests: SMBeeTestCase {
    private let sessionId: UInt64 = 0x1122_3344_5566_7788
    private let authenticationCommands = [
        SMBNegotiateConstants.commandNegotiate, SMB2Commands.sessionSetup, SMB2Commands.sessionSetup
    ]

    func testTheAuthenticationTakesTheFirstMessageIdsAndTheNextRequestGoesOnFromThere() async throws {
        let transport = InMemoryTransport(inbound: try SMBTestWire.framed(try answers() + [
            SMBTestWire.smb2TreeConnectResponse(
                treeId: 5, shareType: 1, shareFlags: 0, capabilities: 0, maximalAccess: 0x001f_01ff,
                messageId: 3, sessionId: sessionId
            )
        ]))
        let session = SMBSession(host: "server", port: 445, credential: .anonymous, transport: transport)

        try await session.connect()
        _ = try await session.treeConnect(share: "share")

        let requests = try SMBTestWire.unframed(transport.outbound).map { try SMB2Header.decode($0) }
        XCTAssertEqual(requests.map(\.command), authenticationCommands + [SMB2Commands.treeConnect])
        XCTAssertEqual(requests.map(\.messageId), [0, 1, 2, 3])
        await session.closeTransportAndWait(cause: "unit_test")
    }

    func testAConnectCancelledWhileItWaitsForAnAnswerSendsNothingMore() async throws {
        for answered in 0..<2 {
            let transport = ControlledReceiveTransport()
            let session = SMBSession(host: "server", port: 445, credential: .anonymous, transport: transport)
            let answers = try answers()
            for answer in answers.prefix(answered) {
                transport.enqueueInbound(try SMBTestWire.framed([answer]))
            }
            let connecting = Task { try await session.connect() }
            let clock = ManualSMBSleeper()
            try await smbIssue102AwaitWithTimeout("request \(answered + 1) was sent") {
                try await transport.waitForOutboundFrameCount(
                    atLeast: answered + 1, timeout: .seconds(1), sleeper: { try await clock.sleep(for: $0) }
                )
            }

            connecting.cancel()
            transport.enqueueInbound(try SMBTestWire.framed([answers[answered]]))

            do {
                try await smbIssue102AwaitWithTimeout("the cancelled connect ends") { try await connecting.value }
                XCTFail("a connect cancelled after request \(answered + 1) went on")
            } catch {
                XCTAssertTrue(error is CancellationError, "cancelled after request \(answered + 1): \(error)")
            }
            XCTAssertEqual(
                try SMBTestWire.commands(transport.outbound), Array(authenticationCommands.prefix(answered + 1))
            )
            await session.closeTransportAndWait(cause: "unit_test")
        }
    }

    func testAnAuthenticationWhoseSendFailsEndsTheConnectAsAClosedConnection() async throws {
        for sent in 0..<3 {
            let base = ControlledReceiveTransport()
            for answer in try answers().prefix(sent) {
                base.enqueueInbound(try SMBTestWire.framed([answer]))
            }
            let transport = SendLimitedTransport(base, sendsBeforeFailure: sent)
            let session = SMBSession(host: "server", port: 445, credential: .anonymous, transport: transport)

            do {
                try await smbIssue102AwaitWithTimeout("connect whose send \(sent + 1) fails") { try await session.connect() }
                XCTFail("send \(sent + 1) failed, but the connect did not")
            } catch {
                XCTAssertEqual(error as? SMBTransportError, .connectionClosed, "send \(sent + 1): \(error)")
            }
            XCTAssertEqual(try SMBTestWire.commands(transport.outbound), Array(authenticationCommands.prefix(sent)))
            await session.closeTransportAndWait(cause: "unit_test")
            let isClosed = await session.isTransportClosedForTesting()
            XCTAssertTrue(isClosed, "send \(sent + 1)")
        }
    }

    private func answers() throws -> [[UInt8]] {
        [
            try SMBTestWire.negotiateResponse(messageId: 0),
            try SMBTestWire.sessionSetupChallengeResponse(messageId: 1, sessionId: sessionId),
            try SMBTestWire.sessionSetupSuccessResponse(messageId: 2, sessionId: sessionId)
        ]
    }
}

/// Only its sends fail: the receives of `ControlledReceiveTransport` wait until the connection is closed.
private final class SendLimitedTransport: SMBTransport, @unchecked Sendable {
    private let base: ControlledReceiveTransport
    private let lock = NSLock()
    private var sendsLeft: Int

    init(_ base: ControlledReceiveTransport, sendsBeforeFailure: Int) {
        self.base = base
        sendsLeft = sendsBeforeFailure
    }

    var outbound: [UInt8] { base.outbound }

    func connect(host: String, port: UInt16) async throws {
        try await base.connect(host: host, port: port)
    }

    func send(_ bytes: [UInt8]) async throws {
        let fails = lock.withLock {
            guard sendsLeft > 0 else { return true }
            sendsLeft -= 1
            return false
        }
        if fails { throw SMBTransportError.timedOut }
        try await base.send(bytes)
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        try await base.receive(maxLength: maxLength)
    }

    func close() {
        base.close()
    }
}
