/// A DFS referral response (MS-DFSC 2.2.4).
public struct SMBDfsReferralResult: Sendable {
    /// How much of the requested path the referral covers, in bytes of its UTF-16 encoding (not characters).
    public let pathConsumed: Int
    public let headerFlags: UInt32
    public let referrals: [SMBDfsReferral]
    /// Versions of the entries the decoder skipped (it reads versions 3 and 4), so an empty referral can say why.
    var unreadReferralVersions: [UInt16] = []

    /// Referral targets with a parseable `\\server\share` network address, in
    /// server-provided priority order.
    public var targets: [SMBDfsReferralTarget] {
        referrals.compactMap(\.target)
    }
}

public struct SMBDfsReferralTarget: Sendable, Equatable {
    public let host: String
    public let share: String

    public init(host: String, share: String) throws {
        guard !host.isEmpty else {
            throw SMBCodecError.invalidValue("DFS referral target host must not be empty")
        }
        self.host = host
        self.share = try SMBShareName(share).rawValue
    }

    init?(networkAddress: String?) {
        guard let networkAddress, let target = try? Self.parse(networkAddress: networkAddress) else { return nil }
        self = target
    }

    static let referralTargetForm = "DFS referral target must be in \\\\server\\share form"

    /// The reason a `\\server\share` network address is not a usable target, for the error when no target is left.
    static func parse(networkAddress: String) throws -> SMBDfsReferralTarget {
        let unc = try SMBDfsUNCPath(networkAddress, form: referralTargetForm)
        return try SMBDfsReferralTarget(host: unc.server, share: unc.share)
    }
}

/// A DFS path or referral address split as `\\server\share[\path]`, accepting `/` and `\` as separators.
/// TREE_CONNECT checks its own path more strictly (`SMB2TreeConnect.treeConnectPath`): that one goes on the wire.
struct SMBDfsUNCPath {
    let server: String
    let share: String
    let remainder: [String]

    init(_ path: String, form: @autoclosure () -> String) throws {
        let components = SMBPathSeparator.split(path, kind: .smb, omittingEmptySubsequences: true)
        guard components.count >= 2 else { throw SMBCodecError.invalidValue(form()) }
        server = components[0]
        share = components[1]
        remainder = Array(components.dropFirst(2))
    }

    /// The path inside the share, with `\` separators.
    var relativePath: String { remainder.joined(separator: "\\") }
}

/// Where a DFS path leads: the server and share to connect to and the path inside that share.
public struct SMBDfsResolvedPath: Sendable, Equatable {
    public let host: String
    public let share: String
    public let path: String
    /// The number of referrals followed. 0 means `path` was not in a DFS namespace.
    public let hops: Int
}

/// A session connected to the share a DFS path leads to, and the path to use on it.
public struct SMBDfsConnection: Sendable {
    public let session: SMBClientSession
    public let path: String
    /// The number of referrals followed. 0 means `path` was not in a DFS namespace.
    public let hops: Int
}

/// One entry of a DFS referral response (MS-DFSC 2.2.5): a version 3 or 4 referral entry as sent.
public struct SMBDfsReferral: Sendable {
    public let versionNumber: UInt16
    public let serverType: UInt16
    public let flags: UInt16
    public let timeToLive: UInt32
    public let dfsPath: String?
    public let alternatePath: String?
    public let networkAddress: String?

    public var target: SMBDfsReferralTarget? {
        SMBDfsReferralTarget(networkAddress: networkAddress)
    }

    /// A domain or DC referral, whose strings the decoder does not read (issue 009).
    var isNameList: Bool { flags & SMB2DfsReferral.nameListReferralFlag != 0 }
}

enum SMB2DfsReferral {
    private static let referralHeaderSize = 8
    private static let referralV3V4FixedSize = 34
    fileprivate static let nameListReferralFlag: UInt16 = 0x0002

    static func encodeRequestInput(path: String, maxLevel: UInt16 = 4) -> [UInt8] {
        var writer = SMBByteWriter()
        writer.writeUInt16LE(maxLevel)
        writer.writeBytes(NTLM.utf16le(path))
        writer.writeUInt16LE(0)
        return writer.bytes
    }

    static func decodeResponse(_ bytes: [UInt8]) throws -> SMBDfsReferralResult {
        var reader = SMBByteReader(bytes: bytes)
        let pathConsumed = Int(try reader.readUInt16LE())
        let numberOfReferrals = Int(try reader.readUInt16LE())
        let headerFlags = try reader.readUInt32LE()
        var referrals: [SMBDfsReferral] = []
        var unreadVersions: [UInt16] = []
        var entryOffset = referralHeaderSize

        for _ in 0..<numberOfReferrals {
            guard entryOffset + 4 <= bytes.count else { throw SMBCodecError.truncated }
            let versionNumber = readUInt16LE(bytes, at: entryOffset)
            let size = Int(readUInt16LE(bytes, at: entryOffset + 2))
            guard size >= 4, entryOffset + size <= bytes.count else { throw SMBCodecError.truncated }
            if versionNumber == 3 || versionNumber == 4 {
                referrals.append(try decodeReferralV3V4(bytes: bytes, entryOffset: entryOffset, size: size, versionNumber: versionNumber))
            } else {
                unreadVersions.append(versionNumber)
            }
            entryOffset += size
        }

        return SMBDfsReferralResult(
            pathConsumed: pathConsumed,
            headerFlags: headerFlags,
            referrals: referrals,
            unreadReferralVersions: unreadVersions
        )
    }

    private static func decodeReferralV3V4(bytes: [UInt8], entryOffset: Int, size: Int, versionNumber: UInt16) throws -> SMBDfsReferral {
        guard size >= referralV3V4FixedSize else { throw SMBCodecError.truncated }
        let serverType = readUInt16LE(bytes, at: entryOffset + 4)
        let flags = readUInt16LE(bytes, at: entryOffset + 6)
        let timeToLive = readUInt32LE(bytes, at: entryOffset + 8)
        let dfsPathOffset = Int(readUInt16LE(bytes, at: entryOffset + 12))
        let alternatePathOffset = Int(readUInt16LE(bytes, at: entryOffset + 14))
        let networkAddressOffset = Int(readUInt16LE(bytes, at: entryOffset + 16))

        // ⓥ NameListReferral changes the meaning of these offsets for DC referrals. Keep
        // the metadata and skip best-effort string parsing rather than guessing the format.
        if flags & nameListReferralFlag != 0 {
            return SMBDfsReferral(
                versionNumber: versionNumber,
                serverType: serverType,
                flags: flags,
                timeToLive: timeToLive,
                dfsPath: nil,
                alternatePath: nil,
                networkAddress: nil
            )
        }

        return SMBDfsReferral(
            versionNumber: versionNumber,
            serverType: serverType,
            flags: flags,
            timeToLive: timeToLive,
            dfsPath: try decodeReferralString(bytes: bytes, entryOffset: entryOffset, entrySize: size, stringOffset: dfsPathOffset),
            alternatePath: try decodeReferralString(bytes: bytes, entryOffset: entryOffset, entrySize: size, stringOffset: alternatePathOffset),
            networkAddress: try decodeReferralString(bytes: bytes, entryOffset: entryOffset, entrySize: size, stringOffset: networkAddressOffset)
        )
    }

    private static func decodeReferralString(bytes: [UInt8], entryOffset: Int, entrySize: Int, stringOffset: Int) throws -> String? {
        guard stringOffset != 0 else { return nil }
        guard stringOffset >= referralV3V4FixedSize else { throw SMBCodecError.truncated }
        // Synthetic fixtures commonly pack strings inside the referral entry. Samba
        // emits strings after the fixed-size entry, but the offsets remain relative
        // to the referral entry.
        let absoluteOffset: Int
        let stringEnd: Int
        if stringOffset < entrySize {
            absoluteOffset = entryOffset + stringOffset
            stringEnd = entryOffset + entrySize
        } else {
            absoluteOffset = entryOffset + stringOffset
            stringEnd = bytes.count
        }
        guard absoluteOffset < stringEnd else { throw SMBCodecError.truncated }
        var cursor = absoluteOffset
        while cursor + 1 < stringEnd {
            if bytes[cursor] == 0 && bytes[cursor + 1] == 0 {
                return decodeUTF16LE(Array(bytes[absoluteOffset..<cursor]))
            }
            cursor += 2
        }
        throw SMBCodecError.truncated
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
}
