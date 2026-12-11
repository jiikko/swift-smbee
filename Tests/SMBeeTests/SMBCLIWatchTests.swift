import Foundation
@testable import SMBee
@testable import smbcli
import XCTest

final class SMBCLIWatchTests: SMBeeTestCase, SMBeeTestHelpers {
    /// `watch` ends at `--operation-timeout` while it waits for a change notification.
    func testWatchEndsAtTheOperationTimeout() async throws {
        try await assertWatchEndsAtTheOperationTimeout(extraArguments: [])
    }

    /// `watch --reconnect` ends there too (issue 129: the reconnect branch used to bypass the deadline and wait until interrupted).
    func testWatchWithReconnectEndsAtTheOperationTimeout() async throws {
        try await assertWatchEndsAtTheOperationTimeout(extraArguments: ["--reconnect"])
    }

    /// The server never answers CHANGE_NOTIFY, and the deadline's sleeper returns once the server has seen that request, so
    /// the deadline fires while the watch waits.
    private func assertWatchEndsAtTheOperationTimeout(extraArguments: [String]) async throws {
        let bootstrapResponses = try SMBIssue102WireFixtures.anonymousSessionResponses()
        let sawChangeNotify = SMBCLIWatchFlag()
        let server = try POSIXLoopbackServer(mode: .serveFrames { request in
            let header = try SMB2Header.decode(request)
            switch header.command {
            case SMBNegotiateConstants.commandNegotiate:
                return [bootstrapResponses[0]]
            case SMB2Commands.sessionSetup:
                return [bootstrapResponses[Int(header.messageId)]]
            case SMB2Commands.treeConnect:
                return [bootstrapResponses[3]]
            case SMB2Commands.create:
                return [try Self.createResponse(for: header)]
            case SMB2Commands.changeNotify:
                sawChangeNotify.set()
                return []
            case SMB2Commands.cancel:
                // Like Samba, answer the cancelled CHANGE_NOTIFY (the CANCEL carries its MessageId) with STATUS_CANCELLED.
                return [try SMB2Header(
                    status: SMB2Status.cancelled,
                    command: SMB2Commands.changeNotify,
                    credits: 1,
                    messageId: header.messageId,
                    treeId: header.treeId,
                    sessionId: header.sessionId
                ).encode()]
            case SMB2Commands.close, SMB2Commands.treeDisconnect, SMB2Commands.logoff:
                var response = try SMB2Header(
                    command: header.command, credits: 1, messageId: header.messageId, treeId: header.treeId, sessionId: header.sessionId
                ).encode()
                response.append(contentsOf: header.command == SMB2Commands.close ? [60, 0] + Array(repeating: 0, count: 58) : [4, 0, 0, 0])
                return [response]
            default:
                return []
            }
        })
        server.start()
        defer { server.close() }
        let watch = try Watch.parse([
            "smb://127.0.0.1:\(server.port)/share/dir", "--anonymous", "--operation-timeout", "60"
        ] + extraArguments)
        let sleeper: @Sendable (Duration) async throws -> Void = { _ in
            // No bound of its own: the 30 s awaitWithTimeout around the watch is the hang guard.
            while !sawChangeNotify.value {
                try await Task.sleep(for: .milliseconds(10)) // sleep-ok: poll tick of the condition above
            }
        }

        do {
            try await awaitWithTimeout(seconds: 30, "watch \(extraArguments) under --operation-timeout") {
                try await SMBOperationDeadline.$sleeperForTesting.withValue(sleeper) {
                    try await watch.run()
                }
            }
            XCTFail("expected the operation deadline to end the watch")
        } catch SMBTransportError.timedOut {
        } catch {
            XCTFail("expected SMBTransportError.timedOut, got \(error)")
        }
        XCTAssertTrue(sawChangeNotify.value, "the watch never sent CHANGE_NOTIFY")
    }

    private static func createResponse(for request: SMB2Header) throws -> [UInt8] {
        var response = try SMB2Header(
            command: SMB2Commands.create,
            credits: 1,
            messageId: request.messageId,
            treeId: request.treeId,
            sessionId: request.sessionId
        ).encode()
        response.append(contentsOf: Array(repeating: 0, count: 88))
        writeUInt16LE(89, to: &response, at: 64)
        response.replaceSubrange(128..<144, with: Array(repeating: 0x55, count: 16))
        return response
    }
}

private final class SMBCLIWatchFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false

    var value: Bool { lock.withLock { storage } }

    func set() { lock.withLock { storage = true } }
}
