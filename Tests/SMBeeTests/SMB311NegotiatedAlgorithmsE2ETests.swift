import XCTest
@testable import SMBee

/// Issue 116: SMB 3.1.1 servers that pick the AES-CMAC or AES-128-CCM we offer after GMAC / GCM must
/// still connect, and the selected algorithm must carry real traffic. A server that omits
/// SMB2_SIGNING_CAPABILITIES is covered only by unit tests: Samba 4.19 with no common signing
/// algorithm rejects the NEGOTIATE (INVALID_PARAMETER) instead of omitting the context.
final class SMB311NegotiatedAlgorithmsE2ETests: SMBeeTestCase {
    override static var hangWatchdogLimit: Duration { serverBackedHangWatchdogLimit }

    /// smb311-cmac-signing: Samba allows only AES-128-CMAC. Encryption is off, so every response
    /// below is CMAC-signed and verified (an encrypted session would skip signature verification).
    func testSMB311CMACSigningOnTheWire() async throws {
        let target = try requireProfile("smb311-cmac-signing")

        let probe = try await SMBProbe.probe(host: target.host, port: target.port)
        XCTAssertEqual(probe.dialect, SMBNegotiateConstants.dialect311)
        XCTAssertEqual(probe.signingAlgorithm, SMBNegotiateConstants.aesCMAC)
        XCTAssertNil(probe.cipher)

        let session = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        let wire = await session.wireSessionForTesting()
        let crypto = await wire.negotiatedCryptoForTesting()
        let hasSigningKey = await wire.hasSigningKeyForTesting()
        XCTAssertEqual(crypto.signing, .aesCMAC)
        XCTAssertTrue(hasSigningKey)
        XCTAssertNil(crypto.encryptionKeyLength)
        let security = try await session.negotiatedSecurity()
        XCTAssertEqual(security.signing, .aesCMAC)
        XCTAssertFalse(security.isEncrypted)
        try await roundTrip(session, label: "cmac-signing")

        // Issue 118: the server does not encrypt, so a session that requires encryption is refused.
        do {
            let refused = try await SMBee.connect(
                host: target.host, port: target.port, credential: target.credential, share: target.share,
                securityPolicy: SMBSecurityPolicy(requireEncryption: true)
            )
            await refused.close()
            XCTFail("expected requireEncryption to refuse a server without encryption")
        } catch SMBError.securityPolicyNotMet {}
    }

    /// smb311-ccm-encrypted: Samba allows only AES-128-CCM, so the 3.1.1 transform runs on CCM.
    func testSMB311CCMEncryptionRoundTrip() async throws {
        let target = try requireProfile("smb311-ccm-encrypted")

        let probe = try await SMBProbe.probe(host: target.host, port: target.port)
        XCTAssertEqual(probe.dialect, SMBNegotiateConstants.dialect311)
        XCTAssertEqual(probe.cipher, SMBNegotiateConstants.aes128CCM)

        // Issue 118: an encrypting server meets a policy that requires encryption and 3.1.1.
        let session = try await SMBee.connect(
            host: target.host, port: target.port, credential: target.credential, share: target.share,
            securityPolicy: SMBSecurityPolicy(requireEncryption: true, minimumDialect: .smb311)
        )
        let crypto = await session.wireSessionForTesting().negotiatedCryptoForTesting()
        XCTAssertEqual(crypto.encryption, .aes128CCM)
        XCTAssertEqual(crypto.encryptionKeyLength, 16)
        let security = try await session.negotiatedSecurity()
        XCTAssertEqual(security.dialect, .smb311)
        XCTAssertEqual(security.encryption, .aes128CCM)
        try await roundTrip(session, label: "ccm")
    }

    /// smb311-aes256-encrypted (issue 117): Samba allows only AES-256-GCM, so the transform keys are
    /// 32 bytes from the L=256 KDF; a mismatch with Samba's derivation fails the first encrypted reply.
    func testSMB311AES256EncryptionRoundTrip() async throws {
        let target = try requireProfile("smb311-aes256-encrypted")

        let probe = try await SMBProbe.probe(host: target.host, port: target.port)
        XCTAssertEqual(probe.dialect, SMBNegotiateConstants.dialect311)
        XCTAssertEqual(probe.cipher, SMBNegotiateConstants.aes256GCM)

        let session = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        let crypto = await session.wireSessionForTesting().negotiatedCryptoForTesting()
        XCTAssertEqual(crypto.encryption, .aes256GCM)
        XCTAssertEqual(crypto.encryptionKeyLength, 32)
        try await roundTrip(session, label: "aes256")
    }

    func testSMB311AES256CCMEncryptionRoundTrip() async throws {
        let target = try requireProfile("smb311-aes256-ccm-encrypted")

        let probe = try await SMBProbe.probe(host: target.host, port: target.port)
        XCTAssertEqual(probe.dialect, SMBNegotiateConstants.dialect311)
        XCTAssertEqual(probe.cipher, SMBNegotiateConstants.aes256CCM)

        let session = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        let crypto = await session.wireSessionForTesting().negotiatedCryptoForTesting()
        XCTAssertEqual(crypto.encryption, .aes256CCM)
        XCTAssertEqual(crypto.encryptionKeyLength, 32)
        try await roundTrip(session, label: "aes256ccm")
    }

    private struct Target {
        var host: String
        var port: UInt16
        var share: String
        var credential: SMBCredential
    }

    private func requireProfile(_ profile: String) throws -> Target {
        let environment = ProcessInfo.processInfo.environment
        guard environment["SMBEE_E2E"] == "1" else {
            throw XCTSkip("Set SMBEE_E2E=1 to run Samba-backed E2E tests")
        }
        guard environment["SMBEE_E2E_PROFILE"] == profile else {
            throw XCTSkip("Requires SMBEE_E2E_PROFILE=\(profile)")
        }
        let portString = environment["SMBEE_E2E_PORT"] ?? "445"
        guard let port = UInt16(portString) else {
            throw XCTSkip("SMBEE_E2E_PORT must be a valid UInt16, got \(portString)")
        }
        return Target(
            host: environment["SMBEE_E2E_HOST"] ?? "127.0.0.1",
            port: port,
            share: environment["SMBEE_E2E_SHARE"] ?? "public",
            credential: SMBCredential(
                username: environment["SMBEE_E2E_USERNAME"] ?? "smbee",
                password: environment["SMBEE_E2E_PASSWORD"] ?? "smbee"
            )
        )
    }

    private func roundTrip(_ session: SMBClientSession, label: String) async throws {
        let path = "smbee-e2e-\(label)-\(UUID().uuidString).bin"
        // Larger than one 64 KiB credit so multi-credit WRITE and READ both run.
        let payload = (0..<(200 * 1024 + 7)).map { UInt8($0 & 0xff) }
        do {
            let entries = try await session.list()
            XCTAssertTrue(entries.contains { $0.name == "known.txt" && !$0.isDirectory })
            try await session.upload(path: path, data: payload)
            let received = try await session.read(path: path)
            XCTAssertEqual(received, payload)
            try await session.delete(path: path)
        } catch {
            try? await session.delete(path: path)
            await session.close()
            throw error
        }
        await session.close()
    }
}
