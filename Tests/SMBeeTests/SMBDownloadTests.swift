import Foundation
import XCTest
@testable import SMBee

final class SMBDownloadTests: SMBeeTestCase, SMBeeTestHelpers {
    func testTransferVerificationLocalSHA256MatchesEmptyAndKnownVectors() throws {
        let dir = FileManager.default.temporaryDirectory
        let empty = dir.appendingPathComponent("smbee-empty-\(UUID().uuidString)")
        try Data().write(to: empty)
        defer { try? FileManager.default.removeItem(at: empty) }
        // SHA-256("") NIST vector.
        XCTAssertEqual(
            try SMBTransferVerification.localSHA256Hex(fileURL: empty),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )

        // Multi-MiB file to exercise the streaming read loop (>1 chunk).
        let big = dir.appendingPathComponent("smbee-big-\(UUID().uuidString)")
        try Data(repeating: 0x5a, count: 3 * 1024 * 1024 + 7).write(to: big)
        defer { try? FileManager.default.removeItem(at: big) }
        XCTAssertEqual(try SMBTransferVerification.localSHA256Hex(fileURL: big).count, 64)
    }

    func testDownloadTemporaryFilesAreUniqueAndCleanable() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try makeSMBDownloadTemporaryFile(in: directory)
        let second = try makeSMBDownloadTemporaryFile(in: directory)
        XCTAssertNotEqual(first.url, second.url)
        try first.handle.close()
        try second.handle.close()
        try FileManager.default.removeItem(at: first.url)
        try FileManager.default.removeItem(at: second.url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.url.path))
    }

    func testSiblingNamesKeepTheDestinationNameOnlyWhileTheyFitTheFileNameLimit() {
        let backup = "smbee-backup-\(UUID().uuidString)"
        let temporary = "smbee-\(UUID().uuidString).tmp"
        XCTAssertEqual(smbSiblingItemName(of: String(repeating: "a", count: 204), generated: backup).utf8.count, 255)
        XCTAssertEqual(smbSiblingItemName(of: String(repeating: "a", count: 205), generated: backup), ".\(backup)")
        XCTAssertEqual(smbSiblingItemName(of: String(repeating: "a", count: 207), generated: temporary).utf8.count, 255)
        XCTAssertEqual(smbSiblingItemName(of: String(repeating: "a", count: 208), generated: temporary), ".\(temporary)")
        // 68 × "が" is 204 bytes composed and 408 decomposed: HFS+ stores the longer form.
        XCTAssertEqual(smbSiblingItemName(of: String(repeating: "\u{304C}", count: 68), generated: backup), ".\(backup)")
        XCTAssertEqual(
            smbSiblingItemName(of: String(repeating: "\u{3042}", count: 68), generated: backup),
            ".\(String(repeating: "\u{3042}", count: 68)).\(backup)"
        )
    }

    func testADestinationNameNearTheLimitStillDownloadsAndKeepsTheOldContentsWhenTheInstallFails() throws {
        let directory = try makeScratchDirectory()
        let destination = directory.appendingPathComponent(String(repeating: "n", count: 250))
        try Data("old".utf8).write(to: destination)
        let temporary = try makeSMBDownloadTemporaryFile(in: directory, besideDestinationNamed: destination.lastPathComponent)
        try temporary.handle.write(contentsOf: Data("new".utf8))
        try temporary.handle.close()
        XCTAssertTrue(temporary.url.lastPathComponent.hasPrefix(".smbee-"), temporary.url.lastPathComponent)
        let cleanup = SMBLocalCleanup { _, _ in }
        var moves = 0

        XCTAssertThrowsError(
            try smbReplaceItemByMoving(at: destination, with: temporary.url, fileManager: .default, cleanup: cleanup) { from, to in
                moves += 1
                guard moves != 2 else { throw CocoaError(.fileWriteOutOfSpace) }
                try FileManager.default.moveItem(at: from, to: to)
            }
        )
        XCTAssertEqual(moves, 3, "moved aside, failed to install, moved back")
        XCTAssertEqual(try Data(contentsOf: destination), Data("old".utf8))

        try smbReplaceItemByMoving(at: destination, with: temporary.url, fileManager: .default, cleanup: cleanup) {
            try FileManager.default.moveItem(at: $0, to: $1)
        }
        XCTAssertEqual(try Data(contentsOf: destination), Data("new".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [destination.lastPathComponent])
    }

    func testAOneShotDownloadToADestinationNameNearTheLimitSucceeds() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344, size: 5),
            smb2ReadResponse(Array("hello".utf8), messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]))
        let directory = try makeScratchDirectory()
        let name = String(repeating: "n", count: 250)
        let destination = directory.appendingPathComponent(name)

        try await SMBClient.download(
            host: "server",
            share: "share",
            path: "remote.txt",
            localFile: destination,
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: { transport }
        )

        XCTAssertEqual(try Data(contentsOf: destination), Data("hello".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [name])
    }

    func testReplacementBackupNameIsUniquePerCallAndNamesTheDestination() {
        let destination = URL(fileURLWithPath: "/tmp/smbee-dir/report.txt")
        let first = smbReplacementBackupURL(for: destination)
        let second = smbReplacementBackupURL(for: destination)
        XCTAssertNotEqual(first, second)
        for backup in [first, second] {
            XCTAssertEqual(backup.deletingLastPathComponent().path, "/tmp/smbee-dir")
            XCTAssertTrue(backup.lastPathComponent.hasPrefix(".report.txt.smbee-backup-"), backup.lastPathComponent)
            XCTAssertNotNil(UUID(uuidString: String(backup.lastPathComponent.dropFirst(".report.txt.smbee-backup-".count))))
        }
    }

    func testReplacingFilesInOneDirectoryAtTheSameTimeLeavesEveryNewContentAndNoBackup() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let count = 16
        for index in 0..<count {
            try Data("old-\(index)".utf8).write(to: directory.appendingPathComponent("file-\(index)"))
            try Data("new-\(index)".utf8).write(to: directory.appendingPathComponent("incoming-\(index)"))
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<count {
                group.addTask {
                    try smbReplaceItem(
                        at: directory.appendingPathComponent("file-\(index)"),
                        with: directory.appendingPathComponent("incoming-\(index)"),
                        fileManager: FileManager(),
                        cleanup: SMBLocalCleanup { _, _ in }
                    )
                }
            }
            try await group.waitForAll()
        }
        for index in 0..<count {
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("file-\(index)")), Data("new-\(index)".utf8))
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(names.filter { $0.contains("smbee-backup") }, [])
        XCTAssertEqual(names.count, count)
    }

    func testDownloadTemporaryFileHonorsUmaskLikeFileManagerCreateFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let previousMask = umask(0o022)
        defer { umask(previousMask) }

        let temporary = try makeSMBDownloadTemporaryFile(in: directory)
        try temporary.handle.close()
        let reference = directory.appendingPathComponent("reference")
        XCTAssertTrue(FileManager.default.createFile(atPath: reference.path, contents: nil))

        let mode = { (url: URL) throws -> Int in
            let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]
            return try XCTUnwrap(permissions as? Int)
        }
        XCTAssertEqual(try mode(temporary.url), 0o644)
        XCTAssertEqual(try mode(temporary.url), try mode(reference))
    }

    func testDownloadRejectsExistingDestinationWhenOverwriteIsFalse() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = directory.appendingPathComponent("download.txt")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("existing".utf8).write(to: destination)
        defer { try? FileManager.default.removeItem(at: directory) }

        do {
            try await SMBClient.download(
                host: "server",
                share: "share",
                path: "remote.txt",
                localFile: destination,
                overwrite: false,
                credential: SMBCredential(username: "user", password: "pass")
            )
            XCTFail("expected local destination error")
        } catch SMBCodecError.localDestination(.alreadyExists) {
            XCTAssertEqual(try Data(contentsOf: destination), Data("existing".utf8))
        } catch {
            XCTFail("expected local destination error, got \(error)")
        }
    }

    /// A destination another process creates during the transfer is kept without `overwrite`: the one-shot and the session
    /// download both fail with the error of the check before the transfer and remove their temporary file (issue 160).
    func testDownloadWithoutOverwriteKeepsADestinationCreatedDuringTheTransfer() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileId = hexBytes("00112233445566778899aabbccddeeff")

        let oneShotDestination = directory.appendingPathComponent("one-shot.txt")
        let oneShotTransport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344, size: 5),
            smb2ReadResponse(Array("hello".utf8), messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]))
        SMBTransportTestOverride.factory = { oneShotTransport }
        defer { SMBTransportTestOverride.factory = nil }
        try await assertKeepsDestinationCreatedBeforeInstall(oneShotDestination, entry: "one-shot") {
            try await SMBClient.download(
                host: "server",
                share: "share",
                path: "remote.txt",
                localFile: oneShotDestination,
                overwrite: false,
                credential: SMBCredential(username: "user", password: "pass")
            )
        }

        let sessionDestination = directory.appendingPathComponent("session.txt")
        let sessionTransport = InMemoryTransport(inbound: try framed([
            smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344, size: 5),
            smb2ReadResponse(Array("hello".utf8), messageId: 1, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ]), mode: .eofWhenDrained)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(sessionTransport),
            signingKey: testSessionSigningKey
        )
        let client = SMBClientSession(session: session, treeId: 0x3344)
        try await assertKeepsDestinationCreatedBeforeInstall(sessionDestination, entry: "session") {
            try await client.download(path: "remote.txt", localFile: sessionDestination, overwrite: false)
        }

        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), ["one-shot.txt", "session.txt"],
            "no temporary file is left"
        )
    }

    private func assertKeepsDestinationCreatedBeforeInstall(
        _ destination: URL,
        entry: String,
        download: @Sendable () async throws -> Void
    ) async throws {
        do {
            try await SMBDownloadTestSeams.$beforeDestinationInstall.withValue({
                try Data("created meanwhile".utf8).write(to: destination)
            }, operation: download)
            XCTFail("\(entry): the download replaced a destination created during the transfer")
        } catch SMBCodecError.localDestination(.alreadyExists) {
        } catch {
            XCTFail("\(entry): expected the local destination error, got \(error)")
        }
        XCTAssertEqual(try Data(contentsOf: destination), Data("created meanwhile".utf8), entry)
    }

    /// `smbcli` exits a few seconds after Ctrl-C whether or not the error path's removal ran (issue 173), so cancelling a
    /// download removes its temporary file inside `cancel()`, before the cancelled task gets to its catch.
    func testCancellingADownloadDuringTheStreamRemovesItsTemporaryFileInsideCancel() async throws {
        for run in try await cancelBothDownloads(at: .afterFirstChunk) {
            XCTAssertThrowsError(try run.result.get(), "\(run.entry): the cancelled download throws")
            XCTAssertEqual(run.listings.first?.count, 1, "\(run.entry): the temporary file exists before cancel")
            XCTAssertEqual(run.listings.last, [], "\(run.entry): cancel() removed the temporary file")
            XCTAssertEqual(run.finalListing, [], run.entry)
        }
    }

    func testCancellingADownloadBeforeTheInstallRemovesItsTemporaryFileAndKeepsTheDestinationAbsent() async throws {
        for run in try await cancelBothDownloads(at: .beforeInstall) {
            XCTAssertThrowsError(try run.result.get(), run.entry) { XCTAssertTrue($0 is CancellationError, "\(run.entry): \($0)") }
            XCTAssertEqual(run.listings.first?.count, 1, "\(run.entry): the temporary file exists before cancel")
            XCTAssertEqual(run.listings.last, [], "\(run.entry): cancel() removed the temporary file")
            XCTAssertEqual(run.finalListing, [], run.entry)
        }
    }

    /// Linux's install moves the destination aside before moving the temporary file in, so a cancellation that removed the
    /// temporary file then could lose the destination: once the install began, the download finishes.
    func testCancellingADownloadAfterTheInstallBeganLeavesTheDownloadedFile() async throws {
        for run in try await cancelBothDownloads(at: .afterInstallBegins) {
            XCTAssertNoThrow(try run.result.get(), run.entry)
            XCTAssertEqual(run.listings.first?.count, 1, "\(run.entry): the temporary file exists before cancel")
            XCTAssertEqual(run.listings.last?.count, 1, "\(run.entry): cancel() kept the temporary file being installed")
            XCTAssertEqual(run.finalListing, [run.destination.lastPathComponent], run.entry)
            XCTAssertEqual(try Data(contentsOf: run.destination), Data("hello".utf8), run.entry)
        }
    }

    private enum DownloadCancelPoint {
        case afterFirstChunk
        case beforeInstall
        case afterInstallBegins
    }

    private struct CancelledDownload {
        let entry: String
        let destination: URL
        let result: Result<Void, Error>
        let listings: [[String]]
        let finalListing: [String]
    }

    /// Downloads a 5-byte file through the one-shot and the session entry, each into its own directory, and cancels the
    /// download's task at `point`, listing the directory right before and right after `cancel()` returns.
    private func cancelBothDownloads(
        at point: DownloadCancelPoint,
        sessionWarningHandler: SMBWarningHandler? = nil
    ) async throws -> [CancelledDownload] {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let oneShotTransport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344, size: 5),
            smb2ReadResponse(Array("hello".utf8), messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]))
        SMBTransportTestOverride.factory = { oneShotTransport }
        defer { SMBTransportTestOverride.factory = nil }
        let oneShot = try await cancelDownload(entry: "one-shot", at: point) { destination in
            try await SMBClient.download(
                host: "server",
                share: "share",
                path: "remote.txt",
                localFile: destination,
                credential: SMBCredential(username: "user", password: "pass")
            )
        }

        let sessionTransport = InMemoryTransport(inbound: try framed([
            smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344, size: 5),
            smb2ReadResponse(Array("hello".utf8), messageId: 1, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ]), mode: .eofWhenDrained)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(sessionTransport),
            signingKey: testSessionSigningKey,
            warningHandler: sessionWarningHandler
        )
        let client = SMBClientSession(session: session, treeId: 0x3344)
        let sessionRun = try await cancelDownload(entry: "session", at: point) { destination in
            try await client.download(path: "remote.txt", localFile: destination)
        }
        return [oneShot, sessionRun]
    }

    private func cancelDownload(
        entry: String,
        at point: DownloadCancelPoint,
        download: @escaping @Sendable (URL) async throws -> Void
    ) async throws -> CancelledDownload {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("smbee-\(entry).txt")
        let listings = DirectoryListingRecorder()
        let target = CancellationTarget()
        // The READ loop may run in a child task, so the seam cancels the download's own task, not the current one.
        let cancelAndList: @Sendable () -> Void = {
            listings.record((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? ["<unreadable>"])
            target.cancel()
            listings.record((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? ["<unreadable>"])
        }
        let (started, start) = AsyncStream<Void>.makeStream()
        let task = Task {
            for await _ in started { break }
            switch point {
            case .afterFirstChunk:
                let afterChunk: @Sendable (UInt64) -> Void = { _ in cancelAndList() }
                try await SMBDownloadTestSeams.$afterStreamProgressEmittedForTesting.withValue(afterChunk) {
                    try await download(destination)
                }
            case .beforeInstall:
                let beforeInstall: @Sendable () async throws -> Void = { cancelAndList() }
                try await SMBDownloadTestSeams.$beforeDestinationInstall.withValue(beforeInstall) {
                    try await download(destination)
                }
            case .afterInstallBegins:
                try await SMBDownloadTestSeams.$afterDestinationInstallBegins.withValue(cancelAndList) {
                    try await download(destination)
                }
            }
        }
        target.set(task)
        start.yield()
        start.finish()
        let result = await task.result
        let recorded = listings.listings
        XCTAssertEqual(recorded.count, 2, "\(entry): the seam ran once")
        return CancelledDownload(
            entry: entry,
            destination: destination,
            result: result,
            listings: recorded,
            finalListing: try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        )
    }

    func testDownloadResumeAppendsFromExistingLocalSize() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = directory.appendingPathComponent("download.txt")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("hello ".utf8).write(to: destination)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        // The prefix check and the append share one connection (issue 125).
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344, size: 11),
            smb2ReadResponse(Array("hello ".utf8), messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2CreateResponse(fileId: fileId, messageId: 7, treeId: 0x3344, size: 11),
            smb2ReadResponse(Array("world".utf8), messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 9, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 10, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 11, treeId: 0)
        ]))
        let factory = TransportFactorySequence([transport])
        SMBTransportTestOverride.factory = { factory.make() }
        defer { SMBTransportTestOverride.factory = nil }

        let progress = TransferProgressCollector()
        try await SMBee.download(
            host: "server",
            credential: SMBCredential(username: "user", password: "pass"),
            share: "share",
            path: "remote.txt",
            localFile: destination,
            overwrite: false,
            resume: true,
            onProgress: progress.append
        )

        XCTAssertEqual(try Data(contentsOf: destination), Data("hello world".utf8))
        XCTAssertEqual(factory.makeCount, 1)
        // A resumed download counts this transfer: the bytes after the local prefix (issue 308).
        XCTAssertEqual(progress.snapshots.last?.bytesTransferred, 5)
        XCTAssertEqual(progress.snapshots.last?.totalBytes, 5)
    }

    /// A local file whose start differs from the remote file is not appended to, and the session still ends cleanly.
    func testDownloadResumeRefusesALocalFileWhoseStartDiffers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = directory.appendingPathComponent("download.txt")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("HELLO ".utf8).write(to: destination)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344, size: 11),
            smb2ReadResponse(Array("hello ".utf8), messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]))
        let factory = TransportFactorySequence([transport])
        SMBTransportTestOverride.factory = { factory.make() }
        defer { SMBTransportTestOverride.factory = nil }

        do {
            try await SMBee.download(
                host: "server",
                credential: SMBCredential(username: "user", password: "pass"),
                share: "share",
                path: "remote.txt",
                localFile: destination,
                overwrite: false,
                resume: true
            )
            XCTFail("expected the prefix mismatch")
        } catch SMBCodecError.localDestination(.resumeMismatch) {
        }
        XCTAssertEqual(try Data(contentsOf: destination), Data("HELLO ".utf8))
        XCTAssertEqual(try unframed(transport.outbound).filter { try SMB2Header.decode($0).command == SMB2Commands.create }.count, 1)
        XCTAssertTrue(try outboundFrames(transport, containCommand: SMB2Commands.logoff), "a mismatch leaves the session usable")
    }

    /// A local file longer than the remote one is a resume mismatch, also when its first 64 KiB match the remote file
    /// (issue 303 G6B-10): it used to be the refusal of a read range the caller never passed.
    func testDownloadResumeRefusesALocalFileLongerThanTheRemoteOneWhoseStartMatches() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = directory.appendingPathComponent("download.bin")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let remote = [UInt8](repeating: 0x61, count: 64 * 1024)
        let local = Data(remote + Array("appended".utf8))
        try local.write(to: destination)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let remoteSize = UInt64(remote.count)
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344, size: remoteSize),
            smb2ReadResponse(remote, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2CreateResponse(fileId: fileId, messageId: 7, treeId: 0x3344, size: remoteSize),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 9, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 10, treeId: 0)
        ]))
        let factory = TransportFactorySequence([transport])
        SMBTransportTestOverride.factory = { factory.make() }
        defer { SMBTransportTestOverride.factory = nil }

        do {
            try await SMBee.download(
                host: "server",
                credential: SMBCredential(username: "user", password: "pass"),
                share: "share",
                path: "remote.bin",
                localFile: destination,
                overwrite: false,
                resume: true
            )
            XCTFail("expected the resume mismatch")
        } catch SMBCodecError.localDestination(.resumeMismatch) {
        }
        XCTAssertEqual(try Data(contentsOf: destination), local)
        XCTAssertTrue(try outboundFrames(transport, containCommand: SMB2Commands.logoff), "a mismatch leaves the session usable")
    }

    /// A removal that fails and leaves the file is reported once, by the part SMBee generated (issue 253).
    func testADownloadThatCannotRemoveItsTemporaryFileWarnsOnceNamingOnlyTheGeneratedName() async throws {
        let recorder = WarningRecorder()
        let runs = try await SMBDownloadTestSeams.$removeLocalItem.withValue(Self.failingRemoval) {
            try await SMBClient.withWarningHandler(recorder.record) {
                try await downloadBoth(failingTheRead: true, sessionWarningHandler: recorder.record)
            }
        }
        for run in runs {
            XCTAssertThrowsError(try run.result.get(), run.entry)
            XCTAssertEqual(run.finalListing.count, 1, "\(run.entry): the temporary file is still there")
            let generated = try XCTUnwrap(run.finalListing.first.flatMap(Self.generatedName), run.entry)
            let messages = recorder.warnings.filter { $0.reason == "local_cleanup_failed" && $0.message.contains(generated) }
                .map(\.message)
            XCTAssertEqual(messages.count, 1, "\(run.entry): \(messages)")
            XCTAssertTrue(messages.first?.hasSuffix(" item=\(generated) error=NSCocoaErrorDomain:513") == true, "\(messages)")
            let start = run.entry == "session" ? "local_cleanup_failed session=" : "local_cleanup_failed item="
            XCTAssertTrue(messages.first?.hasPrefix(start) == true, "\(run.entry): \(messages)")
        }
        XCTAssertEqual(recorder.warnings.filter { $0.reason == "local_cleanup_failed" }.count, runs.count, "\(recorder.warnings)")
    }

    func testASuccessfulDownloadRemovesNothingAndWarnsNothing() async throws {
        let recorder = WarningRecorder()
        let removals = DirectoryListingRecorder()
        let removeAndRecord: @Sendable (URL) throws -> Void = { url in
            removals.record([url.lastPathComponent])
            try FileManager.default.removeItem(at: url)
        }
        let runs = try await SMBDownloadTestSeams.$removeLocalItem.withValue(removeAndRecord) {
            try await SMBClient.withWarningHandler(recorder.record) {
                try await downloadBoth(failingTheRead: false, sessionWarningHandler: recorder.record)
            }
        }
        for run in runs {
            XCTAssertNoThrow(try run.result.get(), run.entry)
            XCTAssertEqual(run.finalListing, ["smbee-\(run.entry).txt"], run.entry)
        }
        XCTAssertEqual(removals.listings, [], "the install moved the temporary file away")
        XCTAssertEqual(recorder.warnings, [])
    }

    /// The error path tries once more after the cancellation's removal failed, and warns once about the file.
    func testACancelledDownloadThatCannotRemoveItsTemporaryFileWarnsOnce() async throws {
        let recorder = WarningRecorder()
        let runs = try await SMBDownloadTestSeams.$removeLocalItem.withValue(Self.failingRemoval) {
            try await SMBClient.withWarningHandler(recorder.record) {
                try await cancelBothDownloads(at: .afterFirstChunk, sessionWarningHandler: recorder.record)
            }
        }
        for run in runs {
            XCTAssertThrowsError(try run.result.get(), run.entry)
            XCTAssertEqual(run.finalListing.count, 1, "\(run.entry): the temporary file is still there")
            let generated = try XCTUnwrap(run.finalListing.first.flatMap(Self.generatedName), run.entry)
            let messages = recorder.warnings.filter { $0.reason == "local_cleanup_failed" && $0.message.contains(generated) }
            XCTAssertEqual(messages.count, 1, "\(run.entry): \(recorder.warnings)")
        }
    }

    /// A file system may refuse to remove a file that is still open, as it is when the cancellation runs; the error path
    /// removes it after the close.
    func testTheErrorPathRemovesATemporaryFileThatTheCancellationCouldNot() async throws {
        let recorder = WarningRecorder()
        let attempts = DirectoryListingRecorder()
        let runs = try await SMBDownloadTestSeams.$removeLocalItem.withValue(Self.refusingOpenFiles(recordingIn: attempts)) {
            try await SMBClient.withWarningHandler(recorder.record) {
                try await cancelBothDownloads(at: .afterFirstChunk, sessionWarningHandler: recorder.record)
            }
        }
        for run in runs {
            XCTAssertThrowsError(try run.result.get(), run.entry)
            XCTAssertEqual(run.finalListing, [], run.entry)
        }
        XCTAssertEqual(attempts.listings.map(\.count), [2, 2], "each run tried twice: at the cancellation, then after the close")
        XCTAssertEqual(recorder.warnings, [])
    }

    /// A cancellation whose removal the file system refused, right before the install, must still stop the download and
    /// not install it; the error path then removes the file.
    func testADownloadCancelledBeforeTheInstallWhoseRemovalWasRefusedDoesNotInstall() async throws {
        let recorder = WarningRecorder()
        let attempts = DirectoryListingRecorder()
        let runs = try await SMBDownloadTestSeams.$removeLocalItem.withValue(Self.refusingTheFirstRemoval(recordingIn: attempts)) {
            try await SMBClient.withWarningHandler(recorder.record) {
                try await cancelBothDownloads(at: .beforeInstall, sessionWarningHandler: recorder.record)
            }
        }
        for run in runs {
            XCTAssertThrowsError(try run.result.get(), run.entry) { XCTAssertTrue($0 is CancellationError, "\(run.entry): \($0)") }
            XCTAssertEqual(run.finalListing, [], run.entry)
        }
        XCTAssertEqual(attempts.listings.map(\.count), [2, 2], "each run tried twice: at the cancellation, then on the error path")
        XCTAssertEqual(recorder.warnings, [])
    }

    /// A one-shot call's cleanup reports to the handler in scope where the call started, whichever task it reports from.
    func testAOneShotCleanupReportsToTheHandlerInScopeWhereItWasMade() async throws {
        let recorder = WarningRecorder()
        let cleanup = await SMBClient.withWarningHandler(recorder.record) { SMBLocalCleanup.withoutSession() }

        cleanup.report(.localCleanupFailed, item: URL(fileURLWithPath: "/d/.smbee-a.tmp"), error: CocoaError(.fileWriteNoPermission))

        XCTAssertEqual(recorder.warnings, [
            SMBWarning(reason: "local_cleanup_failed", message: "local_cleanup_failed item=smbee-a.tmp error=NSCocoaErrorDomain:513")
        ])
    }

    func testAReplacementWhoseRestoreFailsThrowsTheMoveErrorAndWarnsWhereThePreviousContentsAre() throws {
        let directory = try makeScratchDirectory()
        let destination = directory.appendingPathComponent("report.txt")
        let source = directory.appendingPathComponent("incoming")
        try Data("old".utf8).write(to: destination)
        try Data("new".utf8).write(to: source)
        let recorder = WarningRecorder()
        let cleanup = SMBLocalCleanup { recorder.record(SMBWarning(reason: $0.rawValue, message: $1)) }
        var moves = 0

        XCTAssertThrowsError(
            try smbReplaceItemByMoving(at: destination, with: source, fileManager: .default, cleanup: cleanup) { from, to in
                moves += 1
                guard moves == 1 else { throw CocoaError(moves == 2 ? .fileWriteOutOfSpace : .fileWriteNoPermission) }
                try FileManager.default.moveItem(at: from, to: to)
            }
        ) { XCTAssertEqual(($0 as NSError).code, CocoaError.fileWriteOutOfSpace.rawValue, "the first move's error") }

        XCTAssertEqual(moves, 3)
        let backups = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.contains("smbee-backup-") }
        XCTAssertEqual(backups.count, 1)
        let backup = try XCTUnwrap(backups.first)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(backup)), Data("old".utf8))
        let generated = try XCTUnwrap(Self.generatedName(backup))
        XCTAssertEqual(recorder.warnings, [
            SMBWarning(reason: "local_restore_failed", message: "item=\(generated) error=NSCocoaErrorDomain:513")
        ])
    }

    func testAReplacementThatCannotRemoveTheBackupWarnsNamingTheBackup() throws {
        let directory = try makeScratchDirectory()
        let destination = directory.appendingPathComponent("report.txt")
        let source = directory.appendingPathComponent("incoming")
        try Data("old".utf8).write(to: destination)
        try Data("new".utf8).write(to: source)
        let recorder = WarningRecorder()
        let cleanup = SMBDownloadTestSeams.$removeLocalItem.withValue(Self.failingRemoval) {
            SMBLocalCleanup { recorder.record(SMBWarning(reason: $0.rawValue, message: $1)) }
        }

        try smbReplaceItemByMoving(at: destination, with: source, fileManager: .default, cleanup: cleanup) {
            try FileManager.default.moveItem(at: $0, to: $1)
        }

        XCTAssertEqual(try Data(contentsOf: destination), Data("new".utf8))
        let backups = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.contains("smbee-backup-") }
        let generated = try XCTUnwrap(backups.first.flatMap(Self.generatedName))
        XCTAssertEqual(recorder.warnings, [
            SMBWarning(reason: "local_cleanup_failed", message: "item=\(generated) error=NSCocoaErrorDomain:513")
        ])
    }

    /// Through the install, which on Linux replaces by moving the destination aside.
    func testAnOverwritingInstallThatCannotRemoveTheBackupWarnsOnLinux() throws {
        #if canImport(Darwin)
        throw XCTSkip("replaceItemAt makes no backup of SMBee's")
        #else
        let directory = try makeScratchDirectory()
        let destination = directory.appendingPathComponent("report.txt")
        let downloaded = directory.appendingPathComponent(".smbee-\(UUID().uuidString).part")
        try Data("old".utf8).write(to: destination)
        try Data("new".utf8).write(to: downloaded)
        let recorder = WarningRecorder()
        let cleanup = SMBDownloadTestSeams.$removeLocalItem.withValue(Self.failingRemoval) {
            SMBLocalCleanup { recorder.record(SMBWarning(reason: $0.rawValue, message: $1)) }
        }

        try smbInstallDownloadedItem(downloaded, at: destination, overwrite: true, fileManager: .default, cleanup: cleanup)

        XCTAssertEqual(try Data(contentsOf: destination), Data("new".utf8))
        XCTAssertEqual(recorder.warnings.map(\.reason), ["local_cleanup_failed"])
        #endif
    }

    /// On every platform: Linux through the move aside, Darwin through `replaceItemAt` (measured there, not promised by
    /// SMBee's contract).
    func testAnOverwritingInstallKeepsTheRestrictedPermissionsOfTheFileItReplaces() throws {
        let directory = try makeScratchDirectory()
        let destination = directory.appendingPathComponent("report.txt")
        let downloaded = directory.appendingPathComponent(".smbee-\(UUID().uuidString).part")
        try Data("old".utf8).write(to: destination)
        try Data("new".utf8).write(to: downloaded)
        try Self.setMode(destination, 0o600)
        try Self.setMode(downloaded, 0o644)

        try smbInstallDownloadedItem(
            downloaded, at: destination, overwrite: true, fileManager: .default, cleanup: SMBLocalCleanup { _, _ in }
        )

        XCTAssertEqual(try Data(contentsOf: destination), Data("new".utf8))
        XCTAssertEqual(try Self.mode(destination), 0o600)
    }

    func testAReplacementByMovingGivesTheDownloadOnlyTheReadWriteExecuteBits() throws {
        let directory = try makeScratchDirectory()
        let destination = directory.appendingPathComponent("tool")
        let source = directory.appendingPathComponent(".smbee-\(UUID().uuidString).part")
        try Data("old".utf8).write(to: destination)
        try Data("new".utf8).write(to: source)
        try Self.setMode(destination, 0o4750)
        try Self.setMode(source, 0o644)

        try smbReplaceItemByMoving(at: destination, with: source, fileManager: .default, cleanup: SMBLocalCleanup { _, _ in }) {
            try FileManager.default.moveItem(at: $0, to: $1)
        }

        XCTAssertEqual(try Data(contentsOf: destination), Data("new".utf8))
        XCTAssertEqual(try Self.mode(destination), 0o750, "no setuid on downloaded content")
    }

    func testAReplacementByMovingKeepsTheDownloadsOwnModeWhenTheKindsDiffer() throws {
        let directory = try makeScratchDirectory()
        let destination = directory.appendingPathComponent("tree")
        let staging = directory.appendingPathComponent(".tree.smbee-\(UUID().uuidString).tmp")
        try Data("old".utf8).write(to: destination)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        try Self.setMode(destination, 0o600)
        try Self.setMode(staging, 0o755)

        try smbReplaceItemByMoving(at: destination, with: staging, fileManager: .default, cleanup: SMBLocalCleanup { _, _ in }) {
            try FileManager.default.moveItem(at: $0, to: $1)
        }

        XCTAssertEqual(try Self.mode(destination), 0o755, "a file's 0600 would take the directory's search permission")
    }

    /// The mode is given after the move in: a staging directory given 0500 before it could not have its staged tree removed
    /// when the move fails.
    func testAFailedDirectoryReplacementLeavesTheStagingDirectoryWritable() throws {
        let directory = try makeScratchDirectory()
        let destination = directory.appendingPathComponent("tree")
        let staging = directory.appendingPathComponent(".tree.smbee-\(UUID().uuidString).tmp")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        try Data("staged".utf8).write(to: staging.appendingPathComponent("file"))
        try Self.setMode(destination, 0o500)
        try Self.setMode(staging, 0o755)
        addTeardownBlock { try? Self.setMode(destination, 0o700) }
        var moves = 0

        XCTAssertThrowsError(
            try smbReplaceItemByMoving(at: destination, with: staging, fileManager: .default, cleanup: SMBLocalCleanup { _, _ in }) {
                moves += 1
                guard moves != 2 else { throw CocoaError(.fileWriteOutOfSpace) }
                try FileManager.default.moveItem(at: $0, to: $1)
            }
        )

        XCTAssertEqual(try Self.mode(staging), 0o755)
        XCTAssertEqual(try Self.mode(destination), 0o500, "restored")
        try FileManager.default.removeItem(at: staging)
    }

    func testAReplacementThatCannotSetThePermissionsKeepsTheDownloadAndWarns() throws {
        let directory = try makeScratchDirectory()
        let destination = directory.appendingPathComponent("report.txt")
        let source = directory.appendingPathComponent(".smbee-\(UUID().uuidString).part")
        try Data("old".utf8).write(to: destination)
        try Data("new".utf8).write(to: source)
        try Self.setMode(destination, 0o600)
        let recorder = WarningRecorder()
        let cleanup = SMBLocalCleanup { recorder.record(SMBWarning(reason: $0.rawValue, message: $1)) }

        try smbReplaceItemByMoving(
            at: destination,
            with: source,
            fileManager: .default,
            cleanup: cleanup,
            setPermissions: { _, _ in throw POSIXError(.EPERM) },
            moveItem: { try FileManager.default.moveItem(at: $0, to: $1) }
        )

        XCTAssertEqual(try Data(contentsOf: destination), Data("new".utf8))
        let generated = try XCTUnwrap(Self.generatedName(source.lastPathComponent))
        XCTAssertEqual(recorder.warnings, [
            SMBWarning(reason: "local_permissions_failed", message: "item=\(generated) error=NSPOSIXErrorDomain:1")
        ])
    }

    func testAReplacementThatCannotReadThePermissionsKeepsTheDownloadAndWarns() throws {
        let directory = try makeScratchDirectory()
        let destination = directory.appendingPathComponent("report.txt")
        let source = directory.appendingPathComponent(".smbee-\(UUID().uuidString).part")
        try Data("old".utf8).write(to: destination)
        try Data("new".utf8).write(to: source)
        let recorder = WarningRecorder()
        let cleanup = SMBLocalCleanup { recorder.record(SMBWarning(reason: $0.rawValue, message: $1)) }

        try smbReplaceItemByMoving(
            at: destination,
            with: source,
            fileManager: .default,
            cleanup: cleanup,
            permissionsToKeep: { _, _ in throw POSIXError(.EACCES) },
            setPermissions: { _, _ in XCTFail("no mode was read") },
            moveItem: { try FileManager.default.moveItem(at: $0, to: $1) }
        )

        XCTAssertEqual(try Data(contentsOf: destination), Data("new".utf8))
        let generated = try XCTUnwrap(Self.generatedName(source.lastPathComponent))
        XCTAssertEqual(recorder.warnings, [
            SMBWarning(reason: "local_permissions_failed", message: "item=\(generated) error=NSPOSIXErrorDomain:13")
        ])
    }

    private static func setMode(_ url: URL, _ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private static func mode(_ url: URL) throws -> Int {
        var status = stat()
        guard lstat(url.path, &status) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return Int(status.st_mode & 0o7777)
    }

    /// A removal that fails where no item can be looked up warns: SMBee cannot tell that nothing was left.
    func testARemovalWhoseItemCannotBeLookedUpWarnsAndOneUnderAFileDoesNot() throws {
        let directory = try makeScratchDirectory()
        let file = directory.appendingPathComponent("file")
        try Data().write(to: file)
        let loop = directory.appendingPathComponent("loop")
        try FileManager.default.createSymbolicLink(atPath: loop.path, withDestinationPath: "loop")
        let recorder = WarningRecorder()
        let cleanup = SMBDownloadTestSeams.$removeLocalItem.withValue(Self.failingRemoval) {
            SMBLocalCleanup { recorder.record(SMBWarning(reason: $0.rawValue, message: $1)) }
        }

        cleanup.remove(file.appendingPathComponent(".smbee-a.part"))
        XCTAssertEqual(recorder.warnings, [], "ENOTDIR: nothing can be there")
        cleanup.remove(loop.appendingPathComponent(".smbee-b.part"))

        XCTAssertEqual(recorder.warnings, [
            SMBWarning(reason: "local_cleanup_failed", message: "item=smbee-b.part error=NSCocoaErrorDomain:513")
        ], "ELOOP")
    }

    /// The install moved the item away, or a cancellation removed it first: a removal that fails because nothing is there
    /// left nothing behind.
    func testRemovingAnItemThatIsAlreadyGoneWarnsNothing() throws {
        let directory = try makeScratchDirectory()
        let recorder = WarningRecorder()
        let cleanup = SMBLocalCleanup { recorder.record(SMBWarning(reason: $0.rawValue, message: $1)) }

        cleanup.remove(directory.appendingPathComponent(".smbee-\(UUID().uuidString).part"))

        XCTAssertEqual(recorder.warnings, [])
    }

    /// A handler may call back into the removal (smbcli's handler writes to stderr, but a caller's could cancel), so the
    /// removal reports after unlocking.
    func testTheTemporaryFileRemovalReportsAfterUnlocking() throws {
        let directory = try makeScratchDirectory()
        let file = directory.appendingPathComponent(".smbee-\(UUID().uuidString).part")
        try Data().write(to: file)
        let box = RemovalBox()
        let cleanup = SMBDownloadTestSeams.$removeLocalItem.withValue(Self.failingRemoval) {
            SMBLocalCleanup { _, _ in box.removal?.removeOnCancel() }
        }
        box.removal = SMBDownloadTemporaryFileRemoval(url: file, cleanup: cleanup)
        let finished = DispatchSemaphore(value: 0)

        DispatchQueue.global().async {
            box.removal?.removeAfterFailure()
            finished.signal()
        }

        XCTAssertEqual(finished.wait(timeout: .now() + 10), .success, "the handler ran while the removal held its lock")
    }

    private static let failingRemoval: @Sendable (URL) throws -> Void = { _ in throw CocoaError(.fileWriteNoPermission) }

    /// Refuses the first removal of each file and removes it on the next try. Both entries close the temporary file before
    /// the install, so a refusal there cannot come from an open handle.
    private static func refusingTheFirstRemoval(recordingIn attempts: DirectoryListingRecorder) -> @Sendable (URL) throws -> Void {
        { url in
            let name = url.lastPathComponent
            attempts.recordGrouped(name)
            if attempts.listings.first(where: { $0.first == name })?.count == 1 {
                throw CocoaError(.fileWriteNoPermission)
            }
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Refuses to remove a file that a descriptor of this process still has open, as some file systems do.
    private static func refusingOpenFiles(recordingIn attempts: DirectoryListingRecorder) -> @Sendable (URL) throws -> Void {
        { url in
            attempts.recordGrouped(url.lastPathComponent)
            var target = stat()
            if lstat(url.path, &target) == 0 {
                for descriptor in Int32(0)..<4_096 {
                    var status = stat()
                    if fstat(descriptor, &status) == 0, status.st_dev == target.st_dev, status.st_ino == target.st_ino {
                        throw CocoaError(.fileWriteNoPermission)
                    }
                }
            }
            try FileManager.default.removeItem(at: url)
        }
    }

    private static func generatedName(_ name: String) -> String? {
        name.range(of: "smbee-", options: .backwards).map { String(name[$0.lowerBound...]) }
    }

    private struct FinishedDownload {
        let entry: String
        let result: Result<Void, Error>
        let finalListing: [String]
    }

    /// Downloads a 5-byte file through the one-shot and the session entry, each into its own directory. With
    /// `failingTheRead`, the server denies the READ.
    private func downloadBoth(
        failingTheRead: Bool,
        sessionWarningHandler: SMBWarningHandler?
    ) async throws -> [FinishedDownload] {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        func read(messageId: UInt64) throws -> [UInt8] {
            failingTheRead
                ? try smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.read, messageId: messageId, treeId: 0x3344)
                : try smb2ReadResponse(Array("hello".utf8), messageId: messageId, treeId: 0x3344)
        }
        let oneShotTransport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344, size: 5),
            read(messageId: 5),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]))
        SMBTransportTestOverride.factory = { oneShotTransport }
        defer { SMBTransportTestOverride.factory = nil }
        let oneShot = try await finishDownload(entry: "one-shot") { destination in
            try await SMBClient.download(
                host: "server",
                share: "share",
                path: "remote.txt",
                localFile: destination,
                credential: SMBCredential(username: "user", password: "pass")
            )
        }

        let sessionTransport = InMemoryTransport(inbound: try framed([
            smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344, size: 5),
            read(messageId: 1),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ]), mode: .eofWhenDrained)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(sessionTransport),
            signingKey: testSessionSigningKey,
            warningHandler: sessionWarningHandler
        )
        let client = SMBClientSession(session: session, treeId: 0x3344)
        let sessionRun = try await finishDownload(entry: "session") { destination in
            try await client.download(path: "remote.txt", localFile: destination)
        }
        return [oneShot, sessionRun]
    }

    private func finishDownload(
        entry: String,
        download: @Sendable (URL) async throws -> Void
    ) async throws -> FinishedDownload {
        let directory = try makeScratchDirectory()
        let result: Result<Void, Error>
        do {
            // A destination name with `smbee-` in it, which the warning must not repeat.
            try await download(directory.appendingPathComponent("smbee-\(entry).txt"))
            result = .success(())
        } catch {
            result = .failure(error)
        }
        return FinishedDownload(
            entry: entry,
            result: result,
            finalListing: try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        )
    }
}

private final class DirectoryListingRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[String]] = []

    var listings: [[String]] {
        lock.withLock { recorded }
    }

    func record(_ listing: [String]) {
        lock.withLock { recorded.append(listing) }
    }

    /// Records one name per call, grouped by name.
    func recordGrouped(_ name: String) {
        lock.withLock {
            if let index = recorded.firstIndex(where: { $0.first == name }) {
                recorded[index].append(name)
            } else {
                recorded.append([name])
            }
        }
    }
}

private final class RemovalBox: @unchecked Sendable {
    var removal: SMBDownloadTemporaryFileRemoval?
}

private final class CancellationTarget: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Error>?

    func set(_ task: Task<Void, Error>) {
        lock.withLock { self.task = task }
    }

    func cancel() {
        let task = lock.withLock { self.task }
        task?.cancel()
    }
}
