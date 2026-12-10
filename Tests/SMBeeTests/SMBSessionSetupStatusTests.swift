import XCTest
@testable import SMBee

final class SMBSessionSetupStatusTests: SMBeeTestCase {
    func testSessionSetupOneCancelledStatusThrowsCancellationError() async throws {
        let transport = try transportForSessionSetupOne(status: SMB2Status.cancelled)
        let session = makeSession(transport: transport)

        do {
            try await session.connect()
            XCTFail("expected STATUS_CANCELLED to become CancellationError")
        } catch is CancellationError {
            // The SESSION_SETUP#1 status now follows the shared error contract.
        }
    }

    func testSessionSetupOneMoreProcessingRequiredContinuesToSecondRequest() async throws {
        let transport = try transportForSuccessfulHandshake()
        let session = makeSession(transport: transport)

        try await session.connect()

        XCTAssertEqual(try outboundCommands(transport.outbound).filter { $0 == SMB2Commands.sessionSetup }.count, 2)
    }

    func testSessionSetupOneUnexpectedSuccessRetainsLegacyMappedError() async throws {
        let transport = try transportForSessionSetupOne(status: SMB2Status.success)
        let session = makeSession(transport: transport)

        do {
            try await session.connect()
            XCTFail("expected successful SESSION_SETUP#1 to remain an unexpected status")
        } catch let error as SMBError {
            XCTAssertEqual(error, .unsupported(status: SMB2Status.success, operation: "SESSION_SETUP#1"))
        }
    }

    private func makeSession(transport: InMemoryTransport) -> SMBSession {
        SMBSession(host: "server", port: 445, credential: .anonymous, transport: transport)
    }

    private func transportForSessionSetupOne(status: UInt32) throws -> InMemoryTransport {
        InMemoryTransport(inbound: try SMBTestWire.framed([
            negotiateResponse(),
            try SMB2Header(
                status: status,
                command: SMB2Commands.sessionSetup,
                messageId: 1,
                sessionId: 0x1122_3344_5566_7788
            ).encode()
        ]))
    }

    private func transportForSuccessfulHandshake() throws -> InMemoryTransport {
        InMemoryTransport(inbound: try SMBTestWire.framed([
            negotiateResponse(),
            SMBTestWire.sessionSetupChallengeResponse(messageId: 1, sessionId: 0x1122_3344_5566_7788),
            SMBTestWire.sessionSetupSuccessResponse(messageId: 2, sessionId: 0x1122_3344_5566_7788)
        ]))
    }

    /// Writes no SecurityBufferOffset (0 at 120), unlike `SMBTestWire.negotiateResponse`.
    private func negotiateResponse() throws -> [UInt8] {
        var response = try SMB2Header(command: SMBNegotiateConstants.commandNegotiate, messageId: 0).encode()
        response.append(contentsOf: Array(repeating: 0, count: 65))
        writeUInt16LE(65, to: &response, at: 64)
        writeUInt16LE(SMBNegotiateConstants.signingEnabled, to: &response, at: 66)
        writeUInt16LE(SMBNegotiateConstants.dialect302, to: &response, at: 68)
        response.replaceSubrange(72..<88, with: Array(repeating: 0x42, count: 16))
        writeUInt32LE(0, to: &response, at: 88)
        writeUInt32LE(1_048_576, to: &response, at: 92)
        writeUInt32LE(1_048_576, to: &response, at: 96)
        writeUInt32LE(1_048_576, to: &response, at: 100)
        return response
    }

    private func outboundCommands(_ bytes: [UInt8]) throws -> [UInt16] {
        var commands: [UInt16] = []
        var cursor = 0
        while cursor < bytes.count {
            let length = try DirectTCPFraming.length(from: Array(bytes[cursor..<(cursor + 4)]))
            let start = cursor + 4
            let end = start + length
            commands.append(try SMB2Header.decode(Array(bytes[start..<end])).command)
            cursor = end
        }
        return commands
    }
}
