import Crypto
import XCTest
@testable import SMBee

final class SMBCryptoPrimitiveTests: SMBeeTestCase, SMBeeTestHelpers {
    func testMD4RFC1320Vectors() {
        XCTAssertEqual(hex(MD4.hash([])), "31d6cfe0d16ae931b73c59d7e0c089c0")
        XCTAssertEqual(hex(MD4.hash(Array("a".utf8))), "bde52cb31de33e46245e05fbdbd6fb24")
        XCTAssertEqual(hex(MD4.hash(Array("abc".utf8))), "a448017aaf21d8525fc10ae87aa6729d")
        XCTAssertEqual(hex(MD4.hash(Array("message digest".utf8))), "d9130a8164549fe818874806e1c7014b")
    }

    func testHMACAndSHAUsingSwiftCryptoVectors() {
        let hmacMD5 = HMAC<Insecure.MD5>.authenticationCode(
            for: Array("Hi There".utf8),
            using: SymmetricKey(data: Array(repeating: 0x0b, count: 16))
        )
        XCTAssertEqual(hex(Array(hmacMD5)), "9294727a3638bb1c13f48ef8158bfc9d")

        let hmacSHA256 = SMBCrypto.hmacSHA256(
            key: Array(repeating: 0x0b, count: 20),
            message: Array("Hi There".utf8)
        )
        XCTAssertEqual(
            hex(hmacSHA256),
            "b0344c61d8db38535ca8afceaf0bf12b"
                + "881dc200c9833da726e9376c2e32cff7"
        )

        XCTAssertEqual(
            hex(SMBCrypto.sha512(Array("abc".utf8))),
            "ddaf35a193617abacc417349ae204131"
                + "12e6fa4e89a97ea20a9eeee64b55d39a"
                + "2192992a274fc1a836ba3c23a3feebbd"
                + "454d4423643ce80e2a9ac94fa54ca49f"
        )
    }

    func testAESGCMAndGMACNISTVectors() throws {
        let key = Array(repeating: UInt8(0), count: 16)
        let nonce = Array(repeating: UInt8(0), count: 12)
        let gcm = try SMBCrypto.aesGCMSeal(key: key, nonce: nonce, plaintext: [], authenticatedData: [])
        XCTAssertEqual(gcm.ciphertext, [])
        XCTAssertEqual(hex(gcm.tag), "58e2fccefa7e3061367f1d57a4e7455a")

        let gmac = try SMBCrypto.aesGMAC(key: key, nonce: nonce, authenticatedData: [])
        XCTAssertEqual(hex(gmac), "58e2fccefa7e3061367f1d57a4e7455a")
    }

    func testSMB311GMACSigningNonceUsesMessageIdAndSenderFlags() {
        XCTAssertEqual(
            hex(SMBSessionSigning.gmacNonce(messageId: 0x0102_0304_0506_0708, command: SMB2Commands.read, sender: .client)),
            "080706050403020100000000"
        )
        XCTAssertEqual(
            hex(SMBSessionSigning.gmacNonce(messageId: 0x0102_0304_0506_0708, command: SMB2Commands.read, sender: .server)),
            "080706050403020101000000"
        )
        XCTAssertEqual(
            hex(SMBSessionSigning.gmacNonce(messageId: 0x0102_0304_0506_0708, command: SMB2Commands.cancel, sender: .client)),
            "080706050403020102000000"
        )
    }

    func testSMB311GMACSignatureZeroesHeaderSignatureField() throws {
        let key = hexBytes("000102030405060708090a0b0c0d0e0f")
        var packet = try SMB2Header(
            command: SMB2Commands.read,
            flags: SMB2Flags.signed,
            messageId: 7,
            treeId: 0x3344,
            sessionId: 0x1122,
            signature: Array(repeating: 0xaa, count: 16)
        ).encode()
        packet.append(contentsOf: [0x11, 0x22, 0x33, 0x44])
        var normalized = packet
        normalized.replaceSubrange(48..<64, with: Array(repeating: 0, count: 16))

        let signature = try SMBSessionSigning.signature(algorithm: .aesGMAC, key: key, packet: packet, sender: .server)
        let expected = try SMBCrypto.aesGMAC(
            key: key,
            nonce: hexBytes("070000000000000001000000"),
            authenticatedData: normalized
        )
        XCTAssertEqual(signature, expected)
    }

    func testAESCMACRFC4493Vectors() throws {
        let key = hexBytes("2b7e151628aed2a6abf7158809cf4f3c")
        let message = hexBytes(
            "6bc1bee22e409f96e93d7e117393172a" +
            "ae2d8a571e03ac9c9eb76fac45af8e51" +
            "30c81c46a35ce411"
        )
        XCTAssertEqual(hex(try AESBlockCipher.encryptBlock(key: key, block: hexBytes("6bc1bee22e409f96e93d7e117393172a"))), "3ad77bb40d7a3660a89ecaf32466ef97")
        XCTAssertEqual(hex(try AESCMAC.authenticationCode(key: key, message: [])), "bb1d6929e95937287fa37d129b756746")
        XCTAssertEqual(hex(try AESCMAC.authenticationCode(key: key, message: Array(message[0..<16]))), "070a16b46b4d4144f79bdd9dd04a287c")
        XCTAssertEqual(hex(try AESCMAC.authenticationCode(key: key, message: message)), "dfa66747de9ae63030ca32611497c827")
        XCTAssertEqual(
            hex(try AESCMAC.authenticationCode(key: key, message: hexBytes(
                "6bc1bee22e409f96e93d7e117393172a" +
                "ae2d8a571e03ac9c9eb76fac45af8e51" +
                "30c81c46a35ce411e5fbc1191a0a52ef" +
                "f69f2445df4f9b17ad2b417be66c3710"
            ))),
            "51f0bebf7e3b9d92fc49741779363cfe"
        )
    }

    func testAESCMACBoundaryLengthsMatchReferenceImplementation() throws {
        let key = Array(UInt8(0)..<UInt8(16))
        for length in [0, 1, 15, 16, 17, 31, 32, 33, 63, 64, 65, 65_536] {
            let message = (0..<length).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
            XCTAssertEqual(
                try AESCMAC.authenticationCode(key: key, message: message),
                try referenceAESCMAC(key: key, message: message),
                "AES-CMAC mismatch at message length \(length)"
            )
            XCTAssertEqual(
                try AESCMAC.pureSwiftAuthenticationCode(key: key, message: message),
                try AESCMAC.authenticationCode(key: key, message: message),
                "pure Swift and CryptoExtras differ at message length \(length)"
            )
        }
    }

    func testAESCMACConcurrentOneShotSigningMatchesReference() async throws {
        let key = Array(UInt8(0)..<UInt8(16))
        let message = (0..<65_536).map { UInt8(truncatingIfNeeded: $0 &* 17 &+ 3) }
        let expected = try referenceAESCMAC(key: key, message: message)
        try await withThrowingTaskGroup(of: [UInt8].self) { group in
            for _ in 0..<64 {
                group.addTask { try AESCMAC.authenticationCode(key: key, message: message) }
            }
            for try await signature in group {
                XCTAssertEqual(signature, expected)
            }
        }
    }

    func testAESCCMRFC3610Vector() throws {
        let key = hexBytes("c0c1c2c3c4c5c6c7c8c9cacbcccdcecf")
        let nonce = hexBytes("00000003020100a0a1a2a3a4a5")
        let aad = hexBytes("0001020304050607")
        let plaintext = hexBytes("08090a0b0c0d0e0f101112131415161718191a1b1c1d1e")
        let sealed = try AESCCM.seal(
            key: key,
            nonce: nonce,
            plaintext: plaintext,
            authenticatedData: aad,
            tagLength: 8
        )
        XCTAssertEqual(hex(sealed.ciphertext + sealed.tag), "588c979a61c663d2f066d0c2c0f989806d5f6b61dac38417e8d12cfdf926e0")
        XCTAssertEqual(
            try AESCCM.open(key: key, nonce: nonce, ciphertext: sealed.ciphertext, authenticatedData: aad, tag: sealed.tag),
            plaintext
        )
    }

    func testSMB3TransformHeaderRoundTripAndCCM() throws {
        let key = hexBytes("000102030405060708090a0b0c0d0e0f")
        let plaintext = Array("plain SMB2 message".utf8)
        let nonce11 = hexBytes("00112233445566778899aa")
        var header = SMB3TransformHeader(
            signature: Array(repeating: 0, count: 16),
            nonce: nonce11 + Array(repeating: 0, count: 5),
            originalMessageSize: UInt32(plaintext.count),
            flags: SMB3TransformHeader.encryptedFlag,
            sessionId: 0x0102_0304_0506_0708
        )
        let sealed = try AESCCM.seal(
            key: key,
            nonce: nonce11,
            plaintext: plaintext,
            authenticatedData: header.authenticatedData(),
            tagLength: 16
        )
        header.signature = sealed.tag
        let encoded = try header.encode()
        let authenticatedData = try header.authenticatedData()
        XCTAssertEqual(encoded.count, SMB3TransformHeader.encodedSize)
        XCTAssertEqual(try SMB3TransformHeader.decode(encoded), header)
        XCTAssertEqual(authenticatedData, Array(encoded[20..<52]))
        XCTAssertEqual(authenticatedData.count, 32)
        XCTAssertEqual(Array(header.nonce.prefix(11)), nonce11)
        XCTAssertEqual(Array(header.nonce.dropFirst(11)), Array(repeating: 0, count: 5))
        XCTAssertEqual(
            try AESCCM.open(
                key: key,
                nonce: nonce11,
                ciphertext: sealed.ciphertext,
                authenticatedData: header.authenticatedData(),
                tag: header.signature
            ),
            plaintext
        )
    }

    func testSMB3TransformHeaderRoundTripAndGCM() throws {
        let key = hexBytes("000102030405060708090a0b0c0d0e0f")
        let plaintext = Array("SMB 3.1.1 encrypted message".utf8)
        let nonce12 = hexBytes("00112233445566778899aabb")
        var header = SMB3TransformHeader(
            signature: Array(repeating: 0, count: 16),
            nonce: nonce12 + Array(repeating: 0, count: 4),
            originalMessageSize: UInt32(plaintext.count),
            flags: SMB3TransformHeader.encryptedFlag,
            sessionId: 0x0102_0304_0506_0708
        )
        let sealed = try SMBCrypto.aesGCMSeal(
            key: key,
            nonce: nonce12,
            plaintext: plaintext,
            authenticatedData: header.authenticatedData()
        )
        header.signature = sealed.tag
        let encoded = try header.encode()

        XCTAssertEqual(encoded.count, SMB3TransformHeader.encodedSize)
        XCTAssertEqual(try SMB3TransformHeader.decode(encoded), header)
        XCTAssertEqual(try header.authenticatedData(), Array(encoded[20..<52]))
        XCTAssertEqual(Array(header.nonce.prefix(12)), nonce12)
        XCTAssertEqual(Array(header.nonce.dropFirst(12)), Array(repeating: 0, count: 4))
        XCTAssertEqual(hex(sealed.ciphertext), "be9e094aa4ce9f28c84a63e967be3521f7d7e06e17fc8b098a59ce")
        XCTAssertEqual(hex(header.signature), "312e6806dd9818cfb5ec7d6faf6e49ac")
        XCTAssertEqual(
            try SMBCrypto.aesGCMOpen(
                key: key,
                nonce: nonce12,
                ciphertext: sealed.ciphertext,
                authenticatedData: header.authenticatedData(),
                tag: header.signature
            ),
            plaintext
        )
    }

    func testAESGCMOpenReportsATamperedTagAsSMBCodecError() throws {
        let key = Array(repeating: UInt8(0x11), count: 16)
        let nonce = Array(repeating: UInt8(0x22), count: 12)
        let sealed = try SMBCrypto.aesGCMSeal(key: key, nonce: nonce, plaintext: [1, 2, 3], authenticatedData: [4, 5])
        var tag = sealed.tag
        tag[0] ^= 0x01
        XCTAssertThrowsError(try SMBCrypto.aesGCMOpen(
            key: key,
            nonce: nonce,
            ciphertext: sealed.ciphertext,
            authenticatedData: [4, 5],
            tag: tag
        )) { error in
            guard case SMBCodecError.invalidValue(let message) = error else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual(message, "AES-GCM authentication failed")
        }
    }

    func testSMB3TransformNonceLengthMatchesEncryptionAlgorithmNonceSizes() {
        XCTAssertEqual(
            SMBSessionSecurityContext.transformNonce(counter: 0x0102_0304_0506_0708, length: 11),
            hexBytes("0102030405060708000000")
        )
        XCTAssertEqual(
            SMBSessionSecurityContext.transformNonce(counter: 0x0102_0304_0506_0708, length: 12),
            hexBytes("010203040506070800000000")
        )
    }

    func testSMB311PreauthIntegrityHashAndKDFLabels() {
        let messages = [
            Array("NEGOTIATE request fixture".utf8),
            Array("SESSION_SETUP response fixture".utf8)
        ]
        let preauthHash = SMBCrypto.smb311PreauthIntegrityHash(messages)
        let sessionKey = Array(UInt8(0)...UInt8(15))

        // Labels are the ASCII string WITH terminating null (MS-SMB2 §3.1.4.2). The derived
        // keys below are validated against real Samba 3.1.1 signing-required (E2E green), not
        // only self-consistent — a missing label null previously derived keys the server rejected.
        XCTAssertEqual(hex(SMBCrypto.smb311SigningLabel), "534d425369676e696e674b657900")
        XCTAssertEqual(hex(SMBCrypto.smb311EncryptionLabel), "534d424332534369706865724b657900")
        XCTAssertEqual(hex(SMBCrypto.smb311DecryptionLabel), "534d425332434369706865724b657900")
        XCTAssertEqual(hex(SMBCrypto.smb311ApplicationLabel), "534d424170704b657900")
        XCTAssertEqual(
            hex(preauthHash),
            "304e5266d152ea390203ff2ebd32632669f607debb5af2f85ece3932fd6d7091" +
                "42f9e1c44900c1a8e2bf509791c11af65a77fd48f61ddf8a7000ae694ebfb7d2"
        )
        XCTAssertEqual(hex(SMBCrypto.smb311SigningKey(sessionKey: sessionKey, preauthIntegrityHash: preauthHash)), "715673a12970311509579f717524e5d3")
        XCTAssertEqual(hex(SMBCrypto.smb311EncryptionKey(sessionKey: sessionKey, preauthIntegrityHash: preauthHash)), "5dd0bf079b35fa86f2a6dc924d9b3b36")
        XCTAssertEqual(hex(SMBCrypto.smb311DecryptionKey(sessionKey: sessionKey, preauthIntegrityHash: preauthHash)), "76e3458ed426672f6d93d64ba32d15f1")
        XCTAssertEqual(hex(SMBCrypto.smb311ApplicationKey(sessionKey: sessionKey, preauthIntegrityHash: preauthHash)), "9606b4561edc89a465a1d0d4093710b8")
        // AES-256 ciphers (issue 117): L=256 is part of the KDF input, so the 32-byte key is not the
        // 16-byte key extended. Expected values: Python hmac/hashlib SP800-108 counter mode, which also
        // reproduces the two 16-byte values above.
        XCTAssertEqual(
            hex(SMBCrypto.smb311EncryptionKey(sessionKey: sessionKey, preauthIntegrityHash: preauthHash, length: 32)),
            "5a89d870a17e05f9e8ce8f0bdfc40f97d0f6d4f42f6edc1821fe823032c89cd8"
        )
        XCTAssertEqual(
            hex(SMBCrypto.smb311DecryptionKey(sessionKey: sessionKey, preauthIntegrityHash: preauthHash, length: 32)),
            "1d73550af2fa427d2375e8bff20bbe4e843464964c77f40dd67f8768f9b1e459"
        )
    }

    private func referenceAESCMAC(key: [UInt8], message: [UInt8]) throws -> [UInt8] {
        func doubled(_ input: [UInt8]) -> [UInt8] {
            var output = [UInt8](repeating: 0, count: 16)
            var carry: UInt8 = 0
            for index in stride(from: 15, through: 0, by: -1) {
                output[index] = (input[index] << 1) | carry
                carry = input[index] & 0x80 == 0 ? 0 : 1
            }
            if carry != 0 { output[15] ^= 0x87 }
            return output
        }

        let expandedKey = try AESBlockCipher.expandedKey(key)
        let l = try AESBlockCipher.encryptBlock(expandedKey: expandedKey, block: [UInt8](repeating: 0, count: 16))
        let k1 = doubled(l)
        let k2 = doubled(k1)
        let blockCount = max(1, (message.count + 15) / 16)
        let complete = !message.isEmpty && message.count % 16 == 0
        var last = [UInt8](repeating: 0, count: 16)
        let lastStart = (blockCount - 1) * 16
        if complete {
            last = Array(message[lastStart..<(lastStart + 16)])
            for index in 0..<16 { last[index] ^= k1[index] }
        } else {
            if lastStart < message.count {
                for index in lastStart..<message.count { last[index - lastStart] = message[index] }
            }
            last[message.count - lastStart] = 0x80
            for index in 0..<16 { last[index] ^= k2[index] }
        }
        var chaining = [UInt8](repeating: 0, count: 16)
        for blockIndex in 0..<max(0, blockCount - 1) {
            var block = Array(message[(blockIndex * 16)..<(blockIndex * 16 + 16)])
            for index in 0..<16 { block[index] ^= chaining[index] }
            chaining = try AESBlockCipher.encryptBlock(expandedKey: expandedKey, block: block)
        }
        for index in 0..<16 { last[index] ^= chaining[index] }
        return try AESBlockCipher.encryptBlock(expandedKey: expandedKey, block: last)
    }
}
