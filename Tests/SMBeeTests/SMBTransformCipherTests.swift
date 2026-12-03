import XCTest
@testable import SMBee

/// Issue 117: each cipher 3.1.1 can negotiate must seal requests and open responses with its own key
/// size and nonce length. The peer side (`openTestTransform` / `sealTestTransform`) does not use
/// SMBSession's transform code.
final class SMBTransformCipherTests: XCTestCase {
    func testEveryCipherSealsRequestsAndOpensResponsesWithItsKeySizeAndNonceLength() async throws {
        let sessionId: UInt64 = 0x1122_3344_5566_7788
        for algorithm in SMBSessionEncryptionAlgorithm.allCases {
            let clientKey = (0..<algorithm.keyLength).map { UInt8(truncatingIfNeeded: $0 + 1) }
            let serverKey = (0..<algorithm.keyLength).map { UInt8(truncatingIfNeeded: 0xa0 + $0) }
            let response = try sealTestTransform(
                echoResponse(sessionId: sessionId),
                key: serverKey,
                algorithm: algorithm,
                nonce: (0..<algorithm.nonceLength).map { UInt8(0x30 + $0) },
                sessionId: sessionId
            )
            let transport = InMemoryTransport(
                inbound: try DirectTCPFraming.frame(response),
                mode: .sendGatedWaitUntilClosed,
                responseIdentityOverrides: [SMBWireRequestIdentity(messageId: 0, command: SMB2Commands.echo)],
                allowedUnansweredRequests: [],
                requestDecoder: smbEncryptedRequestDecoder(key: clientKey, algorithm: algorithm)
            )
            let session = SMBSession(host: "server", port: 445, credential: .anonymous, transport: transport)
            await session.installEncryptionStateForTesting(
                encryptionKey: clientKey,
                decryptionKey: serverKey,
                sessionId: sessionId,
                algorithm: algorithm
            )
            do {
                try await session.echo()
            } catch {
                await session.closeTransport(cause: "unit_test")
                XCTFail("\(algorithm): \(error)")
                continue
            }
            await session.closeTransport(cause: "unit_test")

            let request = Array(transport.outbound.dropFirst(4))
            let header = try SMB3TransformHeader.decode(request)
            XCTAssertEqual(
                Array(header.nonce.dropFirst(algorithm.nonceLength)),
                Array(repeating: 0, count: 16 - algorithm.nonceLength),
                "\(algorithm): unused nonce bytes must be zero (MS-SMB2 2.2.41)"
            )
            let plaintext = try openTestTransform(request, key: clientKey, algorithm: algorithm)
            XCTAssertEqual(try SMB2Header.decode(plaintext).command, SMB2Commands.echo, "\(algorithm)")
        }
    }

    private func echoResponse(sessionId: UInt64) throws -> [UInt8] {
        var response = try SMB2Header(
            command: SMB2Commands.echo,
            messageId: 0,
            sessionId: sessionId
        ).encode()
        response.append(contentsOf: [4, 0, 0, 0])
        return response
    }
}
