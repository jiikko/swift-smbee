import Foundation

/// One entry of a directory listing (FILE_ID_BOTH_DIR_INFORMATION, MS-FSCC 2.4.17).
public struct SMBDirectoryEntry: Equatable, Sendable {
    /// The name as the server sent it in QUERY_DIRECTORY, not checked by the listing APIs: it can be empty or contain
    /// `/`, `\` or NUL (`.` and `..` are left out), and two entries can have the same name. Check it before you use it as
    /// a local path component; the library's recursive download does (issue 144).
    public var name: String
    /// The end-of-file position in bytes: the same value as ``SMBFileStat/size``.
    public var fileSize: UInt64
    public var isDirectory: Bool
    /// The FILE_ATTRIBUTE_* bits as sent (MS-FSCC 2.6). ``SMBFileAttributes`` names the ones SMBee reads.
    public var attributes: UInt32
    /// The server's file index for the item (the 8-byte FileId of the listing), or nil when the server sent 0.
    /// It is not an open handle, and not the 16-byte file ID in ``SMBCleanupFailureResource/file(treeId:fileId:)``.
    public var fileId: UInt64?
    public var modifiedTime: Date?
    public var creationTime: Date?

    public var isReparsePoint: Bool {
        (attributes & SMBFileAttributes.reparsePoint) != 0
    }

    public init(
        name: String,
        fileSize: UInt64,
        isDirectory: Bool,
        attributes: UInt32 = 0,
        fileId: UInt64? = nil,
        modifiedTime: Date? = nil,
        creationTime: Date? = nil
    ) {
        self.name = name
        self.fileSize = fileSize
        self.isDirectory = isDirectory
        self.attributes = attributes
        self.fileId = fileId
        self.modifiedTime = modifiedTime
        self.creationTime = creationTime
    }
}

/// The metadata of one file or directory.
public struct SMBFileStat: Equatable, Sendable {
    /// The end-of-file position in bytes: the same value as ``SMBDirectoryEntry/fileSize``.
    public var size: UInt64
    public var allocationSize: UInt64?
    public var creationTime: Date?
    public var lastAccessTime: Date?
    public var modifiedTime: Date?
    public var changeTime: Date?
    public var isDirectory: Bool
    public var attributes: UInt32
    public var reparseTag: UInt32?

    public var isReparsePoint: Bool {
        (attributes & SMBFileAttributes.reparsePoint) != 0
    }

    public var reparseKind: SMBReparseKind? {
        reparseTag.map(SMBReparseKind.init(tag:))
    }

    public init(
        size: UInt64,
        modifiedTime: Date?,
        isDirectory: Bool,
        attributes: UInt32 = 0,
        allocationSize: UInt64? = nil,
        creationTime: Date? = nil,
        lastAccessTime: Date? = nil,
        changeTime: Date? = nil,
        reparseTag: UInt32? = nil
    ) {
        self.size = size
        self.allocationSize = allocationSize
        self.creationTime = creationTime
        self.lastAccessTime = lastAccessTime
        self.modifiedTime = modifiedTime
        self.changeTime = changeTime
        self.isDirectory = isDirectory
        self.attributes = attributes
        self.reparseTag = reparseTag
    }
}

/// `readlink` refuses a symlink or mount point whose name has an odd UTF-16LE byte length with
/// ``SMBCodecError/invalidValue(_:)``, so `rawData` is not returned for it.
public struct SMBReparsePoint: Equatable, Sendable {
    public var tag: UInt32
    public var kind: SMBReparseKind
    public var substituteName: String?
    public var printName: String?
    public var flags: UInt32?
    public var rawData: [UInt8]

    public init(
        tag: UInt32,
        substituteName: String? = nil,
        printName: String? = nil,
        flags: UInt32? = nil,
        rawData: [UInt8] = []
    ) {
        self.tag = tag
        self.kind = SMBReparseKind(tag: tag)
        self.substituteName = substituteName
        self.printName = printName
        self.flags = flags
        self.rawData = rawData
    }
}

public enum SMBReparseKind: Equatable, Sendable {
    case symlink
    case mountPoint
    case dfs
    case nfs
    case lxSymlink
    case other(UInt32)

    public init(tag: UInt32) {
        switch tag {
        case SMBReparseTags.symlink:
            self = .symlink
        case SMBReparseTags.mountPoint:
            self = .mountPoint
        case SMBReparseTags.dfs:
            self = .dfs
        case SMBReparseTags.nfs:
            self = .nfs
        case SMBReparseTags.lxSymlink:
            self = .lxSymlink
        default:
            self = .other(tag)
        }
    }
}

extension SMBReparseKind: CustomStringConvertible {
    public var description: String {
        switch self {
        case .symlink:
            "symlink"
        case .mountPoint:
            "mountPoint"
        case .dfs:
            "dfs"
        case .nfs:
            "nfs"
        case .lxSymlink:
            "lxSymlink"
        case .other(let tag):
            "other(0x" + String(format: "%08x", tag) + ")"
        }
    }
}

public struct SMBVolumeInfo: Equatable, Sendable {
    public var totalBytes: UInt64
    public var availableBytes: UInt64
    public var usedBytes: UInt64 { totalBytes >= availableBytes ? totalBytes - availableBytes : 0 }
    public var filesystemName: String
    public var volumeLabel: String
    public var maxComponentLength: UInt32
    public var filesystemAttributes: UInt32
    public var volumeSerialNumber: UInt32

    public init(
        totalBytes: UInt64,
        availableBytes: UInt64,
        filesystemName: String,
        volumeLabel: String,
        maxComponentLength: UInt32,
        filesystemAttributes: UInt32,
        volumeSerialNumber: UInt32
    ) {
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
        self.filesystemName = filesystemName
        self.volumeLabel = volumeLabel
        self.maxComponentLength = maxComponentLength
        self.filesystemAttributes = filesystemAttributes
        self.volumeSerialNumber = volumeSerialNumber
    }
}

public struct SMBSecurityInfo: Equatable, Sendable {
    public let ownerSID: String?
    public let groupSID: String?
    public let dacl: [SMBAccessControlEntry]?
    /// The security descriptor's Control bits as sent (MS-DTYP 2.4.6).
    public let controlFlags: UInt16

    public init(ownerSID: String?, groupSID: String?, dacl: [SMBAccessControlEntry]?, controlFlags: UInt16) {
        self.ownerSID = ownerSID
        self.groupSID = groupSID
        self.dacl = dacl
        self.controlFlags = controlFlags
    }
}

public struct SMBAccessControlEntry: Equatable, Sendable {
    /// AceType as sent (MS-DTYP 2.4.4.1), such as 0 for allow and 1 for deny.
    public let type: UInt8
    /// AceFlags as sent (MS-DTYP 2.4.4.1), such as the inheritance bits.
    public let flags: UInt8
    public let accessMask: UInt32
    public let trusteeSID: String?

    public init(type: UInt8, flags: UInt8, accessMask: UInt32, trusteeSID: String?) {
        self.type = type
        self.flags = flags
        self.accessMask = accessMask
        self.trusteeSID = trusteeSID
    }

    /// Returns `dacl` in the preferred order of "Order of ACEs in a DACL" (Win32 docs, secauthz):
    /// explicit access-denied ACEs, then the other explicit ACEs, then the inherited ACEs.
    ///
    /// Windows reads a DACL from the front and stops once the requested rights are granted, so a deny placed
    /// after an allow that already grants those rights is never read (issue 175). Each group keeps the order
    /// it was given in. Inherited ACEs are not reordered among themselves: the docs order them by inheritance
    /// level (deny before allow within a level), and an ACE does not record its level.
    ///
    /// `setSecurityInfo` writes the DACL in the order given and never calls this, so a caller that wants a
    /// non-canonical order still gets it.
    public static func canonicallyOrdered(_ dacl: [SMBAccessControlEntry]) -> [SMBAccessControlEntry] {
        let explicit = dacl.filter { !$0.isInherited }
        return explicit.filter(\.isAccessDenied) + explicit.filter { !$0.isAccessDenied } + dacl.filter(\.isInherited)
    }

    /// INHERITED_ACE in AceFlags (MS-DTYP 2.4.4.1).
    private var isInherited: Bool { flags & 0x10 != 0 }

    /// ACCESS_DENIED, ACCESS_DENIED_OBJECT, ACCESS_DENIED_CALLBACK and ACCESS_DENIED_CALLBACK_OBJECT
    /// in AceType (MS-DTYP 2.4.4.1).
    private var isAccessDenied: Bool { [0x01, 0x06, 0x0A, 0x0C].contains(type) }
}

public enum SMBWellKnownSID {
    private static let names: [String: String] = [
        "S-1-0-0": "Null Authority",
        "S-1-1-0": "Everyone",
        "S-1-2-0": "Local",
        "S-1-2-1": "Console Logon",
        "S-1-3-0": "Creator Owner",
        "S-1-3-1": "Creator Group",
        "S-1-5-7": "Anonymous Logon",
        "S-1-5-11": "Authenticated Users",
        "S-1-5-18": "Local System",
        "S-1-5-19": "Local Service",
        "S-1-5-20": "Network Service",
        "S-1-5-32-544": "BUILTIN\\Administrators",
        "S-1-5-32-545": "BUILTIN\\Users",
        "S-1-5-32-546": "BUILTIN\\Guests",
        "S-1-5-32-547": "BUILTIN\\Power Users",
        "S-1-5-32-548": "BUILTIN\\Account Operators",
        "S-1-5-32-549": "BUILTIN\\Server Operators",
        "S-1-5-32-550": "BUILTIN\\Print Operators",
        "S-1-5-32-551": "BUILTIN\\Backup Operators",
        "S-1-5-32-552": "BUILTIN\\Replicators",
        "S-1-5-32-555": "BUILTIN\\Remote Desktop Users"
    ]

    public static func name(for sid: String) -> String? {
        names[sid]
    }
}

public enum SMBFileAttributes {
    public static let readOnly: UInt32 = 0x0000_0001
    public static let hidden: UInt32 = 0x0000_0002
    public static let system: UInt32 = 0x0000_0004
    public static let directory: UInt32 = 0x0000_0010
    public static let archive: UInt32 = 0x0000_0020
    public static let reparsePoint: UInt32 = 0x0000_0400
    public static let normal: UInt32 = 0x0000_0080
}

public enum SMBReparseTags {
    public static let symlink: UInt32 = 0xa000_000c
    public static let mountPoint: UInt32 = 0xa000_0003
    public static let dfs: UInt32 = 0x8000_000a
    // NFS tag is included for classification only; MS-FSCC marks its reparse data as
    // server-side interpretation only, so it stays opaque to this client.
    public static let nfs: UInt32 = 0x8000_0014
    // WSL symbolic link; reparse data layout is public (MS-FSCC §2.1.2.7).
    public static let lxSymlink: UInt32 = 0xa000_001d
}

public struct SMBFileMetadataUpdate: Equatable, Sendable {
    public var creationTime: Date?
    public var lastAccessTime: Date?
    public var modifiedTime: Date?
    public var changeTime: Date?
    public var attributes: UInt32?

    public init(
        creationTime: Date? = nil,
        lastAccessTime: Date? = nil,
        modifiedTime: Date? = nil,
        changeTime: Date? = nil,
        attributes: UInt32? = nil
    ) {
        self.creationTime = creationTime
        self.lastAccessTime = lastAccessTime
        self.modifiedTime = modifiedTime
        self.changeTime = changeTime
        self.attributes = attributes
    }
}

public struct SMBShareInfo: Equatable, Sendable {
    public var name: String
    /// shi1_type as sent (MS-SRVS 2.2.2.4), such as 0 for a disk share and 0x80000003 for IPC$. Listings from SMBee always set it.
    public var type: UInt32?
    public var comment: String?

    public init(name: String, type: UInt32? = nil, comment: String? = nil) {
        self.name = name
        self.type = type
        self.comment = comment
    }
}

public struct SMBReadRange: Equatable, Sendable {
    public var offset: UInt64
    public var length: UInt64

    public init(offset: UInt64, length: UInt64) {
        self.offset = offset
        self.length = length
    }

    private static let startsPastEndOfFileMessage = "read range starts past end of file"

    /// Whether `error` is the refusal of a range that starts past the end of the file, which a resumed download reads as
    /// a local file longer than the remote one (issue 303).
    static func startsPastEndOfFile(_ error: any Error) -> Bool {
        guard case let SMBCodecError.invalidValue(message)? = error as? SMBCodecError else { return false }
        return message.hasPrefix(startsPastEndOfFileMessage)
    }

    /// The offset and length every read entry (one-shot `read` / `withReadStream`, `SMBClientSession`) sends for `range`
    /// in a file of `size` bytes (issue 125).
    ///
    /// - Parameter sizeIsCallerProvided: `size` comes from the caller's `knownSize`, not from the CREATE response.
    ///   A range past the server's end of file is clamped to it, which is the server's answer. A range past a size the
    ///   caller declared is a contradiction in the caller, and clamping it would be a silent truncation, so it throws.
    static func bounds(
        of range: SMBReadRange?,
        size: UInt64,
        sizeIsCallerProvided: Bool = false
    ) throws -> (offset: UInt64, length: UInt64) {
        let start = range?.offset ?? 0
        guard start <= size else {
            throw SMBCodecError.invalidValue("\(startsPastEndOfFileMessage) (offset \(start), file size \(size))")
        }
        let available = size - start
        guard let range else { return (start, available) }
        guard !sizeIsCallerProvided || range.length <= available else {
            throw SMBCodecError.invalidValue(
                "read range exceeds caller-provided knownSize (requested \(range.length), available \(available))"
            )
        }
        return (start, min(range.length, available))
    }
}
