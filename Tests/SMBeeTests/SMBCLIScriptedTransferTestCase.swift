import Foundation
@testable import SMBee
import XCTest

/// Isolated filesystem and authenticated scripted transport shared by the CLI transfer contract tests.
class SMBCLIScriptedTransferTestCase: SMBeeTestCase, SMBeeTestHelpers {
    let treeId: UInt32 = 0x3344
    let share = "smb://user:pass@server/share"

    /// Script entries for a CREATE the server refuses.
    static let createNotFound: UInt16 = 0xFFF0
    static let createCollision: UInt16 = 0xFFF1
    static let createAccessDenied: UInt16 = 0xFFF2
    /// A rename (SET_INFO) the server refuses because the name is taken.
    static let renameCollision: UInt16 = 0xFFF3
    /// The CREATE of a stat of a directory.
    static let createDirectory: UInt16 = 0xFFF4
    /// The CREATE of a stat of a 5-byte file.
    static let createFiveBytes: UInt16 = 0xFFF5
    static let oneEmptyEntry: UInt16 = 0xFFF6
    static let twoFilesWithSkippedLink: UInt16 = 0xFFF8
    static let endOfDirectory: UInt16 = 0xFFF7

    func makeLocalDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-cli-atomic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Without `teardown` the script ends after `commands`, so the next request finds the connection closed.
    func scriptedTransport(_ commands: [UInt16], teardown: Bool = true) throws -> SMBValidateNegotiateScriptTransport {
        var responses = try authenticatedTreeResponses(treeId: treeId)
        for (index, command) in (commands + (teardown ? [SMB2Commands.treeDisconnect, SMB2Commands.logoff] : [])).enumerated() {
            let messageId = UInt64(4 + index)
            switch command {
            case Self.twoFilesWithSkippedLink:
                responses.append(try smb2QueryDirectoryResponse(entries: [
                    SMBTestWire.makeDirectoryEntry(name: "b.txt", isDirectory: false, nextOffset: 120),
                    SMBTestWire.makeDirectoryEntry(name: "link", isDirectory: false, nextOffset: 120, attributes: 0x400),
                    SMBTestWire.makeDirectoryEntry(name: "a.txt", isDirectory: false, nextOffset: 0)
                ], messageId: messageId, treeId: treeId))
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
            case SMB2Commands.read:
                responses.append(try smb2ReadResponse(Array("world".utf8), messageId: messageId, treeId: treeId))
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
}

/// Skips a test whose URL credential a password or an NT hash in the environment would replace.
func requireURLCredential() throws {
    guard ProcessInfo.processInfo.environment["SMB_PASSWORD"] == nil, ProcessInfo.processInfo.environment["SMB_NT_HASH"] == nil else {
        throw XCTSkip("SMB_PASSWORD / SMB_NT_HASH would supply a credential other than the URL's")
    }
}
