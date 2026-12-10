import XCTest
@testable import SMBee

final class SMBDfsReferralE2ETests: SMBeeTestCase {
    override static var hangWatchdogLimit: Duration { serverBackedHangWatchdogLimit }

    func testDfsReferralDecodesSambaMsdfsLink() async throws {
        let environment = ProcessInfo.processInfo.environment
        let target = try requireE2E()
        guard environment["SMBEE_E2E_PROFILE"] == "msdfs" else {
            throw XCTSkip("Requires SMBEE_E2E_PROFILE=msdfs")
        }
        let port = target.port

        let host = target.host
        let credential = SMBCredential(
            username: target.username,
            password: target.password
        )
        let session = try await SMBee.connect(host: host, port: port, credential: credential, share: "public")
        let result = try await session.dfsReferral(
            share: "dfsroot", path: "\\\\\(host)\\dfsroot\\public-link"
        )
        XCTAssertFalse(result.referrals.isEmpty)
        XCTAssertTrue(result.referrals.contains { referral in
            referral.networkAddress?.lowercased().contains("public") == true
        }, "unexpected DFS referrals: \(result.referrals.map { $0.networkAddress })")
        XCTAssertGreaterThan(result.pathConsumed, 0)
        await session.close()

        let connection = try await SMBee.connectFollowingDFS(
            host: host, port: port, credential: credential,
            path: "\\\\\(host)\\dfsroot\\public-link"
        )
        let targetSession = connection.session
        XCTAssertEqual(connection.path, "")
        let entries = try await targetSession.list()
        XCTAssertTrue(entries.contains { $0.name == "known.txt" })
        let data = try await targetSession.read(path: "known.txt")
        XCTAssertEqual(data, Array("hello from SMBee E2E\n".utf8))
        await targetSession.close()

        let chainedPath = "\\\\\(host)\\dfsroot\\chain-link\\known.txt"
        let resolved = try await SMBee.resolveDFS(host: host, port: port, credential: credential, path: chainedPath)
        XCTAssertEqual(resolved.host, host)
        XCTAssertEqual(resolved.share, "public")
        XCTAssertEqual(resolved.path, "known.txt")
        XCTAssertEqual(resolved.hops, 2)
        let chainedConnection = try await SMBee.connectFollowingDFS(
            host: host, port: port, credential: credential, path: chainedPath
        )
        XCTAssertEqual(chainedConnection.path, "known.txt")
        let connectionData = try await chainedConnection.session.read(path: chainedConnection.path)
        XCTAssertEqual(connectionData, Array("hello from SMBee E2E\n".utf8))
        await chainedConnection.session.close()
        let chainedData = try await SMBee.readFollowingDFS(
            host: host, port: port, credential: credential, path: chainedPath
        )
        XCTAssertEqual(chainedData, Array("hello from SMBee E2E\n".utf8))

        do {
            _ = try await SMBee.resolveDFS(
                host: host, port: port, credential: credential,
                path: "\\\\\(host)\\dfsroot\\loop-a", maxHops: 8
            )
            XCTFail("DFS loop unexpectedly resolved")
        } catch let error as SMBCodecError {
            XCTAssertEqual(error, .invalidValue("DFS referral loop detected"))
        }
    }
}
