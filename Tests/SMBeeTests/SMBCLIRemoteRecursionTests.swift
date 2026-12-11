@testable import SMBee
@testable import smbcli
import XCTest

/// `mget -r` walks the remote tree with the same rules as the library's `get -r`: it does not enter reparse points and
/// refuses a tree deeper than `SMBPath.maxRecursionDepth` (issue 129).
final class SMBCLIRemoteRecursionTests: SMBeeTestCase, SMBeeTestHelpers {
    private static let treeId: UInt32 = 0x3344

    func testMgetDoesNotEnterOrDownloadReparsePoints() async throws {
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2CreateResponse(fileId: Self.directoryId(0), messageId: 4, treeId: Self.treeId),
            smb2QueryDirectoryResponse(
                entries: [
                    SMBTestWire.makeDirectoryEntry(
                        name: "linked-directory",
                        isDirectory: true,
                        nextOffset: 160,
                        attributes: SMBFileAttributes.directory | SMBFileAttributes.reparsePoint
                    ),
                    SMBTestWire.makeDirectoryEntry(
                        name: "linked-file.txt",
                        isDirectory: false,
                        nextOffset: 160,
                        attributes: SMBFileAttributes.reparsePoint
                    ),
                    SMBTestWire.makeDirectoryEntry(name: "plain.txt", isDirectory: false, nextOffset: 0)
                ],
                messageId: 5,
                treeId: Self.treeId
            ),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: Self.treeId)
        ]), credential: .anonymous)
        let session = try await SMBClient.connect(host: "server", share: "share", credential: .anonymous, makeTransport: { transport })
        // A walk that enters the link sends a CREATE the script does not answer, so it fails or hangs instead of passing.
        let files = try await awaitWithTimeout(seconds: 10, "mget -r over a reparse point") {
            try await remoteBatchGlobEntries(session: session, rootPath: "remote", include: "*", exclude: [], recursive: true)
        }
        XCTAssertEqual(files.files.map(\.relativePath), ["plain.txt"])
        XCTAssertEqual(files.skippedReparsePoints.map(\.relativePath), ["linked-directory", "linked-file.txt"])
        let creates = try unframed(transport.outbound).filter { try SMB2Header.decode($0).command == SMB2Commands.create }
        XCTAssertEqual(creates.count, 1, "the walk opened the reparse point")
    }

    /// Without -r, mget walks the same way but stays in the root: it does not download a reparse file there
    /// nor reports a reparse directory, and `--exclude` drops a reparse file before it is reported.
    func testMgetWithoutRecursionSkipsReparseFilesItWouldHavePicked() async throws {
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2CreateResponse(fileId: Self.directoryId(0), messageId: 4, treeId: Self.treeId),
            smb2QueryDirectoryResponse(
                entries: [
                    SMBTestWire.makeDirectoryEntry(
                        name: "linked-directory", isDirectory: true, nextOffset: 160,
                        attributes: SMBFileAttributes.directory | SMBFileAttributes.reparsePoint
                    ),
                    SMBTestWire.makeDirectoryEntry(name: "linked.txt", isDirectory: false, nextOffset: 160, attributes: SMBFileAttributes.reparsePoint),
                    SMBTestWire.makeDirectoryEntry(name: "linked.tmp", isDirectory: false, nextOffset: 160, attributes: SMBFileAttributes.reparsePoint),
                    SMBTestWire.makeDirectoryEntry(name: "linked.log", isDirectory: false, nextOffset: 160, attributes: SMBFileAttributes.reparsePoint),
                    SMBTestWire.makeDirectoryEntry(name: "plain-directory", isDirectory: true, nextOffset: 160),
                    SMBTestWire.makeDirectoryEntry(name: "plain.txt", isDirectory: false, nextOffset: 0)
                ],
                messageId: 5,
                treeId: Self.treeId
            ),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: Self.treeId)
        ]), credential: .anonymous)
        let session = try await SMBClient.connect(host: "server", share: "share", credential: .anonymous, makeTransport: { transport })
        let listing = try await awaitWithTimeout(seconds: 10, "mget over a reparse file") {
            try await remoteBatchGlobEntries(session: session, rootPath: "remote", include: "*.t*", exclude: ["*.tmp"], recursive: false)
        }
        XCTAssertEqual(listing.files.map(\.relativePath), ["plain.txt"])
        XCTAssertEqual(listing.skippedReparsePoints.map(\.relativePath), ["linked.txt"])
        XCTAssertFalse(listing.isEmpty)
        XCTAssertEqual(
            try listing.reparseSkipActions(remoteRoot: "remote", localDirectory: "/tmp/out"),
            [RemoteBatchListing.SkipAction(source: "remote\\linked.txt", destination: "/tmp/out/linked.txt")]
        )
        // A listing holding only a reparse point is not "no files matched": mget reports the skip instead of the warning.
        XCTAssertFalse(RemoteBatchListing(skippedReparsePoints: listing.skippedReparsePoints).isEmpty)
        XCTAssertTrue(RemoteBatchListing().isEmpty)
        let creates = try unframed(transport.outbound).filter { try SMB2Header.decode($0).command == SMB2Commands.create }
        XCTAssertEqual(creates.count, 1, "mget without -r opened a subdirectory")
    }

    func testMgetRefusesATreeDeeperThanTheLibraryLimit() async throws {
        var responses = try authenticatedTreeResponses(credential: .anonymous)
        // Directories at depth 0 through maxRecursionDepth, each holding one child directory.
        for depth in 0...SMBPath.maxRecursionDepth {
            let messageId = UInt64(4 + depth * 4)
            responses += [
                try smb2CreateResponse(fileId: Self.directoryId(depth), messageId: messageId, treeId: Self.treeId),
                try smb2QueryDirectoryResponse(
                    entries: [SMBTestWire.makeDirectoryEntry(name: "d\(depth + 1)", isDirectory: true, nextOffset: 0)],
                    messageId: messageId + 1,
                    treeId: Self.treeId
                ),
                try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: messageId + 2, treeId: Self.treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: messageId + 3, treeId: Self.treeId)
            ]
        }
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(responses), credential: .anonymous)
        let session = try await SMBClient.connect(host: "server", share: "share", credential: .anonymous, makeTransport: { transport })
        let outcome: Result<RemoteBatchListing, Error> = try await awaitWithTimeout(seconds: 30, "mget -r over a deep tree") {
            do {
                return .success(try await remoteBatchGlobEntries(session: session, rootPath: "remote", include: "*", exclude: [], recursive: true))
            } catch {
                return .failure(error)
            }
        }
        guard case .failure(SMBError.invalidRecursion) = outcome else {
            return XCTFail("expected invalidRecursion, got \(outcome)")
        }
        let creates = try unframed(transport.outbound).filter { try SMB2Header.decode($0).command == SMB2Commands.create }
        XCTAssertEqual(creates.count, SMBPath.maxRecursionDepth + 1, "the walk listed a directory past the limit")
    }

    /// `mget -r --exclude` picks the files `get -r --exclude` picks: a pattern written with `/` matches a remote path
    /// joined with `\`, and an excluded directory is not entered.
    func testMgetExcludesWhatGetExcludes() async throws {
        // The tree: `sub` (holding `a.tmp` and `keep.txt`) and `top.tmp`.
        let cases: [(exclude: [String], listsSub: Bool, expected: [String])] = [
            (["sub/*.tmp"], true, ["sub\\keep.txt", "top.tmp"]),
            (["sub"], false, ["top.tmp"])
        ]
        for testCase in cases {
            let exclude = testCase.exclude
            let mgetTransport = SMBValidateNegotiateScriptTransport(
                inbound: try framed(excludeTreeResponses(listsSub: testCase.listsSub)), credential: .anonymous
            )
            let mget = try await awaitWithTimeout(seconds: 10, "mget -r --exclude \(exclude)") {
                let session = try await SMBClient.connect(host: "server", share: "share", credential: .anonymous, makeTransport: { mgetTransport })
                return try await remoteBatchGlobEntries(session: session, rootPath: "remote", include: "*", exclude: exclude, recursive: true)
                    .files.map(\.relativePath)
            }
            let teardownId: UInt64 = testCase.listsSub ? 12 : 8
            let getTransport = SMBValidateNegotiateScriptTransport(
                inbound: try framed(excludeTreeResponses(listsSub: testCase.listsSub) + [
                    smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: teardownId, treeId: Self.treeId),
                    smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: teardownId + 1, treeId: 0)
                ]),
                credential: .anonymous
            )
            let actions = RecursiveActionRecorder()
            let localDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
            try await awaitWithTimeout(seconds: 10, "get -r --exclude \(exclude)") {
                try await SMBClient.downloadDirectory(
                    host: "server", share: "share", path: "remote", localDirectory: localDirectory,
                    dryRun: true, exclude: exclude, credential: .anonymous,
                    makeTransport: { getTransport }, onAction: { actions.append($0) }
                )
            }
            let get = actions.actions.filter { $0.kind == .download }.map(\.relativePath).sorted()
            XCTAssertEqual(get, testCase.expected, "get -r --exclude \(testCase.exclude)")
            XCTAssertEqual(mget, get, "mget -r --exclude \(testCase.exclude)")
        }
    }

    private func excludeTreeResponses(listsSub: Bool) throws -> [[UInt8]] {
        var responses = try authenticatedTreeResponses(credential: .anonymous) + [
            smb2CreateResponse(fileId: Self.directoryId(0), messageId: 4, treeId: Self.treeId),
            smb2QueryDirectoryResponse(
                entries: [
                    SMBTestWire.makeDirectoryEntry(name: "sub", isDirectory: true, nextOffset: 160),
                    SMBTestWire.makeDirectoryEntry(name: "top.tmp", isDirectory: false, nextOffset: 0)
                ],
                messageId: 5,
                treeId: Self.treeId
            ),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: Self.treeId)
        ]
        if listsSub {
            responses += [
                try smb2CreateResponse(fileId: Self.directoryId(1), messageId: 8, treeId: Self.treeId),
                try smb2QueryDirectoryResponse(
                    entries: [
                        SMBTestWire.makeDirectoryEntry(name: "a.tmp", isDirectory: false, nextOffset: 160),
                        SMBTestWire.makeDirectoryEntry(name: "keep.txt", isDirectory: false, nextOffset: 0)
                    ],
                    messageId: 9,
                    treeId: Self.treeId
                ),
                try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 10, treeId: Self.treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 11, treeId: Self.treeId)
            ]
        }
        return responses
    }

    private static func directoryId(_ index: Int) -> [UInt8] {
        Array(repeating: 0, count: 15) + [UInt8(truncatingIfNeeded: index + 1)]
    }
}
