import ArgumentParser
import Foundation
@testable import SMBee
@testable import smbcli
import XCTest

/// `--skip-existing` of a single-file `smbcli get` / `put` (issue 324) / `cp`, and of `mget` (issue 0347).
final class SMBCLISkipExistingTests: SMBCLIScriptedTransferTestCase {
    private let read = SMB2Commands.read
    private let create = SMB2Commands.create
    private let close = SMB2Commands.close

    func testGetKeepsAnExistingLocalFileWithoutConnecting() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let file = local.appendingPathComponent("a.txt")
        try Data("mine".utf8).write(to: file)
        for flags in [[], ["--replace"], ["--no-replace"], ["--verify", "size"]] as [[String]] {
            for json in [false, true] {
                let output = CapturedCommandOutput()
                try await withNoConnection {
                    try await Get.parse(["\(self.share)/dir/a.txt", file.path, "--skip-existing"] + flags + (json ? ["--json"] : []))
                        .run(singleFileOutput: output.writer)
                }
                XCTAssertEqual(try Data(contentsOf: file), Data("mine".utf8), "\(flags)")
                try assertSkip(output, json: json, command: "get", path: "dir\\a.txt", kept: file.path)
            }
        }
    }

    func testGetDownloadsAFreeName() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let file = local.appendingPathComponent("a.txt")
        let output = CapturedCommandOutput()
        try await run({ flags in
            try await Get.parse(["\(self.share)/a.txt", file.path] + flags).run(singleFileOutput: output.writer)
        }, ["--skip-existing", "--json"], on: try scriptedTransport([Self.createFiveBytes, read, close]))
        XCTAssertEqual(try Data(contentsOf: file), Data("world".utf8))
        XCTAssertNil(try jsonObject(output)["action"], "a transfer is not reported as a skip")
    }

    func testGetReadsOnlyATakenNameAsASkip() async throws {
        let taken = SMBCodecError.localDestination(.alreadyExists)
        let kept = try await downloadUnlessNameIsTaken(skipExisting: true) { throw taken }
        XCTAssertFalse(kept, "a name taken during the transfer")
        for (skips, error) in [(false, taken), (true, SMBCodecError.localDestination(.isDirectory))] {
            do {
                _ = try await downloadUnlessNameIsTaken(skipExisting: skips) { throw error }
                XCTFail("\(error) was read as a skip")
            } catch let thrown as SMBCodecError {
                XCTAssertEqual(thrown, error)
            }
        }
    }

    func testGetKeepsWhatTookTheNameDuringTheTransfer() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let file = local.appendingPathComponent("a.txt")
        let output = CapturedCommandOutput()
        let transport = try scriptedTransport([Self.createFiveBytes, read, close])
        try await SMBDownloadTestSeams.$beforeDestinationInstall.withValue({ try Data("theirs".utf8).write(to: file) }, operation: {
            try await self.run({ flags in
                try await Get.parse(["\(self.share)/dir/a.txt", file.path] + flags).run(singleFileOutput: output.writer)
            }, ["--skip-existing", "--json"], on: transport)
        })
        XCTAssertEqual(try Data(contentsOf: file), Data("theirs".utf8))
        try assertSkip(output, json: true, command: "get", path: "dir\\a.txt", kept: file.path)
    }

    func testGetKeepsADanglingLinkAndRefusesADirectory() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let link = local.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "nowhere")
        let output = CapturedCommandOutput()
        try await withNoConnection {
            try await Get.parse(["\(self.share)/a.txt", link.path, "--skip-existing"]).run(singleFileOutput: output.writer)
        }
        try assertSkip(output, json: false, command: "get", path: "a.txt", kept: link.path)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), "nowhere")

        try await withNoConnection {
            do {
                try await Get.parse(["\(self.share)/a.txt", local.path, "--skip-existing"]).run()
                XCTFail("a directory was read as a file to keep")
            } catch SMBCodecError.localDestination(.isDirectory) {
                // expected
            }
        }
    }

    func testPutKeepsAnExistingRemoteFileWithoutUploading() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let file = local.appendingPathComponent("a.txt")
        try Data("hello".utf8).write(to: file)
        for flags in [[], ["--replace"], ["--no-replace"], ["--verify", "size"], ["--create-dirs"], ["--atomic-replace"]] as [[String]] {
            for json in [false, true] {
                let output = CapturedCommandOutput()
                let sent = try await put(file, flags + (json ? ["--json"] : []), output, scripts: [[Self.createFiveBytes, close]])
                XCTAssertEqual(try sent.map(commands), [[create, close]], "\(flags)")
                try assertSkip(output, json: json, command: "put", path: "dir\\a.txt", kept: "dir\\a.txt")
            }
        }
    }

    /// Another client creates the name after the stat: the server, not the stat, keeps the file.
    func testPutNeverAsksTheServerToReplaceANameThatWasFree() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let file = local.appendingPathComponent("a.txt")
        try Data("hello".utf8).write(to: file)
        let write = [SMB2Commands.write, SMB2Commands.flush]

        let answers = [
            (Self.createNotFound, [create] + write + [close], nil),
            (Self.createNotFound, [Self.createCollision], "skip"),
            (Self.createAccessDenied, [Self.createCollision], "skip") // a file that can be written but not read
        ]
        for (stat, script, action) in answers {
            let output = CapturedCommandOutput()
            let sent = try await put(file, ["--json"], output, scripts: [[stat], script])
            let request = try XCTUnwrap(try unframed(sent[1].outbound).first { try SMB2Header.decode($0).command == create })
            XCTAssertEqual(readUInt32LE(request, at: 100), 2, "FILE_CREATE")
            XCTAssertEqual(try jsonObject(output)["action"] as? String, action)
        }
        for (rename, cleanup, action) in [(SMB2Commands.setInfo, [close], nil), (Self.renameCollision, [close, create, close], "skip")] {
            let output = CapturedCommandOutput()
            let sent = try await put(file, ["--json", "--atomic-replace"], output, scripts: [[Self.createNotFound], [create] + write + [rename] + cleanup])
            try assertRename(sent[1], to: "dir\\a.txt", replaceIfExists: 0, "put --skip-existing --atomic-replace")
            XCTAssertEqual(try jsonObject(output)["action"] as? String, action)
        }
    }

    func testPutReportsAMistakenDestinationOrSourceAndOtherFailures() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let file = local.appendingPathComponent("a.txt")
        try Data("hello".utf8).write(to: file)
        let output = CapturedCommandOutput()
        do {
            _ = try await put(file, [], output, scripts: [[Self.createDirectory, close]])
            XCTFail("a directory was read as a file to keep")
        } catch SMBError.fileIsADirectory {
            // expected
        }
        do {
            _ = try await put(file, [], output, scripts: [[Self.createAccessDenied], [Self.createAccessDenied]])
            XCTFail("access denied was read as a skip")
        } catch SMBError.accessDenied {
            // expected
        }
        try await withNoConnection {
            do {
                try await Put.parse([local.path + "/missing", "\(self.share)/a.txt", "--skip-existing"]).run()
                XCTFail("a missing source was hidden by the skip")
            } catch {
                XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain, "\(error)")
            }
        }
        let link = local.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "nowhere")
        for source in [local, link] {
            try await withNoConnection {
                do {
                    try await Put.parse([source.path, "\(self.share)/a.txt", "--skip-existing"]).run()
                    XCTFail("\(source.path) was read as a file to upload")
                } catch {
                    XCTAssertTrue(error is ValidationError || error is CocoaError, "\(error)")
                }
            }
        }
        XCTAssertEqual(output.events, [])
    }

    func testCpKeepsAnExistingRemoteFileWithoutCopying() async throws {
        try requireURLCredential()
        for flags in [["--replace"], [], ["--no-replace"], ["--replace", "--verify", "size"], ["--replace", "--atomic-replace"]] as [[String]] {
            for json in [false, true] {
                let output = CapturedCommandOutput()
                let sent = try await copy(flags + (json ? ["--json"] : []), output, scripts: [[Self.createFiveBytes, close], [Self.createFiveBytes, close]])
                XCTAssertEqual(try sent.map(createNames), [["dir\\a.txt"], ["src.txt"]], "\(flags)")
                try assertSkip(output, json: json, command: "cp", path: "dir\\a.txt", kept: "dir\\a.txt")
            }
        }
    }

    func testCpNeverAsksTheServerToReplaceANameThatWasFree() async throws {
        try requireURLCredential()
        let flush = SMB2Commands.flush
        let answers = [
            (Self.createNotFound, [create, create, flush, close, close], nil),
            (Self.createNotFound, [create, Self.createCollision, close], "skip"),
            (Self.createAccessDenied, [create, Self.createCollision, close], "skip") // a file that can be written but not read
        ]
        for (stat, script, action) in answers {
            let output = CapturedCommandOutput()
            let sent = try await copy(["--replace", "--json"], output, scripts: [[stat], script])
            let creates = try unframed(sent[1].outbound).filter { try SMB2Header.decode($0).command == create }
            XCTAssertEqual(try creates.map(createRequestName), ["src.txt", "dir\\a.txt"])
            XCTAssertEqual(readUInt32LE(try XCTUnwrap(creates.last), at: 100), 2, "FILE_CREATE")
            XCTAssertEqual(try jsonObject(output)["action"] as? String, action)
        }
        for (rename, cleanup, action) in [(SMB2Commands.setInfo, [close, close], nil), (Self.renameCollision, [close, create, close, close], "skip")] {
            let output = CapturedCommandOutput()
            let sent = try await copy(
                ["--replace", "--json", "--atomic-replace"], output,
                scripts: [[Self.createNotFound], [create, create, flush, rename] + cleanup]
            )
            try assertRename(sent[1], to: "dir\\a.txt", replaceIfExists: 0, "cp --replace --skip-existing --atomic-replace")
            XCTAssertEqual(try jsonObject(output)["action"] as? String, action)
        }
    }

    func testCpReportsAMistakenDestinationOrSource() async throws {
        try requireURLCredential()
        let output = CapturedCommandOutput()
        for scripts in [
            [[Self.createDirectory, close]], // the destination
            [[Self.createFiveBytes, close], [Self.createDirectory, close]], // the source of a skip
            [[Self.createNotFound], [Self.createIsADirectory]], // the source of a copy
            [[Self.createAccessDenied], [create, Self.createIsADirectory, close]] // a destination that refuses the stat
        ] {
            do {
                _ = try await copy(["--replace"], output, scripts: scripts)
                XCTFail("a directory was read as a file")
            } catch SMBError.fileIsADirectory {
                // expected
            }
        }
        for scripts in [[[Self.createFiveBytes, close], [Self.createNotFound]], [[Self.createNotFound], [Self.createNotFound]]] {
            do {
                _ = try await copy(["--replace"], output, scripts: scripts)
                XCTFail("a missing source was hidden by the skip")
            } catch SMBError.notFound {
                // expected
            }
        }
        XCTAssertEqual(output.events, [])
    }

    func testCpRefusesToKeepTheSourceItself() async throws {
        try requireURLCredential()
        for flags in [["--replace"], []] {
            try await withNoConnection {
                do {
                    try await Copy.parse(["\(self.share)/dir/a.txt", "\(self.share)/DIR/A.txt", "--skip-existing"] + flags).run()
                    XCTFail("the source was reported as a kept destination")
                } catch SMBCodecError.invalidValue(let message) {
                    XCTAssertEqual(message, "copy destination is the source file")
                }
            }
        }
    }

    func testMGetKeepsWhateverHoldsTheName() async throws {
        try requireURLCredential()
        for dryRun in [false, true] {
            let local = try makeLocalDirectory()
            defer { try? FileManager.default.removeItem(at: local) }
            let link = local.appendingPathComponent("a.txt")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "nowhere")
            try FileManager.default.createDirectory(at: local.appendingPathComponent("b.txt"), withIntermediateDirectories: true)
            let output = CapturedCommandOutput()
            try await mget(into: local, dryRun ? ["--dry-run"] : [], output, script: [create, Self.twoFilesWithSkippedLink, Self.endOfDirectory, close])
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), "nowhere")
            try assertBatch(output, actions: ["skip", "skip"], count: 0, skipped: 2)
        }
    }

    func testMGetKeepsWhatTookTheNameDuringTheTransferAndGoesOn() async throws {
        try requireURLCredential()
        let takers: [(String, @Sendable (URL) throws -> Void)] = [
            ("file", { try Data("theirs".utf8).write(to: $0) }),
            ("dangling link", { try FileManager.default.createSymbolicLink(atPath: $0.path, withDestinationPath: "nowhere") }),
            ("directory", { try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: false) })
        ]
        for (name, take) in takers {
            let local = try makeLocalDirectory()
            defer { try? FileManager.default.removeItem(at: local) }
            let first = local.appendingPathComponent("a.txt")
            let output = CapturedCommandOutput()
            let download = [Self.createFiveBytes, read, close]
            try await SMBDownloadTestSeams.$beforeDestinationInstall.withValue({
                if !smbLocalNameIsTaken(first) { try take(first) }
            }, operation: {
                try await self.mget(
                    into: local, [], output,
                    script: [self.create, Self.twoFilesWithSkippedLink, Self.endOfDirectory, self.close] + download + download
                )
            })
            try assertBatch(output, actions: ["skip", "download"], count: 1, skipped: 1)
            XCTAssertEqual(try Data(contentsOf: local.appendingPathComponent("b.txt")), Data("world".utf8), name)
            XCTAssertNotEqual(try? Data(contentsOf: first), Data("world".utf8), "\(name) was replaced")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: local.path).sorted(), ["a.txt", "b.txt"], "\(name): a temporary file was left")
        }
    }

    func testMGetWithoutTheFlagStillReplaces() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let file = local.appendingPathComponent("a.txt")
        try Data("mine".utf8).write(to: file)
        let transport = try scriptedTransport([create, Self.oneEmptyEntry, Self.endOfDirectory, close, Self.createFiveBytes, read, close])
        try await run({ try await MGet.parse([self.share + "/dir", "*.txt", local.path] + $0).run(output: CapturedCommandOutput().writer) }, [], on: transport)
        XCTAssertEqual(try Data(contentsOf: file), Data("world".utf8))
    }

    private func mget(into local: URL, _ flags: [String], _ output: CapturedCommandOutput, script: [UInt16]) async throws {
        try await run({ flags in
            try await MGet.parse([self.share + "/dir", "*.txt", local.path, "--skip-existing", "--json"] + flags).run(output: output.writer)
        }, flags, on: try scriptedTransport(script))
    }

    private func assertBatch(_ output: CapturedCommandOutput, actions: [String], count: Int, skipped: Int) throws {
        let lines = try output.events.compactMap { event -> [String: Any]? in
            guard case let .stdout(data) = event else {
                XCTFail("expected only stdout: \(event)")
                return nil
            }
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        XCTAssertEqual(lines.dropLast().map { $0["action"] as? String }, actions)
        XCTAssertEqual(lines.last?["count"] as? Int, count)
        XCTAssertEqual(lines.last?["skipped"] as? Int, skipped)
    }

    private func createNames(_ transport: SMBValidateNegotiateScriptTransport) throws -> [String] {
        try unframed(transport.outbound).filter { try SMB2Header.decode($0).command == create }.map(createRequestName)
    }

    /// `--resume` continues the existing file, as with `--recursive` (issue 225).
    func testResumeComesBeforeSkipExisting() async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let file = local.appendingPathComponent("a.txt")
        try Data("mine".utf8).write(to: file)
        let commandLines: [([String]) async throws -> Void] = [
            { try await Get.parse(["\(self.share)/a.txt", file.path] + $0).run() },
            { try await Put.parse([file.path, "\(self.share)/a.txt"] + $0).run() }
        ]
        for command in commandLines {
            // The server answers as if a stat found the file, which a skip would accept; the resume goes on and fails.
            let transport = try scriptedTransport([Self.createFiveBytes, close])
            var skipped = true
            do {
                try await run(command, ["--skip-existing", "--resume"], on: transport)
            } catch {
                skipped = false
            }
            XCTAssertFalse(skipped, "--resume was skipped")
            XCTAssertEqual(try commands(transport).first, create)
        }
    }

    /// Runs `put --skip-existing` to dir/a.txt with one scripted connection per element of `scripts`.
    private func put(
        _ file: URL, _ flags: [String], _ output: CapturedCommandOutput, scripts: [[UInt16]]
    ) async throws -> [SMBValidateNegotiateScriptTransport] {
        try await runScripts(scripts, "\(flags)") {
            try await Put.parse([file.path, "\(self.share)/dir/a.txt", "--skip-existing"] + flags).run(singleFileOutput: output.writer)
        }
    }

    /// Runs `cp --skip-existing` from src.txt to dir/a.txt with one scripted connection per element of `scripts`.
    private func copy(
        _ flags: [String], _ output: CapturedCommandOutput, scripts: [[UInt16]]
    ) async throws -> [SMBValidateNegotiateScriptTransport] {
        try await runScripts(scripts, "\(flags)") {
            try await Copy.parse(["\(self.share)/src.txt", "\(self.share)/dir/a.txt", "--skip-existing"] + flags).run(singleFileOutput: output.writer)
        }
    }

    private func runScripts(
        _ scripts: [[UInt16]], _ message: String, _ command: () async throws -> Void
    ) async throws -> [SMBValidateNegotiateScriptTransport] {
        let transports = try scripts.map { try scriptedTransport($0) }
        let factory = TransportFactorySequence(transports) { SMBValidateNegotiateScriptTransport(inbound: []) }
        SMBTransportTestOverride.factory = factory.make
        defer { SMBTransportTestOverride.factory = nil }
        try await command()
        XCTAssertEqual(factory.makeCount, scripts.count, message)
        return transports
    }

    private func withNoConnection(_ body: () async throws -> Void) async throws {
        let made = LockedCounter()
        SMBTransportTestOverride.factory = {
            made.increment()
            return SMBValidateNegotiateScriptTransport(inbound: [])
        }
        defer { SMBTransportTestOverride.factory = nil }
        try await body()
        XCTAssertEqual(made.value, 0, "the local name is enough to decide")
    }

    private func jsonObject(_ output: CapturedCommandOutput) throws -> [String: Any] {
        guard case let .stdout(data) = output.events.first, output.events.count == 1 else {
            XCTFail("expected one line on stdout: \(output.events)")
            return [:]
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func assertSkip(_ output: CapturedCommandOutput, json: Bool, command: String, path: String, kept: String) throws {
        guard json else {
            XCTAssertEqual(output.events, [.stdout(Data("skip \(kept)\n".utf8))])
            return
        }
        let object = try jsonObject(output)
        XCTAssertEqual(object as NSDictionary, ["action": "skip", "command": command, "ok": true, "path": path])
    }
}
