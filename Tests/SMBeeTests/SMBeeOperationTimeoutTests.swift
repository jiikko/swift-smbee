import Foundation
import XCTest
@testable import SMBee

final class SMBeeOperationTimeoutTests: XCTestCase, SMBeeTestHelpers {
    func testSMBeeListSharesPassesTimeoutToDefaultTransport() async throws {
        let server = try POSIXLoopbackServer(mode: .acceptAndHold)
        server.start()
        defer { server.close() }

        do {
            _ = try await awaitWithTimeout(seconds: 2, "SMBee.listShares socket timeout") {
                try await SMBee.listShares(
                    host: "127.0.0.1",
                    port: server.port,
                    credential: SMBCredential(username: "user", password: "pass"),
                    timeout: .milliseconds(100)
                )
            }
            XCTFail("listShares unexpectedly succeeded without server response")
        } catch SMBTransportError.timedOut {
        }
    }

    func testOperationDeadlineTimesOut() async throws {
        do {
            _ = try await SMBOperationDeadline.run(timeout: .milliseconds(10)) {
                try await Task.sleep(for: .seconds(5))
                return 1
            }
            XCTFail("operation unexpectedly completed")
        } catch SMBTransportError.timedOut {
        }
    }

    func testOperationDeadlineCancelsTimedOutOperation() async throws {
        let operation = Task {
            try await SMBOperationDeadline.run(timeout: .milliseconds(10)) {
                while true {
                    try await Task.sleep(for: .seconds(5))
                }
                return 1
            }
        }

        do {
            _ = try await operation.value
            XCTFail("operation unexpectedly completed")
        } catch SMBTransportError.timedOut {
        } catch {
            XCTFail("unexpected deadline error: \(error)")
        }
    }

    func testBestEffortCloseTimeoutKeepsTransportOpenWithCleanupTombstone() async throws {
        // This previously asserted that the cleanup deadline itself invalidates the shared
        // transport. Issue 069 keeps the CLOSE correlated and leaves teardown to wire faults/bounds.
        let clock = ManualSMBSleeper()
        let transport = ScriptedBlockingReceiveTransport(inbound: [])
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: transport,
            cleanupTimeout: .seconds(5),
            sessionTime: clock.sessionTime,
            cleanupTimeoutSleeper: { try await clock.sleep(for: $0) }
        )
        let closeTask = Task { await session.bestEffortClose(treeId: 1, fileId: [UInt8](repeating: 1, count: 16)) }
        try await awaitWithTimeout("receive blocked after script") { await transport.waitUntilBlockedAfterScript() }
        try await awaitWithTimeout("CLOSE reached production sent state") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        try await awaitWithTimeout("cleanup timer registered") {
            try await clock.waitUntilCallCount(atLeast: 1, timeout: .seconds(1), sleeper: { try await ManualSMBSleeper().sleep(for: $0) })
        }
        clock.fireNext()
        try await awaitWithTimeout("best-effort CLOSE returned") { await closeTask.value }

        XCTAssertTrue(transport.didBlockAfterScript)
        XCTAssertEqual(transport.closeCount, 0)
        let tombstoneCount = await session.cleanupTombstoneCountForTesting()
        let ledgerCount = await session.cleanupLedgerCountForTesting()
        XCTAssertEqual(tombstoneCount, 1)
        XCTAssertEqual(ledgerCount, 1)
    }

    func testDisconnectInvalidatesTransportWhenTreeDisconnectResponseIsMissing() async {
        let transport = ScriptedBlockingReceiveTransport(inbound: [])
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: transport,
            cleanupTimeout: .milliseconds(25)
        )

        await session.disconnect(treeId: 1)

        XCTAssertTrue(transport.didBlockAfterScript)
        XCTAssertEqual(transport.closeCount, 1)
    }

    func testCloseCreatedHandleTimeoutThrowsWithoutInvalidatingTransport() async throws {
        let clock = ManualSMBSleeper()
        let transport = ScriptedBlockingReceiveTransport(inbound: [])
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: transport,
            cleanupTimeout: .seconds(5),
            sessionTime: clock.sessionTime,
            cleanupTimeoutSleeper: { try await clock.sleep(for: $0) }
        )
        let closeTask = Task {
            try await session.closeCreatedHandle(
                treeId: 1,
                fileId: [UInt8](repeating: 1, count: 16)
            )
        }
        try await awaitWithTimeout("receive blocked after script") { await transport.waitUntilBlockedAfterScript() }
        try await awaitWithTimeout("CLOSE reached production sent state") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        try await awaitWithTimeout("cleanup timer registered") {
            try await clock.waitUntilCallCount(atLeast: 1, timeout: .seconds(1), sleeper: { try await ManualSMBSleeper().sleep(for: $0) })
        }
        clock.fireNext()
        do {
            try await awaitWithTimeout("CLOSE timeout returned") { try await closeTask.value }
            XCTFail("CLOSE unexpectedly completed without a response")
        } catch SMBTransportError.timedOut {
        } catch {
            XCTFail("unexpected CLOSE error: \(error)")
        }

        XCTAssertTrue(transport.didBlockAfterScript)
        XCTAssertEqual(transport.closeCount, 0)
        let tombstoneCount = await session.cleanupTombstoneCountForTesting()
        let ledgerCount = await session.cleanupLedgerCountForTesting()
        XCTAssertEqual(tombstoneCount, 1)
        XCTAssertEqual(ledgerCount, 1)
    }

    func testSMBeeDownloadDirectoryOperationTimeout() async throws {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("smbee-deadline-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: destination) }
        let transport = ScriptedBlockingReceiveTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous)))
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }

        do {
            try await SMBee.downloadDirectory(
                host: "server",
                credential: .anonymous,
                share: "share",
                path: "remote",
                localDirectory: destination,
                operationTimeout: .milliseconds(250)
            )
            XCTFail("recursive download unexpectedly completed")
        } catch SMBTransportError.timedOut {
        }
        XCTAssertTrue(transport.didBlockAfterScript)
        try assertOutboundContainsCreateRequest(transport)
    }

    func testSMBeeCopyDirectoryOperationTimeout() async throws {
        let transport = ScriptedBlockingReceiveTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous)))
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }

        do {
            try await SMBee.copyDirectory(
                host: "server",
                credential: .anonymous,
                share: "share",
                fromPath: "source",
                toPath: "destination",
                operationTimeout: .milliseconds(250)
            )
            XCTFail("recursive copy unexpectedly completed")
        } catch SMBTransportError.timedOut {
        }
        XCTAssertTrue(transport.didBlockAfterScript)
        try assertOutboundContainsCreateRequest(transport)
    }

    func testSMBeeRecursiveDeleteOperationTimeout() async throws {
        let transport = ScriptedBlockingReceiveTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous)))
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }

        do {
            try await SMBee.delete(
                host: "server",
                credential: .anonymous,
                share: "share",
                path: "directory",
                directory: true,
                recursive: true,
                operationTimeout: .milliseconds(250)
            )
            XCTFail("recursive delete unexpectedly completed")
        } catch SMBTransportError.timedOut {
        }
        XCTAssertTrue(transport.didBlockAfterScript)
        try assertOutboundContainsCreateRequest(transport)
    }

    func testSMBeeCredentialProviderUploadOperationTimeout() async throws {
        do {
            try await SMBee.upload(
                host: "server",
                credentialProvider: {
                    try await Task.sleep(for: .seconds(5))
                    return .anonymous
                },
                share: "share",
                path: "file.txt",
                data: [1, 2, 3],
                operationTimeout: .milliseconds(10)
            )
            XCTFail("upload unexpectedly completed")
        } catch SMBTransportError.timedOut {
        }
    }

    func testSMBeeUploadOperationTimeoutDuringIO() async throws {
        let transport = ScriptedBlockingReceiveTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous)))
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }

        do {
            try await SMBee.upload(
                host: "server",
                credential: .anonymous,
                share: "share",
                path: "file.txt",
                data: [1, 2, 3],
                operationTimeout: .milliseconds(250)
            )
            XCTFail("upload unexpectedly completed")
        } catch SMBTransportError.timedOut {
        }
        XCTAssertTrue(transport.didBlockAfterScript)
        try assertOutboundContainsCreateRequest(transport)
    }

    func testSMBeeUploadDirectoryOperationTimeoutDuringFileIO() async throws {
        let localDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("smbee-deadline-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: localDirectory, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: localDirectory.appendingPathComponent("file.txt"))
        defer { try? FileManager.default.removeItem(at: localDirectory) }

        let transport = ScriptedBlockingReceiveTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous)))
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }

        do {
            try await SMBee.uploadDirectory(
                host: "server",
                credential: .anonymous,
                share: "share",
                path: "",
                localDirectory: localDirectory,
                operationTimeout: .milliseconds(250)
            )
            XCTFail("recursive upload unexpectedly completed")
        } catch SMBTransportError.timedOut {
        }
        XCTAssertTrue(transport.didBlockAfterScript)
        try assertOutboundContainsCreateRequest(transport)
    }

    func testSMBeeCredentialProviderReadOperationTimeout() async throws {
        do {
            _ = try await SMBee.read(
                host: "server",
                credentialProvider: {
                    try await Task.sleep(for: .seconds(5))
                    return .anonymous
                },
                share: "share",
                path: "file.txt",
                operationTimeout: .milliseconds(10)
            )
            XCTFail("read unexpectedly completed")
        } catch SMBTransportError.timedOut {
        }
    }

    private func assertOutboundContainsCreateRequest(
        _ transport: ScriptedBlockingReceiveTransport,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let containsCreate = try outboundFrames(transport.outbound, containCommand: SMB2Commands.create)
        let summary = try outboundFrameSummary(transport.outbound)
        XCTAssertTrue(
            containsCreate,
            summary,
            file: file,
            line: line
        )
    }

    private func outboundFrameSummary(_ bytes: [UInt8]) throws -> String {
        try unframed(bytes).map { frame in
            let prefix = frame.prefix(4).map { String(format: "%02x", $0) }.joined()
            let command = (try? SMB2Header.decode(frame).command).map(String.init) ?? "n/a"
            return "\(prefix):\(frame.count):\(command)"
        }.joined(separator: ",")
    }
}
