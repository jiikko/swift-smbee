import XCTest
@testable import SMBee

/// `sealTestTransform` / `openTestTransform` call AES-CCM / AES-GCM directly, so seal and open are
/// checked against an independent peer. `signedTestPacket` computes the signature through the same
/// `SMBSessionSigning` as the context, so the signing checks cover the packet normalization, the
/// sender, and the Linux CMAC-context path, not the signature primitives (SMBCryptoPrimitiveTests).
final class SMBSessionSecurityContextTests: SMBeeTestCase {
    private let sessionId: UInt64 = 0x1122_3344_5566_7788

    func testSignMatchesAClientSignatureForEverySigningAlgorithm() throws {
        let key = Array(repeating: UInt8(0x5a), count: 16)
        for algorithm in SMBSessionSigningAlgorithm.allCases {
            let context = SMBSessionSecurityContext(signingKey: key, signingAlgorithm: algorithm, signingRequired: true)
            let packet = try echoPacket()

            XCTAssertEqual(
                try context.sign(packet),
                try signedTestPacket(packet, algorithm: algorithm, key: key, sender: .client),
                "\(algorithm)"
            )
        }
    }

    func testVerifyClassifiesServerSignaturesForEverySigningAlgorithm() throws {
        let key = Array(repeating: UInt8(0x5a), count: 16)
        for algorithm in SMBSessionSigningAlgorithm.allCases {
            let context = SMBSessionSecurityContext(signingKey: key, signingAlgorithm: algorithm, signingRequired: true)
            let signed = try signedTestPacket(try echoPacket(), algorithm: algorithm, key: key, sender: .server)

            XCTAssertEqual(try verify(context, signed), .signature, "\(algorithm)")
            XCTAssertEqual(try verify(context, try echoPacket()), .unprotected, "\(algorithm): unsigned")
            XCTAssertEqual(
                try context.verify(signed, header: SMB2Header.decode(signed), decryptedFromTransform: true),
                .authenticatedEncryption,
                "\(algorithm): decrypted"
            )
            var tampered = signed
            tampered[63] ^= 0x01
            XCTAssertThrowsError(try verify(context, tampered), "\(algorithm)") { error in
                XCTAssertEqual(error as? SMBCodecError, .invalidValue("SMB signature verification failed"))
            }
        }
    }

    func testVerifyAcceptsSignedResponsesWithoutASigningKeyAsUnprotected() throws {
        let key = Array(repeating: UInt8(0x5a), count: 16)
        let signed = try signedTestPacket(try echoPacket(), algorithm: .aesCMAC, key: key, sender: .server)

        XCTAssertEqual(try verify(SMBSessionSecurityContext(), signed), .unprotected)
    }

    func testSealAndOpenRoundTripWithAnIndependentPeerForEveryCipher() throws {
        for algorithm in SMBSessionEncryptionAlgorithm.allCases {
            let clientKey = (0..<algorithm.keyLength).map { UInt8(truncatingIfNeeded: $0 + 1) }
            let serverKey = (0..<algorithm.keyLength).map { UInt8(truncatingIfNeeded: 0xa0 + $0) }
            var context = SMBSessionSecurityContext()
            context.encryptionAlgorithm = algorithm
            context.setEncryptionKeysForTesting(encryption: clientKey, decryption: serverKey)
            let packet = try echoPacket()

            let sealed = try context.seal(packet, sessionId: sessionId)
            XCTAssertEqual(sealed.header.sessionId, sessionId, "\(algorithm)")
            XCTAssertEqual(
                try openTestTransform(try sealed.header.encode() + sealed.ciphertext, key: clientKey, algorithm: algorithm),
                packet,
                "\(algorithm)"
            )

            let response = try sealTestTransform(
                packet,
                key: serverKey,
                algorithm: algorithm,
                nonce: (0..<algorithm.nonceLength).map { UInt8(0x30 + $0) },
                sessionId: sessionId
            )
            let opened = try context.open(response, sessionId: sessionId)
            XCTAssertEqual(opened.plaintext, packet, "\(algorithm)")
            XCTAssertEqual(opened.sessionId, sessionId, "\(algorithm)")
            XCTAssertThrowsError(try context.open(response, sessionId: sessionId + 1), "\(algorithm)") { error in
                XCTAssertEqual(error as? SMBCodecError, .invalidValue("SMB3 transform session id mismatch"))
            }
        }
    }

    func testSealTakesTheNextCounterNonceEachTime() throws {
        let algorithm = SMBSessionEncryptionAlgorithm.aes128CCM
        var context = SMBSessionSecurityContext()
        context.encryptionAlgorithm = algorithm
        context.setEncryptionKeysForTesting(
            encryption: Array(repeating: 0x11, count: algorithm.keyLength),
            decryption: Array(repeating: 0x22, count: algorithm.keyLength)
        )

        let nonces = try (0..<3).map { _ in try context.seal(try echoPacket(), sessionId: sessionId).header.nonce }

        XCTAssertEqual(nonces, (0..<3).map { counter in
            SMBSessionSecurityContext.transformNonce(counter: UInt64(counter), length: algorithm.nonceLength)
                + Array(repeating: 0, count: 16 - algorithm.nonceLength)
        })
    }

    func testSMB30xSessionKeysIncludeEncryptionKeysOnlyWhenTheServerSupportsEncryption() throws {
        let sessionKey = (0..<16).map { UInt8(0x40 + $0) }
        for dialect in [SMBNegotiateConstants.dialect300, SMBNegotiateConstants.dialect302] {
            var plain = SMBSessionSecurityContext()
            plain.installSessionKeys(
                dialect: dialect, sessionKey: sessionKey, preauthMessages: [], serverSupportsEncryption: false
            )
            XCTAssertEqual(plain.signingKeyForTesting, SMBCrypto.smb3SigningKey(sessionKey: sessionKey), "\(dialect)")
            XCTAssertFalse(plain.hasEncryptionKey, "\(dialect): a non-encrypting server rejects TRANSFORM frames")

            var encrypting = SMBSessionSecurityContext()
            encrypting.installSessionKeys(
                dialect: dialect, sessionKey: sessionKey, preauthMessages: [], serverSupportsEncryption: true
            )
            XCTAssertEqual(encrypting.signingKeyForTesting, SMBCrypto.smb3SigningKey(sessionKey: sessionKey), "\(dialect)")
            try assertSealsAndOpens(
                encrypting,
                clientKey: SMBCrypto.smb302EncryptionKey(sessionKey: sessionKey),
                serverKey: SMBCrypto.smb302DecryptionKey(sessionKey: sessionKey),
                algorithm: .aes128CCM,
                "\(dialect)"
            )
        }
    }

    func testSMB311SessionKeysUseThePreauthHashAndTheNegotiatedCipherKeyLength() throws {
        let sessionKey = (0..<16).map { UInt8(0x40 + $0) }
        let preauthMessages: [[UInt8]] = [[1, 2, 3], [4, 5, 6, 7]]
        let preauthHash = SMBCrypto.smb311PreauthIntegrityHash(preauthMessages)
        for algorithm in SMBSessionEncryptionAlgorithm.allCases {
            var context = SMBSessionSecurityContext()
            context.encryptionAlgorithm = algorithm
            context.installSessionKeys(
                dialect: SMBNegotiateConstants.dialect311,
                sessionKey: sessionKey,
                preauthMessages: preauthMessages,
                serverSupportsEncryption: true
            )
            XCTAssertEqual(
                context.signingKeyForTesting,
                SMBCrypto.smb311SigningKey(sessionKey: sessionKey, preauthIntegrityHash: preauthHash),
                "\(algorithm): the signing key keeps L=128 under every cipher"
            )
            XCTAssertEqual(context.encryptionKeyLengthForTesting, algorithm.keyLength, "\(algorithm)")
            try assertSealsAndOpens(
                context,
                clientKey: SMBCrypto.smb311EncryptionKey(
                    sessionKey: sessionKey, preauthIntegrityHash: preauthHash, length: algorithm.keyLength
                ),
                serverKey: SMBCrypto.smb311DecryptionKey(
                    sessionKey: sessionKey, preauthIntegrityHash: preauthHash, length: algorithm.keyLength
                ),
                algorithm: algorithm,
                "\(algorithm)"
            )
        }

        var signingOnly = SMBSessionSecurityContext()
        signingOnly.installSessionKeys(
            dialect: SMBNegotiateConstants.dialect311,
            sessionKey: sessionKey,
            preauthMessages: preauthMessages,
            serverSupportsEncryption: false
        )
        XCTAssertTrue(signingOnly.hasSigningKey)
        XCTAssertFalse(signingOnly.hasEncryptionKey)
    }

    // Issue 165: a signing key alone makes a request demand a signed response, whatever the
    // server declared at NEGOTIATE.
    func testResponseProtectionPolicyFollowsTheSessionKeys() {
        XCTAssertEqual(SMBSessionSecurityContext().responseProtectionPolicy, .sessionDefault)
        let key = Array(repeating: UInt8(0x5a), count: 16)
        for signingRequired in [false, true] {
            var context = SMBSessionSecurityContext(
                signingKey: key, signingAlgorithm: .aesCMAC, signingRequired: signingRequired
            )
            XCTAssertEqual(context.responseProtectionPolicy, .signatureOrAEADRequired, "signingRequired \(signingRequired)")
            context.setEncryptionKeysForTesting(encryption: key, decryption: key)
            XCTAssertEqual(context.responseProtectionPolicy, .encryptedRequest, "signingRequired \(signingRequired)")
        }
    }

    func testMissingKeysFailWithTheirOwnMessages() throws {
        var context = SMBSessionSecurityContext()
        let packet = try echoPacket()

        XCTAssertFalse(context.hasSigningKey)
        XCTAssertFalse(context.hasEncryptionKey)
        XCTAssertThrowsError(try context.sign(packet)) { error in
            XCTAssertEqual(error as? SMBCodecError, .invalidValue("SMB packet signing requires a signing key"))
        }
        XCTAssertThrowsError(try context.seal(packet, sessionId: sessionId)) { error in
            XCTAssertEqual(error as? SMBCodecError, .invalidValue("missing SMB encryption key"))
        }
        XCTAssertThrowsError(try context.open(packet, sessionId: sessionId)) { error in
            XCTAssertEqual(error as? SMBCodecError, .invalidValue("missing SMB decryption key"))
        }
    }

    /// Seals with the context and opens with `clientKey`, then opens a frame sealed with `serverKey`.
    private func assertSealsAndOpens(
        _ context: SMBSessionSecurityContext,
        clientKey: [UInt8],
        serverKey: [UInt8],
        algorithm: SMBSessionEncryptionAlgorithm,
        _ message: String
    ) throws {
        var context = context
        let packet = try echoPacket()
        let sealed = try context.seal(packet, sessionId: sessionId)
        XCTAssertEqual(
            try openTestTransform(try sealed.header.encode() + sealed.ciphertext, key: clientKey, algorithm: algorithm),
            packet,
            message
        )
        let response = try sealTestTransform(
            packet,
            key: serverKey,
            algorithm: algorithm,
            nonce: (0..<algorithm.nonceLength).map { UInt8(0x30 + $0) },
            sessionId: sessionId
        )
        XCTAssertEqual(try context.open(response, sessionId: sessionId).plaintext, packet, message)
    }

    private func verify(_ context: SMBSessionSecurityContext, _ packet: [UInt8]) throws -> SMBVerifiedResponseProtection {
        try context.verify(packet, header: SMB2Header.decode(packet), decryptedFromTransform: false)
    }

    private func echoPacket() throws -> [UInt8] {
        var packet = try SMB2Header(command: SMB2Commands.echo, messageId: 7, sessionId: sessionId).encode()
        packet.append(contentsOf: [4, 0, 0, 0])
        return packet
    }
}
