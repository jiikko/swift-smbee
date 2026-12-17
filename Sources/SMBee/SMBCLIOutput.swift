import Foundation

public enum SMBCLIExitCode {
    public static let success: Int32 = 0
    public static let other: Int32 = 1
    public static let usage: Int32 = 2
    public static let authentication: Int32 = 3
    public static let notFound: Int32 = 4
    public static let connection: Int32 = 5
    /// Ctrl-C, by the shell convention 128 + SIGINT (issue 173).
    public static let interrupted: Int32 = 130

    public static func code(for error: SMBError) -> Int32 {
        code(for: SMBFailureKind(error))
    }

    /// smbcli's exit code for any error SMBee classifies; an `SMBTransportError` that a session call let through is a
    /// connection failure like the one-shot calls' `SMBError.connectionLost` (issue 139).
    package static func code(for kind: SMBFailureKind) -> Int32 {
        switch kind {
        case .authentication:
            authentication
        case .notFound:
            notFound
        case .transportClosed, .transportTimedOut, .invalidAddress, .connectFailed, .connectionLost, .shareUnavailable, .treeUnavailable,
             .cleanupFailed, .cancelledStatus:
            connection
        case .operationFailed, .cancellation, .unclassified:
            other
        }
    }
}

public enum SMBCLIOutput {
    public static func jsonData(for probe: SMBProbeResult) throws -> Data {
        try encoder.encode(ProbeJSON(probe))
    }

    public static func jsonData(for entries: [SMBDirectoryEntry]) throws -> Data {
        try encoder.encode(entries.map(DirectoryEntryJSON.init))
    }

    public static func jsonData(for stat: SMBFileStat) throws -> Data {
        try encoder.encode(FileStatJSON(stat))
    }

    public static func jsonData(for reparsePoint: SMBReparsePoint) throws -> Data {
        try encoder.encode(ReparsePointJSON(reparsePoint))
    }

    public static func jsonData(for volumeInfo: SMBVolumeInfo) throws -> Data {
        try encoder.encode(VolumeInfoJSON(volumeInfo))
    }

    public static func jsonData(for securityInfo: SMBSecurityInfo, resolveSIDs: Bool = false, resolvedNames: [String: String] = [:]) throws -> Data {
        try encoder.encode(SecurityInfoJSON(securityInfo, resolveSIDs: resolveSIDs, resolvedNames: resolvedNames))
    }

    public static func jsonData(for shares: [SMBShareInfo]) throws -> Data {
        try encoder.encode(shares.map(ShareInfoJSON.init))
    }

    public static func jsonData(for dfsReferral: SMBDfsReferralResult) throws -> Data {
        try encoder.encode(DfsReferralJSON(dfsReferral))
    }

    public static func jsonData(for changeNotifyEvent: SMBChangeNotifyEvent) throws -> Data {
        try encoder.encode(ChangeNotifyEventJSON(changeNotifyEvent))
    }

    public static func jsonString(for probe: SMBProbeResult) throws -> String {
        try string(from: jsonData(for: probe))
    }

    public static func jsonString(for entries: [SMBDirectoryEntry]) throws -> String {
        try string(from: jsonData(for: entries))
    }

    public static func jsonString(for stat: SMBFileStat) throws -> String {
        try string(from: jsonData(for: stat))
    }

    public static func jsonString(for reparsePoint: SMBReparsePoint) throws -> String {
        try string(from: jsonData(for: reparsePoint))
    }

    public static func jsonString(for volumeInfo: SMBVolumeInfo) throws -> String {
        try string(from: jsonData(for: volumeInfo))
    }

    public static func jsonString(for securityInfo: SMBSecurityInfo, resolveSIDs: Bool = false, resolvedNames: [String: String] = [:]) throws -> String {
        try string(from: jsonData(for: securityInfo, resolveSIDs: resolveSIDs, resolvedNames: resolvedNames))
    }

    public static func jsonString(for shares: [SMBShareInfo]) throws -> String {
        try string(from: jsonData(for: shares))
    }

    public static func jsonString(for dfsReferral: SMBDfsReferralResult) throws -> String {
        try string(from: jsonData(for: dfsReferral))
    }

    public static func jsonString(for changeNotifyEvent: SMBChangeNotifyEvent) throws -> String {
        try string(from: jsonData(for: changeNotifyEvent))
    }

    public static func changeActionName(_ action: SMBFileChangeAction) -> String {
        switch action {
        case .added: "added"
        case .removed: "removed"
        case .modified: "modified"
        case .renamedOldName: "renamedOldName"
        case .renamedNewName: "renamedNewName"
        case .other(let raw): "other(\(raw))"
        }
    }

    public static func hex<T: FixedWidthInteger>(_ value: T, width: Int) -> String {
        let digits = String(UInt64(truncatingIfNeeded: value), radix: 16)
        return "0x" + String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    /// One line for a terminal: every scalar a terminal could act on, the line break included, becomes `\uXXXX`
    /// (issue 167). A server-supplied name can then neither move the cursor, retitle the window nor start a line of its
    /// own. It does not stop two names from looking alike (zero-width or right-to-left letters), and `\` stays as it
    /// is: a name that holds the text `\u001b` prints the same as one that holds ESC.
    package static func terminalSafeLine(_ text: String) -> String {
        escapingTerminalControls(in: text, keepingLineFeeds: false)
    }

    /// Text that may span lines (JSON, a multi-line error report): the same as `terminalSafeLine` but keeps `\n`.
    /// JSONEncoder and JSONSerialization escape C0 inside strings but leave DEL, C1, U+2028 / U+2029 and the bidi
    /// controls raw (measured on macOS and Linux, 2026-12-10); `\uXXXX` is a valid JSON escape for each, so a decoder
    /// still gets the original string.
    package static func terminalSafeText(_ text: String) -> String {
        escapingTerminalControls(in: text, keepingLineFeeds: true)
    }

    private static func escapingTerminalControls(in text: String, keepingLineFeeds: Bool) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if keepingLineFeeds && scalar == "\n" || !isTerminalControl(scalar) {
                result.append(scalar)
            } else {
                result.append(contentsOf: String(format: "\\u%04x", scalar.value).unicodeScalars)
            }
        }
        return String(result)
    }

    /// C0, DEL, C1, the line and paragraph separators, and the bidi embedding / override / isolate controls (which
    /// reorder the rest of the line on the terminal).
    private static func isTerminalControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x1F, 0x7F...0x9F, 0x2028, 0x2029, 0x202A...0x202E, 0x2066...0x2069:
            true
        default:
            false
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static func string(from data: Data) throws -> String {
        guard let string = String(data: data, encoding: .utf8) else {
            throw SMBError.protocolError("JSON output was not valid UTF-8")
        }
        return string
    }

    fileprivate static func dateString(_ date: Date?) -> String? {
        guard let date else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

private struct ProbeJSON: Encodable {
    var dialect: String
    var signingRequired: Bool
    var signingAlgorithm: String?
    var cipher: String?
    var preauthHashAlgorithm: String?
    var serverGuid: String
    var maxTransactSize: UInt32
    var maxReadSize: UInt32
    var maxWriteSize: UInt32

    init(_ probe: SMBProbeResult) {
        dialect = SMBCLIOutput.hex(probe.dialect, width: 4)
        signingRequired = probe.signingRequired
        signingAlgorithm = probe.signingAlgorithm.map { SMBCLIOutput.hex($0, width: 4) }
        cipher = probe.cipher.map { SMBCLIOutput.hex($0, width: 4) }
        preauthHashAlgorithm = probe.preauthHashAlgorithm.map { SMBCLIOutput.hex($0, width: 4) }
        serverGuid = probe.serverGuid.uuidString
        maxTransactSize = probe.maxTransactSize
        maxReadSize = probe.maxReadSize
        maxWriteSize = probe.maxWriteSize
    }
}

private struct DirectoryEntryJSON: Encodable {
    var name: String
    var size: UInt64
    var isDirectory: Bool
    var attributes: String

    init(_ entry: SMBDirectoryEntry) {
        name = entry.name
        size = entry.fileSize
        isDirectory = entry.isDirectory
        attributes = SMBCLIOutput.hex(entry.attributes, width: 8)
    }
}

private struct FileStatJSON: Encodable {
    var size: UInt64
    var allocationSize: UInt64?
    var isDirectory: Bool
    var attributes: String
    var reparseTag: String?
    var reparseKind: String?
    var creationTime: String?
    var lastAccessTime: String?
    var modifiedTime: String?
    var changeTime: String?

    init(_ stat: SMBFileStat) {
        size = stat.size
        allocationSize = stat.allocationSize
        isDirectory = stat.isDirectory
        attributes = SMBCLIOutput.hex(stat.attributes, width: 8)
        reparseTag = stat.reparseTag.map { SMBCLIOutput.hex($0, width: 8) }
        reparseKind = stat.reparseKind?.description
        creationTime = SMBCLIOutput.dateString(stat.creationTime)
        lastAccessTime = SMBCLIOutput.dateString(stat.lastAccessTime)
        modifiedTime = SMBCLIOutput.dateString(stat.modifiedTime)
        changeTime = SMBCLIOutput.dateString(stat.changeTime)
    }
}

private struct ReparsePointJSON: Encodable {
    var tag: String
    var kind: String
    var substituteName: String?
    var printName: String?
    var flags: String?

    init(_ reparsePoint: SMBReparsePoint) {
        tag = SMBCLIOutput.hex(reparsePoint.tag, width: 8)
        kind = reparsePoint.kind.description
        substituteName = reparsePoint.substituteName
        printName = reparsePoint.printName
        flags = reparsePoint.flags.map { SMBCLIOutput.hex($0, width: 8) }
    }
}

private struct VolumeInfoJSON: Encodable {
    var totalBytes: UInt64
    var usedBytes: UInt64
    var availableBytes: UInt64
    var filesystemName: String
    var volumeLabel: String
    var maxComponentLength: UInt32
    var filesystemAttributes: String
    var volumeSerialNumber: UInt32

    init(_ info: SMBVolumeInfo) {
        totalBytes = info.totalBytes
        usedBytes = info.usedBytes
        availableBytes = info.availableBytes
        filesystemName = info.filesystemName
        volumeLabel = info.volumeLabel
        maxComponentLength = info.maxComponentLength
        filesystemAttributes = SMBCLIOutput.hex(info.filesystemAttributes, width: 8)
        volumeSerialNumber = info.volumeSerialNumber
    }
}

private struct SecurityInfoJSON: Encodable {
    var ownerSID: String?
    var ownerName: String?
    var groupSID: String?
    var groupName: String?
    var dacl: [AccessControlEntryJSON]?
    var controlFlags: String

    init(_ info: SMBSecurityInfo, resolveSIDs: Bool = false, resolvedNames: [String: String] = [:]) {
        func resolve(_ sid: String?) -> String? {
            guard resolveSIDs, let sid else { return nil }
            return resolvedNames[sid] ?? SMBWellKnownSID.name(for: sid)
        }
        ownerSID = info.ownerSID
        ownerName = resolve(info.ownerSID)
        groupSID = info.groupSID
        groupName = resolve(info.groupSID)
        dacl = info.dacl?.map { AccessControlEntryJSON($0, resolveSIDs: resolveSIDs, resolvedNames: resolvedNames) }
        controlFlags = SMBCLIOutput.hex(info.controlFlags, width: 4)
    }
}

private struct AccessControlEntryJSON: Encodable {
    var type: UInt8
    var flags: String
    var accessMask: String
    var trusteeSID: String?
    var trusteeName: String?

    init(_ ace: SMBAccessControlEntry, resolveSIDs: Bool = false, resolvedNames: [String: String] = [:]) {
        type = ace.type
        flags = SMBCLIOutput.hex(ace.flags, width: 2)
        accessMask = SMBCLIOutput.hex(ace.accessMask, width: 8)
        trusteeSID = ace.trusteeSID
        trusteeName = resolveSIDs
            ? ace.trusteeSID.flatMap { resolvedNames[$0] ?? SMBWellKnownSID.name(for: $0) }
            : nil
    }
}

private struct ShareInfoJSON: Encodable {
    var name: String
    var type: String?
    var comment: String?

    init(_ share: SMBShareInfo) {
        name = share.name
        type = share.type.map { SMBCLIOutput.hex($0, width: 8) }
        comment = share.comment
    }
}

private struct DfsReferralJSON: Encodable {
    var pathConsumed: Int
    var headerFlags: String
    var referrals: [DfsReferralEntryJSON]

    init(_ result: SMBDfsReferralResult) {
        pathConsumed = result.pathConsumed
        headerFlags = SMBCLIOutput.hex(result.headerFlags, width: 8)
        referrals = result.referrals.map(DfsReferralEntryJSON.init)
    }
}

private struct DfsReferralEntryJSON: Encodable {
    var versionNumber: UInt16
    var serverType: UInt16
    var flags: String
    var timeToLive: UInt32
    var dfsPath: String?
    var alternatePath: String?
    var networkAddress: String?

    init(_ referral: SMBDfsReferral) {
        versionNumber = referral.versionNumber
        serverType = referral.serverType
        flags = SMBCLIOutput.hex(referral.flags, width: 4)
        timeToLive = referral.timeToLive
        dfsPath = referral.dfsPath
        alternatePath = referral.alternatePath
        networkAddress = referral.networkAddress
    }
}

private struct ChangeNotifyEventJSON: Encodable {
    var type: String
    var rescanRequired: Bool?
    var changes: [FileChangeJSON]?

    init(_ event: SMBChangeNotifyEvent) {
        switch event {
        case .overflow:
            type = "overflow"
            rescanRequired = true
            changes = nil
        case .changes(let entries):
            type = "changes"
            rescanRequired = nil
            changes = entries.map(FileChangeJSON.init)
        }
    }
}

private struct FileChangeJSON: Encodable {
    var action: String
    var name: String

    init(_ change: SMBFileChange) {
        action = SMBCLIOutput.changeActionName(change.action)
        name = change.name
    }
}
