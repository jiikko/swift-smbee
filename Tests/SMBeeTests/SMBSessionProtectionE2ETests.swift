import XCTest
@testable import SMBee

/// What a session must refuse on a real server: an unsigned response to a signed request (issue 165)
/// and credentials the server maps to a guest session (issue 164).
final class SMBSessionProtectionE2ETests: SMBeeTestCase {
    override static var hangWatchdogLimit: Duration { serverBackedHangWatchdogLimit }

    /// smb311-signing-optional (3.1.1) and guest (3.0.2): Samba signs but does not require signing,
    /// and does not encrypt. The client requires a signed response to every signed request, so the
    /// round trip fails if Samba leaves one final response unsigned.
    func testSigningOptionalServerSignsEveryResponseToASignedRequest() async throws {
        let target = try requireE2EProfile("smb311-signing-optional", "guest")

        let probe = try await SMBProbe.probe(host: target.host, port: target.port)
        XCTAssertFalse(probe.signingRequired)
        XCTAssertNil(probe.cipher)

        let session = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        let security = try await session.negotiatedSecurity()
        XCTAssertTrue(security.isSigned)
        XCTAssertFalse(security.isGuest)
        // Responses beyond the round trip's success path: ECHO (what the keepalive sends), an error
        // status, and LOCK / UNLOCK.
        let lockPath = "smbee-e2e-lock-\(UUID().uuidString).bin"
        do {
            try await session.echo()
            do {
                _ = try await session.read(path: "smbee-e2e-missing-\(UUID().uuidString).bin")
                XCTFail("reading a missing file must fail")
            } catch SMBError.notFound {
            }
            try await session.upload(path: lockPath, data: [0x41])
            try await session.withFileLock(path: lockPath, offset: 0, length: 1) {}
            try await session.delete(path: lockPath)
        } catch {
            try? await session.delete(path: lockPath)
            await session.close()
            throw error
        }
        try await e2eRoundTrip(session, label: "signing-optional")
    }

    /// guest (SMB 3.0.2) and smb311-signing-optional map an unknown user to guest
    /// (`map to guest = Bad User`), so the server answers the credentials with IS_GUEST.
    func testCredentialsMappedToGuestAreRefused() async throws {
        let target = try requireE2EProfile("guest", "smb311-signing-optional")
        let unknown = SMBCredential(username: "smbee-unknown-\(UUID().uuidString.prefix(8))", password: "unknown")

        do {
            let session = try await SMBee.connect(host: target.host, port: target.port, credential: unknown, share: target.share)
            await session.close()
            XCTFail("a connect with credentials mapped to guest must fail")
        } catch SMBError.protocolError(let message) {
            XCTAssertTrue(message.contains("guest or null"), message)
        }
    }

    /// smb311-signing-optional: refusing credentials mapped to guest leaves guest access to
    /// `.anonymous`, which still connects on SMB 3.1.1.
    func testAnonymousConnectReachesAGuestShareOnSMB311() async throws {
        let target = try requireE2EProfile("smb311-signing-optional")

        let session = try await SMBee.connect(host: target.host, port: target.port, credential: .anonymous, share: "guest")
        let security = try await session.negotiatedSecurity()
        XCTAssertEqual(security.dialect, .smb311)
        XCTAssertTrue(security.isAnonymous)
        XCTAssertFalse(security.isSigned)
        let entries = try await session.list()
        await session.close()
        XCTAssertTrue(entries.contains { $0.name == "known.txt" && !$0.isDirectory })
    }
}
