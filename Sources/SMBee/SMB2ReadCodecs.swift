import Foundation
// Codecs of every SMB2 command, not only READ, plus the public CHANGE_NOTIFY and allocated-range models. Not split by command:
// each codec is a stateless enum found by its type name, and the commits that touch this file each change one command's
// region, so splitting moves code without shortening what a change has to read; the rename would also move the coverage
// floor (`SMB2ReadCodecs.swift=90`) and docs/coverage.md. Move the public models when the CHANGE_NOTIFY or sparse public API
// next changes, and split a command out when one change has to edit two command regions together (issue 136).
enum SMB2Commands {
    static let negotiate: UInt16 = 0
    static let sessionSetup: UInt16 = 1
    static let logoff: UInt16 = 2
    static let treeConnect: UInt16 = 3
    static let treeDisconnect: UInt16 = 4
    static let create: UInt16 = 5
    static let close: UInt16 = 6
    static let flush: UInt16 = 7
    static let read: UInt16 = 8
    static let write: UInt16 = 9
    static let lock: UInt16 = 10
    static let ioctl: UInt16 = 11
    static let cancel: UInt16 = 12
    static let echo: UInt16 = 13
    static let changeNotify: UInt16 = 15
    static let setInfo: UInt16 = 17
    static let queryInfo: UInt16 = 16
    static let queryDirectory: UInt16 = 14
    static let oplockBreak: UInt16 = 18
}

/// One entry of a change notification.
public struct SMBFileChange: Equatable, Sendable {
    public let action: SMBFileChangeAction
    /// The changed item's path relative to the watched directory, as the server sent it.
    public let name: String

    public init(action: SMBFileChangeAction, name: String) {
        self.action = action
        self.name = name
    }
}

/// What happened to an item, from FILE_NOTIFY_INFORMATION's Action (MS-FSCC 2.7.1). A rename arrives as two entries,
/// the old name and then the new one.
public enum SMBFileChangeAction: Equatable, Sendable {
    case added
    case removed
    case modified
    case renamedOldName
    case renamedNewName
    /// An Action value not listed above, kept as sent.
    case other(UInt32)

    init(rawValue: UInt32) {
        switch rawValue {
        case 1: self = .added
        case 2: self = .removed
        case 3: self = .modified
        case 4: self = .renamedOldName
        case 5: self = .renamedNewName
        default: self = .other(rawValue)
        }
    }
}

/// Which kinds of change a watch reports: CHANGE_NOTIFY's CompletionFilter (MS-SMB2 2.2.35).
public struct SMBChangeNotifyFilter: OptionSet, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let fileName = SMBChangeNotifyFilter(rawValue: 0x0000_0001)
    public static let dirName = SMBChangeNotifyFilter(rawValue: 0x0000_0002)
    public static let attributes = SMBChangeNotifyFilter(rawValue: 0x0000_0004)
    public static let size = SMBChangeNotifyFilter(rawValue: 0x0000_0008)
    public static let lastWrite = SMBChangeNotifyFilter(rawValue: 0x0000_0010)
    public static let lastAccess = SMBChangeNotifyFilter(rawValue: 0x0000_0020)
    public static let creation = SMBChangeNotifyFilter(rawValue: 0x0000_0040)
    public static let ea = SMBChangeNotifyFilter(rawValue: 0x0000_0080)
    public static let security = SMBChangeNotifyFilter(rawValue: 0x0000_0100)
    public static let `default`: SMBChangeNotifyFilter = [.fileName, .dirName, .attributes, .lastWrite]
}

/// One response of a watch.
public enum SMBChangeNotifyEvent: Equatable, Sendable {
    case changes([SMBFileChange])
    /// Changes were lost, so rescan the directory. Sent when the server reports that its change buffer overflowed
    /// (STATUS_NOTIFY_ENUM_DIR), when a change's name could not be decoded, and, with `autoReconnect`, after a watch reconnects.
    case overflow

    public var changes: [SMBFileChange]? {
        if case .changes(let changes) = self {
            return changes
        }
        return nil
    }

    /// True for ``overflow``.
    public var requiresRescan: Bool {
        self == .overflow
    }
}

enum SMB2Logoff {
    static func encodeRequest(messageId: UInt64, sessionId: UInt64) throws -> [UInt8] {
        let header = try SMB2Header(command: SMB2Commands.logoff, messageId: messageId, sessionId: sessionId).encode()
        var writer = SMBByteWriter()
        writer.writeBytes(header)
        writer.writeUInt16LE(4)
        writer.writeUInt16LE(0)
        return writer.bytes
    }
}

enum SMB2Cancel {
    /// MS-SMB2 §3.2.4.24: a request that has been seen going async (STATUS_PENDING carrying
    /// an AsyncId) must be cancelled with an ASYNC-form header carrying that AsyncId; before
    /// any interim was processed the sync form is used. Both keep the original MessageId —
    /// the spec allows reuse (CANCEL consumes no sequence number). With AES-GMAC signing, which
    /// SMBee no longer offers (issue 311), it also kept the nonce (MessageId + CANCEL flag) unique
    /// per request, which a fixed MessageId of 0 would not.
    enum Target: Sendable, Equatable {
        case sync(messageId: UInt64)
        case async(messageId: UInt64, asyncId: UInt64)
    }

    static func encodeRequest(target: Target, sessionId: UInt64) throws -> [UInt8] {
        let header: SMB2Header
        switch target {
        case .sync(let messageId):
            // SYNC-form CANCEL: TreeId SHOULD be 0 (MS-SMB2 §2.2.1.2); servers correlate
            // sync CANCEL by MessageId, not TreeId.
            header = SMB2Header(command: SMB2Commands.cancel, messageId: messageId, treeId: 0, sessionId: sessionId)
        case .async(let messageId, let asyncId):
            // Zero AsyncIds are rejected by SMB2Header.encode() (nonzero per MS-SMB2 §3.3.4.2).
            header = SMB2Header.asyncHeader(command: SMB2Commands.cancel, messageId: messageId, asyncId: asyncId, sessionId: sessionId)
        }
        var writer = SMBByteWriter()
        writer.writeBytes(try header.encode())
        writer.writeUInt16LE(4)
        writer.writeUInt16LE(0)
        return writer.bytes
    }
}

enum SMB2TreeDisconnect {
    static func encodeRequest(messageId: UInt64, sessionId: UInt64, treeId: UInt32) throws -> [UInt8] {
        let header = try SMB2Header(command: SMB2Commands.treeDisconnect, messageId: messageId, treeId: treeId, sessionId: sessionId).encode()
        var writer = SMBByteWriter()
        writer.writeBytes(header)
        writer.writeUInt16LE(4)
        writer.writeUInt16LE(0)
        return writer.bytes
    }
}

enum SMB2Echo {
    static func encodeRequest(messageId: UInt64, sessionId: UInt64) throws -> [UInt8] {
        let header = try SMB2Header(command: SMB2Commands.echo, messageId: messageId, sessionId: sessionId).encode()
        var writer = SMBByteWriter()
        writer.writeBytes(header)
        writer.writeUInt16LE(4)
        writer.writeUInt16LE(0)
        return writer.bytes
    }

    static func decodeResponse(_ bytes: [UInt8]) throws {
        let header = try SMB2Header.decode(bytes)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "ECHO")
        var reader = SMBByteReader(bytes: Array(bytes.dropFirst(SMB2Header.encodedSize)))
        guard try reader.readUInt16LE() == 4 else {
            throw SMBCodecError.invalidValue("invalid ECHO response structure size")
        }
        try reader.skip(count: 2)
    }
}

enum SMB2SessionSetup {
    static func encodeRequest(messageId: UInt64, sessionId: UInt64, securityBlob: [UInt8], signed: Bool) throws -> [UInt8] {
        let header = try SMB2Header(
            command: SMB2Commands.sessionSetup,
            flags: signed ? SMB2Flags.signed : 0,
            messageId: messageId,
            sessionId: sessionId
        ).encode()
        let securityOffset = SMB2Header.encodedSize + 24
        var writer = SMBByteWriter()
        writer.writeBytes(header)
        writer.writeUInt16LE(25)
        writer.writeUInt8(0)
        writer.writeUInt8(1)
        writer.writeUInt32LE(0)
        writer.writeUInt32LE(0)
        writer.writeUInt16LE(UInt16(securityOffset))
        try writer.writeUInt16LE(count: securityBlob.count, of: "SESSION_SETUP security blob")
        writer.writeUInt64LE(0)
        writer.writeBytes(securityBlob)
        return writer.bytes
    }

    /// SESSION_SETUP response `SessionFlags` (MS-SMB2 §2.2.6).
    static let sessionFlagIsGuest: UInt16 = 0x0001
    static let sessionFlagIsNull: UInt16 = 0x0002
    static let sessionFlagEncryptData: UInt16 = 0x0004

    static func decodeSessionFlags(_ bytes: [UInt8]) throws -> UInt16 {
        var reader = SMBByteReader(bytes: Array(bytes.dropFirst(SMB2Header.encodedSize)))
        guard try reader.readUInt16LE() == 9 else {
            throw SMBCodecError.invalidValue("invalid SESSION_SETUP response structure size")
        }
        return try reader.readUInt16LE()
    }

    static func decodeResponse(_ bytes: [UInt8]) throws -> [UInt8] {
        var reader = SMBByteReader(bytes: Array(bytes.dropFirst(SMB2Header.encodedSize)))
        guard try reader.readUInt16LE() == 9 else {
            throw SMBCodecError.invalidValue("invalid SESSION_SETUP response structure size")
        }
        try reader.skip(count: 2)
        let offset = Int(try reader.readUInt16LE())
        let length = Int(try reader.readUInt16LE())
        guard offset + length <= bytes.count else { throw SMBCodecError.truncated }
        return Array(bytes[offset..<offset + length])
    }
}

enum SMB2TreeConnect {
    static func encodeRequest(messageId: UInt64, sessionId: UInt64, path: String) throws -> [UInt8] {
        let header = try SMB2Header(command: SMB2Commands.treeConnect, messageId: messageId, sessionId: sessionId).encode()
        let pathBytes = NTLM.utf16le(try treeConnectPath(path))
        let pathOffset = SMB2Header.encodedSize + 8
        var writer = SMBByteWriter()
        writer.writeBytes(header)
        writer.writeUInt16LE(9)
        writer.writeUInt16LE(0)
        writer.writeUInt16LE(UInt16(pathOffset))
        try writer.writeUInt16LE(count: pathBytes.count, of: "TREE_CONNECT path")
        writer.writeBytes(pathBytes)
        return writer.bytes
    }

    private static func treeConnectPath(_ path: String) throws -> String {
        guard SMBPathSeparator.hasLeadingSeparators(path, kind: .backslash, count: 2) else { return path }
        let parts = SMBPathSeparator.split(path, kind: .backslash, omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0].isEmpty, parts[1].isEmpty else {
            throw SMBCodecError.invalidValue("TREE_CONNECT path must be \\\\host\\share")
        }
        return "\\\\\(parts[2])\\\(try SMBShareName(parts[3]).rawValue)"
    }

    static func decodeResponse(_ bytes: [UInt8]) throws -> SMBTreeConnectResult {
        let header = try SMB2Header.decode(bytes)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "TREE_CONNECT")
        // An async-form success (treeId decodes as 0) cannot yield a usable tree: 0 is
        // not a valid TreeId and silently accepting it would poison every later request
        // on this tree (issues/078 review L4).
        guard header.treeId != 0 else {
            throw SMBCodecError.invalidValue("TREE_CONNECT response carries no usable TreeId")
        }
        var reader = SMBByteReader(bytes: Array(bytes.dropFirst(SMB2Header.encodedSize)))
        guard try reader.readUInt16LE() == 16 else {
            throw SMBCodecError.invalidValue("invalid TREE_CONNECT response structure size")
        }
        let shareType = try reader.readUInt8()
        try reader.skip(count: 1)
        let shareFlags = try reader.readUInt32LE()
        let capabilities = try reader.readUInt32LE()
        let maximalAccess = try reader.readUInt32LE()
        return SMBTreeConnectResult(
            treeId: header.treeId,
            shareType: shareType,
            shareFlags: shareFlags,
            capabilities: capabilities,
            maximalAccess: maximalAccess
        )
    }
}

enum SMB2Create {
    private static let fixedPartSize = 56
    private static let nameOffset = SMB2Header.encodedSize + fixedPartSize
    private static let responseFileIdOffset = SMB2Header.encodedSize + 64

    static func encodeRequest(messageId: UInt64, sessionId: UInt64, treeId: UInt32, path: String, directory: Bool) throws -> [UInt8] {
        try encodeRequest(
            messageId: messageId,
            sessionId: sessionId,
            treeId: treeId,
            request: SMB2CreateRequest.read(path: path, directory: directory)
        )
    }

    static func encodeRequest(messageId: UInt64, sessionId: UInt64, treeId: UInt32, request: SMB2CreateRequest) throws -> [UInt8] {
        let header = try SMB2Header(command: SMB2Commands.create, messageId: messageId, treeId: treeId, sessionId: sessionId).encode()
        let nameBytes = NTLM.utf16le(try relativeCreateName(request.path))
        var writer = SMBByteWriter()
        writer.writeBytes(header)
        writer.writeUInt16LE(57)
        writer.writeUInt8(0)
        writer.writeUInt8(0)
        writer.writeUInt32LE(0x0000_0002)
        writer.writeUInt64LE(0)
        writer.writeUInt64LE(0)
        writer.writeUInt32LE(request.desiredAccess)
        writer.writeUInt32LE(0)
        writer.writeUInt32LE(request.shareAccess)
        writer.writeUInt32LE(request.createDisposition)
        writer.writeUInt32LE(request.createOptions)
        writer.writeUInt16LE(UInt16(nameOffset))
        try writer.writeUInt16LE(count: nameBytes.count, of: "CREATE name")
        writer.writeUInt32LE(0)
        writer.writeUInt32LE(0)
        writer.writeBytes(nameBytes.isEmpty ? [0] : nameBytes)
        return writer.bytes
    }

    private static func relativeCreateName(_ path: String) throws -> String {
        try SMBPath.normalize(path)
    }

    /// CreateAction (MS-SMB2 2.2.14) when the CREATE made a new file (FILE_SUPERSEDED 0 / FILE_OPENED 1 / FILE_CREATED 2 / FILE_OVERWRITTEN 3).
    static let createActionCreated: UInt32 = 2

    /// The CREATE response (MS-SMB2 2.2.14) carries, from byte 8, the same times, sizes and attributes as
    /// FILE_NETWORK_OPEN_INFORMATION. The stat has no reparse tag: the response does not carry one.
    static func decodeOpenedFile(_ bytes: [UInt8]) throws -> (fileId: [UInt8], createAction: UInt32, stat: SMBFileStat) {
        let header = try SMB2Header.decode(bytes)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "CREATE")
        let offset = responseFileIdOffset
        guard bytes.count >= offset + 16 else { throw SMBCodecError.truncated }
        return (
            Array(bytes[offset..<offset + 16]),
            readUInt32LE(bytes, at: SMB2Header.encodedSize + 4),
            SMB2QueryInfo.networkOpenStat(bytes, at: SMB2Header.encodedSize + 8)
        )
    }
}

struct SMB2CreateRequest {
    var path: String
    var desiredAccess: UInt32
    var shareAccess: UInt32 = 0x0000_0007
    var createDisposition: UInt32
    var createOptions: UInt32

    static func read(path: String, directory: Bool) -> SMB2CreateRequest {
        SMB2CreateRequest(
            path: path,
            desiredAccess: directory ? 0x0000_0089 : 0x0000_0081,
            createDisposition: 0x0000_0001,
            createOptions: directory ? 0x0000_0001 : 0x0000_0040
        )
    }

    static func readMetadata(path: String, directory: Bool) -> SMB2CreateRequest {
        SMB2CreateRequest(
            path: path,
            desiredAccess: directory ? 0x0000_0089 : 0x0000_0081,
            createDisposition: 0x0000_0001,
            // Query the directory entry itself rather than following a reparse target.
            createOptions: (directory ? 0x0000_0001 : 0x0000_0040) | 0x0020_0000
        )
    }

    static func changeNotify(path: String) -> SMB2CreateRequest {
        SMB2CreateRequest(
            path: path,
            desiredAccess: 0x0000_0001,
            createDisposition: 0x0000_0001,
            createOptions: 0x0000_0001
        )
    }

    static func byteRangeLock(path: String) -> SMB2CreateRequest {
        // Byte-range locks require an open with read or write data access (MS-SMB2 §3.3.5.14).
        SMB2CreateRequest(
            path: path,
            desiredAccess: 0x0000_0001 | 0x0000_0002 | 0x0000_0080,
            createDisposition: 0x0000_0001,
            createOptions: 0x0000_0040
        )
    }

    static func makeDirectory(path: String) -> SMB2CreateRequest {
        SMB2CreateRequest(
            path: path,
            desiredAccess: 0x0000_0001 | 0x0000_0004 | 0x0000_0080,
            createDisposition: 0x0000_0002,
            createOptions: 0x0000_0001
        )
    }

    static func upload(path: String, overwrite: Bool) -> SMB2CreateRequest {
        SMB2CreateRequest(
            path: path,
            desiredAccess: 0x0000_0002 | 0x0000_0080,
            createDisposition: overwrite ? 0x0000_0005 : 0x0000_0002,
            createOptions: 0x0000_0040
        )
    }

    /// The temporary file of an `atomicReplace` upload (issue 192). FILE_CREATE never opens someone else's file, and DELETE lets the
    /// same handle rename it over the destination: opening it again by path would let another client swap the file in between.
    static func uploadTemporary(path: String) -> SMB2CreateRequest {
        SMB2CreateRequest(
            path: path,
            desiredAccess: 0x0000_0002 | 0x0000_0080 | 0x0001_0000,
            createDisposition: 0x0000_0002,
            createOptions: 0x0000_0040
        )
    }

    /// Opens a destination that a failed upload created, to check it is still that file before deleting it (issue 192).
    /// Unlike ``delete(path:directory:)`` it sets no delete-on-close: the delete comes from SET_INFO only after the check.
    /// FILE_OPEN_REPARSE_POINT keeps a link put in its place from sending the delete to the link's target.
    static func deleteAfterCheck(path: String) -> SMB2CreateRequest {
        SMB2CreateRequest(
            path: path,
            desiredAccess: 0x0001_0000 | 0x0000_0080,
            createDisposition: 0x0000_0001,
            createOptions: 0x0000_0040 | 0x0020_0000
        )
    }

    /// Open an existing file with read+write data access for the sparse FSCTLs that write
    /// (SET_SPARSE / SET_ZERO_DATA). QUERY_ALLOCATED_RANGES only reads and opens with `.read`.
    static func sparse(path: String) -> SMB2CreateRequest {
        SMB2CreateRequest(
            path: path,
            desiredAccess: 0x0000_0001 | 0x0000_0002 | 0x0000_0080,
            createDisposition: 0x0000_0001,
            createOptions: 0x0000_0040
        )
    }

    static func uploadResume(path: String) -> SMB2CreateRequest {
        SMB2CreateRequest(
            path: path,
            // Resume validation reads the existing prefix through this same handle before writing.
            // Keeping validation and writes on one open also prevents a path replacement race.
            desiredAccess: 0x0000_0001 | 0x0000_0002 | 0x0000_0080,
            createDisposition: 0x0000_0001,
            createOptions: 0x0000_0040
        )
    }

    static func delete(path: String, directory: Bool) -> SMB2CreateRequest {
        SMB2CreateRequest(
            path: path,
            desiredAccess: 0x0001_0000,
            createDisposition: 0x0000_0001,
            createOptions: (directory ? 0x0000_0001 : 0x0000_0040) | 0x0000_1000
        )
    }

    static func deleteReparsePoint(path: String, directory: Bool) -> SMB2CreateRequest {
        SMB2CreateRequest(
            path: path,
            desiredAccess: 0x0001_0000,
            createDisposition: 0x0000_0001,
            // FILE_OPEN_REPARSE_POINT prevents deletion from following the target.
            createOptions: (directory ? 0x0000_0001 : 0x0000_0040) | 0x0000_1000 | 0x0020_0000
        )
    }

    static func rename(path: String) -> SMB2CreateRequest {
        SMB2CreateRequest(
            path: path,
            desiredAccess: 0x0001_0000 | 0x0000_0080,
            createDisposition: 0x0000_0001,
            createOptions: 0
        )
    }

    static func metadata(path: String, directory: Bool) -> SMB2CreateRequest {
        SMB2CreateRequest(
            path: path,
            desiredAccess: 0x0000_0100 | 0x0000_0080,
            createDisposition: 0x0000_0001,
            createOptions: directory ? 0x0000_0001 : 0x0000_0040
        )
    }

    static func reparsePoint(path: String) -> SMB2CreateRequest {
        SMB2CreateRequest(
            path: path,
            desiredAccess: 0x0000_0080,
            createDisposition: 0x0000_0001,
            createOptions: 0x0000_0020 | 0x0020_0000
        )
    }

    static func setReparsePoint(path: String) -> SMB2CreateRequest {
        SMB2CreateRequest(
            path: path,
            desiredAccess: 0x0000_0100,
            createDisposition: 0x0000_0001,
            createOptions: 0x0000_0040 | 0x0020_0000
        )
    }

    static func querySecurity(path: String) -> SMB2CreateRequest {
        SMB2CreateRequest(
            path: path,
            desiredAccess: 0x0002_0000,
            createDisposition: 0x0000_0001,
            createOptions: 0
        )
    }

    /// `additionalInformation` is ``SMB2SetInfo/securityAdditionalInformation(ownerSID:groupSID:dacl:)``: the open asks
    /// for WRITE_DAC only to write the DACL and WRITE_OWNER only to write the owner or group.
    static func setSecurity(path: String, additionalInformation: UInt32) -> SMB2CreateRequest {
        let writesDACL = additionalInformation & SMB2SecurityInformation.dacl != 0
        let writesOwnerOrGroup = additionalInformation & (SMB2SecurityInformation.owner | SMB2SecurityInformation.group) != 0
        return SMB2CreateRequest(
            path: path,
            desiredAccess: (writesDACL ? 0x0004_0000 : 0) | (writesOwnerOrGroup ? 0x0008_0000 : 0),
            createDisposition: 0x0000_0001,
            createOptions: 0
        )
    }

    static func namedPipe(path: String) -> SMB2CreateRequest {
        SMB2CreateRequest(
            path: path,
            desiredAccess: 0x8000_0000 | 0x4000_0000,
            createDisposition: 0x0000_0001,
            createOptions: 0
        )
    }
}

/// The security InfoType of QUERY_INFO / SET_INFO and the AdditionalInformation bits that pick the parts of the
/// security descriptor (MS-SMB2 2.2.37 / 2.2.39).
enum SMB2SecurityInformation {
    static let infoType: UInt8 = 0x03
    static let owner: UInt32 = 0x0000_0001
    static let group: UInt32 = 0x0000_0002
    static let dacl: UInt32 = 0x0000_0004
}

enum SMB2QueryInfo {
    static let infoTypeFile: UInt8 = 0x01
    static let infoTypeFilesystem: UInt8 = 0x02
    static let fileNetworkOpenInformation: UInt8 = 34
    static let fileInternalInformation: UInt8 = 6
    static let fileAttributeTagInformation: UInt8 = 35
    static let fileFsVolumeInformation: UInt8 = 1
    static let fileFsAttributeInformation: UInt8 = 5
    static let fileFsFullSizeInformation: UInt8 = 7
    private static let fixedPartSize = 40
    private static let bufferOffset = SMB2Header.encodedSize + fixedPartSize
    static let defaultOutputBufferLength: UInt32 = 65_536

    static func encodeRequest(
        messageId: UInt64,
        sessionId: UInt64,
        treeId: UInt32,
        fileId: [UInt8],
        infoType: UInt8 = infoTypeFile,
        fileInfoClass: UInt8 = fileNetworkOpenInformation,
        outputBufferLength: UInt32 = defaultOutputBufferLength,
        additionalInformation: UInt32 = 0
    ) throws -> [UInt8] {
        guard fileId.count == 16 else { throw SMBCodecError.invalidValue("SMB FileId must be 16 bytes") }
        let header = try SMB2Header(command: SMB2Commands.queryInfo, messageId: messageId, treeId: treeId, sessionId: sessionId).encode()
        var writer = SMBByteWriter()
        writer.writeBytes(header)
        writer.writeUInt16LE(41)
        writer.writeUInt8(infoType)
        writer.writeUInt8(fileInfoClass)
        writer.writeUInt32LE(outputBufferLength)
        writer.writeUInt16LE(UInt16(bufferOffset))
        writer.writeUInt16LE(0)
        writer.writeUInt32LE(0)
        writer.writeUInt32LE(additionalInformation)
        writer.writeUInt32LE(0)
        writer.writeBytes(fileId)
        // MS-SMB2 QUERY_INFO has a variable Buffer[] field; Samba accepts a one byte pad when InputBufferLength is 0.
        writer.writeUInt8(0)
        return writer.bytes
    }

    static func decodeNetworkOpenInformation(_ bytes: [UInt8]) throws -> SMBFileStat {
        let data = try decodeOutputBuffer(bytes)
        guard data.count >= 56 else { throw SMBCodecError.truncated }
        return networkOpenStat(data, at: 0)
    }

    /// FILE_NETWORK_OPEN_INFORMATION (MS-FSCC 2.4.65) from `base`: CreationTime 0 / LastAccessTime 8 / LastWriteTime 16 /
    /// ChangeTime 24 / AllocationSize 32 / EndOfFile 40 / FileAttributes 48. The caller checks that 52 bytes are there.
    /// 旧実装は LastAccess/LastWrite/ChangeTime を 8 byte ずらして読み、FileAttributes を Reserved (offset 52) から
    /// 読んでいたため isDirectory が常に false だった (size = EndOfFile 40 だけ偶然正しい)。
    static func networkOpenStat(_ data: [UInt8], at base: Int) -> SMBFileStat {
        let creationTime = readUInt64LE(data, at: base)
        let lastAccessTime = readUInt64LE(data, at: base + 8)
        let lastWriteTime = readUInt64LE(data, at: base + 16)
        let changeTime = readUInt64LE(data, at: base + 24)
        let allocationSize = readUInt64LE(data, at: base + 32)
        let endOfFile = readUInt64LE(data, at: base + 40)
        let attributes = readUInt32LE(data, at: base + 48)
        return SMBFileStat(
            size: endOfFile,
            modifiedTime: filetimeToDate(lastWriteTime),
            isDirectory: (attributes & SMBFileAttributes.directory) != 0,
            attributes: attributes,
            allocationSize: allocationSize,
            creationTime: filetimeToDate(creationTime),
            lastAccessTime: filetimeToDate(lastAccessTime),
            changeTime: filetimeToDate(changeTime)
        )
    }

    static func decodeAttributeTagInformation(_ bytes: [UInt8]) throws -> (attributes: UInt32, reparseTag: UInt32) {
        let data = try decodeOutputBuffer(bytes)
        guard data.count >= 8 else { throw SMBCodecError.truncated }
        return (
            attributes: readUInt32LE(data, at: 0),
            reparseTag: readUInt32LE(data, at: 4)
        )
    }

    /// FILE_INTERNAL_INFORMATION (MS-FSCC 2.4.26): the 8-byte IndexNumber. Some servers return 0, which identifies nothing.
    static func decodeInternalInformation(_ bytes: [UInt8]) throws -> UInt64 {
        let data = try decodeOutputBuffer(bytes)
        guard data.count >= 8 else { throw SMBCodecError.truncated }
        return readUInt64LE(data, at: 0)
    }

    static func decodeFullSizeInformation(_ bytes: [UInt8]) throws -> (totalBytes: UInt64, availableBytes: UInt64) {
        let data = try decodeOutputBuffer(bytes)
        guard data.count >= 32 else { throw SMBCodecError.truncated }
        let totalAllocationUnits = readUInt64LE(data, at: 0)
        let callerAvailableAllocationUnits = readUInt64LE(data, at: 8)
        let sectorsPerAllocationUnit = UInt64(readUInt32LE(data, at: 24))
        let bytesPerSector = UInt64(readUInt32LE(data, at: 28))
        let bytesPerAllocationUnit = sectorsPerAllocationUnit * bytesPerSector
        return (
            totalBytes: try byteCount(units: totalAllocationUnits, bytesPerUnit: bytesPerAllocationUnit, field: "TotalAllocationUnits"),
            availableBytes: try byteCount(
                units: callerAvailableAllocationUnits,
                bytesPerUnit: bytesPerAllocationUnit,
                field: "CallerAvailableAllocationUnits"
            )
        )
    }

    /// The unit counts come from the server, and `*` traps on overflow: a server (or, on a session
    /// without keys, anyone who can rewrite the response) could crash the client (issue 166).
    /// An overflowing size is refused rather than clamped, so a wrong capacity is never shown as real.
    /// The counts are signed 64-bit fields (LARGE_INTEGER in MS-FSCC FileFsFullSizeInformation): a count with the top
    /// bit set is negative, and is refused for the same reason even when the product fits.
    private static func byteCount(units: UInt64, bytesPerUnit: UInt64, field: String) throws -> UInt64 {
        guard units <= UInt64(Int64.max) else {
            throw SMBCodecError.invalidValue("FILE_FS_FULL_SIZE_INFORMATION \(field) is negative")
        }
        let (bytes, overflow) = units.multipliedReportingOverflow(by: bytesPerUnit)
        guard !overflow else {
            throw SMBCodecError.invalidValue("FILE_FS_FULL_SIZE_INFORMATION \(field) x bytes per allocation unit exceeds UInt64")
        }
        return bytes
    }

    static func decodeAttributeInformation(_ bytes: [UInt8]) throws -> (filesystemName: String, maxComponentLength: UInt32, filesystemAttributes: UInt32) {
        let data = try decodeOutputBuffer(bytes)
        guard data.count >= 12 else { throw SMBCodecError.truncated }
        let attributes = readUInt32LE(data, at: 0)
        let maxComponentLength = readUInt32LE(data, at: 4)
        let nameLength = Int(readUInt32LE(data, at: 8))
        guard data.count >= 12 + nameLength else { throw SMBCodecError.truncated }
        return (
            filesystemName: try decodeEvenLengthUTF16LE(Array(data[12..<12 + nameLength])),
            maxComponentLength: maxComponentLength,
            filesystemAttributes: attributes
        )
    }

    static func decodeVolumeInformation(_ bytes: [UInt8]) throws -> (volumeLabel: String, volumeSerialNumber: UInt32) {
        let data = try decodeOutputBuffer(bytes)
        guard data.count >= 18 else { throw SMBCodecError.truncated }
        let serialNumber = readUInt32LE(data, at: 8)
        let labelLength = Int(readUInt32LE(data, at: 12))
        guard data.count >= 18 + labelLength else { throw SMBCodecError.truncated }
        return (
            volumeLabel: try decodeEvenLengthUTF16LE(Array(data[18..<18 + labelLength])),
            volumeSerialNumber: serialNumber
        )
    }

    static func decodeSecurityInfo(_ bytes: [UInt8]) throws -> SMBSecurityInfo {
        try decodeSecurityDescriptor(decodeOutputBuffer(bytes))
    }

    static func decodeSecurityDescriptor(_ data: [UInt8]) throws -> SMBSecurityInfo {
        try decodeSecurityDescriptor(data, onACLReserveCapacity: nil)
    }

    static func decodeSecurityDescriptorForTesting(
        _ data: [UInt8],
        onACLReserveCapacity: @escaping (Int) -> Void
    ) throws -> SMBSecurityInfo {
        try decodeSecurityDescriptor(data, onACLReserveCapacity: onACLReserveCapacity)
    }

    private static func decodeSecurityDescriptor(
        _ data: [UInt8],
        onACLReserveCapacity: ((Int) -> Void)?
    ) throws -> SMBSecurityInfo {
        guard data.count >= 20 else { throw SMBCodecError.truncated }
        guard data[0] == 1 else {
            throw SMBCodecError.invalidValue("unsupported SECURITY_DESCRIPTOR revision")
        }
        let control = readUInt16LE(data, at: 2)
        let ownerOffset = Int(readUInt32LE(data, at: 4))
        let groupOffset = Int(readUInt32LE(data, at: 8))
        let daclOffset = Int(readUInt32LE(data, at: 16))
        return SMBSecurityInfo(
            ownerSID: ownerOffset == 0 ? nil : try decodeSID(data, at: ownerOffset, limit: data.count),
            groupSID: groupOffset == 0 ? nil : try decodeSID(data, at: groupOffset, limit: data.count),
            dacl: daclOffset == 0 ? nil : try decodeACL(
                data,
                at: daclOffset,
                onReserveCapacity: onACLReserveCapacity
            ),
            controlFlags: control
        )
    }

    private static func decodeOutputBuffer(_ bytes: [UInt8]) throws -> [UInt8] {
        var reader = SMBByteReader(bytes: Array(bytes.dropFirst(SMB2Header.encodedSize)))
        guard try reader.readUInt16LE() == 9 else {
            throw SMBCodecError.invalidValue("invalid QUERY_INFO response structure size")
        }
        let rawOffset = UInt64(try reader.readUInt16LE())
        let rawLength = UInt64(try reader.readUInt32LE())
        guard rawOffset + rawLength <= UInt64(bytes.count) else { throw SMBCodecError.truncated }
        let offset = Int(rawOffset)
        let length = Int(rawLength)
        return Array(bytes[offset..<offset + length])
    }

    private static func decodeACL(
        _ data: [UInt8],
        at offset: Int,
        onReserveCapacity: ((Int) -> Void)?
    ) throws -> [SMBAccessControlEntry] {
        guard offset >= 0, offset + 8 <= data.count else { throw SMBCodecError.truncated }
        let aclSize = Int(readUInt16LE(data, at: offset + 2))
        let aceCount = Int(readUInt16LE(data, at: offset + 4))
        guard aclSize >= 8, offset + aclSize <= data.count else { throw SMBCodecError.truncated }
        let aclEnd = offset + aclSize
        var cursor = offset + 8
        var entries: [SMBAccessControlEntry] = []
        let reserveCount = min(aceCount, (aclSize - 8) / 4)
        entries.reserveCapacity(reserveCount)
        onReserveCapacity?(entries.capacity)
        for _ in 0..<aceCount {
            guard cursor + 4 <= aclEnd else { throw SMBCodecError.truncated }
            let type = data[cursor]
            let flags = data[cursor + 1]
            let aceSize = Int(readUInt16LE(data, at: cursor + 2))
            guard aceSize >= 4, cursor + aceSize <= aclEnd else { throw SMBCodecError.truncated }
            let aceEnd = cursor + aceSize
            let accessMask = aceSize >= 8 ? readUInt32LE(data, at: cursor + 4) : 0
            let trusteeSID: String?
            if type == 0 || type == 1, cursor + 8 < aceEnd {
                trusteeSID = try decodeSID(data, at: cursor + 8, limit: aceEnd)
            } else {
                // ⓥ Object/callback ACE layouts can carry object GUID fields before a SID; keep
                // the mask when present and skip by AceSize instead of guessing the trustee offset.
                trusteeSID = nil
            }
            entries.append(SMBAccessControlEntry(type: type, flags: flags, accessMask: accessMask, trusteeSID: trusteeSID))
            cursor = aceEnd
        }
        return entries
    }

    private static func decodeSID(_ data: [UInt8], at offset: Int, limit: Int) throws -> String {
        guard offset >= 0, offset + 8 <= limit, limit <= data.count else { throw SMBCodecError.truncated }
        guard data[offset] == 1 else {
            throw SMBCodecError.invalidValue("unsupported SID revision")
        }
        let subAuthorityCount = Int(data[offset + 1])
        let sidLength = 8 + subAuthorityCount * 4
        guard offset + sidLength <= limit else { throw SMBCodecError.truncated }
        var authority: UInt64 = 0
        for byte in data[(offset + 2)..<(offset + 8)] {
            authority = (authority << 8) | UInt64(byte)
        }
        var parts = ["S", "1", "\(authority)"]
        for index in 0..<subAuthorityCount {
            parts.append("\(readUInt32LE(data, at: offset + 8 + index * 4))")
        }
        return parts.joined(separator: "-")
    }
}

enum SMB2Read {
    static func encodeRequest(
        messageId: UInt64,
        sessionId: UInt64,
        treeId: UInt32,
        fileId: [UInt8],
        offset: UInt64,
        length: UInt32
    ) throws -> [UInt8] {
        guard fileId.count == 16 else { throw SMBCodecError.invalidValue("SMB FileId must be 16 bytes") }
        let creditCharge = SMB2Credit.charge(forPayloadLength: UInt64(length))
        let header = try SMB2Header(
            creditCharge: creditCharge,
            command: SMB2Commands.read,
            credits: creditCharge,
            messageId: messageId,
            treeId: treeId,
            sessionId: sessionId
        ).encode()
        var writer = SMBByteWriter()
        writer.writeBytes(header)
        writer.writeUInt16LE(49)
        // MS-SMB2 READ Padding is reserved; 0x50 is the conventional SMB2 header + fixed prefix offset used by clients.
        writer.writeUInt8(0x50)
        writer.writeUInt8(0)
        writer.writeUInt32LE(length)
        writer.writeUInt64LE(offset)
        writer.writeBytes(fileId)
        writer.writeUInt32LE(0)
        writer.writeUInt32LE(0)
        writer.writeUInt32LE(0)
        writer.writeUInt16LE(0)
        writer.writeUInt16LE(0)
        // MS-SMB2 READ has a variable Buffer[] field; keep one byte pad for Samba compatibility.
        writer.writeUInt8(0)
        return writer.bytes
    }

    /// What a READ of `requestedLength` bytes got; nothing when it started at the end of the file.
    static func data(in response: [UInt8], requestedLength: UInt32) throws -> [UInt8] {
        let status = try SMB2Header.decode(response).status
        if status == SMB2Status.endOfFile { return [] }
        try SMBErrorMapper.throwIfFailure(status: status, operation: "READ")
        let data = try decodeResponse(response)
        guard data.count <= Int(requestedLength) else {
            throw SMBCodecError.invalidValue("SMB read returned more data than requested")
        }
        return data
    }

    static func decodeResponse(_ bytes: [UInt8]) throws -> [UInt8] {
        Array(bytes[try payloadRange(bytes)])
    }

    static func responsePayloadLength(_ bytes: [UInt8]) throws -> Int {
        try payloadRange(bytes).count
    }

    private static func payloadRange(_ bytes: [UInt8]) throws -> Range<Int> {
        let bodyOffset = SMB2Header.encodedSize
        guard bytes.count >= bodyOffset + 2 else { throw SMBCodecError.truncated }
        guard readUInt16LE(bytes, at: bodyOffset) == 17 else {
            throw SMBCodecError.invalidValue("invalid READ response structure size")
        }
        guard bytes.count >= bodyOffset + 4 else { throw SMBCodecError.truncated }
        let dataOffset = UInt64(bytes[bodyOffset + 2])
        guard bytes.count >= bodyOffset + 8 else { throw SMBCodecError.truncated }
        let dataLength = UInt64(readUInt32LE(bytes, at: bodyOffset + 4))
        guard dataOffset + dataLength <= UInt64(bytes.count) else { throw SMBCodecError.truncated }
        return Int(dataOffset)..<Int(dataOffset + dataLength)
    }
}

enum SMB2Write {
    private static let fixedPartSize = 48
    private static let dataOffset = SMB2Header.encodedSize + fixedPartSize

    static func encodeRequest(
        messageId: UInt64,
        sessionId: UInt64,
        treeId: UInt32,
        fileId: [UInt8],
        offset: UInt64,
        data: [UInt8]
    ) throws -> [UInt8] {
        guard fileId.count == 16 else { throw SMBCodecError.invalidValue("SMB FileId must be 16 bytes") }
        let creditCharge = SMB2Credit.charge(forPayloadLength: data.count)
        let header = try SMB2Header(
            creditCharge: creditCharge,
            command: SMB2Commands.write,
            credits: creditCharge,
            messageId: messageId,
            treeId: treeId,
            sessionId: sessionId
        ).encode()
        // A WRITE packet carries the caller's payload. Reserve its exact wire size so
        // appending each 64 KiB chunk does not grow and copy the backing buffer.
        var writer = SMBByteWriter(capacity: dataOffset + max(1, data.count))
        writer.writeBytes(header)
        writer.writeUInt16LE(49)
        writer.writeUInt16LE(UInt16(dataOffset))
        writer.writeUInt32LE(UInt32(data.count))
        writer.writeUInt64LE(offset)
        writer.writeBytes(fileId)
        writer.writeUInt32LE(0)
        writer.writeUInt32LE(0)
        writer.writeUInt16LE(0)
        writer.writeUInt16LE(0)
        writer.writeUInt32LE(0)
        writer.writeBytes(data.isEmpty ? [0] : data)
        return writer.bytes
    }

    static func decodeResponseCount(_ bytes: [UInt8]) throws -> UInt32 {
        let header = try SMB2Header.decode(bytes)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "WRITE")
        var reader = SMBByteReader(bytes: Array(bytes.dropFirst(SMB2Header.encodedSize)))
        guard try reader.readUInt16LE() == 17 else {
            throw SMBCodecError.invalidValue("invalid WRITE response structure size")
        }
        try reader.skip(count: 2)
        return try reader.readUInt32LE()
    }
}

struct SMB2ValidateNegotiateInfoResponse: Equatable, Sendable {
    let capabilities: UInt32
    let serverGuid: UUID
    let securityMode: UInt16
    let dialect: UInt16
}

enum SMB2ValidateNegotiateInfo {
    static let ctlCode: UInt32 = 0x0014_0204
    static let fileId = Array(repeating: UInt8(0xff), count: 16)
    static let responseSize = 24
    private static let responseBufferOffset = SMB2Header.encodedSize + 48

    static func encodeInput(snapshot: SMBNegotiateRequestSnapshot) throws -> [UInt8] {
        var writer = SMBByteWriter()
        writer.writeUInt32LE(snapshot.capabilities)
        writer.writeBytes(snapshot.clientGuid)
        writer.writeUInt16LE(snapshot.securityMode)
        try writer.writeUInt16LE(count: snapshot.dialects.count, of: "VALIDATE_NEGOTIATE_INFO dialect list")
        for dialect in snapshot.dialects {
            writer.writeUInt16LE(dialect)
        }
        return writer.bytes
    }

    static func encodeRequest(
        messageId: UInt64,
        sessionId: UInt64,
        treeId: UInt32,
        snapshot: SMBNegotiateRequestSnapshot
    ) throws -> [UInt8] {
        // OutputOffset points at the input buffer, as Windows sends it; the generic IOCTL sends 0. Whether servers need
        // it is unmeasured (this Mac runs no smoke): send 0 here only after a container Samba smoke and a Windows check
        // (issue 295 F).
        try SMB2Ioctl.encodeRequest(
            messageId: messageId,
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            ctlCode: ctlCode,
            input: encodeInput(snapshot: snapshot),
            maxOutputResponse: UInt32(responseSize),
            outputOffset: UInt32(SMB2Ioctl.requestBufferOffset)
        )
    }

    static func decodeResponse(_ bytes: [UInt8]) throws -> SMB2ValidateNegotiateInfoResponse {
        let header = try SMB2Header.decode(bytes)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "VALIDATE_NEGOTIATE_INFO")
        var reader = SMBByteReader(bytes: Array(bytes.dropFirst(SMB2Header.encodedSize)))
        guard try reader.readUInt16LE() == 49 else {
            throw SMBCodecError.invalidValue("invalid VALIDATE_NEGOTIATE_INFO IOCTL response structure size")
        }
        try reader.skip(count: 2)
        guard try reader.readUInt32LE() == ctlCode else {
            throw SMBCodecError.invalidValue("invalid VALIDATE_NEGOTIATE_INFO response control code")
        }
        guard try reader.readBytes(count: 16) == fileId else {
            throw SMBCodecError.invalidValue("invalid VALIDATE_NEGOTIATE_INFO response FileId")
        }
        _ = try reader.readUInt32LE()
        _ = try reader.readUInt32LE()
        let outputOffset = UInt64(try reader.readUInt32LE())
        let outputCount = UInt64(try reader.readUInt32LE())
        guard try reader.readUInt32LE() == 0 else {
            throw SMBCodecError.invalidValue("invalid VALIDATE_NEGOTIATE_INFO response flags")
        }
        _ = try reader.readUInt32LE()
        guard outputOffset >= UInt64(responseBufferOffset),
              outputOffset + outputCount <= UInt64(bytes.count),
              outputCount >= UInt64(responseSize)
        else {
            throw SMBCodecError.invalidValue("invalid VALIDATE_NEGOTIATE_INFO response output range")
        }
        let start = Int(outputOffset)
        var outputReader = SMBByteReader(bytes: Array(bytes[start..<(start + responseSize)]))
        let capabilities = try outputReader.readUInt32LE()
        let serverGuid = try UUID(smbWireBytes: outputReader.readBytes(count: 16))
        let securityMode = try outputReader.readUInt16LE()
        let dialect = try outputReader.readUInt16LE()
        return SMB2ValidateNegotiateInfoResponse(
            capabilities: capabilities,
            serverGuid: serverGuid,
            securityMode: securityMode,
            dialect: dialect
        )
    }
}

enum SMB2Ioctl {
    static let fsctlPipeTransceive: UInt32 = 0x0011_c017
    static let fsctlDfsGetReferrals: UInt32 = 0x0006_0194
    static let fsctlGetReparsePoint: UInt32 = 0x0009_00a8
    static let fsctlSetReparsePoint: UInt32 = 0x0009_00a4
    static let fsctlSrvRequestResumeKey: UInt32 = 0x0014_0078
    static let fsctlSrvCopychunkWrite: UInt32 = 0x0014_80f2
    static let fsctlSetSparse: UInt32 = 0x0009_00c4
    static let fsctlSetZeroData: UInt32 = 0x0009_80c8
    static let fsctlQueryAllocatedRanges: UInt32 = 0x0009_40cf

    private static let fixedPartSize = 56
    static let requestBufferOffset = SMB2Header.encodedSize + fixedPartSize
    private static let isFsctl: UInt32 = 0x0000_0001

    static func encodeRequest(
        messageId: UInt64,
        sessionId: UInt64,
        treeId: UInt32,
        fileId: [UInt8],
        ctlCode: UInt32,
        input: [UInt8],
        maxOutputResponse: UInt32,
        outputOffset: UInt32 = 0
    ) throws -> [UInt8] {
        guard fileId.count == 16 else { throw SMBCodecError.invalidValue("SMB FileId must be 16 bytes") }
        let header = try SMB2Header(command: SMB2Commands.ioctl, messageId: messageId, treeId: treeId, sessionId: sessionId).encode()
        var writer = SMBByteWriter()
        writer.writeBytes(header)
        writer.writeUInt16LE(57)
        writer.writeUInt16LE(0)
        writer.writeUInt32LE(ctlCode)
        writer.writeBytes(fileId)
        writer.writeUInt32LE(UInt32(requestBufferOffset))
        writer.writeUInt32LE(UInt32(input.count))
        writer.writeUInt32LE(0)
        writer.writeUInt32LE(outputOffset)
        writer.writeUInt32LE(0)
        writer.writeUInt32LE(maxOutputResponse)
        writer.writeUInt32LE(isFsctl)
        writer.writeUInt32LE(0)
        writer.writeBytes(input.isEmpty ? [0] : input)
        return writer.bytes
    }

    static func decodeResponse(_ bytes: [UInt8]) throws -> [UInt8] {
        let response = try decodeResponseWithStatus(bytes, allowedStatuses: [SMB2Status.success])
        return response.output
    }

    static func decodeResponseWithStatus(_ bytes: [UInt8], allowedStatuses: Set<UInt32>) throws -> SMB2IoctlResponse {
        let header = try SMB2Header.decode(bytes)
        if !allowedStatuses.contains(header.status) {
            try SMBErrorMapper.throwIfFailure(status: header.status, operation: "IOCTL")
        }
        var reader = SMBByteReader(bytes: Array(bytes.dropFirst(SMB2Header.encodedSize)))
        let structureSize = try reader.readUInt16LE()
        // An SMB2 ERROR response (StructureSize 9) carries no IOCTL output buffer. Servers
        // return it for non-success statuses the caller explicitly allows — e.g.
        // STATUS_INVALID_DEVICE_REQUEST when server-side copychunk is unsupported, which the
        // copy path uses to fall back to client-side READ/WRITE. Surface status, empty output.
        if structureSize == 9 && header.status != SMB2Status.success {
            return SMB2IoctlResponse(status: header.status, output: [])
        }
        guard structureSize == 49 else {
            throw SMBCodecError.invalidValue("invalid IOCTL response structure size")
        }
        try reader.skip(count: 2)
        _ = try reader.readUInt32LE()
        try reader.skip(count: 16)
        _ = try reader.readUInt32LE()
        _ = try reader.readUInt32LE()
        let rawOutputOffset = UInt64(try reader.readUInt32LE())
        let rawOutputCount = UInt64(try reader.readUInt32LE())
        try reader.skip(count: 8)
        guard rawOutputOffset + rawOutputCount <= UInt64(bytes.count) else {
            throw SMBCodecError.truncated
        }
        let outputOffset = Int(rawOutputOffset)
        let outputCount = Int(rawOutputCount)
        return SMB2IoctlResponse(status: header.status, output: Array(bytes[outputOffset..<outputOffset + outputCount]))
    }
}

struct SMB2IoctlResponse {
    var status: UInt32
    var output: [UInt8]
}

/// A byte range reported as allocated (non-hole) by FSCTL_QUERY_ALLOCATED_RANGES (MS-FSCC 2.3.x).
public struct SMBAllocatedRange: Equatable, Sendable {
    public let offset: UInt64
    public let length: UInt64

    public init(offset: UInt64, length: UInt64) {
        self.offset = offset
        self.length = length
    }
}

/// Joins the answers of several allocated-range queries in offset order. A range that crosses the boundary between two
/// queried windows comes back once per window (clipped or whole, depending on the server), so the first range of an answer
/// is merged into the previous one when they overlap or touch. Ranges inside one answer are kept as the server sent them.
struct SMBAllocatedRangeList {
    private(set) var ranges: [SMBAllocatedRange] = []

    mutating func append(_ answer: [SMBAllocatedRange]) {
        guard let first = answer.first else { return }
        if let previous = ranges.last, first.offset <= Self.end(of: previous) {
            let end = max(Self.end(of: previous), Self.end(of: first))
            ranges[ranges.count - 1] = SMBAllocatedRange(offset: previous.offset, length: end - previous.offset)
            ranges.append(contentsOf: answer.dropFirst())
        } else {
            ranges.append(contentsOf: answer)
        }
    }

    private static func end(of range: SMBAllocatedRange) -> UInt64 {
        let (end, overflows) = range.offset.addingReportingOverflow(range.length)
        return overflows ? UInt64.max : end
    }
}

enum SMB2SparseFile {
    /// FSCTL_SET_SPARSE input: a single SetSparse BOOLEAN (MS-FSCC 2.3.68). Empty input
    /// also sets sparse, but sending the explicit byte lets callers clear the flag too.
    static func encodeSetSparseInput(_ sparse: Bool) -> [UInt8] {
        [sparse ? 1 : 0]
    }

    /// FSCTL_SET_ZERO_DATA input: FILE_ZERO_DATA_INFORMATION { FileOffset, BeyondFinalZero }
    /// (MS-FSCC 2.3.79). Zeroes (punches a hole in) `[offset, offset+length)`.
    static func encodeSetZeroDataInput(offset: UInt64, length: UInt64) throws -> [UInt8] {
        let end = offset.addingReportingOverflow(length)
        guard !end.overflow else {
            throw SMBCodecError.invalidValue("zero-data range overflows UInt64")
        }
        var writer = SMBByteWriter()
        writer.writeUInt64LE(offset)
        writer.writeUInt64LE(end.partialValue)
        return writer.bytes
    }

    /// FSCTL_QUERY_ALLOCATED_RANGES input: FILE_ALLOCATED_RANGE_BUFFER { FileOffset, Length }
    /// describing the region to probe (MS-FSCC 2.3.64).
    static func encodeQueryAllocatedRangesInput(offset: UInt64, length: UInt64) -> [UInt8] {
        var writer = SMBByteWriter()
        writer.writeUInt64LE(offset)
        writer.writeUInt64LE(length)
        return writer.bytes
    }

    /// Decode the FILE_ALLOCATED_RANGE_BUFFER array returned by FSCTL_QUERY_ALLOCATED_RANGES.
    /// An empty output means the whole probed region is a hole (fully sparse).
    static func decodeAllocatedRanges(_ output: [UInt8]) throws -> [SMBAllocatedRange] {
        guard output.count % 16 == 0 else {
            throw SMBCodecError.invalidValue("allocated-range buffer is not a multiple of 16 bytes")
        }
        var reader = SMBByteReader(bytes: output)
        var ranges: [SMBAllocatedRange] = []
        for _ in 0..<(output.count / 16) {
            let offset = try reader.readUInt64LE()
            let length = try reader.readUInt64LE()
            ranges.append(SMBAllocatedRange(offset: offset, length: length))
        }
        return ranges
    }
}

enum SMB2ReparsePoint {
    static func encodeSymbolicLink(
        substituteName: String,
        printName: String,
        relative: Bool
    ) throws -> [UInt8] {
        let substitute = NTLM.utf16le(substituteName)
        let printable = NTLM.utf16le(printName)
        var data = SMBByteWriter()
        data.writeUInt16LE(0)
        try data.writeUInt16LE(count: substitute.count, of: "reparse substitute name")
        try data.writeUInt16LE(count: substitute.count, of: "reparse print-name offset")
        try data.writeUInt16LE(count: printable.count, of: "reparse print name")
        data.writeUInt32LE(relative ? 1 : 0)
        data.writeBytes(substitute)
        data.writeBytes(printable)

        var buffer = SMBByteWriter()
        buffer.writeUInt32LE(SMBReparseTags.symlink)
        try buffer.writeUInt16LE(count: data.bytes.count, of: "reparse data")
        buffer.writeUInt16LE(0)
        buffer.writeBytes(data.bytes)
        return buffer.bytes
    }

    static func decode(_ bytes: [UInt8]) throws -> SMBReparsePoint {
        guard bytes.count >= 8 else { throw SMBCodecError.truncated }
        let tag = readUInt32LE(bytes, at: 0)
        let dataLength = Int(readUInt16LE(bytes, at: 4))
        guard bytes.count >= 8 + dataLength else { throw SMBCodecError.truncated }
        let data = Array(bytes[8..<8 + dataLength])
        switch tag {
        case SMBReparseTags.symlink:
            return try decodeSymbolicLink(tag: tag, data: data)
        case SMBReparseTags.mountPoint:
            return try decodeMountPoint(tag: tag, data: data)
        case SMBReparseTags.lxSymlink:
            return try decodeLxSymlink(tag: tag, data: data)
        default:
            // DFS (0x8000000A) and NFS (0x80000014) reparse data are marked
            // "server-side interpretation only, not meaningful over the wire" in the
            // MS-FSCC reparse tag table, so clients must treat them as opaque. For DFS
            // links use FSCTL_DFS_GET_REFERRALS (`smbcli dfs`) to resolve targets.
            return SMBReparsePoint(tag: tag, rawData: data)
        }
    }

    private static func decodeLxSymlink(tag: UInt32, data: [UInt8]) throws -> SMBReparsePoint {
        // MS-FSCC §2.1.2.7: Version(4, MUST be 2) + UTF-8 target path.
        guard data.count >= 4 else { throw SMBCodecError.truncated }
        guard readUInt32LE(data, at: 0) == 2 else {
            throw SMBCodecError.invalidValue("unsupported LX symlink reparse data version")
        }
        let target = String(bytes: data.dropFirst(4), encoding: .utf8) ?? ""
        return SMBReparsePoint(tag: tag, substituteName: target, rawData: data)
    }

    private static func decodeSymbolicLink(tag: UInt32, data: [UInt8]) throws -> SMBReparsePoint {
        guard data.count >= 12 else { throw SMBCodecError.truncated }
        let substituteOffset = Int(readUInt16LE(data, at: 0))
        let substituteLength = Int(readUInt16LE(data, at: 2))
        let printOffset = Int(readUInt16LE(data, at: 4))
        let printLength = Int(readUInt16LE(data, at: 6))
        let flags = readUInt32LE(data, at: 8)
        let pathBuffer = Array(data.dropFirst(12))
        return SMBReparsePoint(
            tag: tag,
            substituteName: try decodePathBuffer(pathBuffer, offset: substituteOffset, length: substituteLength),
            printName: try decodePathBuffer(pathBuffer, offset: printOffset, length: printLength),
            flags: flags,
            rawData: data
        )
    }

    private static func decodeMountPoint(tag: UInt32, data: [UInt8]) throws -> SMBReparsePoint {
        guard data.count >= 8 else { throw SMBCodecError.truncated }
        let substituteOffset = Int(readUInt16LE(data, at: 0))
        let substituteLength = Int(readUInt16LE(data, at: 2))
        let printOffset = Int(readUInt16LE(data, at: 4))
        let printLength = Int(readUInt16LE(data, at: 6))
        let pathBuffer = Array(data.dropFirst(8))
        return SMBReparsePoint(
            tag: tag,
            substituteName: try decodePathBuffer(pathBuffer, offset: substituteOffset, length: substituteLength),
            printName: try decodePathBuffer(pathBuffer, offset: printOffset, length: printLength),
            rawData: data
        )
    }

    private static func decodePathBuffer(_ bytes: [UInt8], offset: Int, length: Int) throws -> String {
        guard offset >= 0, length >= 0, offset + length <= bytes.count else {
            throw SMBCodecError.truncated
        }
        return try decodeEvenLengthUTF16LE(Array(bytes[offset..<offset + length]))
    }
}

enum SMB2CopyChunk {
    static let resumeKeySize = 24
    // SRV_REQUEST_RESUME_KEY_RSP = ResumeKey(24) + ContextLength(4) + Context(variable).
    // Requesting only the 24-byte key makes the server reject the IOCTL with
    // STATUS_BUFFER_TOO_SMALL, so size the output buffer for the full structure.
    static let resumeKeyResponseMaxSize: UInt32 = 1024
    static let defaultMaxChunks: UInt32 = 256
    static let defaultMaxChunkSize: UInt32 = 1_048_576
    /// The server answers only when it has copied all of it, and a request timeout or a cancellation waits that long. A
    /// server's own limit is usually 16 MiB (MS-SMB2 3.3.3).
    static let defaultMaxTotalSize: UInt32 = 4_194_304
    /// Limit responses in a row without a successful COPYCHUNK before READ and WRITE take over: one is the expected first contact with
    /// a server whose limits are below the defaults, the second covers a server that lowers them once more.
    static let limitRetriesWithoutProgress = 2

    static func decodeResumeKeyResponse(_ output: [UInt8]) throws -> [UInt8] {
        guard output.count >= resumeKeySize else { throw SMBCodecError.truncated }
        return Array(output[..<resumeKeySize])
    }

    static func encodeCopyChunkRequest(resumeKey: [UInt8], chunks: [SMB2CopyChunkRange]) throws -> [UInt8] {
        guard resumeKey.count == resumeKeySize else {
            throw SMBCodecError.invalidValue("SMB copychunk resume key must be 24 bytes")
        }
        guard !chunks.isEmpty else {
            throw SMBCodecError.invalidValue("SMB copychunk request must contain at least one chunk")
        }
        guard UInt64(chunks.count) <= UInt64(UInt32.max) else {
            throw SMBCodecError.invalidValue("SMB copychunk chunk count overflow")
        }

        var writer = SMBByteWriter()
        writer.writeBytes(resumeKey)
        writer.writeUInt32LE(UInt32(chunks.count))
        writer.writeUInt32LE(0)
        for chunk in chunks {
            writer.writeUInt64LE(chunk.sourceOffset)
            writer.writeUInt64LE(chunk.targetOffset)
            writer.writeUInt32LE(chunk.length)
            writer.writeUInt32LE(0)
        }
        return writer.bytes
    }

    static func decodeCopyChunkResponse(_ output: [UInt8]) throws -> SMB2CopyChunkResponse {
        guard output.count >= 12 else { throw SMBCodecError.truncated }
        var reader = SMBByteReader(bytes: output)
        return SMB2CopyChunkResponse(
            chunksWritten: try reader.readUInt32LE(),
            chunkBytesWritten: try reader.readUInt32LE(),
            totalBytesWritten: try reader.readUInt32LE()
        )
    }
}

struct SMB2CopyChunkRange: Equatable {
    var sourceOffset: UInt64
    var targetOffset: UInt64
    var length: UInt32
}

struct SMB2CopyChunkResponse: Equatable {
    var chunksWritten: UInt32
    var chunkBytesWritten: UInt32
    var totalBytesWritten: UInt32
}

enum SMB2SetInfo {
    private static let fixedPartSize = 32
    private static let bufferOffset = SMB2Header.encodedSize + fixedPartSize
    static let infoTypeFile: UInt8 = 0x01
    static let accessAllowedAceType: UInt8 = 0x00
    static let accessDeniedAceType: UInt8 = 0x01
    private static let securityDescriptorSelfRelative: UInt16 = 0x8000
    private static let securityDescriptorDACLPresent: UInt16 = 0x0004

    static func encodeRenameRequest(
        messageId: UInt64,
        sessionId: UInt64,
        treeId: UInt32,
        fileId: [UInt8],
        newPath: String,
        replaceIfExists: Bool
    ) throws -> [UInt8] {
        let nameBytes = NTLM.utf16le(try relativeInfoName(newPath))
        var buffer = SMBByteWriter()
        buffer.writeUInt8(replaceIfExists ? 1 : 0)
        buffer.writeBytes(Array(repeating: 0, count: 7))
        buffer.writeUInt64LE(0)
        buffer.writeUInt32LE(UInt32(nameBytes.count))
        buffer.writeBytes(nameBytes)
        return try encodeRequest(
            messageId: messageId,
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            fileInfoClass: 10,
            buffer: buffer.bytes
        )
    }

    /// FILE_DISPOSITION_INFORMATION (MS-FSCC 2.4.11) with DeletePending set: the file goes when its last handle closes.
    static func encodeDeletePendingRequest(messageId: UInt64, sessionId: UInt64, treeId: UInt32, fileId: [UInt8]) throws -> [UInt8] {
        try encodeRequest(messageId: messageId, sessionId: sessionId, treeId: treeId, fileId: fileId, fileInfoClass: 13, buffer: [1])
    }

    static func encodeBasicInfoRequest(
        messageId: UInt64,
        sessionId: UInt64,
        treeId: UInt32,
        fileId: [UInt8],
        update: SMBFileMetadataUpdate
    ) throws -> [UInt8] {
        var buffer = SMBByteWriter()
        buffer.writeUInt64LE(try dateToFiletime(update.creationTime))
        buffer.writeUInt64LE(try dateToFiletime(update.lastAccessTime))
        buffer.writeUInt64LE(try dateToFiletime(update.modifiedTime))
        buffer.writeUInt64LE(try dateToFiletime(update.changeTime))
        buffer.writeUInt32LE(update.attributes ?? 0)
        buffer.writeUInt32LE(0)
        return try encodeRequest(
            messageId: messageId,
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            fileInfoClass: 4,
            buffer: buffer.bytes
        )
    }

    static func securityAdditionalInformation(
        ownerSID: String?,
        groupSID: String?,
        dacl: [SMBAccessControlEntry]?
    ) throws -> UInt32 {
        var additionalInformation: UInt32 = 0
        if ownerSID != nil { additionalInformation |= SMB2SecurityInformation.owner }
        if groupSID != nil { additionalInformation |= SMB2SecurityInformation.group }
        if dacl != nil { additionalInformation |= SMB2SecurityInformation.dacl }
        guard additionalInformation != 0 else {
            throw SMBCodecError.invalidValue("SET_SECURITY requires owner, group, or DACL")
        }
        return additionalInformation
    }

    /// Non-nil components are the ones written: AdditionalInformation carries
    /// OWNER/GROUP/DACL bits for exactly the provided pieces (MS-SMB2 SET_INFO security).
    static func encodeSecurityDescriptorRequest(
        messageId: UInt64,
        sessionId: UInt64,
        treeId: UInt32,
        fileId: [UInt8],
        ownerSID: String?,
        groupSID: String?,
        dacl: [SMBAccessControlEntry]?,
        force: Bool = false
    ) throws -> [UInt8] {
        let additionalInformation = try securityAdditionalInformation(ownerSID: ownerSID, groupSID: groupSID, dacl: dacl)
        let descriptor = try encodeSecurityDescriptor(ownerSID: ownerSID, groupSID: groupSID, dacl: dacl, force: force)
        return try encodeRequest(
            messageId: messageId,
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            infoType: SMB2SecurityInformation.infoType,
            fileInfoClass: 0,
            additionalInformation: additionalInformation,
            buffer: descriptor
        )
    }

    static func encodeSecurityDescriptor(
        ownerSID: String?,
        groupSID: String?,
        dacl: [SMBAccessControlEntry]?,
        force: Bool = false
    ) throws -> [UInt8] {
        if let dacl {
            try validateWritableDACL(dacl, force: force)
        }
        var payload = Array(repeating: UInt8(0), count: 20)
        payload[0] = 1
        let control: UInt16 = securityDescriptorSelfRelative | (dacl != nil ? securityDescriptorDACLPresent : 0)
        writeUInt16LE(control, to: &payload, at: 2)
        if let ownerSID {
            writeUInt32LE(UInt32(payload.count), to: &payload, at: 4)
            payload.append(contentsOf: try encodeSID(ownerSID))
        }
        if let groupSID {
            writeUInt32LE(UInt32(payload.count), to: &payload, at: 8)
            payload.append(contentsOf: try encodeSID(groupSID))
        }
        if let dacl {
            writeUInt32LE(UInt32(payload.count), to: &payload, at: 16)
            payload.append(contentsOf: try encodeACL(dacl))
        }
        return payload
    }

    static func validateWritableDACL(_ dacl: [SMBAccessControlEntry], force: Bool = false) throws {
        for ace in dacl {
            guard ace.trusteeSID != nil else {
                throw SMBCodecError.invalidValue("DACL ACE trustee SID is required for SET_SECURITY")
            }
        }
        guard !force else { return }
        guard !dacl.isEmpty else {
            throw SMBCodecError.invalidValue("refusing to write empty DACL without force")
        }
        guard dacl.contains(where: { $0.type == accessAllowedAceType }) else {
            throw SMBCodecError.invalidValue("refusing to write DACL without ACCESS_ALLOWED ACE without force")
        }
    }

    static func encodeSID(_ sid: String) throws -> [UInt8] {
        let parts = sid.split(separator: "-")
        guard parts.count >= 3, parts[0] == "S", parts[1] == "1" else {
            throw SMBCodecError.invalidValue("invalid SID string")
        }
        guard let authority = UInt64(parts[2]), authority <= 0x0000_ffff_ffff else {
            throw SMBCodecError.invalidValue("invalid SID identifier authority")
        }
        let subAuthorityStrings = parts.dropFirst(3)
        guard subAuthorityStrings.count <= Int(UInt8.max) else {
            throw SMBCodecError.invalidValue("SID has too many sub-authorities")
        }
        var writer = SMBByteWriter()
        writer.writeUInt8(1)
        writer.writeUInt8(UInt8(subAuthorityStrings.count))
        for shift in stride(from: 40, through: 0, by: -8) {
            writer.writeUInt8(UInt8((authority >> UInt64(shift)) & 0xff))
        }
        for part in subAuthorityStrings {
            guard let value = UInt32(part) else {
                throw SMBCodecError.invalidValue("invalid SID sub-authority")
            }
            writer.writeUInt32LE(value)
        }
        return writer.bytes
    }

    static func encodeACL(_ dacl: [SMBAccessControlEntry]) throws -> [UInt8] {
        guard dacl.count <= Int(UInt16.max) else {
            throw SMBCodecError.invalidValue("DACL has too many ACEs")
        }
        var aces: [UInt8] = []
        for ace in dacl {
            aces.append(contentsOf: try encodeACE(ace))
        }
        let aclSize = 8 + aces.count
        guard aclSize <= Int(UInt16.max) else {
            throw SMBCodecError.invalidValue("DACL is too large")
        }
        var writer = SMBByteWriter()
        writer.writeUInt8(2)
        writer.writeUInt8(0)
        try writer.writeUInt16LE(count: aclSize, of: "ACL")
        try writer.writeUInt16LE(count: dacl.count, of: "DACL ACE count")
        writer.writeUInt16LE(0)
        writer.writeBytes(aces)
        return writer.bytes
    }

    static func encodeACE(_ ace: SMBAccessControlEntry) throws -> [UInt8] {
        guard ace.type == accessAllowedAceType || ace.type == accessDeniedAceType else {
            throw SMBCodecError.invalidValue("unsupported ACE type for SET_SECURITY")
        }
        guard let trusteeSID = ace.trusteeSID else {
            throw SMBCodecError.invalidValue("DACL ACE trustee SID is required for SET_SECURITY")
        }
        let sid = try encodeSID(trusteeSID)
        let aceSize = 8 + sid.count
        guard aceSize <= Int(UInt16.max) else {
            throw SMBCodecError.invalidValue("ACE is too large")
        }
        var writer = SMBByteWriter()
        writer.writeUInt8(ace.type)
        writer.writeUInt8(ace.flags)
        try writer.writeUInt16LE(count: aceSize, of: "ACE")
        writer.writeUInt32LE(ace.accessMask)
        writer.writeBytes(sid)
        return writer.bytes
    }

    private static func encodeRequest(
        messageId: UInt64,
        sessionId: UInt64,
        treeId: UInt32,
        fileId: [UInt8],
        infoType: UInt8 = infoTypeFile,
        fileInfoClass: UInt8,
        additionalInformation: UInt32 = 0,
        buffer: [UInt8]
    ) throws -> [UInt8] {
        guard fileId.count == 16 else { throw SMBCodecError.invalidValue("SMB FileId must be 16 bytes") }
        let header = try SMB2Header(command: SMB2Commands.setInfo, messageId: messageId, treeId: treeId, sessionId: sessionId).encode()
        var writer = SMBByteWriter()
        writer.writeBytes(header)
        writer.writeUInt16LE(33)
        writer.writeUInt8(infoType)
        writer.writeUInt8(fileInfoClass)
        writer.writeUInt32LE(UInt32(buffer.count))
        writer.writeUInt16LE(UInt16(bufferOffset))
        writer.writeUInt16LE(0)
        writer.writeUInt32LE(additionalInformation)
        writer.writeBytes(fileId)
        writer.writeBytes(buffer.isEmpty ? [0] : buffer)
        return writer.bytes
    }

    private static func relativeInfoName(_ path: String) throws -> String {
        try SMBPath.normalize(path)
    }

    private static func writeUInt16LE(_ value: UInt16, to bytes: inout [UInt8], at offset: Int) {
        bytes[offset] = UInt8(value & 0xff)
        bytes[offset + 1] = UInt8((value >> 8) & 0xff)
    }

    private static func writeUInt32LE(_ value: UInt32, to bytes: inout [UInt8], at offset: Int) {
        bytes[offset] = UInt8(value & 0xff)
        bytes[offset + 1] = UInt8((value >> 8) & 0xff)
        bytes[offset + 2] = UInt8((value >> 16) & 0xff)
        bytes[offset + 3] = UInt8((value >> 24) & 0xff)
    }
}

enum SMB2QueryDirectory {
    private static let fixedPartSize = 32
    private static let fileNameOffset = SMB2Header.encodedSize + fixedPartSize
    static let outputBufferSize: UInt32 = 256 * 1024

    /// MS-SMB2 §3.2.4.1.5: a request whose output buffer exceeds 64KiB must carry a
    /// CreditCharge of ceil(size / 65536); Samba rejects charge=1 with INVALID_PARAMETER.
    /// Callers cap `outputBufferLength` by the granted credit window (see
    /// `SMBSession.queryDirectoryPage`) so the request never blocks waiting for
    /// credits a stingy server has not granted.
    static func encodeRequest(
        messageId: UInt64,
        sessionId: UInt64,
        treeId: UInt32,
        fileId: [UInt8],
        restartScan: Bool = true,
        outputBufferLength: UInt32 = outputBufferSize,
        searchPattern: String = "*"
    ) throws -> [UInt8] {
        guard fileId.count == 16 else { throw SMBCodecError.invalidValue("SMB FileId must be 16 bytes") }
        guard !searchPattern.isEmpty else {
            throw SMBCodecError.invalidValue("QUERY_DIRECTORY search pattern must not be empty")
        }
        let patternBytes = NTLM.utf16le(searchPattern)
        let creditCharge = SMB2Credit.charge(forPayloadLength: UInt64(outputBufferLength))
        let header = try SMB2Header(
            creditCharge: creditCharge,
            command: SMB2Commands.queryDirectory,
            credits: creditCharge,
            messageId: messageId,
            treeId: treeId,
            sessionId: sessionId
        ).encode()
        var writer = SMBByteWriter()
        writer.writeBytes(header)
        writer.writeUInt16LE(33)
        writer.writeUInt8(37)
        writer.writeUInt8(restartScan ? 0x01 : 0x00)
        writer.writeUInt32LE(0)
        writer.writeBytes(fileId)
        writer.writeUInt16LE(UInt16(fileNameOffset))
        try writer.writeUInt16LE(count: patternBytes.count, of: "QUERY_DIRECTORY search pattern")
        writer.writeUInt32LE(outputBufferLength)
        writer.writeBytes(patternBytes)
        return writer.bytes
    }

    static func decodeResponse(_ bytes: [UInt8]) throws -> SMB2DirectoryPage {
        var reader = SMBByteReader(bytes: Array(bytes.dropFirst(SMB2Header.encodedSize)))
        guard try reader.readUInt16LE() == 9 else {
            throw SMBCodecError.invalidValue("invalid QUERY_DIRECTORY response structure size")
        }
        let rawDataOffset = UInt64(try reader.readUInt16LE())
        let rawLength = UInt64(try reader.readUInt32LE())
        guard rawDataOffset + rawLength <= UInt64(bytes.count) else {
            throw SMBCodecError.truncated
        }
        let dataOffset = Int(rawDataOffset)
        let length = Int(rawLength)
        let data = bytes[dataOffset..<dataOffset + length]
        var entries: [SMBDirectoryEntry] = []
        var undecodableNames: [[UInt8]] = []
        var entryOffset = 0
        while entryOffset <= data.count, data.count - entryOffset >= 104 {
            let rawNext = UInt64(readUInt32LE(data, at: entryOffset))
            let creationTime = readUInt64LE(data, at: entryOffset + 8)
            let lastWriteTime = readUInt64LE(data, at: entryOffset + 24)
            let attributes = readUInt32LE(data, at: entryOffset + 56)
            let endOfFile = readUInt64LE(data, at: entryOffset + 40)
            let rawNameLength = UInt64(readUInt32LE(data, at: entryOffset + 60))
            let rawFileId = readUInt64LE(data, at: entryOffset + 96)
            let fileId = rawFileId == 0 ? nil : rawFileId
            let nameOffset = entryOffset + 104
            guard UInt64(nameOffset) + rawNameLength <= UInt64(data.count) else {
                throw SMBCodecError.truncated
            }
            let nameLength = Int(rawNameLength)
            let nameStart = data.startIndex + nameOffset
            let nameBytes = Array(data[nameStart..<nameStart + nameLength])
            if let name = decodeUTF16LEName(nameBytes) {
                if name != "." && name != ".." {
                    entries.append(SMBDirectoryEntry(
                        name: name,
                        fileSize: endOfFile,
                        isDirectory: (attributes & SMBFileAttributes.directory) != 0,
                        attributes: attributes,
                        fileId: fileId,
                        modifiedTime: filetimeToDate(lastWriteTime),
                        creationTime: filetimeToDate(creationTime)
                    ))
                }
            } else {
                undecodableNames.append(nameBytes)
            }
            if rawNext == 0 { break }
            guard rawNext >= 104, UInt64(entryOffset) + rawNext <= UInt64(data.count) else {
                throw SMBCodecError.truncated
            }
            let next = Int(rawNext)
            entryOffset += next
        }
        return SMB2DirectoryPage(entries: entries, undecodableNames: undecodableNames)
    }

    private static func readUInt32LE(_ bytes: ArraySlice<UInt8>, at offset: Int) -> UInt32 {
        let i = bytes.startIndex + offset
        return UInt32(bytes[i])
            | (UInt32(bytes[i + 1]) << 8)
            | (UInt32(bytes[i + 2]) << 16)
            | (UInt32(bytes[i + 3]) << 24)
    }

    private static func readUInt64LE(_ bytes: ArraySlice<UInt8>, at offset: Int) -> UInt64 {
        UInt64(readUInt32LE(bytes, at: offset)) | (UInt64(readUInt32LE(bytes, at: offset + 4)) << 32)
    }
}

enum SMB2ChangeNotify {
    static let defaultOutputBufferLength: UInt32 = 65_536

    static func encodeRequest(
        messageId: UInt64,
        sessionId: UInt64,
        treeId: UInt32,
        fileId: [UInt8],
        completionFilter: SMBChangeNotifyFilter = .default,
        watchTree: Bool = false,
        outputBufferLength: UInt32 = defaultOutputBufferLength
    ) throws -> [UInt8] {
        guard fileId.count == 16 else { throw SMBCodecError.invalidValue("SMB FileId must be 16 bytes") }
        let header = try SMB2Header(
            command: SMB2Commands.changeNotify,
            messageId: messageId,
            treeId: treeId,
            sessionId: sessionId
        ).encode()
        var writer = SMBByteWriter()
        writer.writeBytes(header)
        writer.writeUInt16LE(32)
        writer.writeUInt16LE(watchTree ? 0x0001 : 0x0000)
        writer.writeUInt32LE(outputBufferLength)
        writer.writeBytes(fileId)
        writer.writeUInt32LE(completionFilter.rawValue)
        writer.writeUInt32LE(0)
        return writer.bytes
    }

    static func decodeResponse(_ bytes: [UInt8]) throws -> SMB2ChangeNotifyPage {
        var reader = SMBByteReader(bytes: Array(bytes.dropFirst(SMB2Header.encodedSize)))
        guard try reader.readUInt16LE() == 9 else {
            throw SMBCodecError.invalidValue("invalid CHANGE_NOTIFY response structure size")
        }
        let offset = Int(try reader.readUInt16LE())
        let length = Int(try reader.readUInt32LE())
        guard offset >= SMB2Header.encodedSize, offset + length <= bytes.count else {
            throw SMBCodecError.truncated
        }
        return try decodeFileNotifyInformation(Array(bytes[offset..<offset + length]))
    }

    static func decodeFileNotifyInformation(_ data: [UInt8]) throws -> SMB2ChangeNotifyPage {
        var changes: [SMBFileChange] = []
        var undecodableNames: [[UInt8]] = []
        var entryOffset = 0
        while entryOffset < data.count {
            guard entryOffset + 12 <= data.count else { throw SMBCodecError.truncated }
            let next = Int(readUInt32LE(data, at: entryOffset))
            let action = readUInt32LE(data, at: entryOffset + 4)
            let nameLength = Int(readUInt32LE(data, at: entryOffset + 8))
            let nameOffset = entryOffset + 12
            guard nameOffset + nameLength <= data.count else { throw SMBCodecError.truncated }
            let nameBytes = Array(data[nameOffset..<nameOffset + nameLength])
            if let name = decodeUTF16LEName(nameBytes) {
                changes.append(SMBFileChange(action: SMBFileChangeAction(rawValue: action), name: name))
            } else {
                undecodableNames.append(nameBytes)
            }
            if next == 0 { break }
            guard next >= 12, entryOffset + next <= data.count else { throw SMBCodecError.truncated }
            entryOffset += next
        }
        return SMB2ChangeNotifyPage(changes: changes, undecodableNames: undecodableNames)
    }
}

enum SMB2Close {
    static func encodeRequest(messageId: UInt64, sessionId: UInt64, treeId: UInt32, fileId: [UInt8]) throws -> [UInt8] {
        guard fileId.count == 16 else { throw SMBCodecError.invalidValue("SMB FileId must be 16 bytes") }
        let header = try SMB2Header(command: SMB2Commands.close, messageId: messageId, treeId: treeId, sessionId: sessionId).encode()
        var writer = SMBByteWriter()
        writer.writeBytes(header)
        writer.writeUInt16LE(24)
        writer.writeUInt16LE(0)
        writer.writeUInt32LE(0)
        writer.writeBytes(fileId)
        return writer.bytes
    }
}

struct SMB2LockElement: Equatable, Sendable {
    static let sharedLock: UInt32 = 0x0000_0001
    static let exclusiveLock: UInt32 = 0x0000_0002
    static let unlock: UInt32 = 0x0000_0004
    static let failImmediately: UInt32 = 0x0000_0010

    var offset: UInt64
    var length: UInt64
    var flags: UInt32

    static func lock(offset: UInt64, length: UInt64, shared: Bool, failImmediately: Bool) -> SMB2LockElement {
        SMB2LockElement(
            offset: offset,
            length: length,
            flags: (shared ? sharedLock : exclusiveLock) | (failImmediately ? SMB2LockElement.failImmediately : 0)
        )
    }

    static func unlock(offset: UInt64, length: UInt64) -> SMB2LockElement {
        SMB2LockElement(offset: offset, length: length, flags: unlock)
    }
}

enum SMB2Lock {
    static func encodeRequest(
        messageId: UInt64,
        sessionId: UInt64,
        treeId: UInt32,
        fileId: [UInt8],
        elements: [SMB2LockElement]
    ) throws -> [UInt8] {
        guard fileId.count == 16 else { throw SMBCodecError.invalidValue("SMB FileId must be 16 bytes") }
        guard !elements.isEmpty, elements.count <= Int(UInt16.max) else {
            throw SMBCodecError.invalidValue("SMB LOCK requires 1...65535 lock elements")
        }
        let header = try SMB2Header(command: SMB2Commands.lock, messageId: messageId, treeId: treeId, sessionId: sessionId).encode()
        var writer = SMBByteWriter()
        writer.writeBytes(header)
        writer.writeUInt16LE(48)
        try writer.writeUInt16LE(count: elements.count, of: "LOCK element list")
        writer.writeUInt32LE(0)
        writer.writeBytes(fileId)
        for element in elements {
            writer.writeUInt64LE(element.offset)
            writer.writeUInt64LE(element.length)
            writer.writeUInt32LE(element.flags)
            writer.writeUInt32LE(0)
        }
        return writer.bytes
    }

    static func decodeResponse(_ bytes: [UInt8]) throws {
        let header = try SMB2Header.decode(bytes)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "LOCK")
        var reader = SMBByteReader(bytes: Array(bytes.dropFirst(SMB2Header.encodedSize)))
        guard try reader.readUInt16LE() == 4 else {
            throw SMBCodecError.invalidValue("invalid LOCK response structure size")
        }
        try reader.skip(count: 2)
    }
}

enum SMB2Flush {
    static func encodeRequest(messageId: UInt64, sessionId: UInt64, treeId: UInt32, fileId: [UInt8]) throws -> [UInt8] {
        guard fileId.count == 16 else { throw SMBCodecError.invalidValue("SMB FileId must be 16 bytes") }
        let header = try SMB2Header(command: SMB2Commands.flush, messageId: messageId, treeId: treeId, sessionId: sessionId).encode()
        var writer = SMBByteWriter()
        writer.writeBytes(header)
        writer.writeUInt16LE(24)
        writer.writeUInt16LE(0)
        writer.writeUInt32LE(0)
        writer.writeBytes(fileId)
        return writer.bytes
    }
}

/// The entries of one QUERY_DIRECTORY response. `undecodableNames` are the raw UTF-16LE names that
/// `decodeUTF16LEName` refused; those entries are left out of `entries` (issue 195 記録 9).
struct SMB2DirectoryPage: Equatable, Sendable {
    var entries: [SMBDirectoryEntry]
    var undecodableNames: [[UInt8]]
}

/// The changes of one CHANGE_NOTIFY response, with the raw names `decodeUTF16LEName` refused left out of `changes`.
struct SMB2ChangeNotifyPage: Equatable, Sendable {
    var changes: [SMBFileChange]
    var undecodableNames: [[UInt8]]
}

/// Decodes a file name, or returns nil when it has no `String` that round-trips: it holds an unpaired surrogate (NTFS
/// allows them) or has an odd length. `decodeUTF16LE` would turn the first into U+FFFD and drop the last byte of the
/// second, so two entries could read as one name, or as the name of another entry, and a delete or rename by that name
/// would reach the wrong file (issue 195 記録 9, issue 146).
func decodeUTF16LEName(_ bytes: [UInt8]) -> String? {
    guard bytes.count.isMultiple(of: 2) else { return nil }
    let units = utf16LEUnits(bytes)
    var awaitingLowSurrogate = false
    for unit in units {
        switch unit {
        case 0xD800...0xDBFF:
            if awaitingLowSurrogate { return nil }
            awaitingLowSurrogate = true
        case 0xDC00...0xDFFF:
            if !awaitingLowSurrogate { return nil }
            awaitingLowSurrogate = false
        default:
            if awaitingLowSurrogate { return nil }
        }
    }
    if awaitingLowSurrogate { return nil }
    return String(decoding: units, as: UTF16.self)
}

func decodeUTF16LE(_ bytes: [UInt8]) -> String {
    String(decoding: utf16LEUnits(bytes), as: UTF16.self)
}

/// For a name the caller returns as a value, where dropping the last byte of an odd length would return another name.
/// Unpaired surrogates still become U+FFFD, unlike `decodeUTF16LEName`.
func decodeEvenLengthUTF16LE(_ bytes: [UInt8]) throws -> String {
    guard bytes.count.isMultiple(of: 2) else {
        throw SMBCodecError.invalidValue("UTF-16LE byte length must be even")
    }
    return decodeUTF16LE(bytes)
}

private func utf16LEUnits(_ bytes: [UInt8]) -> [UInt16] {
    stride(from: 0, to: bytes.count - 1, by: 2).map {
        UInt16(bytes[$0]) | (UInt16(bytes[$0 + 1]) << 8)
    }
}

private func readUInt32LE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
    UInt32(bytes[offset])
        | (UInt32(bytes[offset + 1]) << 8)
        | (UInt32(bytes[offset + 2]) << 16)
        | (UInt32(bytes[offset + 3]) << 24)
}

private func readUInt16LE(_ bytes: [UInt8], at offset: Int) -> UInt16 {
    UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
}

private func readUInt64LE(_ bytes: [UInt8], at offset: Int) -> UInt64 {
    UInt64(readUInt32LE(bytes, at: offset)) | (UInt64(readUInt32LE(bytes, at: offset + 4)) << 32)
}

private func filetimeToDate(_ value: UInt64) -> Date? {
    guard value != 0 else { return nil }
    let secondsBetween1601And1970: TimeInterval = 11_644_473_600
    return Date(timeIntervalSince1970: (TimeInterval(value) / 10_000_000) - secondsBetween1601And1970)
}

private func dateToFiletime(_ date: Date?) throws -> UInt64 {
    guard let date else { return 0 }
    let secondsBetween1601And1970: TimeInterval = 11_644_473_600
    let ticks = (date.timeIntervalSince1970 + secondsBetween1601And1970) * 10_000_000
    // `Double(UInt64.max)` rounds up to 2^64, so `<=` would let 2^64 through to a trapping `UInt64(ticks)`.
    guard ticks.isFinite, ticks >= 0, ticks < 18_446_744_073_709_551_616.0 else {
        throw SMBCodecError.invalidValue("date is outside SMB FILETIME range")
    }
    return UInt64(ticks)
}
