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
        } catch SMBCodecError.invalidValue("local destination already exists") {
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
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
            smb2QueryInfoResponse(size: 5, messageId: 5, treeId: 0x3344),
            smb2ReadResponse(Array("hello".utf8), messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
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
            smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            smb2QueryInfoResponse(size: 5, messageId: 1, treeId: 0x3344),
            smb2ReadResponse(Array("hello".utf8), messageId: 2, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 3, treeId: 0x3344)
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
        } catch SMBCodecError.invalidValue("local destination already exists") {
        } catch {
            XCTFail("\(entry): expected the local destination error, got \(error)")
        }
        XCTAssertEqual(try Data(contentsOf: destination), Data("created meanwhile".utf8), entry)
    }

    func testDownloadResumeAppendsFromExistingLocalSize() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = directory.appendingPathComponent("download.txt")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("hello ".utf8).write(to: destination)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let prefixTransport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
            smb2QueryInfoResponse(size: 11, messageId: 5, treeId: 0x3344),
            smb2ReadResponse(Array("hello ".utf8), messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]))
        let resumeTransport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
            smb2QueryInfoResponse(size: 11, messageId: 5, treeId: 0x3344),
            smb2ReadResponse(Array("world".utf8), messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]))
        let factory = TransportFactorySequence([prefixTransport, resumeTransport])
        SMBTransportTestOverride.factory = { factory.make() }
        defer { SMBTransportTestOverride.factory = nil }

        try await SMBee.download(
            host: "server",
            credential: SMBCredential(username: "user", password: "pass"),
            share: "share",
            path: "remote.txt",
            localFile: destination,
            overwrite: false,
            resume: true
        )

        XCTAssertEqual(try Data(contentsOf: destination), Data("hello world".utf8))
    }
}
