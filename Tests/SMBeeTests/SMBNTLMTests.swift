import XCTest
@testable import SMBee

final class SMBNTLMTests: SMBeeTestCase, SMBeeTestHelpers {
    /// The user name is uppercased one character to one, as Samba and Windows do (issue 241 記録 12): "straße" hashes as
    /// "STRAßE", not "STRASSE".
    func testNTOWFv2UppercasesTheUserNameOneCharacterToOne() {
        XCTAssertEqual(NTLM.uppercasedPerCharacter("straße"), "STRA\u{00DF}E")
        XCTAssertEqual(NTLM.uppercasedPerCharacter("User\u{01C6}"), "USER\u{01C4}")
        XCTAssertEqual(NTLM.uppercasedPerCharacter("\u{0149}a"), "\u{0149}A", "ŉ's uppercase is two characters")
        XCTAssertEqual(
            NTLM.ntowfv2(password: "pw", username: "straße", domain: "WORKGROUP"),
            NTLM.ntowfv2(password: "pw", username: "STRA\u{00DF}E", domain: "WORKGROUP")
        )
        XCTAssertNotEqual(
            NTLM.ntowfv2(password: "pw", username: "straße", domain: "WORKGROUP"),
            NTLM.ntowfv2(password: "pw", username: "STRASSE", domain: "WORKGROUP")
        )
    }

    func testNTLMv2KnownVectors() {
        let ntowfv2 = NTLM.ntowfv2(password: "SecREt01", username: "User", domain: "Domain")
        XCTAssertEqual(hex(ntowfv2), "54993fb8ba7bc2d6eacaef6bdc226c49")
        let serverChallenge = hexBytes("0123456789abcdef")
        let blob = hexBytes(
            "01010000000000000090d336b734c301ffffff001122334400000000" +
            "02000c0044004f004d00410049004e00" +
            "01000c00530045005200560045005200" +
            "0400140064006f006d00610069006e002e0063006f006d00" +
            "030022007300650072007600650072002e0064006f006d00610069006e002e0063006f006d00" +
            "0000000000000000"
        )
        XCTAssertEqual(hex(NTLM.ntProofStr(ntowfv2: ntowfv2, serverChallenge: serverChallenge, blob: blob)), "2a8e1bc8a06222ed5301c3fbd2154d0b")
    }

    func testNTLMv2CredentialCanUseNTHashInsteadOfPassword() throws {
        let ntHash = MD4.hash(NTLM.utf16le("Password"))
        let credential = try SMBCredential(username: "User", ntHash: ntHash, domain: "Domain")

        XCTAssertEqual(credential.password, "")
        XCTAssertEqual(credential.ntHash, ntHash)
        XCTAssertEqual(
            try NTLM.ntowfv2(credential: credential),
            NTLM.ntowfv2(password: "Password", username: "User", domain: "Domain")
        )
    }

    func testNTLMv2CredentialRejectsInvalidNTHashLength() {
        XCTAssertThrowsError(try SMBCredential(username: "User", ntHash: [0], domain: "Domain"))
    }

    func testNTLMMICUsesExportedSessionKeyAndZeroedMICField() throws {
        let type1 = try NTLM.makeType1()
        let type2 = makeNTLMChallengeMessage(targetInfo: hexBytes("070008000090d336b734c30100000000"))
        let challenge = try NTLM.parseChallenge(type2)
        let exportedSessionKey = hexBytes("00112233445566778899aabbccddeeff")
        let authenticate = try NTLM.makeType3(
            credential: SMBCredential(username: "User", password: "Password", domain: "Domain"),
            challenge: challenge,
            negotiateMessage: type1,
            challengeMessage: type2,
            timestamp: 0x01c334b736d39000,
            clientChallenge: hexBytes("ffffff0011223344"),
            exportedSessionKey: exportedSessionKey
        )

        XCTAssertEqual(authenticate.message.count >= 88, true)
        XCTAssertEqual(readUInt32LE(authenticate.message, at: 60) & NTLM.negotiateKeyExchange, NTLM.negotiateKeyExchange)
        XCTAssertEqual(readUInt32LE(authenticate.message, at: 60) & NTLM.negotiateSeal, 0)
        XCTAssertNotEqual(Array(authenticate.message[72..<88]), Array(repeating: 0, count: 16))
        var zeroed = authenticate.message
        zeroed.replaceSubrange(72..<88, with: Array(repeating: 0, count: 16))
        XCTAssertEqual(
            Array(authenticate.message[72..<88]),
            SMBCrypto.hmacMD5(key: exportedSessionKey, message: type1 + type2 + zeroed)
        )
    }

    func testNTLMType3MICPathAddsRequiredAVPairs() throws {
        let type1 = try NTLM.makeType1()
        var targetInfo: [UInt8] = []
        appendAVPair(id: 1, value: NTLM.utf16le("SERVER"), to: &targetInfo)
        appendAVPair(id: 2, value: NTLM.utf16le("DOMAIN"), to: &targetInfo)
        appendAVPair(id: 3, value: NTLM.utf16le("server.domain.com"), to: &targetInfo)
        appendAVPair(id: 4, value: NTLM.utf16le("domain.com"), to: &targetInfo)
        appendAVPair(id: 7, value: hexBytes("0090d336b734c301"), to: &targetInfo)
        appendAVPair(id: 0, value: [], to: &targetInfo)
        let type2 = makeNTLMChallengeMessage(targetInfo: targetInfo)
        let challenge = try NTLM.parseChallenge(type2)
        let authenticate = try NTLM.makeType3(
            credential: SMBCredential(username: "User", password: "Password", domain: "Domain"),
            challenge: challenge,
            serverName: "169.254.69.111",
            negotiateMessage: type1,
            challengeMessage: type2,
            timestamp: 0x01c334b736d39000,
            clientChallenge: hexBytes("ffffff0011223344"),
            exportedSessionKey: hexBytes("00112233445566778899aabbccddeeff")
        )
        let ntChallengeResponse = try readSecurityBuffer(authenticate.message, at: 20)
        let blob = Array(ntChallengeResponse.dropFirst(16))
        let avPairs = try decodeNTLMv2BlobAVPairs(blob)

        XCTAssertEqual(avPairs.map { $0.id }, [1, 2, 3, 4, 7, 6, 9, 10, 0])
        XCTAssertEqual(avPairs.first { $0.id == 6 }?.value, [0x02, 0x00, 0x00, 0x00])
        XCTAssertEqual(avPairs.first { $0.id == 9 }?.value, NTLM.utf16le("cifs/169.254.69.111"))
        XCTAssertEqual(avPairs.first { $0.id == 10 }?.value, Array(repeating: 0, count: 16))
    }

    func testNTLMType3MICPathUpdatesExistingRequiredAVPairsWithoutDuplicates() throws {
        let type1 = try NTLM.makeType1()
        var targetInfo: [UInt8] = []
        appendAVPair(id: 1, value: NTLM.utf16le("SERVER"), to: &targetInfo)
        appendAVPair(id: 6, value: [0x01, 0x00, 0x00, 0x00], to: &targetInfo)
        appendAVPair(id: 7, value: hexBytes("0090d336b734c301"), to: &targetInfo)
        appendAVPair(id: 9, value: NTLM.utf16le("server-sent-target"), to: &targetInfo)
        appendAVPair(id: 10, value: Array(repeating: 0xff, count: 16), to: &targetInfo)
        appendAVPair(id: 0, value: [], to: &targetInfo)
        let type2 = makeNTLMChallengeMessage(targetInfo: targetInfo)
        let challenge = try NTLM.parseChallenge(type2)
        let authenticate = try NTLM.makeType3(
            credential: SMBCredential(username: "User", password: "Password", domain: "Domain"),
            challenge: challenge,
            serverName: "169.254.69.111",
            negotiateMessage: type1,
            challengeMessage: type2,
            timestamp: 0x01c334b736d39000,
            clientChallenge: hexBytes("ffffff0011223344"),
            exportedSessionKey: hexBytes("00112233445566778899aabbccddeeff")
        )
        let ntChallengeResponse = try readSecurityBuffer(authenticate.message, at: 20)
        let blob = Array(ntChallengeResponse.dropFirst(16))
        let avPairs = try decodeNTLMv2BlobAVPairs(blob)

        XCTAssertEqual(avPairs.map { $0.id }, [1, 6, 7, 9, 10, 0])
        XCTAssertEqual(avPairs.filter { $0.id == 6 }.count, 1)
        XCTAssertEqual(avPairs.first { $0.id == 6 }?.value, [0x03, 0x00, 0x00, 0x00])
        XCTAssertEqual(avPairs.filter { $0.id == 9 }.count, 1)
        XCTAssertEqual(avPairs.first { $0.id == 9 }?.value, NTLM.utf16le("cifs/169.254.69.111"))
        XCTAssertEqual(avPairs.filter { $0.id == 10 }.count, 1)
        XCTAssertEqual(avPairs.first { $0.id == 10 }?.value, Array(repeating: 0, count: 16))
    }

    func testNTLMClientSigningKeyAndMechListMICUseFixedVectors() throws {
        let exportedSessionKey = hexBytes("00112233445566778899aabbccddeeff")
        let signingKey = NTLM.clientSigningKey(exportedSessionKey: exportedSessionKey)
        let sealingKey = NTLM.clientSealingKey(exportedSessionKey: exportedSessionKey)
        let mic = NTLM.makeMechListMIC(exportedSessionKey: exportedSessionKey)

        XCTAssertEqual(hex(signingKey), "59d6baefd8fb9cfe7c66605162a2b238")
        XCTAssertEqual(hex(sealingKey), "248e660b070223ef5f92354062032e48")
        XCTAssertEqual(SPNEGO.ntlmMechTypeListDER, hexBytes("300c060a2b06010401823702020a"))
        XCTAssertEqual(hex(mic), "01000000549d70fe51ab6ebd00000000")
    }

    func testNTLMType1FixedBytesAndSecurityBuffers() throws {
        let type1 = try NTLM.makeType1()

        XCTAssertEqual(type1.count, 40)
        XCTAssertEqual(Array(type1[0..<8]), Array("NTLMSSP\0".utf8))
        XCTAssertEqual(readUInt32LE(type1, at: 8), 1)
        XCTAssertEqual(readUInt32LE(type1, at: 12), NTLM.negotiateFlags)
        XCTAssertEqual(hex(Array(type1[12..<16])), "358288e2")
        XCTAssertEqual(readUInt16LE(type1, at: 16), 0)
        XCTAssertEqual(readUInt16LE(type1, at: 18), 0)
        XCTAssertEqual(readUInt32LE(type1, at: 20), 40)
        XCTAssertEqual(readUInt16LE(type1, at: 24), 0)
        XCTAssertEqual(readUInt16LE(type1, at: 26), 0)
        XCTAssertEqual(readUInt32LE(type1, at: 28), 40)
        XCTAssertEqual(hex(Array(type1[32..<40])), "0601b11d0000000f")
    }

    func testNTLMType1DomainAndWorkstationSecurityBuffers() throws {
        let type1 = try NTLM.makeType1(domain: "dom", workstation: "wkst")

        XCTAssertEqual(readUInt16LE(type1, at: 16), 3)
        XCTAssertEqual(readUInt16LE(type1, at: 18), 3)
        XCTAssertEqual(readUInt32LE(type1, at: 20), 40)
        XCTAssertEqual(readUInt16LE(type1, at: 24), 4)
        XCTAssertEqual(readUInt16LE(type1, at: 26), 4)
        XCTAssertEqual(readUInt32LE(type1, at: 28), 43)
        XCTAssertEqual(String(bytes: type1[40..<43], encoding: .utf8), "DOM")
        XCTAssertEqual(String(bytes: type1[43..<47], encoding: .utf8), "WKST")
    }

    func testSPNEGONegTokenInitDERStructure() throws {
        let type1 = try NTLM.makeType1()
        let token = SPNEGO.wrapNegTokenInit(type1)

        var cursor = 0
        let applicationEnd = try expectDERTag(0x60, in: token, cursor: &cursor)

        let spnegoOIDEnd = try expectDERTag(0x06, in: token, cursor: &cursor)
        XCTAssertEqual(Array(token[cursor..<spnegoOIDEnd]), [0x2b, 0x06, 0x01, 0x05, 0x05, 0x02])
        cursor = spnegoOIDEnd

        let negTokenInitEnd = try expectDERTag(0xa0, in: token, cursor: &cursor)
        let sequenceEnd = try expectDERTag(0x30, in: token, cursor: &cursor)
        let mechTypesEnd = try expectDERTag(0xa0, in: token, cursor: &cursor)
        let listEnd = try expectDERTag(0x30, in: token, cursor: &cursor)
        let ntlmOIDEnd = try expectDERTag(0x06, in: token, cursor: &cursor)
        XCTAssertEqual(Array(token[cursor..<ntlmOIDEnd]), [0x2b, 0x06, 0x01, 0x04, 0x01, 0x82, 0x37, 0x02, 0x02, 0x0a])
        cursor = ntlmOIDEnd
        XCTAssertEqual(cursor, listEnd)
        XCTAssertEqual(cursor, mechTypesEnd)

        let mechTokenEnd = try expectDERTag(0xa2, in: token, cursor: &cursor)
        let octetEnd = try expectDERTag(0x04, in: token, cursor: &cursor)
        XCTAssertEqual(Array(token[cursor..<octetEnd]), type1)
        cursor = octetEnd
        XCTAssertEqual(cursor, mechTokenEnd)
        XCTAssertEqual(cursor, sequenceEnd)
        XCTAssertEqual(cursor, negTokenInitEnd)
        XCTAssertEqual(cursor, applicationEnd)
        XCTAssertEqual(cursor, token.count)
    }

    func testSPNEGONegTokenRespDERLengthMatchesSessionSetupSecurityBuffer() throws {
        let challenge = NTLMChallenge(
            targetName: [],
            flags: NTLM.negotiateFlags,
            serverChallenge: hexBytes("0123456789abcdef"),
            targetInfo: hexBytes(
                "02000c0044004f004d00410049004e00" +
                "01000c00530045005200560045005200" +
                "00000000"
            )
        )
        let type3 = try NTLM.makeType3(
            credential: SMBCredential(username: "User", password: "Password", domain: "Domain"),
            challenge: challenge,
            timestamp: 0,
            clientChallenge: hexBytes("ffffff0011223344")
        ).message
        let blob = SPNEGO.wrapNegTokenResp(type3)

        var cursor = 0
        let negTokenRespEnd = try expectDERTag(0xa1, in: blob, cursor: &cursor)
        let sequenceEnd = try expectDERTag(0x30, in: blob, cursor: &cursor)
        let responseTokenEnd = try expectDERTag(0xa2, in: blob, cursor: &cursor)
        let octetEnd = try expectDERTag(0x04, in: blob, cursor: &cursor)
        XCTAssertEqual(octetEnd - cursor, type3.count)
        XCTAssertEqual(Array(blob[cursor..<octetEnd]), type3)
        cursor = octetEnd
        XCTAssertEqual(cursor, responseTokenEnd)
        XCTAssertEqual(cursor, sequenceEnd)
        XCTAssertEqual(cursor, negTokenRespEnd)
        XCTAssertEqual(cursor, blob.count)

        let request = try SMB2SessionSetup.encodeRequest(
            messageId: 8,
            sessionId: 0x1122,
            securityBlob: blob,
            signed: false
        )
        XCTAssertEqual(readUInt16LE(request, at: 78), UInt16(blob.count))
        XCTAssertEqual(Array(request[88..<request.count]), blob)
    }

    func testSPNEGONegTokenRespIncludesMechListMIC() throws {
        let type3 = Array("type3".utf8)
        let mechListMIC = hexBytes("01000000549d70fe51ab6ebd00000000")
        let blob = SPNEGO.wrapNegTokenResp(type3, mechListMIC: mechListMIC)

        var cursor = 0
        let negTokenRespEnd = try expectDERTag(0xa1, in: blob, cursor: &cursor)
        let sequenceEnd = try expectDERTag(0x30, in: blob, cursor: &cursor)
        let responseTokenEnd = try expectDERTag(0xa2, in: blob, cursor: &cursor)
        let tokenEnd = try expectDERTag(0x04, in: blob, cursor: &cursor)
        XCTAssertEqual(Array(blob[cursor..<tokenEnd]), type3)
        cursor = tokenEnd
        XCTAssertEqual(cursor, responseTokenEnd)

        let micContextStart = cursor
        let mechListMICEnd = try expectDERTag(0xa3, in: blob, cursor: &cursor)
        let octetStart = cursor
        let octetEnd = try expectDERTag(0x04, in: blob, cursor: &cursor)
        XCTAssertEqual(octetEnd - cursor, 16)
        XCTAssertEqual(Array(blob[cursor..<octetEnd]), mechListMIC)
        XCTAssertEqual(Array(blob[micContextStart..<octetStart]), [0xa3, 0x12])
        cursor = octetEnd
        XCTAssertEqual(cursor, mechListMICEnd)
        XCTAssertEqual(cursor, sequenceEnd)
        XCTAssertEqual(cursor, negTokenRespEnd)
        XCTAssertEqual(cursor, blob.count)
    }

    private func decodeNTLMv2BlobAVPairs(_ blob: [UInt8]) throws -> [(id: UInt16, value: [UInt8])] {
        var offset = 28
        var pairs: [(id: UInt16, value: [UInt8])] = []
        while offset + 4 <= blob.count {
            let id = readUInt16LE(blob, at: offset)
            let length = Int(readUInt16LE(blob, at: offset + 2))
            offset += 4
            guard offset + length <= blob.count else { throw SMBCodecError.truncated }
            pairs.append((id, Array(blob[offset..<offset + length])))
            offset += length
            if id == 0 { return pairs }
        }
        throw SMBCodecError.invalidValue("NTLMv2 blob target info missing EOL")
    }

    private func appendAVPair(id: UInt16, value: [UInt8], to bytes: inout [UInt8]) {
        bytes.append(UInt8(id & 0xff))
        bytes.append(UInt8((id >> 8) & 0xff))
        bytes.append(UInt8(value.count & 0xff))
        bytes.append(UInt8((value.count >> 8) & 0xff))
        bytes.append(contentsOf: value)
    }

    private func expectDERTag(_ expectedTag: UInt8, in bytes: [UInt8], cursor: inout Int) throws -> Int {
        XCTAssertLessThan(cursor, bytes.count)
        XCTAssertEqual(bytes[cursor], expectedTag)
        cursor += 1
        let length = try readDERLength(bytes, cursor: &cursor)
        let end = cursor + length
        XCTAssertLessThanOrEqual(end, bytes.count)
        return end
    }

    private func readDERLength(_ bytes: [UInt8], cursor: inout Int) throws -> Int {
        XCTAssertLessThan(cursor, bytes.count)
        let first = bytes[cursor]
        cursor += 1
        if first & 0x80 == 0 {
            return Int(first)
        }
        let byteCount = Int(first & 0x7f)
        XCTAssertGreaterThan(byteCount, 0)
        XCTAssertLessThanOrEqual(byteCount, 2)
        XCTAssertLessThanOrEqual(cursor + byteCount, bytes.count)
        var value = 0
        for _ in 0..<byteCount {
            value = (value << 8) | Int(bytes[cursor])
            cursor += 1
        }
        return value
    }
}
