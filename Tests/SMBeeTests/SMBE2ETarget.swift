import XCTest
@testable import SMBee

/// The Samba server an E2E test talks to, from the launcher's environment.
///
/// `SMBeeNetworkPerformanceE2ETests` reads its own environment instead: it is a harness copied onto older commits
/// to measure them, and those commits do not have this file.
struct SMBE2ETarget {
    var host: String
    var port: UInt16
    var share: String
    var username: String
    var password: String
    /// `SMBEE_E2E_PROFILE`, or nil when the launcher did not name one.
    var profile: String?

    var credential: SMBCredential {
        SMBCredential(username: username, password: password)
    }
}

/// A launcher setting that cannot name a server. It fails the test: skipping would turn a misconfigured run green.
struct SMBE2EConfigurationError: Error, CustomStringConvertible {
    var description: String
}

/// Skips unless an E2E launcher runs (`SMBEE_E2E=1`).
func requireE2E(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> SMBE2ETarget {
    guard environment["SMBEE_E2E"] == "1" else {
        throw XCTSkip("Set SMBEE_E2E=1 to run Samba-backed E2E tests")
    }
    let portString = environment["SMBEE_E2E_PORT"] ?? "445"
    guard let port = UInt16(portString) else {
        throw SMBE2EConfigurationError(description: "SMBEE_E2E_PORT must be a valid UInt16, got \(portString)")
    }
    return SMBE2ETarget(
        host: environment["SMBEE_E2E_HOST"] ?? "127.0.0.1",
        port: port,
        share: environment["SMBEE_E2E_SHARE"] ?? "public",
        username: environment["SMBEE_E2E_USERNAME"] ?? "smbee",
        password: environment["SMBEE_E2E_PASSWORD"] ?? "smbee",
        profile: environment["SMBEE_E2E_PROFILE"]
    )
}

/// Skips unless the E2E launcher runs one of `profiles`. A port that is not a number fails, as in `requireE2E`.
func requireE2EProfile(_ profiles: String...) throws -> SMBE2ETarget {
    try requireE2EProfile(profiles, environment: ProcessInfo.processInfo.environment)
}

func requireE2EProfile(_ profiles: [String], environment: [String: String]) throws -> SMBE2ETarget {
    guard environment["SMBEE_E2E"] == "1" else {
        throw XCTSkip("Set SMBEE_E2E=1 to run Samba-backed E2E tests")
    }
    guard let profile = environment["SMBEE_E2E_PROFILE"], profiles.contains(profile) else {
        throw XCTSkip("Requires SMBEE_E2E_PROFILE in \(profiles)")
    }
    return try requireE2E(environment: environment)
}

/// Runs `body` on a session that is closed however `body` ends.
func withE2ESession<T>(
    _ target: SMBE2ETarget,
    warnings: WarningRecorder = WarningRecorder(),
    makeTransport: (@Sendable () -> SMBTransport)? = nil,
    _ body: (SMBClientSession) async throws -> T
) async throws -> T {
    let session = try await SMBClient.connect(
        host: target.host,
        port: target.port,
        share: target.share,
        credential: target.credential,
        makeTransport: makeTransport,
        warningHandler: warnings.record
    )
    do {
        let result = try await body(session)
        await session.close()
        return result
    } catch {
        await session.close()
        throw error
    }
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
