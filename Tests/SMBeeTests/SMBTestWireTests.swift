import XCTest
@testable import SMBee

final class SMBTestWireTests: SMBeeTestCase {
    func testUnframedReturnsEachPayloadAndThrowsOnTruncatedInput() throws {
        let first: [UInt8] = [0xfe, 0x53]
        let second: [UInt8] = [0x01, 0x02, 0x03]
        let stream = try SMBTestWire.framed([first, second])

        XCTAssertEqual(try SMBTestWire.unframed(stream), [first, second])
        XCTAssertThrowsError(try SMBTestWire.unframed(Array(stream.dropLast())))
        XCTAssertThrowsError(try SMBTestWire.unframed([0, 0, 0]))
    }

    func testUncompoundedReturnsWhatCompoundedJoined() throws {
        let first = try SMB2Header(command: SMB2Commands.create, messageId: 1).encode() + [1]
        let second = try SMB2Header(command: SMB2Commands.close, messageId: 2).encode() + [2, 3]
        let frame = SMBTestWire.compounded([first, second])

        let messages = try SMBTestWire.uncompounded(frame)
        XCTAssertEqual(messages.map(\.count), [72, 66])
        XCTAssertEqual(messages.flatMap { $0 }, frame)
        XCTAssertEqual(messages.last, second)
        XCTAssertEqual(try SMBTestWire.commands(SMBTestWire.framed([frame, second])), [SMB2Commands.create, SMB2Commands.close, SMB2Commands.close])
        XCTAssertThrowsError(try SMBTestWire.uncompounded(Array(frame.prefix(72))))
    }

    func testNegotiateResponseDecodesWithProductionCodecAndPointsSecurityBufferAtBodyEnd() throws {
        let response = try SMBTestWire.negotiateResponse(
            messageId: 0,
            capabilities: SMBNegotiateConstants.globalCapEncryption,
            maxTransactSize: 65_536
        )

        let result = try SMBNegotiateCodec.decodeResponse(response)

        XCTAssertEqual(result.dialect, SMBNegotiateConstants.dialect302)
        XCTAssertEqual(result.capabilities, SMBNegotiateConstants.globalCapEncryption)
        XCTAssertEqual(result.maxTransactSize, 65_536)
        // MS-SMB2 §2.2.4: SecurityBufferOffset and SecurityBufferLength sit at body offsets 56 and 58.
        XCTAssertEqual(Int(readUInt16LE(response, at: SMB2Header.encodedSize + 56)), response.count)
        XCTAssertEqual(readUInt16LE(response, at: SMB2Header.encodedSize + 58), 0)
    }

    func testDialect311NegotiateResponseDecodesItsContexts() throws {
        let result = try SMBNegotiateCodec.decodeResponse(
            SMBTestWire.negotiateResponse(messageId: 0, dialect: SMBNegotiateConstants.dialect311)
        )

        XCTAssertEqual(result.dialect, SMBNegotiateConstants.dialect311)
        XCTAssertNotNil(result.preauthHashAlgorithm)
        XCTAssertNotNil(result.signingAlgorithm)
    }

    func testSessionSetupChallengeParsesWithProductionNTLMDecoder() throws {
        let response = try SMBTestWire.sessionSetupChallengeResponse(messageId: 1, sessionId: 0x1122)

        let challenge = try NTLM.parseChallenge(SPNEGO.unwrapNTLMToken(SMB2SessionSetup.decodeResponse(response)))

        XCTAssertEqual(challenge.serverChallenge, [0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef])
        XCTAssertEqual(challenge.targetName, NTLM.utf16le("Server"))
        XCTAssertFalse(challenge.targetInfo.isEmpty)
    }

    func testTreeConnectResponseDecodesWithProductionCodec() throws {
        let result = try SMB2TreeConnect.decodeResponse(SMBTestWire.smb2TreeConnectResponse(
            treeId: 0x3344,
            shareType: 1,
            shareFlags: SMBTreeConnectConstants.shareFlagEncryptData,
            capabilities: 0x8,
            maximalAccess: 0x001f_01ff
        ))

        XCTAssertEqual(result, SMBTreeConnectResult(
            treeId: 0x3344,
            shareType: 1,
            shareFlags: SMBTreeConnectConstants.shareFlagEncryptData,
            capabilities: 0x8,
            maximalAccess: 0x001f_01ff
        ))
    }

    func testDirectoryEntriesDecodeWithProductionCodec() throws {
        let file = SMBTestWire.makeDirectoryEntry(name: "a.txt", isDirectory: false, fileSize: 3, nextOffset: 0)
        let directory = SMBTestWire.makeDirectoryEntry(
            name: "dir",
            isDirectory: true,
            nextOffset: UInt32(file.count)
        )

        let entries = try SMB2QueryDirectory.decodeResponse(
            SMBTestWire.smb2QueryDirectoryResponse(entries: [directory, file], messageId: 5, treeId: 0x3344)
        ).entries

        XCTAssertEqual(entries.map(\.name), ["dir", "a.txt"])
        XCTAssertEqual(entries.map(\.isDirectory), [true, false])
        XCTAssertEqual(entries.last?.fileSize, 3)
    }
}
