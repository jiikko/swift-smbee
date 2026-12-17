import Foundation
@testable import SMBee
@testable import smbcli
import XCTest

/// `--atomic-replace` of `smbcli put` / `cp` / `mput` reaches the library's `atomicReplace` (issue 251): the transfer
/// writes `.smbee-<UUID>.tmp` beside the destination and renames it over the destination.
final class SMBCLIAtomicReplaceTests: SMBeeTestCase, SMBeeTestHelpers {
    private let treeId: UInt32 = 0x3344
    private let share = "smb://user:pass@server/share"

    func testPutAndMputUploadThroughATemporaryFileOnlyWithTheFlag() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let file = local.appendingPathComponent("a.txt")
        try Data("hello".utf8).write(to: file)

        let commands: [(name: String, run: ([String]) async throws -> Void)] = [
            ("put", { try await Put.parse([file.path, "\(self.share)/a.txt"] + $0).run() }),
            ("put --progress", { try await Put.parse([file.path, "\(self.share)/a.txt", "--progress"] + $0).run() }),
            ("mput", { try await MPut.parse([local.path, "*.txt", self.share] + $0).run() })
        ]
        for command in commands {
            let atomic = try uploadTransport(atomic: true)
            try await run(command.run, ["--atomic-replace"], on: atomic)
            try assertAtomicUpload(atomic, renamesOver: "a.txt")

            let plain = try uploadTransport(atomic: false)
            try await run(command.run, [], on: plain)
            try assertWritesInPlace(plain, path: "a.txt", "\(command.name) without the flag")
        }
    }

    func testSinglePutProgressChangesOnlyStderrAndEndsBeforeVerification() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let file = local.appendingPathComponent("a.txt")
        let contents = Data("hello".utf8)
        try contents.write(to: file)

        for progress in [false, true] {
            for sizeMatches in [true, false] {
                try await checkSinglePut(file: file, contents: contents, progress: progress, sizeMatches: sizeMatches)
            }
        }
    }

    func testSinglePutEndsTheProgressLineWhenTheUploadFailsAfterWriting() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let file = local.appendingPathComponent("a.txt")
        try Data("hello".utf8).write(to: file)
        let upload = try scriptedTransport([
            SMB2Commands.create, SMB2Commands.write, SMB2Commands.flush, Self.renameCollision,
            SMB2Commands.close, SMB2Commands.create, SMB2Commands.close
        ])
        let output = SinglePutOutput()
        do {
            try await run({ args in
                try await Put.parse([file.path, "\(self.share)/a.txt"] + args).run(singleFileOutput: output.writer)
            }, ["--atomic-replace", "--no-replace", "--progress", "--verify", "size", "--json"], on: upload)
            XCTFail("a rename collision must fail")
        } catch SMBError.nameCollision {
            // The upload wrote its bytes and opened a progress line, but did not reach verification.
        }
        XCTAssertEqual(try commands(upload), [
            SMB2Commands.create, SMB2Commands.write, SMB2Commands.flush, SMB2Commands.setInfo,
            SMB2Commands.close, SMB2Commands.create, SMB2Commands.close
        ])
        assertFinishedProgressLine(output.events[...])
    }

    private func checkSinglePut(file: URL, contents: Data, progress: Bool, sizeMatches: Bool) async throws {
        let path = "parent/a.txt"
        let smbPath = "parent\\a.txt"
        let parents = try scriptedTransport([SMB2Commands.create, SMB2Commands.close])
        let upload = try uploadTransport(atomic: false)
        let verify = try scriptedTransport([sizeMatches ? Self.createFiveBytes : SMB2Commands.create, SMB2Commands.close])
        let output = SinglePutOutput()
        let made = LockedCounter()
        let factory = TransportFactorySequence([parents, upload, verify]) { SMBValidateNegotiateScriptTransport(inbound: []) }
        SMBTransportTestOverride.factory = {
            made.increment()
            if made.value == 3 { output.record(.verifyStarted) }
            return factory.make()
        }
        defer { SMBTransportTestOverride.factory = nil }

        let args = [file.path, "\(share)/\(path)", "--create-dirs", "--verify", "size", "--json"] + (progress ? ["--progress"] : [])
        do {
            try await Put.parse(args).run(singleFileOutput: output.writer)
            XCTAssertTrue(sizeMatches, "a size mismatch must fail")
        } catch let failure as SMBCLIVerificationFailure {
            XCTAssertFalse(sizeMatches, "unexpected mismatch: \(failure)")
            XCTAssertEqual(failure.path, smbPath)
            XCTAssertEqual(cliErrorOutcome(failure).code, SMBCLIExitCode.other)
        }

        XCTAssertEqual(made.value, 3)
        XCTAssertEqual(try commands(parents), [SMB2Commands.create, SMB2Commands.close])
        XCTAssertEqual(try commands(upload), [SMB2Commands.create, SMB2Commands.write, SMB2Commands.flush, SMB2Commands.close])
        XCTAssertEqual(try commands(verify), [SMB2Commands.create, SMB2Commands.close])
        XCTAssertEqual(try firstCreateName(parents), "parent")
        XCTAssertEqual(try firstCreateName(upload), smbPath)
        XCTAssertEqual(try firstCreateName(verify), smbPath)
        let writes = try unframed(upload.outbound).filter { try SMB2Header.decode($0).command == SMB2Commands.write }
        XCTAssertEqual(try writes.map(writePayload(from:)), [Array(contents)])

        let events = output.events
        let verifyStart = try XCTUnwrap(events.firstIndex(of: .verifyStarted))
        if progress {
            assertFinishedProgressLine(events[..<verifyStart])
        } else {
            XCTAssertEqual(verifyStart, 0, "no output when progress is off and verification has not begun")
        }
        let afterVerify = Array(events.dropFirst(verifyStart + 1))
        if sizeMatches {
            XCTAssertEqual(afterVerify.count, 1)
            guard case let .stdout(data) = afterVerify.first else { return XCTFail("expected one success JSON object") }
            let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(result["ok"] as? Bool, true)
            XCTAssertEqual(result["command"] as? String, "put")
            XCTAssertEqual(result["path"] as? String, smbPath)
            XCTAssertTrue(data.suffix(1).elementsEqual([0x0A]))
        } else {
            XCTAssertTrue(afterVerify.isEmpty, "a mismatch must not emit success JSON or a late progress line")
        }
    }

    private func assertFinishedProgressLine(_ updates: ArraySlice<SinglePutOutput.Event>) {
        XCTAssertGreaterThan(updates.count, 1, "at least one progress update and the closing newline")
        XCTAssertEqual(updates.last, .stderr("\n"))
        for event in updates.dropLast() {
            guard case let .stderr(line) = event else { return XCTFail("unexpected output before the closing newline: \(event)") }
            XCTAssertTrue(line.hasPrefix("\rtransferred "))
        }
    }

    private func firstCreateName(_ transport: SMBValidateNegotiateScriptTransport) throws -> String {
        let frames = try unframed(transport.outbound)
        let create = try XCTUnwrap(frames.first { try SMB2Header.decode($0).command == SMB2Commands.create })
        return try createRequestName(create)
    }

    func testCpCopiesThroughATemporaryFileOnlyWithTheFlag() async throws {
        try requireURLCredential()
        let copy: ([String]) async throws -> Void = { try await Copy.parse(["\(self.share)/a.txt", "\(self.share)/b.txt", "--replace"] + $0).run() }

        let atomic = try copyTransport(atomic: true)
        try await run(copy, ["--atomic-replace"], on: atomic)
        try assertAtomicCopy(atomic, from: "a.txt", renamesOver: "b.txt")

        let plain = try copyTransport(atomic: false)
        try await run(copy, [], on: plain)
        try assertWritesInPlace(plain, path: "b.txt", "cp without the flag", skippingSource: "a.txt")
    }

    /// The flag does not decide whether an existing destination may be replaced: the rename sends ReplaceIfExists = 0
    /// where the command would not replace without the flag.
    func testTheRenameReplacesOnlyWhereTheCommandWouldWithoutTheFlag() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let file = local.appendingPathComponent("a.txt")
        try Data("hello".utf8).write(to: file)

        let put = try uploadTransport(atomic: true)
        try await run({ try await Put.parse([file.path, "\(self.share)/a.txt", "--no-replace"] + $0).run() }, ["--atomic-replace"], on: put)
        try assertRename(put, to: "a.txt", replaceIfExists: 0, "put --no-replace")

        let copy = try copyTransport(atomic: true)
        try await run({ try await Copy.parse(["\(self.share)/a.txt", "\(self.share)/b.txt"] + $0).run() }, ["--atomic-replace"], on: copy)
        try assertRename(copy, to: "b.txt", replaceIfExists: 0, "cp without --replace")

        // --no-overwrite asks the server for each name first (not found here), then uploads.
        let mput = try scriptedTransport([
            Self.createNotFound,
            SMB2Commands.create, SMB2Commands.write, SMB2Commands.flush, SMB2Commands.setInfo, SMB2Commands.close
        ])
        try await run({ try await MPut.parse([local.path, "*.txt", self.share, "--no-overwrite"] + $0).run() }, ["--atomic-replace"], on: mput)
        try assertRename(mput, to: "a.txt", replaceIfExists: 0, "mput --no-overwrite")
    }

    func testTheOneShotCopiesPassAtomicReplaceThrough() async throws {
        let credential = SMBCredential(username: "user", password: "pass")
        let viaSMBee = try copyTransport(atomic: true)
        try await run({ _ in
            try await SMBee.copy(host: "server", credentialProvider: { credential }, share: "share", fromPath: "a.txt", toPath: "b.txt", overwrite: true, atomicReplace: true)
        }, [], on: viaSMBee)
        try assertAtomicCopy(viaSMBee, from: "a.txt", renamesOver: "b.txt")

        let viaClient = try copyTransport(atomic: true)
        try await SMBClient.copy(
            host: "server", share: "share", fromPath: "a.txt", toPath: "b.txt", overwrite: true, atomicReplace: true,
            credentialProvider: { credential }, makeTransport: { viaClient }
        )
        try assertAtomicCopy(viaClient, from: "a.txt", renamesOver: "b.txt")
    }

    func testTheFlagIsRefusedWithRecursiveTransfersAndASingleFileResume() throws {
        let cases: [(name: String, parse: () throws -> Void)] = [
            ("put --resume", { _ = try Put.parse(["/tmp/in", "\(self.share)/a.txt", "--atomic-replace", "--resume"]) }),
            ("put -r", { _ = try Put.parse(["/tmp/in", "\(self.share)/dir", "--atomic-replace", "--recursive"]) }),
            ("cp -r", { _ = try Copy.parse(["\(self.share)/a", "\(self.share)/b", "--atomic-replace", "--recursive"]) })
        ]
        for (name, parse) in cases {
            XCTAssertThrowsError(try parse(), name) { error in
                XCTAssertTrue(Put.message(for: error).contains("--atomic-replace cannot be used with"), "\(name): \(error)")
            }
        }
        XCTAssertNoThrow(try Put.parse(["/tmp/in", "\(share)/a.txt", "--atomic-replace", "--no-replace"]))
        XCTAssertNoThrow(try MPut.parse(["/tmp/in", "*.txt", share, "--atomic-replace", "--no-overwrite", "--recursive"]))
    }

    // MARK: - mput --no-overwrite asks the server whether a name is taken (issue 140)

    func testMPutNoOverwriteSkipsANameTheServerHasAndCountsACollisionAtUploadAsASkip() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        try Data("hello".utf8).write(to: local.appendingPathComponent("a.txt"))
        let mput = { (transport: SMBValidateNegotiateScriptTransport, options: [String]) in
            try await self.run({ _ in try await MPut.parse([local.path, "*.txt", self.share, "--no-overwrite"] + options).run() }, [], on: transport)
        }

        // A plain upload sends no stat: its FILE_CREATE fails on a taken name (a file, a directory, or a name differing in
        // case: the server decides), and that is a skip, not a failure.
        let plain = try scriptedTransport([Self.createCollision])
        try await mput(plain, [])
        XCTAssertEqual(try commands(plain), [SMB2Commands.create], "one CREATE, skipped")

        // A dry run sends no CREATE, so it asks with a stat; the stat finds the name.
        let taken = try scriptedTransport([SMB2Commands.create, SMB2Commands.close])
        try await mput(taken, ["--dry-run"])
        XCTAssertEqual(try commands(taken), [SMB2Commands.create, SMB2Commands.close], "skipped without an upload")

        // An atomic upload asks first; another client creates the name before the rename, which then collides. The
        // temporary file is deleted (CLOSE, then a delete-on-close CREATE and CLOSE) and the file counts as a skip.
        let raced = try scriptedTransport([
            Self.createNotFound, SMB2Commands.create, SMB2Commands.write, SMB2Commands.flush, Self.renameCollision,
            SMB2Commands.close, SMB2Commands.create, SMB2Commands.close
        ])
        try await mput(raced, ["--atomic-replace"])
        XCTAssertEqual(
            try commands(raced),
            [
                SMB2Commands.create, SMB2Commands.create, SMB2Commands.write, SMB2Commands.flush, SMB2Commands.setInfo,
                SMB2Commands.close, SMB2Commands.create, SMB2Commands.close
            ],
            "the collision was a skip, and the temporary file was closed and deleted"
        )

        // A stat that fails for another reason stops the batch instead of reading as a free name.
        let denied = try scriptedTransport([Self.createAccessDenied])
        do {
            try await mput(denied, ["--dry-run"])
            XCTFail("access denied was read as a free name")
        } catch let failure as SMBCLIFileFailure {
            guard case SMBError.accessDenied = failure.underlying else { return XCTFail("\(failure.underlying)") }
            XCTAssertEqual(failure.path, "a.txt")
        }
        XCTAssertEqual(try commands(denied), [SMB2Commands.create], "nothing was uploaded")
    }

    // MARK: - mput makes each parent directory once (issue 203)

    func testRecursiveMPutMakesEachParentOnceAndConfirmsAnExistingOneIsADirectory() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        try FileManager.default.createDirectory(at: local.appendingPathComponent("sub/deep"), withIntermediateDirectories: true)
        for name in ["sub/a.txt", "sub/b.txt", "sub/deep/c.txt"] {
            try Data("hello".utf8).write(to: local.appendingPathComponent(name))
        }
        let upload = [SMB2Commands.create, SMB2Commands.write, SMB2Commands.flush, SMB2Commands.close]
        // "sub" exists: its MKDIR collides and one stat finds a directory. "sub\\deep" is made. b.txt and c.txt ask
        // nothing about "sub" again.
        let transport = try scriptedTransport(
            [Self.createCollision, Self.createDirectory, SMB2Commands.close] + upload
                + upload
                + [SMB2Commands.create, SMB2Commands.close] + upload
        )
        try await run({ _ in try await MPut.parse([local.path, "*.txt", self.share, "--recursive"]).run() }, [], on: transport)
        let creates = try unframed(transport.outbound)
            .filter { (try? SMB2Header.decode($0).command) == SMB2Commands.create }
            .map { try createRequestName($0) }
        XCTAssertEqual(creates, ["sub", "sub", "sub\\a.txt", "sub\\b.txt", "sub\\deep", "sub\\deep\\c.txt"])
    }

    /// Drive the actual mput parent loop without requiring a local filesystem that can store both spellings (issue 273).
    func testMPutChecksEachParentSpellingOnceEvenWhenTheServerFoldsNames() async throws {
        let nfc = "root\\caf\u{E9}"
        let nfd = "root\\cafe\u{301}"
        let make = [SMB2Commands.create, SMB2Commands.close]
        let existing = [Self.createCollision, Self.createDirectory, SMB2Commands.close]
        for foldsNames in [false, true] {
            let transport = try scriptedTransport(make + make + (foldsNames ? existing : make))
            let session = try await SMBClient.connect(
                host: "server", share: "share", credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: { transport }
            )
            try await awaitWithTimeout(seconds: 10, "mput parent spellings") {
                try await withBatchSession(session) {
                    let parents = RemoteParentDirectoryMaker(session: session, namesFailedDirectory: true)
                    for path in [nfc, nfd] {
                        try await parents.makeParents(of: path + "\\a.txt")
                        try await parents.makeParents(of: path + "\\b.txt")
                    }
                }
            }
            let names = try unframed(transport.outbound)
                .filter { try SMB2Header.decode($0).command == SMB2Commands.create }
                .map { Array(try createRequestName($0).utf8) }
            // If the second MKDIR collided, stat must open that exact spelling once to confirm it is a directory.
            let expected = foldsNames ? ["root", nfc, nfd, nfd] : ["root", nfc, nfd]
            XCTAssertEqual(names, expected.map { Array($0.utf8) })
        }
    }

    func testMPutStopsWhenAParentNameIsAFile() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        try FileManager.default.createDirectory(at: local.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: local.appendingPathComponent("sub/a.txt"))
        let transport = try scriptedTransport([Self.createCollision, SMB2Commands.create, SMB2Commands.close])
        do {
            try await run({ _ in try await MPut.parse([local.path, "*.txt", self.share, "--recursive"]).run() }, [], on: transport)
            XCTFail("a file named like the parent was read as the directory")
        } catch let failure as SMBCLIFileFailure {
            // STATUS_OBJECT_PATH_NOT_FOUND, the status Samba gives a CREATE through a file: the exit code stays 4.
            guard case SMBError.notFound = failure.underlying else { return XCTFail("\(failure.underlying)") }
            XCTAssertEqual(SMBCLIExitCode.code(for: SMBFailureKind(failure.underlying)), SMBCLIExitCode.notFound)
            XCTAssertEqual(failure.path, "sub")
        }
        XCTAssertEqual(
            try commands(transport),
            [SMB2Commands.create, SMB2Commands.create, SMB2Commands.close],
            "nothing was uploaded"
        )
    }

    // MARK: - --verify reads every file on one session (issue 203)

    /// The transfer itself succeeds, but independent readback reports a different size. Not calling verification,
    /// checking a directory instead, or verifying the wrong remote path must not pass this test (issue 283).
    func testRecursiveCommandsActuallyReadBackTheTransferredFile() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let source = local.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: source.appendingPathComponent("a.txt"))
        let create = SMB2Commands.create
        let close = SMB2Commands.close
        let flush = SMB2Commands.flush
        let cases: [(transfer: [UInt16], verification: [UInt16], names: [String], command: () async throws -> Void)] = [
            ([create, Self.oneEmptyEntry, Self.endOfDirectory, close, create, close],
             [Self.createFiveBytes, close], ["src\\a.txt"], {
                 try await Get.parse([self.share + "/src", local.appendingPathComponent("out").path, "-r", "--verify", "size"]).run()
             }),
            ([create, close, create, SMB2Commands.write, flush, close],
             [create, close], ["dst\\a.txt"], {
                 try await Put.parse([source.path, self.share + "/dst", "-r", "--verify", "size"]).run()
             }),
            ([create, create, close, Self.oneEmptyEntry, create, create, flush, close, close, Self.endOfDirectory, close],
             [create, close, Self.createFiveBytes, close], ["src\\a.txt", "dst\\a.txt"], {
                 try await Copy.parse([self.share + "/src", self.share + "/dst", "-r", "--verify", "size"]).run()
             })
        ]
        // Each command gets a transfer connection and one independent readback session.
        for test in cases {
            let verification = try scriptedTransport(test.verification)
            let factory = TransportFactorySequence([try scriptedTransport(test.transfer), verification]) {
                SMBValidateNegotiateScriptTransport(inbound: [])
            }
            SMBTransportTestOverride.factory = factory.make
            defer { SMBTransportTestOverride.factory = nil }
            do {
                try await test.command()
                XCTFail("a readback mismatch must fail: \(test.names)")
            } catch let failure as SMBCLIVerificationFailure {
                XCTAssertTrue(failure.reason.contains("size verification failed"), "\(failure)")
            }
            XCTAssertEqual(factory.makeCount, 2)
            XCTAssertEqual(try unframed(verification.outbound)
                .filter { try SMB2Header.decode($0).command == create }
                .map { try createRequestName($0) }, test.names)
        }
    }

    func testRecursiveReadbackWithNoMatchingActionsDoesNotConnect() async throws {
        let endpoint = try SMBURLParser.parseReadURL("smb://server/share/src")
        let options = try TransportOptions.parse([])
        let factory = TransportFactorySequence([]) { SMBValidateNegotiateScriptTransport(inbound: []) }
        SMBTransportTestOverride.factory = factory.make
        defer { SMBTransportTestOverride.factory = nil }
        for actions in [[], [SMBRecursiveAction(kind: .download, path: "other")]] {
            try await verifyRecursiveUploads(
                mode: .size, continueOnError: false, actions: actions, endpoint: endpoint, credential: .anonymous,
                localDirectory: FileManager.default.temporaryDirectory, transport: options
            )
            try await verifyRecursiveCopies(
                mode: .hash, continueOnError: false, actions: actions, source: endpoint, destination: endpoint,
                credential: .anonymous, transport: options
            )
        }
        XCTAssertEqual(factory.makeCount, 0)
    }

    func testRecursiveVerifyReadsEveryFileOnOneConnection() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        for name in ["a.txt", "b.txt"] {
            try Data("hello".utf8).write(to: local.appendingPathComponent(name))
        }
        let (endpoint, credential) = try makeReadEndpointAndCredential(url: share + "/dir", auth: AuthOptions.parse([]))
        let transport = try TransportOptions.parse([])
        let stat = [Self.createFiveBytes, SMB2Commands.close]
        let uploads = try scriptedTransport(stat + stat)
        try await run({ _ in
            try await verifyRecursiveUploads(
                mode: .size,
                continueOnError: false,
                actions: [
                    SMBRecursiveAction(kind: .copy, path: "other"), // must not be opened or validated
                    SMBRecursiveAction(kind: .upload, path: "dir\\a.txt", relativePath: "a.txt"),
                    SMBRecursiveAction(kind: .skip, path: "skipped"),
                    SMBRecursiveAction(kind: .upload, path: "dir\\b.txt", relativePath: "b.txt")
                ],
                endpoint: endpoint,
                credential: credential,
                localDirectory: local,
                transport: transport
            )
        }, [], on: uploads)

        let copies = try scriptedTransport(stat + stat + stat + stat)
        let (destination, _) = try makeReadEndpointAndCredential(url: share + "/copy", auth: AuthOptions.parse([]))
        try await run({ _ in
            try await verifyRecursiveCopies(
                mode: .size,
                continueOnError: false,
                actions: [SMBRecursiveAction(kind: .copy, path: "copy\\a.txt", relativePath: "a.txt"), SMBRecursiveAction(kind: .copy, path: "copy\\b.txt", relativePath: "b.txt")],
                source: endpoint,
                destination: destination,
                credential: credential,
                transport: transport
            )
        }, [], on: copies)
        let names = try unframed(copies.outbound)
            .filter { (try? SMB2Header.decode($0).command) == SMB2Commands.create }
            .map { try createRequestName($0) }
        XCTAssertEqual(names, ["dir\\a.txt", "copy\\a.txt", "dir\\b.txt", "copy\\b.txt"])
    }

    func testRecursiveVerifyChecksAFileAgainOnANewConnectionAfterALoss() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        for name in ["a.txt", "b.txt"] {
            try Data("hello".utf8).write(to: local.appendingPathComponent(name))
        }
        let (endpoint, credential) = try makeReadEndpointAndCredential(url: share + "/dir", auth: AuthOptions.parse([]))
        let stat = [Self.createFiveBytes, SMB2Commands.close]
        // The first connection answers a.txt and then closes; b.txt is checked on the second.
        let transports = [try scriptedTransport(stat, teardown: false), try scriptedTransport(stat)]
        let made = LockedCounter()
        SMBTransportTestOverride.factory = {
            let index = made.value
            made.increment()
            return transports[min(index, transports.count - 1)]
        }
        defer { SMBTransportTestOverride.factory = nil }
        try await verifyRecursiveUploads(
            mode: .size,
            continueOnError: false,
            actions: [SMBRecursiveAction(kind: .upload, path: "dir\\a.txt", relativePath: "a.txt"), SMBRecursiveAction(kind: .upload, path: "dir\\b.txt", relativePath: "b.txt")],
            endpoint: endpoint,
            credential: credential,
            localDirectory: local,
            transport: try TransportOptions.parse([])
        )
        XCTAssertEqual(made.value, 2, "one new connection after the loss")
        let names = try unframed(transports[1].outbound)
            .filter { (try? SMB2Header.decode($0).command) == SMB2Commands.create }
            .map { try createRequestName($0) }
        XCTAssertEqual(names, ["dir\\b.txt"])
    }

    /// Drive the parsed recursive command, not just a reader. A lost readback transport must not re-run the upload or
    /// repeat checks that already passed. Later files use the replacement connection before it is closed (issue 283).
    func testRecursivePutReusesTheReplacementReadbackSessionWithoutRepeatingEarlierWork() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        for name in ["a.txt", "b.txt", "c.txt"] {
            try Data("hello".utf8).write(to: local.appendingPathComponent(name))
        }

        let create = SMB2Commands.create
        let close = SMB2Commands.close
        let upload = [create, SMB2Commands.write, SMB2Commands.flush, close]
        let stat = [Self.createFiveBytes, close]
        let transfer = try scriptedTransport([create, close] + upload + upload + upload)
        let firstReadback = try scriptedTransport(stat, teardown: false)
        let replacementReadback = try scriptedTransport(stat + stat)
        let factory = TransportFactorySequence([transfer, firstReadback, replacementReadback]) {
            SMBValidateNegotiateScriptTransport(inbound: [])
        }
        SMBTransportTestOverride.factory = factory.make
        defer { SMBTransportTestOverride.factory = nil }

        try await Put.parse([local.path, share + "/dir", "-r", "--verify", "size"]).run()
        XCTAssertEqual(factory.makeCount, 3, "one upload, one readback, one replacement")
        XCTAssertEqual(try commands(transfer), [create, close] + upload + upload + upload)
        XCTAssertEqual(try commands(replacementReadback), [create, close, create, close])
        let requests = try unframed(replacementReadback.outbound)
        let paths = try requests.filter { try SMB2Header.decode($0).command == create }.map(createRequestName)
        XCTAssertEqual(paths, ["dir\\b.txt", "dir\\c.txt"], "retry b, then verify c on that connection")
        XCTAssertEqual(try requests.suffix(2).map { try SMB2Header.decode($0).command }, [SMB2Commands.treeDisconnect, SMB2Commands.logoff])
    }

    // MARK: - Helpers

    /// Script entries for a CREATE the server refuses.
    private static let createNotFound: UInt16 = 0xFFF0
    private static let createCollision: UInt16 = 0xFFF1
    private static let createAccessDenied: UInt16 = 0xFFF2
    /// A rename (SET_INFO) the server refuses because the name is taken.
    private static let renameCollision: UInt16 = 0xFFF3
    /// The CREATE of a stat of a directory.
    private static let createDirectory: UInt16 = 0xFFF4
    /// The CREATE of a stat of a 5-byte file.
    private static let createFiveBytes: UInt16 = 0xFFF5
    private static let oneEmptyEntry: UInt16 = 0xFFF6
    private static let endOfDirectory: UInt16 = 0xFFF7

    /// The commands the client sent after the tree connect, without the validate-negotiate IOCTL and the teardown.
    private func commands(_ transport: SMBValidateNegotiateScriptTransport) throws -> [UInt16] {
        let sent = try unframed(transport.outbound).compactMap { try? SMB2Header.decode($0).command }
        let start = try XCTUnwrap(sent.firstIndex(of: SMB2Commands.treeConnect)) + 1
        let setup: Set<UInt16> = [SMB2Commands.ioctl, SMB2Commands.treeDisconnect, SMB2Commands.logoff]
        return sent[start...].filter { !setup.contains($0) }
    }

    private func requireURLCredential() throws {
        guard ProcessInfo.processInfo.environment["SMB_PASSWORD"] == nil, ProcessInfo.processInfo.environment["SMB_NT_HASH"] == nil else {
            throw XCTSkip("SMB_PASSWORD / SMB_NT_HASH would supply a credential other than the URL's")
        }
    }

    private func makeLocalDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-cli-atomic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func run(
        _ command: ([String]) async throws -> Void,
        _ options: [String],
        on transport: SMBValidateNegotiateScriptTransport
    ) async throws {
        let made = LockedCounter()
        SMBTransportTestOverride.factory = {
            made.increment()
            return transport
        }
        defer { SMBTransportTestOverride.factory = nil }
        try await command(options)
        XCTAssertEqual(made.value, 1, "the command connected through the scripted transport once")
    }

    /// A 5-byte upload: CREATE, WRITE, FLUSH, (atomic) the rename, CLOSE, and the teardown.
    private func uploadTransport(atomic: Bool) throws -> SMBValidateNegotiateScriptTransport {
        try scriptedTransport([SMB2Commands.create, SMB2Commands.write, SMB2Commands.flush] + (atomic ? [SMB2Commands.setInfo] : []) + [SMB2Commands.close])
    }

    /// An empty source, so the copy sends no chunk: CREATE of the source, CREATE of the destination,
    /// FLUSH, (atomic) the rename, the two CLOSEs, and the teardown.
    private func copyTransport(atomic: Bool) throws -> SMBValidateNegotiateScriptTransport {
        try scriptedTransport(
            [SMB2Commands.create, SMB2Commands.create, SMB2Commands.flush]
                + (atomic ? [SMB2Commands.setInfo] : [])
                + [SMB2Commands.close, SMB2Commands.close]
        )
    }

    /// Without `teardown` the script ends after `commands`, so the next request finds the connection closed.
    private func scriptedTransport(_ commands: [UInt16], teardown: Bool = true) throws -> SMBValidateNegotiateScriptTransport {
        var responses = try authenticatedTreeResponses(treeId: treeId)
        for (index, command) in (commands + (teardown ? [SMB2Commands.treeDisconnect, SMB2Commands.logoff] : [])).enumerated() {
            let messageId = UInt64(4 + index)
            switch command {
            case Self.oneEmptyEntry:
                responses.append(try smb2QueryDirectoryResponse(entries: [
                    SMBTestWire.makeDirectoryEntry(name: "a.txt", isDirectory: false, fileSize: 0, nextOffset: 0)
                ], messageId: messageId, treeId: treeId))
            case Self.endOfDirectory:
                responses.append(try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: messageId, treeId: treeId))
            case Self.createNotFound, Self.createCollision, Self.createAccessDenied:
                let status = [
                    Self.createNotFound: SMB2Status.objectNameNotFound,
                    Self.createCollision: SMB2Status.objectNameCollision,
                    Self.createAccessDenied: SMB2Status.accessDenied
                ][command] ?? SMB2Status.success
                responses.append(try smb2StatusResponse(status: status, command: SMB2Commands.create, messageId: messageId, treeId: treeId))
            case Self.renameCollision:
                responses.append(
                    try smb2StatusResponse(status: SMB2Status.objectNameCollision, command: SMB2Commands.setInfo, messageId: messageId, treeId: treeId)
                )
            case SMB2Commands.create:
                responses.append(try smb2CreateResponse(fileId: Array(repeating: UInt8(index), count: 16), messageId: messageId, treeId: treeId, createAction: 2))
            case SMB2Commands.write:
                responses.append(try smb2WriteResponse(count: 5, messageId: messageId, treeId: treeId))
            case Self.createFiveBytes, Self.createDirectory:
                responses.append(try smb2CreateResponse(
                    fileId: Array(repeating: UInt8(index), count: 16),
                    messageId: messageId,
                    treeId: treeId,
                    size: command == Self.createFiveBytes ? 5 : 0,
                    attributes: command == Self.createDirectory ? 0x10 : 0
                ))
            default:
                responses.append(try smb2StatusResponse(status: SMB2Status.success, command: command, messageId: messageId, treeId: command == SMB2Commands.logoff ? 0 : treeId))
            }
        }
        return SMBValidateNegotiateScriptTransport(inbound: try framed(responses), credential: SMBCredential(username: "user", password: "pass"))
    }

    private func assertAtomicCopy(_ transport: SMBValidateNegotiateScriptTransport, from source: String, renamesOver name: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let requests = try unframed(transport.outbound)
        let creates = requests.filter { (try? SMB2Header.decode($0).command) == SMB2Commands.create }
        XCTAssertEqual(creates.count, 2, file: file, line: line)
        XCTAssertEqual(try createRequestName(creates[0]), source, file: file, line: line)
        assertTemporaryName(try createRequestName(creates[1]), beside: "", file: file, line: line)
        let rename = try XCTUnwrap(requests.first { (try? SMB2Header.decode($0).command) == SMB2Commands.setInfo }, file: file, line: line)
        XCTAssertEqual(rename[67], 10, "FileRenameInformation", file: file, line: line)
        XCTAssertEqual(rename[96], 1, "ReplaceIfExists from --replace", file: file, line: line)
        XCTAssertEqual(renameTarget(rename), name, file: file, line: line)
    }

    private func assertRename(
        _ transport: SMBValidateNegotiateScriptTransport,
        to name: String,
        replaceIfExists: UInt8,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let requests = try unframed(transport.outbound)
        let rename = try XCTUnwrap(requests.first { (try? SMB2Header.decode($0).command) == SMB2Commands.setInfo }, message, file: file, line: line)
        XCTAssertEqual(rename[67], 10, "FileRenameInformation: \(message)", file: file, line: line)
        XCTAssertEqual(rename[96], replaceIfExists, "ReplaceIfExists: \(message)", file: file, line: line)
        XCTAssertEqual(renameTarget(rename), name, message, file: file, line: line)
    }

    private func assertWritesInPlace(
        _ transport: SMBValidateNegotiateScriptTransport,
        path: String,
        _ message: String,
        skippingSource source: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let requests = try unframed(transport.outbound)
        let names = try requests.filter { (try? SMB2Header.decode($0).command) == SMB2Commands.create }.map(createRequestName)
        XCTAssertEqual(names, (source.map { [$0] } ?? []) + [path], message, file: file, line: line)
        XCTAssertFalse(requests.contains { (try? SMB2Header.decode($0).command) == SMB2Commands.setInfo }, message, file: file, line: line)
    }
}

private final class SinglePutOutput: @unchecked Sendable {
    enum Event: Equatable {
        case stderr(String)
        case stdout(Data)
        case verifyStarted
    }

    private let lock = NSLock()
    private var storage: [Event] = []

    var events: [Event] { lock.withLock { storage } }

    var writer: SMBCLIStandardError {
        SMBCLIStandardError(
            standardError: { self.record(.stderr($0)) },
            standardOutput: { self.record(.stdout($0)) },
            standardOutputSharesStandardError: false,
            standardErrorIsTerminal: false
        )
    }

    func record(_ event: Event) {
        lock.withLock { storage.append(event) }
    }
}
