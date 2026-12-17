import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif
@testable import SMBee
@testable import smbcli
import XCTest

final class SMBRecursiveDownloadCollisionTests: SMBeeTestCase, SMBeeTestHelpers {
    private static let treeId: UInt32 = 0x3344
    private static let firstFile = "appeared.txt"
    private static let secondFile = "next.txt"
    private static let localContents = Data("other task's bytes".utf8)

    func testRecursiveDownloadSkipsALateCollisionAndContinues() async throws {
        try await assertRecursiveDownloadSkipsALateCollision()
    }

    // The errors that mean "this volume cannot", each of which must lead to the next fallback, not to a failure.
#if canImport(Darwin)
    private static let renameUnsupported: [Int32] = [ENOTSUP]
    private static let linkUnsupported: [Int32] = [ENOTSUP]
#else
    private static let renameUnsupported: [Int32] = [ENOSYS, EINVAL, EOPNOTSUPP]
    private static let linkUnsupported: [Int32] = [EPERM, EOPNOTSUPP]
#endif

    // A volume without an exclusive rename falls back to a hard link.
    func testRecursiveDownloadSkipsALateCollisionWithTheHardLinkFallback() async throws {
        for renameError in Self.renameUnsupported {
            try await SMBDownloadTestSeams.$noReplaceRenameError.withValue(renameError) {
                try await assertRecursiveDownloadSkipsALateCollision()
            }
        }
    }

    // A volume with neither (exFAT) checks the name, then renames.
    func testRecursiveDownloadSkipsALateCollisionWithTheCheckThenRenameFallback() async throws {
        for linkError in Self.linkUnsupported {
            try await withBothFallbacks(linkError: linkError) {
                try await assertRecursiveDownloadSkipsALateCollision()
            }
        }
    }

    func testRecursiveDownloadSkipsADanglingSymbolicLinkInEachFallback() async throws {
        try await SMBDownloadTestSeams.$noReplaceRenameError.withValue(Self.renameUnsupported[0]) {
            try await testRecursiveDownloadSkipsADanglingSymbolicLinkWithoutFollowingIt()
        }
        try await withBothFallbacks(linkError: Self.linkUnsupported[0]) {
            try await testRecursiveDownloadSkipsADanglingSymbolicLinkWithoutFollowingIt()
        }
    }

    // In the check-then-rename fallback, a directory made after the check is still the name being taken.
    func testRecursiveDownloadSkipsADirectoryMadeBetweenTheCheckAndTheRename() async throws {
        let destination = try makeDestinationDirectory()
        let directory = destination.appendingPathComponent(Self.firstFile)
        let makeDirectory: @Sendable () throws -> Void = {
            if (try? FileManager.default.attributesOfItem(atPath: directory.path)) == nil {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            }
        }
        try await withBothFallbacks(linkError: Self.linkUnsupported[0]) {
            try await SMBDownloadTestSeams.$beforeCheckedRename.withValue(makeDirectory) {
                try await assertRecursiveDownloadSkipsALateItem(in: destination) {}
            }
        }
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    func testRecursiveDownloadFailsWithoutPublishingWhenTheExclusiveRenameIsDenied() async throws {
        try await assertRecursiveDownloadFailsWithoutPublishing(renameError: EACCES, linkError: nil)
    }

    func testRecursiveDownloadFailsWithoutPublishingWhenTheHardLinkIsDenied() async throws {
        try await assertRecursiveDownloadFailsWithoutPublishing(renameError: Self.renameUnsupported[0], linkError: EACCES)
    }

    private func withBothFallbacks(linkError: Int32, _ run: () async throws -> Void) async throws {
        try await SMBDownloadTestSeams.$noReplaceRenameError.withValue(Self.renameUnsupported[0]) {
            try await SMBDownloadTestSeams.$noReplaceLinkError.withValue(linkError) {
                try await run()
            }
        }
    }

    private func assertRecursiveDownloadFailsWithoutPublishing(renameError: Int32, linkError: Int32?) async throws {
        let destination = try makeDestinationDirectory()
        let transport = try makeTransport(readSecondFile: false)
        do {
            try await SMBDownloadTestSeams.$noReplaceRenameError.withValue(renameError) {
                try await SMBDownloadTestSeams.$noReplaceLinkError.withValue(linkError) {
                    try await SMBClient.downloadDirectory(
                        host: "server", share: "share", path: "root", localDirectory: destination,
                        skipExisting: true, credential: SMBCredential(username: "user", password: "pass"), makeTransport: { transport }
                    )
                }
            }
            XCTFail("a denied install is not a skipped destination")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .EACCES)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    private func assertRecursiveDownloadSkipsALateCollision() async throws {
        let destination = try makeDestinationDirectory()
        let actions = RecursiveActionRecorder()
        let transport = try makeTransport(readSecondFile: true)
        try await installLateFile(in: destination) {
            try await SMBClient.downloadDirectory(
                host: "server", share: "share", path: "root", localDirectory: destination,
                skipExisting: true, credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: { transport }, onAction: { actions.append($0) }
            )
        }

        XCTAssertEqual(actions.actions.map(\.kind), [.mkdir, .skip, .download])
        XCTAssertEqual(actions.actions.map(\.relativePath), ["", Self.firstFile, Self.secondFile])
        try assertKeptLateFileAndDownloadedRemaining(in: destination)
    }

    func testRecursiveCLIGetSkipsALateCollisionAndContinues() async throws {
        let destination = try makeDestinationDirectory()
        let transport = try makeTransport(readSecondFile: true)
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }
        let get = try Get.parse([
            "smb://user:pass@server/share/root", destination.path, "-r", "--skip-existing", "--json"
        ])
        let output = try await captureStandardOutput {
            try await installLateFile(in: destination) { try await get.run() }
        }
        let records = try output.split(separator: 0x0A).map { line in
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
        }
        XCTAssertEqual(records.compactMap { $0["action"] as? String }, ["mkdir", "skip", "download"])
        XCTAssertEqual(records.compactMap { $0["relativePath"] as? String }, ["", Self.firstFile, Self.secondFile])
        XCTAssertEqual(records.last?["ok"] as? Bool, true)
        try assertKeptLateFileAndDownloadedRemaining(in: destination)
    }

    func testExplicitNoOverwriteStillFailsOnALateCollision() async throws {
        let destination = try makeDestinationDirectory()
        let transport = try makeTransport(readSecondFile: false)
        do {
            try await installLateFile(in: destination) {
                try await SMBClient.downloadDirectory(
                    host: "server", share: "share", path: "root", localDirectory: destination, overwrite: false,
                    credential: SMBCredential(username: "user", password: "pass"), makeTransport: { transport }
                )
            }
            XCTFail("expected the local destination error")
        } catch SMBCodecError.invalidValue("local destination already exists") {
        }
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(Self.firstFile)), Self.localContents)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [Self.firstFile])
    }

    func testResumeWithOverwriteTakesPrecedenceOverSkipExisting() async throws {
        let destination = try makeDestinationDirectory()
        let actions = RecursiveActionRecorder()
        let transport = try makeTransport(readSecondFile: true)
        try await installLateFile(in: destination) {
            try await SMBClient.downloadDirectory(
                host: "server", share: "share", path: "root", localDirectory: destination,
                skipExisting: true, resume: true, credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: { transport }, onAction: { actions.append($0) }
            )
        }
        XCTAssertEqual(actions.actions.map(\.kind), [.mkdir, .download, .download])
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(Self.firstFile)), Data("new".utf8))
    }

    func testRecursiveDownloadDoesNotSkipAnUnrelatedLocalFailure() async throws {
        let destination = try makeDestinationDirectory()
        let file = destination.appendingPathComponent(Self.firstFile)
        let actions = RecursiveActionRecorder()
        let transport = try makeTransport(readSecondFile: false)
        let beforeInstall: @Sendable () async throws -> Void = {
            try Self.localContents.write(to: file, options: .withoutOverwriting)
            throw POSIXError(.EIO)
        }
        do {
            try await SMBDownloadTestSeams.$beforeDestinationInstall.withValue(beforeInstall) {
                try await SMBClient.downloadDirectory(
                    host: "server", share: "share", path: "root", localDirectory: destination,
                    skipExisting: true, credential: SMBCredential(username: "user", password: "pass"),
                    makeTransport: { transport }, onAction: { actions.append($0) }
                )
            }
            XCTFail("a local I/O failure is not a skipped destination")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .EIO)
        }
        XCTAssertEqual(actions.actions.map(\.kind), [.mkdir])
        XCTAssertEqual(try Data(contentsOf: file), Self.localContents)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [Self.firstFile])
    }

    // Skip-existing keeps whatever holds the name when the file is installed, of any kind, without following a link.
    func testRecursiveDownloadSkipsALateSymbolicLinkWithoutFollowingIt() async throws {
        let destination = try makeDestinationDirectory()
        let file = destination.appendingPathComponent(Self.firstFile)
        let target = destination.appendingPathComponent("target.txt")
        try Self.localContents.write(to: target, options: .withoutOverwriting)
        try await assertRecursiveDownloadSkipsALateItem(in: destination, extraNames: ["target.txt"]) {
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: file.path), target.path)
        XCTAssertEqual(try Data(contentsOf: target), Self.localContents)
    }

    func testRecursiveDownloadSkipsADanglingSymbolicLinkWithoutFollowingIt() async throws {
        let destination = try makeDestinationDirectory()
        let file = destination.appendingPathComponent(Self.firstFile)
        let missing = destination.appendingPathComponent("missing.txt")
        // Present before the walk: the walk's existence check follows the link and does not see it.
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: missing)
        try await assertRecursiveDownloadSkipsALateItem(in: destination) {}
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: file.path), missing.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testRecursiveDownloadSkipsALateDirectory() async throws {
        let destination = try makeDestinationDirectory()
        let directory = destination.appendingPathComponent(Self.firstFile)
        let marker = directory.appendingPathComponent("marker")
        try await assertRecursiveDownloadSkipsALateItem(in: destination) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try Self.localContents.write(to: marker, options: .withoutOverwriting)
        }
        XCTAssertEqual(try Data(contentsOf: marker), Self.localContents)
    }

    private func assertRecursiveDownloadSkipsALateItem(
        in destination: URL,
        extraNames: [String] = [],
        makeItem: @escaping @Sendable () throws -> Void
    ) async throws {
        let actions = RecursiveActionRecorder()
        let transport = try makeTransport(readSecondFile: true)
        let first = destination.appendingPathComponent(Self.firstFile).path
        let beforeInstall: @Sendable () async throws -> Void = {
            // Runs before each install; make the item once. attributesOfItem does not follow a final symbolic link.
            if (try? FileManager.default.attributesOfItem(atPath: first)) == nil {
                try makeItem()
            }
        }
        try await SMBDownloadTestSeams.$beforeDestinationInstall.withValue(beforeInstall) {
            try await SMBClient.downloadDirectory(
                host: "server", share: "share", path: "root", localDirectory: destination,
                skipExisting: true, credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: { transport }, onAction: { actions.append($0) }
            )
        }
        XCTAssertEqual(actions.actions.map(\.kind), [.mkdir, .skip, .download])
        XCTAssertEqual(actions.actions.map(\.relativePath), ["", Self.firstFile, Self.secondFile])
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(Self.secondFile)), Data("ok".utf8))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted(),
            ([Self.firstFile, Self.secondFile] + extraNames).sorted()
        )
    }

    // The real Get command writes process stdout, including from its action-reporting queue; use an isolated file
    // instead of replacing the command's formatter or a pipe that could make the transfer wait on its reader.
    private func captureStandardOutput(_ run: () async throws -> Void) async throws -> Data {
        let output = try makeDestinationDirectory().appendingPathComponent("stdout")
        try Data().write(to: output)
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        let saved = dup(STDOUT_FILENO)
        guard saved >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = close(saved) }
        guard dup2(handle.fileDescriptor, STDOUT_FILENO) >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        do {
            defer { _ = dup2(saved, STDOUT_FILENO) }
            try await run()
        }
        return try Data(contentsOf: output)
    }

    private func makeDestinationDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-281-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func installLateFile(in destination: URL, run: @Sendable () async throws -> Void) async throws {
        let file = destination.appendingPathComponent(Self.firstFile)
        let beforeInstall: @Sendable () async throws -> Void = {
            if !FileManager.default.fileExists(atPath: file.path) {
                try Self.localContents.write(to: file, options: .withoutOverwriting)
            }
        }
        try await SMBDownloadTestSeams.$beforeDestinationInstall.withValue(beforeInstall) {
            try await run()
        }
    }

    private func assertKeptLateFileAndDownloadedRemaining(in destination: URL) throws {
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(Self.firstFile)), Self.localContents)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(Self.secondFile)), Data("ok".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted(), [Self.firstFile, Self.secondFile])
    }

    private func makeTransport(readSecondFile: Bool) throws -> SMBValidateNegotiateScriptTransport {
        let treeId = Self.treeId
        let fileId = Array(repeating: UInt8(1), count: 16)
        var responses = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: treeId),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: Self.firstFile, isDirectory: false, fileSize: 3, nextOffset: 0)
            ], messageId: 5, treeId: treeId),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: Self.secondFile, isDirectory: false, fileSize: 2, nextOffset: 0)
            ], messageId: 6, treeId: treeId),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 7, treeId: treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 8, treeId: treeId)
        ]
        responses += try readResponses(fileId: fileId, firstMessageId: 9, data: "new")
        if readSecondFile {
            responses += try readResponses(fileId: fileId, firstMessageId: 12, data: "ok")
        }
        let teardown: UInt64 = readSecondFile ? 15 : 12
        responses += try [
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: teardown, treeId: treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: teardown + 1, treeId: 0)
        ]
        return SMBValidateNegotiateScriptTransport(inbound: try framed(responses))
    }

    private func readResponses(fileId: [UInt8], firstMessageId: UInt64, data: String) throws -> [[UInt8]] {
        let treeId = Self.treeId
        return try [
            smb2CreateResponse(fileId: fileId, messageId: firstMessageId, treeId: treeId, size: UInt64(data.utf8.count)),
            smb2ReadResponse(Array(data.utf8), messageId: firstMessageId + 1, treeId: treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: firstMessageId + 2, treeId: treeId)
        ]
    }
}
