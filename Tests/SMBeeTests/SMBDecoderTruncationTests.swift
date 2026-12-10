import XCTest
@testable import SMBee

/// A server's reply must never crash the process: every decoder that reads one gets each prefix of a valid frame, alone and
/// with one byte changed, and has to throw or return (issue 138). A read past the end traps, which fails the whole run.
final class SMBDecoderTruncationTests: SMBeeTestCase, SMBeeTestHelpers {
    func testServerReplyDecodersSurviveEveryPrefixAndOneByteChange() throws {
        let fileId = Array(repeating: UInt8(7), count: 16)
        let shareStub = makeShareEnumStub([(name: "public", type: 0, comment: "c"), (name: "IPC$", type: 3, comment: "")])
        let cases: [(name: String, frame: [UInt8], decode: ([UInt8]) throws -> Void)] = [
            ("SMB2 header", try smb2EchoResponse(messageId: 4), { _ = try SMB2Header.decode($0) }),
            ("NEGOTIATE", try SMBTestWire.negotiateResponse(messageId: 0), { _ = try SMBNegotiateCodec.decodeResponse($0) }),
            (
                "TREE_CONNECT",
                try SMBTestWire.smb2TreeConnectResponse(treeId: 9, shareType: 1, shareFlags: 0, capabilities: 0, maximalAccess: 0x1f01ff),
                { _ = try SMB2TreeConnect.decodeResponse($0) }
            ),
            ("CREATE", try smb2CreateResponse(fileId: fileId, messageId: 5, treeId: 9), { _ = try SMB2Create.decodeOpenedFile($0) }),
            ("READ", try smb2ReadResponse([1, 2, 3, 4], messageId: 6, treeId: 9), { _ = try SMB2Read.decodeResponse($0) }),
            ("WRITE", try smb2WriteResponse(count: 4, messageId: 7, treeId: 9), { _ = try SMB2Write.decodeResponseCount($0) }),
            (
                "QUERY_INFO network open",
                try smb2QueryInfoResponse(size: 5, messageId: 8, treeId: 9),
                { _ = try SMB2QueryInfo.decodeNetworkOpenInformation($0) }
            ),
            (
                "QUERY_DIRECTORY",
                try smb2QueryDirectoryResponse(
                    entries: [
                        SMBTestWire.makeDirectoryEntry(name: "a.txt", isDirectory: false, nextOffset: 120),
                        SMBTestWire.makeDirectoryEntry(name: "dir", isDirectory: true, nextOffset: 0)
                    ],
                    messageId: 10,
                    treeId: 9
                ),
                { _ = try SMB2QueryDirectory.decodeResponse($0) }
            ),
            (
                "CHANGE_NOTIFY",
                try smb2ChangeNotifyResponse(
                    entries: [
                        makeFileNotifyEntry(action: 1, name: "a.txt", nextOffset: 24),
                        makeFileNotifyEntry(action: 2, name: "b", nextOffset: 0)
                    ],
                    messageId: 11,
                    treeId: 9
                ),
                { _ = try SMB2ChangeNotify.decodeResponse($0) }
            ),
            (
                "IOCTL",
                try smb2IoctlResponse(output: [1, 2, 3, 4, 5], status: SMB2Status.success, messageId: 12, treeId: 9, fileId: fileId),
                { _ = try SMB2Ioctl.decodeResponse($0) }
            ),
            ("DCERPC bind_ack", dcerpcBindAck(secondaryAddress: Array("\\PIPE\\srvsvc".utf8) + [0]), { try DCERPC.decodeBindAck($0) }),
            ("DCERPC response", try dcerpcResponsePDU(stub: shareStub, flags: 3), { _ = try DCERPC.decodeResponseStub($0) }),
            ("NetrShareEnum stub", shareStub, { _ = try SRVSVC.decodeNetrShareEnumResponse($0) }),
            (
                "NTLM challenge",
                makeNTLMChallengeMessage(targetInfo: hexBytes("070008000090d336b734c30100000000")),
                { _ = try NTLM.parseChallenge($0) }
            )
        ]
        for testCase in cases {
            try assertDecoderSurvivesPrefixesAndOneByteChanges(testCase.name, testCase.frame, testCase.decode)
        }
    }
}

/// Feeds `frame` to `decode` whole (it must decode), then each prefix, alone and with one byte changed. Writing the prefix's
/// own length lets a length field agree with the cut, so a decoder gets past its outer length check to the reads behind it.
/// A read past the end traps and fails the run.
func assertDecoderSurvivesPrefixesAndOneByteChanges(
    _ name: String,
    _ frame: [UInt8],
    _ decode: ([UInt8]) throws -> Void,
    file: StaticString = #filePath,
    line: UInt = #line
) throws {
    XCTAssertNoThrow(try decode(frame), "\(name): the valid frame decodes", file: file, line: line)
    for length in 0...frame.count {
        let prefix = Array(frame[0..<length])
        _ = try? decode(prefix)
        for index in prefix.indices {
            for value in [0x00, 0xff, UInt8(truncatingIfNeeded: length)] where prefix[index] != value {
                var changed = prefix
                changed[index] = value
                _ = try? decode(changed)
            }
        }
    }
}
