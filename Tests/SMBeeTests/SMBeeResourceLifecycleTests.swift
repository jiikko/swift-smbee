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
            inbound: try SMBIssue102WireFixtures.framed(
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
            try outboundCommands(transport.outbound).suffix(3),
            [SMB2Commands.echo, SMB2Commands.treeDisconnect, SMB2Commands.logoff]
        )
    }

    func testOperationAfterSessionCloseFailsExplicitly() async throws {
        let transport = SMBValidateNegotiateScriptTransport(
            inbound: try SMBIssue102WireFixtures.framed(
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
            inbound: try SMBIssue102WireFixtures.framed(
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
        let packets = try outboundPackets(transport.outbound)
        XCTAssertEqual(packets.suffix(4).map { try? SMB2Header.decode($0).command }, [
            SMB2Commands.ioctl, SMB2Commands.treeDisconnect, SMB2Commands.treeDisconnect, SMB2Commands.logoff
        ])
        XCTAssertEqual(packets.suffix(3).first.map { try? SMB2Header.decode($0).treeId }, referralTreeId)
        XCTAssertEqual(packets.suffix(2).first.map { try? SMB2Header.decode($0).treeId }, treeId)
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

    private func outboundPackets(_ bytes: [UInt8]) throws -> [[UInt8]] {
        var packets: [[UInt8]] = []
        var offset = 0
        while offset < bytes.count {
            let frameLength = try DirectTCPFraming.length(from: Array(bytes[offset..<(offset + 4)]))
            let packetStart = offset + 4
            let packetEnd = packetStart + frameLength
            guard packetEnd <= bytes.count else { throw SMBCodecError.truncated }
            packets.append(Array(bytes[packetStart..<packetEnd]))
            offset = packetEnd
        }
        return packets
    }

    private func outboundCommands(_ bytes: [UInt8]) throws -> [UInt16] {
        try outboundPackets(bytes).map { try SMB2Header.decode($0).command }
    }
}
