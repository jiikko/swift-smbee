import ArgumentParser
import Foundation
@testable import SMBee
@testable import smbcli
import XCTest

/// The lines smbcli asks to show a person at a terminal while it waits (issue 229). Whether they reach stderr is
/// `SMBCLIStandardError.writeWaitingNotice`'s check (SMBCLIStandardErrorTests); these runs read the notices a command asks for.
final class SMBCLIWaitingNoticeTests: SMBeeTestCase, SMBeeTestHelpers {
    private static let fileId: [UInt8] = Array(0..<16)
    private static let treeId: UInt32 = 0x3344

    func testLockTellsWhatItWaitsForAndHoldsAndWhenItReleases() async throws {
        let notices = try await runLock(["--wait", "--hold-seconds", "0.001"])

        XCTAssertEqual(notices, [
            "Waiting for the lock on share/a.txt (offset 0, length 10)...",
            "Holding the lock for 0.001s; Ctrl-C releases it.",
            "Released the lock."
        ])
    }

    func testLockThatNeitherWaitsNorHoldsOrPrintsJSONAsksForNoNotice() async throws {
        let plain = try await runLock([])
        let json = try await runLock(["--wait", "--hold-seconds", "0.001", "--json"])

        XCTAssertEqual(plain, [])
        XCTAssertEqual(json, [])
    }

    func testWatchTellsHowToStopUnlessItPrintsJSON() async throws {
        let text = try await runWatch([])
        let json = try await runWatch(["--json"])

        XCTAssertEqual(text, ["Watching share/dir for changes; Ctrl-C stops."])
        XCTAssertEqual(json, [])
    }

    private func runLock(_ options: [String]) async throws -> [String] {
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: Self.fileId, messageId: 4, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.lock, messageId: 5, treeId: Self.treeId) + [4, 0, 0, 0],
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.lock, messageId: 6, treeId: Self.treeId) + [4, 0, 0, 0],
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]), credential: SMBCredential(username: "user", password: "pass"))
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }
        return try await recordingNotices {
            try await ByteRangeLock.parse(
                ["smb://user:pass@server/share/a.txt", "--offset", "0", "--length", "10"] + options
            ).run()
        }
    }

    /// The watch fails to connect: its notice comes before the connection.
    private func runWatch(_ options: [String]) async throws -> [String] {
        SMBTransportTestOverride.factory = {
            FailingConnectTransport(failure: SMBTransportError.connectFailed(SMBConnectFailure(reason: .refused)))
        }
        defer { SMBTransportTestOverride.factory = nil }
        return try await recordingNotices {
            do {
                try await Watch.parse(["smb://user:pass@server/share/dir"] + options).run()
                XCTFail("watch connected through a transport that refuses")
            } catch {}
        }
    }

    private func recordingNotices(_ body: () async throws -> Void) async throws -> [String] {
        let notices = SMBTraceLogCapture()
        SMBCLIWaitingNoticeTestOverride.sink = { notices.append($0) }
        defer { SMBCLIWaitingNoticeTestOverride.sink = nil }
        try await body()
        return notices.messages
    }
}
