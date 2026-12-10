import Foundation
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
            try await remoteRecursiveBatchGlobEntries(session: session, rootPath: "remote", include: "*", exclude: [])
        }
        XCTAssertEqual(files.map(\.relativePath), ["plain.txt"])
        let creates = try unframed(transport.outbound).filter { try SMB2Header.decode($0).command == SMB2Commands.create }
        XCTAssertEqual(creates.count, 1, "the walk opened the reparse point")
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
        let outcome: Result<[RemoteBatchFile], Error> = try await awaitWithTimeout(seconds: 30, "mget -r over a deep tree") {
            do {
                return .success(try await remoteRecursiveBatchGlobEntries(session: session, rootPath: "remote", include: "*", exclude: []))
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

    private static func directoryId(_ index: Int) -> [UInt8] {
        Array(repeating: 0, count: 15) + [UInt8(truncatingIfNeeded: index + 1)]
    }
}
