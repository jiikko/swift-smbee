/// The algorithm a session signs requests with.
public enum SMBSessionSigningAlgorithm: CaseIterable, Sendable {
    case aesCMAC
    case aesGMAC

    /// SMB2_SIGNING_CAPABILITIES identifier (MS-SMB2 §2.2.3.1.7).
    var wireValue: UInt16 {
        switch self {
        case .aesCMAC: SMBNegotiateConstants.aesCMAC
        case .aesGMAC: SMBNegotiateConstants.aesGMAC
        }
    }
}

/// The cipher a session encrypts requests with.
public enum SMBSessionEncryptionAlgorithm: CaseIterable, Sendable {
    case aes128CCM
    case aes128GCM
    case aes256CCM
    case aes256GCM

    enum Mode {
        case ccm
        case gcm
    }

    init?(wireValue: UInt16) {
        guard let algorithm = Self.allCases.first(where: { $0.wireValue == wireValue }) else { return nil }
        self = algorithm
    }

    /// SMB2_ENCRYPTION_CAPABILITIES identifier (MS-SMB2 §2.2.3.1.2).
    var wireValue: UInt16 {
        switch self {
        case .aes128CCM: SMBNegotiateConstants.aes128CCM
        case .aes128GCM: SMBNegotiateConstants.aes128GCM
        case .aes256CCM: SMBNegotiateConstants.aes256CCM
        case .aes256GCM: SMBNegotiateConstants.aes256GCM
        }
    }

    var mode: Mode {
        switch self {
        case .aes128CCM, .aes256CCM: .ccm
        case .aes128GCM, .aes256GCM: .gcm
        }
    }

    /// Encryption/decryption key size in bytes; also the KDF output length, so 'L' is 128 or 256
    /// as MS-SMB2 §3.1.4.2 requires for the cipher.
    var keyLength: Int {
        switch self {
        case .aes128CCM, .aes128GCM: 16
        case .aes256CCM, .aes256GCM: 32
        }
    }

    /// SMB2 TRANSFORM_HEADER nonce bytes actually used (MS-SMB2 §2.2.41): 11 for CCM, 12 for GCM.
    var nonceLength: Int {
        switch mode {
        case .ccm: 11
        case .gcm: 12
        }
    }

    var logLabel: String {
        switch self {
        case .aes128CCM: "ccm"
        case .aes128GCM: "gcm"
        case .aes256CCM: "ccm256"
        case .aes256GCM: "gcm256"
        }
    }
}

enum SMBSessionSigning {
    /// Signs a packet whose SMB2 signature field (bytes 48..<64) is already zeroed.
    /// Outbound packets are normalized before this call, so avoiding a second full
    /// packet copy keeps signing on the hot path focused on the CMAC/GMAC operation.
    static func signatureForNormalizedPacket(
        algorithm: SMBSessionSigningAlgorithm,
        key: [UInt8],
        packet: [UInt8],
        sender: SMBSessionSigningSender
    ) throws -> [UInt8] {
        switch algorithm {
        case .aesCMAC:
            return try AESCMAC.authenticationCode(key: key, message: packet)
        case .aesGMAC:
            let header = try SMB2Header.decode(packet)
            return try SMBCrypto.aesGMAC(
                key: key,
                nonce: gmacNonce(messageId: header.messageId, command: header.command, sender: sender),
                authenticatedData: packet
            )
        }
    }

    static func signature(
        algorithm: SMBSessionSigningAlgorithm,
        key: [UInt8],
        packet: [UInt8],
        sender: SMBSessionSigningSender
    ) throws -> [UInt8] {
        var normalized = packet
        normalized.replaceSubrange(48..<64, with: Array(repeating: 0, count: 16))
        return try signatureForNormalizedPacket(
            algorithm: algorithm, key: key, packet: normalized, sender: sender
        )
    }

    static func gmacNonce(messageId: UInt64, command: UInt16, sender: SMBSessionSigningSender) -> [UInt8] {
        // MS-SMB2 3.1.4.1: RFC4543 nonce = MessageId(8 LE) + sender/CANCEL flags(4 LE).
        var writer = SMBByteWriter()
        writer.writeUInt64LE(messageId)
        var flags: UInt32 = sender == .server ? 0x0000_0001 : 0
        if command == SMB2Commands.cancel {
            flags |= 0x0000_0002
        }
        writer.writeUInt32LE(flags)
        return writer.bytes
    }
}

enum SMBSessionSigningSender {
    case client
    case server
}

/// The signing and encryption state of one SMBSession (issue 121). SMBSession mutates it in place
/// through its stored property; copying it out and writing it back would let two requests take the
/// same transform nonce.
struct SMBSessionSecurityContext {
    var signingKey: [UInt8]?
#if canImport(CryptoExtras) && !canImport(CommonCrypto)
    var signingCMACContext: AESCMAC.Context?
#endif
    var signingRequired = false
    var signingAlgorithm: SMBSessionSigningAlgorithm = .aesCMAC
    var encryptionKey: [UInt8]?
    var decryptionKey: [UInt8]?
    var encryptionAlgorithm: SMBSessionEncryptionAlgorithm = .aes128CCM
    var transformNonceCounter: UInt64 = 0
}
