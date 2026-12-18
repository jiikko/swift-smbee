import Foundation

public struct SMBProbeResult: Equatable, Sendable {
    public var dialect: UInt16
    public var signingRequired: Bool
    var rawSecurityMode: UInt16 = 0
    public var signingAlgorithm: UInt16?
    public var cipher: UInt16?
    public var preauthHashAlgorithm: UInt16?
    public var serverGuid: UUID
    public var maxTransactSize: UInt32
    public var maxReadSize: UInt32
    public var maxWriteSize: UInt32
    /// Server `Capabilities` from the NEGOTIATE response (MS-SMB2 §2.2.4). For SMB 3.0.x this is the
    /// only signal that the server supports encryption (`SMB2_GLOBAL_CAP_ENCRYPTION`).
    public var capabilities: UInt32 = 0

    /// Whether the server can decrypt SMB2 TRANSFORM messages on this connection.
    /// 3.1.1 negotiates a cipher context; 3.0.x advertises `SMB2_GLOBAL_CAP_ENCRYPTION`; 2.x has no encryption.
    public var supportsEncryption: Bool {
        switch dialect {
        case SMBNegotiateConstants.dialect311:
            guard let cipher else { return false }
            return cipher != SMBNegotiateConstants.noCommonCipher
        case SMBNegotiateConstants.dialect300, SMBNegotiateConstants.dialect302:
            return (capabilities & SMBNegotiateConstants.globalCapEncryption) != 0
        default:
            return false
        }
    }

    public static func == (lhs: SMBProbeResult, rhs: SMBProbeResult) -> Bool {
        lhs.dialect == rhs.dialect &&
            lhs.signingRequired == rhs.signingRequired &&
            lhs.signingAlgorithm == rhs.signingAlgorithm &&
            lhs.cipher == rhs.cipher &&
            lhs.preauthHashAlgorithm == rhs.preauthHashAlgorithm &&
            lhs.serverGuid == rhs.serverGuid &&
            lhs.maxTransactSize == rhs.maxTransactSize &&
            lhs.maxReadSize == rhs.maxReadSize &&
            lhs.maxWriteSize == rhs.maxWriteSize &&
            lhs.capabilities == rhs.capabilities
    }
}

struct SMBNegotiateRequestSnapshot: Equatable, Sendable {
    let clientGuid: [UInt8]
    let capabilities: UInt32
    let securityMode: UInt16
    let dialects: [UInt16]

    init(clientGuid: [UInt8], capabilities: UInt32, securityMode: UInt16, dialects: [UInt16]) throws {
        guard clientGuid.count == 16 else {
            throw SMBCodecError.invalidValue("NEGOTIATE ClientGuid must be 16 bytes")
        }
        guard !dialects.isEmpty else {
            throw SMBCodecError.invalidValue("NEGOTIATE requires at least one dialect")
        }
        self.clientGuid = clientGuid
        self.capabilities = capabilities
        self.securityMode = securityMode
        self.dialects = dialects
    }

    /// What this client offers. Both the connect and `smbcli probe` send it, so a probe reports what a connect would get.
    static func clientOffer(clientGuid: UUID, dialects: [UInt16]) throws -> SMBNegotiateRequestSnapshot {
        try SMBNegotiateRequestSnapshot(
            clientGuid: clientGuid.smbWireBytes,
            capabilities: SMBNegotiateConstants.globalCapEncryption,
            securityMode: SMBNegotiateConstants.signingEnabled,
            dialects: dialects
        )
    }
}

public enum SMBNegotiateConstants {
    public static let commandNegotiate: UInt16 = 0
    public static let dialect202: UInt16 = 0x0202
    public static let dialect210: UInt16 = 0x0210
    public static let dialect300: UInt16 = 0x0300
    public static let dialect302: UInt16 = 0x0302
    public static let dialect311: UInt16 = 0x0311
    public static let signingEnabled: UInt16 = 0x0001
    public static let signingRequired: UInt16 = 0x0002
    public static let globalCapEncryption: UInt32 = 0x0000_0040
    public static let preauthContext: UInt16 = 0x0001
    public static let encryptionContext: UInt16 = 0x0002
    public static let signingContext: UInt16 = 0x0008
    public static let sha512: UInt16 = 0x0001
    public static let aes128GCM: UInt16 = 0x0002
    public static let aes128CCM: UInt16 = 0x0001
    public static let aes256CCM: UInt16 = 0x0003
    public static let aes256GCM: UInt16 = 0x0004
    /// SMB2_ENCRYPTION_CAPABILITIES `Ciphers[0] == 0`: the server shares no cipher with the client and
    /// the connection does not support encryption (MS-SMB2 §3.2.5.2, §3.3.5.4).
    public static let noCommonCipher: UInt16 = 0x0000
    public static let aesCMAC: UInt16 = 0x0001
    public static let aesGMAC: UInt16 = 0x0002
}

/// What an authenticated SMB 3.1.1 connection offers in its NEGOTIATE contexts, and how the server's
/// selection in the response is turned into the session's algorithms. The request encoder and
/// `resolve(_:)` read the same offered lists, so accepting a value we never offered (or rejecting one
/// we did) cannot drift apart.
enum SMB311CryptoNegotiation {
    /// CMAC only (issue 311). AES-128-GMAC derives its nonce from the MessageId, and CVE-2026-126983 showed
    /// servers that sign with a nonce an attacker chooses (Samba 4.15+ before 4.23.14 / 4.24.10 / 4.25.3 signs
    /// SESSION_SETUP errors with the key of the session the request names), which leaks the GHASH key and lets a
    /// man-in-the-middle forge any signed message of that session. The client cannot prevent that, only avoid
    /// GMAC; Samba removed GMAC from both its client and server for the same reason. Every SMB 3.x server
    /// supports CMAC, so no server is lost; the cost is signing speed (GMAC is 7-9x faster on 1 MiB packets).
    /// Offering GMAC again needs a reason that outweighs that, e.g. Microsoft changing the nonce construction.
    static let offeredSigningAlgorithms: [SMBSessionSigningAlgorithm] = [.aesCMAC]
    /// Same order as the Windows client (AES-128 first): a server that also accepts AES-128 is not
    /// pushed to the larger key, and one that allows only AES-256 still finds a common cipher (issue 117).
    static let offeredCiphers: [SMBSessionEncryptionAlgorithm] = [.aes128GCM, .aes128CCM, .aes256GCM, .aes256CCM]

    struct Selection: Equatable {
        var signing: SMBSessionSigningAlgorithm
        /// nil when the server shares no cipher (`Ciphers[0] == 0`) or sent no ENCRYPTION context.
        var encryption: SMBSessionEncryptionAlgorithm?
    }

    static func resolve(_ result: SMBProbeResult) throws -> Selection {
        guard result.preauthHashAlgorithm == SMBNegotiateConstants.sha512 else {
            throw SMBCodecError.invalidValue(
                "unsupported SMB 3.1.1 preauth integrity hash \(hex(result.preauthHashAlgorithm))"
            )
        }
        // MS-SMB2 §3.1.4.1: without a negotiated SigningAlgorithmId, 3.1.1 signs with AES-128-CMAC
        // (servers that predate SMB2_SIGNING_CAPABILITIES omit the context).
        let signing: SMBSessionSigningAlgorithm
        if let value = result.signingAlgorithm {
            guard let offered = offeredSigningAlgorithms.first(where: { $0.wireValue == value }) else {
                throw SMBCodecError.invalidValue("SMB 3.1.1 server selected a signing algorithm we did not offer: \(hex(value))")
            }
            signing = offered
        } else {
            signing = .aesCMAC
        }
        let encryption: SMBSessionEncryptionAlgorithm?
        switch result.cipher {
        case nil, SMBNegotiateConstants.noCommonCipher?:
            encryption = nil
        case let value?:
            guard let offered = SMBSessionEncryptionAlgorithm(wireValue: value), offeredCiphers.contains(offered) else {
                throw SMBCodecError.invalidValue("SMB 3.1.1 server selected a cipher we did not offer: \(hex(value))")
            }
            encryption = offered
        }
        return Selection(signing: signing, encryption: encryption)
    }

    private static func hex(_ value: UInt16?) -> String {
        value.map { "0x" + String($0, radix: 16) } ?? "none"
    }
}

public enum SMBNegotiateCodec {
    private static let negotiateContextCount: UInt16 = 3
    public static let probeDialects: [UInt16] = [
        SMBNegotiateConstants.dialect202,
        SMBNegotiateConstants.dialect210,
        SMBNegotiateConstants.dialect300,
        SMBNegotiateConstants.dialect302,
        SMBNegotiateConstants.dialect311
    ]
    public static let authenticatedDialects: [UInt16] = [
        SMBNegotiateConstants.dialect300,
        SMBNegotiateConstants.dialect302,
        SMBNegotiateConstants.dialect311
    ]
    public static let authenticatedUnsupportedMessage =
        "Authenticated SMB connections require SMB 3.x (3.0, 3.0.2, or 3.1.1). SMB 2.0.2/2.1 are probe-only and not supported for authenticated operations."

    public static func supportsAuthenticatedConnection(dialect: UInt16) -> Bool {
        authenticatedDialects.contains(dialect)
    }

    /// MS-SMB2 3.2.4.2.2.2: the salt SHOULD be generated "for this request" by a CSPRNG, so draw a new one
    /// for every NEGOTIATE, reconnects included. 32 bytes matches Windows (footnote <134>).
    static func makePreauthSalt() -> [UInt8] {
        SMBRandom.bytes(count: 32)
    }

    public static func encodeRequest(
        clientGuid: UUID,
        messageId: UInt64 = 0,
        salt: [UInt8],
        offeredDialects: [UInt16] = probeDialects
    ) throws -> [UInt8] {
        let snapshot = try SMBNegotiateRequestSnapshot.clientOffer(clientGuid: clientGuid, dialects: offeredDialects)
        return try encodeRequest(snapshot: snapshot, messageId: messageId, salt: salt)
    }

    static func encodeRequest(
        snapshot: SMBNegotiateRequestSnapshot,
        messageId: UInt64 = 0,
        salt: [UInt8]
    ) throws -> [UInt8] {
        // MS-SMB2 2.2.3: without 0x0311 in Dialects, these 8 bytes are ClientStartTime, which the client MUST set to 0,
        // and no negotiate context follows.
        let offers311 = snapshot.dialects.contains(SMBNegotiateConstants.dialect311)
        let contexts = offers311 ? try encodeNegotiateContexts(salt: salt) : []
        let header = try SMB2Header(command: SMBNegotiateConstants.commandNegotiate, messageId: messageId).encode()
        let dialectBytes = MemoryLayout<UInt16>.size * snapshot.dialects.count
        let fixedBodySize = 36
        let dialectsEnd = header.count + fixedBodySize + dialectBytes
        let contextOffset = offers311 ? alignedTo8(dialectsEnd) : 0
        let paddingLength = offers311 ? contextOffset - dialectsEnd : 0

        var writer = SMBByteWriter()
        writer.writeBytes(header)
        writer.writeUInt16LE(36)
        try writer.writeUInt16LE(count: snapshot.dialects.count, of: "NEGOTIATE dialect list")
        writer.writeUInt16LE(snapshot.securityMode)
        writer.writeUInt16LE(0)
        writer.writeUInt32LE(snapshot.capabilities)
        writer.writeBytes(snapshot.clientGuid)
        // MS-SMB2 2.2.3 requires NegotiateContextOffset to be relative to the
        // SMB2 header start and 8-byte aligned when dialect 0x0311 is offered.
        writer.writeUInt32LE(UInt32(contextOffset))
        writer.writeUInt16LE(offers311 ? negotiateContextCount : 0)
        writer.writeUInt16LE(0)
        for dialect in snapshot.dialects {
            writer.writeUInt16LE(dialect)
        }
        writer.writeBytes(Array(repeating: 0, count: paddingLength))
        writer.writeBytes(contexts)
        return writer.bytes
    }

    public static func decodeResponse(_ bytes: [UInt8]) throws -> SMBProbeResult {
        let header = try SMB2Header.decode(bytes)
        guard header.command == SMBNegotiateConstants.commandNegotiate else {
            throw SMBCodecError.invalidValue("not an SMB2 NEGOTIATE response")
        }
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "NEGOTIATE")
        var reader = SMBByteReader(bytes: Array(bytes.dropFirst(SMB2Header.encodedSize)))
        guard try reader.readUInt16LE() == 65 else {
            throw SMBCodecError.invalidValue("invalid NEGOTIATE response structure size")
        }
        let securityMode = try reader.readUInt16LE()
        let dialect = try reader.readUInt16LE()
        let contextCount = try reader.readUInt16LE()
        let serverGuid = try UUID(smbWireBytes: reader.readBytes(count: 16))
        let capabilities = try reader.readUInt32LE()
        let maxTransactSize = try reader.readUInt32LE()
        let maxReadSize = try reader.readUInt32LE()
        let maxWriteSize = try reader.readUInt32LE()
        try reader.skip(count: 8 + 8)
        let securityBufferOffset = try reader.readUInt16LE()
        let securityBufferLength = try reader.readUInt16LE()
        let contextOffset = try reader.readUInt32LE()
        _ = securityBufferOffset
        _ = securityBufferLength

        var signingAlgorithm: UInt16?
        var cipher: UInt16?
        var preauthHashAlgorithm: UInt16?
        if dialect == SMBNegotiateConstants.dialect311, contextCount > 0 {
            guard contextOffset >= SMB2Header.encodedSize + 65,
                  contextOffset % 8 == 0,
                  contextOffset < bytes.count
            else {
                throw SMBCodecError.invalidValue("invalid NEGOTIATE context offset")
            }
            var offset = Int(contextOffset)
            var seenContextTypes = Set<UInt16>()
            for index in 0..<contextCount {
                guard offset + 8 <= bytes.count else { throw SMBCodecError.truncated }
                var contextReader = SMBByteReader(bytes: Array(bytes[offset..<bytes.count]))
                let type = try contextReader.readUInt16LE()
                let length = Int(try contextReader.readUInt16LE())
                try contextReader.skip(count: 4)
                guard offset + 8 + length <= bytes.count else { throw SMBCodecError.truncated }
                let data = try contextReader.readBytes(count: length)
                // MS-SMB2 §3.2.5.2: more than one PREAUTH, ENCRYPTION or SIGNING context is an error;
                // reading the last one would silently replace the selection.
                if [SMBNegotiateConstants.preauthContext, SMBNegotiateConstants.encryptionContext,
                    SMBNegotiateConstants.signingContext].contains(type) {
                    guard seenContextTypes.insert(type).inserted else {
                        throw SMBCodecError.invalidValue("duplicate NEGOTIATE context 0x\(String(type, radix: 16))")
                    }
                }
                switch type {
                case SMBNegotiateConstants.preauthContext:
                    var dataReader = SMBByteReader(bytes: data)
                    let algorithmCount = try dataReader.readUInt16LE()
                    let saltLength = try dataReader.readUInt16LE()
                    guard length >= 4 + Int(algorithmCount) * 2 + Int(saltLength) else {
                        throw SMBCodecError.invalidValue("invalid PREAUTH context length")
                    }
                    if algorithmCount > 0 {
                        preauthHashAlgorithm = try dataReader.readUInt16LE()
                    }
                    _ = saltLength
                case SMBNegotiateConstants.encryptionContext:
                    var dataReader = SMBByteReader(bytes: data)
                    let count = try dataReader.readUInt16LE()
                    guard length == 2 + Int(count) * 2 else {
                        throw SMBCodecError.invalidValue("invalid ENCRYPTION context length")
                    }
                    // MS-SMB2 §3.2.5.2: a response carries exactly one selected cipher (0 = none in common).
                    guard count == 1 else {
                        throw SMBCodecError.invalidValue("ENCRYPTION context must select exactly one cipher, got \(count)")
                    }
                    cipher = try dataReader.readUInt16LE()
                case SMBNegotiateConstants.signingContext:
                    var dataReader = SMBByteReader(bytes: data)
                    let count = try dataReader.readUInt16LE()
                    guard length == 2 + Int(count) * 2 else {
                        throw SMBCodecError.invalidValue("invalid SIGNING context length")
                    }
                    // MS-SMB2 §3.2.5.2: SigningAlgorithmCount other than 1 is an error.
                    guard count == 1 else {
                        throw SMBCodecError.invalidValue("SIGNING context must select exactly one algorithm, got \(count)")
                    }
                    signingAlgorithm = try dataReader.readUInt16LE()
                default:
                    break
                }
                let isLastContext = index == contextCount - 1
                let nextOffset = offset + 8 + (isLastContext ? length : paddedLength(length))
                guard nextOffset <= bytes.count else { throw SMBCodecError.truncated }
                offset = nextOffset
            }
        }

        return SMBProbeResult(
            dialect: dialect,
            signingRequired: (securityMode & SMBNegotiateConstants.signingRequired) != 0,
            rawSecurityMode: securityMode,
            signingAlgorithm: signingAlgorithm,
            cipher: cipher,
            preauthHashAlgorithm: preauthHashAlgorithm,
            serverGuid: serverGuid,
            maxTransactSize: maxTransactSize,
            maxReadSize: maxReadSize,
            maxWriteSize: maxWriteSize,
            capabilities: capabilities
        )
    }

    private static func encodeNegotiateContexts(salt: [UInt8]) throws -> [UInt8] {
        var bytes: [UInt8] = []
        try appendContext(type: SMBNegotiateConstants.preauthContext, data: encodePreauthData(salt: salt), padTo8: true, to: &bytes)
        try appendContext(type: SMBNegotiateConstants.encryptionContext, data: encodeEncryptionData(), padTo8: true, to: &bytes)
        try appendContext(type: SMBNegotiateConstants.signingContext, data: encodeSigningData(), padTo8: false, to: &bytes)
        return bytes
    }

    private static func encodePreauthData(salt: [UInt8]) throws -> [UInt8] {
        var writer = SMBByteWriter()
        writer.writeUInt16LE(1)
        try writer.writeUInt16LE(count: salt.count, of: "NEGOTIATE preauth salt")
        writer.writeUInt16LE(SMBNegotiateConstants.sha512)
        writer.writeBytes(salt)
        return writer.bytes
    }

    private static func encodeSigningData() throws -> [UInt8] {
        try encodeAlgorithmList(SMB311CryptoNegotiation.offeredSigningAlgorithms.map(\.wireValue), of: "NEGOTIATE signing algorithms")
    }

    private static func encodeEncryptionData() throws -> [UInt8] {
        try encodeAlgorithmList(SMB311CryptoNegotiation.offeredCiphers.map(\.wireValue), of: "NEGOTIATE ciphers")
    }

    private static func encodeAlgorithmList(_ values: [UInt16], of field: String) throws -> [UInt8] {
        var writer = SMBByteWriter()
        try writer.writeUInt16LE(count: values.count, of: field)
        for value in values {
            writer.writeUInt16LE(value)
        }
        return writer.bytes
    }

    private static func appendContext(type: UInt16, data: [UInt8], padTo8: Bool, to bytes: inout [UInt8]) throws {
        var writer = SMBByteWriter()
        writer.writeUInt16LE(type)
        try writer.writeUInt16LE(count: data.count, of: "NEGOTIATE context data")
        writer.writeUInt32LE(0)
        writer.writeBytes(data)
        if padTo8 {
            writer.padTo8()
        }
        bytes.append(contentsOf: writer.bytes)
    }

    private static func paddedLength(_ length: Int) -> Int {
        alignedTo8(length)
    }

    private static func alignedTo8(_ length: Int) -> Int {
        ((length + 7) / 8) * 8
    }
}

/// MS-DTYP 2.3.4.2: Data1, Data2 and Data3 go little-endian, so a GUID reads in its string order only from byte 8.
extension UUID {
    var smbWireBytes: [UInt8] {
        let tuple = uuid
        return [
            tuple.3, tuple.2, tuple.1, tuple.0,
            tuple.5, tuple.4,
            tuple.7, tuple.6,
            tuple.8, tuple.9, tuple.10, tuple.11,
            tuple.12, tuple.13, tuple.14, tuple.15
        ]
    }

    init(smbWireBytes bytes: [UInt8]) throws {
        guard bytes.count == 16 else { throw SMBCodecError.invalidValue("UUID must be 16 bytes") }
        self.init(uuid: (
            bytes[3], bytes[2], bytes[1], bytes[0],
            bytes[5], bytes[4],
            bytes[7], bytes[6],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
