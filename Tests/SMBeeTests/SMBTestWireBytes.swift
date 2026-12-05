import Crypto
@testable import SMBee

func readUInt16LE(_ bytes: [UInt8], at offset: Int) -> UInt16 {
    UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
}

func readUInt32LE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
    UInt32(bytes[offset])
        | (UInt32(bytes[offset + 1]) << 8)
        | (UInt32(bytes[offset + 2]) << 16)
        | (UInt32(bytes[offset + 3]) << 24)
}

func writeUInt16LE(_ value: UInt16, to bytes: inout [UInt8], at offset: Int) {
    bytes[offset] = UInt8(value & 0xff)
    bytes[offset + 1] = UInt8((value >> 8) & 0xff)
}

func writeUInt32LE(_ value: UInt32, to bytes: inout [UInt8], at offset: Int) {
    bytes[offset] = UInt8(value & 0xff)
    bytes[offset + 1] = UInt8((value >> 8) & 0xff)
    bytes[offset + 2] = UInt8((value >> 16) & 0xff)
    bytes[offset + 3] = UInt8((value >> 24) & 0xff)
}

func writeUInt64LE(_ value: UInt64, to bytes: inout [UInt8], at offset: Int) {
    writeUInt32LE(UInt32(value & 0xffff_ffff), to: &bytes, at: offset)
    writeUInt32LE(UInt32(value >> 32), to: &bytes, at: offset + 4)
}

func appendUInt16LE(_ value: UInt16, to bytes: inout [UInt8]) {
    bytes.append(UInt8(value & 0xff))
    bytes.append(UInt8(value >> 8))
}

func appendUInt32LE(_ value: UInt32, to bytes: inout [UInt8]) {
    bytes.append(UInt8(value & 0xff))
    bytes.append(UInt8((value >> 8) & 0xff))
    bytes.append(UInt8((value >> 16) & 0xff))
    bytes.append(UInt8((value >> 24) & 0xff))
}

func readSecurityBuffer(_ bytes: [UInt8], at offset: Int) -> [UInt8] {
    let length = Int(readUInt16LE(bytes, at: offset))
    let bufferOffset = Int(readUInt32LE(bytes, at: offset + 4))
    return Array(bytes[bufferOffset..<(bufferOffset + length)])
}

func readValidatedSecurityBuffer(_ bytes: [UInt8], at offset: Int) throws -> [UInt8] {
    guard offset >= 0, offset <= bytes.count - 8 else {
        throw SMBCodecError.truncated
    }
    let length = Int(readUInt16LE(bytes, at: offset))
    let bufferOffset = Int(readUInt32LE(bytes, at: offset + 4))
    guard bufferOffset >= 0, bufferOffset <= bytes.count, length <= bytes.count - bufferOffset else {
        throw SMBCodecError.truncated
    }
    return readSecurityBuffer(bytes, at: offset)
}

/// The NTLM AUTHENTICATE message a SESSION_SETUP request carries, or nil for any other request.
func testNTLMAuthenticateMessage(sessionSetupRequest packet: [UInt8]) -> [UInt8]? {
    guard packet.count >= 88 else { return nil }
    let securityOffset = Int(readUInt16LE(packet, at: 76))
    let securityLength = Int(readUInt16LE(packet, at: 78))
    guard securityOffset + securityLength <= packet.count,
          let ntlm = try? SPNEGO.unwrapNTLMToken(Array(packet[securityOffset..<(securityOffset + securityLength)])),
          ntlm.count >= 12,
          readUInt32LE(ntlm, at: 8) == 3
    else {
        return nil
    }
    return ntlm
}

/// The session key a server recovers from the client's AUTHENTICATE message, the input of every
/// SMB 3.x signing and encryption key.
func testNTLMExportedSessionKey(authenticateMessage: [UInt8], credential: SMBCredential) throws -> [UInt8] {
    let ntResponse = try readValidatedSecurityBuffer(authenticateMessage, at: 20)
    let encryptedSessionKey = try readValidatedSecurityBuffer(authenticateMessage, at: 52)
    guard ntResponse.count >= 16, encryptedSessionKey.count == 16 else {
        throw SMBCodecError.invalidValue("NTLM AUTHENTICATE request does not carry an SMB session key")
    }
    let responseKey = try NTLM.ntowfv2(credential: credential)
    let sessionBaseKey = SMBCrypto.hmacMD5(key: responseKey, message: Array(ntResponse.prefix(16)))
    return RC4.crypt(key: sessionBaseKey, message: encryptedSessionKey)
}

func testPacketSignatureInput(_ packet: [UInt8]) -> [UInt8] {
    var normalized = packet
    normalized[16] |= UInt8(SMB2Flags.signed & 0xff)
    normalized.replaceSubrange(48..<64, with: Array(repeating: 0, count: 16))
    return normalized
}

func signedTestPacket(
    _ packet: [UInt8],
    algorithm: SMBSessionSigningAlgorithm,
    key: [UInt8],
    sender: SMBSessionSigningSender
) throws -> [UInt8] {
    var signed = testPacketSignatureInput(packet)
    let signature = try SMBSessionSigning.signature(
        algorithm: algorithm,
        key: key,
        packet: signed,
        sender: sender
    )
    signed.replaceSubrange(48..<64, with: signature)
    return signed
}

func smbEncryptedRequestDecoder(
    key: [UInt8],
    algorithm: SMBSessionEncryptionAlgorithm = .aes128CCM
) -> SMBWireRequestDecoder {
    { packet in
        guard packet.starts(with: SMB3TransformHeader.protocolId) else {
            return try SMBWireRequestDescriptor(packet: packet)
        }
        return try SMBWireRequestDescriptor(packet: openTestTransform(packet, key: key, algorithm: algorithm))
    }
}

/// The peer side of an SMB3 transform, built on swift-crypto's AES-GCM and the vector-checked
/// `AESCCM` rather than on SMBSession's own transform code.
func openTestTransform(_ packet: [UInt8], key: [UInt8], algorithm: SMBSessionEncryptionAlgorithm) throws -> [UInt8] {
    let transform = try SMB3TransformHeader.decode(packet)
    let ciphertext = Array(packet.dropFirst(SMB3TransformHeader.encodedSize))
    switch algorithm.mode {
    case .ccm:
        return try AESCCM.open(
            key: key,
            nonce: Array(transform.nonce.prefix(11)),
            ciphertext: ciphertext,
            authenticatedData: transform.authenticatedData(),
            tag: transform.signature
        )
    case .gcm:
        let box = try AES.GCM.SealedBox(
            nonce: AES.GCM.Nonce(data: transform.nonce.prefix(12)),
            ciphertext: ciphertext,
            tag: transform.signature
        )
        return Array(try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: transform.authenticatedData()))
    }
}

func sealTestTransform(
    _ plaintext: [UInt8],
    key: [UInt8],
    algorithm: SMBSessionEncryptionAlgorithm,
    nonce: [UInt8],
    sessionId: UInt64
) throws -> [UInt8] {
    var header = SMB3TransformHeader(
        signature: Array(repeating: 0, count: 16),
        nonce: nonce + Array(repeating: 0, count: 16 - nonce.count),
        originalMessageSize: UInt32(plaintext.count),
        flags: SMB3TransformHeader.encryptedFlag,
        sessionId: sessionId
    )
    let ciphertext: [UInt8]
    switch algorithm.mode {
    case .ccm:
        let sealed = try AESCCM.seal(
            key: key, nonce: nonce, plaintext: plaintext, authenticatedData: header.authenticatedData(), tagLength: 16
        )
        header.signature = sealed.tag
        ciphertext = sealed.ciphertext
    case .gcm:
        let sealed = try AES.GCM.seal(
            plaintext, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: nonce),
            authenticating: header.authenticatedData()
        )
        header.signature = Array(sealed.tag)
        ciphertext = Array(sealed.ciphertext)
    }
    return try header.encode() + ciphertext
}
