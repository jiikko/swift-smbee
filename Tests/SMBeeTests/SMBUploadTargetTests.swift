import Foundation
import XCTest
@testable import SMBee

/// What an upload or a copy leaves at its destination when it ends (issue 192).
final class SMBUploadTargetTests: SMBeeTestCase, SMBeeTestHelpers {
    private var destinationId: [UInt8] { hexBytes("00112233445566778899aabbccddeeff") }
    private var reopenedId: [UInt8] { hexBytes("ffeeddccbbaa99887766554433221100") }
    private let treeId: UInt32 = 0x3344

    func testAtomicUploadWritesATemporaryFileAndRenamesItOverTheDestinationThroughTheSameHandle() async throws {
        let (transport, clientSession) = try makeClientSession([
            try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, createAction: 2),
            try smb2WriteResponse(count: 5, messageId: 1, treeId: treeId),
            try ok(SMB2Commands.flush, 2),
            try ok(SMB2Commands.setInfo, 3),
            try ok(SMB2Commands.close, 4)
        ])

        try await clientSession.upload(path: "dir\\file.bin", data: Array("hello".utf8), atomicReplace: true)

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requestCommands(requests), [
            SMB2Commands.create, SMB2Commands.write, SMB2Commands.flush, SMB2Commands.setInfo, SMB2Commands.close
        ])
        try assertTemporaryName(createRequestName(requests[0]), beside: "dir")
        XCTAssertEqual(readUInt32LE(requests[0], at: 88), 0x0001_0082, "WRITE_DATA | READ_ATTRIBUTES | DELETE, so the handle can rename")
        XCTAssertEqual(readUInt32LE(requests[0], at: 100), 0x0000_0002, "FILE_CREATE never opens another client's file")
        XCTAssertEqual(requests[3][67], 10, "FileRenameInformation")
        XCTAssertEqual(Array(requests[3][80..<96]), destinationId, "the rename goes through the handle that wrote the data")
        XCTAssertEqual(requests[3][96], 1, "overwrite replaces an existing destination")
        XCTAssertEqual(renameTarget(requests[3]), "dir\\file.bin")
        XCTAssertEqual(cleanupLog, [])
    }

    func testAtomicUploadFailureDeletesTheTemporaryFileByPathAndNeverTouchesTheDestination() async throws {
        let (transport, clientSession) = try makeClientSession([
            try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, createAction: 2),
            try status(SMB2Status.diskFull, SMB2Commands.write, 1),
            try ok(SMB2Commands.close, 2),
            try smb2CreateResponse(fileId: reopenedId, messageId: 3, treeId: treeId),
            try ok(SMB2Commands.close, 4)
        ])

        do {
            try await clientSession.upload(path: "file.bin", data: Array("hello".utf8), atomicReplace: true)
            XCTFail("expected the WRITE failure")
        } catch SMBError.diskFull {
            // Expected.
        }

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requestCommands(requests), [
            SMB2Commands.create, SMB2Commands.write, SMB2Commands.close, SMB2Commands.create, SMB2Commands.close
        ])
        let temporary = try createRequestName(requests[0])
        XCTAssertEqual(try createRequestName(requests[3]), temporary)
        XCTAssertNotEqual(readUInt32LE(requests[3], at: 104) & 0x0000_1000, 0, "the temporary file is opened delete-on-close")
        XCTAssertEqual(cleanupLog, [])
    }

    func testAtomicUploadNameCollisionOnTheRenameDeletesTheTemporaryFileAndThrowsTheCollision() async throws {
        let (transport, clientSession) = try makeClientSession([
            try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, createAction: 2),
            try smb2WriteResponse(count: 5, messageId: 1, treeId: treeId),
            try ok(SMB2Commands.flush, 2),
            try status(SMB2Status.objectNameCollision, SMB2Commands.setInfo, 3),
            try ok(SMB2Commands.close, 4),
            try smb2CreateResponse(fileId: reopenedId, messageId: 5, treeId: treeId),
            try ok(SMB2Commands.close, 6)
        ])

        do {
            try await clientSession.upload(path: "file.bin", data: Array("hello".utf8), overwrite: false, atomicReplace: true)
            XCTFail("expected the name collision")
        } catch SMBError.nameCollision {
            // Expected.
        }

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requestCommands(requests), [
            SMB2Commands.create, SMB2Commands.write, SMB2Commands.flush, SMB2Commands.setInfo,
            SMB2Commands.close, SMB2Commands.create, SMB2Commands.close
        ])
        XCTAssertEqual(requests[3][96], 0, "overwrite: false keeps an existing destination")
        XCTAssertEqual(try createRequestName(requests[5]), try createRequestName(requests[0]))
        XCTAssertEqual(cleanupLog, [])
    }

    /// A request from a cancelled task stops before it is sent (`enqueueRequest`), so a cleanup that inherited the caller's
    /// cancellation would lose its requests.
    func testAtomicUploadCancelledMidTransferStillDeletesTheTemporaryFile() async throws {
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(treeId: treeId) + [
            try smb2CreateResponse(fileId: destinationId, messageId: 4, treeId: treeId, createAction: 2),
            try smb2WriteResponse(count: 1, messageId: 5, treeId: treeId),
            try ok(SMB2Commands.close, 6),
            try smb2CreateResponse(fileId: reopenedId, messageId: 7, treeId: treeId),
            try ok(SMB2Commands.close, 8),
            try ok(SMB2Commands.treeDisconnect, 9),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 10, treeId: 0)
        ]))
        let clientSession = try await SMBClient.connect(
            host: "server",
            share: "share",
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: { transport }
        )
        let supplier = AsyncChunkSupplierRecorder(chunks: [])
        let uploadTask = Task {
            try await clientSession.upload(
                path: "cancelled.bin",
                atomicReplace: true,
                totalBytes: 2,
                nextChunk: { maxLength in
                    if supplier.recordRequest(maxLength: maxLength) == 1 { return [0x41] }
                    try await Task.sleep(for: .seconds(3_600))
                    return []
                }
            )
        }
        try await awaitWithTimeout("second chunk request") {
            while supplier.requestedSizes.count < 2 {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        uploadTask.cancel()

        do {
            try await uploadTask.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
            // Expected.
        }
        await clientSession.close()

        let requests = try unframed(transport.outbound).filter {
            guard let command = try? SMB2Header.decode($0).command else { return false }
            return [SMB2Commands.create, SMB2Commands.write, SMB2Commands.close].contains(command)
        }
        XCTAssertEqual(requestCommands(requests), [
            SMB2Commands.create, SMB2Commands.write, SMB2Commands.close, SMB2Commands.create, SMB2Commands.close
        ], "the cleanup runs although the caller was cancelled")
        XCTAssertEqual(try createRequestName(requests[3]), try createRequestName(requests[0]))
    }

    func testResumeAndAtomicReplaceTogetherAreRefusedBeforeAnythingIsSent() async throws {
        let (transport, clientSession) = try makeClientSession([])
        let fileURL = try writeTemporaryFile(bytes: Array("hello".utf8))
        defer { try? FileManager.default.removeItem(at: fileURL) }

        do {
            try await clientSession.upload(path: "file.bin", fileURL: fileURL, resume: true, atomicReplace: true)
            XCTFail("expected the combination to be refused")
        } catch SMBCodecError.invalidValue {
            // Expected.
        }

        XCTAssertTrue(try unframed(transport.outbound).isEmpty)
        XCTAssertEqual(cleanupLog, [])
    }

    func testALocalSourceThatCannotBeSentFailsTheUploadBeforeTheDestinationIsOpened() async throws {
        let directory = try makeScratchDirectory()
        let namedPipe = try SMBWatchedNamedPipe(in: directory)
        let pipe = Pipe()
        defer { try? pipe.fileHandleForReading.close() }
        try pipe.fileHandleForWriting.write(contentsOf: Data("from a pipe".utf8))
        let sources = [
            directory.path + "/missing",
            directory.path,
            namedPipe.path,
            "/dev/fd/\(pipe.fileHandleForReading.fileDescriptor)",
            try makeEndedTerminal(),
            "/dev/zero",
            // On Linux a regular file that says it holds 0 bytes; missing on other systems.
            "/proc/self/status"
        ]
        for source in sources {
            for option in ["none", "noOverwrite", "resume", "atomicReplace"] {
                let (transport, clientSession) = try makeClientSession([
                    try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, createAction: 3)
                ])

                do {
                    try await clientSession.upload(
                        path: "file.bin",
                        fileURL: URL(fileURLWithPath: source),
                        overwrite: option != "noOverwrite",
                        resume: option == "resume",
                        atomicReplace: option == "atomicReplace"
                    )
                    XCTFail("\(option): \(source) was uploaded")
                } catch {
                    XCTAssertFalse(error is SMBError, "\(option), \(source): \(error)")
                }

                XCTAssertTrue(
                    try unframed(transport.outbound).isEmpty,
                    "\(option), \(source): the CREATE of an overwriting upload would empty the destination"
                )
                XCTAssertEqual(cleanupLog, [], "\(option), \(source)")
            }
        }
        XCTAssertFalse(namedPipe.hadWaitingReader(), "opening a named pipe waits until someone writes to it")
    }

    /// An open that does not wait is not harmless either: a writer that waits at the pipe goes on, to a reader that is gone.
    func testTheKindOfALocalSourceIsRefusedWithoutOpeningIt() throws {
        guard geteuid() != 0 else { throw XCTSkip("root can open a mode 000 pipe") }
        let pipe = try makeScratchDirectory().appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0), 0)

        XCTAssertThrowsError(try SMBLocalFileUpload.openSource(pipe)) { error in
            XCTAssertTrue(error is SMBCodecError, "an open fails for want of permission: \(error)")
        }
    }

    func testASymbolicLinkToAFileCanBeUploaded() throws {
        let fileURL = try writeTemporaryFile(bytes: Array("hello".utf8))
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let link = try makeScratchDirectory().appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fileURL)

        XCTAssertNoThrow(try smbRequireUploadableFile(link))
    }

    func testAnUploadGoesByTheFileThatWasOpenedWhateverItsPathNames() throws {
        let fileURL = try writeTemporaryFile(bytes: [])
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let endedPipe = Pipe()
        defer { try? endedPipe.fileHandleForReading.close() }
        try endedPipe.fileHandleForWriting.close()

        XCTAssertThrowsError(try SMBLocalFileUpload(of: fileURL, handle: endedPipe.fileHandleForReading, onProgress: nil))
    }

    /// macOS gives `/dev` a new number at every start, a negative one about half of the time.
    func testASourceOnADeviceWithANegativeNumberIsTaken() throws {
        var status = stat()
        status.st_dev = dev_t(truncatingIfNeeded: -1)
        status.st_size = 5

        XCTAssertEqual(try SMBLocalFileSnapshot(status).size, 5)
    }

    /// On macOS every write to the device, of any process, changes the modification time of /dev/null.
    func testAnUploadOfTheNullDeviceLeavesAnEmptyFileWhileSomeoneWritesToTheDevice() async throws {
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, createAction: 3),
            try ok(SMB2Commands.flush, 1),
            try ok(SMB2Commands.close, 2)
        ]))
        let device = URL(fileURLWithPath: "/dev/null")
        let writer = try FileHandle(forWritingTo: device)
        defer { try? writer.close() }
        let busy = SMBFlushHookTransport(transport) { writer.write(Data("x".utf8)) }
        let clientSession = SMBClientSession(session: makeSession(busy), treeId: treeId)

        try await clientSession.upload(path: "file.bin", fileURL: device)

        XCTAssertEqual(
            requestCommands(try unframed(transport.outbound)),
            [SMB2Commands.create, SMB2Commands.flush, SMB2Commands.close]
        )
    }

    func testFailedUploadDeletesTheDestinationItCreatedWhenTheReopenedFileHasTheSameNumber() async throws {
        let (transport, clientSession) = try makeClientSession(try createdThenFailed(reopenedIndex: 0x1234) + [
            try ok(SMB2Commands.setInfo, 5),
            try ok(SMB2Commands.close, 6),
            try ok(SMB2Commands.close, 7)
        ])

        try await expectWriteFailure { try await clientSession.upload(path: "dir\\file.bin", data: Array("hello".utf8)) }

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requestCommands(requests), [
            SMB2Commands.create, SMB2Commands.write, SMB2Commands.queryInfo, SMB2Commands.create,
            SMB2Commands.queryInfo, SMB2Commands.setInfo, SMB2Commands.close, SMB2Commands.close
        ])
        XCTAssertEqual(requests[2][67], 6, "FileInternalInformation")
        XCTAssertEqual(Array(requests[2][88..<104]), destinationId, "the number is read through the handle that created the file")
        XCTAssertEqual(try createRequestName(requests[3]), "dir\\file.bin")
        XCTAssertEqual(readUInt32LE(requests[3], at: 88), 0x0001_0080)
        XCTAssertEqual(readUInt32LE(requests[3], at: 100), 0x0000_0001, "FILE_OPEN: a missing file is not created again")
        XCTAssertEqual(readUInt32LE(requests[3], at: 104), 0x0020_0040, "no delete-on-close; FILE_OPEN_REPARSE_POINT")
        XCTAssertEqual(Array(requests[4][88..<104]), reopenedId)
        XCTAssertEqual(requests[5][67], 13, "FileDispositionInformation")
        XCTAssertEqual(requests[5][96], 1, "DeletePending")
        XCTAssertEqual(Array(requests[5][80..<96]), reopenedId)
        XCTAssertEqual(Array(requests[6][72..<88]), destinationId, "our handle stays open until the check is done")
        XCTAssertEqual(Array(requests[7][72..<88]), reopenedId)
        XCTAssertEqual(cleanupLog, [])
    }

    func testFailedUploadKeepsADestinationThatThePathNoLongerNames() async throws {
        let (transport, clientSession) = try makeClientSession(try createdThenFailed(reopenedIndex: 0x9999) + [
            try ok(SMB2Commands.close, 5),
            try ok(SMB2Commands.close, 6)
        ])

        try await expectWriteFailure { try await clientSession.upload(path: "file.bin", data: Array("hello".utf8)) }

        XCTAssertEqual(requestCommands(try unframed(transport.outbound)), [
            SMB2Commands.create, SMB2Commands.write, SMB2Commands.queryInfo, SMB2Commands.create,
            SMB2Commands.queryInfo, SMB2Commands.close, SMB2Commands.close
        ])
        XCTAssertEqual(cleanupLog, ["[upload] cleanup_incomplete step=created_replaced file=00112233 error=none"])
    }

    func testFailedUploadKeepsTheDestinationWhenTheServerNumbersFilesZero() async throws {
        let (transport, clientSession) = try makeClientSession([
            try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, createAction: 2),
            try status(SMB2Status.diskFull, SMB2Commands.write, 1),
            try smb2QueryInfoResponse(payload: indexNumber(0), messageId: 2),
            try ok(SMB2Commands.close, 3)
        ])

        try await expectWriteFailure { try await clientSession.upload(path: "file.bin", data: Array("hello".utf8)) }

        XCTAssertEqual(requestCommands(try unframed(transport.outbound)), [
            SMB2Commands.create, SMB2Commands.write, SMB2Commands.queryInfo, SMB2Commands.close
        ])
        XCTAssertEqual(cleanupLog, ["[upload] cleanup_incomplete step=index_number_zero file=00112233 error=none"])
    }

    func testFailedUploadLeavesADestinationItOverwroteInsteadOfDeletingIt() async throws {
        let (transport, clientSession) = try makeClientSession([
            try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, createAction: 3),
            try status(SMB2Status.diskFull, SMB2Commands.write, 1),
            try ok(SMB2Commands.close, 2)
        ])

        try await expectWriteFailure { try await clientSession.upload(path: "file.bin", data: Array("hello".utf8)) }

        XCTAssertEqual(requestCommands(try unframed(transport.outbound)), [SMB2Commands.create, SMB2Commands.write, SMB2Commands.close])
        XCTAssertEqual(cleanupLog, [])
    }

    func testFailedResumeKeepsTheFileItCreatedForTheNextResume() async throws {
        let (transport, clientSession) = try makeClientSession([
            try status(SMB2Status.objectNameNotFound, SMB2Commands.create, 0),
            try smb2CreateResponse(fileId: destinationId, messageId: 1, treeId: treeId, createAction: 2),
            try status(SMB2Status.diskFull, SMB2Commands.write, 2),
            try ok(SMB2Commands.close, 3)
        ])
        let fileURL = try writeTemporaryFile(bytes: Array("hello".utf8))
        defer { try? FileManager.default.removeItem(at: fileURL) }

        try await expectWriteFailure { try await clientSession.upload(path: "file.bin", fileURL: fileURL, resume: true) }

        XCTAssertEqual(requestCommands(try unframed(transport.outbound)), [
            SMB2Commands.create, SMB2Commands.create, SMB2Commands.write, SMB2Commands.close
        ])
        XCTAssertEqual(cleanupLog, [])
    }

    func testAResumeOntoALargerFileIsRefusedAndOnlyClosesIt() async throws {
        try await assertResumeIsRefused("remote file is larger than local source", after: [
            try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, size: 6)
        ])
    }

    func testAResumeStopsWhenTheRemoteFileEndsBeforeTheSizeItWasOpenedWith() async throws {
        try await assertResumeIsRefused("remote upload resume prefix does not match local source", after: [
            try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, size: 2),
            try status(SMB2Status.endOfFile, SMB2Commands.read, 1)
        ])
    }

    func testAResumeStopsWhenTheRemoteFileGrewWhileItsStartWasCompared() async throws {
        try await assertResumeIsRefused("remote file changed during upload resume validation", after: [
            try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, size: 2),
            try smb2ReadResponse(Array("he".utf8), messageId: 1, treeId: treeId),
            try smb2QueryInfoResponse(size: 3, messageId: 2, treeId: treeId)
        ])
    }

    func testAFileThatChangesWhileItsUploadIsFlushedDoesNotReplaceTheDestination() async throws {
        @Sendable func setTime(of path: String, to seconds: Int) -> Bool {
            utimes(path, Array(repeating: timeval(tv_sec: seconds, tv_usec: 0), count: 2)) == 0
        }
        let changes: [(name: String, change: @Sendable (String) -> Bool)] = [
            ("another size, the same time", { truncate($0, 1) == 0 && setTime(of: $0, to: 1) }),
            ("the same size, another time", { setTime(of: $0, to: 2) })
        ]
        for (name, change) in changes {
            let transport = InMemoryTransport(inbound: try framed([
                try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, createAction: 2),
                try smb2WriteResponse(count: 5, messageId: 1, treeId: treeId),
                try ok(SMB2Commands.flush, 2),
                try ok(SMB2Commands.close, 3),
                try smb2CreateResponse(fileId: reopenedId, messageId: 4, treeId: treeId),
                try ok(SMB2Commands.close, 5)
            ]))
            let fileURL = try writeTemporaryFile(bytes: Array("hello".utf8))
            defer { try? FileManager.default.removeItem(at: fileURL) }
            XCTAssertTrue(setTime(of: fileURL.path, to: 1))
            let changing = SMBFlushHookTransport(transport) { XCTAssertTrue(change(fileURL.path), name) }
            let clientSession = SMBClientSession(session: makeSession(changing), treeId: treeId)

            do {
                try await clientSession.upload(path: "file.bin", fileURL: fileURL, atomicReplace: true)
                XCTFail("\(name): expected the changed file to fail the upload")
            } catch SMBCodecError.invalidValue(let message) {
                XCTAssertEqual(message, "local source file changed during upload", name)
            }

            XCTAssertEqual(requestCommands(try unframed(transport.outbound)), [
                SMB2Commands.create, SMB2Commands.write, SMB2Commands.flush, SMB2Commands.close, SMB2Commands.create, SMB2Commands.close
            ], name)
            XCTAssertEqual(cleanupLog, [], name)
        }
    }

    func testAtomicCopyRenamesItsTemporaryFileOverTheDestination() async throws {
        let sourceId = hexBytes("0102030405060708090a0b0c0d0e0f10")
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: sourceId, messageId: 0, treeId: treeId, size: 0),
            try smb2CreateResponse(fileId: destinationId, messageId: 1, treeId: treeId, createAction: 2),
            try ok(SMB2Commands.flush, 2),
            try ok(SMB2Commands.setInfo, 3),
            try ok(SMB2Commands.close, 4),
            try ok(SMB2Commands.close, 5)
        ]))
        let session = makeSession(transport)

        try await session.copyFile(treeId: treeId, fromPath: "source.txt", toPath: "dir\\copy.txt", overwrite: false, atomicReplace: true)

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requestCommands(requests), [
            SMB2Commands.create, SMB2Commands.create, SMB2Commands.flush,
            SMB2Commands.setInfo, SMB2Commands.close, SMB2Commands.close
        ])
        try assertTemporaryName(createRequestName(requests[1]), beside: "dir")
        XCTAssertEqual(renameTarget(requests[3]), "dir\\copy.txt")
        XCTAssertEqual(requests[3][96], 0)
        XCTAssertEqual(Array(requests[4][72..<88]), destinationId)
        XCTAssertEqual(Array(requests[5][72..<88]), sourceId)
        XCTAssertEqual(cleanupLog, [])
    }

    func testFailedFileUploadDeletesTheDestinationItCreated() async throws {
        let (transport, clientSession) = try makeClientSession(try createdThenFailed(reopenedIndex: 0x1234) + [
            try ok(SMB2Commands.setInfo, 5),
            try ok(SMB2Commands.close, 6),
            try ok(SMB2Commands.close, 7)
        ])
        let fileURL = try writeTemporaryFile(bytes: Array("hello".utf8))
        defer { try? FileManager.default.removeItem(at: fileURL) }

        try await expectWriteFailure { try await clientSession.upload(path: "file.bin", fileURL: fileURL) }

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requestCommands(requests), createdDeletedCommands)
        XCTAssertEqual(requests[5][67], 13, "FileDispositionInformation")
        XCTAssertEqual(cleanupLog, [])
    }

    func testFailedStreamingUploadDeletesTheDestinationItCreated() async throws {
        let (transport, clientSession) = try makeClientSession(try createdThenFailed(reopenedIndex: 0x1234) + [
            try ok(SMB2Commands.setInfo, 5),
            try ok(SMB2Commands.close, 6),
            try ok(SMB2Commands.close, 7)
        ])
        let supplier = AsyncChunkSupplierRecorder(chunks: [Array("hello".utf8), []])

        try await expectWriteFailure {
            try await clientSession.upload(path: "file.bin", totalBytes: 5, nextChunk: { supplier.nextChunk(maxLength: $0) })
        }

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requestCommands(requests), createdDeletedCommands)
        XCTAssertEqual(requests[5][67], 13, "FileDispositionInformation")
        XCTAssertEqual(cleanupLog, [])
    }

    func testStreamingUploadThatEndsEarlyFailsAndDeletesTheDestinationItCreated() async throws {
        let (transport, clientSession) = try makeClientSession([
            try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, createAction: 2),
            try smb2WriteResponse(count: 1, messageId: 1, treeId: treeId)
        ] + (try createdCleanup(from: 2, reopenedIndex: 0x1234)) + [
            try ok(SMB2Commands.setInfo, 5),
            try ok(SMB2Commands.close, 6),
            try ok(SMB2Commands.close, 7)
        ])
        let supplier = AsyncChunkSupplierRecorder(chunks: [[0x41], []])

        do {
            try await clientSession.upload(path: "file.bin", totalBytes: 5, nextChunk: { supplier.nextChunk(maxLength: $0) })
            XCTFail("expected a stream that supplies fewer bytes than totalBytes to fail")
        } catch SMBCodecError.invalidValue(let message) {
            XCTAssertEqual(message, "upload stream supplied 1 of 5 bytes")
        }

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requestCommands(requests), createdDeletedCommands, "no FLUSH; the destination it created is deleted")
        XCTAssertEqual(requests[5][67], 13, "FileDispositionInformation")
    }

    func testStreamingUploadThatSuppliesMoreThanTotalBytesFails() async throws {
        let (_, clientSession) = try makeClientSession([
            try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, createAction: 2),
            try smb2WriteResponse(count: 2, messageId: 1, treeId: treeId)
        ] + (try createdCleanup(from: 2, reopenedIndex: 0x1234)) + [
            try ok(SMB2Commands.setInfo, 5),
            try ok(SMB2Commands.close, 6),
            try ok(SMB2Commands.close, 7)
        ])
        let supplier = AsyncChunkSupplierRecorder(chunks: [[0x41, 0x42], []])

        do {
            try await clientSession.upload(path: "file.bin", totalBytes: 1, nextChunk: { supplier.nextChunk(maxLength: $0) })
            XCTFail("expected a stream that supplies more bytes than totalBytes to fail")
        } catch SMBCodecError.invalidValue(let message) {
            XCTAssertEqual(message, "upload stream supplied 2 of 1 bytes")
        }
    }

    func testAtomicStreamingUploadThatEndsEarlyIsNotRenamedOverTheDestination() async throws {
        let (transport, clientSession) = try makeClientSession([
            try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, createAction: 2),
            try smb2WriteResponse(count: 1, messageId: 1, treeId: treeId),
            try ok(SMB2Commands.close, 2),
            try smb2CreateResponse(fileId: reopenedId, messageId: 3, treeId: treeId),
            try ok(SMB2Commands.close, 4)
        ])
        let supplier = AsyncChunkSupplierRecorder(chunks: [[0x41], []])

        do {
            try await clientSession.upload(
                path: "file.bin",
                atomicReplace: true,
                totalBytes: 5,
                nextChunk: { supplier.nextChunk(maxLength: $0) }
            )
            XCTFail("expected the short stream to be refused")
        } catch SMBCodecError.invalidValue {
            // Expected.
        }

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requestCommands(requests), [
            SMB2Commands.create, SMB2Commands.write, SMB2Commands.close, SMB2Commands.create, SMB2Commands.close
        ], "no FLUSH or rename once the stream came up short")
        XCTAssertEqual(try createRequestName(requests[3]), try createRequestName(requests[0]))
        XCTAssertEqual(cleanupLog, [])
    }

    func testFailedAtomicCopyDeletesItsTemporaryFile() async throws {
        let sourceId = hexBytes("0102030405060708090a0b0c0d0e0f10")
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: sourceId, messageId: 0, treeId: treeId, size: 0),
            try smb2CreateResponse(fileId: destinationId, messageId: 1, treeId: treeId, createAction: 2),
            try status(SMB2Status.diskFull, SMB2Commands.flush, 2),
            try ok(SMB2Commands.close, 3),
            try smb2CreateResponse(fileId: reopenedId, messageId: 4, treeId: treeId),
            try ok(SMB2Commands.close, 5),
            try ok(SMB2Commands.close, 6)
        ]))
        let session = makeSession(transport)

        try await expectWriteFailure {
            try await session.copyFile(treeId: treeId, fromPath: "source.txt", toPath: "copy.txt", overwrite: true, atomicReplace: true)
        }

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requestCommands(requests), [
            SMB2Commands.create, SMB2Commands.create, SMB2Commands.flush,
            SMB2Commands.close, SMB2Commands.create, SMB2Commands.close, SMB2Commands.close
        ])
        XCTAssertEqual(try createRequestName(requests[4]), try createRequestName(requests[1]))
        XCTAssertEqual(Array(requests[6][72..<88]), sourceId)
        XCTAssertEqual(cleanupLog, [])
    }

    func testFailedCopyDeletesTheDestinationItCreated() async throws {
        let sourceId = hexBytes("0102030405060708090a0b0c0d0e0f10")
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: sourceId, messageId: 0, treeId: treeId, size: 0),
            try smb2CreateResponse(fileId: destinationId, messageId: 1, treeId: treeId, createAction: 2),
            try status(SMB2Status.diskFull, SMB2Commands.flush, 2)
        ] + (try createdCleanup(from: 3, reopenedIndex: 0x1234)) + [
            try ok(SMB2Commands.setInfo, 6),
            try ok(SMB2Commands.close, 7),
            try ok(SMB2Commands.close, 8),
            try ok(SMB2Commands.close, 9)
        ]))
        let session = makeSession(transport)

        try await expectWriteFailure {
            try await session.copyFile(treeId: treeId, fromPath: "source.txt", toPath: "copy.txt", overwrite: false, atomicReplace: false)
        }

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requestCommands(requests), [
            SMB2Commands.create, SMB2Commands.create, SMB2Commands.flush,
            SMB2Commands.queryInfo, SMB2Commands.create, SMB2Commands.queryInfo, SMB2Commands.setInfo,
            SMB2Commands.close, SMB2Commands.close, SMB2Commands.close
        ])
        XCTAssertEqual(requests[6][67], 13, "FileDispositionInformation")
        XCTAssertEqual(Array(requests[9][72..<88]), sourceId)
        XCTAssertEqual(cleanupLog, [])
    }

    func testTemporaryFileAlreadyGoneIsNotReportedAsLeftBehind() async throws {
        let (transport, clientSession) = try makeClientSession([
            try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, createAction: 2),
            try smb2WriteResponse(count: 5, messageId: 1, treeId: treeId),
            try ok(SMB2Commands.flush, 2),
            try status(SMB2Status.accessDenied, SMB2Commands.setInfo, 3),
            try ok(SMB2Commands.close, 4),
            try status(SMB2Status.objectNameNotFound, SMB2Commands.create, 5)
        ])

        do {
            try await clientSession.upload(path: "file.bin", data: Array("hello".utf8), atomicReplace: true)
            XCTFail("expected the rename failure")
        } catch SMBError.accessDenied {
            // Expected.
        }

        XCTAssertEqual(requestCommands(try unframed(transport.outbound)), [
            SMB2Commands.create, SMB2Commands.write, SMB2Commands.flush, SMB2Commands.setInfo, SMB2Commands.close, SMB2Commands.create
        ])
        XCTAssertEqual(cleanupLog.map(withoutTemporaryName), [
            "[upload] cleanup_unexpected step=temporary_missing file=00112233 temporary=<tmp> error=none"
        ])
    }

    func testFailedTemporaryDeleteIsLoggedByNameNotPath() async throws {
        let (_, clientSession) = try makeClientSession([
            try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, createAction: 2),
            try status(SMB2Status.diskFull, SMB2Commands.write, 1),
            try ok(SMB2Commands.close, 2),
            try status(SMB2Status.accessDenied, SMB2Commands.create, 3)
        ])

        try await expectWriteFailure {
            try await clientSession.upload(path: "secret\\file.bin", data: Array("hello".utf8), atomicReplace: true)
        }

        let lines = cleanupLog
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines.first?.hasPrefix("[upload] cleanup_incomplete step=delete_temporary file=00112233 temporary=.smbee-") == true, "\(lines)")
        XCTAssertFalse(lines.joined().contains("secret"), "no remote path in the log")
    }

    func testCleanupThatGetsNoAnswerIsCancelledAtTheCleanupTimeout() async throws {
        let transport = SMBValidateNegotiateScriptTransport(
            inbound: try framed(authenticatedTreeResponses(treeId: treeId) + [
                try smb2CreateResponse(fileId: destinationId, messageId: 4, treeId: treeId, createAction: 2),
                try status(SMB2Status.diskFull, SMB2Commands.write, 5)
            ]),
            // 7 on the wire: the scripted responses are numbered without the VALIDATE_NEGOTIATE request.
            unansweredRequests: [SMBWireRequestIdentity(messageId: 7, command: SMB2Commands.queryInfo)]
        )
        defer { transport.close() }
        // The session has no request timeout, so only the cleanup timeout can end the wait for the unanswered QUERY_INFO.
        let clock = SMBActivationTestClock()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            // Far longer than the waits below, so a cleanup timed on the real clock loses to them.
            cleanupTimeout: .seconds(600),
            // Longer than the cleanup timeout, so the cancelled QUERY_INFO is still waiting after the cleanup deadline.
            wireDrainGrace: .seconds(3600),
            sessionTime: clock.source,
            debugLogger: SMBSessionDebugLogger(
                configuration: SMBSessionDebugConfiguration(enabled: true, traceWire: false, traceWireFull: false),
                sink: { [log] in log.append($0) }
            )
        )
        try await session.connect()
        let clientSession = SMBClientSession(session: session, treeId: try await session.treeConnect(share: "share"))
        let sleepsBeforeUpload = clock.sleepCallCount
        let upload = Task {
            try await clientSession.upload(path: "file.bin", data: Array("hello".utf8))
        }
        defer { upload.cancel() }

        try await awaitWithTimeout("the cleanup's QUERY_INFO goes out") {
            while try !SMBTestWire.commands(transport.outbound).contains(SMB2Commands.queryInfo) {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        let deadlineRecords = await session.requestDeadlineCountForTesting()
        XCTAssertEqual(deadlineRecords, 0, "a cleanup request cancelled at the deadline waits for its final response")
        try await awaitWithTimeout("the cleanup deadline starts") {
            await clock.waitForSleepCount(atLeast: sleepsBeforeUpload + 1)
        }
        clock.advance(by: .seconds(600), resumeDueSleeps: true)
        // The deadline cancels the chain, and the cancelled QUERY_INFO waits for its final response until the wire drain ends.
        try await awaitWithTimeout("the cancelled QUERY_INFO starts its wire-drain timer") {
            await clock.waitForSleepCount(atLeast: sleepsBeforeUpload + 2)
        }
        // sleep-ok: negative check: the upload must not return while a request it sent may still be answered, and no event
        // marks "has not returned"; a version that returns at the deadline logs step=deadline within this window.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(cleanupLog.contains { $0.contains("step=deadline") }, "the upload waits for the request it sent")
        XCTAssertEqual(transport.closeCount, 0, "the connection outlives the cleanup deadline")
        XCTAssertFalse(try SMBTestWire.commands(transport.outbound).contains(SMB2Commands.close), "the CLOSE waits behind the QUERY_INFO")

        clock.advance(by: .seconds(3600), resumeDueSleeps: true)
        try await awaitWithTimeout("upload returns once the wire drain ends") {
            do {
                try await upload.value
                XCTFail("expected the WRITE failure")
            } catch SMBError.diskFull {
                // Expected.
            }
        }
        let steps = cleanupLog.compactMap { line in line.range(of: #"step=\S+"#, options: .regularExpression).map { String(line[$0]) } }
        XCTAssertEqual(steps, ["step=query_created", "step=deadline"], log.messages.joined(separator: "\n"))
        XCTAssertTrue(cleanupLog.last?.hasPrefix("[upload] cleanup_incomplete step=deadline") == true, "\(cleanupLog)")
        XCTAssertTrue(cleanupLog.last?.hasSuffix("error=SMBee.SMBTransportError: timedOut") == true, "\(cleanupLog)")
        XCTAssertGreaterThan(transport.closeCount, 0, "the wire-drain deadline ends the connection")
    }

    func testOneShotUploadPassesAtomicReplaceThrough() async throws {
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(treeId: treeId) + [
            try smb2CreateResponse(fileId: destinationId, messageId: 4, treeId: treeId, createAction: 2),
            try smb2WriteResponse(count: 5, messageId: 5, treeId: treeId),
            try ok(SMB2Commands.flush, 6),
            try ok(SMB2Commands.setInfo, 7),
            try ok(SMB2Commands.close, 8),
            try ok(SMB2Commands.treeDisconnect, 9),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 10, treeId: 0)
        ]))

        try await SMBClient.upload(
            host: "server",
            share: "share",
            path: "dir\\file.bin",
            data: Array("hello".utf8),
            atomicReplace: true,
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: { transport }
        )

        try assertAtomicUpload(transport, renamesOver: "dir\\file.bin")
    }

    // MARK: - The types on their own

    private struct BodyFailure: Error {}

    func testAnErrorOfTheBodyAbandonsTheTargetAndIsThrown() async throws {
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, createAction: 2),
            try ok(SMB2Commands.close, 1),
            try smb2CreateResponse(fileId: reopenedId, messageId: 2, treeId: treeId),
            try ok(SMB2Commands.close, 3)
        ]))

        do {
            try await withUploadTarget(
                on: makeSession(transport),
                treeId: treeId,
                path: "file.bin",
                .whole(overwrite: true, atomicReplace: true)
            ) { _ in throw BodyFailure() }
            XCTFail("the body's error must be thrown")
        } catch is BodyFailure {
        }

        XCTAssertEqual(requestCommands(try unframed(transport.outbound)), [
            SMB2Commands.create, SMB2Commands.close, SMB2Commands.create, SMB2Commands.close
        ])
        XCTAssertEqual(cleanupLog, [])
    }

    func testTheTemporaryFileIsDeletedOnTheConnectionThatReplacedTheFirst() async throws {
        let newTreeId: UInt32 = 0x5566
        let first = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, createAction: 2),
            try ok(SMB2Commands.close, 1)
        ]))
        let second = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: reopenedId, messageId: 0, treeId: newTreeId),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 1, treeId: newTreeId)
        ]))
        let current = makeSession(second)

        do {
            try await withUploadTarget(
                on: makeSession(first),
                treeId: treeId,
                path: "file.bin",
                .whole(overwrite: true, atomicReplace: true),
                reconnected: { (current, newTreeId) },
                { _ in throw BodyFailure() }
            )
            XCTFail("the body's error must be thrown")
        } catch is BodyFailure {
        }

        let onTheFirst = try unframed(first.outbound)
        let onTheSecond = try unframed(second.outbound)
        XCTAssertEqual(requestCommands(onTheFirst), [SMB2Commands.create, SMB2Commands.close])
        XCTAssertEqual(requestCommands(onTheSecond), [SMB2Commands.create, SMB2Commands.close])
        XCTAssertEqual(onTheSecond.map { try? SMB2Header.decode($0).treeId }, [newTreeId, newTreeId])
        XCTAssertEqual(try createRequestName(XCTUnwrap(onTheSecond.first)), try createRequestName(XCTUnwrap(onTheFirst.first)))
        XCTAssertEqual(cleanupLog, [])
    }

    func testALocalFileIsSentFromItsStartWhereverItsHandleStands() async throws {
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, createAction: 2),
            try smb2WriteResponse(count: 5, messageId: 1, treeId: treeId),
            try ok(SMB2Commands.flush, 2),
            try ok(SMB2Commands.close, 3)
        ]))
        let fileURL = try writeTemporaryFile(bytes: Array("hello".utf8))
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        _ = try handle.readToEnd()
        let file = try SMBLocalFileUpload(of: fileURL, handle: handle, onProgress: nil)

        try await withUploadTarget(
            on: makeSession(transport),
            treeId: treeId,
            path: "file.bin",
            .whole(overwrite: true, atomicReplace: false)
        ) { try await file.write(to: $0) }

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requestCommands(requests), [SMB2Commands.create, SMB2Commands.write, SMB2Commands.flush, SMB2Commands.close])
        XCTAssertEqual(try writePayload(from: XCTUnwrap(requests.dropFirst().first)), Array("hello".utf8))
    }

    // MARK: - Helpers

    private func ok(_ command: UInt16, _ messageId: UInt64) throws -> [UInt8] {
        try smb2StatusResponse(status: SMB2Status.success, command: command, messageId: messageId, treeId: treeId)
    }

    private func status(_ status: UInt32, _ command: UInt16, _ messageId: UInt64) throws -> [UInt8] {
        try smb2StatusResponse(status: status, command: command, messageId: messageId, treeId: treeId)
    }

    /// CREATE that made the file, a failed WRITE, then the number read through our handle (0x1234), the second open of
    /// the path, and the number read through it.
    private func createdThenFailed(reopenedIndex: UInt64) throws -> [[UInt8]] {
        [
            try smb2CreateResponse(fileId: destinationId, messageId: 0, treeId: treeId, createAction: 2),
            try status(SMB2Status.diskFull, SMB2Commands.write, 1)
        ] + (try createdCleanup(from: 2, reopenedIndex: reopenedIndex))
    }

    /// The cleanup of a created destination up to the second query, starting at `messageId`.
    private func createdCleanup(from messageId: UInt64, reopenedIndex: UInt64) throws -> [[UInt8]] {
        [
            try smb2QueryInfoResponse(payload: indexNumber(0x1234), messageId: messageId),
            try smb2CreateResponse(fileId: reopenedId, messageId: messageId + 1, treeId: treeId),
            try smb2QueryInfoResponse(payload: indexNumber(reopenedIndex), messageId: messageId + 2)
        ]
    }

    /// A created destination whose upload failed: the number through our handle, the second open, the number through it,
    /// DeletePending, and both closes.
    private var createdDeletedCommands: [UInt16?] {
        [
            SMB2Commands.create, SMB2Commands.write, SMB2Commands.queryInfo, SMB2Commands.create,
            SMB2Commands.queryInfo, SMB2Commands.setInfo, SMB2Commands.close, SMB2Commands.close
        ]
    }

    private func withoutTemporaryName(_ line: String) -> String {
        line.replacingOccurrences(of: #"\.smbee-[0-9A-F-]{36}\.tmp"#, with: "<tmp>", options: .regularExpression)
    }

    private func indexNumber(_ value: UInt64) -> [UInt8] {
        var payload = Array(repeating: UInt8(0), count: 8)
        writeUInt64LE(value, to: &payload, at: 0)
        return payload
    }

    private func expectWriteFailure(_ operation: () async throws -> Void) async throws {
        do {
            try await operation()
            XCTFail("expected the WRITE failure")
        } catch SMBError.diskFull {
            // Expected.
        }
    }

    /// Resumes an upload of "hello" and expects it to end with `message` and a CLOSE, right after the requests that
    /// `responses` answer.
    private func assertResumeIsRefused(
        _ message: String,
        after responses: [[UInt8]],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let (transport, clientSession) = try makeClientSession(responses + [try ok(SMB2Commands.close, UInt64(responses.count))])
        let fileURL = try writeTemporaryFile(bytes: Array("hello".utf8))
        defer { try? FileManager.default.removeItem(at: fileURL) }

        do {
            try await clientSession.upload(path: "file.bin", fileURL: fileURL, resume: true)
            XCTFail("expected the resume to be refused", file: file, line: line)
        } catch SMBCodecError.invalidValue(let refusal) {
            XCTAssertEqual(refusal, message, file: file, line: line)
        }

        let answered = responses.map { try? SMB2Header.decode($0).command }
        XCTAssertEqual(requestCommands(try unframed(transport.outbound)), answered + [SMB2Commands.close], file: file, line: line)
        XCTAssertEqual(cleanupLog, [], file: file, line: line)
    }

    /// The scripted transport refuses a request it has no response for before recording it in `outbound`, and the cleanup
    /// only logs its failures. So an unexpected cleanup request shows up in this log, not in `outbound`.
    private let log = SMBTraceLogCapture()

    private var cleanupLog: [String] {
        log.messages.filter { $0.hasPrefix("[upload] cleanup_") }.map { line in
            line.replacingOccurrences(of: #"session=\S+ "#, with: "", options: .regularExpression)
        }
    }

    private func makeSession(
        _ transport: SMBTransport,
        cleanupTimeoutSleeper: (@Sendable (Duration) async throws -> Void)? = nil
    ) -> SMBSession {
        SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey,
            cleanupTimeoutSleeper: cleanupTimeoutSleeper,
            debugLogger: SMBSessionDebugLogger(
                configuration: SMBSessionDebugConfiguration(enabled: true, traceWire: false, traceWireFull: false),
                sink: { [log] in log.append($0) }
            )
        )
    }

    private func makeClientSession(_ responses: [[UInt8]]) throws -> (InMemoryTransport, SMBClientSession) {
        let transport = InMemoryTransport(inbound: try framed(responses))
        return (transport, SMBClientSession(session: makeSession(transport), treeId: treeId))
    }
}

/// Runs `beforeFlush` when the client sends a FLUSH, before the request can be answered.
private final class SMBFlushHookTransport: SMBTransport {
    private let inner: SMBTransport
    private let beforeFlush: @Sendable () -> Void

    init(_ inner: SMBTransport, beforeFlush: @escaping @Sendable () -> Void) {
        self.inner = inner
        self.beforeFlush = beforeFlush
    }

    func connect(host: String, port: UInt16) async throws {
        try await inner.connect(host: host, port: port)
    }

    func send(_ bytes: [UInt8]) async throws {
        if try SMB2Header.decode(Array(bytes.dropFirst(4))).command == SMB2Commands.flush { beforeFlush() }
        try await inner.send(bytes)
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        try await inner.receive(maxLength: maxLength)
    }

    func close() {
        inner.close()
    }
}
