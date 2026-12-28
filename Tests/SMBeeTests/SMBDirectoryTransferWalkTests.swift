import Foundation
@testable import SMBee
import XCTest

/// What a recursive download or upload does with each entry it meets, on the session of its caller (issue 0326).
final class SMBDirectoryTransferWalkTests: SMBeeTestCase, SMBeeTestHelpers {
    private typealias Answer = (_ messageId: UInt64) throws -> [UInt8]

    private let treeId: UInt32 = 0x3344
    private let handle = Array(repeating: UInt8(0xAA), count: 16)
    private let recorder = RecursiveActionRecorder()

    // MARK: - Download

    func testDownloadStopsAtAnEntryNameThatIsNotOneName() async throws {
        for name in ["../outside.txt", "nested\\file.txt"] {
            let destination = try makeScratchDirectory().appendingPathComponent("downloaded")
            let (transport, session) = try makeSession(listing([entry(name, size: 5)]))

            do {
                try await session.downloadDirectory(path: "remote", localDirectory: destination, continueOnError: true)
                XCTFail("expected \(name) to be refused")
            } catch SMBCodecError.invalidValue(let message) {
                XCTAssertTrue(message.hasPrefix("invalid directory entry name"), message)
            }

            XCTAssertEqual(try createdNames(transport), ["remote"], name)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [], name)
        }
    }

    func testDownloadRefusesATreeDeeperThanTheLimit() async throws {
        let (transport, session) = try makeSession((0...SMBPath.maxRecursionDepth).flatMap { _ in listing([directory("d")]) })

        do {
            try await session.downloadDirectory(path: "remote", localDirectory: makeScratchDirectory(), dryRun: true)
            XCTFail("expected the depth to be refused")
        } catch SMBError.invalidRecursion {
        }

        XCTAssertEqual(try createdNames(transport).count, SMBPath.maxRecursionDepth + 1, "a directory past the limit was listed")
    }

    func testDownloadRecordsNamesItCannotDecodeAndGoesOn() async throws {
        let destination = try makeScratchDirectory()
        let undecodable = SMBTestWire.makeDirectoryEntry(name: "", isDirectory: false, nextOffset: 128, rawName: [0x00, 0xD8])
        let (_, session) = try makeSession(listing([undecodable, entry("a.txt", size: 5)]) + download("alpha"))

        do {
            try await session.downloadDirectory(path: "remote", localDirectory: destination, continueOnError: true)
            XCTFail("a download that left an entry out must not end as complete")
        } catch SMBError.recursiveOperationIncomplete(let failures) {
            XCTAssertEqual(failures.map(\.path), ["remote"])
        }

        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("a.txt"), encoding: .utf8), "alpha")
    }

    func testDownloadStopsBeforeTheNextEntryOnceItIsCancelled() async throws {
        let (_, session) = try makeSession(listing([entry("a.txt", next: 128), entry("b.txt")]))
        let destination = try makeScratchDirectory()

        await assertCancelled(after: "a.txt") { onAction in
            try await session.downloadDirectory(path: "remote", localDirectory: destination, dryRun: true, onAction: onAction)
        }
    }

    func testAtomicDownloadReportsThePathsOfTheDestination() async throws {
        let destination = try makeScratchDirectory().appendingPathComponent("downloaded")
        let (_, session) = try makeSession(
            listing([directory("sub", next: 128), entry("a.txt", size: 5)]) + listing([entry("b.txt", size: 4)]) + download("beta") + download("alpha")
        )

        try await session.downloadDirectory(path: "remote", localDirectory: destination, atomic: true, onAction: recorder.append)

        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .mkdir, path: destination.path, relativePath: ""),
            SMBRecursiveAction(kind: .mkdir, path: destination.appendingPathComponent("sub").path, relativePath: "sub"),
            SMBRecursiveAction(kind: .download, path: destination.appendingPathComponent("sub/b.txt").path, relativePath: "sub\\b.txt"),
            SMBRecursiveAction(kind: .download, path: destination.appendingPathComponent("a.txt").path, relativePath: "a.txt")
        ])
    }

    /// The listing gives a directory the size 0. Taking the local file for the finished directory would leave its files out
    /// of a download that ends as complete.
    func testResumedDownloadDoesNotTakeAnEmptyLocalFileForAFinishedDirectory() async throws {
        let destination = try makeScratchDirectory()
        try Data().write(to: destination.appendingPathComponent("sub"))
        let (_, session) = try makeSession(listing([directory("sub")]) + listing([entry("a.txt")]))

        try await session.downloadDirectory(path: "remote", localDirectory: destination, resume: true, dryRun: true, onAction: recorder.append)

        XCTAssertEqual(recorder.actions.map(\.kind), [.mkdir, .mkdir, .download])
    }

    func testDownloadThatSkipsExistingFilesReportsTheProgressOfTheOthers() async throws {
        let (_, session) = try makeSession(listing([entry("a.txt", size: 5)]) + download("alpha"))
        let progress = TransferProgressCollector()

        try await session.downloadDirectory(
            path: "remote", localDirectory: makeScratchDirectory(), skipExisting: true, onProgress: progress.append
        )

        XCTAssertEqual(progress.snapshots.last?.bytesTransferred, 5)
    }

    func testDownloadRecordsAFileThatRanOutOfThePerFileTimeoutAndGoesOn() async throws {
        let destination = try makeScratchDirectory()
        let listed = listing([entry("a-slow.txt", size: 1, next: 128), entry("b-denied.txt", size: 1)])

        try await assertTheSlowFileIsRecorded(listed + [nil, denied], failures: ["remote\\a-slow.txt", "remote\\b-denied.txt"]) { transport in
            try await SMBClient.downloadDirectory(
                host: "server", share: "share", path: "remote", localDirectory: destination,
                continueOnError: true, perFileTimeout: .milliseconds(1),
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: { transport }
            )
        }
    }

    // MARK: - Upload

    func testUploadGoesIntoADirectoryThatExistsAndWritesEachFileUnderItsOwnName() async throws {
        let (transport, session) = try makeSession([taken] + upload(byteCount: 5))

        try await session.uploadDirectory(path: "dst", localDirectory: makeLocalFiles(["a.txt": "alpha"]), onAction: recorder.append)

        XCTAssertEqual(try createdNames(transport), ["dst", "dst\\a.txt"])
        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .mkdir, path: "dst", relativePath: ""),
            SMBRecursiveAction(kind: .upload, path: "dst\\a.txt", relativePath: "a.txt")
        ])
    }

    func testUploadOfARootThatIsNotADirectoryChangesNothingOnTheServer() async throws {
        let local = try makeLocalFiles(["a.txt": "alpha"])
        let link = local.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: makeLocalFiles(["b.txt": "beta"]))
        let roots = [local.appendingPathComponent("missing"), local.appendingPathComponent("a.txt"), link]
        for root in roots {
            for option in ["none", "skipExisting", "resume", "dryRun", "continueOnError"] {
                let (transport, session) = try makeSession([taken])

                do {
                    try await session.uploadDirectory(
                        path: "dst",
                        localDirectory: root,
                        continueOnError: option == "continueOnError",
                        skipExisting: option == "skipExisting",
                        resume: option == "resume",
                        dryRun: option == "dryRun",
                        onAction: recorder.append
                    )
                    XCTFail("\(option): the upload of \(root.lastPathComponent) ended as complete")
                } catch {
                    XCTAssertFalse(error is SMBError, "\(option), \(root.lastPathComponent): \(error)")
                }

                XCTAssertEqual(try createdNames(transport), [], "\(option), \(root.lastPathComponent)")
                XCTAssertEqual(recorder.actions, [], "\(option), \(root.lastPathComponent)")
            }
        }
    }

    /// On macOS a `URL` keeps the first answer of `resourceValues`, whatever takes its name later.
    func testALocalDirectoryIsListedAfterItsURLNamedAFile() throws {
        let name = try makeLocalFiles(["name": ""]).appendingPathComponent("name")
        XCTAssertThrowsError(try smbLocalDirectoryChildren(of: name))
        try FileManager.default.removeItem(atPath: name.path)
        try FileManager.default.createDirectory(atPath: name.path, withIntermediateDirectories: false)

        XCTAssertEqual(try smbLocalDirectoryChildren(of: name), [])
    }

    func testUploadMakesNoDirectoryForALocalOneItCannotSend() async throws {
        let local = try makeLocalFiles(["a.txt": "alpha", "b/x\\y.txt": ""])
        let (transport, session) = try makeSession([taken] + upload(byteCount: 5) + [taken])

        do {
            try await session.uploadDirectory(path: "dst", localDirectory: local, continueOnError: true, onAction: recorder.append)
            XCTFail("expected the name with a backslash to be refused")
        } catch SMBError.recursiveOperationIncomplete(let failures) {
            XCTAssertEqual(failures.map(\.path), ["dst\\b"])
        }

        XCTAssertEqual(try createdNames(transport), ["dst", "dst\\a.txt"])
        XCTAssertEqual(recorder.actions.map(\.path), ["dst", "dst\\a.txt"])
    }

    func testUploadThatContinuesOnErrorsGoesPastANamedPipe() async throws {
        let local = try makeLocalFiles(["z.txt": "alpha"])
        let pipe = try SMBWatchedNamedPipe(in: local)
        let (transport, session) = try makeSession([taken] + upload(byteCount: 5))

        do {
            try await session.uploadDirectory(path: "dst", localDirectory: local, continueOnError: true, onAction: recorder.append)
            XCTFail("an upload that left the pipe out must not end as complete")
        } catch SMBError.recursiveOperationIncomplete(let failures) {
            XCTAssertEqual(failures.map(\.path), ["dst\\pipe"])
        }

        XCTAssertEqual(try createdNames(transport), ["dst", "dst\\z.txt"])
        XCTAssertFalse(pipe.hadWaitingReader(), "opening a named pipe waits until someone writes to it")
    }

    func testUploadThatSkipsExistingItemsLeavesADirectoryThatExists() async throws {
        let (transport, session) = try makeSession([taken])

        try await session.uploadDirectory(
            path: "dst", localDirectory: makeLocalFiles(["a.txt": "alpha"]), skipExisting: true, onAction: recorder.append
        )

        XCTAssertEqual(try createdNames(transport), ["dst"])
        XCTAssertEqual(recorder.actions, [SMBRecursiveAction(kind: .skip, path: "dst", relativePath: "")])
    }

    func testUploadThatSkipsExistingItemsStillFailsOnADirectoryItCannotSend() async throws {
        let (transport, session) = try makeSession([taken])

        do {
            try await session.uploadDirectory(
                path: "", localDirectory: makeLocalFiles(["b/x\\y.txt": ""]), skipExisting: true, onAction: recorder.append
            )
            XCTFail("expected the name with a backslash to be refused")
        } catch SMBCodecError.invalidValue {
        }

        XCTAssertEqual(try createdNames(transport), [])
        XCTAssertEqual(recorder.actions, [])
    }

    func testUploadThatSkipsExistingItemsStillFailsOnAFileTheServerDenies() async throws {
        let (_, session) = try makeSession([denied])

        do {
            try await session.uploadDirectory(
                path: "", localDirectory: makeLocalFiles(["a.txt": "alpha"]), skipExisting: true, onAction: recorder.append
            )
            XCTFail("expected the denied CREATE")
        } catch SMBError.accessDenied {
        }

        XCTAssertEqual(recorder.actions, [])
    }

    func testUploadNamesAFailedFileByItsRemotePath() async throws {
        let (_, session) = try makeSession([taken, denied])

        do {
            try await session.uploadDirectory(path: "dst", localDirectory: makeLocalFiles(["a.txt": "alpha"]), continueOnError: true)
            XCTFail("expected the denied CREATE")
        } catch SMBError.recursiveOperationIncomplete(let failures) {
            XCTAssertEqual(failures.map(\.path), ["dst\\a.txt"])
        }
    }

    func testUploadStopsBeforeTheNextFileOnceItIsCancelled() async throws {
        let (_, session) = try makeSession([])
        let localDirectory = try makeLocalFiles(["a.txt": "alpha", "b.txt": "beta"])

        await assertCancelled(after: "a.txt") { onAction in
            try await session.uploadDirectory(path: "", localDirectory: localDirectory, dryRun: true, onAction: onAction)
        }
    }

    func testUploadRecordsAFileThatRanOutOfThePerFileTimeoutAndGoesOn() async throws {
        let localDirectory = try makeLocalFiles(["a-slow.txt": "s", "b-denied.txt": "d"])

        try await assertTheSlowFileIsRecorded([nil, denied], failures: ["a-slow.txt", "b-denied.txt"]) { transport in
            try await SMBClient.uploadDirectory(
                host: "server", share: "share", path: "", localDirectory: localDirectory,
                continueOnError: true, perFileTimeout: .milliseconds(1),
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: { transport }
            )
        }
    }

    func testResumedUploadDoesNotTakeADirectoryOfTheSameSizeForTheUploadedFile() async throws {
        let (_, session) = try makeSession(stat(size: 5, attributes: 0x10))

        do {
            try await session.uploadDirectory(
                path: "", localDirectory: makeLocalFiles(["a.txt": "alpha"]), overwrite: false, resume: true, onAction: recorder.append
            )
            XCTFail("expected the taken name to be refused")
        } catch SMBError.nameCollision {
        }

        XCTAssertEqual(recorder.actions, [])
    }

    func testDryRunOfAResumedUploadPlansToSkipAFileThatDiffersWhenItMayNotReplaceIt() async throws {
        let (_, session) = try makeSession(stat(size: 1))

        try await session.uploadDirectory(
            path: "", localDirectory: makeLocalFiles(["a.txt": "alpha"]), overwrite: false, skipExisting: true, resume: true, dryRun: true,
            onAction: recorder.append
        )

        XCTAssertEqual(recorder.actions, [SMBRecursiveAction(kind: .skip, path: "a.txt", relativePath: "a.txt")])
    }

    // MARK: - Helpers

    private func assertCancelled(
        after relativePath: String,
        by operation: (@escaping @Sendable (SMBRecursiveAction) -> Void) async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let recorder = recorder
        do {
            try await operation { action in
                recorder.append(action)
                if action.relativePath == relativePath { withUnsafeCurrentTask { $0?.cancel() } }
            }
            XCTFail("expected the cancellation to end the walk", file: file, line: line)
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)", file: file, line: line)
        }
        XCTAssertEqual(recorder.actions.last?.relativePath, relativePath, file: file, line: line)
    }

    /// The nil among `answers` is the CREATE of the first file: it stays unanswered until that file's time is up. The same as
    /// `SMBRecursiveItemFailureTests` checks for a copy.
    private func assertTheSlowFileIsRecorded(
        _ answers: [Answer?],
        failures expected: [String],
        by operation: @escaping @Sendable (SMBValidateNegotiateScriptTransport) async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let firstMessageId: UInt64 = 4
        let slow = try XCTUnwrap(answers.firstIndex { $0 == nil })
        // The scripted MessageIds leave out VALIDATE_NEGOTIATE, which takes one on the wire.
        let slowCreate = SMBWireRequestIdentity(messageId: firstMessageId + UInt64(slow) + 1, command: SMB2Commands.create)
        let teardown = [status(SMB2Status.success, SMB2Commands.treeDisconnect), status(SMB2Status.success, SMB2Commands.logoff)]
        let scripted = try (answers + teardown).enumerated().compactMap { try $1?(firstMessageId + UInt64($0)) }
        let transport = SMBValidateNegotiateScriptTransport(
            inbound: try framed(authenticatedTreeResponses() + scripted),
            unansweredRequests: [slowCreate],
            answersCancelOfUnansweredRequests: true
        )
        defer { transport.close() }
        let timers = SMBPerFileTimerScript(transport: transport, firesAfter: slowCreate)

        do {
            try await SMBOperationDeadline.$sleeperForTesting.withValue(timers.sleep) {
                try await smbIssue102AwaitWithTimeout("the walk ends") { try await operation(transport) }
            }
            XCTFail("expected recursiveOperationIncomplete", file: file, line: line)
        } catch SMBError.recursiveOperationIncomplete(let failures) {
            XCTAssertEqual(failures.map(\.path), expected, file: file, line: line)
            XCTAssertEqual(failures.first?.message, String(describing: SMBTransportError.timedOut), file: file, line: line)
        }
        XCTAssertEqual(timers.callCount, 2, "the second file ran under its own per-file timer", file: file, line: line)
    }

    private func makeLocalFiles(_ contents: [String: String]) throws -> URL {
        let directory = try makeScratchDirectory()
        for (path, text) in contents {
            let file = directory.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        return directory
    }

    private func createdNames(_ transport: InMemoryTransport) throws -> [String] {
        try unframed(transport.outbound).filter { try SMB2Header.decode($0).command == SMB2Commands.create }.map(createRequestName)
    }

    private func entry(_ name: String, size: UInt64 = 0, next: UInt32 = 0) -> [UInt8] {
        SMBTestWire.makeDirectoryEntry(name: name, isDirectory: false, fileSize: size, nextOffset: next)
    }

    private func directory(_ name: String, next: UInt32 = 0) -> [UInt8] {
        SMBTestWire.makeDirectoryEntry(name: name, isDirectory: true, nextOffset: next)
    }

    private var denied: Answer { status(SMB2Status.accessDenied, SMB2Commands.create) }
    private var taken: Answer { status(SMB2Status.objectNameCollision, SMB2Commands.create) }
    private var closed: Answer { status(SMB2Status.success, SMB2Commands.close) }

    private func status(_ status: UInt32, _ command: UInt16) -> Answer {
        { try self.smb2StatusResponse(status: status, command: command, messageId: $0, treeId: self.treeId) }
    }

    private func opened(size: UInt64 = 0, attributes: UInt32 = 0) -> Answer {
        { try self.smb2CreateResponse(fileId: self.handle, messageId: $0, treeId: self.treeId, size: size, attributes: attributes) }
    }

    private func listing(_ entries: [[UInt8]]) -> [Answer] {
        [
            opened(),
            { try self.smb2QueryDirectoryResponse(entries: entries, messageId: $0, treeId: self.treeId) },
            status(SMB2Status.noMoreFiles, SMB2Commands.queryDirectory),
            closed
        ]
    }

    private func download(_ text: String) -> [Answer] {
        [opened(size: UInt64(text.utf8.count)), { try self.smb2ReadResponse(Array(text.utf8), messageId: $0, treeId: self.treeId) }, closed]
    }

    private func upload(byteCount: Int) -> [Answer] {
        [
            opened(),
            { try self.smb2WriteResponse(count: byteCount, messageId: $0, treeId: self.treeId) },
            status(SMB2Status.success, SMB2Commands.flush),
            closed
        ]
    }

    private func stat(size: UInt64, attributes: UInt32 = 0) -> [Answer] {
        [opened(size: size, attributes: attributes), closed]
    }

    /// The transport refuses a request it has no answer for, so one the walk should not send fails the test.
    private func makeSession(_ answers: [Answer]) throws -> (InMemoryTransport, SMBClientSession) {
        let transport = InMemoryTransport(inbound: try framed(answers.enumerated().map { try $1(UInt64($0)) }))
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )
        return (transport, SMBClientSession(session: session, treeId: treeId))
    }
}
