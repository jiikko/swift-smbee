import XCTest
@testable import SMBee

/// The Samba server a profile-gated E2E test talks to, from the launcher's environment.
struct SMBE2ETarget {
    var host: String
    var port: UInt16
    var share: String
    var credential: SMBCredential
}

/// Skips unless the E2E launcher runs one of `profiles`.
func requireE2EProfile(_ profiles: String...) throws -> SMBE2ETarget {
    let environment = ProcessInfo.processInfo.environment
    guard environment["SMBEE_E2E"] == "1" else {
        throw XCTSkip("Set SMBEE_E2E=1 to run Samba-backed E2E tests")
    }
    guard let profile = environment["SMBEE_E2E_PROFILE"], profiles.contains(profile) else {
        throw XCTSkip("Requires SMBEE_E2E_PROFILE in \(profiles)")
    }
    let portString = environment["SMBEE_E2E_PORT"] ?? "445"
    guard let port = UInt16(portString) else {
        throw XCTSkip("SMBEE_E2E_PORT must be a valid UInt16, got \(portString)")
    }
    return SMBE2ETarget(
        host: environment["SMBEE_E2E_HOST"] ?? "127.0.0.1",
        port: port,
        share: environment["SMBEE_E2E_SHARE"] ?? "public",
        credential: SMBCredential(
            username: environment["SMBEE_E2E_USERNAME"] ?? "smbee",
            password: environment["SMBEE_E2E_PASSWORD"] ?? "smbee"
        )
    )
}

/// Lists, writes, reads back and deletes a file larger than one credit, then closes the session.
func e2eRoundTrip(_ session: SMBClientSession, label: String) async throws {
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
