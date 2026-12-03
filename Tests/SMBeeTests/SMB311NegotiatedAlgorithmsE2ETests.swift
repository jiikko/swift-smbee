import XCTest
@testable import SMBee

/// Issue 116: SMB 3.1.1 servers that omit SMB2_SIGNING_CAPABILITIES, or pick the AES-128-CCM we
/// offer after GCM, must still connect, and the selected algorithm must carry real traffic.
final class SMB311NegotiatedAlgorithmsE2ETests: XCTestCase {
    /// smb311-no-signing-context: Samba allows only HMAC-SHA256, so no signing algorithm is in
    /// common and it answers without the context. Encryption is off, so every response below is
    /// CMAC-signed and verified (an encrypted session would skip signature verification).
    func testSMB311WithoutSigningContextSignsWithCMACOnTheWire() async throws {
        let target = try requireProfile("smb311-no-signing-context")

        let probe = try await SMBProbe.probe(host: target.host, port: target.port)
        XCTAssertEqual(probe.dialect, SMBNegotiateConstants.dialect311)
        XCTAssertNil(probe.signingAlgorithm)
        XCTAssertNil(probe.cipher)

        let session = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        let wire = await session.wireSessionForTesting()
        let crypto = await wire.negotiatedCryptoForTesting()
        let hasSigningKey = await wire.hasSigningKeyForTesting()
        XCTAssertEqual(crypto.signing, .aesCMAC)
        XCTAssertTrue(hasSigningKey)
        XCTAssertFalse(crypto.hasEncryptionKey)
        try await roundTrip(session, label: "no-signing-context")
    }

    /// smb311-ccm-encrypted: Samba allows only AES-128-CCM, so the 3.1.1 transform runs on CCM.
    func testSMB311CCMEncryptionRoundTrip() async throws {
        let target = try requireProfile("smb311-ccm-encrypted")

        let probe = try await SMBProbe.probe(host: target.host, port: target.port)
        XCTAssertEqual(probe.dialect, SMBNegotiateConstants.dialect311)
        XCTAssertEqual(probe.cipher, SMBNegotiateConstants.aes128CCM)

        let session = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        let crypto = await session.wireSessionForTesting().negotiatedCryptoForTesting()
        XCTAssertEqual(crypto.encryption, .aes128CCM)
        XCTAssertTrue(crypto.hasEncryptionKey)
        try await roundTrip(session, label: "ccm")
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
