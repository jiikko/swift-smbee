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

    var logLabel: String {
        switch self {
        case .aesCMAC: "cmac"
        case .aesGMAC: "gmac"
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
    /// Signs a packet whose SMB2 signature field is already zeroed.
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
        normalized.replaceSubrange(
            SMB2Header.FieldOffset.signature..<SMB2Header.encodedSize, with: Array(repeating: 0, count: 16)
        )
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

enum SMBVerifiedResponseProtection: Equatable {
    case unprotected
    case signature
    case authenticatedEncryption
}

/// The signing and encryption state of one SMBSession (issue 121). SMBSession mutates it in place
/// through its stored property; copying it out and writing it back would let two requests take the
/// same transform nonce. For the same reason, if it becomes a class or an actor, `seal` must read and advance the
/// nonce with no `await` between them.
struct SMBSessionSecurityContext {
    private var signingKey: [UInt8]?
    // This `#if` and the two around `prepareSigningContext` / the CMAC sign path could live in `AESCMAC.swift` as "this backend
    // has no fast CMAC context". Left until the signing key, algorithm or CMAC context storage changes for another reason:
    // it is the signing hot path, so moving it needs the Performance gate and smoke (issue 147). Folding the key, algorithm
    // and context into one enum is not planned before a third signing algorithm.
#if canImport(CryptoExtras) && !canImport(CommonCrypto)
    private var signingCMACContext: AESCMAC.Context?
    /// Without the context `sign` returns the same signature but expands the key for every packet.
    var hasPreparedSigningContextForTesting: Bool { signingCMACContext != nil }
#else
    /// There is no context to prepare here.
    var hasPreparedSigningContextForTesting: Bool { true }
#endif
    var signingRequired = false
    var signingAlgorithm: SMBSessionSigningAlgorithm = .aesCMAC
    private var encryptionKey: [UInt8]?
    private var decryptionKey: [UInt8]?
    var encryptionAlgorithm: SMBSessionEncryptionAlgorithm = .aes128CCM
    private var transformNonceCounter: UInt64 = 0

    init() {}

    /// SMBSession.init keeps going without the CMAC context when it cannot be built (signing then
    /// goes through SMBSessionSigning); `connect` fails instead, through `prepareSigningContext()`.
    init(signingKey: [UInt8]?, signingAlgorithm: SMBSessionSigningAlgorithm, signingRequired: Bool) {
        self.signingKey = signingKey
        self.signingAlgorithm = signingAlgorithm
        self.signingRequired = signingRequired
        // Dropped on purpose (see above): `connect` reports the same failure. Only tests pass a key here
        // (the keyed `SMBSession` init); when that init next changes, leave the context to the caller or give the keyed init
        // a `ForTesting` name (issue 195).
        // swiftlint:disable:next unused_try_optional
        try? prepareSigningContext()
    }

    var hasSigningKey: Bool { signingKey != nil }
    var hasEncryptionKey: Bool { encryptionKey != nil }

    /// The policy for a request that has no policy of its own: a sealed request needs a sealed
    /// response, and a signed request a signed one even when the server did not declare
    /// SIGNING_REQUIRED (issue 165).
    var responseProtectionPolicy: SMBResponseProtectionPolicy {
        if hasEncryptionKey { return .encryptedRequest }
        return hasSigningKey ? .signatureOrAEADRequired : .sessionDefault
    }

    /// Does not rebuild the CMAC context; call `prepareSigningContext()` once the key is final.
    mutating func setSigningKeyForTesting(_ key: [UInt8]) {
        signingKey = key
    }

    mutating func prepareSigningContext() throws {
#if canImport(CryptoExtras) && !canImport(CommonCrypto)
        if let signingKey {
            signingCMACContext = try AESCMAC.Context(key: signingKey)
        }
#endif
    }

    mutating func setEncryptionKeysForTesting(encryption: [UInt8]?, decryption: [UInt8]?) {
        encryptionKey = encryption
        decryptionKey = decryption
    }

    /// Derives the signing key, and the encryption keys when the server supports encryption, from an
    /// authenticated SESSION_SETUP. Call after the NEGOTIATE has set `encryptionAlgorithm`; like
    /// `setSigningKeyForTesting`, it leaves the CMAC context to `prepareSigningContext()`.
    mutating func installSessionKeys(
        dialect: UInt16,
        sessionKey: [UInt8],
        preauthMessages: [[UInt8]],
        serverSupportsEncryption: Bool
    ) {
        if dialect == SMBNegotiateConstants.dialect311 {
            let preauthHash = SMBCrypto.smb311PreauthIntegrityHash(preauthMessages)
            signingKey = SMBCrypto.smb311SigningKey(sessionKey: sessionKey, preauthIntegrityHash: preauthHash)
            // `SMB311CryptoNegotiation.resolve` already rejected ciphers we did not offer and set
            // encryptionAlgorithm, so serverSupportsEncryption means one of the offered ciphers here.
            // MS-SMB2 §3.2.5.3.1 derives AES-256 keys from Session.FullSessionKey; NTLM's exported session
            // key is always 16 bytes, so it is both the SessionKey and the FullSessionKey. The signing key
            // keeps L=128 for every cipher. Unverified against Windows: Linux cifs (generate_key) uses L=256 under
            // an AES-256 cipher. With a cipher every post-auth request is sealed, and under an AES-256 cipher the
            // final SESSION_SETUP response's MAC is not verified (`verifyFinalSessionSetupResponse`), so this key never
            // reaches the wire. Confirm against Windows
            // Server 2022+ before adding a path that signs under an AES-256 cipher (issue 117).
            if serverSupportsEncryption {
                let keyLength = encryptionAlgorithm.keyLength
                encryptionKey = SMBCrypto.smb311EncryptionKey(
                    sessionKey: sessionKey, preauthIntegrityHash: preauthHash, length: keyLength
                )
                decryptionKey = SMBCrypto.smb311DecryptionKey(
                    sessionKey: sessionKey, preauthIntegrityHash: preauthHash, length: keyLength
                )
            }
        } else {
            signingKey = SMBCrypto.smb3SigningKey(sessionKey: sessionKey)
            // MS-SMB2 §3.2.5.3.1 derives 3.0.x encryption keys only when the server supports encryption
            // (`SMB2_GLOBAL_CAP_ENCRYPTION`). sendSigned encrypts whenever the session has an encryption key, so deriving it
            // for a non-encrypting server sends TRANSFORM frames it rejects (Samba: INVALID_PARAMETER disconnect).
            if serverSupportsEncryption {
                encryptionKey = SMBCrypto.smb302EncryptionKey(sessionKey: sessionKey)
                decryptionKey = SMBCrypto.smb302DecryptionKey(sessionKey: sessionKey)
            }
        }
    }

    func sign(_ packet: [UInt8]) throws -> [UInt8] {
        guard let signingKey else {
            throw SMBCodecError.invalidValue("SMB packet signing requires a signing key")
        }
        var packet = packet
        packet[SMB2Header.FieldOffset.flags] |= UInt8(SMB2Flags.signed & 0xff)
        for index in SMB2Header.FieldOffset.signature..<SMB2Header.encodedSize { packet[index] = 0 }
        let signature: [UInt8]
#if canImport(CryptoExtras) && !canImport(CommonCrypto)
        if signingAlgorithm == .aesCMAC, let signingCMACContext {
            signature = signingCMACContext.authenticationCode(message: packet)
        } else {
            signature = try SMBSessionSigning.signatureForNormalizedPacket(
                algorithm: signingAlgorithm, key: signingKey, packet: packet, sender: .client
            )
        }
#else
        signature = try SMBSessionSigning.signatureForNormalizedPacket(
            algorithm: signingAlgorithm, key: signingKey, packet: packet, sender: .client
        )
#endif
        for index in 0..<16 { packet[SMB2Header.FieldOffset.signature + index] = signature[index] }
        return packet
    }

    /// Takes the next transform nonce even when sealing then fails, so a nonce is never sent twice.
    mutating func seal(
        _ packet: [UInt8],
        sessionId: UInt64
    ) throws -> (header: SMB3TransformHeader, ciphertext: [UInt8]) {
        guard let encryptionKey else { throw SMBCodecError.invalidValue("missing SMB encryption key") }
        let nonceLength = encryptionAlgorithm.nonceLength
        let nonce = Self.transformNonce(counter: transformNonceCounter, length: nonceLength)
        transformNonceCounter += 1
        var header = SMB3TransformHeader(
            signature: Array(repeating: 0, count: 16),
            nonce: nonce + Array(repeating: UInt8(0), count: 16 - nonceLength),
            originalMessageSize: UInt32(packet.count),
            flags: SMB3TransformHeader.encryptedFlag,
            sessionId: sessionId
        )
        let sealed: (ciphertext: [UInt8], tag: [UInt8])
        switch encryptionAlgorithm.mode {
        case .ccm:
            sealed = try AESCCM.seal(
                key: encryptionKey,
                nonce: nonce,
                plaintext: packet,
                authenticatedData: header.authenticatedData(),
                tagLength: 16
            )
        case .gcm:
            sealed = try SMBCrypto.aesGCMSeal(
                key: encryptionKey,
                nonce: nonce,
                plaintext: packet,
                authenticatedData: header.authenticatedData()
            )
        }
        header.signature = sealed.tag
        return (header, sealed.ciphertext)
    }

    func open(_ packet: [UInt8], sessionId: UInt64) throws -> (plaintext: [UInt8], sessionId: UInt64) {
        guard let decryptionKey else { throw SMBCodecError.invalidValue("missing SMB decryption key") }
        let header = try SMB3TransformHeader.decode(packet)
        guard header.flags == SMB3TransformHeader.encryptedFlag else {
            throw SMBCodecError.invalidValue("unsupported SMB3 transform flags")
        }
        guard header.sessionId != 0, header.sessionId == sessionId else {
            throw SMBCodecError.invalidValue("SMB3 transform session id mismatch")
        }
        let ciphertext = Array(packet.dropFirst(SMB3TransformHeader.encodedSize))
        guard UInt64(ciphertext.count) == UInt64(header.originalMessageSize) else {
            throw SMBCodecError.invalidValue("SMB3 transform original message size mismatch")
        }
        let plaintext: [UInt8]
        let nonce = Array(header.nonce.prefix(encryptionAlgorithm.nonceLength))
        switch encryptionAlgorithm.mode {
        case .ccm:
            plaintext = try AESCCM.open(
                key: decryptionKey,
                nonce: nonce,
                ciphertext: ciphertext,
                authenticatedData: header.authenticatedData(),
                tag: header.signature
            )
        case .gcm:
            plaintext = try SMBCrypto.aesGCMOpen(
                key: decryptionKey,
                nonce: nonce,
                ciphertext: ciphertext,
                authenticatedData: header.authenticatedData(),
                tag: header.signature
            )
        }
        return (plaintext, header.sessionId)
    }

    func verify(
        _ packet: [UInt8],
        header: SMB2Header,
        decryptedFromTransform: Bool
    ) throws -> SMBVerifiedResponseProtection {
        if decryptedFromTransform {
            return .authenticatedEncryption
        }
        guard (header.flags & SMB2Flags.signed) != 0,
              let signingKey else {
            // Anonymous sessions have no signing key; preserve the existing session-wide
            // exception. STATUS_PENDING may be unsigned; request-specific policies can still
            // require authenticated protection for their final response.
            return .unprotected
        }
        let expected = try SMBSessionSigning.signature(
            algorithm: signingAlgorithm,
            key: signingKey,
            packet: packet,
            sender: .server
        )
        guard AESCCM.constantTimeEqual(expected, header.signature) else {
            throw SMBCodecError.invalidValue("SMB signature verification failed")
        }
        return .signature
    }

    static func transformNonce(counter value: UInt64, length: Int) -> [UInt8] {
        precondition(length >= 8 && length <= 16)
        let bytes = [
            UInt8((value >> 56) & 0xff),
            UInt8((value >> 48) & 0xff),
            UInt8((value >> 40) & 0xff),
            UInt8((value >> 32) & 0xff),
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff)
        ]
        return bytes + Array(repeating: 0, count: length - bytes.count)
    }

    var signingKeyForTesting: [UInt8]? { signingKey }

    var encryptionKeyLengthForTesting: Int? {
        encryptionKey?.count == decryptionKey?.count ? encryptionKey?.count : nil
    }
}
