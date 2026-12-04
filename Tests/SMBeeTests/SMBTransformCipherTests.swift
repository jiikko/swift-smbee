import XCTest
@testable import SMBee

/// Issue 117: each cipher 3.1.1 can negotiate must seal requests and open responses with its own key
/// size and nonce length. The peer side (`openTestTransform` / `sealTestTransform`) does not use
/// SMBSession's transform code.
final class SMBTransformCipherTests: SMBeeTestCase, SMBeeTestHelpers {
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

    /// AES-CCM / AES-GCM break when a key reuses a nonce, so every request a session seals must
    /// carry a nonce it has not sent before (MS-SMB2 3.2.4.1.8).
    func testConsecutiveSealedRequestsUseDistinctNonces() async throws {
        let sessionId: UInt64 = 0x1122_3344_5566_7788
        let algorithm = SMBSessionEncryptionAlgorithm.aes128GCM
        let clientKey = (0..<algorithm.keyLength).map { UInt8(truncatingIfNeeded: $0 + 1) }
        let serverKey = (0..<algorithm.keyLength).map { UInt8(truncatingIfNeeded: 0xa0 + $0) }
        let responses = try (0..<2).map { messageId in
            try sealTestTransform(
                echoResponse(sessionId: sessionId, messageId: UInt64(messageId)),
                key: serverKey,
                algorithm: algorithm,
                nonce: (0..<algorithm.nonceLength).map { UInt8(0x30 + messageId + $0) },
                sessionId: sessionId
            )
        }
        let transport = InMemoryTransport(
            inbound: try framed(responses),
            mode: .sendGatedWaitUntilClosed,
            responseIdentityOverrides: [
                SMBWireRequestIdentity(messageId: 0, command: SMB2Commands.echo),
                SMBWireRequestIdentity(messageId: 1, command: SMB2Commands.echo)
            ],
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
            try await session.echo()
        } catch {
            await session.closeTransport(cause: "unit_test")
            throw error
        }
        await session.closeTransport(cause: "unit_test")

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 2)
        let nonces = try requests.map { try SMB3TransformHeader.decode($0).nonce }
        XCTAssertEqual(Set(nonces).count, nonces.count, "a sealed request reused a nonce: \(nonces)")
        for request in requests {
            XCTAssertEqual(
                try SMB2Header.decode(openTestTransform(request, key: clientKey, algorithm: algorithm)).command,
                SMB2Commands.echo
            )
        }
    }

    private func echoResponse(sessionId: UInt64, messageId: UInt64 = 0) throws -> [UInt8] {
        var response = try SMB2Header(
            command: SMB2Commands.echo,
            messageId: messageId,
            sessionId: sessionId
        ).encode()
        response.append(contentsOf: [4, 0, 0, 0])
        return response
    }
}
