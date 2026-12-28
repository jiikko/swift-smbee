import ArgumentParser
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif
import SMBee
@testable import smbcli
import XCTest

final class SMBCLIBatchTests: SMBeeTestCase, SMBeeTestHelpers {
    func testNoOverwriteReadsOnlyNotFoundAsAFreeName() async throws {
        let found = try await remoteNameIsTaken {}
        XCTAssertTrue(found)
        let missing = try await remoteNameIsTaken { throw SMBError.notFound(status: 0xc000_003a, operation: "CREATE") }
        XCTAssertFalse(missing)
        let openElsewhere = try await remoteNameIsTaken { throw SMBError.sharingViolation(status: 0xc000_0043, operation: "CREATE") }
        XCTAssertTrue(openElsewhere)
        let stops: [Error] = [
            SMBError.accessDenied(status: 0xc000_0022, operation: "CREATE"),
            SMBError.connectionLost(operation: "CREATE"),
            SMBTransportError.timedOut,
            CancellationError()
        ]
        for failure in stops {
            do {
                _ = try await remoteNameIsTaken { throw failure }
                XCTFail("\(failure) was read as a free name")
            } catch {
                XCTAssertEqual(String(describing: error), String(describing: failure))
            }
        }
    }

    func testNoOverwriteCountsANameCollisionAtUploadAsASkip() async throws {
        let collision = SMBError.nameCollision(status: 0xc000_0035, operation: "CREATE")
        let uploaded = try await uploadUnlessNameIsTaken(skipExisting: true) {}
        XCTAssertTrue(uploaded)
        let skipped = try await uploadUnlessNameIsTaken(skipExisting: true) { throw collision }
        XCTAssertFalse(skipped)
        let directory = try await uploadUnlessNameIsTaken(skipExisting: true) { throw SMBError.fileIsADirectory(status: 0xc000_00ba, operation: "CREATE") }
        XCTAssertFalse(directory, "Samba answers a FILE_CREATE over a directory with STATUS_FILE_IS_A_DIRECTORY")
        do {
            _ = try await uploadUnlessNameIsTaken(skipExisting: false) { throw collision }
            XCTFail("a collision without --no-overwrite is a failure")
        } catch SMBError.nameCollision {}
        do {
            _ = try await uploadUnlessNameIsTaken(skipExisting: true) { throw SMBError.connectionLost(operation: "WRITE") }
            XCTFail("only a name collision is a skip")
        } catch SMBError.connectionLost {}
    }

    func testGlobMatchesAsterisk() {
        XCTAssertTrue(smbGlobMatches("*.log", "a.log"))
        XCTAssertFalse(smbGlobMatches("*.log", "b.txt"))
    }

    func testGlobMatchesQuestionAndCharacterClass() {
        XCTAssertTrue(smbGlobMatches("file?.[ch]", "file1.c"))
        XCTAssertTrue(smbGlobMatches("file?.[ch]", "fileA.h"))
        XCTAssertFalse(smbGlobMatches("file?.[ch]", "file10.c"))
        XCTAssertFalse(smbGlobMatches("file?.[ch]", "file1.swift"))
    }

    func testGlobMatchingIsCaseSensitiveWithDefaultFnmatchFlags() {
        XCTAssertTrue(smbGlobMatches("*.LOG", "a.LOG"))
        XCTAssertFalse(smbGlobMatches("*.LOG", "a.log"))
    }

    /// The help of `mget` and `mput` promises this: names are compared as written, so the two Unicode forms of one name
    /// do not match each other (issue 129).
    func testGlobMatchingDoesNotNormalizeUnicode() {
        let nfc = "caf\u{E9}.txt"
        let nfd = "cafe\u{301}.txt"
        let table: [(pattern: String, name: String, matches: Bool)] = [
            ("caf\u{E9}*", nfc, true),
            ("cafe\u{301}*", nfd, true),
            ("caf\u{E9}*", nfd, false),
            ("cafe\u{301}*", nfc, false),
            ("CAF\u{C9}*", nfc, false)
        ]
        for row in table {
            XCTAssertEqual(smbGlobMatches(row.pattern, row.name), row.matches, "\(Array(row.pattern.unicodeScalars)) vs \(Array(row.name.unicodeScalars))")
        }
    }

    func testLocalBatchGlobEntriesExcludesDirectoriesAndExcludePatterns() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        try Data("a".utf8).write(to: directory.appendingPathComponent("a.log"))
        try Data("b".utf8).write(to: directory.appendingPathComponent("b.log"))
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("nested.log"), withIntermediateDirectories: true)

        let files = try localBatchGlobEntries(directory: directory.path, include: "*.log", exclude: ["b.*"])

        XCTAssertEqual(files.map(\.name), ["a.log"])
    }

    func testLocalRecursiveBatchGlobEntriesPreservesRelativePaths() throws {
        let testRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("tmp/cd103", isDirectory: true)
        try FileManager.default.createDirectory(at: testRoot, withIntermediateDirectories: true)
        let directory = testRoot.appendingPathComponent("cli-glob-\(UUID().uuidString)", isDirectory: true)
        let nested = directory.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        try Data("a".utf8).write(to: directory.appendingPathComponent("a.log"))
        try Data("mark".utf8).write(to: directory.appendingPathComponent("\u{0301}file.log"))
        try Data("b".utf8).write(to: nested.appendingPathComponent("b.log"))
        try Data("c".utf8).write(to: nested.appendingPathComponent("c.txt"))

        let files = try localRecursiveBatchGlobEntries(directory: directory.path, include: "*.log", exclude: ["nested\\skip*"])

        XCTAssertEqual(Set(files.map(\.name)), Set(["a.log", "nested\\b.log", "\u{0301}file.log"]))
    }

    /// `put -r` (`SMBClient.uploadDirectory`) and `mput -r` walk a local directory with the same code, so they send the same
    /// files: hidden ones too (user decision 2026-12-06), never through a symbolic link (issue 141).
    func testRecursiveUploadsSendTheSameFilesFromBothEntries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-walk-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("nested")
        let hiddenDirectory = root.appendingPathComponent(".hidden-dir")
        try FileManager.default.createDirectory(at: nested.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: nested.appendingPathComponent("sub/c.txt"))
        try FileManager.default.createDirectory(at: hiddenDirectory, withIntermediateDirectories: true)
        for file in [root.appendingPathComponent("a.txt"), root.appendingPathComponent(".env"),
                     nested.appendingPathComponent("b.txt"), nested.appendingPathComponent(".DS_Store"),
                     hiddenDirectory.appendingPathComponent("x.txt")] {
            try Data("x".utf8).write(to: file)
        }
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("link.txt"), withDestinationURL: root.appendingPathComponent("a.txt")
        )
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linkdir"), withDestinationURL: nested)
        let expected = [".env", ".hidden-dir\\x.txt", "a.txt", "nested\\.DS_Store", "nested\\b.txt", "nested\\sub\\c.txt"]

        XCTAssertEqual(try localRecursiveBatchGlobEntries(directory: root.path, include: "*", exclude: []).map(\.name), expected)
        let libraryUploads = try await libraryDryRunUploads(of: root)
        XCTAssertEqual(libraryUploads, expected)
        // --exclude prunes the same directory from both entries, by name and by relative path with either separator.
        let pruned: [(exclude: String, gone: String)] = [
            (".hidden-dir", ".hidden-dir\\x.txt"), (".hidden*", ".hidden-dir\\x.txt"),
            ("nested/sub", "nested\\sub\\c.txt"), ("nested\\sub", "nested\\sub\\c.txt"), ("sub", "nested\\sub\\c.txt")
        ]
        for testCase in pruned {
            let remaining = expected.filter { $0 != testCase.gone }
            XCTAssertEqual(
                try localRecursiveBatchGlobEntries(directory: root.path, include: "*", exclude: [testCase.exclude]).map(\.name),
                remaining,
                testCase.exclude
            )
            let libraryPruned = try await libraryDryRunUploads(of: root, exclude: [testCase.exclude])
            XCTAssertEqual(libraryPruned, remaining, testCase.exclude)
        }
    }

    /// Both entries refuse a directory deeper than `SMBPath.maxRecursionDepth` (64 below the root) instead of walking it
    /// (issue 141).
    func testRecursiveUploadsRefuseTheSameDepthFromBothEntries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-depth-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var deepest = root
        for level in 1...64 { deepest.appendPathComponent("d\(level)") }
        try FileManager.default.createDirectory(at: deepest, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: deepest.appendingPathComponent("f.txt"))

        XCTAssertEqual(try localRecursiveBatchGlobEntries(directory: root.path, include: "*", exclude: []).count, 1, "64 levels")
        let libraryUploads = try await libraryDryRunUploads(of: root)
        XCTAssertEqual(libraryUploads.count, 1, "64 levels")

        try FileManager.default.createDirectory(at: deepest.appendingPathComponent("d65"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try localRecursiveBatchGlobEntries(directory: root.path, include: "*", exclude: [])) { error in
            guard case SMBError.invalidRecursion = error else { return XCTFail("mput -r: expected invalidRecursion, got \(error)") }
        }
        do {
            _ = try await libraryDryRunUploads(of: root)
            XCTFail("put -r walked 65 levels")
        } catch SMBError.invalidRecursion {
        }
    }

    /// Both entries refuse a symbolic link to a directory as the root, as they skip one below it (issue 0351).
    func testRecursiveUploadsRefuseALinkAsTheRootFromBothEntries() async throws {
        let link = try makeScratchDirectory().appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: makeScratchDirectory())

        XCTAssertThrowsError(try localRecursiveBatchGlobEntries(directory: link.path, include: "*", exclude: [])) { error in
            guard let failure = error as? SMBCLIFileFailure, case SMBCodecError.invalidValue = failure.underlying else {
                return XCTFail("mput -r: expected invalidValue, got \(error)")
            }
        }
        do {
            let uploads = try await libraryDryRunUploads(of: link)
            XCTFail("put -r walked the link: \(uploads)")
        } catch SMBCodecError.invalidValue {
        }
    }

    /// A local file whose name holds `\` would be joined into another remote directory, so both entries stop at it before
    /// sending anything (issue 131 L1).
    func testRecursiveUploadsRefuseALocalNameWithABackslashFromBothEntries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-backslash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("a.txt"))
        let bad = nested.appendingPathComponent("b\\c.txt")
        try Data("x".utf8).write(to: bad)

        XCTAssertThrowsError(try localRecursiveBatchGlobEntries(directory: root.path, include: "*", exclude: [])) { error in
            guard let failure = error as? SMBCLIFileFailure, case SMBCodecError.invalidValue(let message) = failure.underlying else {
                return XCTFail("mput -r: expected invalidValue, got \(error)")
            }
            XCTAssertTrue(message.contains("b\\c.txt"), "the message names the file: \(message)")
        }
        do {
            let uploads = try await libraryDryRunUploads(of: root)
            XCTFail("put -r sent \(uploads)")
        } catch SMBCodecError.invalidValue {
        }
        XCTAssertEqual(
            try localRecursiveBatchGlobEntries(directory: root.path, include: "*", exclude: ["nested"]).map(\.name),
            ["a.txt"],
            "--exclude prunes the directory"
        )
    }

    /// `mput` without `-r` joins the names it picks the same way, so it refuses a picked name with `\`; a name the pattern or
    /// `--exclude` leaves out is not joined and does not stop it (issue 131 L1).
    func testMputRefusesAPickedLocalNameWithABackslash() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-mput-backslash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("a.txt"))
        try Data("x".utf8).write(to: root.appendingPathComponent("b\\c.txt"))

        XCTAssertThrowsError(try localBatchGlobEntries(directory: root.path, include: "*", exclude: [])) { error in
            guard case SMBCodecError.invalidValue(let message) = error else { return XCTFail("expected invalidValue, got \(error)") }
            XCTAssertTrue(message.contains("b\\c.txt"), "the message names the file: \(message)")
        }
        XCTAssertEqual(try localBatchGlobEntries(directory: root.path, include: "a*", exclude: []).map(\.name), ["a.txt"])
        XCTAssertEqual(try localBatchGlobEntries(directory: root.path, include: "*", exclude: ["b*"]).map(\.name), ["a.txt"])
    }

    /// A directory that cannot be read stops both entries instead of being skipped without a word (issue 141). root reads
    /// a mode 000 directory, so this runs only as another user.
    func testRecursiveUploadsStopAtAnUnreadableDirectoryFromBothEntries() async throws {
        guard geteuid() != 0 else { throw XCTSkip("root can read a mode 000 directory") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unreadable-\(UUID().uuidString)")
        let locked = root.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("a.txt"))
        try Data("x".utf8).write(to: locked.appendingPathComponent("b.txt"))
        XCTAssertEqual(chmod(locked.path, 0), 0)
        defer {
            _ = chmod(locked.path, 0o700)
            try? FileManager.default.removeItem(at: root)
        }

        XCTAssertThrowsError(try localRecursiveBatchGlobEntries(directory: root.path, include: "*", exclude: [])) { error in
            let named = (error as? SMBCLIFileFailure).map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path }
            XCTAssertEqual(named, locked.resolvingSymlinksInPath().path, "the message names the directory")
        }
        do {
            _ = try await libraryDryRunUploads(of: root)
            XCTFail("put -r skipped the unreadable directory")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadNoPermission, "\(error)")
            XCTAssertTrue("\(error)".contains("/locked"), "the message names the directory: \(error)")
        }
        XCTAssertEqual(
            try localRecursiveBatchGlobEntries(directory: root.path, include: "*", exclude: ["locked"]).map(\.name),
            ["a.txt"],
            "--exclude prunes the directory"
        )
    }

    private func libraryDryRunUploads(of directory: URL, exclude: [String] = []) async throws -> [String] {
        let recorder = RecursiveActionRecorder()
        let factory = TransportFactorySequence([SMBValidateNegotiateScriptTransport(inbound: try idleSessionScript())]) {
            SMBValidateNegotiateScriptTransport(inbound: [])
        }
        try await SMBClient.uploadDirectory(
            host: "server", share: "share", path: "", localDirectory: directory, dryRun: true, exclude: exclude,
            credential: SMBCredential(username: "user", password: "pass"), makeTransport: factory.make, onAction: { recorder.append($0) }
        )
        XCTAssertEqual(factory.makeCount, 1)
        return recorder.actions.filter { $0.kind == .upload }.map(\.path).sorted()
    }

    func testValidateRemoteEntryNameRejectsSeparatorFollowedByCombiningMark() {
        for name in ["entry/\u{0301}name", "entry\\\u{0301}name"] {
            XCTAssertThrowsError(try validateRemoteEntryName(name, in: "dir")) { error in
                guard let failure = error as? SMBCLIFileFailure, case SMBError.protocolError = failure.underlying else {
                    return XCTFail("expected protocolError, got \(error)")
                }
            }
        }
    }

    /// The error names the entry, the reason and the directory (issue 229).
    func testAnInvalidRemoteEntryNameIsReportedWithItsDirectory() throws {
        XCTAssertNoThrow(try validateRemoteEntryName("ok.txt", in: "dir"))
        XCTAssertThrowsError(try validateRemoteEntryName("", in: "")) { error in
            XCTAssertTrue(cliErrorText(error).hasPrefix("Error: \\: "), cliErrorText(error))
        }
        XCTAssertThrowsError(try validateRemoteEntryName("..", in: "dir\\sub")) { error in
            XCTAssertEqual(
                cliErrorText(error),
                "Error: dir\\sub: The server's reply broke the protocol: invalid remote directory entry name \"..\": it is . or ..\n"
            )
        }
    }

    /// `mput` with and without `-r` picks only regular files: a symlink to a file outside the directory, a symlink to a
    /// directory outside it (not descended into), a dangling symlink and a FIFO are skipped (issue 162).
    func testLocalBatchGlobEntriesPickOnlyRegularFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let outside = root.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString).secret")
        let outsideDirectory = root.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDirectory, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: outside)
        try Data("secret".utf8).write(to: outsideDirectory.appendingPathComponent("inner.txt"))
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
            try? FileManager.default.removeItem(at: outsideDirectory)
        }
        try Data("plain".utf8).write(to: root.appendingPathComponent("plain.txt"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked.txt"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linkdir"), withDestinationURL: outsideDirectory)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("dangling.txt"),
            withDestinationURL: root.appendingPathComponent("missing")
        )
        XCTAssertEqual(mkfifo(root.appendingPathComponent("pipe.txt").path, 0o600), 0)

        XCTAssertEqual(try localBatchGlobEntries(directory: root.path, include: "*", exclude: []).map(\.name), ["plain.txt"])
        XCTAssertEqual(try localRecursiveBatchGlobEntries(directory: root.path, include: "*", exclude: []).map(\.name), ["plain.txt"])
    }

    func testMGetParsesPositionalsAndFlags() throws {
        let command = try MGet.parse([
            "smb://user@host/share/dir",
            "*.log",
            "/tmp/out",
            "--exclude",
            "debug-*",
            "--exclude",
            "*.bak",
            "--dry-run",
            "--json",
            "--no-overwrite",
            "--recursive",
            "--progress"
        ])

        XCTAssertEqual(command.remoteDirectory, "smb://user@host/share/dir")
        XCTAssertEqual(command.pattern, "*.log")
        XCTAssertEqual(command.localDirectory, "/tmp/out")
        XCTAssertEqual(command.exclude, ["debug-*", "*.bak"])
        XCTAssertTrue(command.dryRun)
        XCTAssertTrue(command.json)
        XCTAssertTrue(command.skipExisting)
        XCTAssertTrue(command.recursive)
        XCTAssertTrue(command.progress)
    }

    /// Issue 137: `mget -r` saved `sub\a.txt` as one file named `sub\a.txt` instead of `sub/a.txt`.
    func testRemoteBatchFileMapsSMBRelativePathToNestedLocalFile() throws {
        let relativePath = try SMBPath.join(try SMBPath.join("sub", "deeper"), "a.txt")
        let file = RemoteBatchFile(name: "a.txt", relativePath: relativePath)

        let local = file.localFile(under: URL(fileURLWithPath: "/tmp/out"))

        XCTAssertEqual(local.pathComponents.suffix(4), ["out", "sub", "deeper", "a.txt"])
        XCTAssertEqual(RemoteBatchFile(name: "b.txt", relativePath: "b.txt").localFile(under: URL(fileURLWithPath: "/tmp/out")).lastPathComponent, "b.txt")
    }

    /// Issue 129: mget and mput take --skip-existing, the name get -r and put -r use, and keep --no-overwrite as its older name.
    /// docs/smbcli-json.md: the summary ends the output also when nothing matched (issue 229).
    func testMPutThatMatchesNothingStillPrintsTheSummary() async throws {
        let directory = try makeScratchDirectory()
        for json in [true, false] {
            let (status, output, diagnostics) = try await runSmbcli(
                ["mput", directory.path, "*.none", "smb://user@127.0.0.1:1/share/dir"] + (json ? ["--json"] : [])
            )

            XCTAssertEqual(status, 0, diagnostics)
            XCTAssertTrue(diagnostics.contains("Warning: no files matched '*.none'"), diagnostics)
            if json {
                let object = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any], output
                )
                XCTAssertEqual(object["command"] as? String, "mput")
                XCTAssertEqual(object["action"] as? String, "uploaded")
                XCTAssertEqual(object["count"] as? Int, 0)
                XCTAssertEqual(object["ok"] as? Bool, true)
            } else {
                XCTAssertEqual(output, "uploaded: 0\n")
            }
        }
    }

    func testMGetAndMPutTakeSkipExistingAndTheOlderNoOverwrite() throws {
        for flag in ["--skip-existing", "--no-overwrite"] {
            XCTAssertTrue(try MGet.parse(["smb://host/share/dir", "*", "/tmp/out", flag]).skipExisting, flag)
            XCTAssertTrue(try MPut.parse(["/tmp/in", "*", "smb://host/share/dir", flag]).skipExisting, flag)
        }
        XCTAssertFalse(try MGet.parse(["smb://host/share/dir", "*", "/tmp/out"]).skipExisting)
        XCTAssertFalse(try MPut.parse(["/tmp/in", "*", "smb://host/share/dir"]).skipExisting)
    }

    func testMPutParsesPositionalsAndFlags() throws {
        let command = try MPut.parse([
            "/tmp/in",
            "file?.[ch]",
            "smb://user@host/share/dir",
            "--exclude",
            "file9.*",
            "--dry-run",
            "--json",
            "--no-overwrite",
            "--recursive",
            "--progress"
        ])

        XCTAssertEqual(command.localDirectory, "/tmp/in")
        XCTAssertEqual(command.pattern, "file?.[ch]")
        XCTAssertEqual(command.remoteDirectory, "smb://user@host/share/dir")
        XCTAssertEqual(command.exclude, ["file9.*"])
        XCTAssertTrue(command.dryRun)
        XCTAssertTrue(command.json)
        XCTAssertTrue(command.skipExisting)
        XCTAssertTrue(command.recursive)
        XCTAssertTrue(command.progress)
    }

    func testProbeParsesServerUrlAndCommonFlags() throws {
        let command = try Probe.parse(["smb://host:1445", "--json", "--timeout", "1.25", "--debug"])

        XCTAssertEqual(command.url, "smb://host:1445")
        XCTAssertTrue(command.json)
        XCTAssertEqual(command.transport.timeout, 1.25)
        XCTAssertTrue(command.debug.debug)
    }

    func testPingParsesReadUrlAndAuth() throws {
        let command = try Ping.parse(["smb://user@host/share", "--domain", "WORK", "--timeout", "1.5"])

        XCTAssertEqual(command.url, "smb://user@host/share")
        XCTAssertEqual(command.auth.domain, "WORK")
        XCTAssertEqual(command.transport.timeout, 1.5)
    }

    func testSharesListStatDiskFreeACLAndDfsParseJsonTimeoutAndAuth() throws {
        let shares = try Shares.parse(["smb://user@host", "--domain", "WORK", "--json", "--timeout", "2"])
        XCTAssertEqual(shares.url, "smb://user@host")
        XCTAssertEqual(shares.auth.domain, "WORK")
        XCTAssertTrue(shares.json)
        XCTAssertEqual(shares.transport.timeout, 2)

        let list = try List.parse(["smb://user@host/share/dir", "--json", "--guest"])
        XCTAssertEqual(list.url, "smb://user@host/share/dir")
        XCTAssertTrue(list.json)
        XCTAssertTrue(list.auth.guest)

        let stat = try Stat.parse(["smb://user@host/share/file.txt", "--json"])
        XCTAssertEqual(stat.url, "smb://user@host/share/file.txt")
        XCTAssertTrue(stat.json)

        let readlink = try Readlink.parse(["smb://user@host/share/link", "--json", "--timeout", "3"])
        XCTAssertEqual(readlink.url, "smb://user@host/share/link")
        XCTAssertTrue(readlink.json)
        XCTAssertEqual(readlink.transport.timeout, 3)

        let df = try DiskFree.parse(["smb://user@host/share", "--json"])
        XCTAssertEqual(df.url, "smb://user@host/share")
        XCTAssertTrue(df.json)

        let acl = try ACL.parse(["smb://user@host/share/file.txt", "--json", "--resolve-sids"])
        XCTAssertEqual(acl.url, "smb://user@host/share/file.txt")
        XCTAssertTrue(acl.json)
        XCTAssertTrue(acl.resolveSids)

        let dfs = try Dfs.parse(["smb://user@host/dfsroot/link", "--json"])
        XCTAssertEqual(dfs.url, "smb://user@host/dfsroot/link")
        XCTAssertTrue(dfs.json)

        let watch = try Watch.parse(["smb://user@host/share/dir", "--recursive", "--json"])
        XCTAssertEqual(watch.url, "smb://user@host/share/dir")
        XCTAssertTrue(watch.recursive)
        XCTAssertTrue(watch.json)
    }

    func testSparseCommandParsesActionsAndValidates() throws {
        let cmd = try Sparse.parse([
            "smb://user@host/share/vm.img",
            "--set-sparse",
            "--zero-offset", "65536",
            "--length", "65536",
            "--query",
            "--json"
        ])
        XCTAssertEqual(cmd.url, "smb://user@host/share/vm.img")
        XCTAssertTrue(cmd.setSparse)
        XCTAssertEqual(cmd.zeroOffset, 65536)
        XCTAssertEqual(cmd.length, 65536)
        XCTAssertTrue(cmd.query)
        XCTAssertTrue(cmd.json)

        XCTAssertNoThrow(try Sparse.parse(["smb://user@host/share/f", "--query"]))
        for arguments in [
            [],
            ["--zero-offset", "0"],
            ["--length", "1"],
            ["--query", "--zero-offset", "0"],
            ["--query", "--length", "1"]
        ] {
            XCTAssertThrowsError(try Sparse.parse(["smb://user@host/share/f"] + arguments), "\(arguments)")
        }
    }

    func testRecursiveActionLineFormats() throws {
        let action = SMBRecursiveAction(kind: .download, path: "/tmp/out/dir/file.txt", relativePath: "dir\\file.txt")
        XCTAssertEqual(recursiveActionLine(action, json: false), "download /tmp/out/dir/file.txt")
        let line = recursiveActionLine(action, json: true)
        XCTAssertFalse(line.contains("\n"))
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String],
            ["action": "download", "path": "/tmp/out/dir/file.txt", "relativePath": "dir\\file.txt"]
        )
    }

    func testDryRunTextLinesSayWouldAndTheJSONKeepsItsShape() throws {
        let download = SMBRecursiveAction(kind: .download, path: "a.txt")
        XCTAssertEqual(recursiveActionLine(download, json: false, dryRun: true), "would download a.txt")
        XCTAssertEqual(recursiveActionLine(SMBRecursiveAction(kind: .skip, path: "b.txt"), json: false, dryRun: true), "skip b.txt")
        XCTAssertEqual(recursiveActionLine(download, json: true, dryRun: true), recursiveActionLine(download, json: true))
        XCTAssertEqual(batchActionLine(kind: .upload, source: "/l/a", destination: "a", json: false, dryRun: true), "would upload /l/a -> a")
        // Compared parsed: Linux's JSONEncoder does not keep the key order from one call to the next.
        let json = batchActionLine(kind: .upload, source: "/l/a", destination: "a", json: true, dryRun: true)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String])
        XCTAssertEqual(object, ["action": "upload", "source": "/l/a", "destination": "a"])
    }

    func testRecursiveCommandsCloseWithTheSameSummaryLineAsMgetAndMput() {
        let tally = RecursiveActionTally(counting: .download)
        for action in [
            SMBRecursiveAction(kind: .mkdir, path: "d"),
            SMBRecursiveAction(kind: .download, path: "d/a"),
            SMBRecursiveAction(kind: .skip, path: "d/b"),
            SMBRecursiveAction(kind: .download, path: "d/c")
        ] {
            tally.record(action)
        }
        XCTAssertEqual(tally.summaryLine(command: "get", verb: "downloaded", dryRun: false, json: false), "downloaded: 2, skipped: 1")
        XCTAssertEqual(tally.summaryLine(command: "get", verb: "downloaded", dryRun: true, json: false), "planned: 2, skipped: 1")
        XCTAssertNil(tally.summaryLine(command: "get", verb: "downloaded", dryRun: false, json: true))
        let deletes = RecursiveActionTally(counting: .delete)
        deletes.record(SMBRecursiveAction(kind: .delete, path: "x"))
        XCTAssertEqual(deletes.summaryLine(command: "rm", verb: "deleted", dryRun: false, json: false), "deleted: 1")
    }

    func testBatchJSONLinesAreMachineReadableAndIncludeDryRunSummary() throws {
        let action = batchActionLine(
            kind: .download,
            source: "dir\\file.txt",
            destination: "/tmp/file.txt",
            json: true
        )
        let actionObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(action.utf8)) as? [String: Any])
        XCTAssertEqual(actionObject["action"] as? String, "download")
        XCTAssertEqual(actionObject["source"] as? String, "dir\\file.txt")
        XCTAssertEqual(actionObject["destination"] as? String, "/tmp/file.txt")

        let summary = batchSummaryLine(command: "mget", action: "planned", count: 2, skipped: 1, dryRun: true, json: true)
        let summaryObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(summary.utf8)) as? [String: Any])
        XCTAssertEqual(summaryObject["command"] as? String, "mget")
        XCTAssertEqual(summaryObject["action"] as? String, "planned")
        XCTAssertEqual(summaryObject["count"] as? Int, 2)
        XCTAssertEqual(summaryObject["skipped"] as? Int, 1)
        XCTAssertEqual(summaryObject["dryRun"] as? Bool, true)
        XCTAssertEqual(summaryObject["ok"] as? Bool, true)
    }

    /// Issue 156: the single-file branch of get / put / cp never reads `--dry-run`, so it is refused at parse
    /// time instead of transferring. `rm` keeps it: its single-path delete honours the plan.
    func testDryRunWithoutRecursiveIsRefusedForTransfersButNotForRemove() throws {
        let transfers = [
            ["get", "smb://user@host/share/f", "/tmp/out"],
            ["put", "/tmp/in", "smb://user@host/share/f"],
            ["cp", "smb://user@host/share/a", "smb://user@host/share/b"]
        ]
        for transfer in transfers {
            XCTAssertThrowsError(try SMBCLI.parseAsRoot(transfer + ["--dry-run"]), transfer[0]) { error in
                XCTAssertEqual(cliErrorMessage(error), "--dry-run requires --recursive", transfer[0])
            }
            XCTAssertThrowsError(try SMBCLI.parseAsRoot(transfer + ["-r", "--dry-run", "--verify", "size"]), transfer[0]) { error in
                XCTAssertEqual(cliErrorMessage(error), "--verify cannot be used with --dry-run", transfer[0])
            }
        }

        XCTAssertTrue(try Get.parse(["smb://user@host/share/d", "/tmp/out", "-r", "--dry-run"]).dryRun)
        XCTAssertTrue(try Put.parse(["/tmp/in", "smb://user@host/share/d", "-r", "--dry-run"]).dryRun)
        XCTAssertTrue(try Copy.parse(["smb://user@host/share/a", "smb://user@host/share/b", "-r", "--dry-run"]).dryRun)
        XCTAssertTrue(try Remove.parse(["smb://user@host/share/f", "--dry-run"]).dryRun)
    }

    func testVerifyHashModeParsesAndLocalHashMatchesKnownVector() throws {
        let get = try Get.parse(["smb://user@host/share/f", "/tmp/out", "--verify", "hash"])
        XCTAssertEqual(get.verify, .hash)
        let put = try Put.parse(["/tmp/in", "smb://user@host/share/f", "--verify", "hash"])
        XCTAssertEqual(put.verify, .hash)
        let copy = try Copy.parse(["smb://user@host/share/a", "smb://user@host/share/b", "--verify", "hash"])
        XCTAssertEqual(copy.verify, .hash)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-hash-\(UUID().uuidString).txt")
        try Data("abc".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        // NIST FIPS 180-2 test vector for SHA-256("abc").
        XCTAssertEqual(
            try SMBTransferVerification.localSHA256Hex(fileURL: file),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    func testCatGetPutMkdirMoveCopyRemoveParsePositionalsAndFlags() throws {
        let cat = try Cat.parse(["smb://user@host/share/file.txt", "--range", "2-9", "--trace-wire"])
        XCTAssertEqual(cat.url, "smb://user@host/share/file.txt")
        XCTAssertEqual(cat.range, "2-9")
        XCTAssertTrue(cat.debug.traceWire)

        let get = try Get.parse([
            "smb://user@host/share/dir",
            "/tmp/out",
            "--recursive",
            "--no-overwrite",
            "--progress",
            "--skip-existing",
            "--verify",
            "size",
            "--create-dirs",
            "--json",
            "--include",
            "*.log",
            "--exclude",
            "debug*"
        ])
        XCTAssertEqual(get.source, "smb://user@host/share/dir")
        XCTAssertEqual(get.destination, "/tmp/out")
        XCTAssertTrue(get.recursive)
        XCTAssertTrue(get.noOverwrite)
        XCTAssertFalse(try get.replacesExisting)
        XCTAssertTrue(get.progress)
        XCTAssertTrue(get.skipExisting)
        XCTAssertEqual(get.verify, .size)
        XCTAssertTrue(get.createDirs)
        XCTAssertTrue(get.json)
        XCTAssertEqual(get.include, ["*.log"])
        XCTAssertEqual(get.exclude, ["debug*"])

        let put = try Put.parse([
            "/tmp/in",
            "smb://user@host/share/file.txt",
            "--recursive",
            "--no-overwrite",
            "--progress",
            "--skip-existing",
            "--verify",
            "size",
            "--create-dirs",
            "--json",
            "--include",
            "*.txt",
            "--exclude",
            "nested/skip*"
        ])
        XCTAssertEqual(put.source, "/tmp/in")
        XCTAssertEqual(put.destination, "smb://user@host/share/file.txt")
        XCTAssertTrue(put.recursive)
        XCTAssertTrue(put.noOverwrite)
        XCTAssertFalse(try put.replacesExisting)
        XCTAssertTrue(put.progress)
        XCTAssertTrue(put.skipExisting)
        XCTAssertEqual(put.verify, .size)
        XCTAssertTrue(put.createDirs)
        XCTAssertTrue(put.json)
        XCTAssertEqual(put.include, ["*.txt"])
        XCTAssertEqual(put.exclude, ["nested/skip*"])

        let mkdir = try MakeDirectory.parse(["smb://user@host/share/new", "--json"])
        XCTAssertEqual(mkdir.url, "smb://user@host/share/new")
        XCTAssertTrue(mkdir.json)

        let move = try Move.parse(["smb://user@host/share/old", "smb://user@host/share/new", "--replace"])
        XCTAssertEqual(move.source, "smb://user@host/share/old")
        XCTAssertEqual(move.destination, "smb://user@host/share/new")
        XCTAssertTrue(try move.replacesExisting)

        let copy = try Copy.parse([
            "smb://user@host/share/source",
            "smb://user@host/share/destination",
            "--replace",
            "--recursive",
            "--json",
            "--verify",
            "size",
            "--include",
            "*.dat",
            "--exclude",
            "tmp*"
        ])
        XCTAssertEqual(copy.source, "smb://user@host/share/source")
        XCTAssertEqual(copy.destination, "smb://user@host/share/destination")
        XCTAssertTrue(try copy.replacesExisting)
        XCTAssertTrue(copy.recursive)
        XCTAssertTrue(copy.json)
        XCTAssertEqual(copy.verify, .size)
        XCTAssertEqual(copy.include, ["*.dat"])
        XCTAssertEqual(copy.exclude, ["tmp*"])

        let remove = try Remove.parse(["smb://user@host/share/dead", "--directory", "--recursive", "--json"])
        XCTAssertEqual(remove.url, "smb://user@host/share/dead")
        XCTAssertTrue(remove.directory)
        XCTAssertTrue(remove.recursive)
        XCTAssertTrue(remove.json)
    }
}
