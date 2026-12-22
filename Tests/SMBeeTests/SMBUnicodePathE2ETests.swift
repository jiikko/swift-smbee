import XCTest
@testable import SMBee

final class SMBUnicodePathE2ETests: SMBeeTestCase {
    override static var hangWatchdogLimit: Duration { serverBackedHangWatchdogLimit }

    func testUnicodeComposedAndDecomposedPathRoundTripsOnSamba() async throws {
        let environment = ProcessInfo.processInfo.environment
        let target = try requireE2E()
        guard environment["SMBEE_E2E_PROFILE"] == "smb302-encrypted-required" else {
            throw XCTSkip("Runs on the primary authenticated Samba profile")
        }
        let port = target.port

        let host = target.host
        let share = target.share
        let credential = SMBCredential(
            username: target.username,
            password: target.password
        )
        let payload = Array("unicode path\n".utf8)

        // String == treats the two spellings as equal, so the listing is compared by its UTF-16 code units.
        for spelling in ["\u{e9}", "e\u{301}"] {
            let path = "smbee-unicode-\(spelling)-\(UUID().uuidString).txt"
            do {
                try await SMBee.upload(host: host, port: port, credential: credential, share: share, path: path, data: payload)
                let entries = try await SMBee.list(host: host, port: port, credential: credential, share: share)
                XCTAssertTrue(entries.contains { Array($0.name.utf16) == Array(path.utf16) }, "the server keeps the spelling of \(path)")
                let stat = try await SMBee.stat(host: host, port: port, credential: credential, share: share, path: path)
                XCTAssertEqual(stat.size, UInt64(payload.count))
                let received = try await SMBee.read(host: host, port: port, credential: credential, share: share, path: path)
                XCTAssertEqual(received, payload)
            } catch {
                try? await SMBee.delete(host: host, port: port, credential: credential, share: share, path: path)
                throw error
            }
            try await SMBee.delete(host: host, port: port, credential: credential, share: share, path: path)
        }
    }
}
