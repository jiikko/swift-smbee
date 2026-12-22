import ArgumentParser
import Foundation
@testable import SMBee
@testable import smbcli
import XCTest

/// One connection loss ends every smbcli command with exit code 5 and the `--json` category `smb` (issue 139), whichever
/// library path the command takes: most one-shot calls wrap a loss in `SMBError.connectionLost`, while `listShares` and
/// the commands that keep a session (mget, mput, lock, watch --reconnect) let the `SMBTransportError` through. The first
/// two fakes connect and then lose the connection before NEGOTIATE completes; the third never connects
/// (`connectFailed`, which no command retries or wraps, issue 191). None reaches a session, so the `watch --reconnect` row
/// covers the first connect, not a reconnect that runs out of attempts.
final class SMBCLIConnectionLossExitCodeTests: SMBeeTestCase {
    func testEveryCommandReportsAClosedConnectionAsAConnectionFailure() async throws {
        try await assertEveryCommandReportsAConnectionFailure { InMemoryTransport(inbound: [], mode: .eofWhenDrained) }
    }

    func testEveryCommandReportsATimedOutConnectionAsAConnectionFailure() async throws {
        try await assertEveryCommandReportsAConnectionFailure { ReceiveFailingTransport(error: SMBTransportError.timedOut) }
    }

    func testEveryCommandReportsARefusedConnectAsAConnectionFailure() async throws {
        try await assertEveryCommandReportsAConnectionFailure {
            FailingConnectTransport(failure: SMBTransportError.connectFailed(SMBConnectFailure(reason: .refused)))
        }
    }

    /// The process exits with the code `cliErrorOutcome` gives: `exit(with:)` and the JSON error object read the same
    /// function, which the in-process runs above cannot see.
    func testSmbcliProcessExitsWithFiveForAOneShotAndASessionCommand() async throws {
        let server = try POSIXLoopbackServer(mode: .acceptAndCloseEach)
        server.start()
        defer { server.close() }
        let local = try makeLocalDirectory()
        let share = "smb://user:pass@127.0.0.1:\(server.port)/share"

        // A port that nothing listens on: the real POSIX connect is refused (`connectFailed`, issue 191).
        let closedServer = try POSIXLoopbackServer(mode: .acceptAndCloseEach)
        let closedPort = closedServer.port
        closedServer.close()
        let refusedShare = "smb://user:pass@127.0.0.1:\(closedPort)/share"

        for arguments in [
            ["get", "\(share)/a.log", local.appendingPathComponent("out.log").path, "--json"],
            ["mget", share, "*.log", local.path, "--json"],
            ["get", "\(refusedShare)/a.log", local.appendingPathComponent("out.log").path, "--json"],
            ["mget", refusedShare, "*.log", local.path, "--json"]
        ] {
            let run = try await runSmbcli(arguments)
            let object = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: Data((run.stderr.split(separator: "\n").last ?? "").utf8)) as? [String: Any],
                "\(arguments[0]): \(run.stderr)"
            )
            XCTAssertEqual(run.status, 5, "\(arguments[0]): \(run.stderr)")
            XCTAssertEqual(object["exitCode"] as? Int, 5, "\(arguments[0]): \(run.stderr)")
            XCTAssertEqual(object["category"] as? String, "smb", "\(arguments[0]): \(run.stderr)")
        }
    }

    private func assertEveryCommandReportsAConnectionFailure(
        _ makeTransport: @escaping @Sendable () -> SMBTransport
    ) async throws {
        try requireURLCredential()
        // With a terminal on stdin a command that missed the URL password would prompt and wait.
        guard isatty(STDIN_FILENO) == 0 else {
            throw XCTSkip("stdin is a terminal")
        }
        let local = try makeLocalDirectory()
        // Counted per command: `invalidAddress` is also 5 / smb, so a command that missed the override and failed to
        // resolve `server` would pass without it.
        let transports = LockedCounter()
        SMBTransportTestOverride.factory = {
            transports.increment()
            return makeTransport()
        }
        defer { SMBTransportTestOverride.factory = nil }
        let share = "smb://user:pass@server/share"
        let output = local.appendingPathComponent("out.log").path

        let commands: [(name: String, run: () async throws -> Void)] = [
            ("get", { try await Get.parse(["\(share)/a.log", output]).run() }),
            ("stat", { try await Stat.parse(["\(share)/a.log"]).run() }),
            ("ls", { try await List.parse(["\(share)/dir"]).run() }),
            ("shares", { try await Shares.parse(["smb://user:pass@server"]).run() }),
            ("mget", { try await MGet.parse([share, "*.log", local.path]).run() }),
            ("mput", { try await MPut.parse([local.path, "*.log", share]).run() }),
            ("lock", { try await ByteRangeLock.parse(["\(share)/a.log", "--offset", "0", "--length", "1"]).run() }),
            ("watch", { try await Watch.parse(["\(share)/dir"]).run() }),
            ("watch --reconnect", { try await Watch.parse(["\(share)/dir", "--reconnect"]).run() })
        ]
        for command in commands {
            let transportsBefore = transports.value
            defer { XCTAssertGreaterThan(transports.value, transportsBefore, "\(command.name) did not connect through the injected transport") }
            do {
                try await command.run()
                XCTFail("\(command.name) succeeded against a transport that fails")
            } catch {
                let outcome = cliErrorOutcome(error)
                XCTAssertEqual(outcome, SMBCLIErrorOutcome(code: 5, category: "smb"), "\(command.name): \(error)")
                let object = try XCTUnwrap(
                    try JSONSerialization.jsonObject(with: Data(try errorJSONString(error).utf8)) as? [String: Any]
                )
                XCTAssertEqual(object["exitCode"] as? Int, 5, "\(command.name): \(error)")
                XCTAssertEqual(object["category"] as? String, "smb", "\(command.name): \(error)")
            }
        }
    }

    private func makeLocalDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-139-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try Data("x".utf8).write(to: directory.appendingPathComponent("a.log"))
        return directory
    }
}

/// Connects and sends, then fails the first receive with `error`: a connection that drops before the reply.
private final class ReceiveFailingTransport: SMBTransport, @unchecked Sendable {
    private let error: Error

    init(error: Error) {
        self.error = error
    }

    func connect(host: String, port: UInt16) async throws {}

    func send(_ bytes: [UInt8]) async throws {}

    func receive(maxLength: Int) async throws -> [UInt8] {
        throw error
    }

    func close() {}
}
