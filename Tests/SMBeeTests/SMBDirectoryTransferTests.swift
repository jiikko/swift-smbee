import Foundation
import XCTest
@testable import SMBee
@testable import smbcli

final class SMBDirectoryTransferTests: SMBeeTestCase, SMBeeTestHelpers {
    func testDownloadDirectoryAtomicSuccessReplacesFromStagingAndCleansUp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = root.appendingPathComponent("downloaded")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("previous".utf8).write(to: destination.appendingPathComponent("old.txt"))
        defer { try? FileManager.default.removeItem(at: root) }
        let factory = try twoFileDirectoryDownloadTransports()

        try await SMBClient.downloadDirectory(
            host: "server",
            share: "share",
            path: "remote",
            localDirectory: destination,
            atomic: true,
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: factory.make
        )

        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("a.txt"), encoding: .utf8), "alpha")
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("b.txt"), encoding: .utf8), "beta")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted(), ["a.txt", "b.txt"])
        XCTAssertEqual(try atomicStagingDirectories(in: root, destinationName: "downloaded"), [])
        XCTAssertEqual(factory.makeCount, 1)
    }

    /// Cancelling from the final action leaves no next iteration to observe the cancellation (issue 282).
    func testDownloadDirectoryAtomicCancellationFromTheFinalActionDoesNotInstall() async throws {
        for destinationExists in [true, false] {
            let root = try makeScratchDirectory()
            let destination = root.appendingPathComponent("downloaded")
            let oldFile = destination.appendingPathComponent("old.txt")
            let oldBytes = Data("previous".utf8)
            if destinationExists {
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                try oldBytes.write(to: oldFile)
            }
            let factory = try twoFileDirectoryDownloadTransports()
            let actions = RecursiveActionRecorder()

            let download = Task {
                try await SMBClient.downloadDirectory(
                    host: "server",
                    share: "share",
                    path: "remote",
                    localDirectory: destination,
                    continueOnError: true,
                    atomic: true,
                    credential: SMBCredential(username: "user", password: "pass"),
                    makeTransport: factory.make,
                    onAction: { action in
                        actions.append(action)
                        guard action.kind == .download, action.relativePath == "b.txt" else { return }
                        // The destination has not been published while the final callback is running.
                        XCTAssertEqual(FileManager.default.fileExists(atPath: destination.path), destinationExists)
                        if destinationExists {
                            XCTAssertEqual(try? Data(contentsOf: oldFile), oldBytes)
                        }
                        withUnsafeCurrentTask { $0?.cancel() }
                        XCTAssertTrue(Task.isCancelled, "onAction marks the transfer task as cancelled")
                    }
                )
            }

            switch await download.result {
            case .success:
                XCTFail("must not install a staged tree after cancellation")
            case .failure(let error):
                XCTAssertTrue(error is CancellationError, "expected task cancellation, got \(error)")
            }
            XCTAssertEqual(actions.actions.filter { $0.kind == .download }.map(\.relativePath), ["a.txt", "b.txt"])
            let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
            XCTAssertEqual(names, destinationExists ? ["downloaded"] : [], "do not publish a new tree or leave staging")
            if destinationExists {
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["old.txt"])
                XCTAssertEqual(try? Data(contentsOf: oldFile), oldBytes)
            }
        }
    }

    /// A destination name the file system takes can be too long for `.<name>.smbee-<UUID>.tmp`: the staging directory
    /// then leaves the name out (issue 263).
    func testDownloadDirectoryAtomicStagesADestinationNameNearTheLimit() async throws {
        let root = try makeScratchDirectory()
        let name = String(repeating: "d", count: 250)
        let destination = root.appendingPathComponent(name)
        let factory = try twoFileDirectoryDownloadTransports()

        try await SMBClient.downloadDirectory(
            host: "server",
            share: "share",
            path: "remote",
            localDirectory: destination,
            atomic: true,
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: factory.make
        )

        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("a.txt"), encoding: .utf8), "alpha")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [name])
    }

    /// Without `overwrite`, the staged tree is not swapped in over an existing directory: the download fails with the
    /// error of the single-file download, keeps the destination as it was and removes the staging directory (issue 160).
    func testDownloadDirectoryAtomicWithoutOverwriteKeepsExistingDestination() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = root.appendingPathComponent("downloaded")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("existing".utf8).write(to: destination.appendingPathComponent("old.txt"))
        defer { try? FileManager.default.removeItem(at: root) }
        let factory = try twoFileDirectoryDownloadTransports()

        do {
            try await SMBClient.downloadDirectory(
                host: "server",
                share: "share",
                path: "remote",
                localDirectory: destination,
                overwrite: false,
                atomic: true,
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: factory.make
            )
            XCTFail("expected local destination error")
        } catch SMBCodecError.localDestination(.alreadyExists) {
        } catch {
            XCTFail("expected local destination error, got \(error)")
        }

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["old.txt"])
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("old.txt")), Data("existing".utf8))
        XCTAssertEqual(try atomicStagingDirectories(in: root, destinationName: "downloaded"), [])
    }

    /// Lists `remote` as `a.txt` ("alpha") and `b.txt` ("beta"), then serves both files, all on one connection.
    private func twoFileDirectoryDownloadTransports() throws -> TransportFactorySequence {
        let firstId = hexBytes("00112233445566778899aabbccddeeff")
        let secondId = hexBytes("102132435465768798a9babbdcddedef")
        let directoryId = hexBytes("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        let list = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: directoryId, messageId: 4, treeId: 0x3344),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "a.txt", isDirectory: false, fileSize: 5, nextOffset: 0)
            ], messageId: 5, treeId: 0x3344),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "b.txt", isDirectory: false, fileSize: 4, nextOffset: 0)
            ], messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 9, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 10, treeId: 0)
        ]
        let first = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: firstId, messageId: 4, treeId: 0x3344, size: 5),
            smb2ReadResponse(Array("alpha".utf8), messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]
        let second = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: secondId, messageId: 4, treeId: 0x3344, size: 4),
            smb2ReadResponse(Array("beta".utf8), messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]
        return try oneSession([list, first, second]).factory
    }

    /// One transport scripted with `oneSessionScript(connections)`. A second connection gets a transport that answers
    /// nothing, so it fails the run instead of trapping and `makeCount` shows it.
    private func oneSession(
        _ connections: [[[UInt8]]]
    ) throws -> (transport: SMBValidateNegotiateScriptTransport, factory: TransportFactorySequence) {
        let transport = SMBValidateNegotiateScriptTransport(inbound: try oneSessionScript(connections))
        return (transport, TransportFactorySequence([transport]) { SMBValidateNegotiateScriptTransport(inbound: []) })
    }

    func testNonAtomicDownloadDirectoryPreservesSameNameLocalDirectory() async throws {
        try await assertNonAtomicDownloadPreservesLocalDirectory(createAtInstall: false)
    }

    func testNonAtomicDownloadDirectoryPreservesLocalDirectoryCreatedDuringTransfer() async throws {
        try await assertNonAtomicDownloadPreservesLocalDirectory(createAtInstall: true)
    }

    private func assertNonAtomicDownloadPreservesLocalDirectory(createAtInstall: Bool) async throws {
        let root = try makeScratchDirectory()
        let destination = root.appendingPathComponent("downloaded")
        let existing = destination.appendingPathComponent("a.txt")
        let marker = existing.appendingPathComponent("local-only")
        let localData = Data("local contents".utf8)
        let createExisting: @Sendable () throws -> Void = {
            try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
            try localData.write(to: marker)
        }
        if !createAtInstall { try createExisting() }

        let factory = try twoFileDirectoryDownloadTransports()
        let beforeInstall: @Sendable () async throws -> Void = {
            if createAtInstall && !FileManager.default.fileExists(atPath: existing.path) { try createExisting() }
        }
        do {
            try await SMBDownloadTestSeams.$beforeDestinationInstall.withValue(beforeInstall) {
                try await SMBClient.downloadDirectory(
                    host: "server",
                    share: "share",
                    path: "remote",
                    localDirectory: destination,
                    credential: SMBCredential(username: "user", password: "pass"),
                    makeTransport: factory.make
                )
            }
            XCTFail("a file must not replace the local directory")
        } catch SMBCodecError.localDestination(.isDirectory) {
            // The conflict is a failure rather than a successful download or skip.
        } catch {
            XCTFail("expected a destination directory conflict, got \(error)")
        }

        XCTAssertEqual(try Data(contentsOf: marker), localData)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["a.txt"], "no staged file or backup remains")
        XCTAssertEqual(factory.makeCount, 1)
    }

    func testAtomicDownloadDirectoryStillReplacesPopulatedDestination() async throws {
        let root = try makeScratchDirectory()
        let destination = root.appendingPathComponent("downloaded")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("local contents".utf8).write(to: destination.appendingPathComponent("local-only"))
        let factory = try twoFileDirectoryDownloadTransports()

        try await SMBClient.downloadDirectory(
            host: "server",
            share: "share",
            path: "remote",
            localDirectory: destination,
            atomic: true,
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: factory.make
        )

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted(), ["a.txt", "b.txt"])
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("a.txt")), Data("alpha".utf8))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("b.txt")), Data("beta".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["downloaded"])
    }

    func testDownloadDirectorySkipsReparsePointWithoutFollowingTarget() async throws {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("smbee-reparse-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: destination) }
        let directoryId = hexBytes("00000000000000000000000000000046")
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2CreateResponse(fileId: directoryId, messageId: 4, treeId: 0x3344),
            smb2QueryDirectoryResponse(
                entries: [
                    SMBTestWire.makeDirectoryEntry(
                        name: "linked-directory",
                        isDirectory: true,
                        nextOffset: 0,
                        attributes: SMBFileAttributes.directory | SMBFileAttributes.reparsePoint
                    )
                ],
                messageId: 5,
                treeId: 0x3344
            ),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]))
        let recorder = RecursiveActionRecorder()

        try await SMBClient.downloadDirectory(
            host: "server",
            share: "share",
            path: "remote",
            localDirectory: destination,
            dryRun: true,
            credential: .anonymous,
            makeTransport: { transport },
            onAction: { action in recorder.append(action) }
        )

        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .mkdir, path: destination.path, relativePath: ""),
            SMBRecursiveAction(kind: .skip, path: destination.appendingPathComponent("linked-directory").path, relativePath: "linked-directory")
        ])
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testDownloadDirectorySkipExistingKeepsExistingLocalFileWithoutReading() async throws {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("smbee-skip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: destination) }
        let localFile = destination.appendingPathComponent("exists.txt")
        try Data("local".utf8).write(to: localFile)
        let directoryId = hexBytes("00000000000000000000000000000047")
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2CreateResponse(fileId: directoryId, messageId: 4, treeId: 0x3344),
            smb2QueryDirectoryResponse(
                entries: [SMBTestWire.makeDirectoryEntry(name: "exists.txt", isDirectory: false, fileSize: 6, nextOffset: 0)],
                messageId: 5,
                treeId: 0x3344
            ),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]))
        let factory = TransportFactorySequence([transport]) { SMBValidateNegotiateScriptTransport(inbound: []) }
        let recorder = RecursiveActionRecorder()

        try await SMBClient.downloadDirectory(
            host: "server",
            share: "share",
            path: "remote",
            localDirectory: destination,
            skipExisting: true,
            credential: .anonymous,
            makeTransport: factory.make,
            onAction: { action in recorder.append(action) }
        )

        XCTAssertEqual(factory.makeCount, 1)
        XCTAssertFalse(try outboundFrames(transport, containCommand: SMB2Commands.read))
        XCTAssertEqual(recorder.actions.filter { $0.path == localFile.path }, [SMBRecursiveAction(kind: .skip, path: localFile.path, relativePath: "exists.txt")])
        XCTAssertEqual(try Data(contentsOf: localFile), Data("local".utf8))
    }

    func testDownloadDirectorySkipExistingKeepsDanglingLinksWithoutATransfer() async throws {
        for dryRun in [false, true] {
            let destination = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-skip-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: destination) }
            let links = ["file.txt", "folder"].map { destination.appendingPathComponent($0) }
            for link in links {
                try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "nowhere")
            }
            let (transport, factory) = try oneSession([authenticatedTreeResponses() + [
                smb2CreateResponse(fileId: Array(repeating: 1, count: 16), messageId: 4, treeId: 0x3344),
                smb2QueryDirectoryResponse(entries: [
                    SMBTestWire.makeDirectoryEntry(name: "file.txt", isDirectory: false, fileSize: 6, nextOffset: 128),
                    SMBTestWire.makeDirectoryEntry(name: "folder", isDirectory: true, nextOffset: 0)
                ], messageId: 5, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
            ]])
            let recorder = RecursiveActionRecorder()

            try await SMBClient.downloadDirectory(
                host: "server",
                share: "share",
                path: "remote",
                localDirectory: destination,
                skipExisting: true,
                dryRun: dryRun,
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: factory.make
            ) { recorder.append($0) }

            XCTAssertEqual(recorder.actions, [
                SMBRecursiveAction(kind: .mkdir, path: destination.path, relativePath: ""),
                SMBRecursiveAction(kind: .skip, path: links[0].path, relativePath: "file.txt"),
                SMBRecursiveAction(kind: .skip, path: links[1].path, relativePath: "folder")
            ], "dryRun: \(dryRun)")
            XCTAssertFalse(try outboundFrames(transport, containCommand: SMB2Commands.read), "dryRun: \(dryRun)")
            for link in links {
                XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), "nowhere")
            }
        }
    }

    func testDownloadDirectoryAtomicFailurePreservesExistingDestinationAndRemovesStaging() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = root.appendingPathComponent("downloaded")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: destination.appendingPathComponent("keep.txt"))
        defer { try? FileManager.default.removeItem(at: root) }
        try await downloadAtomicallyWithOneFileFailing(into: destination)

        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("keep.txt"), encoding: .utf8), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("ok.txt").path))
        XCTAssertEqual(try atomicStagingDirectories(in: root, destinationName: "downloaded"), [])
    }

    func testAnAtomicDownloadDirectoryThatCannotRemoveItsStagingWarnsNamingOnlyTheGeneratedName() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = root.appendingPathComponent("downloaded")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = WarningRecorder()

        try await SMBDownloadTestSeams.$removeLocalItem.withValue(Self.failingRemoval) {
            try await SMBClient.withWarningHandler(recorder.record) {
                try await downloadAtomicallyWithOneFileFailing(into: destination)
            }
        }

        let staging = try atomicStagingDirectories(in: root, destinationName: "downloaded")
        XCTAssertEqual(staging.count, 1, "the staging directory is still there")
        let name = try XCTUnwrap(staging.first)
        let generated = String(name[try XCTUnwrap(name.range(of: "smbee-", options: .backwards)).lowerBound...])
        let messages = recorder.warnings.filter { $0.reason == "local_cleanup_failed" }.map(\.message)
        XCTAssertTrue(
            messages.contains { $0.hasPrefix("local_cleanup_failed session=") && $0.hasSuffix(" item=\(generated) error=NSCocoaErrorDomain:513") },
            "\(messages)"
        )
        XCTAssertFalse(messages.contains { $0.contains("downloaded") || $0.contains(root.lastPathComponent) }, "\(messages)")
    }

    private static let failingRemoval: @Sendable (URL) throws -> Void = { _ in throw CocoaError(.fileWriteNoPermission) }

    /// Downloads `remote` (ok.txt, then bad.txt whose READ is denied) into `destination` with `atomic` and
    /// `continueOnError`, and asserts the run ends with one failure for bad.txt.
    private func downloadAtomicallyWithOneFileFailing(into destination: URL) async throws {
        let firstId = hexBytes("00112233445566778899aabbccddeeff")
        let secondId = hexBytes("102132435465768798a9babbdcddedef")
        let directoryId = hexBytes("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        let list = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: directoryId, messageId: 4, treeId: 0x3344),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "ok.txt", isDirectory: false, fileSize: 2, nextOffset: 0)
            ], messageId: 5, treeId: 0x3344),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "bad.txt", isDirectory: false, fileSize: 3, nextOffset: 0)
            ], messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 9, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 10, treeId: 0)
        ]
        let first = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: firstId, messageId: 4, treeId: 0x3344, size: 2),
            smb2ReadResponse(Array("ok".utf8), messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]
        let second = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: secondId, messageId: 4, treeId: 0x3344, size: 3),
            smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.read, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]
        let (transport, factory) = try oneSession([list, first, second])

        do {
            try await SMBClient.downloadDirectory(
                host: "server",
                share: "share",
                path: "remote",
                localDirectory: destination,
                continueOnError: true,
                atomic: true,
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: factory.make
            )
            XCTFail("expected recursiveOperationIncomplete")
        } catch let SMBError.recursiveOperationIncomplete(failures) {
            XCTAssertEqual(failures.count, 1)
            XCTAssertEqual(failures[0].path, "remote\\bad.txt")
        } catch {
            XCTFail("expected recursiveOperationIncomplete, got \(error)")
        }
        XCTAssertEqual(factory.makeCount, 1)
        XCTAssertTrue(try outboundFrames(transport, containCommand: SMB2Commands.treeDisconnect), "a denied READ leaves the session usable")
    }

    func testDownloadDirectoryAtomicDryRunDoesNotCreateDestinationOrStaging() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = root.appendingPathComponent("downloaded")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let directoryId = hexBytes("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: directoryId, messageId: 4, treeId: 0x3344),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "planned.txt", isDirectory: false, fileSize: 7, nextOffset: 0)
            ], messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]))
        let recorder = RecursiveActionRecorder()

        try await SMBClient.downloadDirectory(
            host: "server",
            share: "share",
            path: "remote",
            localDirectory: destination,
            dryRun: true,
            atomic: true,
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: { transport },
            onAction: { action in
                recorder.append(action)
            }
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try atomicStagingDirectories(in: root, destinationName: "downloaded"), [])
        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .mkdir, path: destination.path, relativePath: ""),
            SMBRecursiveAction(kind: .download, path: destination.appendingPathComponent("planned.txt").path, relativePath: "planned.txt")
        ])
    }

    func testDownloadDirectoryDryRunFiltersRecursiveFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = root.appendingPathComponent("downloaded")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let rootId = hexBytes("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        let nestedId = hexBytes("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
        let listRoot = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: rootId, messageId: 4, treeId: 0x3344),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "keep.log", isDirectory: false, fileSize: 1, nextOffset: 128),
                SMBTestWire.makeDirectoryEntry(name: "skip.tmp", isDirectory: false, fileSize: 1, nextOffset: 256),
                SMBTestWire.makeDirectoryEntry(name: "nested", isDirectory: true, nextOffset: 0)
            ], messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]
        let listNested = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: nestedId, messageId: 4, treeId: 0x3344),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "child.log", isDirectory: false, fileSize: 1, nextOffset: 128),
                SMBTestWire.makeDirectoryEntry(name: "skip.log", isDirectory: false, fileSize: 1, nextOffset: 0)
            ], messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]
        let (transport, factory) = try oneSession([listRoot, listNested])
        let recorder = RecursiveActionRecorder()

        try await SMBClient.downloadDirectory(
            host: "server",
            share: "share",
            path: "remote",
            localDirectory: destination,
            dryRun: true,
            include: ["*.log"],
            exclude: ["nested/skip*"],
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: factory.make
        ) { recorder.append($0) }

        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .mkdir, path: destination.path, relativePath: ""),
            SMBRecursiveAction(kind: .download, path: destination.appendingPathComponent("keep.log").path, relativePath: "keep.log"),
            SMBRecursiveAction(kind: .mkdir, path: destination.appendingPathComponent("nested").path, relativePath: "nested"),
            SMBRecursiveAction(kind: .download, path: destination.appendingPathComponent("nested/child.log").path, relativePath: "nested\\child.log")
        ])
        XCTAssertEqual(factory.makeCount, 1)
        XCTAssertFalse(try outboundFrames(transport, containCommand: SMB2Commands.read))
        // The `--json` line smbcli prints for the action the library reported (the shape docs/smbcli-json.md shows).
        let line = recursiveActionLine(try XCTUnwrap(recorder.actions.last), json: true)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String], [
            "action": "download",
            "path": destination.appendingPathComponent("nested/child.log").path,
            "relativePath": "nested\\child.log"
        ])
    }

    func testResumeTakesPrecedenceOverSkipExisting() {
        func kept(skipExisting: Bool, resume: Bool, overwrite: Bool) -> [String] {
            let options = SMBDirectoryTransfer.Options(
                overwrite: overwrite, continueOnError: false, skipExisting: skipExisting, resume: resume, dryRun: false,
                include: [], exclude: [], perFileTimeout: nil
            )
            return (options.skipsExistingFiles ? ["files"] : []) + (options.skipsExistingDirectories ? ["directories"] : [])
        }

        XCTAssertEqual(kept(skipExisting: true, resume: false, overwrite: false), ["files", "directories"])
        XCTAssertEqual(kept(skipExisting: true, resume: false, overwrite: true), ["files", "directories"])
        XCTAssertEqual(kept(skipExisting: true, resume: true, overwrite: false), ["files"], "a directory is entered to resume its files")
        XCTAssertEqual(kept(skipExisting: true, resume: true, overwrite: true), [], "a file of another size is replaced")
        for resume in [false, true] {
            for overwrite in [false, true] {
                XCTAssertEqual(kept(skipExisting: false, resume: resume, overwrite: overwrite), [])
            }
        }
    }

    // `exclude` and `include` leave an entry out without reporting it, so which check comes first shows in the actions.
    func testDownloadDirectoryReportsALinkBeforeExcludeAndAKeptFileBeforeInclude() async throws {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: destination) }
        for name in ["excluded.tmp", "kept.txt"] {
            try Data("old".utf8).write(to: destination.appendingPathComponent(name))
        }

        for resume in [false, true] {
            let (transport, factory) = try oneSession([listingResponses([
                SMBTestWire.makeDirectoryEntry(
                    name: "link.tmp", isDirectory: false, nextOffset: 128, attributes: SMBFileAttributes.reparsePoint
                ),
                SMBTestWire.makeDirectoryEntry(name: "excluded.tmp", isDirectory: false, fileSize: 3, nextOffset: 128),
                SMBTestWire.makeDirectoryEntry(name: "kept.txt", isDirectory: false, fileSize: 3, nextOffset: 128),
                SMBTestWire.makeDirectoryEntry(name: "new.txt", isDirectory: false, fileSize: 3, nextOffset: 0)
            ])])
            let recorder = RecursiveActionRecorder()

            try await SMBClient.downloadDirectory(
                host: "server",
                share: "share",
                path: "remote",
                localDirectory: destination,
                skipExisting: !resume,
                resume: resume,
                include: ["*.log"],
                exclude: ["*.tmp"],
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: factory.make
            ) { recorder.append($0) }

            XCTAssertEqual(recorder.actions, [
                SMBRecursiveAction(kind: .mkdir, path: destination.path, relativePath: ""),
                SMBRecursiveAction(kind: .skip, path: destination.appendingPathComponent("link.tmp").path, relativePath: "link.tmp"),
                SMBRecursiveAction(kind: .skip, path: destination.appendingPathComponent("kept.txt").path, relativePath: "kept.txt")
            ], resume ? "resume" : "skipExisting")
            XCTAssertFalse(try outboundFrames(transport, containCommand: SMB2Commands.read))
        }
    }

    func testDownloadDirectoryResumeSkipsMatchingSizeAndDownloadsMismatchedFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = root.appendingPathComponent("downloaded")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("done".utf8).write(to: destination.appendingPathComponent("done.txt"))
        try Data("old".utf8).write(to: destination.appendingPathComponent("partial.txt"))
        defer { try? FileManager.default.removeItem(at: root) }

        let directoryId = hexBytes("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        let partialId = hexBytes("00112233445566778899aabbccddeeff")
        let list = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: directoryId, messageId: 4, treeId: 0x3344),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "done.txt", isDirectory: false, fileSize: 4, nextOffset: 128),
                SMBTestWire.makeDirectoryEntry(name: "partial.txt", isDirectory: false, fileSize: 7, nextOffset: 0)
            ], messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]
        let partial = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: partialId, messageId: 4, treeId: 0x3344, size: 7),
            smb2ReadResponse(Array("updated".utf8), messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]
        let (transport, factory) = try oneSession([list, partial])
        let recorder = RecursiveActionRecorder()
        let progress = TransferProgressCollector()

        try await SMBClient.downloadDirectory(
            host: "server",
            share: "share",
            path: "remote",
            localDirectory: destination,
            resume: true,
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: factory.make,
            onAction: { recorder.append($0) },
            onProgress: progress.append
        )

        XCTAssertEqual(factory.makeCount, 1)
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("done.txt"), encoding: .utf8), "done")
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("partial.txt"), encoding: .utf8), "updated")
        XCTAssertEqual(progress.snapshots.map(\.bytesTransferred), [7])
        XCTAssertEqual(progress.snapshots.map(\.totalBytes), [7])
        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .mkdir, path: destination.path, relativePath: ""),
            SMBRecursiveAction(kind: .skip, path: destination.appendingPathComponent("done.txt").path, relativePath: "done.txt"),
            SMBRecursiveAction(kind: .download, path: destination.appendingPathComponent("partial.txt").path, relativePath: "partial.txt")
        ])
        XCTAssertEqual(try outboundCommandCount(transport, of: SMB2Commands.read), 1, "done.txt is not read")
    }

    func testDownloadDirectoryDryRunResumeReportsSkipAndTransferPlanWithoutReads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = root.appendingPathComponent("downloaded")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("done".utf8).write(to: destination.appendingPathComponent("done.txt"))
        try Data("old".utf8).write(to: destination.appendingPathComponent("partial.txt"))
        defer { try? FileManager.default.removeItem(at: root) }

        let directoryId = hexBytes("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: directoryId, messageId: 4, treeId: 0x3344),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "done.txt", isDirectory: false, fileSize: 4, nextOffset: 128),
                SMBTestWire.makeDirectoryEntry(name: "partial.txt", isDirectory: false, fileSize: 7, nextOffset: 0)
            ], messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]))
        let recorder = RecursiveActionRecorder()

        try await SMBClient.downloadDirectory(
            host: "server",
            share: "share",
            path: "remote",
            localDirectory: destination,
            resume: true,
            dryRun: true,
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: { transport },
            onAction: { recorder.append($0) }
        )

        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("partial.txt"), encoding: .utf8), "old")
        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .mkdir, path: destination.path, relativePath: ""),
            SMBRecursiveAction(kind: .skip, path: destination.appendingPathComponent("done.txt").path, relativePath: "done.txt"),
            SMBRecursiveAction(kind: .download, path: destination.appendingPathComponent("partial.txt").path, relativePath: "partial.txt")
        ])
        XCTAssertFalse(try outboundFrames(transport, containCommand: SMB2Commands.read))
    }

    func testUploadDirectorySkipExistingReportsSkipForCollidingFileWithoutWriting() async throws {
        let localDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: localDirectory, withIntermediateDirectories: true)
        try Data("local".utf8).write(to: localDirectory.appendingPathComponent("exists.txt"))
        defer { try? FileManager.default.removeItem(at: localDirectory) }

        let uploadTransport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2StatusResponse(status: SMB2Status.objectNameCollision, command: SMB2Commands.create, messageId: 4, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 6, treeId: 0)
        ]))
        let factory = TransportFactorySequence([uploadTransport])
        let recorder = RecursiveActionRecorder()

        try await SMBClient.uploadDirectory(
            host: "server",
            share: "share",
            path: "",
            localDirectory: localDirectory,
            overwrite: true,
            skipExisting: true,
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: factory.make,
            onAction: { recorder.append($0) }
        )

        XCTAssertEqual(factory.makeCount, 1)
        XCTAssertFalse(try outboundFrames(uploadTransport, containCommand: SMB2Commands.write))
        let uploadCreates = try unframed(uploadTransport.outbound).filter { try SMB2Header.decode($0).command == SMB2Commands.create }
        let request = try XCTUnwrap(uploadCreates.first)
        XCTAssertEqual(readUInt32LE(request, at: 100), 0x0000_0002)
        XCTAssertEqual(recorder.actions, [SMBRecursiveAction(kind: .skip, path: "exists.txt", relativePath: "exists.txt")])
    }

    func testUploadDirectorySkipExistingSkipsAFileWhoseRemoteNameIsADirectory() async throws {
        let (transport, actions) = try await uploadOneFileAnsweringCreate(
            with: SMB2Status.fileIsADirectory,
            overwrite: true,
            skipExisting: true
        )

        XCTAssertFalse(try outboundFrames(transport, containCommand: SMB2Commands.write))
        XCTAssertEqual(actions, [SMBRecursiveAction(kind: .skip, path: "exists.txt", relativePath: "exists.txt")])
    }

    func testUploadDirectoryWithoutSkipExistingFailsOnAFileWhoseRemoteNameIsADirectory() async throws {
        do {
            _ = try await uploadOneFileAnsweringCreate(with: SMB2Status.fileIsADirectory, overwrite: true, skipExisting: false)
            XCTFail("expected fileIsADirectory")
        } catch SMBError.fileIsADirectory {
        }
    }

    private func uploadOneFileAnsweringCreate(
        with status: UInt32,
        overwrite: Bool,
        skipExisting: Bool
    ) async throws -> (SMBValidateNegotiateScriptTransport, [SMBRecursiveAction]) {
        let localDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: localDirectory, withIntermediateDirectories: true)
        try Data("local".utf8).write(to: localDirectory.appendingPathComponent("exists.txt"))
        defer { try? FileManager.default.removeItem(at: localDirectory) }

        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2StatusResponse(status: status, command: SMB2Commands.create, messageId: 4, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 6, treeId: 0)
        ]))
        let factory = TransportFactorySequence([transport])
        let recorder = RecursiveActionRecorder()

        try await SMBClient.uploadDirectory(
            host: "server",
            share: "share",
            path: "",
            localDirectory: localDirectory,
            overwrite: overwrite,
            skipExisting: skipExisting,
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: factory.make,
            onAction: { recorder.append($0) }
        )
        return (transport, recorder.actions)
    }

    func testUploadDirectoryResumeSkipsMatchingSizeAndUploadsMismatchedOrMissingFiles() async throws {
        let localDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: localDirectory, withIntermediateDirectories: true)
        try Data("done".utf8).write(to: localDirectory.appendingPathComponent("done.txt"))
        try Data("update".utf8).write(to: localDirectory.appendingPathComponent("mismatch.txt"))
        try Data("new".utf8).write(to: localDirectory.appendingPathComponent("missing.txt"))
        defer { try? FileManager.default.removeItem(at: localDirectory) }

        let doneId = hexBytes("00112233445566778899aabbccddeeff")
        let mismatchStatId = hexBytes("102132435465768798a9babbdcddedef")
        let mismatchUploadId = hexBytes("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        let missingUploadId = hexBytes("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
        let doneStat = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: doneId, messageId: 4, treeId: 0x3344, size: 4),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 7, treeId: 0)
        ]
        let mismatchStat = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: mismatchStatId, messageId: 4, treeId: 0x3344, size: 1),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 7, treeId: 0)
        ]
        let mismatchUpload = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: mismatchUploadId, messageId: 4, treeId: 0x3344),
            smb2WriteResponse(count: 6, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.setInfo, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 9, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 10, treeId: 0)
        ]
        let missingStat = try authenticatedTreeResponses() + [
            smb2StatusResponse(status: SMB2Status.objectNameNotFound, command: SMB2Commands.create, messageId: 4, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 6, treeId: 0)
        ]
        let missingUpload = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: missingUploadId, messageId: 4, treeId: 0x3344),
            smb2WriteResponse(count: 3, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.setInfo, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 9, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 10, treeId: 0)
        ]
        let (transport, factory) = try oneSession([doneStat, mismatchStat, mismatchUpload, missingStat, missingUpload])
        let recorder = RecursiveActionRecorder()
        let progress = TransferProgressCollector()

        try await SMBClient.uploadDirectory(
            host: "server",
            share: "share",
            path: "",
            localDirectory: localDirectory,
            overwrite: true,
            resume: true,
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: factory.make,
            onAction: { recorder.append($0) },
            onProgress: progress.append
        )

        XCTAssertEqual(factory.makeCount, 1)
        XCTAssertEqual(try outboundCommandCount(transport, of: SMB2Commands.write), 2, "done.txt is not written")
        // Each resumed file goes through a temporary file renamed over its destination (issue 192), so a failed upload
        // cannot leave a destination whose size matches for the next resume to skip.
        try assertAtomicUpload(transport, renamesOver: "mismatch.txt")
        try assertAtomicUpload(transport, renamesOver: "missing.txt")
        XCTAssertEqual(progress.snapshots.map(\.bytesTransferred), [6, 3])
        XCTAssertEqual(progress.snapshots.map(\.totalBytes), [6, 3])
        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .skip, path: "done.txt", relativePath: "done.txt"),
            SMBRecursiveAction(kind: .upload, path: "mismatch.txt", relativePath: "mismatch.txt"),
            SMBRecursiveAction(kind: .upload, path: "missing.txt", relativePath: "missing.txt")
        ])
    }

    func testUploadDirectoryDryRunResumeReportsSkipAndTransferPlanWithoutWrites() async throws {
        let localDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: localDirectory, withIntermediateDirectories: true)
        try Data("done".utf8).write(to: localDirectory.appendingPathComponent("done.txt"))
        try Data("update".utf8).write(to: localDirectory.appendingPathComponent("mismatch.txt"))
        defer { try? FileManager.default.removeItem(at: localDirectory) }

        let doneId = hexBytes("00112233445566778899aabbccddeeff")
        let mismatchId = hexBytes("102132435465768798a9babbdcddedef")
        let doneStat = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: doneId, messageId: 4, treeId: 0x3344, size: 4),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 7, treeId: 0)
        ]
        let mismatchStat = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: mismatchId, messageId: 4, treeId: 0x3344, size: 1),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 7, treeId: 0)
        ]
        let (transport, factory) = try oneSession([doneStat, mismatchStat])
        let recorder = RecursiveActionRecorder()

        try await SMBClient.uploadDirectory(
            host: "server",
            share: "share",
            path: "remote",
            localDirectory: localDirectory,
            resume: true,
            dryRun: true,
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: factory.make
        ) { recorder.append($0) }

        XCTAssertEqual(factory.makeCount, 1)
        XCTAssertFalse(try outboundFrames(transport, containCommand: SMB2Commands.write))
        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .mkdir, path: "remote", relativePath: ""),
            SMBRecursiveAction(kind: .skip, path: "remote\\done.txt", relativePath: "done.txt"),
            SMBRecursiveAction(kind: .upload, path: "remote\\mismatch.txt", relativePath: "mismatch.txt")
        ])
    }

    func testDownloadDirectoryResumeWithoutOverwriteKeepsMismatchedFileAndDownloadsMissingOne() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = root.appendingPathComponent("downloaded")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("done".utf8).write(to: destination.appendingPathComponent("done.txt"))
        try Data("old".utf8).write(to: destination.appendingPathComponent("partial.txt"))
        defer { try? FileManager.default.removeItem(at: root) }

        let list = try resumeListResponses(entries: [("done.txt", 4), ("partial.txt", 7), ("missing.txt", 3)])
        let missing = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: hexBytes("00112233445566778899aabbccddeeff"), messageId: 4, treeId: 0x3344, size: 3),
            smb2ReadResponse(Array("new".utf8), messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]
        let (transport, factory) = try oneSession([list, missing])
        let recorder = RecursiveActionRecorder()

        do {
            try await SMBClient.downloadDirectory(
                host: "server",
                share: "share",
                path: "remote",
                localDirectory: destination,
                overwrite: false,
                continueOnError: true,
                resume: true,
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: factory.make,
                onAction: { recorder.append($0) }
            )
            XCTFail("expected recursiveOperationIncomplete")
        } catch let SMBError.recursiveOperationIncomplete(failures) {
            XCTAssertEqual(failures.map(\.path), ["remote\\partial.txt"])
            XCTAssertEqual(failures.first?.underlying as? SMBCodecError, .localDestination(.alreadyExists), "\(failures)")
        }

        XCTAssertEqual(factory.makeCount, 1)
        XCTAssertEqual(try outboundCommandCount(transport, of: SMB2Commands.read), 1, "only missing.txt is read")
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("partial.txt"), encoding: .utf8), "old")
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("missing.txt"), encoding: .utf8), "new")
        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .mkdir, path: destination.path, relativePath: ""),
            SMBRecursiveAction(kind: .skip, path: destination.appendingPathComponent("done.txt").path, relativePath: "done.txt"),
            SMBRecursiveAction(kind: .download, path: destination.appendingPathComponent("missing.txt").path, relativePath: "missing.txt")
        ])
    }

    func testDownloadDirectoryResumeWithSkipExistingWithoutOverwriteSkipsMismatchedFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = root.appendingPathComponent("downloaded")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: destination.appendingPathComponent("partial.txt"))
        defer { try? FileManager.default.removeItem(at: root) }

        let listTransport = try resumeListTransport(entries: [("partial.txt", 7)])
        let factory = TransportFactorySequence([listTransport])
        let recorder = RecursiveActionRecorder()

        try await SMBClient.downloadDirectory(
            host: "server",
            share: "share",
            path: "remote",
            localDirectory: destination,
            overwrite: false,
            skipExisting: true,
            resume: true,
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: factory.make,
            onAction: { recorder.append($0) }
        )

        XCTAssertEqual(factory.makeCount, 1)
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("partial.txt"), encoding: .utf8), "old")
        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .mkdir, path: destination.path, relativePath: ""),
            SMBRecursiveAction(kind: .skip, path: destination.appendingPathComponent("partial.txt").path, relativePath: "partial.txt")
        ])
    }

    func testUploadDirectoryResumeWithoutOverwriteRefusesMismatchedFileBeforeSendingData() async throws {
        let localDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: localDirectory, withIntermediateDirectories: true)
        try Data("done".utf8).write(to: localDirectory.appendingPathComponent("done.txt"))
        try Data("update".utf8).write(to: localDirectory.appendingPathComponent("mismatch.txt"))
        try Data("new".utf8).write(to: localDirectory.appendingPathComponent("missing.txt"))
        defer { try? FileManager.default.removeItem(at: localDirectory) }

        let doneStat = try resumeStatResponses(remoteSize: 4)
        let mismatchStat = try resumeStatResponses(remoteSize: 1)
        let missingStat = try authenticatedTreeResponses() + [
            smb2StatusResponse(status: SMB2Status.objectNameNotFound, command: SMB2Commands.create, messageId: 4, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 6, treeId: 0)
        ]
        let missingUpload = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: hexBytes("00112233445566778899aabbccddeeff"), messageId: 4, treeId: 0x3344),
            smb2WriteResponse(count: 3, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.setInfo, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 9, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 10, treeId: 0)
        ]
        let (transport, factory) = try oneSession([doneStat, mismatchStat, missingStat, missingUpload])
        let recorder = RecursiveActionRecorder()

        do {
            try await SMBClient.uploadDirectory(
                host: "server",
                share: "share",
                path: "",
                localDirectory: localDirectory,
                overwrite: false,
                continueOnError: true,
                resume: true,
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: factory.make,
                onAction: { recorder.append($0) }
            )
            XCTFail("expected recursiveOperationIncomplete")
        } catch let SMBError.recursiveOperationIncomplete(failures) {
            XCTAssertEqual(failures.map(\.path), ["mismatch.txt"])
            guard case .nameCollision(_, let operation)? = failures.first?.error else {
                return XCTFail("expected nameCollision, got \(failures)")
            }
            XCTAssertEqual(operation, "UPLOAD")
        }

        XCTAssertEqual(factory.makeCount, 1)
        // The mismatched file used only its size check: three stats and the missing file's upload.
        XCTAssertEqual(try outboundCommandCount(transport, of: SMB2Commands.create), 4)
        XCTAssertEqual(try outboundCommandCount(transport, of: SMB2Commands.write), 1)
        try assertAtomicUpload(transport, renamesOver: "missing.txt", replacesExisting: false)
        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .skip, path: "done.txt", relativePath: "done.txt"),
            SMBRecursiveAction(kind: .upload, path: "missing.txt", relativePath: "missing.txt")
        ])
    }

    func testUploadDirectoryDryRunResumeWithoutOverwritePlansMismatchedFileUpload() async throws {
        let localDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: localDirectory, withIntermediateDirectories: true)
        try Data("update".utf8).write(to: localDirectory.appendingPathComponent("mismatch.txt"))
        defer { try? FileManager.default.removeItem(at: localDirectory) }

        let factory = TransportFactorySequence([try resumeStatTransport(remoteSize: 1)])
        let recorder = RecursiveActionRecorder()

        try await SMBClient.uploadDirectory(
            host: "server",
            share: "share",
            path: "",
            localDirectory: localDirectory,
            overwrite: false,
            resume: true,
            dryRun: true,
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: factory.make,
            onAction: { recorder.append($0) }
        )

        XCTAssertEqual(recorder.actions, [SMBRecursiveAction(kind: .upload, path: "mismatch.txt", relativePath: "mismatch.txt")])
    }

    func testDownloadDirectoryResumeWithSkipExistingAndOverwriteReplacesMismatchedFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = root.appendingPathComponent("downloaded")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: destination.appendingPathComponent("partial.txt"))
        defer { try? FileManager.default.removeItem(at: root) }

        let partial = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: hexBytes("00112233445566778899aabbccddeeff"), messageId: 4, treeId: 0x3344, size: 7),
            smb2ReadResponse(Array("updated".utf8), messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]
        let factory = try oneSession([try resumeListResponses(entries: [("partial.txt", 7)]), partial]).factory

        try await SMBClient.downloadDirectory(
            host: "server",
            share: "share",
            path: "remote",
            localDirectory: destination,
            skipExisting: true,
            resume: true,
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: factory.make
        )

        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("partial.txt"), encoding: .utf8), "updated")
        XCTAssertEqual(factory.makeCount, 1)
    }

    func testDownloadDirectoryResumeWithSkipExistingWithoutOverwriteEntersExistingDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = root.appendingPathComponent("downloaded")
        try FileManager.default.createDirectory(at: destination.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("done".utf8).write(to: destination.appendingPathComponent("sub/done.txt"))
        defer { try? FileManager.default.removeItem(at: root) }

        let rootList = try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: hexBytes("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"), messageId: 4, treeId: 0x3344),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "sub", isDirectory: true, nextOffset: 0)
            ], messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]
        let factory = try oneSession([rootList, try resumeListResponses(entries: [("done.txt", 4)])]).factory
        let recorder = RecursiveActionRecorder()

        try await SMBClient.downloadDirectory(
            host: "server",
            share: "share",
            path: "remote",
            localDirectory: destination,
            overwrite: false,
            skipExisting: true,
            resume: true,
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: factory.make,
            onAction: { recorder.append($0) }
        )

        XCTAssertEqual(factory.makeCount, 1)
        XCTAssertTrue(recorder.actions.contains(
            SMBRecursiveAction(kind: .skip, path: destination.appendingPathComponent("sub/done.txt").path, relativePath: "sub\\done.txt")
        ), "\(recorder.actions)")
    }

    func testUploadDirectoryResumeWithSkipExistingWithoutOverwriteSkipsMismatchedFile() async throws {
        let localDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: localDirectory, withIntermediateDirectories: true)
        try Data("update".utf8).write(to: localDirectory.appendingPathComponent("mismatch.txt"))
        defer { try? FileManager.default.removeItem(at: localDirectory) }

        let mismatchStatTransport = try resumeStatTransport(remoteSize: 1)
        let factory = TransportFactorySequence([mismatchStatTransport])
        let recorder = RecursiveActionRecorder()

        try await SMBClient.uploadDirectory(
            host: "server",
            share: "share",
            path: "",
            localDirectory: localDirectory,
            overwrite: false,
            skipExisting: true,
            resume: true,
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: factory.make,
            onAction: { recorder.append($0) }
        )

        // An upload would need a second connection, which the factory does not have.
        XCTAssertEqual(factory.makeCount, 1)
        XCTAssertEqual(recorder.actions, [SMBRecursiveAction(kind: .skip, path: "mismatch.txt", relativePath: "mismatch.txt")])
    }

    private func resumeListTransport(entries: [(name: String, size: UInt64)]) throws -> SMBValidateNegotiateScriptTransport {
        SMBValidateNegotiateScriptTransport(inbound: try framed(resumeListResponses(entries: entries)))
    }

    private func resumeListResponses(entries: [(name: String, size: UInt64)]) throws -> [[UInt8]] {
        try listingResponses(entries.enumerated().map { index, entry in
            SMBTestWire.makeDirectoryEntry(
                name: entry.name,
                isDirectory: false,
                fileSize: entry.size,
                nextOffset: index == entries.count - 1 ? 0 : 128
            )
        })
    }

    private func listingResponses(_ directoryEntries: [[UInt8]]) throws -> [[UInt8]] {
        try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: hexBytes("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"), messageId: 4, treeId: 0x3344),
            smb2QueryDirectoryResponse(entries: directoryEntries, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]
    }

    private func resumeStatTransport(remoteSize: UInt64) throws -> SMBValidateNegotiateScriptTransport {
        SMBValidateNegotiateScriptTransport(inbound: try framed(resumeStatResponses(remoteSize: remoteSize)))
    }

    private func resumeStatResponses(remoteSize: UInt64) throws -> [[UInt8]] {
        try authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: hexBytes("102132435465768798a9babbdcddedef"), messageId: 4, treeId: 0x3344, size: remoteSize),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 7, treeId: 0)
        ]
    }

    func testUploadDirectoryDryRunFiltersRecursiveFiles() async throws {
        let localDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let nested = localDirectory.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: localDirectory.appendingPathComponent("keep.log"))
        try Data("b".utf8).write(to: localDirectory.appendingPathComponent("skip.tmp"))
        try Data("c".utf8).write(to: nested.appendingPathComponent("child.log"))
        try Data("d".utf8).write(to: nested.appendingPathComponent("skip.log"))
        defer { try? FileManager.default.removeItem(at: localDirectory) }
        let recorder = RecursiveActionRecorder()
        let transport = SMBValidateNegotiateScriptTransport(inbound: try idleSessionScript())
        let factory = TransportFactorySequence([transport]) { SMBValidateNegotiateScriptTransport(inbound: []) }

        try await SMBClient.uploadDirectory(
            host: "server",
            share: "share",
            path: "remote",
            localDirectory: localDirectory,
            dryRun: true,
            include: ["*.log"],
            exclude: ["nested/skip*"],
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: factory.make,
            onAction: { recorder.append($0) }
        )

        XCTAssertEqual(factory.makeCount, 1)
        XCTAssertFalse(try outboundFrames(transport, containCommand: SMB2Commands.create), "a dry run creates nothing")

        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .mkdir, path: "remote", relativePath: ""),
            SMBRecursiveAction(kind: .upload, path: "remote\\keep.log", relativePath: "keep.log"),
            SMBRecursiveAction(kind: .mkdir, path: "remote\\nested", relativePath: "nested"),
            SMBRecursiveAction(kind: .upload, path: "remote\\nested\\child.log", relativePath: "nested\\child.log")
        ])
    }

    func testUploadDirectoryResumeAsksTheServerOnlyAboutFilesThatPassTheFilters() async throws {
        let localDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: localDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: localDirectory) }
        for name in ["excluded.log", "other.txt"] {
            try Data("new".utf8).write(to: localDirectory.appendingPathComponent(name))
        }
        let transport = SMBValidateNegotiateScriptTransport(inbound: try idleSessionScript())
        let recorder = RecursiveActionRecorder()

        try await SMBClient.uploadDirectory(
            host: "server",
            share: "share",
            path: "",
            localDirectory: localDirectory,
            resume: true,
            include: ["*.log"],
            exclude: ["excluded*"],
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: { transport },
            onAction: { recorder.append($0) }
        )

        XCTAssertEqual(recorder.actions, [])
        XCTAssertFalse(try outboundFrames(transport, containCommand: SMB2Commands.create))
    }

    private func atomicStagingDirectories(in directory: URL, destinationName: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter {
            $0.hasPrefix(".\(destinationName).smbee-") && $0.hasSuffix(".tmp")
        }
    }
}
