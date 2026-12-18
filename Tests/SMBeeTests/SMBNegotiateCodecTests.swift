import Foundation
import XCTest
@testable import SMBee

final class SMBNegotiateCodecTests: SMBeeTestCase, SMBeeTestHelpers {
    /// `smbcli probe` reports what a connect would get only while both offer the same security mode and capabilities.
    func testProbeNegotiateRequestOffersWhatAConnectOffers() throws {
        let guid = UUID()
        let connectOffer = try SMBNegotiateRequestSnapshot.clientOffer(clientGuid: guid, dialects: SMBNegotiateCodec.probeDialects)
        let probe = try SMBNegotiateCodec.encodeRequest(clientGuid: guid, salt: SMBNegotiateCodec.makePreauthSalt())

        XCTAssertEqual(readUInt16LE(probe, at: 68), connectOffer.securityMode)
        XCTAssertEqual(readUInt32LE(probe, at: 72), connectOffer.capabilities)
    }

    func testNegotiateDecodeReportsServerCapabilitiesAndEncryptionSupport() throws {
        let plain = try SMBNegotiateCodec.decodeResponse(SMBTestWire.negotiateResponse(messageId: 0, capabilities: 0x0000_0007))
        XCTAssertEqual(plain.capabilities, 0x0000_0007)
        XCTAssertFalse(plain.supportsEncryption)

        let encrypting = try SMBNegotiateCodec.decodeResponse(
            SMBTestWire.negotiateResponse(messageId: 0, capabilities: SMBNegotiateConstants.globalCapEncryption))
        XCTAssertTrue(encrypting.supportsEncryption)

        // 2.x has no encryption even if a server sets the (3.x-only) capability bit.
        let smb21 = try SMBNegotiateCodec.decodeResponse(SMBTestWire.negotiateResponse(
            messageId: 0, dialect: SMBNegotiateConstants.dialect210, capabilities: SMBNegotiateConstants.globalCapEncryption))
        XCTAssertFalse(smb21.supportsEncryption)
    }

    func testNegotiateRequestRoundTripShape() throws {
        let request = try SMBNegotiateCodec.encodeRequest(
            clientGuid: UUID(uuidString: "00112233-4455-6677-8899-aabbccddeeff")!,
            salt: Array(repeating: 0xaa, count: 32)
        )
        let expectedHex =
            "fe534d4240000000000000000000010000000000000000000000000000000000" +
            "0000000000000000000000000000000000000000000000000000000000000000" +
            "24000500010000004000000033221100554477668899aabbccddeeff70000000" +
            "030000000202100200030203110300000100260000000000010020000100aaaaaaaaaaaaaaaaaaaa" +
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa00000200" + "0a0000000000" + "04000200010004000300" + "000000000000" +
            "080004000000000001000100"
        XCTAssertEqual(hex(request), expectedHex)

        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.command, SMBNegotiateConstants.commandNegotiate)
        XCTAssertEqual(header.messageId, 0)

        var reader = SMBByteReader(bytes: Array(request.dropFirst(64)))
        XCTAssertEqual(try reader.readUInt16LE(), 36)
        XCTAssertEqual(try reader.readUInt16LE(), 5)
        try reader.skip(count: 2 + 2 + 4 + 16)
        XCTAssertEqual(try reader.readUInt32LE(), 112)
        XCTAssertEqual(try reader.readUInt16LE(), 3)
        try reader.skip(count: 2)
        XCTAssertEqual(try reader.readUInt16LE(), SMBNegotiateConstants.dialect202)
        XCTAssertEqual(try reader.readUInt16LE(), SMBNegotiateConstants.dialect210)
        XCTAssertEqual(try reader.readUInt16LE(), SMBNegotiateConstants.dialect300)
        XCTAssertEqual(try reader.readUInt16LE(), SMBNegotiateConstants.dialect302)
        XCTAssertEqual(try reader.readUInt16LE(), SMBNegotiateConstants.dialect311)
    }

    func testNegotiateRequestCanLimitDialectsForAuthenticatedConnect() throws {
        let request = try SMBNegotiateCodec.encodeRequest(
            clientGuid: UUID(uuidString: "00112233-4455-6677-8899-aabbccddeeff")!,
            salt: Array(repeating: 0xaa, count: 32),
            offeredDialects: SMBNegotiateCodec.authenticatedDialects
        )

        XCTAssertEqual(readUInt16LE(request, at: 66), 3)
        XCTAssertEqual(readUInt16LE(request, at: 100), SMBNegotiateConstants.dialect300)
        XCTAssertEqual(readUInt16LE(request, at: 102), SMBNegotiateConstants.dialect302)
        XCTAssertEqual(readUInt16LE(request, at: 104), SMBNegotiateConstants.dialect311)
        XCTAssertEqual(readUInt32LE(request, at: 92), 112)
    }

    func testNegotiateRequestWithout311SendsZeroClientStartTimeAndNoContexts() throws {
        let request = try SMBNegotiateCodec.encodeRequest(
            clientGuid: UUID(uuidString: "00112233-4455-6677-8899-aabbccddeeff")!,
            salt: Array(repeating: 0xaa, count: 32),
            offeredDialects: [SMBNegotiateConstants.dialect300, SMBNegotiateConstants.dialect302]
        )

        XCTAssertEqual(readUInt16LE(request, at: 66), 2)
        XCTAssertEqual(Array(request[92..<100]), Array(repeating: 0, count: 8))
        XCTAssertEqual(request.count, 104)
    }

    func testNegotiateRequestContextAlignmentAndCount() throws {
        let request = try SMBNegotiateCodec.encodeRequest(
            clientGuid: UUID(uuidString: "00112233-4455-6677-8899-aabbccddeeff")!,
            salt: Array(repeating: 0xaa, count: 32)
        )

        let contextOffset = Int(readUInt32LE(request, at: 64 + 28))
        let contextCount = Int(readUInt16LE(request, at: 64 + 32))
        XCTAssertEqual(contextOffset, 112)
        XCTAssertEqual(contextOffset % 8, 0)
        XCTAssertEqual(contextCount, 3)
        XCTAssertEqual(Array(request[110..<112]), [0, 0])

        var offset = contextOffset
        var contextTypes: [UInt16] = []
        var encryptionData: [UInt8] = []
        var signingData: [UInt8] = []
        for index in 0..<contextCount {
            XCTAssertEqual(offset % 8, 0)
            let type = readUInt16LE(request, at: offset)
            let length = Int(readUInt16LE(request, at: offset + 2))
            contextTypes.append(type)
            if type == SMBNegotiateConstants.encryptionContext {
                encryptionData = Array(request[(offset + 8)..<(offset + 8 + length)])
            }
            if type == SMBNegotiateConstants.signingContext {
                signingData = Array(request[(offset + 8)..<(offset + 8 + length)])
            }
            let dataEnd = offset + 8 + length
            let nextOffset: Int
            if index == contextCount - 1 {
                nextOffset = dataEnd
                XCTAssertEqual(dataEnd, request.count)
            } else {
                nextOffset = offset + 8 + ((length + 7) / 8) * 8
                XCTAssertEqual(
                    Array(request[dataEnd..<nextOffset]),
                    Array(repeating: 0, count: nextOffset - dataEnd)
                )
            }
            offset = nextOffset
        }

        XCTAssertEqual(contextTypes, [
            SMBNegotiateConstants.preauthContext,
            SMBNegotiateConstants.encryptionContext,
            SMBNegotiateConstants.signingContext
        ])
        // AES-128 GCM / CCM first, then AES-256 GCM / CCM, as the Windows client orders them (issue 117).
        XCTAssertEqual(encryptionData, [0x04, 0x00, 0x02, 0x00, 0x01, 0x00, 0x04, 0x00, 0x03, 0x00])
        // AES-CMAC only: AES-128-GMAC leaks its GHASH key when a server signs with a nonce an attacker picks
        // (CVE-2026-126983, issue 311).
        XCTAssertEqual(signingData, [0x01, 0x00, 0x01, 0x00])
        XCTAssertEqual(offset, request.count)
    }

    /// The bytes of 00112233-4455-6677-8899-AABBCCDDEEFF on the wire, from Python's `uuid.UUID(...).bytes_le`.
    private static let serverGuidWireBytes: [UInt8] = [
        0x33, 0x22, 0x11, 0x00, 0x55, 0x44, 0x77, 0x66, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff
    ]

    /// MS-DTYP 2.3.4.2, against Python's `uuid.UUID(bytes_le: bytes(range(16)))` (issue 181).
    func testGUIDWireBytesPutTheFirstThreeFieldsLittleEndian() throws {
        let wire = Array(UInt8(0)..<16)
        let guid = try UUID(smbWireBytes: wire)
        XCTAssertEqual(guid.uuidString, "03020100-0504-0706-0809-0A0B0C0D0E0F")
        XCTAssertEqual(guid.smbWireBytes, wire)
    }

    func testNegotiateResponseRoundTrip() throws {
        let response = try makeNegotiateResponse()
        let parsed = try SMBNegotiateCodec.decodeResponse(response)
        XCTAssertEqual(parsed.dialect, SMBNegotiateConstants.dialect311)
        XCTAssertTrue(parsed.signingRequired)
        XCTAssertEqual(parsed.signingAlgorithm, SMBNegotiateConstants.aesGMAC)
        XCTAssertEqual(parsed.cipher, SMBNegotiateConstants.aes128GCM)
        XCTAssertEqual(parsed.preauthHashAlgorithm, SMBNegotiateConstants.sha512)
        XCTAssertEqual(parsed.serverGuid.uuidString, "00112233-4455-6677-8899-AABBCCDDEEFF")
        XCTAssertEqual(parsed.maxTransactSize, 1_048_576)
        XCTAssertEqual(parsed.maxReadSize, 1_048_576)
        XCTAssertEqual(parsed.maxWriteSize, 1_048_576)
    }

    func testNegotiateResponseAcceptsUnpaddedFinalContext() throws {
        let response = try makeNegotiateResponse(padFinalContext: false)
        let contextOffset = Int(readUInt32LE(response, at: 64 + 60))
        let signingOffset = contextOffset + 16 + 8 + 8

        XCTAssertEqual(readUInt16LE(response, at: signingOffset), SMBNegotiateConstants.signingContext)
        XCTAssertEqual(response.count, signingOffset + 8 + 4)

        let parsed = try SMBNegotiateCodec.decodeResponse(response)
        XCTAssertEqual(parsed.dialect, SMBNegotiateConstants.dialect311)
        XCTAssertEqual(parsed.signingAlgorithm, SMBNegotiateConstants.aesGMAC)
        XCTAssertEqual(parsed.cipher, SMBNegotiateConstants.aes128GCM)
        XCTAssertEqual(parsed.preauthHashAlgorithm, SMBNegotiateConstants.sha512)
    }

    func testNegotiateResponseBefore311HasNoContexts() throws {
        let response = try makeNegotiateResponse(
            dialect: SMBNegotiateConstants.dialect300,
            contextCount: 0,
            contextOffset: 0,
            includeContexts: false
        )
        let parsed = try SMBNegotiateCodec.decodeResponse(response)
        XCTAssertEqual(parsed.dialect, SMBNegotiateConstants.dialect300)
        XCTAssertTrue(parsed.signingRequired)
        XCTAssertNil(parsed.signingAlgorithm)
        XCTAssertNil(parsed.cipher)
        XCTAssertNil(parsed.preauthHashAlgorithm)
        XCTAssertEqual(parsed.serverGuid.uuidString, "00112233-4455-6677-8899-AABBCCDDEEFF")
        XCTAssertEqual(parsed.maxTransactSize, 1_048_576)
        XCTAssertEqual(parsed.maxReadSize, 1_048_576)
        XCTAssertEqual(parsed.maxWriteSize, 1_048_576)
    }

    func testNegotiateResponseRejectsInvalidContextOffset() throws {
        var response = try makeNegotiateResponse()
        writeUInt32LE(128, to: &response, at: 64 + 60)

        XCTAssertThrowsError(try SMBNegotiateCodec.decodeResponse(response)) { error in
            XCTAssertEqual(error as? SMBCodecError, .invalidValue("invalid NEGOTIATE context offset"))
        }
    }

    func testNegotiateResponseRejectsMalformedContextLength() throws {
        var response = try makeNegotiateResponse()
        let contextOffset = Int(readUInt32LE(response, at: 64 + 60))
        writeUInt16LE(5, to: &response, at: contextOffset + 2)

        XCTAssertThrowsError(try SMBNegotiateCodec.decodeResponse(response)) { error in
            XCTAssertEqual(error as? SMBCodecError, .invalidValue("invalid PREAUTH context length"))
        }
    }

    func testNegotiateResponseRejectsContextPastPacketEnd() throws {
        var response = try makeNegotiateResponse()
        let contextOffset = Int(readUInt32LE(response, at: 64 + 60))
        writeUInt16LE(0xff, to: &response, at: contextOffset + 2)

        XCTAssertThrowsError(try SMBNegotiateCodec.decodeResponse(response)) { error in
            XCTAssertEqual(error as? SMBCodecError, .truncated)
        }
    }

    private func makeNegotiateResponse(
        dialect: UInt16 = SMBNegotiateConstants.dialect311,
        contextCount: UInt16 = 3,
        contextOffset: UInt32 = 136,
        includeContexts: Bool = true,
        padFinalContext: Bool = true
    ) throws -> [UInt8] {
        let header = try SMB2Header(command: SMBNegotiateConstants.commandNegotiate, messageId: 0).encode()
        var body = SMBByteWriter()
        body.writeUInt16LE(65)
        body.writeUInt16LE(SMBNegotiateConstants.signingRequired)
        body.writeUInt16LE(dialect)
        body.writeUInt16LE(contextCount)
        body.writeBytes(Self.serverGuidWireBytes)
        body.writeUInt32LE(SMBNegotiateConstants.globalCapEncryption)
        body.writeUInt32LE(1_048_576)
        body.writeUInt32LE(1_048_576)
        body.writeUInt32LE(1_048_576)
        body.writeUInt64LE(0)
        body.writeUInt64LE(0)
        body.writeUInt16LE(0)
        body.writeUInt16LE(0)
        body.writeUInt32LE(contextOffset)
        var packet = header + body.bytes
        if includeContexts {
            packet.append(contentsOf: Array(repeating: 0, count: Int(contextOffset) - packet.count))

            SMBTestWire.appendContext(type: SMBNegotiateConstants.preauthContext, data: [1, 0, 0, 0, 1, 0], to: &packet)
            SMBTestWire.appendContext(type: SMBNegotiateConstants.encryptionContext, data: [1, 0, 2, 0], to: &packet)
            SMBTestWire.appendContext(type: SMBNegotiateConstants.signingContext, data: [1, 0, 2, 0], padTo8: padFinalContext, to: &packet)
        }
        return packet
    }
}
