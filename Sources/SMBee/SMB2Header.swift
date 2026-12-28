/// The 64-byte SMB2 message header (MS-SMB2 2.2.1). A provisional low-level API until 1.0, as the other raw wire
/// codecs are (docs/api-stability.md, "0.1 source contract"): pin an exact revision if you use it.
public struct SMB2Header: Equatable, Sendable {
    public static let encodedSize = 64

    /// Where each field starts in the encoded header (MS-SMB2 2.2.1). The session also writes some of them into a packet that
    /// is encoded already.
    enum FieldOffset {
        static let creditCharge = 6
        static let status = 8
        static let command = 12
        static let credits = 14
        static let flags = 16
        static let nextCommand = 20
        static let messageId = 24
        static let asyncId = 32
        static let treeId = 36
        static let sessionId = 40
        static let signature = 48
    }

    public var creditCharge: UInt16
    public var status: UInt32
    public var command: UInt16
    public var credits: UInt16
    public var flags: UInt32
    public var nextCommand: UInt32
    public var messageId: UInt64
    public var treeId: UInt32
    public var sessionId: UInt64
    public var signature: [UInt8]
    /// MS-SMB2 §2.2.1.1: with SMB2_FLAGS_ASYNC_COMMAND, header bytes 32–39 are a single
    /// 64-bit AsyncId — there is no TreeId in an async header. Invariant maintained by
    /// encode/decode: async headers carry `asyncId != nil` and `treeId == 0`; sync headers
    /// carry `asyncId == nil`.
    public var asyncId: UInt64?

    public var isAsync: Bool {
        (flags & SMB2Flags.asyncCommand) != 0
    }

    public init(
        creditCharge: UInt16 = 0,
        status: UInt32 = 0,
        command: UInt16,
        credits: UInt16 = 1,
        flags: UInt32 = 0,
        nextCommand: UInt32 = 0,
        messageId: UInt64,
        treeId: UInt32 = 0,
        sessionId: UInt64 = 0,
        signature: [UInt8] = Array(repeating: 0, count: 16),
        asyncId: UInt64? = nil
    ) {
        self.creditCharge = creditCharge
        self.status = status
        self.command = command
        self.credits = credits
        self.flags = flags
        self.nextCommand = nextCommand
        self.messageId = messageId
        self.treeId = treeId
        self.sessionId = sessionId
        self.signature = signature
        self.asyncId = asyncId
    }

    /// Builds an async-form header (SMB2_FLAGS_ASYNC_COMMAND set, AsyncId in bytes 32–39).
    public static func asyncHeader(
        creditCharge: UInt16 = 0,
        status: UInt32 = 0,
        command: UInt16,
        credits: UInt16 = 1,
        flags: UInt32 = 0,
        nextCommand: UInt32 = 0,
        messageId: UInt64,
        asyncId: UInt64,
        sessionId: UInt64 = 0,
        signature: [UInt8] = Array(repeating: 0, count: 16)
    ) -> SMB2Header {
        SMB2Header(
            creditCharge: creditCharge,
            status: status,
            command: command,
            credits: credits,
            flags: flags | SMB2Flags.asyncCommand,
            nextCommand: nextCommand,
            messageId: messageId,
            treeId: 0,
            sessionId: sessionId,
            signature: signature,
            asyncId: asyncId
        )
    }

    public func encode() throws -> [UInt8] {
        guard signature.count == 16 else {
            throw SMBCodecError.invalidValue("SMB2 signature must be 16 bytes")
        }
        if isAsync {
            // Client-side encoding only produces async headers for CANCEL, whose AsyncId
            // comes from a server interim; server-generated AsyncIds are nonzero
            // (MS-SMB2 §3.3.4.2), so zero here always means lost tracking.
            guard let asyncId, asyncId != 0 else {
                throw SMBCodecError.invalidValue("SMB2 async header requires a nonzero asyncId")
            }
            guard treeId == 0 else {
                throw SMBCodecError.invalidValue("SMB2 async header carries no TreeId")
            }
        } else if asyncId != nil {
            throw SMBCodecError.invalidValue("SMB2 sync header must not carry an asyncId")
        }
        var writer = SMBByteWriter()
        writer.writeBytes([0xfe, 0x53, 0x4d, 0x42])
        writer.writeUInt16LE(64)
        writer.writeUInt16LE(creditCharge)
        writer.writeUInt32LE(status)
        writer.writeUInt16LE(command)
        writer.writeUInt16LE(credits)
        writer.writeUInt32LE(flags)
        writer.writeUInt32LE(nextCommand)
        writer.writeUInt64LE(messageId)
        if let asyncId {
            writer.writeUInt64LE(asyncId)
        } else {
            writer.writeUInt32LE(0)
            writer.writeUInt32LE(treeId)
        }
        writer.writeUInt64LE(sessionId)
        writer.writeBytes(signature)
        return writer.bytes
    }

    public static func decode(_ bytes: [UInt8]) throws -> SMB2Header {
        guard bytes.count >= encodedSize else { throw SMBCodecError.truncated }
        guard bytes[0] == 0xfe, bytes[1] == 0x53, bytes[2] == 0x4d, bytes[3] == 0x42 else {
            throw SMBCodecError.invalidValue(
                "invalid SMB2 protocol id: length=\(bytes.count)"
            )
        }
        guard readUInt16LE(bytes, at: 4) == 64 else {
            throw SMBCodecError.invalidValue("invalid SMB2 header size")
        }
        let creditCharge = readUInt16LE(bytes, at: FieldOffset.creditCharge)
        let status = readUInt32LE(bytes, at: FieldOffset.status)
        let command = readUInt16LE(bytes, at: FieldOffset.command)
        let credits = readUInt16LE(bytes, at: FieldOffset.credits)
        let flags = readUInt32LE(bytes, at: FieldOffset.flags)
        let nextCommand = readUInt32LE(bytes, at: FieldOffset.nextCommand)
        let messageId = readUInt64LE(bytes, at: FieldOffset.messageId)
        let asyncId: UInt64?
        let treeId: UInt32
        if (flags & SMB2Flags.asyncCommand) != 0 {
            asyncId = readUInt64LE(bytes, at: FieldOffset.asyncId)
            treeId = 0
        } else {
            treeId = readUInt32LE(bytes, at: FieldOffset.treeId)
            asyncId = nil
        }
        let sessionId = readUInt64LE(bytes, at: FieldOffset.sessionId)
        let signature = Array(bytes[FieldOffset.signature..<encodedSize])
        return SMB2Header(
            creditCharge: creditCharge,
            status: status,
            command: command,
            credits: credits,
            flags: flags,
            nextCommand: nextCommand,
            messageId: messageId,
            treeId: treeId,
            sessionId: sessionId,
            signature: signature,
            asyncId: asyncId
        )
    }

    /// Gives an encoded request its MessageId, before it is signed. Throws, so that the send fails, when the packet has no whole
    /// header: a request must not go out under the MessageId it was encoded with.
    static func patchMessageId(_ messageId: UInt64, into packet: inout [UInt8]) throws {
        guard packet.count >= encodedSize else { throw SMBCodecError.truncated }
        for byteIndex in 0..<MemoryLayout<UInt64>.size {
            packet[FieldOffset.messageId + byteIndex] = UInt8(truncatingIfNeeded: messageId >> (byteIndex * 8))
        }
    }

    private static func readUInt16LE(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func readUInt64LE(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        UInt64(readUInt32LE(bytes, at: offset)) | (UInt64(readUInt32LE(bytes, at: offset + 4)) << 32)
    }
}

enum SMB2Credit {
    static let unitSize = 65_536

    /// The largest payload that `credits` credits pay for. Callers decide what zero credits mean.
    static func payloadCapacity(credits: UInt32) -> UInt64 {
        UInt64(credits) * UInt64(unitSize)
    }
    // 256 credits permits approximately 16 MiB of outstanding read capacity while
    // remaining comfortably below typical per-connection server limits.
    static let targetWindowCredits: UInt32 = 256

    static func creditRequest(balance: UInt32, charge: UInt16, target: UInt32) -> UInt16 {
        guard balance < target else { return charge }
        let deficit = target - balance
        let requested = max(UInt32(charge), deficit)
        return UInt16(min(requested, min(target, UInt32(UInt16.max))))
    }

    /// Patch the CreditRequest field of an outgoing *plaintext*
    /// SMB2 request toward `target`, so the credit window grows past its starved initial
    /// value. Returns without mutating when the packet is too short, or for CANCEL
    /// (credit-exempt, MS-SMB2 §3.2.4.1.2). Reads CreditCharge and Command
    /// but never mutates them. Must run *before* signing/encryption.
    static func patchCreditRequest(into packet: inout [UInt8], balance: UInt32, target: UInt32) {
        typealias Offset = SMB2Header.FieldOffset
        guard packet.count >= Offset.credits + 2 else { return }
        let command = UInt16(packet[Offset.command]) | (UInt16(packet[Offset.command + 1]) << 8)
        guard command != SMB2Commands.cancel else { return }
        let charge = UInt16(packet[Offset.creditCharge]) | (UInt16(packet[Offset.creditCharge + 1]) << 8)
        let request = creditRequest(balance: balance, charge: charge, target: target)
        packet[Offset.credits] = UInt8(request & 0xff)
        packet[Offset.credits + 1] = UInt8((request >> 8) & 0xff)
    }

    static func charge(forPayloadLength length: UInt64) -> UInt16 {
        let charge = max(1, (length + UInt64(unitSize) - 1) / UInt64(unitSize))
        return UInt16(min(charge, UInt64(UInt16.max)))
    }

    static func charge(forPayloadLength length: Int) -> UInt16 {
        charge(forPayloadLength: UInt64(max(0, length)))
    }

    static func balanceAfterReceiving(current: UInt32, granted: UInt16) -> UInt32 {
        let (sum, overflow) = current.addingReportingOverflow(UInt32(granted))
        return overflow ? UInt32.max : sum
    }
}
