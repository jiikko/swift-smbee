import Foundation
@testable import SMBee
@testable import smbcli
import XCTest

final class SMBCLIRecursiveVerificationEntryTests: SMBCLIScriptedTransferTestCase {
    private enum RecursiveCommand: CaseIterable { case get, put, copy }

    func testRecursiveCommandsDoNotAllocateARecorderWhenVerificationIsDisabled() async throws {
        for options in [[], ["--verify", "none"], ["--dry-run"]] {
            for command in RecursiveCommand.allCases {
                try await checkVerificationEntry(command, options: options)
            }
        }
    }

    func testRecursiveCommandsDoNotStartAReadbackForAnExcludedTree() async throws {
        for mode in ["size", "hash"] {
            for command in RecursiveCommand.allCases {
                try await checkVerificationEntry(command, options: ["--exclude", "a.txt", "--verify", mode])
            }
        }
    }

    func testRecursiveCommandsHashTheTransferredFileAndFailOnADifferentReadback() async throws {
        for command in RecursiveCommand.allCases {
            try await checkVerificationEntry(command, options: ["--verify", "hash"])
        }
    }

    /// An independent mock connection returns different contents for the hash check. With no verify, the same
    /// transfer cannot allocate an action recorder; with no selected files even enabled verification must not dial.
    private func checkVerificationEntry(_ command: RecursiveCommand, options: [String]) async throws {
        try requireURLCredential()
        let local = try makeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let source = local.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: source.appendingPathComponent("a.txt"))
        let excluded = options.contains("--exclude")
        let dry = options.contains("--dry-run")
        let enabled = options.contains("size") || options.contains("hash")
        let shouldReadBack = enabled && !excluded
        let create = SMB2Commands.create
        let close = SMB2Commands.close
        let flush = SMB2Commands.flush
        let list = [Self.oneEmptyEntry, Self.endOfDirectory]
        let fiveBytes = [Self.createFiveBytes, SMB2Commands.read, close]
        let transfer: [UInt16]
        let readback: [UInt16]
        let paths: [String]
        let runCommand: () async throws -> Void
        let flags = ["-r"] + options
        switch command {
        case .get:
            transfer = [create] + list + [close] + (dry || excluded ? [] : [create, close])
            readback = fiveBytes
            paths = ["src\\a.txt"]
            runCommand = { try await Get.parse([self.share + "/src", local.appendingPathComponent("out").path] + flags).run() }
        case .put:
            transfer = (dry ? [] : [create, close]) + (dry || excluded ? [] : [create, SMB2Commands.write, flush, close])
            readback = fiveBytes
            paths = ["dst\\a.txt"]
            runCommand = { try await Put.parse([source.path, self.share + "/dst"] + flags).run() }
        case .copy:
            let mkdir = dry ? [] : [create, close]
            let file = dry || excluded ? [] : [create, create, flush, close, close]
            transfer = [create] + mkdir + [Self.oneEmptyEntry] + file + [Self.endOfDirectory, close]
            readback = [create, close] + fiveBytes
            paths = ["src\\a.txt", "dst\\a.txt"]
            runCommand = { try await Copy.parse([self.share + "/src", self.share + "/dst"] + flags).run() }
        }
        let verification = try scriptedTransport(readback)
        let factory = TransportFactorySequence([try scriptedTransport(transfer)] + (shouldReadBack ? [verification] : [])) {
            SMBValidateNegotiateScriptTransport(inbound: [])
        }
        SMBTransportTestOverride.factory = factory.make
        defer { SMBTransportTestOverride.factory = nil }
        let created = LockedCounter()
        let context = "\(command) \(flags)"
        do {
            try await RecursiveTransferVerifier.$didCreate.withValue({ created.increment() }, operation: { try await runCommand() })
            XCTAssertFalse(shouldReadBack, "expected a hash mismatch: \(context)")
        } catch let failure as SMBCLIVerificationFailure {
            XCTAssertTrue(shouldReadBack, context)
            XCTAssertTrue(failure.reason.contains("hash verification failed"), "\(context): \(failure)")
        }
        XCTAssertEqual(created.value, enabled ? 1 : 0, context)
        XCTAssertEqual(factory.makeCount, shouldReadBack ? 2 : 1, context)
        let requests = try unframed(verification.outbound)
        XCTAssertEqual(try requests.filter { try SMB2Header.decode($0).command == create }.map(createRequestName),
                       shouldReadBack ? paths : [], context)
        XCTAssertEqual(try requests.filter { try SMB2Header.decode($0).command == SMB2Commands.read }.count,
                       shouldReadBack ? 1 : 0, context)
    }

    func testRecursiveCommandsVerifyOnlyCompletedFilesInTraversalOrder() async throws {
        try requireURLCredential()
        let create = SMB2Commands.create
        let close = SMB2Commands.close
        let copy = [create, create, SMB2Commands.flush, close, close]
        let upload = [create, SMB2Commands.write, SMB2Commands.flush, close]
        for command in RecursiveCommand.allCases {
            let local = try makeLocalDirectory()
            defer { try? FileManager.default.removeItem(at: local) }
            let flags = ["-r", "--verify", "size"]
            let script: [UInt16]
            let checks: [UInt16]
            let expected: [String]
            let runCommand: () async throws -> Void
            switch command {
            case .get:
                script = [create, Self.twoFilesWithSkippedLink, Self.endOfDirectory, close, create, close, create, close]
                checks = [create, close, create, close]
                expected = ["src\\b.txt", "src\\a.txt"]
                runCommand = { try await Get.parse([self.share + "/src", local.appendingPathComponent("out").path] + flags).run() }
            case .put:
                for name in ["a.txt", "b.txt", "c.txt"] {
                    try Data("hello".utf8).write(to: local.appendingPathComponent(name))
                }
                script = [create, close] + upload + [Self.createCollision] + upload
                checks = [Self.createFiveBytes, close, Self.createFiveBytes, close]
                expected = ["dst\\a.txt", "dst\\c.txt"]
                runCommand = { try await Put.parse([local.path, self.share + "/dst", "--skip-existing"] + flags).run() }
            case .copy:
                script = [create, create, close, Self.twoFilesWithSkippedLink] + copy + copy + [Self.endOfDirectory, close]
                checks = [create, close, create, close, create, close, create, close]
                expected = ["src\\b.txt", "dst\\b.txt", "src\\a.txt", "dst\\a.txt"]
                runCommand = { try await Copy.parse([self.share + "/src", self.share + "/dst"] + flags).run() }
            }
            let verification = try scriptedTransport(checks)
            let factory = TransportFactorySequence([try scriptedTransport(script), verification]) {
                SMBValidateNegotiateScriptTransport(inbound: [])
            }
            SMBTransportTestOverride.factory = factory.make
            defer { SMBTransportTestOverride.factory = nil }
            try await runCommand()
            XCTAssertEqual(factory.makeCount, 2)
            XCTAssertEqual(try unframed(verification.outbound).filter { try SMB2Header.decode($0).command == create }
                .map(createRequestName), expected, "\(command)")
        }
    }
}
