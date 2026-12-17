@testable import SMBee
import XCTest

/// `SMBClientSession.downloadDirectory` and `uploadDirectory` run on a session the caller holds, and leave it open (issue 126).
final class SMBSessionDirectoryTransferTests: SMBeeTestCase, SMBeeTestHelpers {
    private static let treeId: UInt32 = 0x3344

    func testDownloadDirectoryRunsOnTheCallersSessionAndLeavesItOpen() async throws {
        var responses = try authenticatedTreeResponses(credential: .anonymous)
        for run in 0..<2 {
            let messageId = UInt64(4 + run * 4)
            responses += [
                try smb2CreateResponse(fileId: Array(repeating: 0, count: 15) + [UInt8(run + 1)], messageId: messageId, treeId: Self.treeId),
                try smb2QueryDirectoryResponse(
                    entries: [SMBTestWire.makeDirectoryEntry(name: "a.txt", isDirectory: false, nextOffset: 0)],
                    messageId: messageId + 1,
                    treeId: Self.treeId
                ),
                try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: messageId + 2, treeId: Self.treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: messageId + 3, treeId: Self.treeId)
            ]
        }
        responses += [
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 12, treeId: Self.treeId),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 13, treeId: 0)
        ]
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(responses), credential: .anonymous)
        let connections = LockedCounter()
        let session = try await SMBClient.connect(host: "server", share: "share", credential: .anonymous, makeTransport: {
            connections.increment()
            return transport
        })
        let localDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        for _ in 0..<2 {
            let actions = RecursiveActionRecorder()
            try await awaitWithTimeout(seconds: 10, "session downloadDirectory") {
                try await session.downloadDirectory(path: "remote", localDirectory: localDirectory, dryRun: true, onAction: { actions.append($0) })
            }
            XCTAssertEqual(actions.actions.filter { $0.kind == .download }.map(\.relativePath), ["a.txt"])
        }
        _ = try await session.negotiatedSecurity()
        XCTAssertEqual(connections.value, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: localDirectory.path), "a dry run wrote locally")
        await session.close()
    }

    func testRemovingAFailedAtomicStagingTreeLeavesTheSessionFreeForOtherCalls() async throws {
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.create, messageId: 4, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 5, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 6, treeId: 0)
        ]), credential: .anonymous)
        let session = try await SMBClient.connect(host: "server", share: "share", credential: .anonymous, makeTransport: { transport })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let removalEntered = SMBContinuationCountBarrier()
        let releaseRemoval = DispatchSemaphore(value: 0)
        // Releases a removal still held when the assertion below has failed, so the download can end.
        DispatchQueue.global().asyncAfter(deadline: .now() + 20) { releaseRemoval.signal() }
        let heldRemoval: @Sendable (URL) throws -> Void = { url in
            removalEntered.signal()
            releaseRemoval.wait()
            try FileManager.default.removeItem(at: url)
        }
        let download = Task {
            try await SMBDownloadTestSeams.$removeLocalItem.withValue(heldRemoval) {
                try await session.downloadDirectory(path: "remote", localDirectory: root.appendingPathComponent("downloaded"), atomic: true)
            }
        }
        try await awaitWithTimeout(seconds: 10, "the failed download removes its staging tree") {
            try await removalEntered.waitForCount(1)
        }

        do {
            _ = try await awaitWithTimeout(seconds: 5, "another call on the session while the staging tree is removed") {
                await session.wireSessionForTesting()
            }
        } catch {
            XCTFail("the session's actor was held by the removal of the staging tree: \(error)")
        }
        releaseRemoval.signal()
        do {
            try await download.value
            XCTFail("expected the denied CREATE to fail the download")
        } catch SMBError.accessDenied {
        }
        await session.close()
    }

    func testUploadDirectoryRunsOnTheCallersSession() async throws {
        let localDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: localDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: localDirectory) }
        try Data("x".utf8).write(to: localDirectory.appendingPathComponent("a.txt"))
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 4, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 5, treeId: 0)
        ]), credential: .anonymous)
        let session = try await SMBClient.connect(host: "server", share: "share", credential: .anonymous, makeTransport: { transport })
        let actions = RecursiveActionRecorder()
        // The root path is the share root, so a dry run plans without sending anything.
        try await awaitWithTimeout(seconds: 10, "session uploadDirectory") {
            try await session.uploadDirectory(path: "", localDirectory: localDirectory, dryRun: true, onAction: { actions.append($0) })
        }
        XCTAssertEqual(actions.actions.filter { $0.kind == .upload }.map(\.relativePath), ["a.txt"])
        await session.close()
    }
}
