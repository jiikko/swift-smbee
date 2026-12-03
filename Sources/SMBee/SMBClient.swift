import Dispatch
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

enum SMBDownloadTestSeams {
    /// Lets a deterministic READ test suspend the production decode-return edge.
    @TaskLocal static var beforeReadDecodeFinishForTesting:
        (@Sendable (SMBTransferTicket) -> Task<Void, Never>?)?
    /// Lets deterministic tests hold resume-prefix validation at an async boundary.
    @TaskLocal static var beforeResumePrefixComparison: (@Sendable () async throws -> Void)?
    /// Lets deterministic tests hold after prefix equality has been computed and before it is acted on.
    @TaskLocal static var afterResumePrefixComparison: (@Sendable () async throws -> Void)?
    /// Marks the point at which a validated resume is about to start its append stream.
    @TaskLocal static var beforeResumeAppendConnection: (@Sendable () async throws -> Void)?
    /// Lets deterministic tests exercise cancellation immediately before destination installation.
    @TaskLocal static var beforeDestinationInstall: (@Sendable () async throws -> Void)?
    /// Observes each progress snapshot queued by a READ stream in deterministic error-path tests.
    @TaskLocal static var afterStreamProgressEmittedForTesting: (@Sendable (UInt64) -> Void)?
    /// Marks the error path immediately before it waits for pending progress notifications.
    @TaskLocal static var beforeStreamReadErrorProgressFinishForTesting: (@Sendable () -> Void)?
    /// Marks the point immediately before a captured READ stream error is propagated.
    @TaskLocal static var beforeStreamReadErrorPropagationForTesting: (@Sendable () -> Void)?
    /// Replaces exclusive temporary-file creation in tests, including partial-create failures.
    @TaskLocal static var createTemporaryFile: (@Sendable (URL) throws -> FileHandle)?
}

/// Extracts the `.size` file attribute as `UInt64`. On Darwin the value bridges to `NSNumber`, but on
/// Linux swift-corelibs-foundation it is a plain `Int`, so `as? NSNumber` alone fails there. Handle both.
private func smbFileSizeValue(from attributes: [FileAttributeKey: Any]) -> UInt64? {
    guard let raw = attributes[.size] else { return nil }
    if let number = raw as? NSNumber { return number.uint64Value }
    if let value = raw as? UInt64 { return value }
    if let value = raw as? Int, value >= 0 { return UInt64(value) }
    return nil
}

/// Best-effort detection of changes to an opened upload source. Writes that restore mtime (`utimes`,
/// `touch -r`, or `rsync -t --inplace`), `MAP_SHARED` writes whose timestamp update is deferred, and
/// filesystems with coarse mtime granularity (such as exFAT/FAT) can pass undetected. Comparing
/// device and inode on repeated stats of the same descriptor adds no signal: those values stay fixed,
/// and replacing the path leaves the descriptor reading the old inode. Size and mtime are the only
/// effective fields here.
///
/// `ctime` is deliberately excluded. It advances when mtime is restored, but also for metadata-only
/// changes such as chmod and xattr updates (including Finder tags or quarantine), which could fail
/// an upload while its file contents remain unchanged. Reconsider if upload semantics explicitly
/// make those metadata changes conflicts, or a content-only change signal becomes available without
/// unacceptable upload cost. Content checksums are outside this snapshot's scope.
private struct SMBLocalFileSnapshot: Equatable {
    let device: UInt64
    let inode: UInt64
    let size: UInt64
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64

    init(handle: FileHandle) throws {
        var value = stat()
        guard fstat(handle.fileDescriptor, &value) == 0, value.st_size >= 0 else {
            throw SMBCodecError.invalidValue("unable to inspect local source file")
        }
        device = UInt64(value.st_dev)
        inode = UInt64(value.st_ino)
        size = UInt64(value.st_size)
#if os(Linux)
        modificationSeconds = Int64(value.st_mtim.tv_sec)
        modificationNanoseconds = Int64(value.st_mtim.tv_nsec)
#else
        modificationSeconds = Int64(value.st_mtimespec.tv_sec)
        modificationNanoseconds = Int64(value.st_mtimespec.tv_nsec)
#endif
    }
}

/// Serialized file-backed WRITE source. The transfer owner invokes `nextChunk` one at a time.
private final class SMBLocalUploadSource: @unchecked Sendable {
    private static let fileIOQueue = DispatchQueue(
        label: "SMBee.upload-file-io",
        attributes: .concurrent
    )

    let handle: FileHandle
    let totalBytes: UInt64
    let progress: SMBTransferProgressEmitter
    private(set) var bytesTransferred: UInt64

    init(handle: FileHandle, totalBytes: UInt64, initialOffset: UInt64, progress: SMBTransferProgressEmitter) {
        self.handle = handle
        self.totalBytes = totalBytes
        self.bytesTransferred = initialOffset
        self.progress = progress
    }

    func nextChunk(maximumLength: Int) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { continuation in
            Self.fileIOQueue.async { [self] in
                do {
                    let remaining = totalBytes - bytesTransferred
                    guard remaining > 0 else {
                        continuation.resume(returning: [])
                        return
                    }
                    let length = min(maximumLength, SMBClientSession.localWriteChunkLimit, Int(clamping: remaining))
                    let data = try handle.read(upToCount: length) ?? Data()
                    guard !data.isEmpty else {
                        throw SMBCodecError.invalidValue("local source file ended before its initial size")
                    }
                    bytesTransferred += UInt64(data.count)
                    progress.emit(bytesTransferred: bytesTransferred)
                    continuation.resume(returning: Array(data))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

/// Replaces `destination` (file or directory) with `source`. `replaceItemAt` gives an atomic swap on
/// Darwin, but swift-corelibs-foundation implements it unreliably on Linux — it non-deterministically
/// either throws "file doesn't exist" or returns without actually swapping, leaving the old content.
/// So on Linux use a plain remove + move (loses cross-crash atomicity, which is best-effort anyway).
private func smbReplaceItem(at destination: URL, with source: URL, fileManager: FileManager) throws {
#if canImport(Darwin)
    _ = try fileManager.replaceItemAt(destination, withItemAt: source)
#else
    let backup = destination.deletingLastPathComponent()
        .appendingPathComponent(".(destination.lastPathComponent).smbee-backup-(UUID().uuidString)")
    let hadDestination = fileManager.fileExists(atPath: destination.path)
    if hadDestination { try fileManager.moveItem(at: destination, to: backup) }
    do {
        try fileManager.moveItem(at: source, to: destination)
        if hadDestination { try? fileManager.removeItem(at: backup) }
    } catch {
        if hadDestination, fileManager.fileExists(atPath: backup.path) {
            try? fileManager.moveItem(at: backup, to: destination)
        }
        throw error
    }
#endif
}

func makeSMBDownloadTemporaryFile(
    in directory: URL,
    prefix: String = ".smbee-",
    suffix: String = ".part"
) throws -> (url: URL, handle: FileHandle) {
    let fileManager = FileManager.default
    for _ in 0..<8 {
        let url = directory.appendingPathComponent("\(prefix)\(UUID().uuidString)\(suffix)")
        if let createTemporaryFile = SMBDownloadTestSeams.createTemporaryFile {
            do {
                return (url, try createTemporaryFile(url))
            } catch {
                try? fileManager.removeItem(at: url)
                throw error
            }
        }

        // 0o666 & ~umask keeps the installed destination's mode the same as the previous
        // FileManager.createFile path (typically 0644); a fixed 0o600 hid downloads from
        // group/other readers.
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o666))
        guard descriptor >= 0 else {
            let openError = errno
            if openError == EEXIST { continue }
            // A failed open does not prove this call created the pathname (EMFILE can win over
            // EEXIST), so it must not unlink it.
            throw POSIXError(POSIXErrorCode(rawValue: openError) ?? .EIO)
        }
        return (url, FileHandle(fileDescriptor: descriptor, closeOnDealloc: true))
    }
    throw SMBCodecError.invalidValue("unable to create unique temporary download file")
}

private func smbGlobMatches(_ pattern: String, _ value: String) -> Bool {
    fnmatch(pattern, value, 0) == 0
}

private func recursiveEntryIsIncluded(name: String, relativePath: String, include: [String]) -> Bool {
    guard !include.isEmpty else { return true }
    return include.contains { recursiveGlobMatches($0, name: name, relativePath: relativePath) }
}

private func recursiveEntryIsExcluded(name: String, relativePath: String, exclude: [String]) -> Bool {
    exclude.contains { recursiveGlobMatches($0, name: name, relativePath: relativePath) }
}

private func recursiveGlobMatches(_ pattern: String, name: String, relativePath: String) -> Bool {
    let normalizedPattern = SMBPathSeparator.replacingSeparators(pattern, kind: .backslash, with: "/")
    let normalizedRelativePath = SMBPathSeparator.replacingSeparators(relativePath, kind: .backslash, with: "/")
    return smbGlobMatches(pattern, name)
        || smbGlobMatches(pattern, relativePath)
        || smbGlobMatches(normalizedPattern, name)
        || smbGlobMatches(normalizedPattern, normalizedRelativePath)
}

public struct SMBDirectoryEntry: Equatable, Sendable {
    public var name: String
    public var fileSize: UInt64
    public var isDirectory: Bool
    public var attributes: UInt32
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

public struct SMBFileStat: Equatable, Sendable {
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
    public let controlFlags: UInt16

    public init(ownerSID: String?, groupSID: String?, dacl: [SMBAccessControlEntry]?, controlFlags: UInt16) {
        self.ownerSID = ownerSID
        self.groupSID = groupSID
        self.dacl = dacl
        self.controlFlags = controlFlags
    }
}

public struct SMBAccessControlEntry: Equatable, Sendable {
    public let type: UInt8
    public let flags: UInt8
    public let accessMask: UInt32
    public let trusteeSID: String?

    public init(type: UInt8, flags: UInt8, accessMask: UInt32, trusteeSID: String?) {
        self.type = type
        self.flags = flags
        self.accessMask = accessMask
        self.trusteeSID = trusteeSID
    }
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
    public var type: UInt32?
    public var comment: String?

    public init(name: String, type: UInt32? = nil, comment: String? = nil) {
        self.name = name
        self.type = type
        self.comment = comment
    }
}

struct SMBTreeConnectResult: Equatable, Sendable {
    var treeId: UInt32
    var shareType: UInt8
    var shareFlags: UInt32
    var capabilities: UInt32
    var maximalAccess: UInt32

    var encryptionRequired: Bool {
        (shareFlags & SMBTreeConnectConstants.shareFlagEncryptData) != 0
    }
}

enum SMBTreeConnectConstants {
    static let shareFlagEncryptData: UInt32 = 0x0000_8000
    static let shareCapDFS: UInt32 = 0x0000_0008
}

public struct SMBReadRange: Equatable, Sendable {
    public var offset: UInt64
    public var length: UInt64

    public init(offset: UInt64, length: UInt64) {
        self.offset = offset
        self.length = length
    }
}

enum SMBTransferLimits {
    static func negotiatedChunkSize(localLimit: Int, negotiatedLimit: UInt32, transformOverhead: Int = 0) -> Int {
        let usableNegotiatedLimit = max(0, Int(clamping: negotiatedLimit) - transformOverhead)
        return max(1, min(localLimit, usableNegotiatedLimit))
    }

    static func creditWindowChunkSize(
        localLimit: Int,
        negotiatedLimit: UInt32,
        transformOverhead: Int = 0,
        availableCredits: UInt32
    ) -> Int {
        let negotiated = negotiatedChunkSize(
            localLimit: localLimit,
            negotiatedLimit: negotiatedLimit,
            transformOverhead: transformOverhead
        )
        let usableCredits = max(1, availableCredits)
        let creditLimit = UInt64(usableCredits) * UInt64(SMB2Credit.unitSize)
        return max(1, min(negotiated, Int(min(creditLimit, UInt64(Int.max)))))
    }
}

enum SMBChunkedTransfer {
    static func nextWriteRange(cursor: Int, dataCount: Int, chunkSize: Int) throws -> Range<Int>? {
        guard cursor >= 0, cursor <= dataCount else {
            throw SMBCodecError.invalidValue("write cursor is outside data bounds")
        }
        guard chunkSize > 0 else {
            throw SMBCodecError.invalidValue("write chunk size must be positive")
        }
        guard cursor < dataCount else { return nil }
        let sum = cursor.addingReportingOverflow(chunkSize)
        let end = sum.overflow ? dataCount : min(sum.partialValue, dataCount)
        guard end > cursor, end <= dataCount else {
            throw SMBCodecError.invalidValue("invalid write chunk range")
        }
        return cursor..<end
    }

    static func advancedReadPosition(cursor: UInt64, remaining: UInt64, receivedCount: Int) throws -> (cursor: UInt64, remaining: UInt64) {
        guard receivedCount >= 0 else {
            throw SMBCodecError.invalidValue("read byte count must be non-negative")
        }
        let received = UInt64(receivedCount)
        guard received <= remaining else {
            throw SMBCodecError.invalidValue("SMB read returned more data than requested")
        }
        let nextCursor = cursor.addingReportingOverflow(received)
        guard !nextCursor.overflow else {
            throw SMBCodecError.invalidValue("SMB read offset overflow")
        }
        return (nextCursor.partialValue, remaining - received)
    }
}

private final class SMBReadStreamProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var yielded = false
    private var receivedBytes: UInt64 = 0
    private var yieldedChunkCount = 0
    private var transferProgressEmitter: SMBTransferProgressEmitter?

    var startedYielding: Bool {
        lock.lock()
        defer { lock.unlock() }
        return yielded
    }

    var received: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return receivedBytes
    }

    var chunks: Int {
        lock.lock()
        defer { lock.unlock() }
        return yieldedChunkCount
    }

    func markYielding() {
        lock.lock()
        yielded = true
        lock.unlock()
    }

    func recordReceived(byteCount: Int) {
        lock.lock()
        receivedBytes += UInt64(byteCount)
        yieldedChunkCount += 1
        lock.unlock()
    }

    func installTransferProgressEmitter(_ emitter: SMBTransferProgressEmitter) {
        lock.lock()
        transferProgressEmitter = emitter
        lock.unlock()
    }

    func finishProgressNotifications() async {
        let emitter = lock.withLock { transferProgressEmitter }
        await emitter?.finish()
    }
}

private enum SMBPrefixReadSink: Sendable {
    case accumulate
    case stream(
        progress: SMBReadStreamProgress,
        onChunk: @Sendable ([UInt8]) async throws -> Void
    )
}

/// Delivers coalesced progress on a dedicated queue. At most one pending snapshot is retained; a
/// slow consumer observes monotonic values and the transfer awaits the final delivery.
private final class SMBTransferProgressEmitter: @unchecked Sendable {
    private let totalBytes: UInt64?
    private let onProgress: (@Sendable (SMBTransferProgress) -> Void)?
    private let clock = ContinuousClock()
    private let start: ContinuousClock.Instant
    private let queue = DispatchQueue(label: "SMBee.transfer-progress")
    private let lock = NSLock()
    private var latest: SMBTransferProgress?
    private var drainScheduled = false

    init(totalBytes: UInt64?, onProgress: (@Sendable (SMBTransferProgress) -> Void)?) {
        self.totalBytes = totalBytes
        self.onProgress = onProgress
        self.start = clock.now
    }

    func emit(bytesTransferred: UInt64) {
        guard onProgress != nil else { return }
        let elapsed = start.duration(to: clock.now)
        let components = elapsed.components
        let seconds = Double(components.seconds) + (Double(components.attoseconds) / 1_000_000_000_000_000_000)
        let bytesPerSecond = seconds > 0 ? Double(bytesTransferred) / seconds : 0
        let snapshot = SMBTransferProgress(
            bytesTransferred: bytesTransferred,
            totalBytes: totalBytes,
            bytesPerSecond: bytesPerSecond
        )
        lock.lock()
        latest = snapshot
        if drainScheduled {
            lock.unlock()
            return
        }
        drainScheduled = true
        lock.unlock()
        queue.async { self.drain() }
    }

    func finish() async {
        guard onProgress != nil else { return }
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let snapshot = latest else {
                drainScheduled = false
                lock.unlock()
                return
            }
            latest = nil
            lock.unlock()
            onProgress?(snapshot)
        }
    }
}

private enum SMBWriteTransferProgressDelivery: Sendable {
    case callback(@Sendable (UInt64) -> Void)
    case transferEmitter(SMBTransferProgressEmitter)
}

/// The one-shot recursive directory facades open short-lived wire sessions per file. Keep
/// their action callbacks serialized on one operation-owned session executor for the full walk.
private final class SMBRecursiveActionReporter: @unchecked Sendable {
    private let executor: SMBSessionExecutor
    private let logger: SMBSessionDebugLogger
    private let sessionID: String

    init(label: String) {
        self.executor = SMBSessionExecutor(label: label)
        self.logger = .environment
        self.sessionID = label
    }

    func report(
        _ callback: (@Sendable (SMBRecursiveAction) -> Void)?,
        action: SMBRecursiveAction
    ) async {
        guard let callback else { return }
        let executor = self.executor
        let logger = self.logger
        let sessionID = self.sessionID
        await withTaskExecutorPreference(executor, isolation: nil) {
            await smbRunRecursiveActionCallback(callback, action: action, logger: logger, sessionID: sessionID)
        }
    }
}

@concurrent
private func smbRunRecursiveActionCallback(
    _ callback: @Sendable (SMBRecursiveAction) -> Void,
    action: SMBRecursiveAction,
    logger: SMBSessionDebugLogger,
    sessionID: String
) async {
    let measurement = SMBCallbackDurationMeasurement(
        logger: logger,
        sessionID: sessionID,
        label: "recursive.onAction"
    )
    callback(action)
    measurement.finish()
}

actor SMBDfsReferralCache {
    struct Key: Hashable {
        let host: String
        let port: UInt16
        let path: String
        let credentialIdentity: String
        // A referral fetched over a connection that did not meet a stricter policy must not
        // answer a lookup made under that policy.
        let securityPolicy: SMBSecurityPolicy

        init(host: String, port: UInt16, path: String, credential: SMBCredential, securityPolicy: SMBSecurityPolicy) {
            self.host = host.lowercased()
            self.port = port
            self.path = path.lowercased()
            self.securityPolicy = securityPolicy
            if credential.isAnonymous {
                credentialIdentity = "anonymous"
            } else {
                let mechanism = credential.ntHash == nil ? "password" : "nt-hash"
                credentialIdentity = "\(mechanism):\(credential.domain.lowercased()):\(credential.username.lowercased())"
            }
        }
    }

    private struct Entry {
        let referral: SMBDfsReferralResult
        let expiresAt: Date
    }

    private let maximumEntries: Int
    private var entries: [Key: Entry] = [:]

    init(maximumEntries: Int = 256) {
        precondition(maximumEntries > 0)
        self.maximumEntries = maximumEntries
    }

    func get(_ key: Key) -> SMBDfsReferralResult? {
        guard let entry = entries[key] else { return nil }
        guard entry.expiresAt > Date() else {
            entries.removeValue(forKey: key)
            return nil
        }
        return entry.referral
    }

    func put(_ referral: SMBDfsReferralResult, for key: Key, ttl: UInt32) {
        let now = Date()
        entries = entries.filter { $0.value.expiresAt > now }
        if entries[key] == nil, entries.count >= maximumEntries,
           let evictionKey = entries.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key {
            entries.removeValue(forKey: evictionKey)
        }
        entries[key] = Entry(referral: referral, expiresAt: Date().addingTimeInterval(TimeInterval(ttl)))
    }

    var count: Int { entries.count }
}

private final class SMBDirectoryEntryCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SMBDirectoryEntry] = []

    var entries: [SMBDirectoryEntry] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ entry: SMBDirectoryEntry) {
        lock.lock()
        storage.append(entry)
        lock.unlock()
    }
}

private final class SMBReadAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [UInt8] = []

    var bytes: [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ chunk: [UInt8]) {
        lock.lock()
        storage += chunk
        lock.unlock()
    }
}

private final class SMBDownloadSink: @unchecked Sendable {
    private static let fileIOQueue = DispatchQueue(
        label: "SMBee.download-file-io",
        attributes: .concurrent
    )

    let handle: FileHandle

    init(handle: FileHandle) {
        self.handle = handle
    }

    func write(_ chunk: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Self.fileIOQueue.async { [self] in
                do {
                    try handle.write(contentsOf: Data(chunk))
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

enum SMBClientCloseEvent: Sendable, Equatable {
    case joinedExistingCleanup
    case returnedWithoutJoining
}

public actor SMBClientSession {
    // Keep writes comparable to reads; credit/negotiated limits still clamp this.
    static let localWriteChunkLimit = 1024 * 1024
    private static let closeSetupTimeout: Duration = .seconds(5)

    // Both prefix APIs share this bound. readPrefix needs it because it retains the complete
    // result. For withPrefixReadStream it keeps the prefix API from being used as an unbounded
    // download (issues/070): prefix reads are for small heads (the obaket thumbnail consumer reads
    // at most 4 MiB), and larger reads belong to withReadStream(range:). It does not bound how
    // long the handle stays open — a slow onChunk or server does; only a caller deadline does.
    static let maxPrefixReadLength: UInt64 = 64 * 1024 * 1024

    /// Everything needed to rebuild a dropped connection for opt-in watch resubscribe.
    /// Only sessions created via `connect(...)` carry this; `withTree`-derived sessions do not.
    struct ReconnectInfo: Sendable {
        let host: String
        let port: UInt16
        let share: String
        let credentialProvider: SMBCredentialProvider
        let makeTransport: @Sendable () -> SMBTransport
        let requestTimeout: Duration?
        let requestTimeoutSleeper: @Sendable (Duration) async throws -> Void
        let securityPolicy: SMBSecurityPolicy
    }

    private struct ScopedTree: Sendable {
        let session: SMBSession
        let treeId: UInt32
        let child: SMBClientTreeSession
    }

    private var session: SMBSession
    private var treeId: UInt32
    private let facadeOwner = SMBFacadeOwnerAllocator.make()
    private var childTrees: [UUID: ScopedTree] = [:]
    private var treeSetupSessions: [UUID: SMBSession] = [:]
    private let reconnectInfo: ReconnectInfo?
    private var keepAliveTask: Task<Void, Never>?
    private var isClosed = false
    private var closeTask: Task<Void, Never>?
    private var closeSetupDeadlineTask: Task<Void, Never>?
    private var closeSetupDrainWaiterID: UUID?
    private var closeSetupDrainContinuation: CheckedContinuation<Void, Never>?
    private var closeSetupDeadlineExpired = false
    private let closeSetupDeadlineSleeper: @Sendable (Duration) async throws -> Void
    private var sessionGeneration: UInt64 = 0
    private var reconnectTask: Task<Void, Never>?
    private var reconnectTaskID: UUID?
    private var reconnectWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var reconnectCandidate: (taskID: UUID, session: SMBSession)?

    init(
        session: SMBSession,
        treeId: UInt32,
        reconnectInfo: ReconnectInfo? = nil,
        closeSetupDeadlineSleeper: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) {
        self.session = session
        self.treeId = treeId
        self.reconnectInfo = reconnectInfo
        self.closeSetupDeadlineSleeper = closeSetupDeadlineSleeper
    }

    func retainsAuthenticationCredentialForTesting() async -> Bool {
        await session.retainsAuthenticationCredentialForTesting()
    }

    func wireSessionForTesting() -> SMBSession {
        session
    }

    /// The dialect, signing and encryption of the current connection. After a reconnect this
    /// describes the new connection, which is held to the same `SMBSecurityPolicy`.
    public func negotiatedSecurity() async throws -> SMBNegotiatedSecurity {
        try ensureOpen()
        guard let security = await session.negotiatedSecurity() else {
            throw SMBError.connectionLost(operation: "NEGOTIATED_SECURITY")
        }
        return security
    }

    func facadeOwnerForTesting() -> SMBFacadeOwner {
        facadeOwner
    }

    func installSymbolicLinkReparsePointForTesting(path: String, target: String) async throws {
        try ensureOpen()
        let fileId = try await session.create(treeId: treeId, request: .setReparsePoint(path: path))
        do {
            try await session.setSymbolicLinkReparsePoint(
                treeId: treeId,
                fileId: fileId,
                target: target
            )
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    /// Tear down the current connection and establish a fresh session + tree from the
    /// stored reconnect info. Throws `SMBError.connectionLost` if this session was not
    /// created with reconnect support.
    private func reconnect(
        expectedGeneration: UInt64,
        onRequest: (@Sendable () -> Void)? = nil
    ) async throws {
        onRequest?()
        guard !isClosed else {
            throw SMBError.connectionLost(operation: "RECONNECT")
        }
        guard expectedGeneration == sessionGeneration else { return }
        let waiterID = UUID()
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard !isClosed else {
                    continuation.resume(throwing: SMBError.connectionLost(operation: "RECONNECT"))
                    return
                }
                guard expectedGeneration == sessionGeneration else {
                    continuation.resume()
                    return
                }
                reconnectWaiters[waiterID] = continuation
                guard reconnectTask == nil else { return }
                let taskID = UUID()
                reconnectTaskID = taskID
                reconnectTask = Task {
                    do {
                        try await self.performReconnect(taskID: taskID)
                        self.finishReconnect(taskID: taskID, result: .success(()))
                    } catch {
                        self.finishReconnect(taskID: taskID, result: .failure(error))
                    }
                }
            }
        }, onCancel: {
            Task { await self.cancelReconnectWaiter(waiterID) }
        })
    }

    /// Test entry point keeps deterministic concurrency tests on the same reconnect path.
    func reconnectForTesting(onRequest: @escaping @Sendable () -> Void) async throws {
        try await reconnect(expectedGeneration: sessionGeneration, onRequest: onRequest)
    }

    func reconnectTaskForTesting() -> Task<Void, Never>? {
        reconnectTask
    }

    func treeSetupCountForTesting() -> Int {
        treeSetupSessions.count
    }

    private func performReconnect(taskID: UUID) async throws {
        guard !isClosed else {
            throw SMBError.connectionLost(operation: "RECONNECT")
        }
        guard let info = reconnectInfo else {
            throw SMBError.connectionLost(operation: "RECONNECT")
        }
        let oldSession = session
        await oldSession.closeTransportAndWait(cause: "reconnect_old_session")
        try Task.checkCancellation()
        guard !isClosed else {
            throw SMBError.connectionLost(operation: "RECONNECT")
        }
        let credential = try await info.credentialProvider()
        try Task.checkCancellation()
        guard !isClosed else {
            throw SMBError.connectionLost(operation: "RECONNECT")
        }
        let newSession = SMBSession(
            host: info.host,
            port: info.port,
            credential: credential,
            transport: info.makeTransport(),
            securityPolicy: info.securityPolicy,
            requestTimeout: info.requestTimeout,
            requestTimeoutSleeper: info.requestTimeoutSleeper
        )
        reconnectCandidate = (taskID, newSession)
        do {
            try await newSession.connect()
            try Task.checkCancellation()
            guard !isClosed else {
                throw SMBError.connectionLost(operation: "RECONNECT")
            }
            let newTreeId = try await newSession.treeConnect(share: info.share)
            try Task.checkCancellation()
            guard !isClosed else {
                throw SMBError.connectionLost(operation: "RECONNECT")
            }
            session = newSession
            treeId = newTreeId
            sessionGeneration &+= 1
            reconnectCandidate = nil
        } catch {
            await newSession.closeTransportAndWait(cause: "reconnect_new_session", diagnosticError: error)
            if reconnectCandidate?.taskID == taskID {
                reconnectCandidate = nil
            }
            throw error
        }
    }

    private func finishReconnect(taskID: UUID, result: Result<Void, Error>) {
        guard reconnectTaskID == taskID else { return }
        reconnectTask = nil
        reconnectTaskID = nil
        if reconnectCandidate?.taskID == taskID {
            reconnectCandidate = nil
        }
        let waiters = Array(reconnectWaiters.values)
        reconnectWaiters.removeAll()
        waiters.forEach { $0.resume(with: result) }
    }

    private func cancelReconnectWaiter(_ waiterID: UUID) async {
        guard let continuation = reconnectWaiters.removeValue(forKey: waiterID) else { return }
        continuation.resume(throwing: CancellationError())
        guard reconnectWaiters.isEmpty, let taskID = reconnectTaskID else { return }
        let candidate = reconnectCandidate?.taskID == taskID ? reconnectCandidate?.session : nil
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectTaskID = nil
        reconnectCandidate = nil
        if let candidate {
            await candidate.closeTransportAndWait(cause: "reconnect_cancelled")
        }
    }

    public func close() async {
        await close(onEvent: nil)
    }

    func closeForTesting(onEvent: @escaping @Sendable (SMBClientCloseEvent) -> Void) async {
        await close(onEvent: onEvent)
    }

    private func close(onEvent: (@Sendable (SMBClientCloseEvent) -> Void)?) async {
        if let closeTask {
            guard !SMBOperationTaskContext.hasActiveLease() else {
                onEvent?(.returnedWithoutJoining)
                return
            }
            onEvent?(.joinedExistingCleanup)
            await closeTask.value
            return
        }
        guard !isClosed else {
            onEvent?(.returnedWithoutJoining)
            return
        }

        isClosed = true
        let closingSession = session
        let closingTreeId = treeId
        let closingChildren = Array(childTrees.values)
        let waiters = Array(reconnectWaiters.values)
        reconnectWaiters.removeAll()
        waiters.forEach { $0.resume(throwing: SMBError.connectionLost(operation: "RECONNECT")) }
        let candidateSession = reconnectCandidate?.session
        self.reconnectCandidate = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectTaskID = nil
        let keepAliveTask = self.keepAliveTask
        self.keepAliveTask = nil
        keepAliveTask?.cancel()

        await closingSession.registerFacade(owner: facadeOwner)
        for child in closingChildren {
            await child.child.prepareCloseIntentIfMatching(
                session: child.session,
                treeId: child.treeId
            )
        }
        let task = Task {
            let disposition = await closingSession.closeFacade(
                owner: facadeOwner,
                joinEvenInsideLease: true,
                sessionCloseBarrierDeadline: true
            ) {
                await self.performClose(
                    session: closingSession,
                    treeId: closingTreeId,
                    candidateSession: candidateSession,
                    keepAliveTask: keepAliveTask
                )
                return .success
            }
            if case .joined(.failed) = disposition {
                await closingSession.closeTransportAndWait(
                    cause: "client_close_operation_barrier_timeout",
                    diagnosticError: SMBTransportError.timedOut
                )
            }
        }
        closeTask = task
        guard !SMBOperationTaskContext.hasActiveLease() else {
            onEvent?(.returnedWithoutJoining)
            return
        }
        await task.value
    }

    private func performClose(
        session closingSession: SMBSession,
        treeId closingTreeId: UInt32,
        candidateSession: SMBSession?,
        keepAliveTask: Task<Void, Never>?
    ) async {
        if let candidateSession {
            await candidateSession.closeTransportAndWait(cause: "client_close_during_reconnect")
        }
        await waitForTreeSetupsOrCloseDeadline()
        await keepAliveTask?.value
        let cancelledRequestsDrained = await closingSession.drainCancelledRequestsBeforeDisconnect()

        let children = Array(childTrees.values)
        childTrees.removeAll()
        for child in children {
            await child.child.closeIfMatching(session: child.session, treeId: child.treeId)
        }
        guard cancelledRequestsDrained else { return }
        await closingSession.disconnect(treeId: closingTreeId)
    }

    private func waitForTreeSetupsOrCloseDeadline() async {
        guard !treeSetupSessions.isEmpty else { return }
        let waiterID = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            closeSetupDrainWaiterID = waiterID
            closeSetupDrainContinuation = continuation
            closeSetupDeadlineTask = Task {
                do {
                    try await self.closeSetupDeadlineSleeper(Self.closeSetupTimeout)
                } catch {
                    guard !Task.isCancelled else { return }
                }
                await self.closeTreeSetupDeadlineDidFire(waiterID: waiterID)
            }
        }
    }

    private func closeTreeSetupDeadlineDidFire(waiterID: UUID) async {
        guard closeSetupDrainWaiterID == waiterID,
              let continuation = closeSetupDrainContinuation
        else {
            return
        }
        closeSetupDrainWaiterID = nil
        closeSetupDrainContinuation = nil
        closeSetupDeadlineTask = nil
        closeSetupDeadlineExpired = true
        let setupSessions = Array(treeSetupSessions.values)
        for setupSession in setupSessions {
            await setupSession.closeTransport(cause: "client_close_tree_setup_deadline")
        }
        continuation.resume()
    }

    private func finishTreeSetup(_ setupID: UUID) {
        treeSetupSessions[setupID] = nil
        guard treeSetupSessions.isEmpty,
              let continuation = closeSetupDrainContinuation
        else {
            return
        }
        closeSetupDrainWaiterID = nil
        closeSetupDrainContinuation = nil
        closeSetupDeadlineTask?.cancel()
        closeSetupDeadlineTask = nil
        continuation.resume()
    }

    public func echo() async throws {
        try ensureOpen()
        try await session.echo()
    }

    /// Hold an SMB2 byte-range lock on `path` while `body` runs.
    ///
    /// The lock is taken on a dedicated open handle and released (UNLOCK + CLOSE) when `body`
    /// returns or throws. SMB byte-range locks are per-open-handle: an exclusive lock taken here
    /// also blocks this session's own read/write operations on the locked range, because those
    /// operations open their own handles. Use `shared: true` to coordinate readers.
    ///
    /// - Parameters:
    ///   - offset: Byte offset of the locked range.
    ///   - length: Byte length of the locked range.
    ///   - shared: `true` for a shared (read) lock, `false` for an exclusive lock.
    ///   - failImmediately: `true` to fail with `SMBError.lockConflict` instead of blocking
    ///     when the range is already locked by another open.
    public func withFileLock<T: Sendable>(
        path: String,
        offset: UInt64,
        length: UInt64,
        shared: Bool = false,
        failImmediately: Bool = true,
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        try ensureOpen()
        let fileId = try await session.create(treeId: treeId, request: .byteRangeLock(path: path))
        do {
            try await session.lock(
                treeId: treeId,
                fileId: fileId,
                elements: [.lock(offset: offset, length: length, shared: shared, failImmediately: failImmediately)]
            )
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
        do {
            let result = try await body()
            try? await session.lock(treeId: treeId, fileId: fileId, elements: [.unlock(offset: offset, length: length)])
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            return result
        } catch {
            try? await session.lock(treeId: treeId, fileId: fileId, elements: [.unlock(offset: offset, length: length)])
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    /// Start sending periodic authenticated SMB2 ECHO requests for this persistent session.
    /// If an ECHO fails, the underlying transport is closed and the keepalive loop stops.
    public func startKeepAlive(interval: Duration = .seconds(60)) throws {
        try ensureOpen()
        guard interval > .zero, interval <= .seconds(7 * 24 * 60 * 60) else {
            throw SMBCodecError.invalidValue("keep-alive interval must be greater than zero and at most 7 days")
        }
        keepAliveTask?.cancel()
        let session = session
        keepAliveTask = Task {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
                    try Task.checkCancellation()
                    try await session.echo()
                } catch is CancellationError {
                    break
                } catch {
                    await session.closeTransportAndWait(cause: "keepalive_echo", diagnosticError: error)
                    break
                }
            }
        }
    }

    /// Stop the periodic keepalive task if one is active.
    public func stopKeepAlive() {
        keepAliveTask?.cancel()
        keepAliveTask = nil
    }

    public func withTree<T: Sendable>(
        share: String,
        operation: @Sendable (SMBClientTreeSession) async throws -> T
    ) async throws -> T {
        try ensureOpen()
        let setupID = UUID()
        let setupSession = session
        treeSetupSessions[setupID] = setupSession
        let childTreeId: UInt32
        do {
            childTreeId = try await setupSession.treeConnect(share: share)
        } catch {
            finishTreeSetup(setupID)
            throw error
        }
        guard !(isClosed && closeSetupDeadlineExpired) else {
            finishTreeSetup(setupID)
            throw SMBError.connectionLost(operation: "SESSION")
        }
        guard let childIdentity = await setupSession.treeIdentity(treeId: childTreeId) else {
            finishTreeSetup(setupID)
            throw SMBError.protocolError("TREE_CONNECT did not publish its Tree identity")
        }
        let childOwner = SMBFacadeOwnerAllocator.make()
        await setupSession.registerFacade(owner: facadeOwner)
        await setupSession.registerFacade(owner: childOwner, parent: facadeOwner)
        let child = SMBClientTreeSession(
            session: setupSession,
            treeId: childTreeId,
            treeIdentity: childIdentity,
            facadeOwner: childOwner
        )
        let childID = UUID()
        // The child retains the exact wire session and TreeId that TREE_CONNECT returned, so
        // close cannot accidentally apply a stale TreeId to a replacement reconnect session.
        childTrees[childID] = ScopedTree(session: setupSession, treeId: childTreeId, child: child)
        finishTreeSetup(setupID)
        guard !isClosed else {
            throw SMBError.connectionLost(operation: "SESSION")
        }
        guard let parentLease = await setupSession.acquireOperationLease(owner: facadeOwner, tree: nil) else {
            let cleanup = await child.closeReporting(joinEvenInsideLease: true)
            childTrees[childID] = nil
            await setupSession.retireFacade(owner: childOwner)
            if case .failed(let reason) = cleanup {
                throw SMBError.cleanupFailed(resource: .tree(treeId: childTreeId), underlying: reason)
            }
            throw SMBError.treeUnavailable(treeId: childTreeId, operation: "withTree")
        }
        guard let childLease = await setupSession.acquireOperationLease(owner: childOwner, tree: childIdentity) else {
            await setupSession.releaseOperationLease(parentLease)
            let cleanup = await child.closeReporting(joinEvenInsideLease: true)
            childTrees[childID] = nil
            await setupSession.retireFacade(owner: childOwner)
            if case .failed(let reason) = cleanup {
                throw SMBError.cleanupFailed(resource: .tree(treeId: childTreeId), underlying: reason)
            }
            throw SMBError.treeUnavailable(treeId: childTreeId, operation: "withTree")
        }

        let bodyResult: Result<T, Error> = await SMBOperationTaskContext.withLease(parentLease) {
            await SMBOperationTaskContext.withLease(childLease) {
                do { return .success(try await operation(child)) } catch { return .failure(error) }
            }
        }
        await setupSession.releaseOperationLease(childLease)
        await setupSession.releaseOperationLease(parentLease)
        let cleanup = await child.closeReporting(joinEvenInsideLease: true)
        childTrees[childID] = nil
        await setupSession.retireFacade(owner: childOwner)
        if let operationContext = SMBOperationDeadline.operationContext,
           Task.isCancelled,
           operationContext.now() >= operationContext.deadline {
            throw SMBTransportError.timedOut
        }
        switch bodyResult {
        case .failure(let bodyError):
            throw bodyError
        case .success(let value):
            if Task.isCancelled { throw CancellationError() }
            if case .failed(let reason) = cleanup {
                throw SMBError.cleanupFailed(resource: .tree(treeId: childTreeId), underlying: reason)
            }
            return value
        }
    }

    /// Enumerate shares over IPC$ using this authenticated session.
    ///
    /// The temporary IPC$ tree is disconnected when enumeration completes; the
    /// session's original tree remains usable for subsequent operations.
    public func listShares() async throws -> [SMBShareInfo] {
        try await withTree(share: "IPC$") { tree in
            try await tree.listShares()
        }
    }

    /// Resolve DFS referral metadata through a scoped DFS-root tree on this session.
    public func dfsReferral(share: String, path: String) async throws -> SMBDfsReferralResult {
        try await withTree(share: share) { tree in
            try await tree.dfsReferral(path: path)
        }
    }

    public func list(path: String = "") async throws -> [SMBDirectoryEntry] {
        let collector = SMBDirectoryEntryCollector()
        try await withDirectoryStream(path: path) { entry in
            collector.append(entry)
        }
        return collector.entries
    }

    /// Resolve the server-side directory entry for `path` by querying its parent
    /// directory with the leaf name as the QUERY_DIRECTORY search pattern.
    ///
    /// On case-insensitive (case-preserving) shares — the Windows / macOS / Samba
    /// default — the server matches the pattern case-insensitively and returns the
    /// entry under its **canonical (case-preserved) name**. This is the cheap
    /// (single round-trip, no full listing) way to recover the canonical name after
    /// a write that was issued with a differently-cased path; `SMBFileStat` and the
    /// SMB2 CREATE response do not carry it.
    ///
    /// Only `SMBClientSession` provides this: the caller that needs canonical names
    /// (obaket's SMB adapter, issue 505) drives every write through a persistent
    /// session, and `SMBClientTreeSession` exists for scoped one-off trees (IPC$
    /// share enumeration, DFS referral) that never write. Add the tree-session
    /// counterpart when a consumer actually writes through a scoped tree.
    ///
    /// **The parent is enumerated in full and matched client-side.** Using the leaf
    /// as a QUERY_DIRECTORY search pattern would be cheaper, but the match is
    /// performed by the *server* and MS-SMB2 does not specify its semantics: macOS
    /// shares answer a `report.txt` pattern with an entry whose FileName is the
    /// requested spelling rather than the stored `Report.TXT` (measured 2026-08-19
    /// against a real share), which silently defeats the entire purpose of this
    /// call. Only a client-side comparison against the enumerated names is
    /// trustworthy across servers.
    ///
    /// Returns nil for the share root (no leaf to resolve) and when no entry
    /// matches. Names are compared byte-for-byte first, then by canonical equivalence, then
    /// case-insensitively within the same Unicode normalization form, then case- and
    /// normalization-insensitively.
    public func directoryEntry(matching path: String) async throws -> SMBDirectoryEntry? {
        try ensureOpen()
        let components = SMBPathSeparator.split(path, kind: .smb)
        guard let leaf = components.last else { return nil }
        guard !components.contains("."), !components.contains("..") else {
            throw SMBCodecError.invalidValue("SMB path must not contain . or .. components")
        }
        let parent = components.dropLast().joined(separator: "/")
        return try await directoryEntry(inParent: parent, leaf: leaf)
    }

    private func directoryEntry(inParent parent: String, leaf: String) async throws -> SMBDirectoryEntry? {
        let fileId = try await session.create(treeId: treeId, path: parent, directory: true)
        do {
            let collector = SMBDirectoryEntryCollector()
            try await session.queryDirectory(treeId: treeId, fileId: fileId) { entry in
                collector.append(entry)
            }
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            return SMBDirectoryEntrySelection.entry(matching: leaf, from: collector.entries)
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    /// - Parameter onEntry: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public func withDirectoryStream(
        path: String = "",
        onEntry: @escaping @Sendable (SMBDirectoryEntry) async throws -> Void
    ) async throws {
        try ensureOpen()
        let fileId = try await session.create(treeId: treeId, path: path, directory: true)
        do {
            try await session.queryDirectory(treeId: treeId, fileId: fileId, onEntry: onEntry)
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    /// Watch `path` for changes, delivering each event to `onChange` until the task is
    /// cancelled.
    ///
    /// A finite receive timeout on this session's POSIX transport also applies while the
    /// reader waits for a long-poll CHANGE_NOTIFY response. If no data arrives before that
    /// timeout, the receive failure closes the session and affects its other operations.
    /// Use a dedicated watch session created with `timeout: nil` to avoid this; ordinary
    /// requests on a separate session remain bounded by `requestTimeout`. See
    /// <doc:SessionsAndTrees> for transport selection details.
    ///
    /// - Parameter autoReconnect: when true and this session was created via `connect(...)`,
    ///   a dropped connection (transport failure / connection lost) triggers a reconnect and
    ///   the watch resubscribes, rather than propagating the error. Because CHANGE_NOTIFY only
    ///   reports changes while a subscription is registered, events that occur during the
    ///   reconnect gap are missed; a `.overflow` (full rescan) event is delivered after each
    ///   successful resubscribe so callers can reconcile. Cancellation and non-connection
    ///   errors always propagate.
    /// - Parameter maxReconnectAttempts: consecutive reconnect failures tolerated before the
    ///   last error propagates. Reset to zero after any successful resubscribe.
    /// - Parameter onChange: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public func withChangeNotifications(
        path: String = "",
        filter: SMBChangeNotifyFilter = .default,
        watchTree: Bool = false,
        autoReconnect: Bool = false,
        maxReconnectAttempts: Int = 5,
        onChange: @escaping @Sendable (SMBChangeNotifyEvent) async throws -> Void
    ) async throws {
        try ensureOpen()
        var reconnectAttempts = 0
        while true {
            guard !isClosed else { return }
            try Task.checkCancellation()
            let watchedSession = session
            let watchedTreeId = treeId
            let watchedGeneration = sessionGeneration
            do {
                let fileId = try await watchedSession.create(
                    treeId: watchedTreeId,
                    request: .changeNotify(path: path)
                )
                guard !isClosed else {
                    await watchedSession.bestEffortClose(treeId: watchedTreeId, fileId: fileId)
                    return
                }
                do {
                    try await watchedSession.changeNotify(
                        treeId: watchedTreeId,
                        fileId: fileId,
                        filter: filter,
                        watchTree: watchTree,
                        shouldContinue: { await self.isWatchingOpen() },
                        onChange: onChange
                    )
                    await watchedSession.bestEffortClose(treeId: watchedTreeId, fileId: fileId)
                    return
                } catch {
                    await watchedSession.bestEffortClose(treeId: watchedTreeId, fileId: fileId)
                    throw error
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard !isClosed else { return }
                guard autoReconnect, reconnectInfo != nil, Self.isReconnectable(error) else {
                    throw error
                }
                try Task.checkCancellation()
                do {
                    try await reconnect(expectedGeneration: watchedGeneration)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    guard !isClosed else { return }
                    reconnectAttempts += 1
                    if reconnectAttempts >= maxReconnectAttempts {
                        throw error
                    }
                    continue
                }
                guard !isClosed else { return }
                reconnectAttempts = 0
                // The subscription lapsed during the reconnect; signal a full rescan before
                // resubscribing so the caller can reconcile any changes missed in the gap.
                try await session.invokeAsyncUserCallback(label: "watch.onChange.overflow") {
                    try await onChange(.overflow)
                }
            }
        }
    }

    /// Connection-loss errors that justify a watch reconnect (vs. propagating).
    private static func isReconnectable(_ error: Error) -> Bool {
        switch error {
        case SMBError.connectionLost, SMBError.transport, SMBError.networkNameDeleted:
            return true
        case SMBTransportError.connectionClosed, SMBTransportError.timedOut:
            return true
        case SMBTransportError.socketFailure:
            return true
        default:
            return false
        }
    }

    private func isWatchingOpen() -> Bool {
        !isClosed
    }

    public func stat(path: String) async throws -> SMBFileStat {
        try ensureOpen()
        let fileId = try await session.createForMetadata(treeId: treeId, path: path)
        do {
            let stat = try await session.queryInfo(treeId: treeId, fileId: fileId)
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            return stat
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    public func readlink(path: String) async throws -> SMBReparsePoint {
        try ensureOpen()
        let fileId = try await session.create(treeId: treeId, request: .reparsePoint(path: path))
        do {
            let reparsePoint = try await session.reparsePoint(treeId: treeId, fileId: fileId)
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            return reparsePoint
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    public func securityInfo(path: String) async throws -> SMBSecurityInfo {
        try ensureOpen()
        let fileId = try await session.create(treeId: treeId, request: .querySecurity(path: path))
        do {
            let info = try await session.querySecurityInfo(treeId: treeId, fileId: fileId)
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            return info
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    public func setSecurityInfo(path: String, dacl: [SMBAccessControlEntry], force: Bool = false) async throws {
        try await setSecurityInfo(path: path, ownerSID: nil, groupSID: nil, dacl: dacl, force: force)
    }

    /// Write the provided security descriptor components. Non-nil components are set
    /// (AdditionalInformation OWNER/GROUP/DACL bits); nil components are left untouched
    /// by the server. Setting owner/group requires WRITE_OWNER access on the open and,
    /// for arbitrary owners, server-side privilege — setting the caller's own SID is the
    /// portable case. SACL is intentionally unsupported (requires SeSecurityPrivilege).
    public func setSecurityInfo(
        path: String,
        ownerSID: String?,
        groupSID: String?,
        dacl: [SMBAccessControlEntry]?,
        force: Bool = false
    ) async throws {
        try ensureOpen()
        if let dacl {
            try SMB2SetInfo.validateWritableDACL(dacl, force: force)
        }
        let includeOwner = ownerSID != nil || groupSID != nil
        let fileId = try await session.create(treeId: treeId, request: .setSecurity(path: path, includeOwner: includeOwner))
        do {
            try await session.setSecurityInfo(
                treeId: treeId,
                fileId: fileId,
                ownerSID: ownerSID,
                groupSID: groupSID,
                dacl: dacl,
                force: force
            )
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    /// Mark `path` as a sparse file (FSCTL_SET_SPARSE). Idempotent on servers that
    /// already treat the file as sparse.
    public func setSparse(path: String, sparse: Bool = true) async throws {
        try ensureOpen()
        let fileId = try await session.create(treeId: treeId, request: .sparse(path: path))
        do {
            try await session.setSparse(treeId: treeId, fileId: fileId, sparse: sparse)
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    /// Zero (punch a hole in) `[offset, offset+length)` via FSCTL_SET_ZERO_DATA. On a sparse
    /// file this deallocates whole clusters; otherwise it writes zeroes. Call `setSparse`
    /// first to reclaim space.
    public func zeroRange(path: String, offset: UInt64, length: UInt64) async throws {
        try ensureOpen()
        let fileId = try await session.create(treeId: treeId, request: .sparse(path: path))
        do {
            try await session.setZeroData(treeId: treeId, fileId: fileId, offset: offset, length: length)
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    /// Query the allocated (non-hole) byte ranges within `[offset, offset+length)` via
    /// FSCTL_QUERY_ALLOCATED_RANGES. An empty result means the region is fully sparse.
    public func allocatedRanges(path: String, offset: UInt64 = 0, length: UInt64) async throws -> [SMBAllocatedRange] {
        try ensureOpen()
        let fileId = try await session.create(treeId: treeId, request: .sparse(path: path))
        do {
            let ranges = try await session.queryAllocatedRanges(treeId: treeId, fileId: fileId, offset: offset, length: length)
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            return ranges
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    public func volumeInfo() async throws -> SMBVolumeInfo {
        try ensureOpen()
        let fileId = try await session.create(treeId: treeId, path: "", directory: true)
        do {
            let info = try await session.volumeInfo(treeId: treeId, fileId: fileId)
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            return info
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    /// - Parameter knownSize: `withReadStream(path:range:knownSize:...)` と同じ意味
    ///   (渡すと QUERY_INFO を送らない)。
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public func read(
        path: String,
        range: SMBReadRange? = nil,
        knownSize: UInt64? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws -> [UInt8] {
        try ensureOpen()
        let fileId = try await session.create(treeId: treeId, path: path, directory: false)
        let progress = SMBReadStreamProgress()
        do {
            let size = try await resolvedSize(knownSize: knownSize, fileId: fileId)
            let (start, requested) = try readBounds(size: size, range: range, sizeIsCallerProvided: knownSize != nil)
            let data = try await SMBClient.readAll(
                session: session,
                treeId: treeId,
                fileId: fileId,
                offset: start,
                length: requested,
                progress: progress,
                onProgress: onProgress
            )
            guard UInt64(data.count) == requested else {
                throw SMBCodecError.invalidValue("short SMB read: expected \(requested) bytes, got \(data.count)")
            }
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            await progress.finishProgressNotifications()
            return data
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            await progress.finishProgressNotifications()
            throw error
        }
    }

    /// - Parameter knownSize: 呼び出し側が既に知っているファイルサイズ。渡すと EOF
    ///   クランプのための **QUERY_INFO を送らない** (往復 1 回の削減)。listing で size を
    ///   得ている consumer が、同一ファイルを複数の range に分けて読むときに効く
    ///   (`issues/067` の「動画 range read profile」)。値が実サイズより大きい場合は
    ///   short read として loud に失敗する (`resolvedSize` の doc 参照)。
    /// - Parameter operationTimeout: Deadline from CREATE through all READs and CLOSE.
    /// - Parameter onChunk: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public nonisolated func withReadStream(
        path: String,
        range: SMBReadRange? = nil,
        knownSize: UInt64? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil,
        operationTimeout: Duration? = nil,
        onChunk: @escaping @Sendable ([UInt8]) async throws -> Void
    ) async throws {
        let progress = SMBReadStreamProgress()
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            do {
                try await self.withReadStreamCore(
                    path: path,
                    range: range,
                    knownSize: knownSize,
                    onProgress: onProgress,
                    progress: progress,
                    onChunk: onChunk
                )
            } catch {
                await progress.finishProgressNotifications()
                throw error
            }
            await progress.finishProgressNotifications()
        }
    }

    private func withReadStreamCore(
        path: String,
        range: SMBReadRange?,
        knownSize: UInt64?,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)?,
        progress: SMBReadStreamProgress,
        onChunkIsUserCallback: Bool = true,
        onChunk: @escaping @Sendable ([UInt8]) async throws -> Void
    ) async throws {
        try ensureOpen()
        try Task.checkCancellation()
        let fileId = try await session.create(treeId: treeId, path: path, directory: false)
        do {
            let size = try await resolvedSize(knownSize: knownSize, fileId: fileId)
            let (start, requested) = try readBounds(size: size, range: range, sizeIsCallerProvided: knownSize != nil)
            try await SMBClient.streamRead(
                session: session,
                treeId: treeId,
                fileId: fileId,
                offset: start,
                length: requested,
                progress: progress,
                onProgress: onProgress,
                onChunkIsUserCallback: onChunkIsUserCallback,
                onChunk: onChunk
            )
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            if progress.startedYielding, error.isSMBConnectionLoss {
                throw SMBError.connectionLost(operation: "READ")
            }
            throw error
        }
    }

    /// Read up to `maxLength` bytes from offset zero without issuing QUERY_INFO.
    ///
    /// A short success is treated as a best-effort EOF indication: it is not proof of the
    /// file size, but it ends this operation immediately and returns the bytes received.
    /// This API is intentionally session-only for now; the static facade and provider
    /// overloads are omitted because consumers use a persistent `SMBClientSession`.
    /// No `onProgress` is accepted because `maxLength` is not the actual file size and would
    /// report misleading completion for a shorter file.
    ///
    /// - Throws: If `maxLength` exceeds the in-memory accumulation limit.
    public func readPrefix(path: String, maxLength: UInt64) async throws -> [UInt8] {
        try ensureOpen()
        // The zero-length early return below skips every wire call, so this is the only
        // point where a pre-cancelled task gets rejected instead of "succeeding" with [].
        try Task.checkCancellation()
        guard maxLength <= Self.maxPrefixReadLength else {
            throw SMBCodecError.invalidValue("prefix read exceeds the in-memory limit")
        }
        guard maxLength > 0 else { return [] }

        let fileId = try await session.create(treeId: treeId, path: path, directory: false)
        do {
            let data = try await SMBClient.prefixRead(
                session: session,
                treeId: treeId,
                fileId: fileId,
                maxLength: maxLength,
                sink: .accumulate
            )
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            return data
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    /// Stream a best-effort prefix from offset zero without issuing QUERY_INFO.
    ///
    /// A short success is not proof of the file size and ends the operation immediately.
    /// `maxLength` shares `readPrefix`'s limit even though nothing is accumulated, so this API is
    /// not used as an unbounded download; use `withReadStream(range:)` for larger reads. A connection
    /// loss after a chunk was yielded is normalized to `SMBError.connectionLost(operation: "READ")`.
    ///
    /// There is no built-in operation timeout (the same holds for `withReadStream`). A caller that
    /// needs a deadline wraps this call in `SMBOperationDeadline.run(timeout:)`: the cancellation it
    /// raises is observed after each chunk and by an in-flight READ, and the handle is then closed
    /// best-effort. If that CLOSE gets no response either, the session tears down the whole
    /// transport after its cleanup timeout, so the call can return up to that much later than the
    /// deadline and other operations on the same session fail too. A timeout parameter here could
    /// not do more: `SMBOperationDeadline` waits for the operation task, so an `onChunk` that ignores
    /// cancellation still keeps this call (and the handle) alive.
    ///
    /// - Throws: If `maxLength` exceeds the prefix read limit, before any request is sent.
    /// - Parameter onChunk: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public func withPrefixReadStream(
        path: String,
        maxLength: UInt64,
        onChunk: @escaping @Sendable ([UInt8]) async throws -> Void
    ) async throws {
        try ensureOpen()
        // Same as readPrefix: reject a pre-cancelled task before the zero-length early return.
        try Task.checkCancellation()
        guard maxLength <= Self.maxPrefixReadLength else {
            throw SMBCodecError.invalidValue("prefix stream exceeds the prefix read limit; use withReadStream(range:)")
        }
        guard maxLength > 0 else { return }

        let progress = SMBReadStreamProgress()
        let fileId = try await session.create(treeId: treeId, path: path, directory: false)
        do {
            _ = try await SMBClient.prefixRead(
                session: session,
                treeId: treeId,
                fileId: fileId,
                maxLength: maxLength,
                sink: .stream(progress: progress, onChunk: onChunk)
            )
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            if progress.startedYielding, error.isSMBConnectionLoss {
                throw SMBError.connectionLost(operation: "READ")
            }
            throw error
        }
    }

    public func makeDirectory(path: String) async throws {
        try ensureOpen()
        let fileId = try await session.create(treeId: treeId, request: .makeDirectory(path: path))
        try await session.closeCreatedHandle(treeId: treeId, fileId: fileId)
    }

    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public func upload(
        path: String,
        data: [UInt8],
        overwrite: Bool = true,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try ensureOpen()
        let fileId = try await session.create(treeId: treeId, request: .upload(path: path, overwrite: overwrite))
        do {
            try await session.write(treeId: treeId, fileId: fileId, data: data, onProgress: onProgress)
            try await session.flush(treeId: treeId, fileId: fileId)
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    /// Upload bytes supplied asynchronously. The supplier receives the current credit-aware
    /// maximum chunk size for each request. Returning an empty chunk completes the byte stream.
    /// Progress is emitted after the supplier returns a non-empty chunk and before its WRITE is sent.
    /// - Parameter nextChunk: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public func upload(
        path: String,
        overwrite: Bool = true,
        totalBytes: UInt64,
        nextChunk: @escaping @Sendable (Int) async throws -> [UInt8],
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try ensureOpen()
        let fileId = try await session.create(treeId: treeId, request: .upload(path: path, overwrite: overwrite))
        let progress = SMBTransferProgressEmitter(totalBytes: totalBytes, onProgress: onProgress)
        let progressDelivery: SMBWriteTransferProgressDelivery?
        if onProgress == nil {
            progressDelivery = nil
        } else {
            progressDelivery = .transferEmitter(progress)
        }
        do {
            try await session.write(
                treeId: treeId,
                fileId: fileId,
                offset: 0,
                nextChunk: nextChunk,
                progressDelivery: progressDelivery
            )
            await progress.finish()
            try await session.flush(treeId: treeId, fileId: fileId)
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    /// Download a file using this already-connected session.
    /// - Parameter operationTimeout: Deadline from temporary-file creation through stream cleanup and installation.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public nonisolated func download(
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        operationTimeout: Duration? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await self.downloadCore(
                path: path,
                localFile: localFile,
                overwrite: overwrite,
                onProgress: onProgress
            )
        }
    }

    private func downloadCore(
        path: String,
        localFile: URL,
        overwrite: Bool,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)?
    ) async throws {
        try ensureOpen()
        try Task.checkCancellation()
        if !overwrite && FileManager.default.fileExists(atPath: localFile.path) {
            throw SMBCodecError.invalidValue("local destination already exists")
        }
        let fileManager = FileManager.default
        let temporary = localFile.deletingLastPathComponent()
        let temporaryFile = try makeSMBDownloadTemporaryFile(in: temporary)
        let temporaryURL = temporaryFile.url
        defer { try? fileManager.removeItem(at: temporaryURL) }
        let handle = temporaryFile.handle
        defer { try? handle.close() }
        let sink = SMBDownloadSink(handle: handle)
        let progress = SMBReadStreamProgress()
        do {
            try await withReadStreamCore(
                path: path,
                range: nil,
                knownSize: nil,
                onProgress: onProgress,
                progress: progress,
                onChunkIsUserCallback: false
            ) { chunk in
                try await sink.write(chunk)
            }
        } catch {
            try? handle.close()
            try? fileManager.removeItem(at: temporaryURL)
            SMBDownloadTestSeams.beforeStreamReadErrorProgressFinishForTesting?()
            await progress.finishProgressNotifications()
            SMBDownloadTestSeams.beforeStreamReadErrorPropagationForTesting?()
            throw error
        }
        do {
            try handle.close()
            try await SMBDownloadTestSeams.beforeDestinationInstall?()
            try Task.checkCancellation()
            if fileManager.fileExists(atPath: localFile.path) {
                try smbReplaceItem(at: localFile, with: temporaryURL, fileManager: fileManager)
            } else {
                try fileManager.moveItem(at: temporaryURL, to: localFile)
            }
        } catch {
            try? handle.close()
            try? fileManager.removeItem(at: temporaryURL)
            await progress.finishProgressNotifications()
            throw error
        }
        await progress.finishProgressNotifications()
    }

    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public func upload(
        path: String,
        fileURL: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try ensureOpen()
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let sourceSnapshot = try SMBLocalFileSnapshot(handle: handle)
        let totalBytes = sourceSnapshot.size
        let remoteSize: UInt64
        var fileId: [UInt8]
        if resume {
            do {
                fileId = try await session.create(treeId: treeId, request: .uploadResume(path: path))
                remoteSize = try await session.queryInfo(treeId: treeId, fileId: fileId).size
            } catch SMBError.notFound {
                remoteSize = 0
                fileId = try await session.create(treeId: treeId, request: .upload(path: path, overwrite: true))
            }
            guard remoteSize <= totalBytes else {
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                throw SMBCodecError.invalidValue("remote file is larger than local source")
            }
        } else {
            remoteSize = 0
            fileId = try await session.create(treeId: treeId, request: .upload(path: path, overwrite: overwrite))
        }
        let progress = SMBTransferProgressEmitter(totalBytes: totalBytes, onProgress: onProgress)
        let source = SMBLocalUploadSource(
            handle: handle,
            totalBytes: totalBytes,
            initialOffset: remoteSize,
            progress: progress
        )
        do {
            if remoteSize > 0 {
                try handle.seek(toOffset: 0)
                var compared: UInt64 = 0
                while compared < remoteSize {
                    let requested = min(remoteSize - compared, UInt64(Self.localWriteChunkLimit))
                    let remote = try await session.readChunk(
                        treeId: treeId,
                        fileId: fileId,
                        offset: compared,
                        length: requested
                    )
                    let local = try handle.read(upToCount: remote.count) ?? Data()
                    guard !remote.isEmpty, local.count == remote.count, Array(local) == remote else {
                        throw SMBCodecError.invalidValue("remote upload resume prefix does not match local source")
                    }
                    compared += UInt64(remote.count)
                }
                let verifiedSize = try await session.queryInfo(treeId: treeId, fileId: fileId).size
                guard verifiedSize == remoteSize else {
                    throw SMBCodecError.invalidValue("remote file changed during upload resume validation")
                }
            }
            try handle.seek(toOffset: remoteSize)
            try await session.write(
                treeId: treeId,
                fileId: fileId,
                offset: remoteSize
            ) { maxLength in
                try await source.nextChunk(maximumLength: maxLength)
            }
            await progress.finish()
            guard source.bytesTransferred == totalBytes else {
                throw SMBCodecError.invalidValue("local source file ended before its initial size")
            }
            guard try SMBLocalFileSnapshot(handle: handle) == sourceSnapshot else {
                throw SMBCodecError.invalidValue("local source file changed during upload")
            }
            try await session.flush(treeId: treeId, fileId: fileId)
            guard try SMBLocalFileSnapshot(handle: handle) == sourceSnapshot else {
                throw SMBCodecError.invalidValue("local source file changed during upload")
            }
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    public func copy(fromPath: String, toPath: String, overwrite: Bool = false) async throws {
        try ensureOpen()
        try await session.copyFile(treeId: treeId, fromPath: fromPath, toPath: toPath, overwrite: overwrite)
    }

    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public func copyDirectory(
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        dryRun: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try ensureOpen()
        try SMBPath.validateDirectoryCopyTarget(fromPath: fromPath, toPath: toPath)
        try await session.copyDirectory(
            treeId: treeId,
            fromPath: fromPath,
            toPath: toPath,
            overwrite: overwrite,
            continueOnError: continueOnError,
            skipExisting: skipExisting,
            dryRun: dryRun,
            include: include,
            exclude: exclude,
            perFileTimeout: perFileTimeout,
            onAction: onAction
        )
    }

    public func rename(fromPath: String, toPath: String, replaceIfExists: Bool = false) async throws {
        try ensureOpen()
        let fileId = try await session.create(treeId: treeId, request: .rename(path: fromPath))
        do {
            try await session.rename(treeId: treeId, fileId: fileId, newPath: toPath, replaceIfExists: replaceIfExists)
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public func delete(
        path: String,
        directory: Bool = false,
        recursive: Bool = false,
        continueOnError: Bool = false,
        dryRun: Bool = false,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try ensureOpen()
        if recursive {
            try await session.deleteRecursively(
                treeId: treeId,
                path: path,
                directory: directory,
                continueOnError: continueOnError,
                dryRun: dryRun,
                onAction: onAction
            )
            return
        }
        if dryRun {
            if let onAction {
                await session.invokeSyncUserCallback(label: "recursive.onAction") {
                    onAction(SMBRecursiveAction(kind: .delete, path: path))
                }
            }
            return
        }
        try await session.deleteNonRecursive(treeId: treeId, path: path, directory: directory)
    }

    public func updateMetadata(path: String, update: SMBFileMetadataUpdate, directory: Bool = false) async throws {
        try ensureOpen()
        let fileId = try await session.create(treeId: treeId, request: .metadata(path: path, directory: directory))
        do {
            try await session.setBasicInfo(treeId: treeId, fileId: fileId, update: update)
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
        } catch {
            await session.bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    private func ensureOpen() throws {
        if isClosed {
            throw SMBError.connectionLost(operation: "SESSION")
        }
    }

    /// - Parameter sizeIsCallerProvided: `size` が `knownSize` 由来か。
    ///
    ///   QUERY_INFO 由来 (= サーバの現在値) なら、要求 range が末尾を超えていても
    ///   **EOF クランプとして黙って短くしてよい** (従来どおりの正当な挙動)。
    ///   一方 `knownSize` 由来のときに range がその size を超えるのは **caller 内部の
    ///   矛盾**で、黙って短く返すと silent truncation になる。API doc が「silent
    ///   truncation にはならない」と宣言している以上、ここで loud に落とす。
    private func readBounds(
        size: UInt64,
        range: SMBReadRange?,
        sizeIsCallerProvided: Bool
    ) throws -> (offset: UInt64, length: UInt64) {
        let start = range?.offset ?? 0
        guard start <= size else {
            throw SMBCodecError.invalidValue("read range starts past end of file")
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

    /// EOF クランプに使うファイルサイズを決める。`knownSize` が渡されていれば
    /// QUERY_INFO を **送らずに** それを使う (往復 1 回の削減)。
    ///
    /// `knownSize` が **実サイズより大きい** と、要求長がファイル末尾を超えるため READ が
    /// 要求より少なく返り、呼び出し元の契約 (`read` は short read = error、`withReadStream`
    /// は `streamRead` の short read 判定) で **loud に失敗**する。
    /// `knownSize` が **実サイズより小さい** 場合は、その size までしか読まない
    /// (= caller が宣言した範囲を読む)。range を明示しつつ `knownSize` を超える長さを
    /// 要求した場合は `readBounds` が loud に落とす。いずれも silent truncation にはしない。
    /// 正しい size を渡す責任は呼び出し側にある。
    private func resolvedSize(knownSize: UInt64?, fileId: [UInt8]) async throws -> UInt64 {
        if let knownSize { return knownSize }
        return try await session.queryInfo(treeId: treeId, fileId: fileId).size
    }
}

/// `directoryEntry(matching:)` の結果選択 (pure)。server の pattern match が
/// wildcard で over-match した場合に備え、leaf との一致で絞り込む。
///
/// 一致は 4 段で、前の段ほど強い:
/// 1. UTF-8 のバイト一致
/// 2. 正規等価 (`String ==`)。大文字小文字は区別する
/// 3. 大文字小文字だけを無視し、正規化の形 (NFC / NFD) は揃える一致 (`.literal`)
/// 4. 大文字小文字と正規等価を両方無視する一致
///
/// 1 を `String ==` にしない。`==` は正規等価なので、`é` (NFC) と `e\u{301}` (NFD) の
/// 兄弟が並ぶ共有 (Samba は名前をバイトのまま保存する) で、列挙の先に来た別の綴りの
/// 実体を返す。2 を 3 より前に置く。正規化を同一視し大文字小文字を区別する共有
/// (ZFS の `normalization=formC` を Samba の `case sensitive = yes` で出す等) では、
/// 小文字の NFD と大文字の NFC が並ぶとき、小文字の NFC で書いた先は小文字の NFD で、
/// 3 を先にすると大文字の方を返す。4 を消さない。名前を正規化して保存する server では、
/// 書いた綴りと保存形の正規化の形が違い、大文字小文字も畳む server では 4 でしか保存形を
/// 引けない (消すと canonical 名が nil になり、呼び出し側は要求の綴りのまま扱う)。
///
/// 名前だけの照合なので、server の特性 (正規化・大文字小文字を同一視するか) によっては
/// 存在しない名前に別の実体を返す (正規化を区別する共有で、NFD の名前を引き NFC だけが
/// ある等)。また 3・4 は Foundation の full case folding (`ß` → `ss`) なので、
/// server の大文字小文字の畳み方より広い。
enum SMBDirectoryEntrySelection {
    static func entry(matching leaf: String, from entries: [SMBDirectoryEntry]) -> SMBDirectoryEntry? {
        if let exact = entries.first(where: { $0.name.utf8.elementsEqual(leaf.utf8) }) {
            return exact
        }
        if let canonicallyEquivalent = entries.first(where: { $0.name == leaf }) {
            return canonicallyEquivalent
        }
        if let sameForm = entries.first(where: {
            $0.name.compare(leaf, options: [.caseInsensitive, .literal]) == .orderedSame
        }) {
            return sameForm
        }
        return entries.first { $0.name.compare(leaf, options: [.caseInsensitive]) == .orderedSame }
    }
}

/// QUERY_DIRECTORY のページが進んだかを見る指紋。名前は UTF-8 のバイトで入れる。
/// `String` で持たない。`String` の等しさとハッシュは正規等価なので、NFC と NFD の綴りだけが
/// 違う兄弟が別のページに分かれると、2 ページ目を「進まなかった」と読んで列挙を落とす。
enum SMBDirectoryPageFingerprint {
    static func make(_ entries: [SMBDirectoryEntry]) -> [UInt8] {
        var bytes: [UInt8] = []
        for entry in entries {
            bytes.append(contentsOf: entry.name.utf8)
            bytes.append(0x1f)
            bytes.append(contentsOf: "\(entry.fileSize):\(entry.isDirectory)".utf8)
            bytes.append(0x1e)
        }
        return bytes
    }
}

public actor SMBClientTreeSession {
    private let session: SMBSession
    private let treeId: UInt32
    private let treeIdentity: SMBTreeIdentity?
    private let facadeOwner: SMBFacadeOwner
    private var isClosed = false
    private var cleanupIntent: SMBTreeCleanupIntent?
    private var closeOutcome: SMBOperationCloseOutcome?

    init(
        session: SMBSession,
        treeId: UInt32,
        treeIdentity: SMBTreeIdentity? = nil,
        facadeOwner: SMBFacadeOwner = SMBFacadeOwnerAllocator.make()
    ) {
        self.session = session
        self.treeId = treeId
        self.treeIdentity = treeIdentity
        self.facadeOwner = facadeOwner
    }

    public func close() async {
        _ = await closeReporting()
    }

    func closeForTesting(onEvent: @escaping @Sendable (SMBClientCloseEvent) -> Void) async {
        _ = await closeReporting(onEvent: onEvent)
    }

    func closeIfMatching(session expectedSession: SMBSession, treeId expectedTreeId: UInt32) async {
        guard session === expectedSession, treeId == expectedTreeId else { return }
        _ = await closeReporting()
    }

    func prepareCloseIntentIfMatching(session expectedSession: SMBSession, treeId expectedTreeId: UInt32) async {
        guard session === expectedSession, treeId == expectedTreeId else { return }
        isClosed = true
        if cleanupIntent != nil { return }
        let resolvedIdentity: SMBTreeIdentity?
        if let treeIdentity { resolvedIdentity = treeIdentity } else { resolvedIdentity = await session.ensureTreeIdentity(treeId: treeId) }
        guard let resolvedIdentity else { return }
        await session.registerFacade(owner: facadeOwner)
        cleanupIntent = await session.prepareTreeCleanupIntent(
            resolvedIdentity,
            facadeOwner: facadeOwner
        )
    }

    func closeReporting() async -> SMBOperationCloseOutcome {
        await closeReporting(onEvent: nil, joinEvenInsideLease: false)
    }

    func closeReporting(joinEvenInsideLease: Bool) async -> SMBOperationCloseOutcome {
        await closeReporting(onEvent: nil, joinEvenInsideLease: joinEvenInsideLease)
    }

    private func closeReporting(
        onEvent: (@Sendable (SMBClientCloseEvent) -> Void)?,
        joinEvenInsideLease: Bool = false
    ) async -> SMBOperationCloseOutcome {
        if let closeOutcome {
            onEvent?(.joinedExistingCleanup)
            return closeOutcome
        }
        let wasClosed = isClosed
        isClosed = true
        let resolvedIdentity: SMBTreeIdentity?
        if let treeIdentity { resolvedIdentity = treeIdentity } else { resolvedIdentity = await session.ensureTreeIdentity(treeId: treeId) }
        guard let resolvedIdentity else {
            onEvent?(wasClosed ? .returnedWithoutJoining : .returnedWithoutJoining)
            return .failed("TREE_DISCONNECT could not register cleanup intent")
        }
        await session.registerFacade(owner: facadeOwner)
        let intent: SMBTreeCleanupIntent
        if let cleanupIntent {
            intent = cleanupIntent
        } else if let prepared = await session.prepareTreeCleanupIntent(
            resolvedIdentity,
            facadeOwner: facadeOwner
        ) {
            intent = prepared
        } else {
            onEvent?(.returnedWithoutJoining)
            await session.retireFacade(owner: facadeOwner)
            return .failed("TREE_DISCONNECT could not register cleanup intent")
        }
        cleanupIntent = intent
        let wireSession = session
        let willJoinExistingCleanup = joinEvenInsideLease || !SMBOperationTaskContext.hasActiveLease()
        if wasClosed && willJoinExistingCleanup {
            onEvent?(.joinedExistingCleanup)
        }
        let disposition = await session.closeFacade(
            owner: facadeOwner,
            joinEvenInsideLease: joinEvenInsideLease
        ) {
            await wireSession.performTreeCleanup(intent, identity: resolvedIdentity)
        }
        switch disposition {
        case .startedOnly:
            if !(wasClosed && willJoinExistingCleanup) { onEvent?(.returnedWithoutJoining) }
            return .failed("TREE_DISCONNECT cleanup started")
        case .joined(let outcome):
            closeOutcome = outcome
            await session.retireFacade(owner: facadeOwner)
            return outcome
        }
    }

    public func list(path: String = "") async throws -> [SMBDirectoryEntry] {
        try await withOperationLease(operation: "LIST") {
            let collector = SMBDirectoryEntryCollector()
            try await withDirectoryStream(path: path) { entry in
                collector.append(entry)
            }
            return collector.entries
        }
    }

    /// - Parameter onEntry: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public func withDirectoryStream(
        path: String = "",
        onEntry: @escaping @Sendable (SMBDirectoryEntry) async throws -> Void
    ) async throws {
        try await withOperationLease(operation: "QUERY_DIRECTORY") {
            let fileId = try await session.create(treeId: treeId, path: path, directory: true)
            do {
                try await session.queryDirectory(treeId: treeId, fileId: fileId, onEntry: onEntry)
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
            } catch {
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                throw error
            }
        }
    }

    public func stat(path: String) async throws -> SMBFileStat {
        try await withOperationLease(operation: "QUERY_INFO") {
            let fileId = try await session.createForMetadata(treeId: treeId, path: path)
            do {
                let stat = try await session.queryInfo(treeId: treeId, fileId: fileId)
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                return stat
            } catch {
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                throw error
            }
        }
    }

    public func readlink(path: String) async throws -> SMBReparsePoint {
        try await withOperationLease(operation: "READLINK") {
            let fileId = try await session.create(treeId: treeId, request: .reparsePoint(path: path))
            do {
                let reparsePoint = try await session.reparsePoint(treeId: treeId, fileId: fileId)
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                return reparsePoint
            } catch {
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                throw error
            }
        }
    }

    /// Enumerate server shares through the SRVSVC named pipe on this tree.
    /// This is intended for an IPC$ tree returned by `SMBClientSession.withTree`.
    public func listShares() async throws -> [SMBShareInfo] {
        try await withOperationLease(operation: "LIST_SHARES") {
            try await session.listShares(treeId: treeId)
        }
    }

    public func dfsReferral(path: String) async throws -> SMBDfsReferralResult {
        try await withOperationLease(operation: "DFS_REFERRAL") {
            try await session.dfsReferral(treeId: treeId, path: path)
        }
    }

    private func withOperationLease<T: Sendable>(
        operation: String,
        body: @Sendable () async throws -> T
    ) async throws -> T {
        if isClosed { throw SMBError.treeUnavailable(treeId: treeId, operation: operation) }
        let identity: SMBTreeIdentity?
        if let treeIdentity { identity = treeIdentity } else { identity = await session.ensureTreeIdentity(treeId: treeId) }
        await session.registerFacade(owner: facadeOwner)
        guard let lease = await session.acquireOperationLease(owner: facadeOwner, tree: identity) else {
            throw SMBError.treeUnavailable(treeId: treeId, operation: operation)
        }
        do {
            let value = try await SMBOperationTaskContext.withLease(lease, operation: body)
            await session.releaseOperationLease(lease)
            return value
        } catch {
            await session.releaseOperationLease(lease)
            throw error
        }
    }
}

/// A READ transfer stopped at EOF / a short read before `expected` bytes. Internal: streamRead
/// converts it to the public `SMBCodecError` unless its caller (readAll) reports short reads itself.
struct SMBReadTransferShortRead: Error {
    let expected: UInt64
    let received: UInt64

    var codecError: SMBCodecError {
        .invalidValue("short SMB read: expected \(expected) bytes, got \(received)")
    }
}

public enum SMBClient {
    private static let dfsReferralCache = SMBDfsReferralCache()

    static func dfsShare(from path: String) throws -> String {
        let components = SMBPathSeparator.split(path, kind: .smb, omittingEmptySubsequences: true)
        guard components.count >= 2 else {
            throw SMBCodecError.invalidValue("DFS referral path must be in \\\\server\\share[\\path] form")
        }
        return try SMBShareName(components[1]).rawValue
    }

    static func dfsTarget(from networkAddress: String) throws -> SMBDfsReferralTarget {
        guard let target = SMBDfsReferralTarget(networkAddress: networkAddress) else {
            throw SMBCodecError.invalidValue("DFS referral target must be in \\\\server\\share form")
        }
        return target
    }

    static func dfsRelativePath(from path: String) throws -> String {
        let components = SMBPathSeparator.split(path, kind: .smb, omittingEmptySubsequences: true)
        guard components.count >= 2 else {
            throw SMBCodecError.invalidValue("DFS path must be in \\\\server\\share[\\path] form")
        }
        return components.dropFirst(2).joined(separator: "\\")
    }

    static func dfsPathSuffix(_ path: String, consumedUTF16Bytes: Int) throws -> String {
        guard consumedUTF16Bytes >= 0, consumedUTF16Bytes.isMultiple(of: 2) else {
            throw SMBCodecError.invalidValue("DFS PathConsumed must be an even UTF-16 byte count")
        }
        let units = Array(path.utf16)
        // Samba reports PathConsumed from the first server-name character and
        // excludes one of the two UNC leading separators. Restore that UTF-16
        // code unit before slicing the caller's canonical UNC string.
        let uncAdjustment = SMBPathSeparator.hasLeadingSeparators(path, kind: .smb, count: 2) ? 1 : 0
        let consumedUnits = consumedUTF16Bytes / 2 + uncAdjustment
        guard consumedUnits <= units.count else {
            throw SMBCodecError.invalidValue("DFS PathConsumed exceeds referral path length")
        }
        return String(decoding: units.dropFirst(consumedUnits), as: UTF16.self)
    }

    private static func resolveDFSPath(
        host: String,
        port: UInt16,
        credential: SMBCredential,
        path: String,
        timeout: Duration?,
        requestTimeout: Duration?,
        securityPolicy: SMBSecurityPolicy,
        makeTransport: (@Sendable () -> SMBTransport)?,
        maxHops: Int
    ) async throws -> SMBDfsResolvedPath {
        guard maxHops > 0 else {
            throw SMBCodecError.invalidValue("DFS maxHops must be greater than zero")
        }
        var currentPath = path
        var visited = Set<String>()

        for hop in 0..<maxHops {
            let endpoint = try dfsTarget(from: currentPath)
            let visitKey = "\(endpoint.host.lowercased())/\(endpoint.share.lowercased())/\(currentPath.lowercased())"
            guard visited.insert(visitKey).inserted else {
                throw SMBCodecError.invalidValue("DFS referral loop detected")
            }

            do {
                let referral = try await cachedDFSReferral(
                    host: endpoint.host, port: port, credential: credential, path: currentPath,
                    timeout: timeout, requestTimeout: requestTimeout,
                    securityPolicy: securityPolicy, makeTransport: makeTransport
                )
                guard let target = referral.targets.first,
                      let networkAddress = referral.referrals.first(where: { $0.target == target })?.networkAddress else {
                    throw SMBCodecError.invalidValue("DFS referral did not include a share target")
                }
                currentPath = networkAddress + (try dfsPathSuffix(currentPath, consumedUTF16Bytes: referral.pathConsumed))
            } catch let error as SMBError {
                if case .unsupported = error {
                    return SMBDfsResolvedPath(
                        host: endpoint.host, share: endpoint.share,
                        path: try dfsRelativePath(from: currentPath), hops: hop
                    )
                }
                throw error
            }
        }
        throw SMBCodecError.invalidValue("DFS referral exceeded maxHops (\(maxHops))")
    }

    private static func cachedDFSReferral(
        host: String, port: UInt16, credential: SMBCredential, path: String,
        timeout: Duration?, requestTimeout: Duration?,
        securityPolicy: SMBSecurityPolicy,
        makeTransport: (@Sendable () -> SMBTransport)?
    ) async throws -> SMBDfsReferralResult {
        let key = SMBDfsReferralCache.Key(
            host: host, port: port, path: path, credential: credential, securityPolicy: securityPolicy
        )
        if let cached = await dfsReferralCache.get(key) { return cached }
        let referral = try await dfsReferral(
            host: host, port: port, credential: credential, path: path,
            timeout: timeout, requestTimeout: requestTimeout,
            securityPolicy: securityPolicy, makeTransport: makeTransport
        )
        if let ttl = referral.referrals.map(\.timeToLive).min(), ttl > 0 {
            await dfsReferralCache.put(referral, for: key, ttl: ttl)
        }
        return referral
    }

    static func resolvedTransportFactory(
        _ makeTransport: (@Sendable () -> SMBTransport)?,
        timeout: Duration?
    ) -> @Sendable () -> SMBTransport {
        makeTransport ?? SMBTransportTestOverride.factory ?? { POSIXSocketTransport(timeout: timeout) }
    }

    private static func withSession<T>(
        host: String,
        port: UInt16,
        share: String,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        idempotent: Bool,
        operationName: String,
        operation: (SMBSession, UInt32) async throws -> T
    ) async throws -> T {
        let makeTransport = resolvedTransportFactory(makeTransport, timeout: timeout)
        var retryConnectionLoss = idempotent
        while true {
            let transport = makeTransport()
            let session = SMBSession(host: host, port: port, credential: credential, transport: transport)
            do {
                try await session.connect()
                let treeId = try await session.treeConnect(share: share)
                let result = try await operation(session, treeId)
                // Graceful teardown on success (best-effort TREE_DISCONNECT → LOGOFF → TCP close),
                // matching listShares / the persistent SMBClientSession.close() path. Error paths
                // below close the already-suspect session and retain the failure as a diagnostic.
                await session.disconnect(treeId: treeId)
                return result
            } catch {
                await session.closeTransportAndWait(cause: "with_session_failure", diagnosticError: error)
                guard error.isSMBConnectionLoss else {
                    throw error
                }
                guard retryConnectionLoss else {
                    throw SMBError.connectionLost(operation: operationName)
                }
                retryConnectionLoss = false
            }
        }
    }

    /// 既定の per-request response timeout (issue 010 §修正方針 3 の原設計値 60s)。
    ///
    /// 「server が応答を返さない / RST 無しの half-dead TCP (スリープ復帰後の典型)」は
    /// **本番の失敗モード**であり、応答待ちが unbounded だと consumer は無言でハングする
    /// (obaket issue 453 で実観測: 約 12.5h スリープ後の初回 read が永久に待った。
    /// エラーが出ないため上位のリトライも発火しない)。smbclient / macOS SMBX も
    /// request timeout を持つ。opt-in (nil 既定) は呼び忘れた consumer が全員この罠を
    /// 踏むため、**既定で有効**にする。無効化したい caller は明示的に
    /// `requestTimeout: nil` を渡す。long-poll 系 (change notify / blocking lock /
    /// named-pipe read) は `SMBRequestTimeoutPolicy` の除外により timer 対象外なので、
    /// この値を上げる必要はない。60s は 1 READ/WRITE 応答 (数 MiB frame) が低速回線でも
    /// 収まる寛容側の値。timeout 発火時は `requestDidTimeOut` が transport ごと閉じる
    /// (CommandSequenceWindow の穴を作らないため)。
    public static let defaultRequestTimeout: Duration = .seconds(60)

    /// - Parameters:
    ///   - timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall
    ///     operation deadline. On the default POSIX transport, it also applies to long-poll
    ///     CHANGE_NOTIFY receives on the returned session. See <doc:SessionsAndTrees>.
    ///   - requestTimeout: Per-request response timeout that starts only after the complete SMB
    ///     request is sent. This is independent of the socket-level `timeout`. Defaults to
    ///     `defaultRequestTimeout`; pass `nil` explicitly to keep response waits unbounded.
    ///   - securityPolicy: Requirements the connection must meet, such as encryption. Reconnects of the
    ///     returned session are held to it. The default accepts what the server negotiates.
    public static func connect(
        host: String,
        port: UInt16 = 445,
        share: String,
        credential: SMBCredential,
        timeout: Duration? = nil,
        requestTimeout: Duration? = SMBClient.defaultRequestTimeout,
        securityPolicy: SMBSecurityPolicy = SMBSecurityPolicy(),
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> SMBClientSession {
        try await connect(
            host: host,
            port: port,
            share: share,
            credentialProvider: { credential },
            timeout: timeout,
            requestTimeout: requestTimeout,
            securityPolicy: securityPolicy,
            makeTransport: makeTransport
        )
    }

    /// - Parameters:
    ///   - timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall
    ///     operation deadline. On the default POSIX transport, it also applies to long-poll
    ///     CHANGE_NOTIFY receives on the returned session. See <doc:SessionsAndTrees>.
    ///   - requestTimeout: Per-request response timeout that starts only after the complete SMB
    ///     request is sent. This is independent of the socket-level `timeout`. Defaults to
    ///     `defaultRequestTimeout`; pass `nil` explicitly to keep response waits unbounded.
    ///   - securityPolicy: Requirements the connection must meet, such as encryption. Reconnects of the
    ///     returned session are held to it. The default accepts what the server negotiates.
    public static func connect(
        host: String,
        port: UInt16 = 445,
        share: String,
        credentialProvider: @escaping SMBCredentialProvider,
        timeout: Duration? = nil,
        requestTimeout: Duration? = SMBClient.defaultRequestTimeout,
        securityPolicy: SMBSecurityPolicy = SMBSecurityPolicy(),
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> SMBClientSession {
        try await connectSession(
            host: host,
            port: port,
            share: share,
            credentialProvider: credentialProvider,
            timeout: timeout,
            requestTimeout: requestTimeout,
            securityPolicy: securityPolicy,
            makeTransport: makeTransport,
            requestTimeoutSleeper: { try await Task.sleep(for: $0) }
        )
    }

    private static func connectSession(
        host: String,
        port: UInt16,
        share: String,
        credentialProvider: @escaping SMBCredentialProvider,
        timeout: Duration?,
        requestTimeout: Duration?,
        securityPolicy: SMBSecurityPolicy,
        makeTransport: (@Sendable () -> SMBTransport)?,
        requestTimeoutSleeper: @escaping @Sendable (Duration) async throws -> Void
    ) async throws -> SMBClientSession {
        let makeTransport = resolvedTransportFactory(makeTransport, timeout: timeout)
        let credential = try await credentialProvider()
        let session = SMBSession(
            host: host,
            port: port,
            credential: credential,
            transport: makeTransport(),
            securityPolicy: securityPolicy,
            requestTimeout: requestTimeout,
            requestTimeoutSleeper: requestTimeoutSleeper
        )
        do {
            try await session.connect()
            let treeId = try await session.treeConnect(share: share)
            let reconnectInfo = SMBClientSession.ReconnectInfo(
                host: host,
                port: port,
                share: share,
                credentialProvider: credentialProvider,
                makeTransport: makeTransport,
                requestTimeout: requestTimeout,
                requestTimeoutSleeper: requestTimeoutSleeper,
                securityPolicy: securityPolicy
            )
            return SMBClientSession(session: session, treeId: treeId, reconnectInfo: reconnectInfo)
        } catch {
            await session.closeTransportAndWait(cause: "connect_failure", diagnosticError: error)
            throw error
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func listShares(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> [SMBShareInfo] {
        let makeTransport = resolvedTransportFactory(makeTransport, timeout: timeout)
        let session = SMBSession(host: host, port: port, credential: credential, transport: makeTransport())
        do {
            try await session.connect()
            let treeId = try await session.treeConnect(share: "IPC$")
            let shares = try await session.listShares(treeId: treeId)
            await session.disconnect(treeId: treeId)
            return shares
        } catch {
            await session.closeTransportAndWait(cause: "list_shares_failure", diagnosticError: error)
            throw error
        }
    }

    public static func listShares(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() }
    ) async throws -> [SMBShareInfo] {
        try await listShares(
            host: host,
            port: port,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// Resolve SIDs to account names over `IPC$` + `lsarpc` (MS-LSAT). Positional result;
    /// unmapped SIDs are nil.
    public static func lookupSIDs(
        host: String,
        port: UInt16 = 445,
        sids: [String],
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> [SMBResolvedSIDName?] {
        guard !sids.isEmpty else { return [] }
        let makeTransport = resolvedTransportFactory(makeTransport, timeout: timeout)
        let session = SMBSession(host: host, port: port, credential: credential, transport: makeTransport())
        do {
            try await session.connect()
            let treeId = try await session.treeConnect(share: "IPC$")
            let names = try await session.lookupSIDs(treeId: treeId, sids: sids)
            await session.disconnect(treeId: treeId)
            return names
        } catch {
            await session.closeTransportAndWait(cause: "lookup_sids_failure", diagnosticError: error)
            throw error
        }
    }

    /// Send an authenticated SMB2 ECHO on a connected tree and return when the server replies.
    ///
    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func echo(
        host: String,
        port: UInt16 = 445,
        share: String,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws {
        try await withSession(
            host: host,
            port: port,
            share: share,
            credential: credential,
            timeout: timeout,
            makeTransport: makeTransport,
            idempotent: true,
            operationName: "ECHO"
        ) { session, _ in
            try await session.echo()
        }
    }

    public static func echo(
        host: String,
        port: UInt16 = 445,
        share: String,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() }
    ) async throws {
        try await echo(
            host: host,
            port: port,
            share: share,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func dfsReferral(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        path: String,
        timeout: Duration? = nil,
        requestTimeout: Duration? = SMBClient.defaultRequestTimeout,
        securityPolicy: SMBSecurityPolicy = SMBSecurityPolicy(),
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> SMBDfsReferralResult {
        let share = try dfsShare(from: path)
        let session = try await connect(
            host: host, port: port, share: share, credential: credential,
            timeout: timeout, requestTimeout: requestTimeout,
            securityPolicy: securityPolicy, makeTransport: makeTransport
        )
        let result = try await session.dfsReferral(share: share, path: path)
        await session.close()
        return result
    }

    /// Resolve `path` through DFS referrals and connect using the same credential.
    /// The returned relative path must be used with the returned session for the
    /// original DFS suffix (for example, `link\\file`).
    /// - Parameters:
    ///   - timeout: Socket-level timeout for connect and each recv/send I/O.
    ///   - requestTimeout: Per-request response timeout propagated to every referral-hop
    ///     connection and the returned target session. Defaults to
    ///     `SMBClient.defaultRequestTimeout`; pass `nil` explicitly to keep response waits unbounded.
    public static func connectFollowingDFS(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        path: String,
        timeout: Duration? = nil,
        requestTimeout: Duration? = SMBClient.defaultRequestTimeout,
        securityPolicy: SMBSecurityPolicy = SMBSecurityPolicy(),
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> SMBDfsConnection {
        let target = try await resolveDFSPath(
            host: host, port: port, credential: credential, path: path,
            timeout: timeout, requestTimeout: requestTimeout,
            securityPolicy: securityPolicy, makeTransport: makeTransport, maxHops: 8
        )
        let session = try await connect(
            host: target.host, port: port, share: target.share, credential: credential,
            timeout: timeout, requestTimeout: requestTimeout,
            securityPolicy: securityPolicy, makeTransport: makeTransport
        )
        return SMBDfsConnection(session: session, path: target.path, hops: target.hops)
    }

    public static func resolveDFS(
        host: String, port: UInt16 = 445, credential: SMBCredential, path: String,
        timeout: Duration? = nil, maxHops: Int = 8,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> SMBDfsResolvedPath {
        try await resolveDFSPath(
            host: host, port: port, credential: credential, path: path,
            timeout: timeout, requestTimeout: SMBClient.defaultRequestTimeout,
            securityPolicy: SMBSecurityPolicy(), makeTransport: makeTransport, maxHops: maxHops
        )
    }

    public static func listFollowingDFS(
        host: String, port: UInt16 = 445, credential: SMBCredential, path: String,
        timeout: Duration? = nil, maxHops: Int = 8
    ) async throws -> [SMBDirectoryEntry] {
        let resolved = try await resolveDFS(host: host, port: port, credential: credential, path: path, timeout: timeout, maxHops: maxHops)
        return try await list(host: resolved.host, port: port, share: resolved.share, path: resolved.path, credential: credential, timeout: timeout)
    }

    public static func readFollowingDFS(
        host: String, port: UInt16 = 445, credential: SMBCredential, path: String,
        range: SMBReadRange? = nil, timeout: Duration? = nil, maxHops: Int = 8
    ) async throws -> [UInt8] {
        let resolved = try await resolveDFS(host: host, port: port, credential: credential, path: path, timeout: timeout, maxHops: maxHops)
        return try await read(host: resolved.host, port: port, share: resolved.share, path: resolved.path, range: range, credential: credential, timeout: timeout)
    }

    public static func dfsReferral(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        path: String,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() }
    ) async throws -> SMBDfsReferralResult {
        try await dfsReferral(
            host: host,
            port: port,
            credential: try await credentialProvider(),
            path: path,
            makeTransport: makeTransport
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func list(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String = "",
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> [SMBDirectoryEntry] {
        let collector = SMBDirectoryEntryCollector()
        try await withDirectoryStream(
            host: host,
            port: port,
            share: share,
            path: path,
            credential: credential,
            timeout: timeout,
            makeTransport: makeTransport
        ) { entry in
            collector.append(entry)
        }
        return collector.entries
    }

    public static func list(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String = "",
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() }
    ) async throws -> [SMBDirectoryEntry] {
        try await list(
            host: host,
            port: port,
            share: share,
            path: path,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onEntry: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func withDirectoryStream(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String = "",
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onEntry: @escaping @Sendable (SMBDirectoryEntry) async throws -> Void
    ) async throws {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, idempotent: true, operationName: "LIST") { session, treeId in
            let fileId = try await session.create(treeId: treeId, path: path, directory: true)
            do {
                try await session.queryDirectory(treeId: treeId, fileId: fileId, onEntry: onEntry)
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
            } catch {
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                throw error
            }
        }
    }

    /// - Parameter onEntry: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func withDirectoryStream(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String = "",
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() },
        onEntry: @escaping @Sendable (SMBDirectoryEntry) async throws -> Void
    ) async throws {
        try await withDirectoryStream(
            host: host,
            port: port,
            share: share,
            path: path,
            credential: try await credentialProvider(),
            makeTransport: makeTransport,
            onEntry: onEntry
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an
    ///   overall watch deadline. On the default POSIX transport it also applies while waiting for
    ///   a long-poll CHANGE_NOTIFY response; a quiet receive can close the session and fail its
    ///   other operations. Use a dedicated watch session with `timeout: nil`, and keep ordinary
    ///   requests on a separate session with `requestTimeout`. See <doc:SessionsAndTrees>.
    /// - Parameter onChange: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func withChangeNotifications(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String = "",
        filter: SMBChangeNotifyFilter = .default,
        watchTree: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onChange: @escaping @Sendable (SMBChangeNotifyEvent) async throws -> Void
    ) async throws {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, idempotent: false, operationName: "CHANGE_NOTIFY") { session, treeId in
            let fileId = try await session.create(treeId: treeId, request: .changeNotify(path: path))
            do {
                try await session.changeNotify(treeId: treeId, fileId: fileId, filter: filter, watchTree: watchTree, onChange: onChange)
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
            } catch {
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                throw error
            }
        }
    }

    /// - Parameter onChange: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func withChangeNotifications(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String = "",
        filter: SMBChangeNotifyFilter = .default,
        watchTree: Bool = false,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() },
        onChange: @escaping @Sendable (SMBChangeNotifyEvent) async throws -> Void
    ) async throws {
        try await withChangeNotifications(
            host: host,
            port: port,
            share: share,
            path: path,
            filter: filter,
            watchTree: watchTree,
            credential: try await credentialProvider(),
            makeTransport: makeTransport,
            onChange: onChange
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func stat(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> SMBFileStat {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, idempotent: true, operationName: "STAT") { session, treeId in
            let fileId = try await session.createForMetadata(treeId: treeId, path: path)
            do {
                let stat = try await session.queryInfo(treeId: treeId, fileId: fileId)
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                return stat
            } catch {
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                throw error
            }
        }
    }

    /// Read reparse point target data using FSCTL_GET_REPARSE_POINT.
    ///
    /// This opens the path with FILE_OPEN_REPARSE_POINT so the target itself is not followed.
    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func readlink(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> SMBReparsePoint {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, idempotent: true, operationName: "READLINK") { session, treeId in
            let fileId = try await session.create(treeId: treeId, request: .reparsePoint(path: path))
            do {
                let reparsePoint = try await session.reparsePoint(treeId: treeId, fileId: fileId)
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                return reparsePoint
            } catch {
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                throw error
            }
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func securityInfo(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> SMBSecurityInfo {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, idempotent: true, operationName: "QUERY_SECURITY") { session, treeId in
            let fileId = try await session.create(treeId: treeId, request: .querySecurity(path: path))
            do {
                let info = try await session.querySecurityInfo(treeId: treeId, fileId: fileId)
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                return info
            } catch {
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                throw error
            }
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func setSecurityInfo(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        dacl: [SMBAccessControlEntry],
        force: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws {
        try await setSecurityInfo(
            host: host,
            port: port,
            share: share,
            path: path,
            ownerSID: nil,
            groupSID: nil,
            dacl: dacl,
            force: force,
            credential: credential,
            timeout: timeout,
            makeTransport: makeTransport
        )
    }

    /// Write the provided security descriptor components (see `SMBClientSession.setSecurityInfo`).
    public static func setSecurityInfo(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        ownerSID: String?,
        groupSID: String?,
        dacl: [SMBAccessControlEntry]?,
        force: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, idempotent: false, operationName: "SET_SECURITY") { session, treeId in
            if let dacl {
                try SMB2SetInfo.validateWritableDACL(dacl, force: force)
            }
            let includeOwner = ownerSID != nil || groupSID != nil
            let writeFileId = try await session.create(treeId: treeId, request: .setSecurity(path: path, includeOwner: includeOwner))
            do {
                try await session.setSecurityInfo(
                    treeId: treeId,
                    fileId: writeFileId,
                    ownerSID: ownerSID,
                    groupSID: groupSID,
                    dacl: dacl,
                    force: force
                )
                await session.bestEffortClose(treeId: treeId, fileId: writeFileId)
            } catch {
                await session.bestEffortClose(treeId: treeId, fileId: writeFileId)
                throw error
            }
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func volumeInfo(
        host: String,
        port: UInt16 = 445,
        share: String,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> SMBVolumeInfo {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, idempotent: true, operationName: "QUERY_INFO") { session, treeId in
            let fileId = try await session.create(treeId: treeId, path: "", directory: true)
            do {
                let info = try await session.volumeInfo(treeId: treeId, fileId: fileId)
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                return info
            } catch {
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                throw error
            }
        }
    }

    public static func volumeInfo(
        host: String,
        port: UInt16 = 445,
        share: String,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() }
    ) async throws -> SMBVolumeInfo {
        try await volumeInfo(
            host: host,
            port: port,
            share: share,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    public static func stat(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() }
    ) async throws -> SMBFileStat {
        try await stat(
            host: host,
            port: port,
            share: share,
            path: path,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    public static func readlink(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() }
    ) async throws -> SMBReparsePoint {
        try await readlink(
            host: host,
            port: port,
            share: share,
            path: path,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    public static func securityInfo(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        credentialProvider: SMBCredentialProvider,
        timeout: Duration? = nil,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() }
    ) async throws -> SMBSecurityInfo {
        try await securityInfo(
            host: host,
            port: port,
            share: share,
            path: path,
            credential: try await credentialProvider(),
            timeout: timeout,
            makeTransport: makeTransport
        )
    }

    public static func setSecurityInfo(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        dacl: [SMBAccessControlEntry],
        force: Bool = false,
        credentialProvider: SMBCredentialProvider,
        timeout: Duration? = nil,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() }
    ) async throws {
        try await setSecurityInfo(
            host: host,
            port: port,
            share: share,
            path: path,
            dacl: dacl,
            force: force,
            credential: try await credentialProvider(),
            timeout: timeout,
            makeTransport: makeTransport
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func read(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        range: SMBReadRange? = nil,
        credential: SMBCredential,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws -> [UInt8] {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
                try await withSession(
                    host: host,
                    port: port,
                    share: share,
                    credential: credential,
                    timeout: timeout,
                    makeTransport: makeTransport,
                    idempotent: true,
                    operationName: "READ"
                ) { session, treeId in
                    // One progress per attempt: a reconnect retry must not carry the previous
                    // attempt's received bytes or its pending notifications into this one.
                    let progress = SMBReadStreamProgress()
                    let fileId = try await session.create(treeId: treeId, path: path, directory: false)
                    do {
                        let stat = try await session.queryInfo(treeId: treeId, fileId: fileId)
                        let start = range?.offset ?? 0
                        guard start <= stat.size else {
                            throw SMBCodecError.invalidValue("read range starts past end of file")
                        }
                        let available = stat.size - start
                        let requested = range.map { min($0.length, available) } ?? available
                        let data = try await readAll(
                            session: session,
                            treeId: treeId,
                            fileId: fileId,
                            offset: start,
                            length: requested,
                            progress: progress,
                            onProgress: onProgress
                        )
                        guard UInt64(data.count) == requested else {
                            throw SMBCodecError.invalidValue("short SMB read: expected \(requested) bytes, got \(data.count)")
                        }
                        await session.bestEffortClose(treeId: treeId, fileId: fileId)
                        await progress.finishProgressNotifications()
                        return data
                    } catch {
                        await session.bestEffortClose(treeId: treeId, fileId: fileId)
                        await progress.finishProgressNotifications()
                        throw error
                    }
                }
        }
    }

    public static func read(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        range: SMBReadRange? = nil,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() }
    ) async throws -> [UInt8] {
        try await read(
            host: host,
            port: port,
            share: share,
            path: path,
            range: range,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter operationTimeout: Deadline for connection setup, the complete stream, CLOSE, and session teardown.
    /// - Parameter onChunk: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func withReadStream(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        range: SMBReadRange? = nil,
        credential: SMBCredential,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil,
        onChunk: @escaping @Sendable ([UInt8]) async throws -> Void
    ) async throws {
        let progress = SMBReadStreamProgress()
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            do {
                try await withReadStreamCore(
                    host: host,
                    port: port,
                    share: share,
                    path: path,
                    range: range,
                    credential: credential,
                    timeout: timeout,
                    makeTransport: makeTransport,
                    onProgress: onProgress,
                    progress: progress,
                    onChunk: onChunk
                )
            } catch {
                await progress.finishProgressNotifications()
                throw error
            }
            await progress.finishProgressNotifications()
        }
    }

    private static func withReadStreamCore(
        host: String,
        port: UInt16,
        share: String,
        path: String,
        range: SMBReadRange?,
        credential: SMBCredential,
        timeout: Duration?,
        makeTransport: (@Sendable () -> SMBTransport)?,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)?,
        progress: SMBReadStreamProgress,
        onChunk: @escaping @Sendable ([UInt8]) async throws -> Void
    ) async throws {
        try Task.checkCancellation()
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, idempotent: true, operationName: "READ") { session, treeId in
            let fileId = try await session.create(treeId: treeId, path: path, directory: false)
            do {
                let stat = try await session.queryInfo(treeId: treeId, fileId: fileId)
                let start = range?.offset ?? 0
                guard start <= stat.size else {
                    throw SMBCodecError.invalidValue("read range starts past end of file")
                }
                let available = stat.size - start
                let requested = range.map { min($0.length, available) } ?? available
                try await streamRead(
                    session: session,
                    treeId: treeId,
                    fileId: fileId,
                    offset: start,
                    length: requested,
                    progress: progress,
                    onProgress: onProgress,
                    onChunk: onChunk
                )
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
            } catch {
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                if progress.startedYielding, error.isSMBConnectionLoss {
                    throw SMBError.connectionLost(operation: "READ")
                }
                throw error
            }
        }
    }

    /// - Parameter onChunk: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func withReadStream(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        range: SMBReadRange? = nil,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() },
        onChunk: @escaping @Sendable ([UInt8]) async throws -> Void
    ) async throws {
        try await withReadStream(
            host: host,
            port: port,
            share: share,
            path: path,
            range: range,
            credential: try await credentialProvider(),
            makeTransport: makeTransport,
            onChunk: onChunk
        )
    }

    /// - Parameter operationTimeout: Deadline for connection setup, the complete stream, CLOSE, and session teardown.
    /// - Parameter onChunk: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func withReadStream(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        range: SMBReadRange? = nil,
        credentialProvider: @escaping SMBCredentialProvider,
        operationTimeout: Duration?,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() },
        onChunk: @escaping @Sendable ([UInt8]) async throws -> Void
    ) async throws {
        let progress = SMBReadStreamProgress()
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            do {
                let credential = try await credentialProvider()
                try await withReadStreamCore(
                    host: host,
                    port: port,
                    share: share,
                    path: path,
                    range: range,
                    credential: credential,
                    timeout: nil,
                    makeTransport: makeTransport,
                    onProgress: nil,
                    progress: progress,
                    onChunk: onChunk
                )
            } catch {
                await progress.finishProgressNotifications()
                throw error
            }
            await progress.finishProgressNotifications()
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter operationTimeout: Deadline for connection, resume-prefix validation, transfer, local file work, and install.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func download(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await downloadCore(
                host: host,
                port: port,
                share: share,
                path: path,
                localFile: localFile,
                overwrite: overwrite,
                resume: resume,
                credential: credential,
                timeout: timeout,
                makeTransport: makeTransport,
                onProgress: onProgress
            )
        }
    }

    private static func downloadCore(
        host: String,
        port: UInt16,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool,
        resume: Bool,
        credential: SMBCredential,
        timeout: Duration?,
        makeTransport: (@Sendable () -> SMBTransport)?,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)?
    ) async throws {
        try Task.checkCancellation()
        let fileManager = FileManager.default
        let destination = localFile.standardizedFileURL
        let directory = destination.deletingLastPathComponent()
        guard overwrite || resume || !fileManager.fileExists(atPath: destination.path) else {
            throw SMBCodecError.invalidValue("local destination already exists")
        }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        if resume, fileManager.fileExists(atPath: destination.path) {
            let existingSize = try localFileSize(at: destination, fileManager: fileManager)
            if existingSize > 0 {
                let overlap = min(existingSize, UInt64(64 * 1024))
                let remotePrefix = try await read(
                    host: host, port: port, share: share, path: path,
                    range: SMBReadRange(offset: 0, length: overlap),
                    credential: credential, timeout: timeout, makeTransport: makeTransport
                )
                let localHandle = try FileHandle(forReadingFrom: destination)
                let localPrefix = try localHandle.read(upToCount: Int(overlap)) ?? Data()
                try localHandle.close()
                try await SMBDownloadTestSeams.beforeResumePrefixComparison?()
                try Task.checkCancellation()
                let prefixMatches = Data(remotePrefix) == localPrefix
                try await SMBDownloadTestSeams.afterResumePrefixComparison?()
                guard prefixMatches else {
                    throw SMBCodecError.invalidValue("local resume prefix does not match remote file")
                }
                try Task.checkCancellation()
            }
            let handle = try FileHandle(forWritingTo: destination)
            let progress = SMBReadStreamProgress()
            do {
                try handle.seekToEnd()
                try await SMBDownloadTestSeams.beforeResumeAppendConnection?()
                try await withReadStreamCore(
                    host: host,
                    port: port,
                    share: share,
                    path: path,
                    range: SMBReadRange(offset: existingSize, length: UInt64.max),
                    credential: credential,
                    timeout: timeout,
                    makeTransport: makeTransport,
                    onProgress: onProgress,
                    progress: progress
                ) { chunk in
                    try handle.write(contentsOf: Data(chunk))
                }
                try Task.checkCancellation()
                try handle.close()
            } catch {
                try? handle.close()
                await progress.finishProgressNotifications()
                throw error
            }
            await progress.finishProgressNotifications()
            return
        }
        let temporaryFile = try makeSMBDownloadTemporaryFile(
            in: directory,
            prefix: ".\(destination.lastPathComponent).smbee-",
            suffix: ".tmp"
        )
        let temporary = temporaryFile.url
        let handle = temporaryFile.handle
        let progress = SMBReadStreamProgress()
        do {
            try await withReadStreamCore(
                host: host,
                port: port,
                share: share,
                path: path,
                range: nil,
                credential: credential,
                timeout: timeout,
                makeTransport: makeTransport,
                onProgress: onProgress,
                progress: progress
            ) { chunk in
                try handle.write(contentsOf: Data(chunk))
            }
            try await SMBDownloadTestSeams.beforeDestinationInstall?()
            try Task.checkCancellation()
            try handle.close()
            if overwrite, fileManager.fileExists(atPath: destination.path) {
                try smbReplaceItem(at: destination, with: temporary, fileManager: fileManager)
            } else {
                try fileManager.moveItem(at: temporary, to: destination)
            }
            await progress.finishProgressNotifications()
        } catch {
            try? handle.close()
            try? fileManager.removeItem(at: temporary)
            await progress.finishProgressNotifications()
            throw error
        }
    }

    public static func download(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() }
    ) async throws {
        try await download(
            host: host,
            port: port,
            share: share,
            path: path,
            localFile: localFile,
            overwrite: overwrite,
            resume: resume,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// - Parameter operationTimeout: Deadline for credential resolution, connection, resume validation,
    ///   transfer, local file work, temporary cleanup, and destination installation.
    public static func download(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        credentialProvider: @escaping SMBCredentialProvider,
        operationTimeout: Duration?,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() }
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await downloadCore(
                host: host,
                port: port,
                share: share,
                path: path,
                localFile: localFile,
                overwrite: overwrite,
                resume: resume,
                credential: try await credentialProvider(),
                timeout: nil,
                makeTransport: makeTransport,
                onProgress: nil
            )
        }
    }

    /// - Parameter atomic: When true, downloads into a hidden sibling staging directory and moves/replaces the
    ///   final destination after the full tree succeeds. This is best-effort local atomicity only: the final
    ///   move/replace is not transactional across filesystems or crashes. `dryRun` creates no staging directory,
    ///   and `skipExisting` and `resume` are ignored because atomic downloads always build a fresh staged tree.
    /// - Parameter resume: When true and `atomic` is false, skips files whose local destination size already
    ///   matches the source size. Files that are missing or size-mismatched are downloaded with overwrite enabled.
    ///   If both `resume` and `skipExisting` are true, `resume` takes precedence. This is size-based skip only,
    ///   not byte-level partial-file resume.
    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func downloadDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localDirectory: URL,
        overwrite: Bool = true,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        resume: Bool = false,
        dryRun: Bool = false,
        atomic: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        let targetDirectory = localDirectory.standardizedFileURL
        let downloadDirectory: URL
        let actionDirectory: URL?
        let stagingDirectory: URL?
        if atomic && !dryRun {
            let parent = targetDirectory.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let staging = parent.appendingPathComponent(
                ".\(targetDirectory.lastPathComponent).smbee-\(UUID().uuidString).tmp"
            )
            downloadDirectory = staging
            actionDirectory = targetDirectory
            stagingDirectory = staging
        } else {
            downloadDirectory = targetDirectory
            actionDirectory = nil
            stagingDirectory = nil
        }
        let failures = SMBRecursiveFailureCollector()
        let actionReporter: SMBRecursiveActionReporter?
        if onAction != nil {
            actionReporter = SMBRecursiveActionReporter(label: "SMBee.session.download-directory")
        } else {
            actionReporter = nil
        }
        do {
            try await downloadDirectoryRecursive(
                host: host,
                port: port,
                share: share,
                path: path,
                localDirectory: downloadDirectory,
                actionDirectory: actionDirectory,
                overwrite: overwrite,
                continueOnError: continueOnError,
                skipExisting: atomic ? false : skipExisting,
                resume: atomic ? false : resume,
                dryRun: dryRun,
                include: include,
                exclude: exclude,
                perFileTimeout: perFileTimeout,
                credential: credential,
                timeout: timeout,
                makeTransport: makeTransport,
                failures: failures,
                actionReporter: actionReporter,
                onAction: onAction,
                onProgress: onProgress,
                depth: 0
            )
            try failures.throwIfNeeded()
            if let stagingDirectory {
                try replaceDownloadedDirectory(stagingDirectory, with: targetDirectory, overwrite: overwrite)
            }
        } catch {
            if let stagingDirectory {
                try? FileManager.default.removeItem(at: stagingDirectory)
            }
            throw error
        }
    }

    /// Best-effort local atomicity for directory downloads: stage in a sibling directory and then
    /// move/replace the destination. This does not make the final rename transactional across
    /// filesystems or process crashes during replacement.
    private static func replaceDownloadedDirectory(_ stagingDirectory: URL, with destination: URL, overwrite: Bool) throws {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: destination.path) {
            guard overwrite else {
                throw SMBCodecError.invalidValue("local destination already exists")
            }
            try smbReplaceItem(at: destination, with: stagingDirectory, fileManager: fileManager)
        } else {
            try fileManager.moveItem(at: stagingDirectory, to: destination)
        }
    }

    private static func localFileSize(at url: URL, fileManager: FileManager) throws -> UInt64 {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        guard let size = smbFileSizeValue(from: attributes) else {
            throw SMBCodecError.invalidValue("local file size unavailable")
        }
        return size
    }

    private static func existingLocalFileSize(at url: URL, fileManager: FileManager) -> UInt64? {
        try? localFileSize(at: url, fileManager: fileManager)
    }

    private static func remoteFileMatchesSize(
        host: String,
        port: UInt16,
        share: String,
        path: String,
        size: UInt64,
        credential: SMBCredential,
        timeout: Duration?,
        makeTransport: (@Sendable () -> SMBTransport)?
    ) async throws -> Bool {
        do {
            let stat = try await stat(
                host: host,
                port: port,
                share: share,
                path: path,
                credential: credential,
                timeout: timeout,
                makeTransport: makeTransport
            )
            return !stat.isDirectory && stat.size == size
        } catch SMBError.notFound {
            return false
        }
    }

    private static func downloadDirectoryRecursive(
        host: String,
        port: UInt16,
        share: String,
        path: String,
        localDirectory: URL,
        actionDirectory: URL?,
        overwrite: Bool,
        continueOnError: Bool,
        skipExisting: Bool,
        resume: Bool,
        dryRun: Bool,
        include: [String],
        exclude: [String],
        perFileTimeout: Duration?,
        credential: SMBCredential,
        timeout: Duration?,
        makeTransport: (@Sendable () -> SMBTransport)?,
        failures: SMBRecursiveFailureCollector,
        actionReporter: SMBRecursiveActionReporter?,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)?,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)?,
        relativePath: String = "",
        depth: Int
    ) async throws {
        try SMBPath.validateRecursionDepth(depth)
        let fileManager = FileManager.default
        let reportedDirectory = actionDirectory ?? localDirectory
        if dryRun {
            if let actionReporter {
                await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .mkdir, path: reportedDirectory.path))
            }
        } else {
            try fileManager.createDirectory(at: localDirectory, withIntermediateDirectories: true)
            if let actionReporter {
                await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .mkdir, path: reportedDirectory.path))
            }
        }
        let entries = try await list(
            host: host,
            port: port,
            share: share,
            path: path,
            credential: credential,
            timeout: timeout,
            makeTransport: makeTransport
        )
        for entry in entries {
            try Task.checkCancellation()
            try SMBPath.validateDirectoryEntryName(entry.name)
            let remoteChild = joinSMBPath(path, entry.name)
            let relativeChild = joinSMBPath(relativePath, entry.name)
            let localChild = localDirectory.appendingPathComponent(entry.name)
            let actionChild = reportedDirectory.appendingPathComponent(entry.name)
            if entry.isReparsePoint {
                if let actionReporter {
                    await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .skip, path: actionChild.path))
                }
                continue
            }
            if recursiveEntryIsExcluded(name: entry.name, relativePath: relativeChild, exclude: exclude) {
                continue
            }
            if resume && !entry.isDirectory && existingLocalFileSize(at: localChild, fileManager: fileManager) == entry.fileSize {
                if let actionReporter {
                    await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .skip, path: actionChild.path))
                }
                continue
            }
            if !resume && skipExisting && fileManager.fileExists(atPath: localChild.path) {
                if let actionReporter {
                    await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .skip, path: actionChild.path))
                }
                continue
            }
            if entry.isDirectory {
                do {
                    try await downloadDirectoryRecursive(
                        host: host,
                        port: port,
                        share: share,
                        path: remoteChild,
                        localDirectory: localChild,
                        actionDirectory: actionChild,
                        overwrite: overwrite,
                        continueOnError: continueOnError,
                        skipExisting: skipExisting,
                        resume: resume,
                        dryRun: dryRun,
                        include: include,
                        exclude: exclude,
                        perFileTimeout: perFileTimeout,
                        credential: credential,
                        timeout: timeout,
                        makeTransport: makeTransport,
                        failures: failures,
                        actionReporter: actionReporter,
                        onAction: onAction,
                        onProgress: onProgress,
                        relativePath: relativeChild,
                        depth: depth + 1
                    )
                } catch {
                    guard continueOnError else { throw error }
                    failures.record(path: remoteChild, error: error)
                }
            } else {
                guard recursiveEntryIsIncluded(name: entry.name, relativePath: relativeChild, include: include) else {
                    continue
                }
                do {
                    if dryRun {
                        if let actionReporter {
                            await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .download, path: actionChild.path))
                        }
                    } else {
                        try await SMBOperationDeadline.run(timeout: perFileTimeout) {
                            try await download(
                                host: host,
                                port: port,
                                share: share,
                                path: remoteChild,
                                localFile: localChild,
                                overwrite: resume ? true : overwrite,
                                credential: credential,
                                timeout: timeout,
                                makeTransport: makeTransport,
                                onProgress: onProgress
                            )
                        }
                        if let actionReporter {
                            await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .download, path: actionChild.path))
                        }
                    }
                } catch {
                    guard continueOnError else { throw error }
                    failures.record(path: remoteChild, error: error)
                }
            }
        }
    }

    /// - Parameter atomic: When true, downloads into a hidden sibling staging directory and moves/replaces the
    ///   final destination after the full tree succeeds. This is best-effort local atomicity only: the final
    ///   move/replace is not transactional across filesystems or crashes. `dryRun` creates no staging directory,
    ///   and `skipExisting` and `resume` are ignored because atomic downloads always build a fresh staged tree.
    /// - Parameter resume: When true and `atomic` is false, skips files whose local destination size already
    ///   matches the source size. Files that are missing or size-mismatched are downloaded with overwrite enabled.
    ///   If both `resume` and `skipExisting` are true, `resume` takes precedence. This is size-based skip only,
    ///   not byte-level partial-file resume.
    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func downloadDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localDirectory: URL,
        overwrite: Bool = true,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        resume: Bool = false,
        dryRun: Bool = false,
        atomic: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() },
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await downloadDirectory(
            host: host,
            port: port,
            share: share,
            path: path,
            localDirectory: localDirectory,
            overwrite: overwrite,
            continueOnError: continueOnError,
            skipExisting: skipExisting,
            resume: resume,
            dryRun: dryRun,
            atomic: atomic,
            include: include,
            exclude: exclude,
            perFileTimeout: perFileTimeout,
            credential: try await credentialProvider(),
            makeTransport: makeTransport,
            onAction: onAction,
            onProgress: onProgress
        )
    }

    fileprivate static func readAll(
        session: SMBSession,
        treeId: UInt32,
        fileId: [UInt8],
        offset: UInt64,
        length: UInt64,
        progress: SMBReadStreamProgress,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws -> [UInt8] {
        let result = SMBReadAccumulator()
        // Keep the caller responsible for finishing progress after the remote handle cleanup.
        try await streamRead(
            session: session,
            treeId: treeId,
            fileId: fileId,
            offset: offset,
            length: length,
            progress: progress,
            onProgress: onProgress,
            allowsShortRead: true,
            onChunkIsUserCallback: false
        ) { chunk in
            result.append(chunk)
        }
        return result.bytes
    }

    fileprivate static func prefixRead(
        session: SMBSession,
        treeId: UInt32,
        fileId: [UInt8],
        maxLength: UInt64,
        sink: SMBPrefixReadSink
    ) async throws -> [UInt8] {
        var result: [UInt8] = []
        if case .accumulate = sink {
            // Prefix reads are capped at 64 MiB, but most prefixes are tiny. Reserve only
            // one local maximum chunk up front to avoid allocating the whole cap for them.
            result.reserveCapacity(Int(min(maxLength, UInt64(SMBSession.localReadChunkLimit))))
        }
        var cursor: UInt64 = 0
        var remaining = maxLength
        while remaining > 0 {
            try Task.checkCancellation()
            // The request length must come from the same calculation that encoded READ.
            // Recomputing it here would race with other operations consuming/replenishing credits.
            let read = try await session.readChunkReportingRequestedLength(
                treeId: treeId,
                fileId: fileId,
                offset: cursor,
                length: remaining
            )
            let chunk = read.data
            if chunk.isEmpty { break }
            let advanced = try SMBChunkedTransfer.advancedReadPosition(
                cursor: cursor,
                remaining: remaining,
                receivedCount: chunk.count
            )
            try Task.checkCancellation()
            switch sink {
            case let .stream(progress, onChunk):
                progress.markYielding()
                try await session.invokeAsyncUserCallback(label: "read.onChunk") {
                    try await onChunk(chunk)
                }
                try Task.checkCancellation()
                progress.recordReceived(byteCount: chunk.count)
            case .accumulate:
                result.append(contentsOf: chunk)
            }
            cursor = advanced.cursor
            remaining = advanced.remaining
            // A short success is best-effort only; do not probe with another READ.
            if UInt64(chunk.count) < UInt64(read.requestedLength) { break }
        }
        return result
    }

    fileprivate static func streamRead(
        session: SMBSession,
        treeId: UInt32,
        fileId: [UInt8],
        offset: UInt64,
        length: UInt64,
        progress: SMBReadStreamProgress,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil,
        allowsShortRead: Bool = false,
        onChunkIsUserCallback: Bool = true,
        onChunk: @escaping @Sendable ([UInt8]) async throws -> Void
    ) async throws {
        let transferProgress = SMBTransferProgressEmitter(totalBytes: length, onProgress: onProgress)
        progress.installTransferProgressEmitter(transferProgress)
        guard length > 0 else {
            return
        }
        let operationDeadline = SMBOperationDeadline.operationContext?.deadline
        let handle = try await session.beginReadTransfer(
            treeId: treeId,
            fileId: fileId,
            offset: offset,
            length: length,
            operationDeadline: operationDeadline
        )
        let perfStart = ContinuousClock.now
        let executionExecutor = session.sessionExecutor
        let readBody: @Sendable () async throws -> Void = {
            executionExecutor.recordExecutionContextForTesting(.readDriver)
            var recordedReadStep = false
            var finishing: SMBReadTransferDriverFinish?
            while true {
                let action = await session.stepReadTransfer(handle, finishing: finishing)
                if !recordedReadStep {
                    executionExecutor.recordExecutionContextForTesting(.readDriverAfterStep)
                    recordedReadStep = true
                }
                finishing = nil
                switch action {
                case .decode(let work):
                    let result: SMBTransferFinalResult
                    do {
                        let payload = try SMB2Read.decodeResponse(work.frame.bytes)
                        guard payload.count <= Int(work.ticket.requestedLength) else {
                            throw SMBCodecError.invalidValue("SMB read returned more data than requested")
                        }
                        result = .success(payload: payload)
                    } catch {
                        result = .failure(error: error, isSessionFatal: false)
                    }
                    if let decodeReturnGate = SMBDownloadTestSeams.beforeReadDecodeFinishForTesting?(work.ticket) {
                        await decodeReturnGate.value
                    }
                    finishing = .decodedRead(ticket: work.ticket, result: result)
                case .retirement(let retirement):
                    switch retirement.result {
                    case .pendingReadDecode:
                        throw SMBCodecError.invalidValue("READ payload reached retirement before decode")
                    case .failure:
                        finishing = .retirement(SMBReadTransferRetirementFinish(
                            ticket: retirement.ticket,
                            advanceFrontier: false,
                            callbackError: nil,
                            callerCancelled: false
                        ))
                    case .success(let data):
                        guard !data.isEmpty else {
                            finishing = .retirement(SMBReadTransferRetirementFinish(
                                ticket: retirement.ticket,
                                advanceFrontier: false,
                                callbackError: nil,
                                callerCancelled: false
                            ))
                            continue
                        }
                        guard !Task.isCancelled else {
                            finishing = .retirement(SMBReadTransferRetirementFinish(
                                ticket: retirement.ticket,
                                advanceFrontier: false,
                                callbackError: nil,
                                callerCancelled: true
                            ))
                            continue
                        }
                        progress.markYielding()
                        do {
                            if onChunkIsUserCallback {
                                try await session.invokeAsyncUserCallback(label: "read.onChunk") {
                                    try await onChunk(data)
                                }
                            } else {
                                try await onChunk(data)
                            }
                            guard !Task.isCancelled else {
                                finishing = .retirement(SMBReadTransferRetirementFinish(
                                    ticket: retirement.ticket,
                                    advanceFrontier: false,
                                    callbackError: nil,
                                    callerCancelled: true
                                ))
                                continue
                            }
                            progress.recordReceived(byteCount: data.count)
                            transferProgress.emit(bytesTransferred: progress.received)
                            SMBDownloadTestSeams.afterStreamProgressEmittedForTesting?(progress.received)
                            finishing = .retirement(SMBReadTransferRetirementFinish(
                                ticket: retirement.ticket,
                                advanceFrontier: true,
                                callbackError: nil,
                                callerCancelled: false
                            ))
                        } catch {
                            finishing = .retirement(SMBReadTransferRetirementFinish(
                                ticket: retirement.ticket,
                                advanceFrontier: false,
                                callbackError: Task.isCancelled ? nil : error,
                                callerCancelled: Task.isCancelled
                            ))
                        }
                    }
                case .complete:
                    return
                case .failed(let error):
                    throw error
                }
            }
        }

        var readError: Error?
        do {
            try await withTaskCancellationHandler {
                try await withTaskExecutorPreference(session.sessionExecutor) {
                    try await readBody()
                }
            } onCancel: {
                executionExecutor.recordExecutionContextForTesting(.readCancellationRequested)
                Task(executorPreference: executionExecutor) {
                    executionExecutor.recordExecutionContextForTesting(.readCancellationTask)
                    await session.stopReadTransferForCancellation(handle)
                    executionExecutor.recordExecutionContextForTesting(.readCancellationApplied)
                }
            }
        } catch {
            readError = error
        }
        let received = progress.received
        if let readError {
            if let shortRead = readError as? SMBReadTransferShortRead {
                if !allowsShortRead {
                    throw shortRead.codecError
                }
            } else {
                throw readError
            }
        }
        // The pipelined driver logs only this per-stream line. The old per-READ
        // "read req= got= credits=" line is gone; per-request timing is still in the
        // "[wire] pending/sent" lines (message_id + ts_ns). Re-add per-READ lengths in
        // the driver only if a regression needs them (issue 102 M2b review P3).
        if SMBPerfLog.isEnabled {
            let elapsed = ContinuousClock.now - perfStart
            let seconds = Double(elapsed.components.seconds)
                + Double(elapsed.components.attoseconds) / 1e18
            let throughput = seconds > 0 ? Double(received) / seconds / 1e6 : 0
            SMBPerfLog.line(
                "stream total=\(received) elapsed=\(SMBPerfLog.milliseconds(elapsed))ms throughput=\(String(format: "%.2f", throughput))MB/s chunks=\(progress.chunks)"
            )
        }
        if received != length && !allowsShortRead {
            throw SMBCodecError.invalidValue("short SMB read: expected \(length) bytes, got \(received)")
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func makeDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, idempotent: false, operationName: "MKDIR") { session, treeId in
            let fileId = try await session.create(treeId: treeId, request: .makeDirectory(path: path))
            try await session.closeCreatedHandle(treeId: treeId, fileId: fileId)
        }
    }

    public static func makeDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() }
    ) async throws {
        try await makeDirectory(
            host: host,
            port: port,
            share: share,
            path: path,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func upload(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        data: [UInt8],
        overwrite: Bool = true,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, idempotent: false, operationName: "UPLOAD") { session, treeId in
            let fileId = try await session.create(treeId: treeId, request: .upload(path: path, overwrite: overwrite))
            do {
                try await session.write(treeId: treeId, fileId: fileId, data: data, onProgress: onProgress)
                try await session.flush(treeId: treeId, fileId: fileId)
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
            } catch {
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                throw error
            }
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func upload(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        fileURL: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, idempotent: false, operationName: "UPLOAD") { session, treeId in
            let clientSession = SMBClientSession(session: session, treeId: treeId)
            try await clientSession.upload(path: path, fileURL: fileURL, overwrite: overwrite, resume: resume, onProgress: onProgress)
        }
    }

    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func upload(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        fileURL: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() },
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await upload(
            host: host,
            port: port,
            share: share,
            path: path,
            fileURL: fileURL,
            overwrite: overwrite,
            resume: resume,
            credential: try await credentialProvider(),
            makeTransport: makeTransport,
            onProgress: onProgress
        )
    }

    public static func upload(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        data: [UInt8],
        overwrite: Bool = true,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() }
    ) async throws {
        try await upload(
            host: host,
            port: port,
            share: share,
            path: path,
            data: data,
            overwrite: overwrite,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// - Parameter resume: When true, skips files whose remote destination size already matches the local source
    ///   size. Files that are missing or size-mismatched are uploaded with overwrite enabled. If both `resume`
    ///   and `skipExisting` are true, `resume` takes precedence. This is size-based skip only, not byte-level
    ///   partial-file resume.
    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func uploadDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localDirectory: URL,
        overwrite: Bool = true,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        resume: Bool = false,
        dryRun: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        let failures = SMBRecursiveFailureCollector()
        let actionReporter: SMBRecursiveActionReporter?
        if onAction != nil {
            actionReporter = SMBRecursiveActionReporter(label: "SMBee.session.upload-directory")
        } else {
            actionReporter = nil
        }
        try await uploadDirectoryRecursive(
            host: host,
            port: port,
            share: share,
            path: path,
            localDirectory: localDirectory,
            overwrite: overwrite,
            continueOnError: continueOnError,
            skipExisting: skipExisting,
            resume: resume,
            dryRun: dryRun,
            include: include,
            exclude: exclude,
            perFileTimeout: perFileTimeout,
            credential: credential,
            timeout: timeout,
            makeTransport: makeTransport,
            failures: failures,
            actionReporter: actionReporter,
            onAction: onAction,
            onProgress: onProgress,
            depth: 0
        )
        try failures.throwIfNeeded()
    }

    private static func uploadDirectoryRecursive(
        host: String,
        port: UInt16,
        share: String,
        path: String,
        localDirectory: URL,
        overwrite: Bool,
        continueOnError: Bool,
        skipExisting: Bool,
        resume: Bool,
        dryRun: Bool,
        include: [String],
        exclude: [String],
        perFileTimeout: Duration?,
        credential: SMBCredential,
        timeout: Duration?,
        makeTransport: (@Sendable () -> SMBTransport)?,
        failures: SMBRecursiveFailureCollector,
        actionReporter: SMBRecursiveActionReporter?,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)?,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)?,
        relativePath: String = "",
        depth: Int
    ) async throws {
        try SMBPath.validateRecursionDepth(depth)
        if !SMBPathSeparator.trimmingBoundarySeparators(path, kind: .smb).isEmpty {
            if dryRun {
                if let actionReporter {
                    await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .mkdir, path: path))
                }
            } else {
                do {
                    let created = try await createDirectoryIfNeeded(
                        host: host,
                        port: port,
                        share: share,
                        path: path,
                        credential: credential,
                        timeout: timeout,
                        makeTransport: makeTransport
                    )
                    if skipExisting && !resume && !created {
                        if let actionReporter {
                            await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .skip, path: path))
                        }
                        return
                    }
                    if let actionReporter {
                        await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .mkdir, path: path))
                    }
                }
            }
        }
        let fileManager = FileManager.default
        let contents = try fileManager.contentsOfDirectory(
            at: localDirectory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }
        for localChild in contents {
            try Task.checkCancellation()
            let resourceValues = try localChild.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if resourceValues.isSymbolicLink == true { continue }
            let remoteChild = joinSMBPath(path, localChild.lastPathComponent)
            let relativeChild = joinSMBPath(relativePath, localChild.lastPathComponent)
            if recursiveEntryIsExcluded(name: localChild.lastPathComponent, relativePath: relativeChild, exclude: exclude) {
                continue
            }
            if resourceValues.isDirectory == true {
                do {
                    try await uploadDirectoryRecursive(
                        host: host,
                        port: port,
                        share: share,
                        path: remoteChild,
                        localDirectory: localChild,
                        overwrite: overwrite,
                        continueOnError: continueOnError,
                        skipExisting: skipExisting,
                        resume: resume,
                        dryRun: dryRun,
                        include: include,
                        exclude: exclude,
                        perFileTimeout: perFileTimeout,
                        credential: credential,
                        timeout: timeout,
                        makeTransport: makeTransport,
                        failures: failures,
                        actionReporter: actionReporter,
                        onAction: onAction,
                        onProgress: onProgress,
                        relativePath: relativeChild,
                        depth: depth + 1
                    )
                } catch {
                    guard continueOnError else { throw error }
                    failures.record(path: remoteChild, error: error)
                }
            } else {
                guard recursiveEntryIsIncluded(name: localChild.lastPathComponent, relativePath: relativeChild, include: include) else {
                    continue
                }
                do {
                    if resume {
                        let localSize = try localFileSize(at: localChild, fileManager: fileManager)
                        if try await remoteFileMatchesSize(
                            host: host,
                            port: port,
                            share: share,
                            path: remoteChild,
                            size: localSize,
                            credential: credential,
                            timeout: timeout,
                            makeTransport: makeTransport
                        ) {
                            if let actionReporter {
                                await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .skip, path: remoteChild))
                            }
                            continue
                        }
                    }
                    if dryRun {
                        if let actionReporter {
                            await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .upload, path: remoteChild))
                        }
                    } else {
                        try await SMBOperationDeadline.run(timeout: perFileTimeout) {
                            try await upload(
                                host: host,
                                port: port,
                                share: share,
                                path: remoteChild,
                                localFile: localChild,
                                overwrite: resume ? true : overwrite,
                                credential: credential,
                                timeout: timeout,
                                makeTransport: makeTransport,
                                onProgress: onProgress
                            )
                        }
                        if let actionReporter {
                            await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .upload, path: remoteChild))
                        }
                    }
                } catch SMBError.nameCollision where skipExisting && !resume {
                    if let actionReporter {
                        await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .skip, path: remoteChild))
                    }
                } catch {
                    guard continueOnError else { throw error }
                    failures.record(path: remoteChild, error: error)
                }
            }
        }
    }

    /// - Parameter resume: When true, skips files whose remote destination size already matches the local source
    ///   size. Files that are missing or size-mismatched are uploaded with overwrite enabled. If both `resume`
    ///   and `skipExisting` are true, `resume` takes precedence. This is size-based skip only, not byte-level
    ///   partial-file resume.
    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func uploadDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localDirectory: URL,
        overwrite: Bool = true,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        resume: Bool = false,
        dryRun: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() },
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await uploadDirectory(
            host: host,
            port: port,
            share: share,
            path: path,
            localDirectory: localDirectory,
            overwrite: overwrite,
            continueOnError: continueOnError,
            skipExisting: skipExisting,
            resume: resume,
            dryRun: dryRun,
            include: include,
            exclude: exclude,
            perFileTimeout: perFileTimeout,
            credential: try await credentialProvider(),
            makeTransport: makeTransport,
            onAction: onAction,
            onProgress: onProgress
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func upload(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await upload(
            host: host,
            port: port,
            share: share,
            path: path,
            fileURL: localFile,
            overwrite: overwrite,
            resume: resume,
            credential: credential,
            timeout: timeout,
            makeTransport: makeTransport,
            onProgress: onProgress
        )
    }

    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func upload(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() },
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await upload(
            host: host,
            port: port,
            share: share,
            path: path,
            localFile: localFile,
            overwrite: overwrite,
            resume: resume,
            credential: try await credentialProvider(),
            makeTransport: makeTransport,
            onProgress: onProgress
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func copy(
        host: String,
        port: UInt16 = 445,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, idempotent: false, operationName: "COPY") { session, treeId in
            try await session.copyFile(treeId: treeId, fromPath: fromPath, toPath: toPath, overwrite: overwrite)
        }
    }

    public static func copy(
        host: String,
        port: UInt16 = 445,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() }
    ) async throws {
        try await copy(
            host: host,
            port: port,
            share: share,
            fromPath: fromPath,
            toPath: toPath,
            overwrite: overwrite,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func copyDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        dryRun: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, idempotent: false, operationName: "COPY") { session, treeId in
            try SMBPath.validateDirectoryCopyTarget(fromPath: fromPath, toPath: toPath)
            try await session.copyDirectory(
                treeId: treeId,
                fromPath: fromPath,
                toPath: toPath,
                overwrite: overwrite,
                continueOnError: continueOnError,
                skipExisting: skipExisting,
                dryRun: dryRun,
                include: include,
                exclude: exclude,
                perFileTimeout: perFileTimeout,
                onAction: onAction
            )
        }
    }

    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func copyDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        dryRun: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() },
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try await copyDirectory(
            host: host,
            port: port,
            share: share,
            fromPath: fromPath,
            toPath: toPath,
            overwrite: overwrite,
            continueOnError: continueOnError,
            skipExisting: skipExisting,
            dryRun: dryRun,
            include: include,
            exclude: exclude,
            perFileTimeout: perFileTimeout,
            credential: try await credentialProvider(),
            makeTransport: makeTransport,
            onAction: onAction
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func updateMetadata(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        update: SMBFileMetadataUpdate,
        directory: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, idempotent: false, operationName: "SET_METADATA") { session, treeId in
            let fileId = try await session.create(treeId: treeId, request: .metadata(path: path, directory: directory))
            do {
                try await session.setBasicInfo(treeId: treeId, fileId: fileId, update: update)
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
            } catch {
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                throw error
            }
        }
    }

    public static func updateMetadata(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        update: SMBFileMetadataUpdate,
        directory: Bool = false,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() }
    ) async throws {
        try await updateMetadata(
            host: host,
            port: port,
            share: share,
            path: path,
            update: update,
            directory: directory,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func rename(
        host: String,
        port: UInt16 = 445,
        share: String,
        fromPath: String,
        toPath: String,
        replaceIfExists: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, idempotent: false, operationName: "RENAME") { session, treeId in
            let fileId = try await session.create(treeId: treeId, request: .rename(path: fromPath))
            do {
                try await session.rename(treeId: treeId, fileId: fileId, newPath: toPath, replaceIfExists: replaceIfExists)
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
            } catch {
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                throw error
            }
        }
    }

    public static func rename(
        host: String,
        port: UInt16 = 445,
        share: String,
        fromPath: String,
        toPath: String,
        replaceIfExists: Bool = false,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() }
    ) async throws {
        try await rename(
            host: host,
            port: port,
            share: share,
            fromPath: fromPath,
            toPath: toPath,
            replaceIfExists: replaceIfExists,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func delete(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        directory: Bool = false,
        recursive: Bool = false,
        continueOnError: Bool = false,
        dryRun: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, idempotent: false, operationName: "DELETE") { session, treeId in
            if recursive {
                try await session.deleteRecursively(
                    treeId: treeId,
                    path: path,
                    directory: directory,
                    continueOnError: continueOnError,
                    dryRun: dryRun,
                    onAction: onAction
                )
                return
            }
            if dryRun {
                if let onAction {
                    await session.invokeSyncUserCallback(label: "recursive.onAction") {
                        onAction(SMBRecursiveAction(kind: .delete, path: path))
                    }
                }
                return
            }
            try await session.deleteNonRecursive(treeId: treeId, path: path, directory: directory)
        }
    }

    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func delete(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        directory: Bool = false,
        recursive: Bool = false,
        continueOnError: Bool = false,
        dryRun: Bool = false,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() },
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try await delete(
            host: host,
            port: port,
            share: share,
            path: path,
            directory: directory,
            recursive: recursive,
            continueOnError: continueOnError,
            dryRun: dryRun,
            credential: try await credentialProvider(),
            makeTransport: makeTransport,
            onAction: onAction
        )
    }

    @discardableResult
    private static func createDirectoryIfNeeded(
        host: String,
        port: UInt16,
        share: String,
        path: String,
        credential: SMBCredential,
        timeout: Duration?,
        makeTransport: (@Sendable () -> SMBTransport)?
    ) async throws -> Bool {
        do {
            try await makeDirectory(
                host: host,
                port: port,
                share: share,
                path: path,
                credential: credential,
                timeout: timeout,
                makeTransport: makeTransport
            )
            return true
        } catch SMBError.nameCollision {
            return false
        }
    }

    private static func joinSMBPath(_ parent: String, _ child: String) -> String {
        let trimmedParent = SMBPathSeparator.trimmingBoundarySeparators(parent, kind: .smb)
        if trimmedParent.isEmpty { return child }
        return "\(trimmedParent)\\\(child)"
    }

}

extension Error {
    var isSMBConnectionLoss: Bool {
        guard let transportError = self as? SMBTransportError else { return false }
        switch transportError {
        case .connectionClosed, .socketFailure, .timedOut:
            return true
        case .invalidAddress:
            return false
        }
    }
}

/// Demux 済み response frame とその wire 上の出自。SMB3 transform から復号された frame は
/// AEAD で完全性検証済みなので、署名必須の対象は平文で届いた frame だけ (MS-SMB2 §3.2.5.1.3)。
private struct SMBReceivedFrame {
    let bytes: [UInt8]
    // Transform SessionIds are required to be nonzero, so zero doubles as the plaintext
    // sentinel without enlarging the hot-path frame value with an Optional payload.
    let transformSessionId: UInt64
    var decryptedFromTransform: Bool { transformSessionId != 0 }
    let generation: UInt64
}

/// Stable session-local identity for a request before it has a wire MessageId.
/// The legacy transaction path attaches this identity to its existing pending record;
/// it does not use the identity to allocate or send packets yet.
struct SMBRequestIdentity: Hashable, Sendable {
    let sessionInstance: UUID
    let generation: UInt64
    // A per-session counter, not a UUID: identities are minted on every request, and on Linux
    // UUID() reads the system random source each time (issue 010 showed per-request costs show up
    // in the Linux performance gate). sessionInstance already makes the triple unique across sessions.
    let requestSequence: UInt64

    func hash(into hasher: inout Hasher) {
        // Request maps are scoped to one SMBSession, where this nonwrapping sequence is unique.
        // Equality still checks the full identity tuple, including the cross-session UUID.
        hasher.combine(requestSequence)
    }
}

/// Clock and sleeper used together by request retirement and future wire deadlines.
/// Task.sleep uses the same monotonic clock as ContinuousClock and retains the current
/// production timer behavior. Tests inject both closures from one virtual time source.
struct SMBSessionMonotonicTime: Sendable {
    let now: @Sendable () -> ContinuousClock.Instant
    let sleep: @Sendable (Duration) async throws -> Void

    static func production() -> SMBSessionMonotonicTime {
        let clock = ContinuousClock()
        return SMBSessionMonotonicTime(
            now: { clock.now },
            sleep: { try await Task.sleep(for: $0) }
        )
    }
}

enum SMBRequestCallerState: Equatable, Sendable {
    case pending
    case noWireWork
    case success
    case localRefusal
    case cancelled
    case timedOut
    case transportError
}

enum SMBRequestSendState: Equatable, Sendable {
    case notStarted
    case neverSubmitted
    case committed(messageId: UInt64, charge: UInt16)
    case fullySent
    case failed
}

enum SMBRequestWireState: Equatable, Sendable {
    case notApplicable
    case waiting
    case statusPending(asyncId: UInt64)
    case finalAccepted
    case sessionTerminal
}

enum SMBRequestCreditState: Equatable, Sendable {
    case notApplicable
    case waiting
    case reserved(maximumCharge: UInt16)
    case prepared(maximumCharge: UInt16, actualCharge: UInt16)
    case committed(actualCharge: UInt16)
    case refunded
    case discardedOnTerminal
}

private enum SMBOperationBarrierProgress {
    case stateChanged
    case precommitRetirementSettled
    case terminalJoinCompleted
}

struct SMBRequestRecordSnapshot: Sendable {
    let identity: SMBRequestIdentity
    let caller: SMBRequestCallerState
    let send: SMBRequestSendState
    let wire: SMBRequestWireState
    let credit: SMBRequestCreditState
    let outstandingAcknowledgements: Int
}

private final class SMBRetirementReceiptCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isComplete: Bool { lock.withLock { completed } }

    func wait() async {
        await withCheckedContinuation { continuation in
            let alreadyCompleted = lock.withLock { () -> Bool in
                if completed { return true }
                waiters.append(continuation)
                return false
            }
            if alreadyCompleted {
                continuation.resume()
            }
        }
    }

    func complete() {
        let parked = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard !completed else { return [] }
            completed = true
            defer { waiters.removeAll() }
            return waiters
        }
        parked.forEach { $0.resume() }
    }
}

/// Immutable handle-side receipt. Copies and duplicate retire calls share one completion.
struct SMBRetirementReceipt: Sendable, Equatable {
    let identity: SMBRequestIdentity
    private let receiptUUID: UUID
    private let completion: SMBRetirementReceiptCompletion

    fileprivate init(identity: SMBRequestIdentity, completion: SMBRetirementReceiptCompletion) {
        self.identity = identity
        self.receiptUUID = UUID()
        self.completion = completion
    }

    var id: UUID { receiptUUID }
    var isComplete: Bool { completion.isComplete }

    func wait() async {
        await completion.wait()
    }

    fileprivate func markComplete() {
        completion.complete()
    }

    static func == (lhs: SMBRetirementReceipt, rhs: SMBRetirementReceipt) -> Bool {
        lhs.receiptUUID == rhs.receiptUUID
    }
}

/// Preparation identity and the only post-reclamation route to its retirement receipt.
/// `receiptSlot` is read and written only by the owning SMBSession actor.
final class SMBTransferRequestHandle: @unchecked Sendable, Hashable {
    let key: SMBTransferRequestKey
    fileprivate var receiptSlot: SMBRetirementReceipt?

    init(key: SMBTransferRequestKey) {
        self.key = key
    }

    static func == (lhs: SMBTransferRequestHandle, rhs: SMBTransferRequestHandle) -> Bool {
        lhs.key == rhs.key
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(key)
    }
}

enum SMBUnsentRetirementDecision: Sendable {
    case retiredLocally(SMBRetirementReceipt)
    case alreadyRetired(SMBRetirementReceipt)
    case committedNeedsWireDrain(SMBRequestIdentity)
}

enum SMBRequestRefundOwner: Hashable, Sendable {
    case surplus
    case residual
    case lateReservation
}

enum SMBRequestRetirementEffectOwner: Hashable, Sendable {
    case removeQueuedItem
    case releaseTimer
    case completeCaller
}

enum SMBRequestAcknowledgementState: Equatable, Sendable {
    case pending
    case acknowledged
}

struct SMBRequestAcknowledgementSnapshot: Sendable {
    let reservationSettlement: SMBRequestAcknowledgementState?
    let refunds: [SMBRequestRefundOwner: SMBRequestAcknowledgementState]
    let effects: [SMBRequestRetirementEffectOwner: SMBRequestAcknowledgementState]

    var outstandingCount: Int {
        [reservationSettlement].compactMap { $0 }.filter { $0 == .pending }.count
            + refunds.values.filter { $0 == .pending }.count
            + effects.values.filter { $0 == .pending }.count
    }
}

/// One-shot credit refund right. The token is consumed synchronously before the async
/// credit-window acknowledgement begins, so overlapping retirement effects cannot refund
/// the same credit twice.
final class SMBOneShotCreditRefundToken: @unchecked Sendable {
    private let lock = NSLock()
    private let charge: UInt16
    private var consumed = false

    init(charge: UInt16) {
        self.charge = charge
    }

    func consume() -> UInt16? {
        lock.withLock {
            guard !consumed, charge > 0 else { return nil }
            consumed = true
            return charge
        }
    }
}

/// Commit-1 request record. It is prepared for future callers; existing post-auth callers
/// remain on the MessageId-first transaction path in this milestone.
actor SMBUnsentRequestRecord {
    let identity: SMBRequestIdentity
    private let maximumCharge: UInt16
    private let refundCredits: @Sendable (UInt16) async -> Void
    private let removeQueuedItem: @Sendable () async -> Void
    private let releaseTimer: @Sendable () async -> Void
    private let completeCaller: @Sendable () async -> Void
    private let onDeinit: @Sendable () -> Void

    private var caller: SMBRequestCallerState = .pending
    private var send: SMBRequestSendState = .notStarted
    private var wire: SMBRequestWireState = .notApplicable
    private var credit: SMBRequestCreditState
    private var sessionTerminal = false
    private var reservationTask: Task<UInt16, Error>?
    private var reservationSettlementState: SMBRequestAcknowledgementState?
    private var acknowledgementCountWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var onlyPendingRefundWaiters: [(owner: SMBRequestRefundOwner, continuation: CheckedContinuation<Void, Never>)] = []
    private var refundStates: [SMBRequestRefundOwner: SMBRequestAcknowledgementState] = [:]
    private var effectStates: [SMBRequestRetirementEffectOwner: SMBRequestAcknowledgementState] = [:]
    private var retired = false
    private var retirementReceipt: SMBRetirementReceipt?

    private var outstandingAcknowledgements: Int {
        acknowledgementSnapshot().outstandingCount
    }

    init(
        identity: SMBRequestIdentity,
        maximumCharge: UInt16,
        reservedCharge: UInt16? = nil,
        refundCredits: @escaping @Sendable (UInt16) async -> Void,
        removeQueuedItem: @escaping @Sendable () async -> Void = {},
        releaseTimer: @escaping @Sendable () async -> Void = {},
        completeCaller: @escaping @Sendable () async -> Void = {},
        onDeinit: @escaping @Sendable () -> Void = {}
    ) {
        precondition(maximumCharge > 0)
        self.identity = identity
        self.maximumCharge = maximumCharge
        self.refundCredits = refundCredits
        self.removeQueuedItem = removeQueuedItem
        self.releaseTimer = releaseTimer
        self.completeCaller = completeCaller
        self.onDeinit = onDeinit
        if let reservedCharge {
            precondition(reservedCharge > 0 && reservedCharge <= maximumCharge)
            self.credit = .reserved(maximumCharge: reservedCharge)
        } else {
            self.credit = .waiting
        }
    }

    deinit {
        onDeinit()
    }

    /// Reserves an exact charge using the credit window before handing its known charge
    /// to the settlement observer. No caller-supplied work can throw after acquisition.
    func startCreditReservation(window: SMB2CreditWindow, charge: UInt16) -> Bool {
        guard canStartCreditReservation(charge: charge) else { return false }
        reservationSettlementState = .pending
        let task = Task<UInt16, Error> {
            _ = try await window.reserve(charge: charge)
            return charge
        }
        ownCreditReservation(task)
        return true
    }

    /// Reserves up to the requested maximum directly from the credit window. Its acquired
    /// value is the Task result, with no intervening throwing processing before settlement.
    func startCreditReservation(window: SMB2CreditWindow, maximumCharge requestedMaximumCharge: UInt16) -> Bool {
        guard canStartCreditReservation(charge: requestedMaximumCharge) else { return false }
        reservationSettlementState = .pending
        let task = Task<UInt16, Error> {
            try await window.reserveUpTo(maximumCharge: requestedMaximumCharge)
        }
        ownCreditReservation(task)
        return true
    }

    private func canStartCreditReservation(charge: UInt16) -> Bool {
        guard !retired, !sessionTerminal, reservationTask == nil,
              reservationSettlementState == nil, case .waiting = credit,
              charge > 0, charge <= maximumCharge else {
            return false
        }
        return true
    }

    private func ownCreditReservation(_ task: Task<UInt16, Error>) {
        reservationTask = task
        Task { [self] in
            let result = await task.result
            creditReservationDidSettle(result)
        }
    }

    /// Claims the actual packet charge and starts a one-shot refund for a shrink surplus.
    func prepareCredit(actualCharge: UInt16) -> Bool {
        guard !retired, !sessionTerminal, actualCharge > 0, actualCharge <= maximumCharge,
              case .reserved(let reservedCharge) = credit,
              actualCharge <= reservedCharge else {
            return false
        }
        credit = .prepared(maximumCharge: reservedCharge, actualCharge: actualCharge)
        let surplus = reservedCharge - actualCharge
        if surplus > 0 {
            let token = SMBOneShotCreditRefundToken(charge: surplus)
            beginRefund(owner: .surplus, token: token)
        }
        return true
    }

    /// Synchronous commit boundary for later activation work. After commit, credit is
    /// consumed by the wire and local retirement cannot refund it.
    func commitSend(messageId: UInt64) -> Bool {
        guard !retired, !sessionTerminal, case .notStarted = send else { return false }
        let actualCharge: UInt16
        switch credit {
        case .reserved(let reservedCharge):
            actualCharge = reservedCharge
        case .prepared(_, let preparedCharge):
            actualCharge = preparedCharge
        case .notApplicable, .waiting, .committed, .refunded, .discardedOnTerminal:
            return false
        }
        credit = .committed(actualCharge: actualCharge)
        send = .committed(messageId: messageId, charge: actualCharge)
        wire = .waiting
        return true
    }

    @discardableResult
    func markCallerTerminal(_ state: SMBRequestCallerState) -> Bool {
        guard case .pending = caller, state != .pending else { return false }
        caller = state
        beginEffect(owner: .completeCaller, completeCaller)
        return true
    }

    func markSendFullySent() {
        guard case .committed = send else { return }
        send = .fullySent
    }

    func markSendFailed() {
        guard case .committed = send else { return }
        send = .failed
    }

    func markWireStatusPending(asyncId: UInt64) {
        guard case .waiting = wire else { return }
        wire = .statusPending(asyncId: asyncId)
    }

    func markWireFinalAccepted() {
        switch wire {
        case .waiting, .statusPending:
            wire = .finalAccepted
        case .notApplicable, .finalAccepted, .sessionTerminal:
            break
        }
    }

    func markSessionTerminal() {
        guard !sessionTerminal else { return }
        sessionTerminal = true
        wire = .sessionTerminal
        reservationTask?.cancel()
        if reservationSettlementState == .pending, case .waiting = credit {
            // Keep the reservation pending until its already-owned settlement observer
            // learns whether a grant won before cancellation.
        } else if case .waiting = credit {
            credit = .discardedOnTerminal
        } else if case .reserved = credit {
            credit = .discardedOnTerminal
        } else if case .prepared = credit {
            credit = .discardedOnTerminal
        } else if case .committed = credit {
            credit = .discardedOnTerminal
        }
    }

    func retireUnsent() -> SMBUnsentRetirementDecision {
        if let retirementReceipt {
            return .alreadyRetired(retirementReceipt)
        }
        guard case .notStarted = send else {
            return .committedNeedsWireDrain(identity)
        }

        retired = true
        markCallerTerminal(.localRefusal)
        send = .neverSubmitted
        let completion = SMBRetirementReceiptCompletion()
        let receipt = SMBRetirementReceipt(identity: identity, completion: completion)
        retirementReceipt = receipt

        beginEffect(owner: .removeQueuedItem, removeQueuedItem)
        beginEffect(owner: .releaseTimer, releaseTimer)

        if reservationSettlementState == .pending {
            reservationTask?.cancel()
        } else if sessionTerminal {
            credit = .discardedOnTerminal
        } else {
            beginResidualRefundForRetirement()
        }
        completeReceiptIfReady()
        return .retiredLocally(receipt)
    }

    func snapshot() -> SMBRequestRecordSnapshot {
        SMBRequestRecordSnapshot(
            identity: identity,
            caller: caller,
            send: send,
            wire: wire,
            credit: credit,
            outstandingAcknowledgements: outstandingAcknowledgements
        )
    }

    func acknowledgementSnapshotForTesting() -> SMBRequestAcknowledgementSnapshot {
        acknowledgementSnapshot()
    }

    func waitForOnlyPendingRefundAcknowledgementForTesting(_ owner: SMBRequestRefundOwner) async {
        if onlyPendingRefundAcknowledgementIs(owner) { return }
        await withCheckedContinuation { continuation in
            if onlyPendingRefundAcknowledgementIs(owner) {
                continuation.resume()
            } else {
                onlyPendingRefundWaiters.append((owner, continuation))
            }
        }
    }

    func waitForAcknowledgementCountForTesting(atMost target: Int) async {
        if outstandingAcknowledgements <= target { return }
        await withCheckedContinuation { continuation in
            if outstandingAcknowledgements <= target {
                continuation.resume()
            } else {
                acknowledgementCountWaiters.append((target, continuation))
            }
        }
    }

    private func beginResidualRefundForRetirement() {
        let residual: UInt16
        switch credit {
        case .reserved(let reservedCharge):
            residual = reservedCharge
        case .prepared(_, let actualCharge):
            residual = actualCharge
        case .notApplicable, .waiting, .committed, .refunded, .discardedOnTerminal:
            return
        }
        guard residual > 0 else { return }
        let token = SMBOneShotCreditRefundToken(charge: residual)
        beginRefund(owner: .residual, token: token)
    }

    private func beginRefund(owner: SMBRequestRefundOwner, token: SMBOneShotCreditRefundToken) {
        guard refundStates[owner] == nil, let charge = token.consume() else { return }
        refundStates[owner] = .pending
        resumeAcknowledgementWaiters()
        let refundCredits = self.refundCredits
        Task { [self] in
            await refundCredits(charge)
            refundDidAcknowledge(owner)
        }
    }

    private func beginEffect(
        owner: SMBRequestRetirementEffectOwner,
        _ effect: @escaping @Sendable () async -> Void
    ) {
        guard effectStates[owner] == nil else { return }
        effectStates[owner] = .pending
        resumeAcknowledgementWaiters()
        Task { [self] in
            await effect()
            retirementEffectDidAcknowledge(owner)
        }
    }

    private func creditReservationDidSettle(_ result: Result<UInt16, Error>) {
        reservationTask = nil
        if case .success(let reservedCharge) = result {
            if sessionTerminal {
                credit = .discardedOnTerminal
            } else if retired {
                let token = SMBOneShotCreditRefundToken(charge: reservedCharge)
                beginRefund(owner: .lateReservation, token: token)
            } else if reservedCharge > 0, reservedCharge <= maximumCharge {
                credit = .reserved(maximumCharge: reservedCharge)
            } else {
                credit = .refunded
            }
        } else if sessionTerminal {
            credit = .discardedOnTerminal
        } else if !retired {
            credit = .waiting
        }
        reservationSettlementState = .acknowledged
        resumeAcknowledgementWaiters()
        if retired && !sessionTerminal && refundStates.isEmpty {
            beginResidualRefundForRetirement()
        }
        completeReceiptIfReady()
    }

    private func refundDidAcknowledge(_ owner: SMBRequestRefundOwner) {
        guard refundStates[owner] == .pending else { return }
        refundStates[owner] = .acknowledged
        resumeAcknowledgementWaiters()
        completeReceiptIfReady()
    }

    private func retirementEffectDidAcknowledge(_ owner: SMBRequestRetirementEffectOwner) {
        guard effectStates[owner] == .pending else { return }
        effectStates[owner] = .acknowledged
        resumeAcknowledgementWaiters()
        completeReceiptIfReady()
    }

    private func acknowledgementSnapshot() -> SMBRequestAcknowledgementSnapshot {
        SMBRequestAcknowledgementSnapshot(
            reservationSettlement: reservationSettlementState,
            refunds: refundStates,
            effects: effectStates
        )
    }

    private func onlyPendingRefundAcknowledgementIs(_ owner: SMBRequestRefundOwner) -> Bool {
        let snapshot = acknowledgementSnapshot()
        guard snapshot.outstandingCount == 1,
              snapshot.reservationSettlement != .pending,
              snapshot.refunds[owner] == .pending,
              snapshot.refunds.allSatisfy({ $0.key == owner || $0.value == .acknowledged }),
              snapshot.effects.values.allSatisfy({ $0 == .acknowledged }) else {
            return false
        }
        return true
    }

    private func resumeAcknowledgementWaiters() {
        let readyCounts = acknowledgementCountWaiters.filter { outstandingAcknowledgements <= $0.target }
        acknowledgementCountWaiters.removeAll { outstandingAcknowledgements <= $0.target }
        readyCounts.forEach { $0.continuation.resume() }

        let readyRefunds = onlyPendingRefundWaiters.filter { onlyPendingRefundAcknowledgementIs($0.owner) }
        onlyPendingRefundWaiters.removeAll { onlyPendingRefundAcknowledgementIs($0.owner) }
        readyRefunds.forEach { $0.continuation.resume() }
    }

    private func completeReceiptIfReady() {
        guard retired, outstandingAcknowledgements == 0, let retirementReceipt else { return }
        if !sessionTerminal { credit = .refunded }
        retirementReceipt.markComplete()
    }
}

/// A variable length request reserves its CreditCharge before it fixes its payload and
/// MessageId. The send task claims the reservation exactly once; a caller that is cancelled
/// before the send task reaches it refunds the still-unclaimed credits.
private final class SMBPreReservedCredit: @unchecked Sendable {
    private let lock = NSLock()
    let charge: UInt16
    let treeIdentity: SMBTreeIdentity?
    let requestIdentity: SMBRequestIdentity?
    let cancellationToken: SMBTreeCreditCancellationToken?
    private var claimed = false
    private var released = false

    init(
        charge: UInt16,
        treeIdentity: SMBTreeIdentity? = nil,
        requestIdentity: SMBRequestIdentity? = nil,
        cancellationToken: SMBTreeCreditCancellationToken? = nil
    ) {
        self.charge = charge
        self.treeIdentity = treeIdentity
        self.requestIdentity = requestIdentity
        self.cancellationToken = cancellationToken
    }

    var payloadLimit: UInt64 {
        UInt64(charge) * UInt64(SMB2Credit.unitSize)
    }

    /// Claims the reservation and returns unused credits, if the payload is shorter than
    /// the credit-limited maximum.
    func claim(for requiredCharge: UInt16) -> UInt16? {
        lock.withLock {
            guard !claimed, !released, requiredCharge <= charge else { return nil }
            claimed = true
            return charge - requiredCharge
        }
    }

    func releaseUnclaimed() -> UInt16? {
        lock.withLock {
            guard !claimed, !released else { return nil }
            released = true
            return charge
        }
    }
}

/// Wire-path classification for the session request timeout. Ordinary transactions opt in
/// by default; only protocol operations that are expected to wait indefinitely opt out.
private enum SMBRequestTimeoutPolicy: Sendable {
    enum Exclusion: Sendable {
        case longPoll
        case blockingLock
        case namedPipeReadOrTransceive
    }

    case eligible
    case excluded(Exclusion)

    var isEligible: Bool {
        if case .eligible = self { return true }
        return false
    }
}

private enum SMBPendingResponseSendPhase {
    case registered
    case sending
    case sent
}

enum SMBResponseProtectionPolicy: Sendable {
    case sessionDefault
    case signatureOrAEADRequired
    case encryptedRequest
}

private enum SMBVerifiedResponseProtection: Equatable {
    case unprotected
    case signature
    case authenticatedEncryption
}

private struct SMBResponseSlice {
    let frame: SMBReceivedFrame
    let header: SMB2Header
}

private struct SMBValidatedResponseEffect {
    enum Kind {
        case ignored
        case interim(asyncId: UInt64, pendingCount: Int)
        case final(
            asyncId: UInt64?,
            pendingCount: Int,
            frame: SMBReceivedFrame,
            status: UInt32,
            sendPhase: SMBPendingResponseSendPhase,
            acceptedAt: ContinuousClock.Instant
        )
    }

    let messageId: UInt64
    let requestIdentity: SMBRequestIdentity?
    let credits: UInt16?
    let kind: Kind
}

private enum SMBValidatedResponseBatch {
    case single(SMBValidatedResponseEffect)
    case compound([SMBValidatedResponseEffect])
}

private struct SMBResponseCorrelationState {
    let messageId: UInt64
    let expectedCommand: UInt16
    let expectedSessionId: UInt64
    let expectedTreeId: UInt32
    let longPoll: Bool
    let cleanupFileId: SMBFileIdLedgerKey?
    let cleanupTreeIdentity: SMBTreeIdentity?
    let responseProtectionPolicy: SMBResponseProtectionPolicy
    var asyncId: UInt64?
    var pendingCount: Int
    var finalSeen: Bool
}

struct SMBFileIdLedgerKey: Hashable, Sendable {
    // FileIds are fixed at 16 bytes. Keeping their two words inline avoids allocating a
    // short Array every time a request is admitted or rechecked before MID commit.
    let treeIdentity: SMBTreeIdentity
    let firstWord: UInt64
    let secondWord: UInt64

    init(bytes: [UInt8], treeIdentity: SMBTreeIdentity) {
        precondition(bytes.count == 16, "SMB FileId ledger keys must contain exactly 16 bytes")
        self.treeIdentity = treeIdentity
        (firstWord, secondWord) = bytes.withUnsafeBytes { rawBytes in
            (
                rawBytes.loadUnaligned(fromByteOffset: 0, as: UInt64.self),
                rawBytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self)
            )
        }
    }

    init(packet: [UInt8], offset: Int, treeIdentity: SMBTreeIdentity) {
        self.treeIdentity = treeIdentity
        (firstWord, secondWord) = packet.withUnsafeBytes { rawBytes in
            (
                rawBytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self),
                rawBytes.loadUnaligned(fromByteOffset: offset + 8, as: UInt64.self)
            )
        }
    }
}

enum SMBTransferAdmissionScope: Equatable, Sendable {
    case tree(SMBTreeIdentity)
    case file(SMBFileIdLedgerKey)

    func matches(
        treeIdentity: SMBTreeIdentity?,
        fileId: SMBFileIdLedgerKey?
    ) -> Bool {
        switch self {
        case .tree(let selectedTree):
            return treeIdentity == selectedTree
        case .file(let selectedFile):
            return fileId == selectedFile
        }
    }
}

struct SMBTransferAdmissionRefusal: Error, Sendable {
    let scope: SMBTransferAdmissionScope
    let operation: String
    let callerError: any Error
}

private struct SMBTreeCreditPreparation: Sendable {
    let treeIdentity: SMBTreeIdentity
    let cancellationToken: SMBTreeCreditCancellationToken
}

private struct SMBTransferCreditPreparation: Sendable {
    let charge: UInt16
    let balance: UInt32
    let requestIdentity: SMBRequestIdentity
    let treeIdentity: SMBTreeIdentity
    let cancellationToken: SMBTreeCreditCancellationToken?
}

private enum SMBCleanupAttemptState: Equatable {
    case sending
    case draining(UInt64)
    case retiredUnknown
}

private struct SMBCleanupLedgerEntry: Equatable {
    let owner: SMBRequestIdentity
    let state: SMBCleanupAttemptState
}

struct SMBTreeCleanupIntent: Sendable {
    let owner: SMBRequestIdentity
    let facadeOwner: SMBFacadeOwner
    let deadlines: SMBCleanupDeadlines
    var timeoutIdentity: UUID?
    var timeoutTask: Task<Void, Never>?
}

private enum SMBCleanupLedgerTransition {
    case beginAttempt
    case retireUnsentForDeadline
    case abandonUnsent
    case beginDrain(messageId: UInt64)
    case finalResponse(messageId: UInt64, succeeded: Bool)
    case treeDisconnected(SMBTreeIdentity)
    case terminal
}

private enum SMBPendingResponseCompletionTarget {
    case transaction(CheckedContinuation<SMBReceivedFrame, Error>)
    // M2 supplies this ticket for transfer responses so the session can update its window.
    case transfer(SMBTransferTicket)
}

private struct SMBPendingResponse {
    let requestIdentity: SMBRequestIdentity
    let generation: UInt64
    let label: String
    let longPoll: Bool
    let requestTimeoutPolicy: SMBRequestTimeoutPolicy
    let responseProtectionPolicy: SMBResponseProtectionPolicy
    let expectedCommand: UInt16
    let expectedSessionId: UInt64
    let expectedTreeId: UInt32
    var pendingCount: Int = 0
    /// AsyncId observed on the first STATUS_PENDING interim (MS-SMB2 §3.2.5.1.5 requires
    /// storing it); nil until the request is seen going async.
    var asyncId: UInt64?
    var finalSeen = false
    var acceptedFinalFrame: SMBReceivedFrame?
    var acceptedFinalStatus: UInt32?
    var earlyReadPayloadLength: UInt32?
    var earlyWriteResult: SMBTransferFinalResult?
    let completionTarget: SMBPendingResponseCompletionTarget
    var sendTask: Task<Void, Never>?
    var timeoutTask: Task<Void, Never>?
    var timeoutIdentity: UUID?
    var responseDeadline: ContinuousClock.Instant?
    var sendPhase: SMBPendingResponseSendPhase
    var cancellationRequested = false
    var continuationResumed = false
    var cleanupFileId: SMBFileIdLedgerKey?
    var cleanupTreeIdentity: SMBTreeIdentity?
    var cleanupDeadlines: SMBCleanupDeadlines?
    var cleanupTombstone = false
    var cleanupTimeoutTask: Task<Void, Never>?
    var cleanupDrainTask: Task<Void, Never>?
    var cleanupTimeoutIdentity: UUID?
    var cleanupDrainIdentity: UUID?
    var wireDrainDeadline: ContinuousClock.Instant?
    var wireDrainTask: Task<Void, Never>?
    var wireDrainIdentity: UUID?
    var wireDrainExpired = false
    var wireDrainCompleted = false
    var cancelQueued = false
    var cancelSendOwned = false
    var usesSenderLoop = false
}

private typealias SMBWireSendClosure = @Sendable ([UInt8], UInt64, UInt16?) async throws -> Void

private enum SMBPostAuthSendKind {
    case signed
    case validateNegotiate(encrypt: Bool)
}

private struct SMBQueuedPostAuthRequest {
    let identity: SMBRequestIdentity
    var packet: [UInt8]?
    let command: UInt16
    let sessionId: UInt64
    let treeId: UInt32
    let generation: UInt64
    let responseLabel: String
    let longPoll: Bool
    let requestTimeoutPolicy: SMBRequestTimeoutPolicy
    let responseProtectionPolicy: SMBResponseProtectionPolicy
    let cleanupKey: SMBFileIdLedgerKey?
    let treeIdentity: SMBTreeIdentity?
    let cleanupTreeIdentity: SMBTreeIdentity?
    let cleanupDeadlines: SMBCleanupDeadlines?
    let creditCancellationToken: SMBTreeCreditCancellationToken?
    let reservedCharge: UInt16
    let completionTarget: SMBPendingResponseCompletionTarget
    let sendKind: SMBPostAuthSendKind
}

private struct SMBQueuedControlSend {
    let requestIdentity: SMBRequestIdentity
    let generation: UInt64
}

private enum SMBTransferDeliveryState: Equatable {
    case pending
    case active
    case delivered
    case failed
    case discarded
    case notApplicable
}

enum SMBTransferRecordReclamation {
    static func isReady(
        hasExternalOwner: Bool,
        reservationPending: Bool,
        slotReleased: Bool,
        deliveryUnresolved: Bool,
        retirementReceiptComplete: Bool,
        outstandingCreditGrantAcknowledgements: Int
    ) -> Bool {
        !hasExternalOwner
            && !reservationPending
            && slotReleased
            && !deliveryUnresolved
            && retirementReceiptComplete
            && outstandingCreditGrantAcknowledgements == 0
    }
}

enum SMBTransferRetiringSlotRelease {
    static func isReady(
        hasReceipt: Bool,
        queueRemovalAcknowledged: Bool,
        refundAcknowledged: Bool,
        refundsPending: Int,
        timerAcknowledged: Bool,
        reservationPending: Bool,
        hasExternalOwner: Bool,
        packetOwned: Bool
    ) -> Bool {
        hasReceipt
            && queueRemovalAcknowledged
            && refundAcknowledged
            && refundsPending == 0
            && timerAcknowledged
            && !reservationPending
            && !hasExternalOwner
            && !packetOwned
    }
}

enum SMBTransferRetirementReceiptReadiness {
    static func isReady(
        hasReceipt: Bool,
        queueRemovalAcknowledged: Bool,
        refundAcknowledged: Bool,
        refundsPending: Int,
        timerAcknowledged: Bool,
        reservationPending: Bool,
        supplierOwned: Bool,
        decodeOwned: Bool,
        deliveryOwned: Bool,
        selectedPrecommitOwned: Bool,
        packetOwned: Bool,
        slotReleased: Bool
    ) -> Bool {
        hasReceipt
            && queueRemovalAcknowledged
            && refundAcknowledged
            && refundsPending == 0
            && timerAcknowledged
            && !reservationPending
            && !supplierOwned
            && !decodeOwned
            && !deliveryOwned
            && !selectedPrecommitOwned
            && !packetOwned
            && slotReleased
    }
}

struct SMBTransferRequestOwnershipSnapshot: Equatable, Sendable {
    let identity: SMBRequestIdentity
    let command: UInt16
    let transferIdentifier: UInt64
    let slotIndex: Int
    let slotSequence: UInt64
    let caller: SMBRequestCallerState
    let send: SMBRequestSendState
    let wire: SMBRequestWireState
    let credit: SMBRequestCreditState
    let packetOwned: Bool
    let selectedPrecommitOwned: Bool
    let slotReleased: Bool
    let slotVacant: Bool
    let duplicateRetirementObserved: Bool
    let offset: UInt64?
    let supplierOwned: Bool
    let decodeOwned: Bool
    let deliveryUnresolved: Bool
    let deliveryOwned: Bool
    let deliveryDiscarded: Bool
    let reservedCharge: UInt16
    let outstandingCreditGrantAcknowledgements: Int
    let retirementReceiptIdentifier: UUID?
    let retirementReceiptComplete: Bool
    let retirementRefundsPending: Int
    let epochOutstandingOwnerCount: Int
}

private final class SMBTransferRequestOwner {
    let handle: SMBTransferRequestHandle
    let window: SMBTransferWindow
    var ticket: SMBTransferTicket?
    var supplierOwned: Bool
    var decodeOwned = false
    var deliveryOwned = false
    var selectedPrecommitOwned = false
    var packetOwned = false
    var reservationPending = false
    var slotReleased = false
    var deliveryState: SMBTransferDeliveryState = .pending
    var reservedCharge: UInt16 = 0
    var retirementReceipt: SMBRetirementReceipt?
    var retirementQueueRemovalAcknowledged = false
    var retirementRefundAcknowledged = false
    var retirementRefundsPending = 0
    var retirementTimerAcknowledged = true
    var admissionRefusal: SMBTransferAdmissionRefusal?

    init(handle: SMBTransferRequestHandle, window: SMBTransferWindow, supplierOwned: Bool) {
        self.handle = handle
        self.window = window
        self.supplierOwned = supplierOwned
    }

    var hasExternalOwner: Bool {
        supplierOwned || decodeOwned || deliveryOwned || selectedPrecommitOwned
    }

    var canCloseRetirementReceipt: Bool {
        SMBTransferRetirementReceiptReadiness.isReady(
            hasReceipt: retirementReceipt != nil,
            queueRemovalAcknowledged: retirementQueueRemovalAcknowledged,
            refundAcknowledged: retirementRefundAcknowledged,
            refundsPending: retirementRefundsPending,
            timerAcknowledged: retirementTimerAcknowledged,
            reservationPending: reservationPending,
            supplierOwned: supplierOwned,
            decodeOwned: decodeOwned,
            deliveryOwned: deliveryOwned,
            selectedPrecommitOwned: selectedPrecommitOwned,
            packetOwned: packetOwned,
            slotReleased: slotReleased
        )
    }

    var canReleaseRetiringSlot: Bool {
        SMBTransferRetiringSlotRelease.isReady(
            hasReceipt: retirementReceipt != nil,
            queueRemovalAcknowledged: retirementQueueRemovalAcknowledged,
            refundAcknowledged: retirementRefundAcknowledged,
            refundsPending: retirementRefundsPending,
            timerAcknowledged: retirementTimerAcknowledged,
            reservationPending: reservationPending,
            hasExternalOwner: hasExternalOwner,
            packetOwned: packetOwned
        )
    }
}

private struct SMBTransferRetirementRefundWork: Sendable {
    let requestIdentity: SMBRequestIdentity
    let transferIdentifier: UInt64
    let ticket: SMBTransferTicket?
    let charge: UInt16
}

private enum SMBTransferRequestTransition {
    case beginPreparing(
        identity: SMBRequestIdentity,
        candidateLength: UInt32,
        countsTowardWireDrain: Bool,
        supplierOwned: Bool
    )
    case reservationPending(slotIndex: Int)
    case reservationSettled(slotIndex: Int, charge: UInt16, cancellationToken: SMBTreeCreditCancellationToken?)
    case selectedPrecommit(SMBTransferTicket)
    case precommitRejected(SMBTransferTicket, caller: SMBRequestCallerState)
    case selectedPrecommitReturned(SMBTransferTicket, at: ContinuousClock.Instant)
    case wireCommitted(SMBTransferTicket, messageId: UInt64, charge: UInt16)
    case wireStatusPending(SMBTransferTicket, asyncId: UInt64)
    case wireFinalAccepted(SMBTransferTicket, at: ContinuousClock.Instant, hasGrant: Bool)
    case finalCreditGrantAcknowledged(SMBTransferTicket)
    case callerTerminal(SMBTransferTicket, state: SMBRequestCallerState, wire: SMBRequestWireState?)
    case retirementRefundAcknowledged(SMBTransferTicket, at: ContinuousClock.Instant)
    case preparationRetirementAcknowledged(SMBRequestIdentity, at: ContinuousClock.Instant)
    case admissionRefusal(SMBTransferTicket, SMBTransferAdmissionRefusal, at: ContinuousClock.Instant)
    case admissionRefusalPreparation(SMBRequestIdentity, SMBTransferAdmissionRefusal, at: ContinuousClock.Instant)
    case revokePreparing(slotIndex: Int, at: ContinuousClock.Instant?)
    case sourceEOF(slotIndex: Int, at: ContinuousClock.Instant)
    case supplierReturned(slotIndex: Int)
    case commit(
        slotIndex: Int,
        identity: SMBRequestIdentity,
        messageID: UInt64,
        requestedLength: UInt32,
        at: ContinuousClock.Instant?
    )
    case sendStarted(SMBTransferTicket)
    case retireUnsent(SMBTransferTicket, at: ContinuousClock.Instant)
    case finishUnsentRetirement(SMBTransferTicket, at: ContinuousClock.Instant)
    case fullySent(SMBTransferTicket, responseDeadline: ContinuousClock.Instant?, at: ContinuousClock.Instant?)
    case sendOwnerReturned(SMBTransferTicket, at: ContinuousClock.Instant?)
    case acceptFinal(SMBTransferTicket, result: SMBTransferFinalResult, at: ContinuousClock.Instant?)
    case finishDecode(SMBTransferTicket, result: SMBTransferFinalResult, at: ContinuousClock.Instant?)
    case beginDecode(SMBTransferTicket)
    case beginDelivery
    case finishDelivery(
        SMBTransferTicket,
        advanceFrontier: Bool,
        outcome: SMBTransferDeliveryState
    )
    case releaseSlot(SMBTransferTicket)
    case discardCompleted(SMBTransferTicket, forStop: Bool)
    case stop(SMBTransferStopReason, at: ContinuousClock.Instant, cleanupTimeout: Duration, operationDeadline: ContinuousClock.Instant?)
    case terminalClose
    case terminalJoin(at: ContinuousClock.Instant)
    case beginNextEpoch(offset: UInt64)
}

private enum SMBTransferRequestTransitionResult {
    case slot(Int?)
    case ticket(SMBTransferTicket?)
    case retirement(SMBTransferRetirement?)
    case bool(Bool)
    case epoch(Bool)
    case retirementDecision(SMBUnsentRetirementDecision, shouldStartPump: Bool)
    case none
}

/// The session actor's canonical state for a post-auth request. The pending-response
/// dictionary remains the MessageId demux index; this actor-owned reference record keeps
/// caller, send, wire, credit, deadline, and queue ownership without a per-request actor.
private final class SMBSessionActiveRequestRecord {
    let identity: SMBRequestIdentity
    let command: UInt16
    let sessionId: UInt64
    let treeId: UInt32
    let fileId: SMBFileIdLedgerKey?
    let cleanupKey: SMBFileIdLedgerKey?
    let treeIdentity: SMBTreeIdentity?
    let cleanupTreeIdentity: SMBTreeIdentity?
    let cleanupDeadlines: SMBCleanupDeadlines?
    var creditCancellationToken: SMBTreeCreditCancellationToken?
    var cleanupTimeoutTask: Task<Void, Never>?
    var cleanupTimeoutIdentity: UUID?
    var messageId: UInt64?
    let maximumCreditCharge: UInt16
    let longPoll: Bool
    let requestTimeoutPolicy: SMBRequestTimeoutPolicy
    let responseProtectionPolicy: SMBResponseProtectionPolicy
    let operationDeadline: ContinuousClock.Instant?
    var caller: SMBRequestCallerState = .pending
    var send: SMBRequestSendState = .notStarted
    var wire: SMBRequestWireState = .notApplicable
    var credit: SMBRequestCreditState = .waiting
    var creditRefundPending = false
    var queuedRequestOwned = false
    var unselectedControlOwned = false
    var originalSendOwned = false
    var selectedCancelOwned = false
    var fullSendCompletedAt: ContinuousClock.Instant?
    var originalSendOwnerRecoveredAt: ContinuousClock.Instant?
    var wireDrainDeadline: ContinuousClock.Instant?
    var wireDrainTask: Task<Void, Never>?
    var wireDrainTimerIdentity: UUID?
    var finalAcceptedAt: ContinuousClock.Instant?
    var outstandingCreditGrantAcknowledgements = 0
    var admissionRefusal: SMBTransferAdmissionRefusal?
    var transferOwner: SMBTransferRequestOwner?

    init(
        identity: SMBRequestIdentity,
        command: UInt16,
        sessionId: UInt64,
        treeId: UInt32,
        fileId: SMBFileIdLedgerKey?,
        cleanupKey: SMBFileIdLedgerKey?,
        treeIdentity: SMBTreeIdentity?,
        cleanupTreeIdentity: SMBTreeIdentity?,
        cleanupDeadlines: SMBCleanupDeadlines?,
        creditCancellationToken: SMBTreeCreditCancellationToken?,
        cleanupTimeoutTask: Task<Void, Never>? = nil,
        cleanupTimeoutIdentity: UUID? = nil,
        maximumCreditCharge: UInt16,
        longPoll: Bool,
        requestTimeoutPolicy: SMBRequestTimeoutPolicy,
        responseProtectionPolicy: SMBResponseProtectionPolicy,
        operationDeadline: ContinuousClock.Instant?
    ) {
        self.identity = identity
        self.command = command
        self.sessionId = sessionId
        self.treeId = treeId
        self.fileId = fileId
        self.cleanupKey = cleanupKey
        self.treeIdentity = treeIdentity
        self.cleanupTreeIdentity = cleanupTreeIdentity
        self.cleanupDeadlines = cleanupDeadlines
        self.creditCancellationToken = creditCancellationToken
        self.cleanupTimeoutTask = cleanupTimeoutTask
        self.cleanupTimeoutIdentity = cleanupTimeoutIdentity
        self.maximumCreditCharge = maximumCreditCharge
        self.longPoll = longPoll
        self.requestTimeoutPolicy = requestTimeoutPolicy
        self.responseProtectionPolicy = responseProtectionPolicy
        self.operationDeadline = operationDeadline
    }
}

private enum SMBReaderLifecycle {
    case dormant(generation: UInt64)
    case running(generation: UInt64, handle: UUID)
    case stopping(generation: UInt64, handle: UUID, reason: String)
    case stopped(generation: UInt64)

    var activeGeneration: UInt64? {
        switch self {
        case .dormant(let generation), .running(let generation, _):
            generation
        case .stopping, .stopped:
            nil
        }
    }

    var isTerminal: Bool {
        switch self {
        case .stopping, .stopped:
            true
        case .dormant, .running:
            false
        }
    }
}

private struct SMBReadTransferHandle: Sendable {
    let identifier: UInt64
    let generation: UInt64
}

private struct SMBWriteTransferHandle: Sendable {
    let identifier: UInt64
    let generation: UInt64
}

private enum SMBReadTransferAdmissionResult: Sendable {
    case committed(creditBalance: UInt32, creditRevision: UInt64)
    case retry
    case wait(revision: UInt64, creditRevision: UInt64?)
    case stopped(revision: UInt64)
    case complete
}

private struct SMBWriteTransferPreparation: Sendable {
    let slotIndex: Int
    let offset: UInt64
    let candidateLength: UInt32
    let supplierLength: Int?
}

private enum SMBWriteTransferCommitResult: Sendable {
    case committed(length: UInt32, creditBalance: UInt32, creditRevision: UInt64)
    case wait(revision: UInt64, creditRevision: UInt64)
    case stopped(revision: UInt64)
    case complete
}

private enum SMBWriteTransferDriverFinish: @unchecked Sendable {
    case retired(ticket: SMBTransferTicket, advanceFrontier: Bool)
    case protocolFailure(ticket: SMBTransferTicket, error: Error)
    case sourceEOF(slotIndex: Int)
    case sourceFailure(slotIndex: Int, offset: UInt64, error: Error)
    case suppliedChunk(slotIndex: Int, offset: UInt64, maximumLength: Int)
}

private enum SMBWriteTransferDriverAction: @unchecked Sendable {
    case preparation(SMBWriteTransferPreparation)
    case committed(length: Int)
    case retirement(SMBTransferRetirement)
    case complete
    case failed(Error)
}

/// WRITE protocol state lives on the session actor; the API task owns source callbacks,
/// ordered ACK retirement, drain, and any terminal join.
private final class SMBSessionWriteTransfer {
    let handle: SMBWriteTransferHandle
    let generation: UInt64
    let treeId: UInt32
    let fileId: [UInt8]
    let startingOffset: UInt64
    let operationDeadline: ContinuousClock.Instant?
    let window: SMBTransferWindow
    let retireSuccessfulWritesInline: Bool
    var sourceEOF = false
    var operationDeadlineStopRecorded = false
    var revision: UInt64 = 0
    var creditRevision: UInt64 = 0
    var eventWaiters: [CheckedContinuation<Void, Never>] = []
    var drainTimerIdentity: UUID?
    var drainTimerDeadline: ContinuousClock.Instant?
    var drainTimer: Task<Void, Never>?

    init(
        handle: SMBWriteTransferHandle,
        generation: UInt64,
        treeId: UInt32,
        fileId: [UInt8],
        startingOffset: UInt64,
        operationDeadline: ContinuousClock.Instant?,
        retireSuccessfulWritesInline: Bool
    ) {
        self.handle = handle
        self.generation = generation
        self.treeId = treeId
        self.fileId = fileId
        self.startingOffset = startingOffset
        self.operationDeadline = operationDeadline
        self.retireSuccessfulWritesInline = retireSuccessfulWritesInline
        self.window = SMBTransferWindow(
            transferIdentifier: handle.identifier,
            direction: .write,
            startingOffset: startingOffset
        )
    }
}

private struct SMBReadTransferRetirementFinish: @unchecked Sendable {
    let ticket: SMBTransferTicket
    let advanceFrontier: Bool
    let callbackError: Error?
    let callerCancelled: Bool
}

private struct SMBReadTransferDecodeWork: @unchecked Sendable {
    let ticket: SMBTransferTicket
    let frame: SMBReceivedFrame
}

private enum SMBReadTransferDriverFinish: @unchecked Sendable {
    case retirement(SMBReadTransferRetirementFinish)
    case decodedRead(ticket: SMBTransferTicket, result: SMBTransferFinalResult)
}

private enum SMBReadTransferDriverAction: @unchecked Sendable {
    case decode(SMBReadTransferDecodeWork)
    case retirement(SMBTransferRetirement)
    case complete
    case failed(Error)
}

private enum SMBReadTransferDrainResult: @unchecked Sendable {
    case wait(revision: UInt64)
    case rebase
    case finished(Error?)
}

private enum SMBWriteTransferDrainResult: @unchecked Sendable {
    case wait(revision: UInt64)
    case finished(Error?)
}

/// The session owns transfer protocol state. The caller's task owns this record's driver,
/// callback execution, ordered retirement, draining, and any terminal join.
private final class SMBSessionReadTransfer {
    let handle: SMBReadTransferHandle
    let generation: UInt64
    let treeId: UInt32
    let fileId: [UInt8]
    let startingOffset: UInt64
    let endOffset: UInt64
    let operationDeadline: ContinuousClock.Instant?
    let window: SMBTransferWindow
    var operationDeadlineStopRecorded = false
    var revision: UInt64 = 0
    var creditRevision: UInt64 = 0
    var eventWaiters: [CheckedContinuation<Void, Never>] = []
    var pendingReadDecodes: [SMBTransferTicket: SMBReceivedFrame] = [:]
    var drainTimerIdentity: UUID?
    var drainTimer: Task<Void, Never>?

    init(
        handle: SMBReadTransferHandle,
        generation: UInt64,
        treeId: UInt32,
        fileId: [UInt8],
        startingOffset: UInt64,
        endOffset: UInt64,
        operationDeadline: ContinuousClock.Instant?
    ) {
        self.handle = handle
        self.generation = generation
        self.treeId = treeId
        self.fileId = fileId
        self.startingOffset = startingOffset
        self.endOffset = endOffset
        self.operationDeadline = operationDeadline
        self.window = SMBTransferWindow(
            transferIdentifier: handle.identifier,
            direction: .read,
            startingOffset: startingOffset
        )
    }
}

private enum SMBTestingCountWaitKind: Equatable {
    case pendingResponses
    case cancelledResponseDrainWaiters
    case requestSent
    case requestSentWaiterRegistrations
    case cleanupLedger
    case receivedPacketDispatches
    case senderFrameCount
    case senderLoopExitCount
    case queuedPostAuthRequests
    case queuedControlSends
    case wireDrainTerminalizations
    case requestReclaimWaiters
}

private struct SMBCancelledRequestDrainWaiter {
    let id: UUID
    let continuation: CheckedContinuation<Void, Error>
}

private struct SMBTestingCountWaiter {
    let id: UInt64
    let kind: SMBTestingCountWaitKind
    let target: Int
    let isAtLeast: Bool
    let continuation: CheckedContinuation<Void, Never>
}

/// この actor は mutable wire state (messageId / sessionId / transformNonce / 鍵 / 交渉値) を隔離する。
/// actor reentrancy により `sendSigned` → response 待機の間で別の wire 操作が入り得るため、response は
/// `messageId` ごとの pending continuation へ demux する。これにより同一 `SMBSession` への並行
/// wire 操作でも複数 request を in-flight にでき、応答取り違えは起きない。READ/WRITE の
/// CreditCharge と server grant は `SMB2CreditWindow` で reserve/grant する。
///
/// 高レベル operation 全体はロックしない。複数 request からなる操作を並行実行した場合の意味論は
/// SMB server と呼び出し元の ordering に依存するため、共有 session API を公開する際に別途整理する。
actor SMBSession {
    nonisolated let sessionExecutor: SMBSessionExecutor
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        sessionExecutor.asUnownedSerialExecutor()
    }

    private static let defaultCleanupTimeout: Duration = .seconds(5)
    private static let defaultWireDrainGrace: Duration = .seconds(60)
    private static let postAuthMessageIdPlaceholder = UInt64.max
    private static let maxCleanupAttempts = 64
    private static let maxCancellationTombstones = 64
    private static let initialWireGeneration: UInt64 = 1
    private static let diagnosticSessionIdLock = NSLock()
    nonisolated(unsafe) private static var nextDiagnosticSessionNumber: UInt64 = 1

    private static func makeDiagnosticSessionId() -> String {
        diagnosticSessionIdLock.withLock {
            let number = nextDiagnosticSessionNumber
            nextDiagnosticSessionNumber += 1
            return String(number, radix: 36)
        }
    }

    private static func diagnosticError(_ error: Error) -> String {
        let description = String(describing: error).replacingOccurrences(of: "\n", with: " ")
        return "\(String(reflecting: type(of: error))): \(description)"
    }

    private static func fileIdPrefix(_ fileId: [UInt8]) -> String {
        fileId.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    private let host: String
    private let port: UInt16
    private nonisolated let diagnosticSessionId: String
    private let sessionInstanceIdentity = UUID()
    // The source credential is needed only while SESSION_SETUP is being built. Derived session
    // keys are sufficient afterwards; reconnect obtains a fresh value from its provider.
    private var authenticationCredential: SMBCredential?
    private var credentialWasAnonymous = false
    private let securityPolicy: SMBSecurityPolicy
    private let transport: SMBTransport
    private var messageId: UInt64 = 0
    private var sessionId: UInt64 = 0
    private var signingKey: [UInt8]?
#if canImport(CryptoExtras) && !canImport(CommonCrypto)
    private var signingCMACContext: AESCMAC.Context?
#endif
    private var signingRequired = false
    private var sessionFlags: UInt16 = 0
    private var negotiateRequestSnapshot: SMBNegotiateRequestSnapshot?
    private var negotiateResponseResult: SMBProbeResult?
    private var encryptionKey: [UInt8]?
    private var decryptionKey: [UInt8]?
    private var signingAlgorithm: SMBSessionSigningAlgorithm = .aesCMAC
    private var encryptionAlgorithm: SMBSessionEncryptionAlgorithm = .aes128CCM
    private var transformNonceCounter: UInt64 = 0
    private var maxReadSize: UInt32 = UInt32.max
    private var maxWriteSize: UInt32 = UInt32.max
    private let creditWindow: SMB2CreditWindow
    private var pendingResponses: [UInt64: SMBPendingResponse] = [:]
    private var readTransfers: [UInt64: SMBSessionReadTransfer] = [:]
    private var writeTransfers: [UInt64: SMBSessionWriteTransfer] = [:]
    private var nextTransferIdentifier: UInt64 = 0
    private var activePostAuthRequestRecords: [SMBRequestIdentity: SMBSessionActiveRequestRecord] = [:]
    private var transferRetirementRefundWorklist: [SMBTransferRetirementRefundWork] = []
    private var transferRetirementEffectPumpTask: Task<Void, Never>?
    private var transferRetirementEffectPumpWakeContinuation: CheckedContinuation<Void, Never>?
    private var transferRetirementEffectPumpWakeRevision: UInt64 = 0
    private var transferRetirementEffectPumpCompletedChildren = 0
#if DEBUG
    private var transferRetirementEffectPumpStartCountForTestingStorage = 0
#endif
    private var pendingMessageIdByIdentity: [SMBRequestIdentity: UInt64] = [:]
    private var queuedPostAuthRequests: [SMBQueuedPostAuthRequest] = []
    private var queuedControlSends: [SMBQueuedControlSend] = []
    private var cancelledBeforeEnqueue: Set<SMBRequestIdentity> = []
    private var terminalWireDrainTimerIdentities: Set<UUID> = []
    private var wireDrainTerminalizationCountForTestingStorage = 0
    private var senderLoopTask: Task<Void, Never>?
    private var senderLoopTaskID: UUID?
    private var postAuthActive = false
    private var nextRequestSequence: UInt64 = 0
    private var cleanupLedger: [SMBFileIdLedgerKey: SMBCleanupLedgerEntry] = [:]
    private var treeCleanupLedger: [SMBTreeIdentity: SMBCleanupLedgerEntry] = [:]
    private var treeIdentityByTreeId: [UInt32: SMBTreeIdentity] = [:]
    private var treeLifecycle: [SMBTreeIdentity: (owner: SMBRequestIdentity, state: SMBTreeLifecycleState)] = [:]
    private var nextTreeIncarnationSequence: UInt64 = 0
    private var treeCleanupIntents: [SMBTreeIdentity: SMBTreeCleanupIntent] = [:]
    private var treeCreditPreparations: [SMBRequestIdentity: SMBTreeCreditPreparation] = [:]
    private var softExpiredCleanupOwners: Set<SMBRequestIdentity> = []
    private let operationLeaseHarness = SMBOperationLeaseHarness()
    private var operationBarrierByRequest: [SMBRequestIdentity: SMBOperationBarrierReceipt] = [:]
    private var completedOperationBarriers: [SMBOperationBarrierReceipt] = []
    private var cancelledRequestDrainWaiters: [SMBCancelledRequestDrainWaiter] = []
    private var requestReclaimWaiters: [SMBRequestIdentity: [CheckedContinuation<Void, Never>]] = [:]
    private var testingCountWaiters: [SMBTestingCountWaiter] = []
    private var nextTestingCountWaiterId: UInt64 = 0
    private var requestSentWaiterRegistrationCountForTestingStorage = 0
    private var readerLifecycle = SMBReaderLifecycle.dormant(generation: initialWireGeneration)
    // A reader may become dormant before its Task returns. A later send can start its
    // replacement during that interval, so keep every live Task by handle until it exits.
    private var readerTasks: [UUID: Task<Void, Never>] = [:]
    private var readerHandle: UUID?
    private var readerTaskExitHookForTesting: (@Sendable (UUID) async -> Void)?
    private var sessionDeinitHookForTesting: (@Sendable () -> Void)?
    private var readerTaskJoinSnapshotHookForTesting: (@Sendable (Int) -> Void)?
    private var readerTaskJoinWillAwaitHookForTesting: (@Sendable (UUID) -> Void)?
    private var activePostAuthRequestRecordReapedHookForTesting: (@Sendable (UInt64) -> Void)?
    private var terminalJoinCompletedHookForTesting: (@Sendable () -> Void)?
#if DEBUG
    private var readTransferDrainTimerCancellationHookForTesting: (@Sendable (UUID) async -> Void)?
    private var readTransferDrainTimerWillJoinHookForTesting: (@Sendable (UUID) -> Void)?
#endif
    private var finalCreditGrantAcknowledgedHookForTesting: (@Sendable () -> Void)?
    private var transferRequestOwnershipHookForTesting:
        (@Sendable (SMBTransferRequestOwnershipSnapshot) -> Void)?
    private var responseSliceValidatedHookForTesting: (@Sendable (Int) -> Void)?
    private var cleanupSoftDeadlineAppliedHookForTesting: (@Sendable () -> Void)?
    private var cleanupCreditRefundInterleavingHookForTesting:
        (@Sendable (SMBCleanupCreditRefundInterleavingPoint) async -> Void)?
    private var transferCreditGrantAcceptanceGateForTesting:
        (@Sendable (SMBRequestIdentity, UInt16) -> Task<Void, Never>?)?
    private var cleanupCloseCreditWaitCatchHookForTesting: (@Sendable () -> Void)?
    private var cleanupFileCloseCatchHookForTesting: (@Sendable (SMBRequestIdentity) async -> Void)?
    private var cleanupTimeoutWakeHookForTesting: (@Sendable (SMBRequestIdentity) async -> Void)?
    private var cleanupTimeoutIdentityCheckHookForTesting: (@Sendable (Bool) -> Void)?
    private var writeTransferDrainTimerScheduledHookForTesting: (@Sendable () -> Void)?
    private var treeCleanupIntentPreparedHookForTesting: (@Sendable (SMBTreeIdentity) async -> Void)?
    private var transferCreditSnapshotHookForTesting: (@Sendable (SMBTreeIdentity, UInt32) async -> Void)?
    private var transferCreditRetirementHookForTesting: (@Sendable (SMBRequestIdentity) async -> Void)?
    private var cleanupFullSendBoundaryHookForTesting: (@Sendable (UInt64) async -> Void)?
    private var senderPrecommitAdmissionHookForTesting: (@Sendable (UInt16) async -> Void)?
#if DEBUG
    private var postAuthPacketMutationHookForTesting: (@Sendable (UInt16, [UInt8]) -> [UInt8])?
#endif
    private var creditFailureTask: Task<Void, Never>?
    private var activeSendTasks: [UUID: Task<Void, Never>] = [:]
    private var activeCancelTasks: [UUID: Task<Void, Never>] = [:]
    private var connectAttempted = false
    private var connectInFlight = false
    private var connectCompletionWaiters: [CheckedContinuation<Void, Never>] = []
    private var requestSentCountForTestingStorage = 0
    private var senderWakeCountForTestingStorage = 0
    private var senderLoopStartCountForTestingStorage = 0
    private var senderLoopExitCountForTestingStorage = 0
    private var senderFrameCountForTestingStorage = 0
    private var failNextPostAuthFrameBuildForTestingStorage = false
    private var validateNegotiateSentCountForTestingStorage = 0
    private var validateNegotiateSuccessCountForTestingStorage = 0
    private var requestTimeoutCompletionCountForTestingStorage = 0
    private var receivedPacketDispatchCountForTestingStorage = 0
    private var lastFinalAcceptanceForTestingStorage: ContinuousClock.Instant?
    private var wireFailure: Error?
    private var creditGrantAfterAwaitHookForTesting: (@Sendable () async -> Void)?
    private let cleanupTimeout: Duration
    private let requestTimeout: Duration?
    private let wireDrainGrace: Duration
    private let requestTimeoutSleeper: @Sendable (Duration) async throws -> Void
    private let cleanupTimeoutSleeper: @Sendable (Duration) async throws -> Void
    private let sessionTime: SMBSessionMonotonicTime
    private nonisolated let debugLogger: SMBSessionDebugLogger

    /// - Parameter requestTimeout: Per-request response timeout started only after the
    ///   complete request has been sent. It is independent of transport socket timeouts;
    ///   `nil` preserves the existing unbounded response wait.
    init(
        host: String,
        port: UInt16,
        credential: SMBCredential,
        transport: SMBTransport,
        securityPolicy: SMBSecurityPolicy = SMBSecurityPolicy(),
        signingKey: [UInt8]? = nil,
        signingAlgorithm: SMBSessionSigningAlgorithm = .aesCMAC,
        signingRequired: Bool = false,
        initialCredits: UInt32 = 1,
        cleanupTimeout: Duration = SMBSession.defaultCleanupTimeout,
        requestTimeout: Duration? = nil,
        wireDrainGrace: Duration = SMBSession.defaultWireDrainGrace,
        sessionTime: SMBSessionMonotonicTime = .production(),
        requestTimeoutSleeper: (@Sendable (Duration) async throws -> Void)? = nil,
        cleanupTimeoutSleeper: (@Sendable (Duration) async throws -> Void)? = nil,
        debugLogger: SMBSessionDebugLogger = .environment
    ) {
        // A locked monotonic base-36 ID is short, non-secret, collision-free within a run, and reproducible.
        let diagnosticSessionId = Self.makeDiagnosticSessionId()
        self.sessionExecutor = SMBSessionExecutor(label: "SMBee.session.\(diagnosticSessionId)")
        self.host = host
        self.port = port
        self.diagnosticSessionId = diagnosticSessionId
        self.authenticationCredential = credential
        self.credentialWasAnonymous = credential.isAnonymous
        self.securityPolicy = securityPolicy
        self.transport = transport
        self.signingKey = signingKey
#if canImport(CryptoExtras) && !canImport(CommonCrypto)
        if let signingKey {
            self.signingCMACContext = try? AESCMAC.Context(key: signingKey)
        }
#endif
        self.signingAlgorithm = signingAlgorithm
        self.signingRequired = signingRequired
        self.creditWindow = SMB2CreditWindow(
            initialCredits: initialCredits,
            diagnosticSessionId: diagnosticSessionId
        )
        self.cleanupTimeout = cleanupTimeout
        self.requestTimeout = requestTimeout
        self.wireDrainGrace = wireDrainGrace
        self.sessionTime = sessionTime
        self.requestTimeoutSleeper = requestTimeoutSleeper ?? sessionTime.sleep
        self.cleanupTimeoutSleeper = cleanupTimeoutSleeper ?? sessionTime.sleep
        self.debugLogger = debugLogger
    }

    deinit {
        for task in readerTasks.values { task.cancel() }
        if !readerLifecycle.isTerminal {
            transport.close()
            let creditWindow = creditWindow
            let executor = sessionExecutor
            Task(executorPreference: executor) {
                executor.recordExecutionContextForTesting(.creditFailureTask)
                await creditWindow.failAllWaiters(SMBTransportError.connectionClosed)
            }
        }
        sessionDeinitHookForTesting?()
    }

    func connect() async throws {
        guard !connectAttempted,
              !readerLifecycle.isTerminal,
              case .dormant = readerLifecycle else {
            throw SMBTransportError.connectionClosed
        }
        guard let credential = authenticationCredential else {
            throw SMBCodecError.invalidValue("SMB session authentication credential is unavailable")
        }
        connectAttempted = true
        connectInFlight = true
        defer { finishConnectAttempt() }
        let generation = Self.initialWireGeneration
        do {
            try Task.checkCancellation()
            try await transport.connect(host: host, port: port)
        } catch {
            if isGenerationActive(generation) {
                failWire(error: error)
                closeTransport(cause: "transport_connect_failure", diagnosticError: error)
            } else {
                // A transport may publish its connection after close() returned. Re-close
                // after connect unwinds so that late candidate cannot outlive this session.
                transport.close()
            }
            throw error
        }
        guard isGenerationActive(generation) else {
            // See the publication race above. The second idempotent transport close is
            // intentionally after connect returns, not a new session lifetime.
            transport.close()
            throw SMBTransportError.connectionClosed
        }
        let requestSnapshot = try SMBNegotiateRequestSnapshot(
            clientGuid: UUID().smbWireBytes,
            capabilities: SMBNegotiateConstants.globalCapEncryption,
            securityMode: SMBNegotiateConstants.signingEnabled,
            dialects: SMBNegotiateCodec.authenticatedDialects.filter {
                SMBDialect(wireValue: $0).map { $0 >= securityPolicy.minimumDialect } ?? false
            }
        )
        negotiateRequestSnapshot = requestSnapshot
        let negotiate = try SMBNegotiateCodec.encodeRequest(
            snapshot: requestSnapshot,
            messageId: nextMessageId(),
            salt: Array(repeating: 0, count: 32)
        )
        var preauthMessages: [[UInt8]] = []
        debugDump("NEGOTIATE request", negotiate)
        let negotiateResponse = try await sendPreauthRequest(
            negotiate, responseLabel: "NEGOTIATE response",
            preauthMessages: &preauthMessages, foldResponse: true)
        let result = try SMBNegotiateCodec.decodeResponse(negotiateResponse)
        negotiateResponseResult = result
        signingRequired = result.signingRequired
        maxReadSize = result.maxReadSize
        maxWriteSize = result.maxWriteSize
        guard SMBNegotiateCodec.supportsAuthenticatedConnection(dialect: result.dialect) else {
            throw SMBError.protocolError(SMBNegotiateCodec.authenticatedUnsupportedMessage)
        }
        guard let negotiatedDialect = SMBDialect(wireValue: result.dialect),
              negotiatedDialect >= securityPolicy.minimumDialect else {
            throw SMBError.securityPolicyNotMet(
                "NEGOTIATE selected dialect 0x\(String(result.dialect, radix: 16)) below the required minimum"
            )
        }
        if result.dialect == SMBNegotiateConstants.dialect311 {
            let selection = try SMB311CryptoNegotiation.resolve(result)
            signingAlgorithm = selection.signing
            if let encryption = selection.encryption {
                encryptionAlgorithm = encryption
            }
        }
        await logNegotiatePerf(result)

        let type1Message = try NTLM.makeType1(domain: credential.domain)
        let type1 = SPNEGO.wrapNegTokenInit(type1Message)
        let challengePacket = try SMB2SessionSetup.encodeRequest(
            messageId: nextMessageId(),
            sessionId: 0,
            securityBlob: type1,
            signed: false
        )
        debugLine("SESSION_SETUP#1 request length=\(challengePacket.count)")
        let challengeResponse = try await sendPreauthRequest(
            challengePacket, responseLabel: "SESSION_SETUP#1 response",
            preauthMessages: &preauthMessages, foldResponse: true)
        let challengeHeader = try SMB2Header.decode(challengeResponse)
        if challengeHeader.status != SMB2Status.moreProcessingRequired {
            try SMBErrorMapper.throwIfFailure(status: challengeHeader.status, operation: "SESSION_SETUP#1")
            // Preserve the legacy mapping for unexpected successful SESSION_SETUP#1 replies.
            throw SMBErrorMapper.map(status: challengeHeader.status, operation: "SESSION_SETUP#1")
        }
        sessionId = challengeHeader.sessionId
        let challengeBlob = try SMB2SessionSetup.decodeResponse(challengeResponse)
        let challengeMessage = try SPNEGO.unwrapNTLMToken(challengeBlob)
        let challenge = try NTLM.parseChallenge(challengeMessage)
        let authenticate = try NTLM.makeType3(
            credential: credential,
            challenge: challenge,
            serverName: host,
            negotiateMessage: type1Message,
            challengeMessage: challengeMessage
        )
        let mechListMIC = credential.isAnonymous ? nil : NTLM.makeMechListMIC(exportedSessionKey: authenticate.exportedSessionKey)
        let authBlob = SPNEGO.wrapNegTokenResp(authenticate.message, mechListMIC: mechListMIC)
        let authPacket = try SMB2SessionSetup.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            securityBlob: authBlob,
            signed: false
        )
        debugLine("SESSION_SETUP#2 request length=\(authPacket.count)")
        // foldResponse: false — MS-SMB2 §3.2.5.3.1: the preauth integrity hash covers
        // messages up to the final SESSION_SETUP *request*. Folding the terminal
        // STATUS_SUCCESS response would derive a signing/encryption key that differs from
        // the server's, so every signed/encrypted 3.1.1 op would fail verification.
        let authResponse = try await sendPreauthRequest(
            authPacket, responseLabel: "SESSION_SETUP#2 response",
            preauthMessages: &preauthMessages, foldResponse: false)
        let authHeader = try SMB2Header.decode(authResponse)
        try SMBErrorMapper.throwIfFailure(status: authHeader.status, operation: "SESSION_SETUP")
        sessionId = authHeader.sessionId
        sessionFlags = try SMB2SessionSetup.decodeSessionFlags(authResponse)
        if credential.isAnonymous {
            // ⓥ Anonymous NTLM does not provide session key material, so SMB signing/encryption keys
            // cannot be derived here. If a server requires signing/encryption for guest access, the
            // later signed or encrypted operation is expected to fail until guest E2E coverage defines
            // a server-specific fallback.
            authenticationCredential = nil
            try requireEncryptionKeyIfDemanded(sessionFlags)
            postAuthActive = true
            return
        }
        let isGuestOrNull = (sessionFlags & (SMB2SessionSetup.sessionFlagIsGuest | SMB2SessionSetup.sessionFlagIsNull)) != 0
        if isGuestOrNull {
            try requireEncryptionKeyIfDemanded(sessionFlags)
        }
        if isGuestOrNull,
           result.dialect == SMBNegotiateConstants.dialect300 || result.dialect == SMBNegotiateConstants.dialect302 {
            throw SMBError.protocolError("SMB 3.0.x credentials were mapped to a guest or null session")
        }
        if isGuestOrNull {
            authenticationCredential = nil
            try requireEncryptionKeyIfDemanded(sessionFlags)
            postAuthActive = true
            return
        }
        if result.dialect == SMBNegotiateConstants.dialect311 {
            let preauthHash = SMBCrypto.smb311PreauthIntegrityHash(preauthMessages)
            signingKey = SMBCrypto.smb311SigningKey(sessionKey: authenticate.exportedSessionKey, preauthIntegrityHash: preauthHash)
            // `SMB311CryptoNegotiation.resolve` already rejected ciphers we did not offer and set
            // encryptionAlgorithm, so supportsEncryption means one of the offered ciphers here.
            // MS-SMB2 §3.2.5.3.1 derives AES-256 keys from Session.FullSessionKey; NTLM's exported session
            // key is always 16 bytes, so it is both the SessionKey and the FullSessionKey. The signing key
            // keeps L=128 for every cipher. Unverified against Windows: Linux cifs (generate_key) uses L=256 under
            // an AES-256 cipher. With a cipher every post-auth request is sealed and the final SESSION_SETUP
            // response signature is not verified, so this key never reaches the wire. Confirm against Windows
            // Server 2022+ before adding a path that signs under an AES-256 cipher (issues 117, 120).
            if result.supportsEncryption {
                let keyLength = encryptionAlgorithm.keyLength
                encryptionKey = SMBCrypto.smb311EncryptionKey(
                    sessionKey: authenticate.exportedSessionKey, preauthIntegrityHash: preauthHash, length: keyLength
                )
                decryptionKey = SMBCrypto.smb311DecryptionKey(
                    sessionKey: authenticate.exportedSessionKey, preauthIntegrityHash: preauthHash, length: keyLength
                )
            }
        } else {
            signingKey = SMBCrypto.smb3SigningKey(sessionKey: authenticate.exportedSessionKey)
            // MS-SMB2 §3.2.5.3.1 derives 3.0.x encryption keys only when the server supports encryption
            // (`SMB2_GLOBAL_CAP_ENCRYPTION`). sendSigned encrypts whenever encryptionKey exists, so deriving it
            // for a non-encrypting server sends TRANSFORM frames it rejects (Samba: INVALID_PARAMETER disconnect).
            if result.supportsEncryption {
                encryptionKey = SMBCrypto.smb302EncryptionKey(sessionKey: authenticate.exportedSessionKey)
                decryptionKey = SMBCrypto.smb302DecryptionKey(sessionKey: authenticate.exportedSessionKey)
            }
        }
        try requireEncryptionKeyIfDemanded(sessionFlags)
#if canImport(CryptoExtras) && !canImport(CommonCrypto)
        if let signingKey {
            signingCMACContext = try AESCMAC.Context(key: signingKey)
        }
#endif
        // Swift cannot guarantee zeroization of copied String/Array backing storage. Releasing the
        // session's owning reference here still bounds the plaintext credential lifetime instead of
        // retaining it for every subsequent operation.
        authenticationCredential = nil
        postAuthActive = true
    }

    func retainsAuthenticationCredentialForTesting() -> Bool {
        authenticationCredential != nil
    }

    /// nil until SESSION_SETUP has completed, and again once the transport has closed.
    func negotiatedSecurity() -> SMBNegotiatedSecurity? {
        guard postAuthActive,
              !readerLifecycle.isTerminal,
              let result = negotiateResponseResult,
              let dialect = SMBDialect(wireValue: result.dialect) else {
            return nil
        }
        return SMBNegotiatedSecurity(
            dialect: dialect,
            signing: signingKey == nil ? nil : signingAlgorithm,
            encryption: encryptionKey == nil ? nil : encryptionAlgorithm,
            isGuest: (sessionFlags & SMB2SessionSetup.sessionFlagIsGuest) != 0,
            isNull: (sessionFlags & SMB2SessionSetup.sessionFlagIsNull) != 0,
            isAnonymous: credentialWasAnonymous
        )
    }

    func sessionFlagsForTesting() -> UInt16 {
        sessionFlags
    }

    func hasSigningKeyForTesting() -> Bool {
        signingKey != nil
    }

    /// `encryptionKeyLength` is nil unless both the encryption and decryption keys exist and have the same size.
    func negotiatedCryptoForTesting() -> (
        signing: SMBSessionSigningAlgorithm,
        encryption: SMBSessionEncryptionAlgorithm,
        encryptionKeyLength: Int?
    ) {
        let keyLength = encryptionKey?.count == decryptionKey?.count ? encryptionKey?.count : nil
        return (signingAlgorithm, encryptionAlgorithm, keyLength)
    }

    func validateNegotiateCountsForTesting() -> (sent: Int, succeeded: Int) {
        (validateNegotiateSentCountForTestingStorage, validateNegotiateSuccessCountForTestingStorage)
    }

    func isTransportClosedForTesting() -> Bool {
        readerLifecycle.isTerminal
    }

    func installValidateNegotiateStateForTesting(
        snapshot: SMBNegotiateRequestSnapshot,
        serverResult: SMBProbeResult,
        sessionId: UInt64,
        sessionFlags: UInt16 = 0,
        encryptionKey: [UInt8]? = nil,
        decryptionKey: [UInt8]? = nil
    ) {
        negotiateRequestSnapshot = snapshot
        negotiateResponseResult = serverResult
        self.sessionId = sessionId
        self.sessionFlags = sessionFlags
        self.encryptionKey = encryptionKey
        self.decryptionKey = decryptionKey
    }

    func installEncryptionStateForTesting(
        encryptionKey: [UInt8],
        decryptionKey: [UInt8],
        sessionId: UInt64? = nil,
        algorithm: SMBSessionEncryptionAlgorithm = .aes128CCM
    ) {
        self.encryptionKey = encryptionKey
        self.decryptionKey = decryptionKey
        if let sessionId {
            self.sessionId = sessionId
        }
        encryptionAlgorithm = algorithm
    }

    private func logNegotiatePerf(_ result: SMBProbeResult) async {
        guard SMBPerfLog.isEnabled else { return }
        let cipherLabel: String
        if let cipher = result.cipher, let algorithm = SMBSessionEncryptionAlgorithm(wireValue: cipher) {
            cipherLabel = algorithm.logLabel
        } else {
            switch result.cipher {
            case nil where result.dialect == SMBNegotiateConstants.dialect311: cipherLabel = "none(no-encryption-context)"
            case nil: cipherLabel = "none(pre-3.1.1-default:ccm)"
            case SMBNegotiateConstants.noCommonCipher?: cipherLabel = "none(no-common-cipher)"
            case let other?: cipherLabel = "0x\(String(other, radix: 16))"
            }
        }
        let signingLabel = signingAlgorithm == .aesGMAC ? "gmac" : "cmac"
        let credits = await creditWindow.balance
        SMBPerfLog.line(
            "negotiate dialect=0x\(String(result.dialect, radix: 16)) cipher=\(cipherLabel) signing=\(signingLabel) maxRead=\(result.maxReadSize) maxWrite=\(result.maxWriteSize) credits=\(credits)"
        )
    }

    func treeConnect(share: String) async throws -> UInt32 {
        let packet = try SMB2TreeConnect.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            path: "\\\\\(host)\\\(share)"
        )
        debugDump("TREE_CONNECT request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "TREE_CONNECT response")
        let result = try SMB2TreeConnect.decodeResponse(response)
        try await validateNegotiateAfterTreeConnect(treeId: result.treeId, shareEncryptionRequired: result.encryptionRequired)
        if result.encryptionRequired, encryptionKey == nil {
            throw SMBError.protocolError("TREE_CONNECT requires encryption but no SMB encryption key was negotiated")
        }
        _ = registerTreeIdentity(treeId: result.treeId)
        return result.treeId
    }

    private func validateNegotiateAfterTreeConnect(treeId: UInt32, shareEncryptionRequired: Bool) async throws {
        // SMBee policy exception: anonymous credentials skip this check and receive no downgrade detection.
        guard let negotiated = negotiateResponseResult,
              negotiated.dialect == SMBNegotiateConstants.dialect300 || negotiated.dialect == SMBNegotiateConstants.dialect302,
              !credentialWasAnonymous
        else {
            return
        }
        do {
            guard let requestSnapshot = negotiateRequestSnapshot else {
                throw SMBCodecError.invalidValue("missing NEGOTIATE request snapshot")
            }
            guard signingKey != nil else {
                throw SMBCodecError.invalidValue("VALIDATE_NEGOTIATE_INFO requires a signing key")
            }
            let request = try SMB2ValidateNegotiateInfo.encodeRequest(
                messageId: nextMessageId(),
                sessionId: sessionId,
                treeId: treeId,
                snapshot: requestSnapshot
            )
            debugDump("FSCTL_VALIDATE_NEGOTIATE_INFO request", request)
            let encrypt = securityPolicy.requireEncryption || shareEncryptionRequired ||
                (sessionFlags & SMB2SessionSetup.sessionFlagEncryptData) != 0
            let frame = try await validateNegotiateWireTransaction(packet: request, encrypt: encrypt)
            let response = try SMB2ValidateNegotiateInfo.decodeResponse(frame.bytes)
            guard response.capabilities == negotiated.capabilities,
                  response.serverGuid == negotiated.serverGuid,
                  response.securityMode == negotiated.rawSecurityMode,
                  response.dialect == negotiated.dialect
            else {
                throw SMBCodecError.invalidValue("VALIDATE_NEGOTIATE_INFO response does not match NEGOTIATE")
            }
            validateNegotiateSuccessCountForTestingStorage += 1
        } catch {
            // Fail closed because a 3.0.x tree is not usable until the negotiated parameters are authenticated.
            closeTransport(cause: "validate_negotiate_failure", diagnosticError: error)
            throw error
        }
    }

    func create(treeId: UInt32, path: String, directory: Bool) async throws -> [UInt8] {
        try await create(treeId: treeId, request: .read(path: path, directory: directory))
    }

    func create(treeId: UInt32, request: SMB2CreateRequest) async throws -> [UInt8] {
        let packet = try SMB2Create.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            request: request
        )
        debugDump("CREATE request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "CREATE response")
        let fileId = try SMB2Create.decodeFileId(response)
        debugLine("CREATE response FileId: \(SMBDebug.hex(fileId))")
        return fileId
    }

    /// stat / metadata 取得用に handle を開く。まず file を想定して
    /// `directory: false` で CREATE し、対象が directory で
    /// `STATUS_FILE_IS_A_DIRECTORY` を返したら `directory: true` で 1 回だけ
    /// retry する (`deleteNonRecursive` の自動判定と同型)。これにより file /
    /// directory どちらの path でも stat が通る (実 Samba / macOS SMB server は
    /// directory を directory:false の CREATE で拒否する)。常に directory:true で
    /// 開かないのは、そうすると file の open が壊れるサーバがあり得るため。
    func createForMetadata(treeId: UInt32, path: String) async throws -> [UInt8] {
        do {
            return try await create(treeId: treeId, request: .readMetadata(path: path, directory: false))
        } catch SMBError.fileIsADirectory {
            return try await create(treeId: treeId, request: .readMetadata(path: path, directory: true))
        }
    }

    func deleteNonRecursive(treeId: UInt32, path: String, directory: Bool) async throws {
        do {
            let fileId = try await create(treeId: treeId, request: .delete(path: path, directory: directory))
            try await closeCreatedHandle(treeId: treeId, fileId: fileId)
        } catch SMBError.fileIsADirectory where !directory {
            let fileId = try await create(treeId: treeId, request: .delete(path: path, directory: true))
            try await closeCreatedHandle(treeId: treeId, fileId: fileId)
        }
    }

    /// - Note: `searchPattern` は MS-SMB2 の正式な機能だが、**SMBee 内部に利用者はいない**
    ///   (既定の `"*"` のみ)。canonical name 解決 (`directoryEntry(matching:)`) は当初
    ///   leaf を pattern に渡していたが、macOS 共有が要求表記をそのまま返して canonical を
    ///   隠すため、全列挙 + client 側照合へ切り替えた (obaket issue 505、2026-08-19 実測)。
    ///   server の pattern マッチ意味論に依存する新しい呼び出しを足す前に、その実測を思い出すこと。
    func queryDirectory(
        treeId: UInt32,
        fileId: [UInt8],
        searchPattern: String = "*",
        onEntry: @escaping @Sendable (SMBDirectoryEntry) async throws -> Void
    ) async throws {
        var restartScan = true
        var pageFingerprints = Set<[UInt8]>()
        while true {
            let entries = try await queryDirectoryPage(
                treeId: treeId,
                fileId: fileId,
                restartScan: restartScan,
                searchPattern: searchPattern
            )
            restartScan = false
            guard let entries else { return }
            guard !entries.isEmpty else { return }
            guard pageFingerprints.insert(SMBDirectoryPageFingerprint.make(entries)).inserted else {
                throw SMBCodecError.invalidValue("QUERY_DIRECTORY response made no progress")
            }
            for entry in entries {
                try Task.checkCancellation()
                try await invokeAsyncUserCallback(label: "directory.onEntry") {
                    try await onEntry(entry)
                }
            }
        }
    }

    private func queryDirectoryPage(
        treeId: UInt32,
        fileId: [UInt8],
        restartScan: Bool,
        searchPattern: String = "*"
    ) async throws -> [SMBDirectoryEntry]? {
        try Task.checkCancellation()
        // Cap the output buffer by the granted credit window: requesting 256KiB with only
        // 1 granted credit would either be rejected by the server (CreditCharge too low)
        // or deadlock waiting for grants that never come. A smaller buffer just pages more.
        let outputBufferLength = await creditCappedLength(SMB2QueryDirectory.outputBufferSize)
        let packet = try SMB2QueryDirectory.encodeRequest(
            messageId: nextMessageId(charge: SMB2Credit.charge(forPayloadLength: UInt64(outputBufferLength))),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            restartScan: restartScan,
            outputBufferLength: outputBufferLength,
            searchPattern: searchPattern
        )
        debugDump("QUERY_DIRECTORY request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "QUERY_DIRECTORY response")
        let header = try SMB2Header.decode(response)
        if header.status == SMB2Status.noMoreFiles || header.status == SMB2Status.noSuchFile {
            // noSuchFile は search pattern が 1 件もマッチしなかったときの標準応答
            // (Windows / Samba)。列挙としては「空」であってエラーではない。
            //
            // ⚠️ 本関数は pattern 指定の有無に関わらず全 QUERY_DIRECTORY 経路が共有する。
            // つまり既定の "*" を使う `list(path:)` / `withDirectoryStream` にも効き、
            // 空 directory に noSuchFile を返す server 実装では throw でなく空配列になる
            // (テスト: testListReturnsEmptyWhenServerReportsNoSuchFile)。
            return nil
        }
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "QUERY_DIRECTORY")
        try Task.checkCancellation()
        return try SMB2QueryDirectory.decodeResponse(response)
    }

    func changeNotify(
        treeId: UInt32,
        fileId: [UInt8],
        filter: SMBChangeNotifyFilter,
        watchTree: Bool,
        shouldContinue: @escaping @Sendable () async -> Bool = { true },
        onChange: @escaping @Sendable (SMBChangeNotifyEvent) async throws -> Void
    ) async throws {
        while true {
            guard await shouldContinue() else { return }
            try Task.checkCancellation()
            let event = try await changeNotifyOnce(treeId: treeId, fileId: fileId, filter: filter, watchTree: watchTree)
            try Task.checkCancellation()
            try await invokeAsyncUserCallback(label: "changeNotify.onChange") {
                try await onChange(event)
            }
        }
    }

    private func changeNotifyOnce(
        treeId: UInt32,
        fileId: [UInt8],
        filter: SMBChangeNotifyFilter,
        watchTree: Bool
    ) async throws -> SMBChangeNotifyEvent {
        let packet = try SMB2ChangeNotify.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            completionFilter: filter,
            watchTree: watchTree
        )
        debugDump("CHANGE_NOTIFY request", packet)
        let response = try await signedLongPollWireTransaction(packet: packet, responseLabel: "CHANGE_NOTIFY response")
        let header = try SMB2Header.decode(response)
        if header.status == SMB2Status.notifyEnumDir {
            return .overflow
        }
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "CHANGE_NOTIFY")
        return .changes(try SMB2ChangeNotify.decodeResponse(response))
    }

    func queryInfo(treeId: UInt32, fileId: [UInt8]) async throws -> SMBFileStat {
        let packet = try SMB2QueryInfo.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId
        )
        debugDump("QUERY_INFO request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "QUERY_INFO response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "QUERY_INFO")
        var stat = try SMB2QueryInfo.decodeNetworkOpenInformation(response)
        guard stat.isReparsePoint else { return stat }
        let tagInfo = try await queryAttributeTagInfo(treeId: treeId, fileId: fileId)
        stat.reparseTag = tagInfo.reparseTag
        return stat
    }

    private func queryAttributeTagInfo(treeId: UInt32, fileId: [UInt8]) async throws -> (attributes: UInt32, reparseTag: UInt32) {
        let packet = try SMB2QueryInfo.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            fileInfoClass: SMB2QueryInfo.fileAttributeTagInformation,
            outputBufferLength: 8
        )
        debugDump("QUERY_INFO attribute tag request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "QUERY_INFO attribute tag response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "QUERY_INFO")
        return try SMB2QueryInfo.decodeAttributeTagInformation(response)
    }

    func querySecurityInfo(treeId: UInt32, fileId: [UInt8]) async throws -> SMBSecurityInfo {
        let packet = try SMB2QueryInfo.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            infoType: SMB2QueryInfo.infoTypeSecurity,
            fileInfoClass: 0,
            outputBufferLength: 65_536,
            additionalInformation: SMB2QueryInfo.securityOwner | SMB2QueryInfo.securityGroup | SMB2QueryInfo.securityDACL
        )
        debugDump("QUERY_INFO security request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "QUERY_INFO security response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "QUERY_INFO")
        return try SMB2QueryInfo.decodeSecurityInfo(response)
    }

    func volumeInfo(treeId: UInt32, fileId: [UInt8]) async throws -> SMBVolumeInfo {
        let fullSize = try await queryFilesystemFullSizeInfo(treeId: treeId, fileId: fileId)
        let attributes = try await queryFilesystemAttributeInfo(treeId: treeId, fileId: fileId)
        let volume = try await queryFilesystemVolumeInfo(treeId: treeId, fileId: fileId)
        return SMBVolumeInfo(
            totalBytes: fullSize.totalBytes,
            availableBytes: fullSize.availableBytes,
            filesystemName: attributes.filesystemName,
            volumeLabel: volume.volumeLabel,
            maxComponentLength: attributes.maxComponentLength,
            filesystemAttributes: attributes.filesystemAttributes,
            volumeSerialNumber: volume.volumeSerialNumber
        )
    }

    private func queryFilesystemFullSizeInfo(treeId: UInt32, fileId: [UInt8]) async throws -> (totalBytes: UInt64, availableBytes: UInt64) {
        let response = try await queryFilesystemInfo(treeId: treeId, fileId: fileId, fileInfoClass: SMB2QueryInfo.fileFsFullSizeInformation)
        return try SMB2QueryInfo.decodeFullSizeInformation(response)
    }

    private func queryFilesystemAttributeInfo(treeId: UInt32, fileId: [UInt8]) async throws -> (filesystemName: String, maxComponentLength: UInt32, filesystemAttributes: UInt32) {
        let response = try await queryFilesystemInfo(treeId: treeId, fileId: fileId, fileInfoClass: SMB2QueryInfo.fileFsAttributeInformation)
        return try SMB2QueryInfo.decodeAttributeInformation(response)
    }

    private func queryFilesystemVolumeInfo(treeId: UInt32, fileId: [UInt8]) async throws -> (volumeLabel: String, volumeSerialNumber: UInt32) {
        let response = try await queryFilesystemInfo(treeId: treeId, fileId: fileId, fileInfoClass: SMB2QueryInfo.fileFsVolumeInformation)
        return try SMB2QueryInfo.decodeVolumeInformation(response)
    }

    private func queryFilesystemInfo(treeId: UInt32, fileId: [UInt8], fileInfoClass: UInt8) async throws -> [UInt8] {
        let packet = try SMB2QueryInfo.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            infoType: SMB2QueryInfo.infoTypeFilesystem,
            fileInfoClass: fileInfoClass
        )
        debugDump("QUERY_INFO request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "QUERY_INFO response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "QUERY_INFO")
        return response
    }

    func readChunk(treeId: UInt32, fileId: [UInt8], offset: UInt64, length: UInt64) async throws -> [UInt8] {
        (try await readChunkReportingRequestedLength(
            treeId: treeId,
            fileId: fileId,
            offset: offset,
            length: length,
            requestTimeoutPolicy: .eligible
        )).data
    }

    // Prefix short-success detection uses the length encoded by this READ. Credits are
    // reserved before assigning that length, so concurrent requests cannot stale its charge.
    func readChunkReportingRequestedLength(
        treeId: UInt32,
        fileId: [UInt8],
        offset: UInt64,
        length: UInt64
    ) async throws -> (data: [UInt8], requestedLength: UInt32) {
        try await readChunkReportingRequestedLength(
            treeId: treeId,
            fileId: fileId,
            offset: offset,
            length: length,
            requestTimeoutPolicy: .eligible
        )
    }

    private func readChunkReportingRequestedLength(
        treeId: UInt32,
        fileId: [UInt8],
        offset: UInt64,
        length: UInt64,
        requestTimeoutPolicy: SMBRequestTimeoutPolicy
    ) async throws -> (data: [UInt8], requestedLength: UInt32) {
        guard length > 0 else { return ([], 0) }
        try Task.checkCancellation()
        guard let generation = readerLifecycle.activeGeneration else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        try validateFileIdAdmission(command: SMB2Commands.read, treeId: treeId, fileId: fileId, cleanupFileId: nil)
        guard let requestIdentity = makeRequestIdentity(generation: generation) else {
            throw SMBCodecError.invalidValue("SMB request sequence exhausted")
        }
        let treeIdentity = treeIdentityByTreeId[treeId] ?? ensureTreeIdentity(treeId: treeId)
        let maximumLength = UInt32(min(UInt64(negotiatedReadChunkSize()), length))
        let reservation = try await reserveVariableCredit(
            maximumPayloadLength: maximumLength,
            command: SMB2Commands.read,
            generation: generation,
            treeIdentity: treeIdentity,
            requestIdentity: requestIdentity
        )
        let requestLength = UInt32(min(UInt64(maximumLength), reservation.payloadLimit))
        do {
            let packet = try SMB2Read.encodeRequest(
                messageId: nextMessageId(charge: reservation.charge),
                sessionId: sessionId,
                treeId: treeId,
                fileId: fileId,
                offset: offset,
                length: requestLength
            )
            debugDump("READ request", packet)
            let perfCreditsBefore = SMBPerfLog.isEnabled ? await creditWindow.balance : 0
            let perfStart = ContinuousClock.now
            let response = try await signedWireTransaction(
                packet: packet,
                responseLabel: "READ response",
                requestTimeoutPolicy: requestTimeoutPolicy,
                creditReservation: reservation,
                requestIdentity: requestIdentity
            )
            let header = try SMB2Header.decode(response)
            if header.status == SMB2Status.endOfFile {
                return ([], requestLength)
            }
            try SMBErrorMapper.throwIfFailure(status: header.status, operation: "READ")
            let data = try SMB2Read.decodeResponse(response)
            SMBPerfLog.line(
                "read req=\(requestLength) got=\(data.count) " +
                    "wire=\(SMBPerfLog.milliseconds(ContinuousClock.now - perfStart))ms credits=\(perfCreditsBefore)"
            )
            guard data.count <= Int(requestLength) else {
                throw SMBCodecError.invalidValue("SMB read returned more data than requested")
            }
            try Task.checkCancellation()
            return (data, requestLength)
        } catch {
            await refundUnclaimedCredit(reservation)
            throw error
        }
    }

    private func readNamedPipeChunk(
        treeId: UInt32,
        fileId: [UInt8],
        length: UInt64
    ) async throws -> [UInt8] {
        try await readChunkReportingRequestedLength(
            treeId: treeId,
            fileId: fileId,
            offset: 0,
            length: length,
            requestTimeoutPolicy: .excluded(.namedPipeReadOrTransceive)
        ).data
    }

    func write(
        treeId: UInt32,
        fileId: [UInt8],
        data: [UInt8],
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        let progress = SMBTransferProgressEmitter(totalBytes: UInt64(data.count), onProgress: onProgress)
        let acknowledgementProgress: SMBWriteTransferProgressDelivery?
        if onProgress == nil {
            acknowledgementProgress = nil
        } else {
            acknowledgementProgress = .transferEmitter(progress)
        }
        try await smbWriteTransfer(
            session: self,
            treeId: treeId,
            fileId: fileId,
            offset: 0,
            source: SMBWriteTransferSourceBox(
                usesCreditAwareHint: false,
                isUserSupplier: false,
                initialData: data,
                nextChunk: { _ in [] }
            ),
            onAcknowledged: acknowledgementProgress
        )
        await progress.finish()
    }

    func write(
        treeId: UInt32,
        fileId: [UInt8],
        offset startOffset: UInt64,
        nextChunk: @escaping @Sendable (Int) throws -> [UInt8]
    ) async throws {
        let source = SMBWriteTransferSourceBox(
            nextChunk: { maximumLength in try nextChunk(maximumLength) }
        )
        try await smbWriteTransfer(
            session: self,
            treeId: treeId,
            fileId: fileId,
            offset: startOffset,
            source: source
        )
    }

    fileprivate func write(
        treeId: UInt32,
        fileId: [UInt8],
        offset startOffset: UInt64,
        nextChunk: @escaping @Sendable (Int) async throws -> [UInt8],
        progressDelivery: SMBWriteTransferProgressDelivery? = nil
    ) async throws {
        try await smbWriteTransfer(
            session: self,
            treeId: treeId,
            fileId: fileId,
            offset: startOffset,
            source: SMBWriteTransferSourceBox(nextChunk: { maximumLength in try await nextChunk(maximumLength) }),
            onSupplied: progressDelivery
        )
    }

    func copyFile(treeId: UInt32, fromPath: String, toPath: String, overwrite: Bool) async throws {
        let sourceFileId = try await create(treeId: treeId, request: .read(path: fromPath, directory: false))
        do {
            let stat = try await queryInfo(treeId: treeId, fileId: sourceFileId)
            let destinationFileId = try await create(treeId: treeId, request: .upload(path: toPath, overwrite: overwrite))
            do {
                if stat.size > 0 {
                    do {
                        try await copyFileServerSide(treeId: treeId, sourceFileId: sourceFileId, destinationFileId: destinationFileId, size: stat.size)
                    } catch is SMBServerSideCopyFallback {
                        try await copyFileClientSide(treeId: treeId, sourceFileId: sourceFileId, destinationFileId: destinationFileId, size: stat.size)
                    }
                }
                try await flush(treeId: treeId, fileId: destinationFileId)
                await bestEffortClose(treeId: treeId, fileId: destinationFileId)
                await bestEffortClose(treeId: treeId, fileId: sourceFileId)
            } catch {
                await bestEffortClose(treeId: treeId, fileId: destinationFileId)
                throw error
            }
        } catch {
            await bestEffortClose(treeId: treeId, fileId: sourceFileId)
            throw error
        }
    }

    private func copyFileClientSide(treeId: UInt32, sourceFileId: [UInt8], destinationFileId: [UInt8], size: UInt64) async throws {
        var offset: UInt64 = 0
        var remaining = size
        while remaining > 0 {
            try Task.checkCancellation()
            let chunk = try await readChunk(treeId: treeId, fileId: sourceFileId, offset: offset, length: remaining)
            if chunk.isEmpty { break }
            let advanced = try SMBChunkedTransfer.advancedReadPosition(
                cursor: offset,
                remaining: remaining,
                receivedCount: chunk.count
            )
            try await writeChunk(treeId: treeId, fileId: destinationFileId, offset: offset, data: chunk)
            offset = advanced.cursor
            remaining = advanced.remaining
        }
        guard remaining == 0 else {
            throw SMBCodecError.invalidValue("short SMB copy: \(remaining) bytes remaining")
        }
    }

    private func copyFileServerSide(treeId: UInt32, sourceFileId: [UInt8], destinationFileId: [UInt8], size: UInt64) async throws {
        let resumeKey = try await requestResumeKey(treeId: treeId, sourceFileId: sourceFileId)
        var limits = SMB2CopyChunkLimits()
        var offset: UInt64 = 0
        while offset < size {
            try Task.checkCancellation()
            let chunks = try makeCopyChunks(offset: offset, remaining: size - offset, limits: limits)
            do {
                let written = try await writeCopyChunks(treeId: treeId, destinationFileId: destinationFileId, resumeKey: resumeKey, chunks: chunks)
                guard written > 0 else {
                    throw SMBCodecError.invalidValue("SMB copychunk made no progress")
                }
                let next = offset.addingReportingOverflow(written)
                guard !next.overflow else {
                    throw SMBCodecError.invalidValue("SMB copychunk offset overflow")
                }
                offset = next.partialValue
            } catch let limitError as SMBCopyChunkLimitError {
                limits = limitError.limits
            }
        }

        let destinationStat = try await queryInfo(treeId: treeId, fileId: destinationFileId)
        guard destinationStat.size == size else {
            throw SMBCodecError.invalidValue("server-side SMB copy size mismatch: expected \(size), got \(destinationStat.size)")
        }
    }

    private func requestResumeKey(treeId: UInt32, sourceFileId: [UInt8]) async throws -> [UInt8] {
        let response = try await ioctl(
            treeId: treeId,
            fileId: sourceFileId,
            ctlCode: SMB2Ioctl.fsctlSrvRequestResumeKey,
            input: [],
            maxOutputResponse: SMB2CopyChunk.resumeKeyResponseMaxSize,
            allowedStatuses: SMBServerSideCopyFallback.allowedStatuses
        )
        guard response.status == SMB2Status.success else { throw SMBServerSideCopyFallback() }
        return try SMB2CopyChunk.decodeResumeKeyResponse(response.output)
    }

    private func writeCopyChunks(
        treeId: UInt32,
        destinationFileId: [UInt8],
        resumeKey: [UInt8],
        chunks: [SMB2CopyChunkRange]
    ) async throws -> UInt64 {
        let input = try SMB2CopyChunk.encodeCopyChunkRequest(resumeKey: resumeKey, chunks: chunks)
        // Destination upload handles request FILE_WRITE_DATA without FILE_READ_DATA, so use COPYCHUNK_WRITE.
        let response = try await ioctl(
            treeId: treeId,
            fileId: destinationFileId,
            ctlCode: SMB2Ioctl.fsctlSrvCopychunkWrite,
            input: input,
            maxOutputResponse: 12,
            allowedStatuses: SMBServerSideCopyFallback.allowedStatuses.union([SMB2Status.invalidParameter])
        )
        if response.status == SMB2Status.invalidParameter {
            throw SMBCopyChunkLimitError(limits: try SMB2CopyChunkLimits.decode(response.output))
        }
        guard response.status == SMB2Status.success else { throw SMBServerSideCopyFallback() }
        return UInt64(try SMB2CopyChunk.decodeCopyChunkResponse(response.output).totalBytesWritten)
    }

    private func ioctl(
        treeId: UInt32,
        fileId: [UInt8],
        ctlCode: UInt32,
        input: [UInt8],
        maxOutputResponse: UInt32,
        allowedStatuses: Set<UInt32>
    ) async throws -> SMB2IoctlResponse {
        let packet = try SMB2Ioctl.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            ctlCode: ctlCode,
            input: input,
            maxOutputResponse: maxOutputResponse
        )
        debugDump("IOCTL request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "IOCTL response")
        return try SMB2Ioctl.decodeResponseWithStatus(response, allowedStatuses: allowedStatuses.union([SMB2Status.success]))
    }

    func setSparse(treeId: UInt32, fileId: [UInt8], sparse: Bool) async throws {
        _ = try await ioctl(
            treeId: treeId,
            fileId: fileId,
            ctlCode: SMB2Ioctl.fsctlSetSparse,
            input: SMB2SparseFile.encodeSetSparseInput(sparse),
            maxOutputResponse: 0,
            allowedStatuses: []
        )
    }

    func setZeroData(treeId: UInt32, fileId: [UInt8], offset: UInt64, length: UInt64) async throws {
        _ = try await ioctl(
            treeId: treeId,
            fileId: fileId,
            ctlCode: SMB2Ioctl.fsctlSetZeroData,
            input: try SMB2SparseFile.encodeSetZeroDataInput(offset: offset, length: length),
            maxOutputResponse: 0,
            allowedStatuses: []
        )
    }

    func queryAllocatedRanges(
        treeId: UInt32,
        fileId: [UInt8],
        offset: UInt64,
        length: UInt64
    ) async throws -> [SMBAllocatedRange] {
        // STATUS_BUFFER_OVERFLOW: the range list is larger than our buffer; the returned
        // prefix is still valid. A sparse file with many fragments could hit this, but the
        // 64 KiB buffer holds 4096 ranges, which is plenty for typical files.
        let response = try await ioctl(
            treeId: treeId,
            fileId: fileId,
            ctlCode: SMB2Ioctl.fsctlQueryAllocatedRanges,
            input: SMB2SparseFile.encodeQueryAllocatedRangesInput(offset: offset, length: length),
            maxOutputResponse: 64 * 1024,
            allowedStatuses: [SMB2Status.bufferOverflow]
        )
        return try SMB2SparseFile.decodeAllocatedRanges(response.output)
    }

    private func makeCopyChunks(offset: UInt64, remaining: UInt64, limits: SMB2CopyChunkLimits) throws -> [SMB2CopyChunkRange] {
        let maxChunks = max(1, limits.maxChunks)
        let maxChunkSize = max(1, limits.maxChunkSize)
        let maxTotalSize = max(1, limits.maxTotalSize)
        var chunks: [SMB2CopyChunkRange] = []
        var chunkOffset = offset
        var requestRemaining = min(remaining, UInt64(maxTotalSize))
        while requestRemaining > 0 && chunks.count < Int(maxChunks) {
            let length64 = min(requestRemaining, UInt64(maxChunkSize), UInt64(UInt32.max))
            guard length64 > 0 else { break }
            let length = UInt32(length64)
            chunks.append(SMB2CopyChunkRange(sourceOffset: chunkOffset, targetOffset: chunkOffset, length: length))
            chunkOffset += UInt64(length)
            requestRemaining -= UInt64(length)
        }
        guard !chunks.isEmpty else {
            throw SMBCodecError.invalidValue("SMB copychunk limits produced no chunks")
        }
        return chunks
    }

    func copyDirectory(
        treeId: UInt32,
        fromPath: String,
        toPath: String,
        overwrite: Bool,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        dryRun: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        depth: Int = 0,
        relativePath: String = "",
        failures: SMBRecursiveFailureCollector? = nil
    ) async throws {
        let collector = failures ?? SMBRecursiveFailureCollector()
        try Task.checkCancellation()
        try SMBPath.validateRecursionDepth(depth)
        try SMBPath.validateDirectoryCopyTarget(fromPath: fromPath, toPath: toPath)
        let sourceFileId = try await create(treeId: treeId, path: fromPath, directory: true)
        do {
            if dryRun {
                await invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .mkdir, path: toPath))
            } else {
                let destinationFileId = try await create(treeId: treeId, request: .makeDirectory(path: toPath))
                try await closeCreatedHandle(treeId: treeId, fileId: destinationFileId)
                await invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .mkdir, path: toPath))
            }
        } catch SMBError.nameCollision where overwrite {
            // Existing destination directories are reused only when overwrite is explicit.
        } catch SMBError.nameCollision where skipExisting {
            await invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .skip, path: toPath))
            await bestEffortClose(treeId: treeId, fileId: sourceFileId)
            if failures == nil {
                try collector.throwIfNeeded()
            }
            return
        } catch {
            await bestEffortClose(treeId: treeId, fileId: sourceFileId)
            throw error
        }

        do {
            try await queryDirectory(treeId: treeId, fileId: sourceFileId) { entry in
                try Task.checkCancellation()
                try SMBPath.validateDirectoryEntryName(entry.name)
                let sourceChild = self.joinSMBPath(fromPath, entry.name)
                let destinationChild = self.joinSMBPath(toPath, entry.name)
                let relativeChild = self.joinSMBPath(relativePath, entry.name)
                if recursiveEntryIsExcluded(name: entry.name, relativePath: relativeChild, exclude: exclude) {
                    return
                }
                if entry.isReparsePoint {
                    await self.invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .skip, path: destinationChild))
                    return
                }
                if entry.isDirectory {
                    do {
                        try await self.copyDirectory(
                            treeId: treeId,
                            fromPath: sourceChild,
                            toPath: destinationChild,
                            overwrite: overwrite,
                            continueOnError: continueOnError,
                            skipExisting: skipExisting,
                            dryRun: dryRun,
                            include: include,
                            exclude: exclude,
                            perFileTimeout: perFileTimeout,
                            onAction: onAction,
                            depth: depth + 1,
                            relativePath: relativeChild,
                            failures: collector
                        )
                    } catch {
                        guard continueOnError else { throw error }
                        collector.record(path: sourceChild, error: error)
                    }
                } else {
                    guard recursiveEntryIsIncluded(name: entry.name, relativePath: relativeChild, include: include) else {
                        return
                    }
                    do {
                        if dryRun {
                            await self.invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .copy, path: destinationChild))
                        } else {
                            try await SMBOperationDeadline.run(timeout: perFileTimeout) {
                                try await self.copyFile(treeId: treeId, fromPath: sourceChild, toPath: destinationChild, overwrite: overwrite)
                            }
                            await self.invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .copy, path: destinationChild))
                        }
                    } catch SMBError.nameCollision where skipExisting {
                        await self.invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .skip, path: destinationChild))
                    } catch {
                        guard continueOnError else { throw error }
                        collector.record(path: sourceChild, error: error)
                    }
                }
            }
            await bestEffortClose(treeId: treeId, fileId: sourceFileId)
        } catch {
            await bestEffortClose(treeId: treeId, fileId: sourceFileId)
            throw error
        }
        if failures == nil {
            try collector.throwIfNeeded()
        }
    }

    private func writeChunk(
        treeId: UInt32,
        fileId: [UInt8],
        offset: UInt64,
        data: [UInt8],
        onProgress: (@Sendable (Int) -> Void)? = nil
    ) async throws {
        var cursor = 0
        while cursor < data.count {
            try Task.checkCancellation()
            guard let generation = readerLifecycle.activeGeneration else {
                throw wireFailure ?? SMBTransportError.connectionClosed
            }
            try validateFileIdAdmission(command: SMB2Commands.write, treeId: treeId, fileId: fileId, cleanupFileId: nil)
            let maximumLength = min(data.count - cursor, negotiatedWriteChunkSize())
            guard maximumLength > 0 else {
                throw SMBCodecError.invalidValue("SMB negotiated write size is zero")
            }
            guard let requestIdentity = makeRequestIdentity(generation: generation) else {
                throw SMBCodecError.invalidValue("SMB request sequence exhausted")
            }
            let treeIdentity = treeIdentityByTreeId[treeId] ?? ensureTreeIdentity(treeId: treeId)
            let reservation = try await reserveVariableCredit(
                maximumPayloadLength: UInt32(maximumLength),
                command: SMB2Commands.write,
                generation: generation,
                treeIdentity: treeIdentity,
                requestIdentity: requestIdentity
            )
            let payloadLength = min(maximumLength, Int(clamping: reservation.payloadLimit))
            let requestData = Array(data[cursor..<(cursor + payloadLength)])
            let nextOffset = offset.addingReportingOverflow(UInt64(cursor))
            guard !nextOffset.overflow else {
                await refundUnclaimedCredit(reservation)
                throw SMBCodecError.invalidValue("SMB write offset overflow")
            }
            do {
                let packet = try SMB2Write.encodeRequest(
                    messageId: nextMessageId(charge: reservation.charge),
                    sessionId: sessionId,
                    treeId: treeId,
                    fileId: fileId,
                    offset: nextOffset.partialValue,
                    data: requestData
                )
                debugDump("WRITE request", packet)
                let perfCreditsBefore = SMBPerfLog.isEnabled ? await creditWindow.balance : 0
                let perfStart = ContinuousClock.now
                let response = try await signedWireTransaction(
                    packet: packet,
                    responseLabel: "WRITE response",
                    creditReservation: reservation,
                    requestIdentity: requestIdentity
                )
                let count = try SMB2Write.decodeResponseCount(response)
                SMBPerfLog.line(
                    "write req=\(requestData.count) got=\(count) " +
                        "wire=\(SMBPerfLog.milliseconds(ContinuousClock.now - perfStart))ms credits=\(perfCreditsBefore)"
                )
                guard count == requestData.count else {
                    throw SMBCodecError.invalidValue("short SMB write: expected \(requestData.count) bytes, got \(count)")
                }
                cursor += Int(count)
                await invokeSyncUserCallback(label: "writeChunk.onProgress", callback: onProgress, with: cursor)
            } catch {
                await refundUnclaimedCredit(reservation)
                throw error
            }
        }
    }

    func pipeTransceive(treeId: UInt32, fileId: [UInt8], input: [UInt8], maxOutputResponse: UInt32 = 65_536) async throws -> [UInt8] {
        let packet = try SMB2Ioctl.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            ctlCode: SMB2Ioctl.fsctlPipeTransceive,
            input: input,
            maxOutputResponse: maxOutputResponse
        )
        debugDump("IOCTL FSCTL_PIPE_TRANSCEIVE request", packet)
        let response = try await signedWireTransaction(
            packet: packet,
            responseLabel: "IOCTL FSCTL_PIPE_TRANSCEIVE response",
            requestTimeoutPolicy: .excluded(.namedPipeReadOrTransceive)
        )
        let decoded = try SMB2Ioctl.decodeResponseWithStatus(
            response,
            allowedStatuses: [SMB2Status.success, SMB2Status.bufferOverflow]
        )
        guard decoded.status == SMB2Status.success || decoded.status == SMB2Status.bufferOverflow else {
            throw SMBErrorMapper.map(status: decoded.status, operation: "IOCTL")
        }
        var output = decoded.output
        let expectedCallId = try? DCERPC.callId(input)
        var fragmentCount = 1
        while !(try DCERPC.validateResponseFragments(output, expectedCallId: expectedCallId)) {
            try Task.checkCancellation()
            let chunk = try await readNamedPipeChunk(
                treeId: treeId,
                fileId: fileId,
                length: UInt64(negotiatedReadChunkSize())
            )
            guard !chunk.isEmpty else {
                throw SMBCodecError.invalidValue("short DCE/RPC pipe response")
            }
            fragmentCount += 1
            guard fragmentCount <= 256, output.count + chunk.count <= 16 * 1024 * 1024 else {
                throw SMBCodecError.invalidValue("DCE/RPC pipe response exceeds size limit")
            }
            output.append(contentsOf: chunk)
        }
        return output
    }

    func lock(treeId: UInt32, fileId: [UInt8], elements: [SMB2LockElement]) async throws {
        let packet = try SMB2Lock.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            elements: elements
        )
        debugDump("LOCK request", packet)
        let waitsForConflictingLock = elements.contains { element in
            (element.flags & SMB2LockElement.unlock) == 0 &&
                (element.flags & SMB2LockElement.failImmediately) == 0
        }
        let timeoutPolicy: SMBRequestTimeoutPolicy = waitsForConflictingLock
            ? .excluded(.blockingLock)
            : .eligible
        let response = try await signedWireTransaction(
            packet: packet,
            responseLabel: "LOCK response",
            requestTimeoutPolicy: timeoutPolicy
        )
        try SMB2Lock.decodeResponse(response)
    }

    func flush(treeId: UInt32, fileId: [UInt8]) async throws {
        let packet = try SMB2Flush.encodeRequest(messageId: nextMessageId(), sessionId: sessionId, treeId: treeId, fileId: fileId)
        debugDump("FLUSH request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "FLUSH response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "FLUSH")
    }

    func deleteRecursively(
        treeId: UInt32,
        path: String,
        directory: Bool,
        continueOnError: Bool = false,
        dryRun: Bool = false,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        depth: Int = 0,
        failures: SMBRecursiveFailureCollector? = nil
    ) async throws {
        let collector = failures ?? SMBRecursiveFailureCollector()
        try Task.checkCancellation()
        try SMBPath.validateRecursionDepth(depth)
        if directory {
            let fileId = try await create(treeId: treeId, path: path, directory: true)
            do {
                try await queryDirectory(treeId: treeId, fileId: fileId) { entry in
                    try Task.checkCancellation()
                    try SMBPath.validateDirectoryEntryName(entry.name)
                    let childPath = self.joinSMBPath(path, entry.name)
                    if entry.isReparsePoint {
                        do {
                            if dryRun {
                                await self.invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .delete, path: childPath))
                            } else {
                                let childFileId = try await self.create(
                                    treeId: treeId,
                                    request: .deleteReparsePoint(path: childPath, directory: entry.isDirectory)
                                )
                                try await self.closeCreatedHandle(treeId: treeId, fileId: childFileId)
                                await self.invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .delete, path: childPath))
                            }
                        } catch {
                            guard continueOnError else { throw error }
                            collector.record(path: childPath, error: error)
                        }
                        return
                    }
                    do {
                        try await self.deleteRecursively(
                            treeId: treeId,
                            path: childPath,
                            directory: entry.isDirectory,
                            continueOnError: continueOnError,
                            dryRun: dryRun,
                            onAction: onAction,
                            depth: depth + 1,
                            failures: collector
                        )
                    } catch {
                        guard continueOnError else { throw error }
                        collector.record(path: childPath, error: error)
                    }
                }
                await bestEffortClose(treeId: treeId, fileId: fileId)
            } catch {
                await bestEffortClose(treeId: treeId, fileId: fileId)
                throw error
            }
        }
        do {
            if dryRun {
                await invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .delete, path: path))
            } else {
                let fileId = try await create(treeId: treeId, request: .delete(path: path, directory: directory))
                try await closeCreatedHandle(treeId: treeId, fileId: fileId)
                await invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .delete, path: path))
            }
        } catch {
            guard continueOnError else { throw error }
            collector.record(path: path, error: error)
        }
        if failures == nil {
            try collector.throwIfNeeded()
        }
    }

    func rename(treeId: UInt32, fileId: [UInt8], newPath: String, replaceIfExists: Bool) async throws {
        let packet = try SMB2SetInfo.encodeRenameRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            newPath: newPath,
            replaceIfExists: replaceIfExists
        )
        debugDump("SET_INFO rename request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "SET_INFO rename response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "SET_INFO rename")
    }

    func setBasicInfo(treeId: UInt32, fileId: [UInt8], update: SMBFileMetadataUpdate) async throws {
        let packet = try SMB2SetInfo.encodeBasicInfoRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            update: update
        )
        debugDump("SET_INFO basic request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "SET_INFO basic response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "SET_INFO basic")
    }

    func setSecurityInfo(
        treeId: UInt32,
        fileId: [UInt8],
        ownerSID: String?,
        groupSID: String?,
        dacl: [SMBAccessControlEntry]?,
        force: Bool
    ) async throws {
        let packet = try SMB2SetInfo.encodeSecurityDescriptorRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            ownerSID: ownerSID,
            groupSID: groupSID,
            dacl: dacl,
            force: force
        )
        debugDump("SET_INFO security request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "SET_INFO security response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "SET_INFO security")
    }

    func listShares(treeId: UInt32) async throws -> [SMBShareInfo] {
        let fileId = try await create(treeId: treeId, request: .namedPipe(path: "srvsvc"))
        do {
            let bind = try DCERPC.encodeBind(callId: 1, abstractSyntax: SRVSVC.interfaceUUID, abstractVersion: SRVSVC.interfaceVersion)
            try await write(treeId: treeId, fileId: fileId, data: bind)
            let bindAck = try await readNamedPipeChunk(treeId: treeId, fileId: fileId, length: 4_280)
            try DCERPC.decodeBindAck(bindAck)

            let request = try DCERPC.encodeRequest(
                callId: 2,
                opnum: SRVSVC.netrShareEnumOpnum,
                stub: SRVSVC.encodeNetrShareEnumRequest()
            )
            let response = try await pipeTransceive(treeId: treeId, fileId: fileId, input: request)
            let shares = try SRVSVC.decodeNetrShareEnumResponse(try DCERPC.decodeResponseStub(response))
            await bestEffortClose(treeId: treeId, fileId: fileId)
            return shares
        } catch {
            await bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    /// Resolve SIDs to account names via the `lsarpc` pipe (MS-LSAT LsarLookupSids).
    /// Returned array matches `sids` positionally; unmapped SIDs are nil.
    func lookupSIDs(treeId: UInt32, sids: [String]) async throws -> [SMBResolvedSIDName?] {
        guard !sids.isEmpty else { return [] }
        let fileId = try await create(treeId: treeId, request: .namedPipe(path: "lsarpc"))
        do {
            let bind = try DCERPC.encodeBind(callId: 1, abstractSyntax: LSARPC.interfaceUUID, abstractVersion: LSARPC.interfaceVersion)
            try await write(treeId: treeId, fileId: fileId, data: bind)
            let bindAck = try await readNamedPipeChunk(treeId: treeId, fileId: fileId, length: 4_280)
            try DCERPC.decodeBindAck(bindAck)

            let openRequest = try DCERPC.encodeRequest(
                callId: 2,
                opnum: LSARPC.opnumOpenPolicy2,
                stub: LSARPC.encodeOpenPolicy2Request()
            )
            let openResponse = try await pipeTransceive(treeId: treeId, fileId: fileId, input: openRequest)
            let handle = try LSARPC.decodePolicyHandleResponse(
                try DCERPC.decodeResponseStub(openResponse),
                operation: "LsarOpenPolicy2"
            )

            let lookupRequest = try DCERPC.encodeRequest(
                callId: 3,
                opnum: LSARPC.opnumLookupSids,
                stub: try LSARPC.encodeLookupSidsRequest(handle: handle, sids: sids)
            )
            let lookupResponse = try await pipeTransceive(treeId: treeId, fileId: fileId, input: lookupRequest)
            let names = try LSARPC.decodeLookupSidsResponse(try DCERPC.decodeResponseStub(lookupResponse))

            let closeRequest = try DCERPC.encodeRequest(
                callId: 4,
                opnum: LSARPC.opnumClose,
                stub: try LSARPC.encodeCloseRequest(handle: handle)
            )
            _ = try? await pipeTransceive(treeId: treeId, fileId: fileId, input: closeRequest)
            await bestEffortClose(treeId: treeId, fileId: fileId)
            // Positional guarantee: pad if the server returned fewer entries than requested.
            if names.count < sids.count {
                return names + Array(repeating: nil, count: sids.count - names.count)
            }
            return Array(names.prefix(sids.count))
        } catch {
            await bestEffortClose(treeId: treeId, fileId: fileId)
            throw error
        }
    }

    func dfsReferral(treeId: UInt32, path: String) async throws -> SMBDfsReferralResult {
        let input = SMB2DfsReferral.encodeRequestInput(path: path)
        let response = try await ioctl(
            treeId: treeId,
            fileId: Array(repeating: 0xff, count: 16),
            ctlCode: SMB2Ioctl.fsctlDfsGetReferrals,
            input: input,
            maxOutputResponse: 65_536,
            allowedStatuses: []
        )
        return try SMB2DfsReferral.decodeResponse(response.output)
    }

    func reparsePoint(treeId: UInt32, fileId: [UInt8]) async throws -> SMBReparsePoint {
        let response = try await ioctl(
            treeId: treeId,
            fileId: fileId,
            ctlCode: SMB2Ioctl.fsctlGetReparsePoint,
            input: [],
            maxOutputResponse: 16 * 1024,
            allowedStatuses: []
        )
        return try SMB2ReparsePoint.decode(response.output)
    }

    func setSymbolicLinkReparsePoint(treeId: UInt32, fileId: [UInt8], target: String) async throws {
        _ = try await ioctl(
            treeId: treeId,
            fileId: fileId,
            ctlCode: SMB2Ioctl.fsctlSetReparsePoint,
            input: try SMB2ReparsePoint.encodeSymbolicLink(
                substituteName: target,
                printName: target,
                relative: true
            ),
            maxOutputResponse: 0,
            allowedStatuses: []
        )
    }

    func close(treeId: UInt32, fileId: [UInt8]) async throws {
        let packet = try SMB2Close.encodeRequest(messageId: nextMessageId(), sessionId: sessionId, treeId: treeId, fileId: fileId)
        debugDump("CLOSE request", packet)
        let response = try await signedWireTransaction(
            packet: packet,
            responseLabel: "CLOSE response",
            cleanupFileId: fileId
        )
        let header = try SMB2Header.decode(response)
        if SMBPerfLog.effectiveIsEnabled {
            SMBPerfLog.line("[wire] close_status session=\(diagnosticSessionId) file=\(Self.fileIdPrefix(fileId)) status=0x\(String(format: "%08x", header.status))")
        }
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "CLOSE")
    }

    func closeCreatedHandle(treeId: UInt32, fileId: [UInt8]) async throws {
        try await close(treeId: treeId, fileId: fileId)
    }

    /// Cleanup path: do not inherit caller cancellation while trying to release a handle.
    func bestEffortClose(treeId: UInt32, fileId: [UInt8]) async {
        let task = Task.detached(executorPreference: sessionExecutor) { [self] in
            sessionExecutor.recordExecutionContextForTesting(.cleanupCloseTask)
            let started = SMBPerfLog.effectiveIsEnabled ? ContinuousClock.now : nil
            do {
                try await self.close(treeId: treeId, fileId: fileId)
            } catch {
                if let started {
                    let elapsed = SMBPerfLog.milliseconds(ContinuousClock.now - started)
                    let timedOut = error is SMBTransportError && (error as? SMBTransportError) == .timedOut
                    SMBPerfLog.line("[wire] cleanup_close_failed session=\(diagnosticSessionId) file=\(Self.fileIdPrefix(fileId)) elapsed_ms=\(elapsed) error=\(Self.diagnosticError(error)) timeout=\(timedOut)")
                }
            }
        }
        await task.value
    }

    func treeDisconnect(treeId: UInt32) async throws {
        let packet = try SMB2TreeDisconnect.encodeRequest(messageId: nextMessageId(), sessionId: sessionId, treeId: treeId)
        debugDump("TREE_DISCONNECT request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "TREE_DISCONNECT response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "TREE_DISCONNECT")
    }

    func bestEffortTreeDisconnect(treeId: UInt32) async -> SMBOperationCloseOutcome {
        guard let identity = treeIdentityByTreeId[treeId] else {
            return .failed("TREE_DISCONNECT has no published Tree incarnation")
        }
        let facadeOwner = SMBFacadeOwnerAllocator.make()
        await registerFacade(owner: facadeOwner)
        let intent = await prepareTreeCleanupIntent(identity, facadeOwner: facadeOwner)
        guard let intent else {
            await retireFacade(owner: facadeOwner)
            return .failed("TREE_DISCONNECT Tree is unavailable")
        }
        let disposition = await closeFacade(owner: facadeOwner) {
            await self.performTreeCleanup(intent, identity: identity)
        }
        switch disposition {
        case .startedOnly: return .failed("TREE_DISCONNECT cleanup started")
        case .joined(let outcome):
            await retireFacade(owner: facadeOwner)
            return outcome
        }
    }

    func prepareTreeCleanupIntent(
        _ identity: SMBTreeIdentity,
        facadeOwner: SMBFacadeOwner
    ) async -> SMBTreeCleanupIntent? {
        guard treeIdentityByTreeId[identity.treeId] == identity,
              isGenerationActive(identity.generation) else {
            return nil
        }
        if let existing = treeCleanupIntents[identity] { return existing }
        guard treeLifecycle[identity] == nil else { return nil }

        guard let owner = makeRequestIdentity(generation: identity.generation) else { return nil }
        let deadlines = SMBCleanupDeadlines(
            intentAt: sessionTime.now(),
            softBudget: cleanupTimeout,
            hardGrace: Self.defaultWireDrainGrace,
            requestTimeout: requestTimeout
        )
        guard cleanupLedger.count + treeCleanupLedger.count < Self.maxCleanupAttempts else {
            let error = SMBCodecError.invalidValue("SMB cleanup ledger limit exceeded")
            closeTransport(cause: "cleanup_ledger_limit", diagnosticError: error)
            return nil
        }
        _ = transitionTreeLifecycle(identity, owner: owner, event: .beginQuarantine)
        _ = transitionTreeCleanupLedger(identity, owner: owner, event: .beginAttempt)

        let refusal = SMBError.treeUnavailable(treeId: identity.treeId, operation: "TREE_DISCONNECT")
        let refusalTime = sessionTime.now()
        var shouldStartTransferRetirementPump = false
        var treeTransferPreparationRetirementIDs = Set<SMBRequestIdentity>()
        let transferRecords = Array(activePostAuthRequestRecords.values.filter {
            $0.treeIdentity == identity && $0.cleanupTreeIdentity == nil && $0.transferOwner != nil
        })
        for record in transferRecords {
            let operation = transferOperationName(for: record.command)
            let callerError = SMBError.treeUnavailable(treeId: identity.treeId, operation: operation)
            let admissionRefusal = SMBTransferAdmissionRefusal(
                scope: .tree(identity),
                operation: operation,
                callerError: callerError
            )
            let transitionResult: SMBTransferRequestTransitionResult
            if let ticket = record.transferOwner?.ticket {
                transitionResult = transitionTransferRequest(
                    ticket.transferIdentifier,
                    .admissionRefusal(ticket, admissionRefusal, at: refusalTime)
                )
            } else {
                if record.transferOwner?.reservationPending == true {
                    treeTransferPreparationRetirementIDs.insert(record.identity)
                }
                transitionResult = transitionTransferRequest(
                    record.transferOwner?.handle.key.transferIdentifier ?? 0,
                    .admissionRefusalPreparation(record.identity, admissionRefusal, at: refusalTime)
                )
            }
            if case .retirementDecision(_, let startPump) = transitionResult {
                shouldStartTransferRetirementPump = shouldStartTransferRetirementPump || startPump
            }
        }
        if shouldStartTransferRetirementPump { startTransferRetirementEffectPumpIfNeeded() }
        for state in readTransfers.values where treeIdentityByTreeId[state.treeId] == identity {
            scheduleReadTransferDrainTimer(state)
            signalReadTransfer(state)
        }
        for state in writeTransfers.values where treeIdentityByTreeId[state.treeId] == identity {
            scheduleWriteTransferDrainTimer(state)
            signalWriteTransfer(state)
        }

        let committedRequestIdentities = pendingResponses.values.compactMap { pending -> SMBRequestIdentity? in
            guard let record = activePostAuthRequestRecords[pending.requestIdentity],
                  record.treeIdentity == identity,
                  pending.expectedTreeId == identity.treeId,
                  pending.cleanupTreeIdentity == nil else { return nil }
            return pending.requestIdentity
        }
        for requestIdentity in committedRequestIdentities {
            await beginTreeRequestBarrier(
                requestIdentity,
                tree: identity,
                owner: facadeOwner,
                kind: .wire,
                requiresPendingResponse: true
            )
        }
        let uncommittedRequestIdentities = activePostAuthRequestRecords.values.compactMap { record -> SMBRequestIdentity? in
            guard record.treeIdentity == identity,
                  record.cleanupTreeIdentity == nil else { return nil }
            switch record.send {
            case .notStarted:
                return record.identity
            case .neverSubmitted:
                let creditSettled = record.credit == .refunded || record.credit == .discardedOnTerminal
                let hasOwnedWork = record.queuedRequestOwned
                    || record.unselectedControlOwned
                    || record.originalSendOwned
                    || record.selectedCancelOwned
                return creditSettled && !hasOwnedWork ? nil : record.identity
            case .committed, .fullySent:
                return record.outstandingCreditGrantAcknowledgements > 0 ? record.identity : nil
            case .failed:
                return nil
            }
        }
        for requestIdentity in uncommittedRequestIdentities {
            await beginTreeRequestBarrier(
                requestIdentity,
                tree: identity,
                owner: facadeOwner,
                kind: .retirement,
                requiresPendingResponse: false
            )
        }
        let creditPreparationIdentities = treeCreditPreparations.compactMap { requestIdentity, preparation in
            preparation.treeIdentity == identity ? requestIdentity : nil
        }
        for requestIdentity in creditPreparationIdentities {
            await beginTreeRequestBarrier(
                requestIdentity,
                tree: identity,
                owner: facadeOwner,
                kind: .retirement,
                requiresPendingResponse: false
            )
        }

        let timeoutIdentity = UUID()
        let delay = max(.zero, sessionTime.now().duration(to: deadlines.softAt))
        let sleeper = cleanupTimeoutSleeper
        let executor = sessionExecutor
        let timeoutTask = Task.detached(executorPreference: executor) { [weak self] in
            do { try await sleeper(delay) } catch { return }
            await self?.cleanupIntentSoftDeadlineDidFire(
                identity: owner,
                timerIdentity: timeoutIdentity,
                deadlines: deadlines
            )
        }
        var intent = SMBTreeCleanupIntent(
            owner: owner,
            facadeOwner: facadeOwner,
            deadlines: deadlines,
            timeoutIdentity: timeoutIdentity,
            timeoutTask: timeoutTask
        )
        treeCleanupIntents[identity] = intent

        var selected = Set<SMBRequestIdentity>()
        var retiredByTreePreparation = Set<SMBRequestIdentity>()
        var refunds: [UInt16] = []
        var lateGrantRefunds: [UInt16] = []
        var transferLateGrantRefunds: [(identity: SMBRequestIdentity, charge: UInt16)] = []
        for (requestIdentity, preparation) in treeCreditPreparations where preparation.treeIdentity == identity {
            selected.insert(requestIdentity)
            if let charge = preparation.cancellationToken.cancel() {
                if activePostAuthRequestRecords[requestIdentity]?.transferOwner != nil {
                    transferLateGrantRefunds.append((requestIdentity, charge))
                } else {
                    lateGrantRefunds.append(charge)
                }
            }
        }
        var retained: [SMBQueuedPostAuthRequest] = []
        retained.reserveCapacity(queuedPostAuthRequests.count)
        for item in queuedPostAuthRequests {
            guard item.treeIdentity == identity,
                  item.cleanupTreeIdentity == nil,
                  let record = activePostAuthRequestRecords[item.identity],
                  case .notStarted = record.send else {
                retained.append(item)
                continue
            }
            selected.insert(item.identity)
            retiredByTreePreparation.insert(item.identity)
            if let token = item.creditCancellationToken, let charge = token.cancel() { lateGrantRefunds.append(charge) }
            refunds.append(item.reservedCharge)
            if let cleanupKey = item.cleanupKey {
                transitionCleanupLedger(cleanupKey, owner: item.identity, .retireUnsentForDeadline)
            }
            updateActivePostAuthRecord(item.identity) {
                $0.caller = .localRefusal
                $0.send = .neverSubmitted
                $0.queuedRequestOwned = false
                $0.cleanupTimeoutTask?.cancel()
                $0.cleanupTimeoutTask = nil
                $0.cleanupTimeoutIdentity = nil
            }
            failQueuedPostAuthRequest(item, error: refusal)
        }
        queuedPostAuthRequests = retained
        for record in activePostAuthRequestRecords.values where record.treeIdentity == identity
            && record.cleanupTreeIdentity == nil {
            if record.transferOwner != nil { continue }
            if case .notStarted = record.send {
                selected.insert(record.identity)
                if let token = record.creditCancellationToken, let charge = token.cancel() {
                    lateGrantRefunds.append(charge)
                }
                record.caller = .localRefusal
                record.send = .neverSubmitted
                record.cleanupTimeoutTask?.cancel()
                record.cleanupTimeoutTask = nil
                record.cleanupTimeoutIdentity = nil
                if let cleanupKey = record.cleanupKey {
                    transitionCleanupLedger(cleanupKey, owner: record.identity, .retireUnsentForDeadline)
                }
            }
        }
        if !selected.isEmpty {
            _ = await creditWindow.cancelWaiters(
                treeIdentity: identity,
                requestIdentities: selected,
                error: refusal
            )
        }
        for requestIdentity in treeTransferPreparationRetirementIDs {
            let matchingRefunds = transferLateGrantRefunds.filter { $0.identity == requestIdentity }
            if let record = activePostAuthRequestRecords[requestIdentity],
               let transferOwner = record.transferOwner {
                if matchingRefunds.isEmpty {
                    _ = transitionTransferRequest(
                        transferOwner.handle.key.transferIdentifier,
                        .preparationRetirementAcknowledged(requestIdentity, at: sessionTime.now())
                    )
                } else {
                    for refund in matchingRefunds {
                        transferRetirementRefundWorklist.append(
                            SMBTransferRetirementRefundWork(
                                requestIdentity: requestIdentity,
                                transferIdentifier: transferOwner.handle.key.transferIdentifier,
                                ticket: nil,
                                charge: refund.charge
                            )
                        )
                    }
                    shouldStartTransferRetirementPump = true
                }
            }
        }
        if shouldStartTransferRetirementPump {
            startTransferRetirementEffectPumpIfNeeded()
        }
        for charge in lateGrantRefunds { await refundCredit(charge: charge) }
        for charge in refunds {
            // Let tests hold Tree quarantine's queued-credit refund before it is acknowledged.
            await cleanupCreditRefundInterleavingHookForTesting?(.refundPending(charge: charge))
            await refundCredit(charge: charge)
        }
        for requestIdentity in retiredByTreePreparation {
            updateActivePostAuthRecord(requestIdentity) { $0.credit = .refunded }
            reclaimActivePostAuthRequestRecordIfEligible(requestIdentity)
        }
        await completeReadyOperationBarriers()
        intent = treeCleanupIntents[identity] ?? intent
        if let hook = treeCleanupIntentPreparedHookForTesting { await hook(identity) }
        return intent
    }

    func performTreeCleanup(_ intent: SMBTreeCleanupIntent, identity: SMBTreeIdentity) async -> SMBOperationCloseOutcome {
        guard treeCleanupIntents[identity]?.owner == intent.owner else {
            return .failed("TREE_DISCONNECT cleanup owner is no longer current")
        }
        if softExpiredCleanupOwners.contains(intent.owner) || sessionTime.now() >= intent.deadlines.softAt {
            guard let timerIdentity = intent.timeoutIdentity else {
                return .failed(String(describing: SMBTransportError.timedOut))
            }
            await cleanupIntentSoftDeadlineDidFire(
                identity: intent.owner,
                timerIdentity: timerIdentity,
                deadlines: intent.deadlines
            )
            return .failed(String(describing: SMBTransportError.timedOut))
        }
        do {
            let packet = try SMB2TreeDisconnect.encodeRequest(
                messageId: nextMessageId(),
                sessionId: sessionId,
                treeId: identity.treeId
            )
            debugDump("TREE_DISCONNECT request", packet)
            let response = try await signedWireTransaction(
                packet: packet,
                responseLabel: "TREE_DISCONNECT response",
                cleanupTreeIdentity: identity,
                cleanupDeadlines: intent.deadlines,
                requestIdentity: intent.owner
            )
            let header = try SMB2Header.decode(response)
            try SMBErrorMapper.throwIfFailure(status: header.status, operation: "TREE_DISCONNECT")
            _ = transitionTreeCleanupLedger(
                identity,
                owner: intent.owner,
                event: .finalResponse(messageId: header.messageId, succeeded: true)
            )
            _ = transitionTreeLifecycle(identity, owner: intent.owner, event: .retire)
            _ = transitionCleanupLedger(nil, owner: intent.owner, .treeDisconnected(identity))
            finishTreeCleanupIntent(identity, owner: intent.owner, forgetRetired: true)
            return .success
        } catch {
            let failedAfterSoft = softExpiredCleanupOwners.contains(intent.owner)
            if !failedAfterSoft {
                _ = transitionTreeCleanupLedger(identity, owner: intent.owner, event: .retireUnsentForDeadline)
                _ = transitionTreeLifecycle(identity, owner: intent.owner, event: .retireUnknown)
            }
            finishTreeCleanupIntent(identity, owner: intent.owner, forgetRetired: false)
            return .failed(Self.diagnosticError(error))
        }
    }

    private func finishTreeCleanupIntent(
        _ identity: SMBTreeIdentity,
        owner: SMBRequestIdentity,
        forgetRetired: Bool
    ) {
        guard let intent = treeCleanupIntents[identity], intent.owner == owner else { return }
        intent.timeoutTask?.cancel()
        treeCleanupIntents.removeValue(forKey: identity)
        if forgetRetired {
            _ = transitionTreeLifecycle(identity, owner: owner, event: .forgetRetired)
        }
        softExpiredCleanupOwners.remove(owner)
    }

    func logoff() async throws {
        let packet = try SMB2Logoff.encodeRequest(messageId: nextMessageId(), sessionId: sessionId)
        debugDump("LOGOFF request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "LOGOFF response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "LOGOFF")
    }

    func echo() async throws {
        let packet = try SMB2Echo.encodeRequest(messageId: nextMessageId(), sessionId: sessionId)
        debugDump("ECHO request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "ECHO response")
        try SMB2Echo.decodeResponse(response)
    }

    private func sendCancelWithoutGate(target: SMB2Cancel.Target, generation: UInt64) async throws -> Bool {
        guard isGenerationActive(generation) else { return false }
        let packet = try SMB2Cancel.encodeRequest(target: target, sessionId: sessionId)
        debugDump("CANCEL request", packet)
        try await sendSigned(packet, generation: generation)
        return true
    }

    private func handleCancelSendFailure(_ error: Error, generation: UInt64) {
        guard isGenerationActive(generation) else { return }
        failWire(error: error)
        beginSessionFaultTerminalization(cause: "cancel_send_failure", error: error)
        debugLine("CANCEL request failed: \(error)")
    }

    private func scheduleCancel(identity: SMBRequestIdentity, generation: UInt64) async {
        sessionExecutor.recordExecutionContextForTesting(.cancellationTask)
        guard isGenerationActive(generation), identity.generation == generation else { return }
        await cancelPostAuthRequest(identity: identity)
    }

    private func scheduleCancel(messageId: UInt64, generation: UInt64, wait: Bool) async {
        guard isGenerationActive(generation) else { return }
        let operationID = UUID()
        let executor = sessionExecutor
        let task = Task(executorPreference: executor) { [weak self] in
            executor.recordExecutionContextForTesting(.cancellationTask)
            guard let self else { return }
            await self.performScheduledCancel(
                operationID: operationID,
                messageId: messageId,
                generation: generation
            )
        }
        activeCancelTasks[operationID] = task
        if wait { await task.value }
    }

    private func performScheduledCancel(operationID: UUID, messageId: UInt64, generation: UInt64) async {
        if let target = cancelInFlightRequest(messageId: messageId, generation: generation),
           isGenerationActive(generation) {
            do {
                _ = try await sendCancelWithoutGate(target: target, generation: generation)
            } catch {
                handleCancelSendFailure(error, generation: generation)
            }
        }
        activeCancelTasks.removeValue(forKey: operationID)
    }

    func disconnect(treeId: UInt32) async {
        let timeout = cleanupTimeout
        let task = Task.detached(executorPreference: sessionExecutor) { [self] in
            sessionExecutor.recordExecutionContextForTesting(.cleanupDisconnectTask)
            var diagnosticError: Error?
            do {
                try await SMBOperationDeadline.run(timeout: timeout, sleeper: cleanupTimeoutSleeper) {
                    try await self.treeDisconnect(treeId: treeId)
                }
                try await SMBOperationDeadline.run(timeout: timeout, sleeper: cleanupTimeoutSleeper) {
                    try await self.logoff()
                }
            } catch {
                diagnosticError = error
                // A graceful cleanup response is missing or invalid. The connection is now
                // suspect; closing it is the only bounded way to release server-side state.
            }
            await self.closeTransportAndWait(cause: "disconnect", diagnosticError: diagnosticError)
        }
        await task.value
    }

    /// Every terminal transition also schedules the terminal join. A synchronous close used
    /// to end the session without it (cleanup ledger limit, send failure, validate-negotiate
    /// failure, ...), leaving records whose wire-drain timers were cancelled but never
    /// normalized; a caller waiting for such a record's reclaim never resumed.
    func closeTransport(cause: String = "unspecified", diagnosticError: Error? = nil) {
        guard terminateTransportWithoutJoin(cause: cause, diagnosticError: diagnosticError) else { return }
        scheduleTerminalJoin(cause: cause, diagnosticError: diagnosticError)
    }

    private func scheduleTerminalJoin(
        cause: String,
        diagnosticError: Error?,
        afterJoin: (@Sendable () async -> Void)? = nil
    ) {
        Task(executorPreference: sessionExecutor) { [self] in
            sessionExecutor.recordExecutionContextForTesting(.terminalizerTask)
            await closeTransportAndWait(cause: cause, diagnosticError: diagnosticError)
            await afterJoin?()
        }
    }

    /// Makes the lifecycle terminal synchronously. Callers either join themselves
    /// (`closeTransportAndWait`, the drain terminalizers) or go through `closeTransport`.
    @discardableResult
    private func terminateTransportWithoutJoin(cause: String, diagnosticError: Error?) -> Bool {
        guard !readerLifecycle.isTerminal else { return false }
        if SMBPerfLog.effectiveIsEnabled {
            let diagnostic = diagnosticError.map(Self.diagnosticError) ?? "none"
            SMBPerfLog.line("[wire] close_transport session=\(diagnosticSessionId) cause=\(cause) error=\(diagnostic)")
        }
        let generation = readerLifecycle.activeGeneration ?? Self.initialWireGeneration
        if let readerHandle {
            readerLifecycle = .stopping(generation: generation, handle: readerHandle, reason: cause)
        } else {
            readerLifecycle = .stopped(generation: generation)
        }
        let tasks = Array(activeSendTasks.values) + Array(activeCancelTasks.values)
        for task in tasks { task.cancel() }
        for task in readerTasks.values { task.cancel() }
        transport.close()
        failWire(error: SMBTransportError.connectionClosed, recordFirstFault: false)
        let terminalError = wireFailure ?? diagnosticError ?? SMBTransportError.connectionClosed
        markReadTransfersTerminalClose(terminalError)
        markWriteTransfersTerminalClose(terminalError)
        transitionCleanupLedger(nil, .terminal)
        return true
    }

    /// Explicit teardown observes the owned reader, send operations, CANCEL operations and
    /// credit drain. Fault paths remain synchronous so a reader never joins its own Task.
    func closeTransportAndWait(cause: String = "unspecified", diagnosticError: Error? = nil) async {
        sessionExecutor.recordExecutionContextForTesting(.closeJoin)
        terminateTransportWithoutJoin(cause: cause, diagnosticError: diagnosticError)
        let requestTimerTasks = Array(activePostAuthRequestRecords.values).flatMap { record in
            [record.cleanupTimeoutTask, record.wireDrainTask].compactMap { $0 }
        }
        for task in requestTimerTasks { task.cancel() }
        for task in requestTimerTasks { await task.value }
        // closeTransport made the lifecycle terminal before this snapshot, so no reader
        // can be added after it. Keep overlapping old/new readers in the same join set.
        let readers = Array(readerTasks)
        readerTaskJoinSnapshotHookForTesting?(readers.count)
        let joinWillAwait = readerTaskJoinWillAwaitHookForTesting
        await waitForConnectCompletion()
        let sendTasks = Array(activeSendTasks.values)
        let cancelTasks = Array(activeCancelTasks.values)
        for task in sendTasks { await task.value }
        for task in cancelTasks { await task.value }
        for (handle, reader) in readers {
            joinWillAwait?(handle)
            await reader.value
        }
        await creditFailureTask?.value
        while true {
            startTransferRetirementEffectPumpIfNeeded()
            guard let retirementPump = transferRetirementEffectPumpTask else {
                if transferRetirementRefundWorklist.isEmpty { break }
                continue
            }
            await retirementPump.value
        }
        markReadTransfersTerminalJoinComplete()
        markWriteTransfersTerminalJoinComplete()
        for identity in Array(operationBarrierByRequest.keys) {
            completeOperationBarrierIfWireWorkIsComplete(
                for: identity,
                progress: .terminalJoinCompleted
            )
        }
        for record in Array(activePostAuthRequestRecords.values) where record.transferOwner == nil {
            normalizeActiveRequestRecordAtTerminalJoin(record)
            completeOperationBarrierIfWireWorkIsComplete(
                for: record.identity,
                progress: .terminalJoinCompleted
            )
            reclaimActivePostAuthRequestRecordIfEligible(record.identity)
        }
        await completeReadyOperationBarriers()
        terminalJoinCompletedHookForTesting?()
    }

    private func finishConnectAttempt() {
        connectInFlight = false
        let waiters = connectCompletionWaiters
        connectCompletionWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func waitForConnectCompletion() async {
        guard connectInFlight else { return }
        await withCheckedContinuation { continuation in
            if connectInFlight {
                connectCompletionWaiters.append(continuation)
            } else {
                continuation.resume()
            }
        }
    }

    // Internal-only seams keep deterministic diagnostics tests independent of the process
    // environment. They are not used by production code paths.
    func failWireForTesting(error: Error) {
        failWire(error: error)
    }

#if DEBUG
    func executionContextForTesting() -> SMBSessionExecutorObservation {
        preconditionIsolated()
        return sessionExecutor.executionContextForTesting(.sessionActor)
    }

    func beginWireDrainTerminalizationForTesting() {
        beginWireDrainTerminalization(
            timerIdentity: nil,
            cause: "test_wire_drain_terminalization",
            error: SMBTransportError.timedOut
        )
    }
#endif

    func failPendingResponseForTesting(messageId: UInt64, error: Error = CancellationError()) {
        failPendingResponse(messageId: messageId, error: error)
    }

    func sendDidSucceedForTesting(messageId: UInt64, generation: UInt64? = nil) async {
        await sendDidSucceed(messageId: messageId, generation: generation ?? Self.initialWireGeneration)
    }

    /// Runs full-send completions without a suspension between ordinary requests so tests
    /// can exercise the actor-turn ordering at the reader bootstrap boundary.
    func sendDidSucceedInOrderForTesting(_ messageIds: [UInt64], generation: UInt64? = nil) async -> Int {
        let generation = generation ?? Self.initialWireGeneration
        for messageId in messageIds {
            guard let target = reconcileSuccessfulSend(messageId: messageId, generation: generation) else { continue }
            do {
                _ = try await sendCancelWithoutGate(target: target, generation: generation)
            } catch {
                handleCancelSendFailure(error, generation: generation)
                break
            }
        }
        return readerTasks.count
    }

    func readerHandleForTesting() -> UUID? {
        readerHandle
    }

    func readerTaskForTesting(handle: UUID) -> Task<Void, Never>? {
        readerTasks[handle]
    }

    func readerTaskCountForTesting() -> Int {
        readerTasks.count
    }

    func waitForActiveSendTasksForTesting() async {
        let tasks = Array(activeSendTasks.values)
        for task in tasks { await task.value }
    }

    func setReaderTaskExitHookForTesting(_ hook: (@Sendable (UUID) async -> Void)?) {
        readerTaskExitHookForTesting = hook
    }

    func setSessionDeinitHookForTesting(_ hook: (@Sendable () -> Void)?) {
        sessionDeinitHookForTesting = hook
    }

    func setReaderTaskJoinSnapshotHookForTesting(_ hook: (@Sendable (Int) -> Void)?) {
        readerTaskJoinSnapshotHookForTesting = hook
    }

    func setReaderTaskJoinWillAwaitHookForTesting(_ hook: (@Sendable (UUID) -> Void)?) {
        readerTaskJoinWillAwaitHookForTesting = hook
    }

    func setActivePostAuthRequestRecordReapedHookForTesting(_ hook: (@Sendable (UInt64) -> Void)?) {
        activePostAuthRequestRecordReapedHookForTesting = hook
    }

    func setTerminalJoinCompletedHookForTesting(_ hook: (@Sendable () -> Void)?) {
        terminalJoinCompletedHookForTesting = hook
    }

#if DEBUG
    func setReadTransferDrainTimerCancellationHookForTesting(_ hook: (@Sendable (UUID) async -> Void)?) {
        readTransferDrainTimerCancellationHookForTesting = hook
    }

    func setReadTransferDrainTimerWillJoinHookForTesting(_ hook: (@Sendable (UUID) -> Void)?) {
        readTransferDrainTimerWillJoinHookForTesting = hook
    }
#endif

    func setTransferRequestOwnershipHookForTesting(
        _ hook: (@Sendable (SMBTransferRequestOwnershipSnapshot) -> Void)?
    ) {
        transferRequestOwnershipHookForTesting = hook
    }

    func setResponseSliceValidatedHookForTesting(_ hook: (@Sendable (Int) -> Void)?) {
        responseSliceValidatedHookForTesting = hook
    }

    func setCleanupSoftDeadlineAppliedHookForTesting(_ hook: (@Sendable () -> Void)?) {
        cleanupSoftDeadlineAppliedHookForTesting = hook
    }

    func setCleanupCreditRefundInterleavingHookForTesting(
        _ hook: (@Sendable (SMBCleanupCreditRefundInterleavingPoint) async -> Void)?
    ) {
        cleanupCreditRefundInterleavingHookForTesting = hook
    }

    func setTransferCreditGrantAcceptanceGateForTesting(
        _ hook: (@Sendable (SMBRequestIdentity, UInt16) -> Task<Void, Never>?)?
    ) {
        transferCreditGrantAcceptanceGateForTesting = hook
    }

    func setCleanupCloseCreditWaitCatchHookForTesting(_ hook: (@Sendable () -> Void)?) {
        cleanupCloseCreditWaitCatchHookForTesting = hook
    }

    func setCleanupFileCloseCatchHookForTesting(
        _ hook: (@Sendable (SMBRequestIdentity) async -> Void)?
    ) {
        cleanupFileCloseCatchHookForTesting = hook
    }

    func setCleanupTimeoutDeliveryHooksForTesting(
        onWake: (@Sendable (SMBRequestIdentity) async -> Void)?,
        onIdentityCheck: (@Sendable (Bool) -> Void)?
    ) {
        cleanupTimeoutWakeHookForTesting = onWake
        cleanupTimeoutIdentityCheckHookForTesting = onIdentityCheck
    }

    func setWriteTransferDrainTimerScheduledHookForTesting(_ hook: (@Sendable () -> Void)?) {
        writeTransferDrainTimerScheduledHookForTesting = hook
    }

    func setTreeCleanupIntentPreparedHookForTesting(_ hook: (@Sendable (SMBTreeIdentity) async -> Void)?) {
        treeCleanupIntentPreparedHookForTesting = hook
    }

    func setTransferCreditSnapshotHookForTesting(
        _ hook: (@Sendable (SMBTreeIdentity, UInt32) async -> Void)?
    ) {
        transferCreditSnapshotHookForTesting = hook
    }

    func setTransferCreditRetirementHookForTesting(
        _ hook: (@Sendable (SMBRequestIdentity) async -> Void)?
    ) {
        transferCreditRetirementHookForTesting = hook
    }

    func setCleanupFullSendBoundaryHookForTesting(_ hook: (@Sendable (UInt64) async -> Void)?) {
        cleanupFullSendBoundaryHookForTesting = hook
    }

    func setSenderPrecommitAdmissionHookForTesting(_ hook: (@Sendable (UInt16) async -> Void)?) {
        senderPrecommitAdmissionHookForTesting = hook
    }

#if DEBUG
    func setPostAuthPacketMutationHookForTesting(_ hook: (@Sendable (UInt16, [UInt8]) -> [UInt8])?) {
        postAuthPacketMutationHookForTesting = hook
    }
#endif

    func setCreditReservationAcquiredHookForTesting(_ hook: (@Sendable (UInt16) async -> Void)?) async {
        await creditWindow.setReservationAcquiredHookForTesting(hook)
    }

    func readerDidExitForTesting(generation: UInt64, handle: UUID, error: Error?) {
        readerDidExit(generation: generation, handle: handle, error: error)
    }

    func setCreditGrantAfterAwaitHookForTesting(_ hook: (@Sendable () async -> Void)?) {
        creditGrantAfterAwaitHookForTesting = hook
    }

    func setFinalCreditGrantAcknowledgedHookForTesting(_ hook: (@Sendable () -> Void)?) {
        finalCreditGrantAcknowledgedHookForTesting = hook
    }

    func setCreditGrantActorHookForTesting(_ hook: (@Sendable () async -> Void)?) async {
        await creditWindow.setGrantActorHookForTesting(hook)
    }

    func installPerformanceSigningStateForTesting(key: [UInt8]) throws {
        guard postAuthActive,
              negotiateResponseResult?.dialect == SMBNegotiateConstants.dialect302,
              key.count == 16 else {
            throw SMBCodecError.invalidValue("performance signing override requires an authenticated SMB 3.0.2 session and a 16-byte key")
        }
        signingKey = key
        signingAlgorithm = .aesCMAC
#if canImport(CryptoExtras) && !canImport(CommonCrypto)
        signingCMACContext = try AESCMAC.Context(key: key)
#endif
    }

    func performanceSigningStateForTesting() -> (dialect: UInt16?, algorithm: String, key: [UInt8]?) {
        let algorithm: String
        switch signingAlgorithm {
        case .aesCMAC: algorithm = "AES-CMAC"
        case .aesGMAC: algorithm = "AES-GMAC"
        }
        return (negotiateResponseResult?.dialect, algorithm, signingKey)
    }

    func parkPendingForTesting(
        messageId: UInt64,
        command: UInt16,
        sent: Bool = false,
        sending: Bool = false,
        responseProtectionPolicy: SMBResponseProtectionPolicy = .sessionDefault,
        onRegistered: @Sendable () -> Void = {}
    ) async throws {
        guard let identity = makeRequestIdentity(generation: Self.initialWireGeneration) else {
            throw SMBCodecError.invalidValue("SMB request sequence exhausted")
        }
        _ = try await withCheckedThrowingContinuation { continuation in
            storePendingResponse(messageId: messageId, pending: SMBPendingResponse(
                requestIdentity: identity,
                generation: Self.initialWireGeneration,
                label: "testing",
                longPoll: false,
                requestTimeoutPolicy: .eligible,
                responseProtectionPolicy: responseProtectionPolicy,
                expectedCommand: command,
                expectedSessionId: sessionId,
                expectedTreeId: 0,
                completionTarget: .transaction(continuation),
                sendTask: nil,
                timeoutTask: nil,
                timeoutIdentity: nil,
                sendPhase: sent ? .sent : (sending ? .sending : .registered),
                cancellationRequested: false,
                continuationResumed: false
            ))
            onRegistered()
            resumePendingCountWaiters()
        }
    }

    func activeRequestIdentityCountForTesting() -> Int {
        activePostAuthRequestRecords.values.filter { $0.wire != .sessionTerminal }.count
            + pendingResponses.values.filter { !$0.usesSenderLoop }.count
    }

    func activePostAuthRequestRecordCountForTesting() -> Int {
        activePostAuthRequestRecords.count
    }

#if DEBUG
    func transferLifecycleCountsForTesting() -> (
        readTransfers: Int,
        writeTransfers: Int,
        pendingReadDecodes: Int,
        readTimers: Int,
        writeTimers: Int,
        supplierLeases: Int,
        deliveryLeases: Int,
        slotLeases: Int,
        wireOperationBarriers: Int
    ) {
        let owners = activePostAuthRequestRecords.values.compactMap(\.transferOwner)
        return (
            readTransfers.count,
            writeTransfers.count,
            readTransfers.values.reduce(into: 0) { $0 += $1.pendingReadDecodes.count },
            readTransfers.values.filter { $0.drainTimer != nil || $0.drainTimerIdentity != nil }.count,
            writeTransfers.values.filter { $0.drainTimer != nil || $0.drainTimerIdentity != nil }.count,
            owners.filter(\.supplierOwned).count,
            owners.filter { $0.deliveryOwned || $0.decodeOwned }.count,
            owners.filter { !$0.slotReleased }.count,
            operationBarrierByRequest.count
        )
    }

    func transferRetirementEffectPumpStartCountForTesting() -> Int {
        transferRetirementEffectPumpStartCountForTestingStorage
    }

    @discardableResult
    func dispatchDuplicateTransferGrantAcknowledgementForTesting(messageId: UInt64) -> Bool {
        guard let record = activePostAuthRequestRecords.values.first(where: { $0.messageId == messageId }),
              let owner = record.transferOwner,
              let ticket = owner.ticket,
              record.outstandingCreditGrantAcknowledgements == 1 else {
            return false
        }
        _ = transitionTransferRequest(
            owner.handle.key.transferIdentifier,
            .finalCreditGrantAcknowledged(ticket)
        )
        guard record.outstandingCreditGrantAcknowledgements == 0 else { return false }
        _ = transitionTransferRequest(
            owner.handle.key.transferIdentifier,
            .finalCreditGrantAcknowledged(ticket)
        )
        return record.outstandingCreditGrantAcknowledgements == 0
    }

    func transferSlotSnapshotForTesting(
        transferIdentifier: UInt64,
        slotIndex: Int
    ) -> SMBTransferWindowSlotSnapshotForTesting? {
        readTransfers[transferIdentifier]?.window.slotSnapshotForTesting(slotIndex)
            ?? writeTransfers[transferIdentifier]?.window.slotSnapshotForTesting(slotIndex)
    }

    func queuedTransferRequestCountForTesting(command: UInt16) -> Int {
        queuedPostAuthRequests.reduce(into: 0) { count, request in
            guard request.command == command else { return }
            if case .transfer = request.completionTarget { count += 1 }
        }
    }

    func senderTaskCountForTesting() -> Int {
        activeSendTasks.count + activeCancelTasks.count + (senderLoopTask == nil ? 0 : 1)
    }
#endif

    func activePostAuthRequestDeadlineCountForTesting() -> Int {
        activePostAuthRequestRecords.values.filter { $0.operationDeadline != nil }.count
    }

    func postAuthRequestRecordSnapshotForTesting(messageId: UInt64) -> SMBRequestRecordSnapshot? {
        let pendingIdentity = pendingResponses[messageId]?.requestIdentity
        guard let record = pendingIdentity.flatMap({ activePostAuthRequestRecords[$0] })
                ?? activePostAuthRequestRecords.values.first(where: { $0.messageId == messageId }) else {
            return nil
        }
        return SMBRequestRecordSnapshot(
            identity: record.identity,
            caller: record.caller,
            send: record.send,
            wire: record.wire,
            credit: record.credit,
            outstandingAcknowledgements: record.outstandingCreditGrantAcknowledgements
        )
    }

    func requestIdentityForTesting(messageId: UInt64) -> SMBRequestIdentity? {
        pendingResponses[messageId]?.requestIdentity
    }

    func parkCreditWaiterForTesting(charge: UInt16) async throws {
        _ = try await creditWindow.reserve(charge: charge)
    }

    func creditWaiterCountForTesting() async -> Int {
        await creditWindow.pendingWaiterCount
    }

    func creditBalanceForTesting() async -> UInt32 {
        await creditWindow.balance
    }

    func creditGrantReceiptCountForTesting() async -> Int {
        await creditWindow.grantReceiptCountForTesting()
    }

    func readerTaskForTesting() -> Task<Void, Never>? {
        guard let readerHandle else { return nil }
        return readerTasks[readerHandle]
    }

    func startRequestTimeoutForTesting(duration: Duration = .zero) -> Task<Void, Never> {
        startRequestTimeout(
            messageId: UInt64.max - 1,
            command: SMB2Commands.echo,
            generation: Self.initialWireGeneration,
            identity: UUID(),
            deadline: sessionTime.now().advanced(by: duration)
        )
    }

    func waitForPendingCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.pendingResponses, atLeast: count)
    }

    func waitForRequestSentCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.requestSent, atLeast: count)
    }

    func waitForRequestSentWaiterRegistrationCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.requestSentWaiterRegistrations, atLeast: count)
    }

    func setSessionIdForTesting(_ sessionId: UInt64) {
        self.sessionId = sessionId
    }

    func pendingAsyncIdForTesting(messageId: UInt64) -> UInt64? {
        pendingResponses[messageId]?.asyncId
    }

    func pendingInterimCountForTesting(messageId: UInt64) -> Int {
        pendingResponses[messageId]?.pendingCount ?? 0
    }

    func pendingFinalSeenForTesting(messageId: UInt64) -> Bool {
        pendingResponses[messageId]?.finalSeen ?? false
    }

    func pendingContinuationResumedForTesting(messageId: UInt64) -> Bool {
        pendingResponses[messageId]?.continuationResumed ?? false
    }

    func lastFinalAcceptanceForTesting() -> ContinuousClock.Instant? {
        lastFinalAcceptanceForTestingStorage
    }

    func markRequestSentWithoutReaderForTesting(messageId: UInt64) {
        _ = markRequestSent(messageId: messageId, generation: Self.initialWireGeneration)
    }

    func parkCleanupPendingForTesting(
        messageId: UInt64,
        sessionId: UInt64,
        treeId: UInt32,
        fileId: [UInt8],
        onRegistered: @Sendable () -> Void = {}
    ) async throws {
        let treeIdentity = ensureTreeIdentity(treeId: treeId) ?? registerTreeIdentity(treeId: treeId)
        let fileKey = SMBFileIdLedgerKey(bytes: fileId, treeIdentity: treeIdentity)
        guard let requestIdentity = makeRequestIdentity(generation: Self.initialWireGeneration) else {
            throw SMBCodecError.invalidValue("SMB request sequence exhausted")
        }
        let deadlines = SMBCleanupDeadlines(
            intentAt: sessionTime.now(),
            softBudget: cleanupTimeout,
            hardGrace: Self.defaultWireDrainGrace,
            requestTimeout: requestTimeout
        )
        let timerIdentity = UUID()
        transitionCleanupLedger(fileKey, owner: requestIdentity, .beginAttempt)
        _ = try await withCheckedThrowingContinuation { continuation in
            storePendingResponse(messageId: messageId, pending: SMBPendingResponse(
                requestIdentity: requestIdentity,
                generation: Self.initialWireGeneration,
                label: "testing cleanup",
                longPoll: false,
                requestTimeoutPolicy: .eligible,
                responseProtectionPolicy: .sessionDefault,
                expectedCommand: SMB2Commands.close,
                expectedSessionId: sessionId,
                expectedTreeId: treeId,
                completionTarget: .transaction(continuation),
                sendTask: nil,
                timeoutTask: nil,
                timeoutIdentity: nil,
                sendPhase: .registered,
                cancellationRequested: false,
                continuationResumed: false,
                cleanupFileId: fileKey,
                cleanupDeadlines: deadlines,
                cleanupTimeoutTask: startCleanupIntentTimeout(
                    identity: requestIdentity,
                    timerIdentity: timerIdentity,
                    deadlines: deadlines
                ),
                cleanupTimeoutIdentity: timerIdentity
            ))
            onRegistered()
        }
    }

    func pendingCountForTesting() -> Int {
        pendingResponses.values.filter { !$0.continuationResumed }.count
    }

    func wirePendingRecordCountForTesting() -> Int {
        pendingResponses.count
    }

    func waitForCancelledResponseDrainWaiterCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.cancelledResponseDrainWaiters, atLeast: count)
    }

    func cleanupTombstoneCountForTesting() -> Int {
        pendingResponses.values.filter(\.cleanupTombstone).count
    }

    func ordinaryCancellationTombstoneCountForTesting() -> Int {
        ordinaryCancellationTombstoneCount
    }

    func cleanupLedgerCountForTesting() -> Int {
        cleanupLedger.count
    }

    func softExpiredCleanupOwnerCountForTesting() -> Int {
        softExpiredCleanupOwners.count
    }

    func waitForCleanupLedgerCountForTesting(_ target: Int) async {
        await waitForTestingCount(.cleanupLedger, equalTo: target)
    }

    func fireCleanupDrainTimeoutForTesting(messageId: UInt64, generation: UInt64, identity: UUID) {
        guard let pending = pendingResponses[messageId],
              let deadlines = pending.cleanupDeadlines else { return }
        cleanupHardDeadlineDidFire(
            messageId: messageId,
            owner: pending.requestIdentity,
            timerIdentity: identity,
            deadlines: deadlines
        )
    }

    func waitForCreditWaiterCountForTesting(atLeast count: Int) async {
        await creditWindow.waitForPendingWaiterCount(atLeast: count)
    }

    func testingCountWaiterCountForTesting() -> Int {
        testingCountWaiters.count
    }

    func cleanupAttemptStateForTesting(fileId: [UInt8]) -> String? {
        guard fileId.count == 16 else { return nil }
        let key = SMBFileIdLedgerKey(bytes: fileId, treeIdentity: treeIdentityByTreeId.values.first ?? SMBTreeIdentity(
            sessionInstance: sessionInstanceIdentity,
            generation: Self.initialWireGeneration,
            treeId: 0,
            incarnationSequence: 0
        ))
        guard let state = cleanupLedger[key] ?? cleanupLedger.first(where: {
            $0.key.firstWord == key.firstWord && $0.key.secondWord == key.secondWord
        })?.value else { return nil }
        return switch state.state {
        case .sending:
            "sending"
        case .draining(let messageId):
            "draining:\(messageId)"
        case .retiredUnknown:
            "retiredUnknown"
        }
    }

    func orphanResponseCountForTesting() -> Int {
        0
    }

    func requestDidTimeOutForTesting(messageId: UInt64, command: UInt16) {
        guard let pending = pendingResponses[messageId], let identity = pending.timeoutIdentity else { return }
        requestDidTimeOut(
            messageId: messageId,
            command: command,
            generation: pending.generation,
            identity: identity
        )
    }

    func requestTimeoutIdentityForTesting(messageId: UInt64) -> UUID? {
        pendingResponses[messageId]?.timeoutIdentity
    }

    func setRequestTimeoutIdentityForTesting(messageId: UInt64, identity: UUID) {
        pendingResponses[messageId]?.timeoutIdentity = identity
    }

    func requestDidTimeOutForTesting(
        messageId: UInt64,
        command: UInt16,
        generation: UInt64,
        identity: UUID
    ) {
        requestDidTimeOut(
            messageId: messageId,
            command: command,
            generation: generation,
            identity: identity
        )
    }

    func sentPendingResponseCountForTesting() -> Int {
        pendingResponses.values.filter {
            !$0.continuationResumed && $0.sendPhase == .sent
        }.count
    }

    func requestTimeoutTaskCountForTesting() -> Int {
        pendingResponses.values.filter {
            !$0.continuationResumed && $0.timeoutTask != nil
        }.count
    }

    func requestTimeoutDurationForTesting() -> Duration? {
        requestTimeout
    }

    func requestSentCountForTesting() -> Int {
        requestSentCountForTestingStorage
    }

    func senderLoopStatisticsForTesting() -> (
        wakes: Int,
        starts: Int,
        exits: Int,
        frames: Int,
        queuedRequests: Int,
        queuedControls: Int,
        isRunning: Bool
    ) {
        (
            senderWakeCountForTestingStorage,
            senderLoopStartCountForTestingStorage,
            senderLoopExitCountForTestingStorage,
            senderFrameCountForTestingStorage,
            queuedPostAuthRequests.count,
            queuedControlSends.count,
            senderLoopTask != nil
        )
    }

    func waitForSenderFrameCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.senderFrameCount, atLeast: count)
    }

    func waitForSenderLoopExitCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.senderLoopExitCount, atLeast: count)
    }

    func waitForQueuedPostAuthRequestCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.queuedPostAuthRequests, atLeast: count)
    }

    func waitForQueuedControlSendCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.queuedControlSends, atLeast: count)
    }

    func waitForWireDrainTerminalizationCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.wireDrainTerminalizations, atLeast: count)
    }

    func waitForRequestReclaimWaiterCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.requestReclaimWaiters, atLeast: count)
    }

    func admissionRefusedOrdinaryRecordCountForTesting() -> Int {
        activePostAuthRequestRecords.values.filter { $0.transferOwner == nil && $0.admissionRefusal != nil }.count
    }

    func requestReclaimWaiterCountForTesting() -> Int {
        requestReclaimWaiters.values.reduce(0) { $0 + $1.count }
    }

    func installSenderLoopStateForTesting(sessionId: UInt64 = 1, firstMessageId: UInt64 = 0) {
        self.sessionId = sessionId
        messageId = firstMessageId
        postAuthActive = true
    }

    func echoThroughSenderLoopForTesting(treeId: UInt32 = 0, creditCharge: UInt16 = 1) async throws {
        var packet = try SMB2Header(
            creditCharge: creditCharge,
            command: SMB2Commands.echo,
            messageId: nextMessageId(),
            treeId: treeId,
            sessionId: sessionId
        ).encode()
        packet.append(contentsOf: [4, 0, 0, 0])
        _ = try await signedWireTransaction(packet: packet, responseLabel: "testing ECHO response")
    }

    func treeDisconnectThroughSenderLoopForTesting(treeId: UInt32) async throws {
        try await treeDisconnect(treeId: treeId)
    }

    func flushThroughSenderLoopForTesting(treeId: UInt32, fileId: [UInt8]) async throws {
        try await flush(treeId: treeId, fileId: fileId)
    }

#if DEBUG
    func readTransferThroughPipelineForTesting(
        treeId: UInt32,
        fileId: [UInt8],
        length: UInt64
    ) async throws -> [UInt8] {
        try await SMBClient.readAll(
            session: self,
            treeId: treeId,
            fileId: fileId,
            offset: 0,
            length: length,
            progress: SMBReadStreamProgress()
        )
    }
#endif

    func retireFileIdForTesting(_ fileId: [UInt8], treeId: UInt32 = 0) {
        guard fileId.count == 16 else { return }
        let treeIdentity = ensureTreeIdentity(treeId: treeId) ?? registerTreeIdentity(treeId: treeId)
        let words = SMBFileIdLedgerKey(bytes: fileId, treeIdentity: treeIdentity)
        let key = cleanupLedger.keys.first(where: {
            $0.firstWord == words.firstWord && $0.secondWord == words.secondWord
        }) ?? words
        guard let owner = makeRequestIdentity(generation: Self.initialWireGeneration) else { return }
        if cleanupLedger[key] == nil {
            transitionCleanupLedger(key, owner: owner, .beginAttempt)
        }
        transitionCleanupLedger(key, owner: owner, .retireUnsentForDeadline)
    }

    func grantCreditsForTesting(_ count: UInt16) async {
        _ = await creditWindow.grant(count)
    }

    func refundCreditsForTesting(_ count: UInt16) async {
        await refundCredit(charge: count)
    }

    func failNextPostAuthFrameBuildForTesting() {
        failNextPostAuthFrameBuildForTestingStorage = true
    }

    func nextMessageIdForTesting() -> UInt64 {
        messageId
    }

    func cancelPostAuthRequestForTesting(identity: SMBRequestIdentity) async {
        await cancelPostAuthRequest(identity: identity)
    }

    func wireDrainDeadlineForTesting(messageId: UInt64) -> ContinuousClock.Instant? {
        pendingResponses[messageId]?.wireDrainDeadline
            ?? activePostAuthRequestRecords.values.first(where: { $0.messageId == messageId })?.wireDrainDeadline
    }

    func wireDrainTimerIdentityForTesting(messageId: UInt64) -> UUID? {
        pendingResponses[messageId]?.wireDrainIdentity
            ?? activePostAuthRequestRecords.values.first(where: { $0.messageId == messageId })?.wireDrainTimerIdentity
    }

    func terminalWireDrainTimerFenceForTesting(_ identity: UUID) -> Bool {
        terminalWireDrainTimerIdentities.contains(identity)
    }

    func requestTimeoutCompletionCountForTesting() -> Int {
        requestTimeoutCompletionCountForTestingStorage
    }

    func receiveLoopRunningForTesting() -> Bool {
        if case .running = readerLifecycle { return true }
        return false
    }

    func receivedPacketDispatchCountForTesting() -> Int {
        receivedPacketDispatchCountForTestingStorage
    }

    func waitForReceivedPacketDispatchCountForTesting(atLeast target: Int) async {
        await waitForTestingCount(.receivedPacketDispatches, atLeast: target)
    }

    func dispatchReceivedPacketForTesting(_ packet: [UInt8]) async throws {
        try await dispatchReceivedPacketForTesting(packet, generation: Self.initialWireGeneration)
    }

    func dispatchReceivedPacketForTesting(_ packet: [UInt8], generation: UInt64) async throws {
        try await dispatchReceivedPacket(SMBReceivedFrame(
            bytes: packet,
            transformSessionId: 0,
            generation: generation
        ))
    }

    func processRawFrameForTesting(_ packet: [UInt8], generation: UInt64, handle: UUID = UUID()) async throws -> Bool {
        try await processRawFrame(packet, generation: generation, handle: handle)
    }

    func dispatchReceivedPacketThenCancelForTesting(
        _ packet: [UInt8],
        cancel: @Sendable () -> Void
    ) async throws {
        try await dispatchReceivedPacket(SMBReceivedFrame(
            bytes: packet,
            transformSessionId: 0,
            generation: Self.initialWireGeneration
        ))
        cancel()
    }

    private func waitForTestingCount(
        _ kind: SMBTestingCountWaitKind,
        atLeast target: Int
    ) async {
        await waitForTestingCount(kind, target: target, isAtLeast: true)
    }

    private func waitForTestingCount(
        _ kind: SMBTestingCountWaitKind,
        equalTo target: Int
    ) async {
        await waitForTestingCount(kind, target: target, isAtLeast: false)
    }

    private func waitForTestingCount(
        _ kind: SMBTestingCountWaitKind,
        target: Int,
        isAtLeast: Bool
    ) async {
        let id = nextTestingCountWaiterId
        nextTestingCountWaiterId &+= 1
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || wireFailure != nil || testingCountSatisfied(kind, target: target, isAtLeast: isAtLeast) {
                    continuation.resume()
                } else {
                    testingCountWaiters.append(SMBTestingCountWaiter(
                        id: id,
                        kind: kind,
                        target: target,
                        isAtLeast: isAtLeast,
                        continuation: continuation
                    ))
                    if kind == .requestSent {
                        requestSentWaiterRegistrationCountForTestingStorage += 1
                        resumeRequestSentWaiterRegistrationCountWaiters()
                    }
                }
            }
        } onCancel: {
            Task(executorPreference: sessionExecutor) { await self.cancelTestingCountWaiter(id: id) }
        }
    }

    private func testingCountSatisfied(
        _ kind: SMBTestingCountWaitKind,
        target: Int,
        isAtLeast: Bool
    ) -> Bool {
        let value: Int
        switch kind {
        case .pendingResponses:
            value = pendingResponses.values.filter { !$0.continuationResumed }.count
        case .cancelledResponseDrainWaiters:
            value = cancelledRequestDrainWaiters.count
        case .requestSent:
            value = requestSentCountForTestingStorage
        case .requestSentWaiterRegistrations:
            value = requestSentWaiterRegistrationCountForTestingStorage
        case .cleanupLedger:
            value = cleanupLedger.count
        case .receivedPacketDispatches:
            value = receivedPacketDispatchCountForTestingStorage
        case .senderFrameCount:
            value = senderFrameCountForTestingStorage
        case .senderLoopExitCount:
            value = senderLoopExitCountForTestingStorage
        case .queuedPostAuthRequests:
            value = queuedPostAuthRequests.count
        case .queuedControlSends:
            value = queuedControlSends.count
        case .wireDrainTerminalizations:
            value = wireDrainTerminalizationCountForTestingStorage
        case .requestReclaimWaiters:
            value = requestReclaimWaiters.values.reduce(0) { $0 + $1.count }
        }
        return isAtLeast ? value >= target : value == target
    }

    private func resumeSatisfiedTestingCountWaiters() {
        var remaining: [SMBTestingCountWaiter] = []
        for waiter in testingCountWaiters {
            if testingCountSatisfied(waiter.kind, target: waiter.target, isAtLeast: waiter.isAtLeast) {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        testingCountWaiters = remaining
    }

    private func resumeAllTestingCountWaiters() {
        let waiters = testingCountWaiters
        testingCountWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume()
        }
    }

    private func cancelTestingCountWaiter(id: UInt64) {
        guard let index = testingCountWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = testingCountWaiters.remove(at: index)
        waiter.continuation.resume()
    }

    private func resumePendingCountWaiters() {
        resumeSatisfiedTestingCountWaiters()
    }

    private func resumeRequestSentCountWaiters() {
        resumeSatisfiedTestingCountWaiters()
    }

    private func resumeRequestSentWaiterRegistrationCountWaiters() {
        resumeSatisfiedTestingCountWaiters()
    }

    private func resumeCleanupLedgerCountWaiters() {
        resumeSatisfiedTestingCountWaiters()
    }

    private func resumeReceivedPacketDispatchWaiters() {
        resumeSatisfiedTestingCountWaiters()
    }

    private func unsignedWireTransaction(packet: [UInt8], responseLabel: String) async throws -> [UInt8] {
        guard let generation = readerLifecycle.activeGeneration else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        return try await demuxedWireTransaction(
            packet: packet,
            responseLabel: responseLabel,
            longPoll: false,
            requestTimeoutPolicy: .eligible,
            send: { [weak self] packet, messageId, preparedCreditCharge in
                guard let self else { throw CancellationError() }
                try await self.sendUnsigned(
                    packet,
                    messageId: messageId,
                    generation: generation,
                    preparedCreditCharge: preparedCreditCharge,
                    creditRequestAlreadyApplied: preparedCreditCharge != nil
                )
            }
        ).bytes
    }

    /// Sends a NEGOTIATE / SESSION_SETUP request during connection setup, binding
    /// "fold request into the preauth hash → send it → fold the response" into a single
    /// path so the SMB 3.1.1 preauth-integrity hash always covers the exact bytes sent.
    ///
    /// This is a structural guard against the class of bug where a pre-send copy is
    /// appended to `preauthMessages` while a *different* (e.g. credit-patched) byte string
    /// goes on the wire: the derived signing/encryption keys then desync from the server's
    /// and every signed op fails verification. Preauth requests go out via sendUnsigned,
    /// which therefore must not mutate the packet (credit patching happens post-auth in
    /// sendSigned). Do not append a request to `preauthMessages` separately from this call.
    ///
    /// `foldResponse` folds the response into the hash for all but the terminal
    /// SESSION_SETUP#2: MS-SMB2 §3.2.5.3.1 covers messages up to the final SESSION_SETUP
    /// *request*, so folding its STATUS_SUCCESS response would derive keys the server does
    /// not use.
    private func sendPreauthRequest(
        _ packet: [UInt8],
        responseLabel: String,
        preauthMessages: inout [[UInt8]],
        foldResponse: Bool
    ) async throws -> [UInt8] {
        preauthMessages.append(packet)
        let response = try await unsignedWireTransaction(packet: packet, responseLabel: responseLabel)
        if foldResponse {
            preauthMessages.append(response)
        }
        return response
    }

    private func signedWireTransaction(
        packet: [UInt8],
        responseLabel: String,
        requestTimeoutPolicy: SMBRequestTimeoutPolicy = .eligible,
        cleanupFileId: [UInt8]? = nil,
        creditReservation: SMBPreReservedCredit? = nil,
        cleanupTreeIdentity: SMBTreeIdentity? = nil,
        cleanupDeadlines suppliedCleanupDeadlines: SMBCleanupDeadlines? = nil,
        requestIdentity suppliedIdentity: SMBRequestIdentity? = nil
    ) async throws -> [UInt8] {
        let requestHeader = try SMB2Header.decode(packet)
        guard let generation = readerLifecycle.activeGeneration else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        let requestIdentity: SMBRequestIdentity
        if let suppliedIdentity {
            requestIdentity = suppliedIdentity
        } else {
            guard let identity = makeRequestIdentity(generation: generation) else {
                throw SMBCodecError.invalidValue("SMB request sequence exhausted")
            }
            requestIdentity = identity
        }
        let cleanupDeadlines: SMBCleanupDeadlines?
        if let suppliedCleanupDeadlines {
            cleanupDeadlines = suppliedCleanupDeadlines
        } else if cleanupFileId != nil || cleanupTreeIdentity != nil {
            cleanupDeadlines = SMBCleanupDeadlines(
                intentAt: sessionTime.now(),
                softBudget: cleanupTimeout,
                hardGrace: Self.defaultWireDrainGrace,
                requestTimeout: requestTimeout
            )
        } else {
            cleanupDeadlines = nil
        }
        let transaction: @Sendable () async throws -> SMBReceivedFrame = { [self] in
            try await withTaskCancellationHandler {
                try await demuxedWireTransaction(
                    packet: packet,
                    suppliedRequestHeader: requestHeader,
                    responseLabel: responseLabel,
                    longPoll: false,
                    requestTimeoutPolicy: requestTimeoutPolicy,
                    responseProtectionPolicy: encryptionKey == nil ? .sessionDefault : .encryptedRequest,
                    cleanupFileId: cleanupFileId,
                    cleanupTreeIdentity: cleanupTreeIdentity,
                    cleanupDeadlines: cleanupDeadlines,
                    requestIdentity: requestIdentity,
                    creditReservation: creditReservation,
                    postAuthSendKind: .signed,
                    send: { [weak self] packet, messageId, preparedCreditCharge in
                        guard let self else { throw CancellationError() }
                        try await self.sendSigned(
                            packet,
                            messageId: messageId,
                            generation: generation,
                            creditReservation: preparedCreditCharge == nil ? creditReservation : nil,
                            preparedCreditCharge: preparedCreditCharge,
                            creditRequestAlreadyApplied: preparedCreditCharge != nil
                        )
                    }
                )
            } onCancel: {
                if cleanupFileId != nil || cleanupTreeIdentity != nil {
                    // The cleanup request's single absolute deadline owns retirement.
                    // Explicit caller cancellation is handled by the credit waiter itself.
                    return
                }
                if requestHeader.messageId == Self.postAuthMessageIdPlaceholder {
                    Task(executorPreference: sessionExecutor) { [weak self] in
                        self?.sessionExecutor.recordExecutionContextForTesting(.cancellationTask)
                        await self?.scheduleCancel(identity: requestIdentity, generation: generation)
                    }
                } else {
                    Task(executorPreference: sessionExecutor) { [weak self] in
                        self?.sessionExecutor.recordExecutionContextForTesting(.cancellationTask)
                        await self?.scheduleCancel(messageId: requestHeader.messageId, generation: generation, wait: false)
                    }
                }
            }
        }
        let response: SMBReceivedFrame
        do {
            response = try await transaction()
        } catch {
            if cleanupFileId == nil, cleanupTreeIdentity == nil {
                await awaitAbandonedFileIdUseOwners(requestIdentity, command: requestHeader.command, error: error)
            }
            throw error
        }
        return response.bytes
    }

    private func validateNegotiateWireTransaction(packet: [UInt8], encrypt: Bool) async throws -> SMBReceivedFrame {
        let requestHeader = try SMB2Header.decode(packet)
        guard let generation = readerLifecycle.activeGeneration else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        guard let requestIdentity = makeRequestIdentity(generation: generation) else {
            throw SMBCodecError.invalidValue("SMB request sequence exhausted")
        }
        let frame = try await withTaskCancellationHandler {
            try await demuxedWireTransaction(
                packet: packet,
                suppliedRequestHeader: requestHeader,
                responseLabel: "VALIDATE_NEGOTIATE_INFO response",
                longPoll: false,
                requestTimeoutPolicy: .eligible,
                responseProtectionPolicy: encrypt ? .encryptedRequest : .signatureOrAEADRequired,
                requestIdentity: requestIdentity,
                postAuthSendKind: .validateNegotiate(encrypt: encrypt),
                send: { [weak self] packet, messageId, preparedCreditCharge in
                    guard let self else { throw CancellationError() }
                    try await self.sendValidateNegotiateSigned(
                        packet,
                        messageId: messageId,
                        encrypt: encrypt,
                        generation: generation,
                        preparedCreditCharge: preparedCreditCharge,
                        creditRequestAlreadyApplied: preparedCreditCharge != nil
                    )
                }
            )
        } onCancel: {
            if requestHeader.messageId == Self.postAuthMessageIdPlaceholder {
                Task(executorPreference: sessionExecutor) { [weak self] in
                    self?.sessionExecutor.recordExecutionContextForTesting(.cancellationTask)
                    await self?.scheduleCancel(identity: requestIdentity, generation: generation)
                }
            } else {
                Task(executorPreference: sessionExecutor) { [weak self] in
                    self?.sessionExecutor.recordExecutionContextForTesting(.cancellationTask)
                    await self?.scheduleCancel(messageId: requestHeader.messageId, generation: generation, wait: false)
                }
            }
        }
        return frame
    }

    func validateNegotiateWireTransactionForTesting(packet: [UInt8], encrypt: Bool = false) async throws -> [UInt8] {
        try await validateNegotiateWireTransaction(packet: packet, encrypt: encrypt).bytes
    }

    private func signedLongPollWireTransaction(packet: [UInt8], responseLabel: String) async throws -> [UInt8] {
        let requestHeader = try SMB2Header.decode(packet)
        guard let generation = readerLifecycle.activeGeneration else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        guard let requestIdentity = makeRequestIdentity(generation: generation) else {
            throw SMBCodecError.invalidValue("SMB request sequence exhausted")
        }
        let response: SMBReceivedFrame
        do {
            response = try await longPollDemuxedWireTransaction(
                packet: packet,
                requestHeader: requestHeader,
                responseLabel: responseLabel,
                requestIdentity: requestIdentity,
                generation: generation
            )
        } catch {
            await awaitAbandonedFileIdUseOwners(requestIdentity, command: requestHeader.command, error: error)
            throw error
        }
        return response.bytes
    }

    private func longPollDemuxedWireTransaction(
        packet: [UInt8],
        requestHeader: SMB2Header,
        responseLabel: String,
        requestIdentity: SMBRequestIdentity,
        generation: UInt64
    ) async throws -> SMBReceivedFrame {
        try await withTaskCancellationHandler {
            try await demuxedWireTransaction(
                packet: packet,
                suppliedRequestHeader: requestHeader,
                responseLabel: responseLabel,
                longPoll: true,
                requestTimeoutPolicy: .excluded(.longPoll),
                responseProtectionPolicy: encryptionKey == nil ? .sessionDefault : .encryptedRequest,
                requestIdentity: requestIdentity,
                postAuthSendKind: .signed,
                send: { [weak self] packet, messageId, preparedCreditCharge in
                    guard let self else { throw CancellationError() }
                    try await self.sendSigned(
                        packet,
                        messageId: messageId,
                        generation: generation,
                        preparedCreditCharge: preparedCreditCharge,
                        creditRequestAlreadyApplied: preparedCreditCharge != nil
                    )
                }
            )
        } onCancel: {
            if requestHeader.messageId == Self.postAuthMessageIdPlaceholder {
                Task(executorPreference: sessionExecutor) { [weak self] in
                    self?.sessionExecutor.recordExecutionContextForTesting(.cancellationTask)
                    await self?.scheduleCancel(identity: requestIdentity, generation: generation)
                }
            } else {
                Task(executorPreference: sessionExecutor) { [weak self] in
                    self?.sessionExecutor.recordExecutionContextForTesting(.cancellationTask)
                    await self?.scheduleCancel(messageId: requestHeader.messageId, generation: generation, wait: false)
                }
            }
        }
    }

    /// A cancelled or timed-out caller returns before its request's wire / credit owners
    /// settle (the cancellation tombstone keeps the pending MID until the final, the CANCEL
    /// answer, or the request's existing fixed wire-drain deadline). Public file operations
    /// send CLOSE right after such an error, so a FileId use is only complete once this
    /// request's canonical record is reclaimed. No new deadline is introduced: every owner
    /// the record waits for is already bounded by the wire-drain deadline or session terminal.
    /// The wait ignores task cancellation because the caller is already cancelled.
    /// An ordinary request only sees `.timedOut` together with session terminalization (request
    /// timeout / wire-drain deadline), so for timeouts the wait is bounded by the terminal join.
    /// `.timedOut` is still waited on so "use complete = wire / credit owners complete" holds
    /// for any future timeout that does not terminalize. Today no test can tell the wait apart:
    /// the terminal close already keeps the follow-up CLOSE off the wire, and the timed-out
    /// record can be reclaimed (wire = sessionTerminal) before this catch runs.
    private func awaitAbandonedFileIdUseOwners(
        _ identity: SMBRequestIdentity,
        command: UInt16,
        error: Error
    ) async {
        guard command != SMB2Commands.close,
              Self.fileIdOffsetInRequest(command: command) != nil,
              Self.isAbandonedCallerError(error),
              activePostAuthRequestRecords[identity]?.transferOwner == nil,
              activePostAuthRequestRecords[identity] != nil else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if activePostAuthRequestRecords[identity] == nil {
                continuation.resume()
            } else {
                requestReclaimWaiters[identity, default: []].append(continuation)
                resumeSatisfiedTestingCountWaiters()
            }
        }
    }

    private static func isAbandonedCallerError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let transportError = error as? SMBTransportError, transportError == .timedOut { return true }
        return false
    }

    private func demuxedWireTransaction(
        packet: [UInt8],
        suppliedRequestHeader: SMB2Header? = nil,
        responseLabel: String,
        longPoll: Bool,
        requestTimeoutPolicy: SMBRequestTimeoutPolicy,
        responseProtectionPolicy: SMBResponseProtectionPolicy = .sessionDefault,
        cleanupFileId: [UInt8]? = nil,
        cleanupTreeIdentity: SMBTreeIdentity? = nil,
        cleanupDeadlines: SMBCleanupDeadlines? = nil,
        requestIdentity suppliedIdentity: SMBRequestIdentity? = nil,
        creditReservation: SMBPreReservedCredit? = nil,
        postAuthSendKind: SMBPostAuthSendKind? = nil,
        send: @escaping SMBWireSendClosure
    ) async throws -> SMBReceivedFrame {
        let requestHeader: SMB2Header
        if let suppliedRequestHeader {
            requestHeader = suppliedRequestHeader
        } else {
            requestHeader = try SMB2Header.decode(packet)
        }
        guard let generation = readerLifecycle.activeGeneration else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        // A continuation may only be registered while the wire can still make progress.
        // Once failure/close is terminal, fail synchronously instead of creating a pending
        // response that no later closeTransport call can drain.
        if let wireFailure {
            // The receive side may have declared the wire dead without tearing the
            // transport down yet; failing fast here must not skip that teardown.
            closeTransport(cause: "request_after_wire_failure", diagnosticError: wireFailure)
            throw wireFailure
        }
        let requestIdentity: SMBRequestIdentity
        if let suppliedIdentity {
            requestIdentity = suppliedIdentity
        } else {
            guard let identity = makeRequestIdentity(generation: generation) else {
                throw SMBCodecError.invalidValue("SMB request sequence exhausted")
            }
            requestIdentity = identity
        }
        let treeOperation = responseLabel.hasSuffix(" response")
            ? String(responseLabel.dropLast(" response".count))
            : responseLabel
        let requestTreeIdentity = treeIdentityForRequest(
            treeId: requestHeader.treeId,
            command: requestHeader.command
        )
        try validateTreeAdmission(
            treeId: requestHeader.treeId,
            command: requestHeader.command,
            operation: treeOperation,
            owner: requestIdentity,
            cleanupTreeIdentity: cleanupTreeIdentity
        )
        try validateFileIdAdmission(
            packet: packet,
            command: requestHeader.command,
            cleanupFileId: cleanupFileId,
            treeIdentity: requestTreeIdentity
        )
        let cleanupKey: SMBFileIdLedgerKey?
        if let cleanupFileId, let requestTreeIdentity {
            cleanupKey = SMBFileIdLedgerKey(bytes: cleanupFileId, treeIdentity: requestTreeIdentity)
        } else {
            cleanupKey = nil
        }
        if postAuthActive, requestHeader.messageId == Self.postAuthMessageIdPlaceholder {
            guard let postAuthSendKind else {
                throw SMBCodecError.invalidValue("post-auth request is missing its sender kind")
            }
            guard let response = try await enqueuePostAuthRequest(
                identity: requestIdentity,
                packet: packet,
                header: requestHeader,
                generation: generation,
                responseLabel: responseLabel,
                longPoll: longPoll,
                requestTimeoutPolicy: requestTimeoutPolicy,
                responseProtectionPolicy: responseProtectionPolicy,
                cleanupKey: cleanupKey,
                treeIdentity: requestTreeIdentity,
                cleanupTreeIdentity: cleanupTreeIdentity,
                cleanupDeadlines: cleanupDeadlines,
                creditReservation: creditReservation,
                sendKind: postAuthSendKind
            ) else {
                throw SMBCodecError.invalidValue("transaction request did not produce a response")
            }
            return response
        }
        if let cleanupKey {
            guard cleanupLedger[cleanupKey] == nil else {
                throw SMBCodecError.invalidValue("SMB FileId already has an unresolved CLOSE attempt")
            }
            guard cleanupLedger.count + treeCleanupLedger.count < Self.maxCleanupAttempts else {
                let error = SMBCodecError.invalidValue("SMB cleanup ledger limit exceeded")
                closeTransport(cause: "cleanup_ledger_limit", diagnosticError: error)
                throw SMBTransportError.connectionClosed
            }
            transitionCleanupLedger(cleanupKey, owner: requestIdentity, .beginAttempt)
            if requestHeader.command == SMB2Commands.close {
                await beginFileCleanupIntent(cleanupKey, owner: requestIdentity)
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            registerPendingResponse(
                packet: packet,
                requestHeader: requestHeader,
                requestIdentity: requestIdentity,
                generation: generation,
                label: responseLabel,
                longPoll: longPoll,
                requestTimeoutPolicy: requestTimeoutPolicy,
                responseProtectionPolicy: responseProtectionPolicy,
                cleanupFileId: cleanupKey,
                cleanupTreeIdentity: cleanupTreeIdentity,
                cleanupDeadlines: cleanupDeadlines,
                completionTarget: .transaction(continuation),
                send: send
            )
        }
    }

    private func finishSendTask(sendOperationID: UUID, transferTicket: SMBTransferTicket?) {
        if let transferTicket { transferSendOwnerFinished(transferTicket) }
        activeSendTasks.removeValue(forKey: sendOperationID)
    }

    private func registerPendingResponse(
        packet: [UInt8],
        requestHeader: SMB2Header,
        requestIdentity: SMBRequestIdentity,
        generation: UInt64? = nil,
        label: String,
        longPoll: Bool = false,
        requestTimeoutPolicy: SMBRequestTimeoutPolicy,
        responseProtectionPolicy: SMBResponseProtectionPolicy,
        cleanupFileId: SMBFileIdLedgerKey? = nil,
        cleanupTreeIdentity: SMBTreeIdentity? = nil,
        cleanupDeadlines: SMBCleanupDeadlines? = nil,
        completionTarget: SMBPendingResponseCompletionTarget,
        send: @escaping SMBWireSendClosure
    ) {
        let generation = generation ?? readerLifecycle.activeGeneration ?? Self.initialWireGeneration
        let identity = requestIdentity
        let cleanupTimer: (identity: UUID, task: Task<Void, Never>)?
        if let cleanupTreeIdentity, let intent = treeCleanupIntents[cleanupTreeIdentity], intent.owner == identity,
           let timerIdentity = intent.timeoutIdentity,
           let task = intent.timeoutTask {
            cleanupTimer = (timerIdentity, task)
        } else if let cleanupDeadlines {
            let timerIdentity = UUID()
            cleanupTimer = (
                timerIdentity,
                startCleanupIntentTimeout(identity: identity, timerIdentity: timerIdentity, deadlines: cleanupDeadlines)
            )
        } else {
            cleanupTimer = nil
        }
        storePendingResponse(messageId: requestHeader.messageId, pending: SMBPendingResponse(
            requestIdentity: identity,
            generation: generation,
            label: label,
            longPoll: longPoll,
            requestTimeoutPolicy: requestTimeoutPolicy,
            responseProtectionPolicy: responseProtectionPolicy,
            expectedCommand: requestHeader.command,
            expectedSessionId: requestHeader.sessionId,
            expectedTreeId: requestHeader.treeId,
            completionTarget: completionTarget,
            sendTask: nil,
            timeoutTask: nil,
            timeoutIdentity: nil,
            sendPhase: .registered,
            cancellationRequested: false,
            continuationResumed: false,
            cleanupFileId: cleanupFileId,
            cleanupTreeIdentity: cleanupTreeIdentity,
            cleanupDeadlines: cleanupDeadlines,
            cleanupTimeoutTask: cleanupTimer?.task,
            cleanupTimeoutIdentity: cleanupTimer?.identity
        ))
        SMBPerfLog.line(
            "[wire] pending session=\(diagnosticSessionId) message_id=\(requestHeader.messageId) " +
                "command=\(requestHeader.command) label=\(label) ts_ns=\(SMBPerfLog.timestampNanoseconds())"
        )
        let sendOperationID = UUID()
        let diagnosticID = diagnosticSessionId
        let transferTicket: SMBTransferTicket?
        if case .transfer(let ticket) = completionTarget {
            transferTicket = ticket
        } else {
            transferTicket = nil
        }
        // Keep the actor alive and prefer its executor. Actor state after a suspension is
        // updated through an explicit actor call because executor preference does not inherit isolation.
        let executor = sessionExecutor
        let sendTask = Task(executorPreference: executor) {
            executor.recordExecutionContextForTesting(.sendOwnerTask)
            await self.performDemuxSend(
                packet: packet,
                messageId: requestHeader.messageId,
                generation: generation,
                diagnosticSessionId: diagnosticID,
                send: send
            )
            await self.finishSendTask(sendOperationID: sendOperationID, transferTicket: transferTicket)
        }
        activeSendTasks[sendOperationID] = sendTask
        pendingResponses[requestHeader.messageId]?.sendTask = sendTask
    }

    private func enqueuePostAuthRequest(
        identity: SMBRequestIdentity,
        packet: [UInt8],
        header: SMB2Header,
        generation: UInt64,
        responseLabel: String,
        longPoll: Bool,
        requestTimeoutPolicy: SMBRequestTimeoutPolicy,
        responseProtectionPolicy: SMBResponseProtectionPolicy,
        cleanupKey: SMBFileIdLedgerKey?,
        treeIdentity: SMBTreeIdentity?,
        cleanupTreeIdentity: SMBTreeIdentity?,
        cleanupDeadlines: SMBCleanupDeadlines?,
        creditReservation: SMBPreReservedCredit?,
        sendKind: SMBPostAuthSendKind,
        transferTicket: SMBTransferTicket? = nil
    ) async throws -> SMBReceivedFrame? {
        if let cleanupKey {
            guard cleanupLedger[cleanupKey] == nil else {
                throw SMBCodecError.invalidValue("SMB FileId already has an unresolved CLOSE attempt")
            }
            guard cleanupLedger.count + treeCleanupLedger.count < Self.maxCleanupAttempts else {
                let error = SMBCodecError.invalidValue("SMB cleanup ledger limit exceeded")
                closeTransport(cause: "cleanup_ledger_limit", diagnosticError: error)
                throw SMBTransportError.connectionClosed
            }
            transitionCleanupLedger(cleanupKey, owner: identity, .beginAttempt)
            if header.command == SMB2Commands.close {
                await beginFileCleanupIntent(cleanupKey, owner: identity)
            }
        }
        let maximumCreditCharge = creditReservation?.charge ?? max(1, header.creditCharge)
        let creditCancellationToken = creditReservation?.cancellationToken
        let cleanupTimeoutIdentity: UUID?
        let cleanupTimeoutTask: Task<Void, Never>?
        if let cleanupTreeIdentity, let intent = treeCleanupIntents[cleanupTreeIdentity], intent.owner == identity {
            cleanupTimeoutIdentity = intent.timeoutIdentity
            cleanupTimeoutTask = intent.timeoutTask
        } else if let cleanupDeadlines {
            let timerIdentity = UUID()
            cleanupTimeoutIdentity = timerIdentity
            cleanupTimeoutTask = startCleanupIntentTimeout(
                identity: identity,
                timerIdentity: timerIdentity,
                deadlines: cleanupDeadlines
            )
        } else {
            cleanupTimeoutIdentity = nil
            cleanupTimeoutTask = nil
        }
        let requestFileId: SMBFileIdLedgerKey?
        if let offset = Self.fileIdOffsetInRequest(command: header.command), offset + 16 <= packet.count {
            if let treeIdentity {
                requestFileId = SMBFileIdLedgerKey(packet: packet, offset: offset, treeIdentity: treeIdentity)
            } else {
                requestFileId = nil
            }
        } else {
            requestFileId = nil
        }
        if transferTicket == nil {
            activePostAuthRequestRecords[identity] = SMBSessionActiveRequestRecord(
                identity: identity,
                command: header.command,
                sessionId: header.sessionId,
                treeId: header.treeId,
                fileId: requestFileId,
                cleanupKey: cleanupKey,
                treeIdentity: treeIdentity,
                cleanupTreeIdentity: cleanupTreeIdentity,
                cleanupDeadlines: cleanupDeadlines,
                creditCancellationToken: creditCancellationToken,
                cleanupTimeoutTask: cleanupTimeoutTask,
                cleanupTimeoutIdentity: cleanupTimeoutIdentity,
                maximumCreditCharge: maximumCreditCharge,
                longPoll: longPoll,
                requestTimeoutPolicy: requestTimeoutPolicy,
                responseProtectionPolicy: responseProtectionPolicy,
                operationDeadline: SMBOperationDeadline.operationContext?.deadline
            )
        }

        var reservedCharge: UInt16 = 0
        do {
            reservedCharge = try await claimOrReserveCredit(
                packet,
                header: header,
                generation: generation,
                creditReservation: creditReservation,
                treeIdentity: treeIdentity,
                requestIdentity: identity,
                cancellationToken: creditCancellationToken
            )
            let settledCancellationToken = activePostAuthRequestRecords[identity]?.creditCancellationToken
            updateActivePostAuthRecord(identity) {
                $0.credit = .reserved(maximumCharge: maximumCreditCharge)
            }
            var preparedPacket = packet
            applyCreditRequest(to: &preparedPacket)
            guard isGenerationActive(generation) else {
                await refundCredit(charge: reservedCharge)
                updateActivePostAuthRecord(identity) {
                    $0.caller = .transportError
                    $0.send = .neverSubmitted
                    $0.credit = .refunded
                }
                throw wireFailure ?? SMBTransportError.connectionClosed
            }
            do {
                try validateTreeAdmission(
                    treeId: header.treeId,
                    command: header.command,
                    operation: responseLabel,
                    owner: identity,
                    cleanupTreeIdentity: cleanupTreeIdentity
                )
            } catch {
                await refundCredit(charge: reservedCharge)
                updateActivePostAuthRecord(identity) { $0.credit = .refunded }
                throw error
            }
            let cancelledBeforeRoute = cancelledBeforeEnqueue.remove(identity) != nil
            if cancelledBeforeRoute || (transferTicket == nil && Task.isCancelled) {
                await refundCredit(charge: reservedCharge)
                let cleanupRetiredForDeadline = retireCleanupFileIdForDeadlineIfNeeded(cleanupKey, owner: identity)
                updateActivePostAuthRecord(identity) {
                    $0.caller = cleanupRetiredForDeadline ? .timedOut : .cancelled
                    $0.send = .neverSubmitted
                    $0.credit = .refunded
                    $0.cleanupTimeoutTask?.cancel()
                    $0.cleanupTimeoutTask = nil
                    $0.cleanupTimeoutIdentity = nil
                }
                reclaimActivePostAuthRequestRecordIfEligible(identity)
                await completeReadyOperationBarriers()
                if let cleanupKey, !cleanupRetiredForDeadline {
                    transitionCleanupLedger(cleanupKey, owner: identity, .abandonUnsent)
                }
                throw CancellationError()
            }
            updateActivePostAuthRecord(identity) {
                $0.credit = .prepared(maximumCharge: maximumCreditCharge, actualCharge: reservedCharge)
                $0.queuedRequestOwned = true
            }
            if let transferTicket {
                queuedPostAuthRequests.append(SMBQueuedPostAuthRequest(
                    identity: identity,
                    packet: preparedPacket,
                    command: header.command,
                    sessionId: header.sessionId,
                    treeId: header.treeId,
                    generation: generation,
                    responseLabel: responseLabel,
                    longPoll: longPoll,
                    requestTimeoutPolicy: requestTimeoutPolicy,
                    responseProtectionPolicy: responseProtectionPolicy,
                    cleanupKey: cleanupKey,
                    treeIdentity: treeIdentity,
                    cleanupTreeIdentity: cleanupTreeIdentity,
                    cleanupDeadlines: cleanupDeadlines,
                    creditCancellationToken: settledCancellationToken,
                    reservedCharge: reservedCharge,
                    completionTarget: .transfer(transferTicket),
                    sendKind: sendKind
                ))
                resumeSatisfiedTestingCountWaiters()
                SMBPerfLog.line(
                    "[wire] queued session=\(diagnosticSessionId) request=\(identity.requestSequence) " +
                        "command=\(header.command) label=\(responseLabel)"
                )
                startSenderLoopIfNeeded(generation: generation)
                return nil
            }
            return try await withCheckedThrowingContinuation { continuation in
                queuedPostAuthRequests.append(SMBQueuedPostAuthRequest(
                    identity: identity,
                    packet: preparedPacket,
                    command: header.command,
                    sessionId: header.sessionId,
                    treeId: header.treeId,
                    generation: generation,
                    responseLabel: responseLabel,
                    longPoll: longPoll,
                    requestTimeoutPolicy: requestTimeoutPolicy,
                    responseProtectionPolicy: responseProtectionPolicy,
                    cleanupKey: cleanupKey,
                    treeIdentity: treeIdentity,
                    cleanupTreeIdentity: cleanupTreeIdentity,
                    cleanupDeadlines: cleanupDeadlines,
                    creditCancellationToken: settledCancellationToken,
                    reservedCharge: reservedCharge,
                    completionTarget: .transaction(continuation),
                    sendKind: sendKind
                ))
                resumeSatisfiedTestingCountWaiters()
                SMBPerfLog.line(
                    "[wire] queued session=\(diagnosticSessionId) request=\(identity.requestSequence) " +
                        "command=\(header.command) label=\(responseLabel)"
                )
                startSenderLoopIfNeeded(generation: generation)
            }
        } catch {
            if cleanupKey != nil, let hook = cleanupFileCloseCatchHookForTesting {
                await hook(identity)
            }
            let cleanupRetiredForDeadline = retireCleanupFileIdForDeadlineIfNeeded(cleanupKey, owner: identity)
            let activeRecordForError = activePostAuthRequestRecords[identity]
            let propagatedError: Error
            if softExpiredCleanupOwners.contains(identity) || cleanupRetiredForDeadline {
                propagatedError = SMBTransportError.timedOut
            } else if activeRecordForError?.messageId == nil,
                      let refusal = activeRecordForError?.admissionRefusal {
                // A File refusal only applies to an owner that never committed. Its CLOSE may
                // have been abandoned and the request committed afterwards; from then on the
                // existing drain / terminal policy (and the caller's own error) applies.
                propagatedError = refusal.callerError
            } else if let refusal = activeRecordForError?.transferOwner?.admissionRefusal {
                propagatedError = refusal.callerError
            } else if let tree = activeRecordForError?.treeIdentity,
                      activeRecordForError?.cleanupTreeIdentity == nil,
                      case .some = treeLifecycle[tree] {
                let operation = responseLabel.hasSuffix(" response")
                    ? String(responseLabel.dropLast(" response".count))
                    : responseLabel
                propagatedError = SMBError.treeUnavailable(treeId: tree.treeId, operation: operation)
            } else {
                propagatedError = error
            }
            if activePostAuthRequestRecords[identity]?.messageId == nil,
               pendingMessageIdByIdentity[identity] == nil {
                let activeRecord = activePostAuthRequestRecords[identity]
                let isAwaitingLocalRetirementAck = activeRecord?.caller == .cancelled
                    && reservedCharge > 0
                    && activeRecord?.credit != .refunded
                updateActivePostAuthRecord(identity) {
                    if $0.caller == .pending {
                        if propagatedError is CancellationError {
                            $0.caller = cleanupRetiredForDeadline ? .timedOut : .cancelled
                        } else if propagatedError is SMBCodecError || propagatedError is SMBError {
                            $0.caller = .localRefusal
                        } else {
                            $0.caller = .transportError
                        }
                    }
                    if case .notStarted = $0.send { $0.send = .neverSubmitted }
                    $0.cleanupTimeoutTask?.cancel()
                    $0.cleanupTimeoutTask = nil
                    $0.cleanupTimeoutIdentity = nil
                    if reservedCharge == 0 {
                        if wireFailure != nil {
                            $0.credit = .discardedOnTerminal
                        } else if !$0.creditRefundPending,
                                  $0.creditCancellationToken?.hasClaimedOrAcceptedGrant != true {
                            $0.credit = .refunded
                        }
                    }
                }
                let hasOwnedWork = activePostAuthRequestRecords[identity].map {
                    $0.queuedRequestOwned
                        || $0.unselectedControlOwned
                        || $0.originalSendOwned
                        || $0.selectedCancelOwned
                } ?? false
                if !isAwaitingLocalRetirementAck, !hasOwnedWork {
                    reclaimActivePostAuthRequestRecordIfEligible(identity)
                }
            }
            cancelledBeforeEnqueue.remove(identity)
            if let cleanupKey, cleanupLedger[cleanupKey]?.state == .sending, !cleanupRetiredForDeadline {
                transitionCleanupLedger(cleanupKey, owner: identity, .abandonUnsent)
            }
            if cleanupKey != nil { softExpiredCleanupOwners.remove(identity) }
            cleanupCloseCreditWaitCatchHookForTesting?()
            await completeReadyOperationBarriers()
            throw propagatedError
        }
    }

    private func startSenderLoopIfNeeded(generation: UInt64) {
        guard senderLoopTask == nil,
              !queuedPostAuthRequests.isEmpty || !queuedControlSends.isEmpty else {
            return
        }
        let taskID = UUID()
        senderLoopTaskID = taskID
        senderWakeCountForTestingStorage += 1
        senderLoopStartCountForTestingStorage += 1
        SMBPerfLog.line(
            "[wire] sender_wake session=\(diagnosticSessionId) wakes=\(senderWakeCountForTestingStorage) " +
                "starts=\(senderLoopStartCountForTestingStorage)"
        )
        let task = Task(executorPreference: sessionExecutor) { [self] in
            sessionExecutor.recordExecutionContextForTesting(.senderTask)
            await runSenderLoop(taskID: taskID, generation: generation)
        }
        senderLoopTask = task
        activeSendTasks[taskID] = task
        resumeSatisfiedTestingCountWaiters()
    }

    private func failQueuedPostAuthRequest(_ item: SMBQueuedPostAuthRequest, error: Error) {
        switch item.completionTarget {
        case .transaction(let continuation):
            continuation.resume(throwing: error)
        case .transfer(let ticket):
            if let refusal = error as? SMBTransferAdmissionRefusal {
                refuseTransferRequestForAdmission(ticket, refusal: refusal)
            } else if isTreeUnavailable(error) {
                refuseTransferRequestForTree(ticket, error: error)
            } else {
                failTransferRequest(ticket, error: error)
            }
        }
    }

    private func isTreeUnavailable(_ error: Error) -> Bool {
        let underlyingError: Error
        if let refusal = error as? SMBTransferAdmissionRefusal {
            underlyingError = refusal.callerError
        } else {
            underlyingError = error
        }
        guard let error = underlyingError as? SMBError else { return false }
        if case .treeUnavailable = error { return true }
        return false
    }

    private func transferOperationName(for command: UInt16) -> String {
        switch command {
        case SMB2Commands.read: return "READ"
        case SMB2Commands.write: return "WRITE"
        case SMB2Commands.close: return "CLOSE"
        case SMB2Commands.flush: return "FLUSH"
        case SMB2Commands.lock: return "LOCK"
        case SMB2Commands.ioctl: return "IOCTL"
        case SMB2Commands.queryDirectory: return "QUERY_DIRECTORY"
        case SMB2Commands.changeNotify: return "CHANGE_NOTIFY"
        case SMB2Commands.setInfo: return "SET_INFO"
        case SMB2Commands.queryInfo: return "QUERY_INFO"
        default: return "SMB2 command \(command)"
        }
    }

    private func refuseTransferRequestForTree(_ ticket: SMBTransferTicket, error: Error) {
        guard let record = transferRecord(for: ticket),
              let treeIdentity = record.treeIdentity else { return }
        let operation = transferOperationName(for: record.command)
        let refusal: SMBTransferAdmissionRefusal
        if let existing = error as? SMBTransferAdmissionRefusal,
           existing.scope.matches(treeIdentity: record.treeIdentity, fileId: record.fileId) {
            refusal = existing
        } else {
            refusal = SMBTransferAdmissionRefusal(
                scope: .tree(treeIdentity),
                operation: operation,
                callerError: error
            )
        }
        refuseTransferRequestForAdmission(ticket, refusal: refusal)
    }

    private func refuseTransferRequestForAdmission(
        _ ticket: SMBTransferTicket,
        refusal: SMBTransferAdmissionRefusal
    ) {
        let now = sessionTime.now()
        if case .retirementDecision(_, let shouldStartPump) = transitionTransferRequest(
            ticket.transferIdentifier,
            .admissionRefusal(ticket, refusal, at: now)
        ), shouldStartPump {
            startTransferRetirementEffectPumpIfNeeded()
        }
        resumeSatisfiedTestingCountWaiters()
        if let state = readTransfers[ticket.transferIdentifier] {
            scheduleReadTransferDrainTimer(state)
            signalReadTransfer(state)
        } else if let state = writeTransfers[ticket.transferIdentifier] {
            scheduleWriteTransferDrainTimer(state)
            signalWriteTransfer(state)
        }
    }

    /// Runs once per CLOSE (never per READ/WRITE chunk) and scans the active records and Tree
    /// credit preparations. Both are bounded by in-flight requests (the credit window), so a
    /// FileId index was not added: it would be one more structure to keep in step with every
    /// record insert/reclaim on the chunk path. Revisit if CLOSE becomes frequent while many
    /// requests are in flight (e.g. a profile shows this scan in a directory-walk workload).
    private func beginFileCleanupIntent(
        _ fileKey: SMBFileIdLedgerKey,
        owner closingRequest: SMBRequestIdentity
    ) async {
        let callerError = SMBCodecError.invalidValue("SMB FileId is unresolved after CLOSE")
        var refusalRecords: [SMBSessionActiveRequestRecord] = []
        for record in activePostAuthRequestRecords.values {
            if record.identity == closingRequest { continue }
            if record.fileId != fileKey { continue }
            refusalRecords.append(record)
        }
        var reservationWaiterIdentities = Set<SMBRequestIdentity>()
        var transferPreparationIdentities = Set<SMBRequestIdentity>()
        var lateGrantRefunds: [(identity: SMBRequestIdentity, charge: UInt16)] = []
        var transferPreparationRefunds: [(identity: SMBRequestIdentity, transferIdentifier: UInt64, charge: UInt16)] = []
        var affectedTransferIdentifiers = Set<UInt64>()
        var shouldStartTransferRetirementPump = false
        let refusalTime = sessionTime.now()

        for record in refusalRecords {
            let operation = transferOperationName(for: record.command)
            let refusal = SMBTransferAdmissionRefusal(
                scope: .file(fileKey),
                operation: operation,
                callerError: callerError
            )
            if let transferOwner = record.transferOwner {
                affectedTransferIdentifiers.insert(transferOwner.handle.key.transferIdentifier)
                if let ticket = transferOwner.ticket {
                    if case .retirementDecision(_, let shouldStartPump) = transitionTransferRequest(
                        transferOwner.handle.key.transferIdentifier,
                        .admissionRefusal(ticket, refusal, at: refusalTime)
                    ), shouldStartPump {
                        shouldStartTransferRetirementPump = true
                    }
                } else {
                    if transferOwner.reservationPending {
                        transferPreparationIdentities.insert(record.identity)
                    }
                    _ = transitionTransferRequest(
                        transferOwner.handle.key.transferIdentifier,
                        .admissionRefusalPreparation(record.identity, refusal, at: refusalTime)
                    )
                }
            } else if record.messageId == nil {
                // Committed ordinary requests keep the existing drain / terminal policy.
                record.admissionRefusal = refusal
            }

            if record.creditCancellationToken != nil,
               record.transferOwner?.ticket == nil {
                reservationWaiterIdentities.insert(record.identity)
                if let lateGrant = record.creditCancellationToken?.cancel() {
                    if let transferOwner = record.transferOwner,
                       transferOwner.reservationPending {
                        transferPreparationRefunds.append((
                            record.identity,
                            transferOwner.handle.key.transferIdentifier,
                            lateGrant
                        ))
                    } else {
                        lateGrantRefunds.append((record.identity, lateGrant))
                    }
                }
            }
        }

        for (requestIdentity, preparation) in treeCreditPreparations {
            if preparation.treeIdentity != fileKey.treeIdentity { continue }
            guard let record = activePostAuthRequestRecords[requestIdentity],
                  record.fileId == fileKey else { continue }
            reservationWaiterIdentities.insert(requestIdentity)
            transferPreparationIdentities.insert(requestIdentity)
            if let lateGrant = preparation.cancellationToken.cancel() {
                if let transferIdentifier = record.transferOwner?.handle.key.transferIdentifier {
                    transferPreparationRefunds.append((requestIdentity, transferIdentifier, lateGrant))
                } else {
                    lateGrantRefunds.append((requestIdentity, lateGrant))
                }
            }
        }

        if !reservationWaiterIdentities.isEmpty {
            _ = await creditWindow.cancelWaiters(
                treeIdentity: fileKey.treeIdentity,
                requestIdentities: reservationWaiterIdentities,
                error: callerError
            )
        }

        let transferRefundIdentitySet = Set(transferPreparationRefunds.map(\.identity))
        for requestIdentity in transferPreparationIdentities
        where !transferRefundIdentitySet.contains(requestIdentity) {
            guard let transferIdentifier = activePostAuthRequestRecords[requestIdentity]?.transferOwner?.handle.key.transferIdentifier else {
                continue
            }
            _ = transitionTransferRequest(
                transferIdentifier,
                .preparationRetirementAcknowledged(requestIdentity, at: sessionTime.now())
            )
        }
        for refund in transferPreparationRefunds {
            transferRetirementRefundWorklist.append(
                SMBTransferRetirementRefundWork(
                    requestIdentity: refund.identity,
                    transferIdentifier: refund.transferIdentifier,
                    ticket: nil,
                    charge: refund.charge
                )
            )
            shouldStartTransferRetirementPump = true
        }

        for refund in lateGrantRefunds {
            await refundCredit(charge: refund.charge)
            if let record = activePostAuthRequestRecords[refund.identity], record.transferOwner == nil {
                record.credit = .refunded
                record.creditRefundPending = false
                reclaimActivePostAuthRequestRecordIfEligible(refund.identity)
            }
        }
        if shouldStartTransferRetirementPump {
            startTransferRetirementEffectPumpIfNeeded()
        }
        for transferIdentifier in affectedTransferIdentifiers {
            if let state = readTransfers[transferIdentifier] { signalReadTransfer(state) }
            if let state = writeTransfers[transferIdentifier] { signalWriteTransfer(state) }
        }
        await completeReadyOperationBarriers()
    }

    private func terminateTransferAdmissionFailure(_ ticket: SMBTransferTicket, error: Error) {
        failTransferRequest(ticket, error: error)
        failWire(error: error)
        beginSessionFaultTerminalization(cause: "post_auth_transfer_admission_failure", error: error)
    }

    /// Fault owners close synchronously, then hand the join to a distinct task so they never
    /// await a snapshot that can contain the reader/sender/send owner which found the fault.
    private func beginSessionFaultTerminalization(cause: String, error: Error) {
        terminateTransportWithoutJoin(cause: cause, diagnosticError: error)
        scheduleTerminalJoin(cause: cause, diagnosticError: error)
    }

    private func runSenderLoop(taskID: UUID, generation: UInt64) async {
        sessionExecutor.recordExecutionContextForTesting(.senderLoop)
        while isGenerationActive(generation) {
            if !queuedControlSends.isEmpty {
                let control = queuedControlSends.removeFirst()
                do {
                    try await sendQueuedControl(control)
                } catch {
                    handleCancelSendFailure(error, generation: generation)
                    break
                }
                await completeReadyOperationBarriers()
                continue
            }
            guard !queuedPostAuthRequests.isEmpty else { break }
            var item = queuedPostAuthRequests.removeFirst()
            resumeSatisfiedTestingCountWaiters()
            guard item.generation == generation,
                  let activeRecord = activePostAuthRequestRecords[item.identity],
                  activeRecord.caller == .pending,
                  case .notStarted = activeRecord.send else {
                continue
            }
            if case .transfer(let ticket) = item.completionTarget {
                _ = transitionTransferRequest(ticket.transferIdentifier, .selectedPrecommit(ticket))
            }

            // Synchronous on purpose: the stop check, MID allocation and send ownership stay in one
            // actor turn. Only the retired path suspends (credit refund), and it never commits.
            if retireStoppedTransferRequestBeforeCommit(item) {
                item.packet = nil
                if case .transfer(let ticket) = item.completionTarget {
                    _ = transitionTransferRequest(
                        ticket.transferIdentifier,
                        .selectedPrecommitReturned(ticket, at: sessionTime.now())
                    )
                    await completeReadyOperationBarriers()
                }
                continue
            }

            if let hook = senderPrecommitAdmissionHookForTesting {
                await hook(item.command)
            }

            if retireStoppedTransferRequestBeforeCommit(item) {
                item.packet = nil
                if case .transfer(let ticket) = item.completionTarget {
                    _ = transitionTransferRequest(
                        ticket.transferIdentifier,
                        .selectedPrecommitReturned(ticket, at: sessionTime.now())
                    )
                    await completeReadyOperationBarriers()
                }
                continue
            }
            guard activeRecord.caller == .pending,
                  case .notStarted = activeRecord.send,
                  var packet = item.packet else {
                item.packet = nil
                if case .transfer(let ticket) = item.completionTarget {
                    _ = transitionTransferRequest(
                        ticket.transferIdentifier,
                        .selectedPrecommitReturned(ticket, at: sessionTime.now())
                    )
                    await completeReadyOperationBarriers()
                }
                continue
            }

            var committedMessageId: UInt64?
            do {
#if DEBUG
                if let hook = postAuthPacketMutationHookForTesting {
                    packet = hook(item.command, packet)
                }
#endif
                // Scope and generation admission are repeated at the final actor turn before
                // MID allocation. A local refusal therefore cannot leave a sequence hole.
                guard item.command == activeRecord.command,
                      item.sessionId == activeRecord.sessionId,
                      item.treeId == activeRecord.treeId else {
                    throw SMBCodecError.invalidValue("post-auth request descriptor scope changed before commit")
                }
                if let registeredFileId = activeRecord.fileId {
                    guard let offset = Self.fileIdOffsetInRequest(command: activeRecord.command),
                          offset + 16 <= packet.count,
                          let treeIdentity = activeRecord.treeIdentity,
                          SMBFileIdLedgerKey(packet: packet, offset: offset, treeIdentity: treeIdentity) == registeredFileId else {
                        throw SMBCodecError.invalidValue("post-auth request FileId changed before commit")
                    }
                }
                if let deadlines = item.cleanupDeadlines, sessionTime.now() >= deadlines.softAt {
                    retireCleanupBeforeCommit(identity: item.identity, record: activeRecord)
                    throw SMBTransportError.timedOut
                }
                let isTransferAdmission: Bool
                if case .transfer = item.completionTarget {
                    isTransferAdmission = true
                } else {
                    isTransferAdmission = false
                }
                let admissionOperation = isTransferAdmission
                    ? transferOperationName(for: activeRecord.command)
                    : item.responseLabel
                try validateTreeAdmission(
                    treeId: item.treeId,
                    command: item.command,
                    operation: admissionOperation,
                    owner: item.identity,
                    cleanupTreeIdentity: item.cleanupTreeIdentity,
                    typedTransferRefusal: isTransferAdmission
                )
                try validateFileIdAdmission(
                    packet: packet,
                    command: activeRecord.command,
                    cleanupKey: activeRecord.cleanupKey,
                    treeIdentity: activeRecord.treeIdentity,
                    operation: admissionOperation,
                    typedTransferRefusal: isTransferAdmission
                )
                guard isGenerationActive(generation) else {
                    throw wireFailure ?? SMBTransportError.connectionClosed
                }
                guard activeRecord.caller == .pending,
                      case .notStarted = activeRecord.send else {
                    throw CancellationError()
                }
                let selectedMessageId = commitNextMessageId(charge: item.reservedCharge)
                committedMessageId = selectedMessageId
                if case .transfer(let ticket) = item.completionTarget {
                    item.packet = nil
                    _ = transitionTransferRequest(
                        ticket.transferIdentifier,
                        .wireCommitted(ticket, messageId: selectedMessageId, charge: item.reservedCharge)
                    )
                } else {
                    updateActivePostAuthRecord(item.identity) {
                        $0.send = .committed(messageId: selectedMessageId, charge: item.reservedCharge)
                        $0.credit = .committed(actualCharge: item.reservedCharge)
                        $0.wire = .waiting
                        $0.queuedRequestOwned = false
                        $0.originalSendOwned = true
                    }
                    activeRecord.messageId = selectedMessageId
                }
                Self.patchMessageId(&packet, to: selectedMessageId)
                item.packet = nil
                let pending = SMBPendingResponse(
                    requestIdentity: item.identity,
                    generation: generation,
                    label: item.responseLabel,
                    longPoll: activeRecord.longPoll,
                    requestTimeoutPolicy: activeRecord.requestTimeoutPolicy,
                    responseProtectionPolicy: activeRecord.responseProtectionPolicy,
                    expectedCommand: item.command,
                    expectedSessionId: item.sessionId,
                    expectedTreeId: item.treeId,
                    completionTarget: item.completionTarget,
                    sendTask: nil,
                    timeoutTask: nil,
                    timeoutIdentity: nil,
                    sendPhase: .sending,
                    cancellationRequested: false,
                    continuationResumed: false,
                    cleanupFileId: activeRecord.cleanupKey,
                    cleanupTreeIdentity: activeRecord.cleanupTreeIdentity,
                    cleanupDeadlines: activeRecord.cleanupDeadlines,
                    cleanupTimeoutTask: activeRecord.cleanupTimeoutTask,
                    cleanupTimeoutIdentity: activeRecord.cleanupTimeoutIdentity,
                    usesSenderLoop: true
                )
                pendingResponses[selectedMessageId] = pending
                SMBPerfLog.line(
                    "[wire] commit session=\(diagnosticSessionId) request=\(item.identity.requestSequence) " +
                        "message_id=\(selectedMessageId) charge=\(item.reservedCharge) " +
                        "command=\(item.command) label=\(item.responseLabel)"
                )
                startReaderIfNeeded(generation: generation)
                if failNextPostAuthFrameBuildForTestingStorage {
                    failNextPostAuthFrameBuildForTestingStorage = false
                    throw SMBCodecError.invalidValue("injected post-auth frame build failure")
                }

                switch item.sendKind {
                case .signed:
                    try await sendSigned(
                        packet,
                        messageId: selectedMessageId,
                        generation: generation,
                        preparedCreditCharge: item.reservedCharge,
                        creditRequestAlreadyApplied: true
                    )
                case .validateNegotiate(let encrypt):
                    try await sendValidateNegotiateSigned(
                        packet,
                        messageId: selectedMessageId,
                        encrypt: encrypt,
                        generation: generation,
                        preparedCreditCharge: item.reservedCharge,
                        creditRequestAlreadyApplied: true
                    )
                }
                senderFrameCountForTestingStorage += 1
                SMBPerfLog.line(
                    "[wire] sender_frame session=\(diagnosticSessionId) " +
                        "frames=\(senderFrameCountForTestingStorage) message_id=\(selectedMessageId)"
                )
                await sendDidSucceed(messageId: selectedMessageId, generation: generation)
                await completeReadyOperationBarriers()
                if case .transfer(let ticket) = item.completionTarget {
                    transferSendOwnerFinished(ticket)
                }
                resumeSatisfiedTestingCountWaiters()
            } catch {
                if let messageId = committedMessageId {
                    SMBPerfLog.line(
                        "[wire] send_failed session=\(diagnosticSessionId) message_id=\(messageId) " +
                            "error=\(Self.diagnosticError(error))"
                    )
                    failWire(error: error)
                    beginSessionFaultTerminalization(cause: "post_auth_send_failure", error: error)
                    break
                }
                let transferAdmissionRefusal = error as? SMBTransferAdmissionRefusal
                let callerError = transferAdmissionRefusal?.callerError ?? error
                let precommitCaller: SMBRequestCallerState
                if callerError is CancellationError {
                    precommitCaller = .cancelled
                } else if callerError is SMBCodecError || transferAdmissionRefusal != nil {
                    precommitCaller = .localRefusal
                } else {
                    precommitCaller = .transportError
                }
                if case .transfer(let ticket) = item.completionTarget {
                    _ = transitionTransferRequest(
                        ticket.transferIdentifier,
                        .precommitRejected(ticket, caller: precommitCaller)
                    )
                } else {
                    updateActivePostAuthRecord(item.identity) {
                        $0.caller = precommitCaller
                        $0.send = .neverSubmitted
                        $0.queuedRequestOwned = false
                        $0.cleanupTimeoutTask?.cancel()
                        $0.cleanupTimeoutTask = nil
                        $0.cleanupTimeoutIdentity = nil
                    }
                }
                item.packet = nil
                if case .transfer(let ticket) = item.completionTarget {
                    _ = transitionTransferRequest(
                        ticket.transferIdentifier,
                        .selectedPrecommitReturned(ticket, at: sessionTime.now())
                    )
                    await completeReadyOperationBarriers()
                }
                if let cleanupKey = item.cleanupKey {
                    transitionCleanupLedger(cleanupKey, owner: item.identity, .abandonUnsent)
                }
                let transferTicket: SMBTransferTicket?
                if case .transfer(let ticket) = item.completionTarget {
                    transferTicket = ticket
                } else {
                    transferTicket = nil
                }
                if let transferTicket {
                    if let transferAdmissionRefusal {
                        refuseTransferRequestForAdmission(transferTicket, refusal: transferAdmissionRefusal)
                    } else if isTreeUnavailable(error) {
                        refuseTransferRequestForTree(transferTicket, error: error)
                    } else {
                        terminateTransferAdmissionFailure(transferTicket, error: error)
                        await creditFailureTask?.value
                    }
                }
                if transferTicket == nil {
                    await refundCredit(charge: item.reservedCharge)
                    updateActivePostAuthRecord(item.identity) { $0.credit = .refunded }
                    failQueuedPostAuthRequest(item, error: error)
                }
                reclaimActivePostAuthRequestRecordIfEligible(item.identity)
                await completeReadyOperationBarriers()
                resumeSatisfiedTestingCountWaiters()
            }
        }
        if senderLoopTaskID == taskID {
            senderLoopTask = nil
            senderLoopTaskID = nil
            senderLoopExitCountForTestingStorage += 1
            SMBPerfLog.line(
                "[wire] sender_exit session=\(diagnosticSessionId) exits=\(senderLoopExitCountForTestingStorage)"
            )
            activeSendTasks.removeValue(forKey: taskID)
            resumeSatisfiedTestingCountWaiters()
            // A terminal transition or an enqueue racing with the idle edge can leave new
            // work visible after the loop releases its running flag. Recheck in this same
            // actor turn and start one replacement loop if needed.
            if isGenerationActive(generation) {
                startSenderLoopIfNeeded(generation: generation)
            }
        } else {
            activeSendTasks.removeValue(forKey: taskID)
        }
    }

    /// The transfer driver can stop while the sender loop is suspended in an earlier send.
    /// Recheck that actor-owned stop state at the final turn before allocating a MID.
    private func retireStoppedTransferRequestBeforeCommit(_ item: SMBQueuedPostAuthRequest) -> Bool {
        guard case .transfer(let ticket) = item.completionTarget else { return false }
        let readState = readTransfers[ticket.transferIdentifier]
        let writeState = writeTransfers[ticket.transferIdentifier]
        let isStopped: Bool
        if let readState {
            isStopped = readState.window.isStopped
        } else if let writeState {
            isStopped = writeState.window.isStopped
        } else {
            return false
        }
        guard isStopped else { return false }
        switch retireUnsentTransferRequest(ticket) {
        case .retiredLocally, .alreadyRetired:
            return true
        case .committedNeedsWireDrain:
            return false
        }
    }

    private func sendQueuedControl(_ control: SMBQueuedControlSend) async throws {
        guard control.generation == control.requestIdentity.generation,
              let messageId = messageId(for: control.requestIdentity),
              var pending = pendingResponses[messageId],
              pending.generation == control.generation,
              let activeRecord = activePostAuthRequestRecords[control.requestIdentity] else {
            return
        }
        guard activeRecord.wire != .finalAccepted, !pending.finalSeen else {
            let controlOwnerReleasedAt = sessionTime.now()
            pending.cancelQueued = false
            activeRecord.unselectedControlOwned = false
            pendingResponses[messageId] = pending
            completeOperationBarrierIfWireWorkIsComplete(for: control.requestIdentity)
            completeOrdinaryDrainIfReady(messageId: messageId, conditionCompletedAt: controlOwnerReleasedAt)
            return
        }
        pending.cancelQueued = false
        pending.cancelSendOwned = true
        activeRecord.unselectedControlOwned = false
        activeRecord.selectedCancelOwned = true
        pendingResponses[messageId] = pending
        let target: SMB2Cancel.Target
        if let asyncId = pending.asyncId {
            target = .async(messageId: messageId, asyncId: asyncId)
        } else {
            target = .sync(messageId: messageId)
        }
        guard try await sendCancelWithoutGate(target: target, generation: control.generation) else { return }
        guard isGenerationActive(control.generation) else { return }
        let cancelOwnerRecoveredAt = sessionTime.now()
        senderFrameCountForTestingStorage += 1
        SMBPerfLog.line(
            "[wire] sender_frame session=\(diagnosticSessionId) " +
                "frames=\(senderFrameCountForTestingStorage) cancel_target=\(messageId)"
        )
        guard isGenerationActive(control.generation),
              var current = pendingResponses[messageId],
              current.requestIdentity == control.requestIdentity,
              let currentRecord = activePostAuthRequestRecords[control.requestIdentity] else {
            return
        }
        if let deadline = currentRecord.wireDrainDeadline, cancelOwnerRecoveredAt >= deadline {
            current.wireDrainExpired = true
            currentRecord.wire = .sessionTerminal
            if let timerIdentity = currentRecord.wireDrainTimerIdentity {
                terminalWireDrainTimerIdentities.insert(timerIdentity)
            }
            pendingResponses[messageId] = current
            beginWireDrainTerminalization(
                timerIdentity: currentRecord.wireDrainTimerIdentity,
                cause: "wire_drain_cancel_owner_after_deadline",
                error: SMBTransportError.timedOut
            )
            return
        }
        current.cancelSendOwned = false
        currentRecord.selectedCancelOwned = false
        pendingResponses[messageId] = current
        completeOperationBarrierIfWireWorkIsComplete(for: control.requestIdentity)
        completeOrdinaryDrainIfReady(messageId: messageId, conditionCompletedAt: cancelOwnerRecoveredAt)
    }

    private func cancelPostAuthRequest(identity: SMBRequestIdentity) async {
        guard activePostAuthRequestRecords[identity] != nil else { return }
        if let index = queuedPostAuthRequests.firstIndex(where: { $0.identity == identity }) {
            let item = queuedPostAuthRequests.remove(at: index)
            resumeSatisfiedTestingCountWaiters()
            cancelledBeforeEnqueue.remove(identity)
            updateActivePostAuthRecord(identity) {
                $0.caller = .cancelled
                $0.send = .neverSubmitted
                $0.queuedRequestOwned = false
            }
            let transferTicket: SMBTransferTicket?
            switch item.completionTarget {
            case .transaction(let continuation):
                transferTicket = nil
                continuation.resume(throwing: CancellationError())
            case .transfer(let ticket):
                transferTicket = ticket
                failTransferRequest(ticket, error: CancellationError())
                failWire(error: CancellationError())
                beginSessionFaultTerminalization(
                    cause: "post_auth_transfer_cancel_before_send",
                    error: CancellationError()
                )
                await creditFailureTask?.value
            }
            if let cleanupKey = item.cleanupKey {
                transitionCleanupLedger(cleanupKey, owner: item.identity, .abandonUnsent)
            }
            await refundCredit(charge: item.reservedCharge)
            if transferTicket == nil {
                updateActivePostAuthRecord(identity) { $0.credit = .refunded }
                reclaimActivePostAuthRequestRecordIfEligible(identity)
            } else {
                completeOperationBarrierIfWireWorkIsComplete(for: identity)
            }
            await completeReadyOperationBarriers()
            return
        }
        guard let messageId = messageId(for: identity),
              var pending = pendingResponses[messageId] else {
            updateActivePostAuthRecord(identity) { $0.caller = .cancelled }
            cancelledBeforeEnqueue.insert(identity)
            return
        }
        guard pending.usesSenderLoop,
              pending.generation == identity.generation,
              let activeRecord = activePostAuthRequestRecords[identity] else { return }
        guard !pending.continuationResumed, activeRecord.caller == .pending else { return }
        pending.cancellationRequested = true
        activeRecord.caller = .cancelled
        pending.timeoutTask?.cancel()
        pending.timeoutTask = nil
        pending.timeoutIdentity = nil
        pending.continuationResumed = true
        resolvePendingCompletion(pending.completionTarget, with: .failure(CancellationError()))
        let cancelAt = sessionTime.now()
        if activeRecord.wireDrainDeadline == nil {
            let graceDeadline = cancelAt.advanced(by: wireDrainGrace)
            let deadline: ContinuousClock.Instant
            if let operationDeadline = activeRecord.operationDeadline {
                deadline = min(graceDeadline, operationDeadline)
            } else {
                deadline = graceDeadline
            }
            let timerIdentity = UUID()
            pending.wireDrainDeadline = deadline
            pending.wireDrainIdentity = timerIdentity
            activeRecord.wireDrainDeadline = deadline
            activeRecord.wireDrainTimerIdentity = timerIdentity
            let timerTask = startWireDrainTimer(
                requestIdentity: identity,
                messageId: messageId,
                generation: identity.generation,
                timerIdentity: timerIdentity,
                deadline: deadline
            )
            pending.wireDrainTask = timerTask
            activeRecord.wireDrainTask = timerTask
        }
        pendingResponses[messageId] = pending
        if ordinaryCancellationTombstoneCount > Self.maxCancellationTombstones {
            beginSessionFaultTerminalization(
                cause: "cancel_tombstone_limit",
                error: SMBCodecError.invalidValue("SMB cancelled request tombstone limit exceeded")
            )
            return
        }
        if activeRecord.wire != .finalAccepted, !pending.finalSeen, !activeRecord.unselectedControlOwned {
            pending.cancelQueued = true
            activeRecord.unselectedControlOwned = true
            queuedControlSends.append(SMBQueuedControlSend(
                requestIdentity: identity,
                generation: identity.generation
            ))
        }
        pendingResponses[messageId] = pending
        startSenderLoopIfNeeded(generation: identity.generation)
        completeOrdinaryDrainIfReady(messageId: messageId, conditionCompletedAt: cancelAt)
        await completeReadyOperationBarriers()
    }

    private func startWireDrainTimer(
        requestIdentity: SMBRequestIdentity,
        messageId: UInt64,
        generation: UInt64,
        timerIdentity: UUID,
        deadline: ContinuousClock.Instant
    ) -> Task<Void, Never> {
        let delay = max(.zero, sessionTime.now().duration(to: deadline))
        let sleep = sessionTime.sleep
        let executor = sessionExecutor
        return Task(executorPreference: executor) { [weak self] in
            do {
                try await sleep(delay)
            } catch {
                return
            }
            executor.recordExecutionContextForTesting(.wireDrainTimerWake)
            await self?.wireDrainDeadlineDidFire(
                requestIdentity: requestIdentity,
                messageId: messageId,
                generation: generation,
                timerIdentity: timerIdentity
            )
        }
    }

    private func wireDrainDeadlineDidFire(
        requestIdentity: SMBRequestIdentity,
        messageId: UInt64,
        generation: UInt64,
        timerIdentity: UUID
    ) {
        guard isGenerationActive(generation),
              var pending = pendingResponses[messageId],
              pending.requestIdentity == requestIdentity,
              pending.generation == generation,
              let activeRecord = activePostAuthRequestRecords[requestIdentity],
              activeRecord.wireDrainTimerIdentity == timerIdentity,
              let deadline = activeRecord.wireDrainDeadline else {
            return
        }
        let now = sessionTime.now()
        if now < deadline {
            let timerTask = startWireDrainTimer(
                requestIdentity: requestIdentity,
                messageId: messageId,
                generation: generation,
                timerIdentity: timerIdentity,
                deadline: deadline
            )
            pending.wireDrainTask = timerTask
            activeRecord.wireDrainTask = timerTask
            pendingResponses[messageId] = pending
            return
        }
        pending.wireDrainExpired = true
        activeRecord.wire = .sessionTerminal
        terminalWireDrainTimerIdentities.insert(timerIdentity)
        pendingResponses[messageId] = pending
        beginWireDrainTerminalization(
            timerIdentity: timerIdentity,
            cause: "wire_drain_deadline",
            error: SMBTransportError.timedOut
        )
    }

    private func completeOrdinaryDrainIfReady(
        messageId: UInt64,
        conditionCompletedAt: ContinuousClock.Instant
    ) {
        // Most requests reach this check once after send completion, before their final
        // response exists. Inspect that flag before copying the large pending value.
        guard pendingResponses[messageId]?.finalSeen == true else { return }
        guard var pending = pendingResponses[messageId],
              pending.usesSenderLoop,
              pending.finalSeen,
              pending.sendPhase == .sent,
              !pending.cancelQueued,
              !pending.cancelSendOwned,
              let activeRecord = activePostAuthRequestRecords[pending.requestIdentity],
              activeRecord.wire == .finalAccepted,
              activeRecord.send == .fullySent,
              !activeRecord.unselectedControlOwned,
              !activeRecord.originalSendOwned,
              !activeRecord.selectedCancelOwned else {
            return
        }
        if let deadline = activeRecord.wireDrainDeadline {
            guard conditionCompletedAt < deadline else {
                pending.wireDrainExpired = true
                activeRecord.wire = .sessionTerminal
                if let timerIdentity = activeRecord.wireDrainTimerIdentity {
                    terminalWireDrainTimerIdentities.insert(timerIdentity)
                }
                pendingResponses[messageId] = pending
                beginWireDrainTerminalization(
                    timerIdentity: activeRecord.wireDrainTimerIdentity,
                    cause: "wire_drain_owner_after_deadline",
                    error: SMBTransportError.timedOut
                )
                return
            }
            pending.wireDrainCompleted = true
            activeRecord.wireDrainTask?.cancel()
            activeRecord.wireDrainTask = nil
            activeRecord.wireDrainTimerIdentity = nil
            activeRecord.wireDrainDeadline = nil
            pending.wireDrainTask?.cancel()
            pending.wireDrainTask = nil
            pending.wireDrainIdentity = nil
            pending.wireDrainDeadline = nil
        }
        pendingResponses[messageId] = pending
        if let frame = pending.acceptedFinalFrame,
           let status = pending.acceptedFinalStatus {
            let deferReadPayloadDecode: Bool
            if case .transfer(let ticket) = pending.completionTarget,
               readTransfers[ticket.transferIdentifier] != nil {
                deferReadPayloadDecode = true
            } else {
                deferReadPayloadDecode = false
            }
            finishAcceptedFinal(
                messageId: messageId,
                frame: frame,
                status: status,
                deferReadPayloadDecode: deferReadPayloadDecode,
                prevalidatedReadPayloadLength: pending.earlyReadPayloadLength,
                prevalidatedWriteResult: pending.earlyWriteResult
            )
            if !hasReaderEligibleResponseOutstanding {
                makeReaderDormantIfIdle(generation: pending.generation)
            }
        }
    }

    private func finishWireDrainTerminalization(timerTask: Task<Void, Never>?, timerIdentity: UUID?) {
        timerTask?.cancel()
        if let timerIdentity { terminalWireDrainTimerIdentities.remove(timerIdentity) }
        wireDrainTerminalizationCountForTestingStorage += 1
        resumeSatisfiedTestingCountWaiters()
    }

    private func beginWireDrainTerminalization(timerIdentity: UUID?, cause: String, error: Error) {
        let timerTask = timerIdentity.flatMap { identity in
            activePostAuthRequestRecords.values.first(where: { $0.wireDrainTimerIdentity == identity })?.wireDrainTask
        }
        if let timerIdentity,
           let identity = activePostAuthRequestRecords.first(where: { $0.value.wireDrainTimerIdentity == timerIdentity })?.key {
            updateActivePostAuthRecord(identity) { $0.wire = .sessionTerminal }
        }
        terminateTransportWithoutJoin(cause: cause, diagnosticError: error)
        scheduleTerminalJoin(cause: cause, diagnosticError: error) { [self] in
            await finishWireDrainTerminalization(timerTask: timerTask, timerIdentity: timerIdentity)
        }
    }

    private static func patchMessageId(_ packet: inout [UInt8], to messageId: UInt64) {
        guard packet.count >= SMB2Header.encodedSize else { return }
        for byteIndex in 0..<MemoryLayout<UInt64>.size {
            packet[24 + byteIndex] = UInt8(truncatingIfNeeded: messageId >> (byteIndex * 8))
        }
    }

    private func makeRequestIdentity(generation: UInt64) -> SMBRequestIdentity? {
        guard nextRequestSequence < UInt64.max else { return nil }
        nextRequestSequence += 1
        return SMBRequestIdentity(
            sessionInstance: sessionInstanceIdentity,
            generation: generation,
            requestSequence: nextRequestSequence
        )
    }

    private func registerTreeIdentity(treeId: UInt32) -> SMBTreeIdentity {
        nextTreeIncarnationSequence &+= 1
        let identity = SMBTreeIdentity(
            sessionInstance: sessionInstanceIdentity,
            generation: Self.initialWireGeneration,
            treeId: treeId,
            incarnationSequence: nextTreeIncarnationSequence
        )
        treeIdentityByTreeId[treeId] = identity
        return identity
    }

    func treeIdentity(treeId: UInt32) -> SMBTreeIdentity? {
        treeIdentityByTreeId[treeId]
    }

    func ensureTreeIdentity(treeId: UInt32) -> SMBTreeIdentity? {
        if let identity = treeIdentityByTreeId[treeId] { return identity }
        guard isGenerationActive(Self.initialWireGeneration) else { return nil }
        return registerTreeIdentity(treeId: treeId)
    }

    func registerFacade(
        owner: SMBFacadeOwner,
        parent: SMBFacadeOwner? = nil
    ) async {
        await operationLeaseHarness.registerFacade(owner, parent: parent, sessionExecutor: sessionExecutor)
    }

    func retireFacade(owner: SMBFacadeOwner) async {
        await operationLeaseHarness.retireFacade(owner)
    }

    func operationLifecycleRecordCountsForTesting() async -> (
        facades: Int,
        leases: Int,
        barriers: Int,
        closeWorkers: Int,
        activeTrees: Int,
        parentRecords: Int,
        executorRecords: Int,
        retiredFacades: Int
    ) {
        let harness = await operationLeaseHarness.recordCountsForTesting()
        return (
            harness.facades,
            harness.leases,
            harness.barriers,
            harness.closeWorkers,
            treeIdentityByTreeId.count,
            harness.parentRecords,
            harness.executorRecords,
            harness.retiredFacades
        )
    }

    func setOperationBarrierEvaluationHookForTesting(
        _ hook: @escaping @Sendable (SMBFacadeOwner, Bool) async -> Void
    ) async {
        await operationLeaseHarness.setBarrierEvaluationHookForTesting(hook)
    }

    private func beginTreeRequestBarrier(
        _ requestIdentity: SMBRequestIdentity,
        tree: SMBTreeIdentity,
        owner: SMBFacadeOwner,
        kind: SMBOperationBarrierKind,
        requiresPendingResponse: Bool
    ) async {
        guard operationBarrierByRequest[requestIdentity] == nil else { return }
        let receipt = await operationLeaseHarness.beginBarrier(owner: owner, kind: kind)
        let stillOwned: Bool
        if requiresPendingResponse {
            let messageId = activePostAuthRequestRecords[requestIdentity]?.messageId
                ?? pendingMessageIdByIdentity[requestIdentity]
            if let messageId, let pending = pendingResponses[messageId] {
                if let record = activePostAuthRequestRecords[requestIdentity] {
                    stillOwned = record.treeIdentity == tree
                        && pending.requestIdentity == requestIdentity
                        && pending.expectedTreeId == tree.treeId
                        && pending.cleanupTreeIdentity == nil
                } else {
                    stillOwned = false
                }
            } else {
                stillOwned = false
            }
        } else if let preparation = treeCreditPreparations[requestIdentity],
                  preparation.treeIdentity == tree {
            stillOwned = true
        } else if let record = activePostAuthRequestRecords[requestIdentity],
                  record.treeIdentity == tree,
                  record.cleanupTreeIdentity == nil {
            switch record.send {
            case .notStarted:
                stillOwned = true
            case .neverSubmitted:
                let creditSettled = record.credit == .refunded || record.credit == .discardedOnTerminal
                let hasOwnedWork = record.queuedRequestOwned
                    || record.unselectedControlOwned
                    || record.originalSendOwned
                    || record.selectedCancelOwned
                stillOwned = !creditSettled || hasOwnedWork
            case .committed, .fullySent:
                stillOwned = record.outstandingCreditGrantAcknowledgements > 0
            case .failed:
                stillOwned = false
            }
        } else {
            stillOwned = false
        }
        guard stillOwned, operationBarrierByRequest[requestIdentity] == nil else {
            await operationLeaseHarness.completeBarrier(receipt)
            return
        }
        operationBarrierByRequest[requestIdentity] = receipt
    }

    private func completeOperationBarrierIfWireWorkIsComplete(
        for requestIdentity: SMBRequestIdentity,
        progress: SMBOperationBarrierProgress = .stateChanged
    ) {
        guard operationBarrierByRequest[requestIdentity] != nil else { return }
        let workIsComplete: Bool
        if case .terminalJoinCompleted = progress {
            workIsComplete = true
        } else if let record = activePostAuthRequestRecords[requestIdentity] {
            guard record.outstandingCreditGrantAcknowledgements == 0,
                  !record.creditRefundPending,
                  record.transferOwner?.retirementReceipt?.isComplete != false,
                  !record.queuedRequestOwned,
                  !record.unselectedControlOwned,
                  !record.originalSendOwned,
                  !record.selectedCancelOwned,
                  treeCreditPreparations[requestIdentity] == nil,
                  pendingMessageIdByIdentity[requestIdentity] == nil else {
                return
            }
            switch record.send {
            case .neverSubmitted:
                workIsComplete = record.caller != .pending
                    && record.messageId == nil
                    && (record.credit == .refunded || record.credit == .notApplicable)
            case .fullySent:
                workIsComplete = record.wire == .finalAccepted
                    && record.originalSendOwnerRecoveredAt != nil
                    && (record.cleanupDeadlines == nil || record.fullSendCompletedAt != nil)
                    && record.wireDrainDeadline == nil
                    && record.wireDrainTimerIdentity == nil
            case .notStarted, .committed, .failed:
                workIsComplete = false
            }
        } else if case .precommitRetirementSettled = progress {
            workIsComplete = treeCreditPreparations[requestIdentity] == nil
                && pendingMessageIdByIdentity[requestIdentity] == nil
        } else {
            workIsComplete = false
        }
        guard workIsComplete,
              let receipt = operationBarrierByRequest.removeValue(forKey: requestIdentity) else {
            return
        }
        completedOperationBarriers.append(receipt)
    }

    private func completeReadyOperationBarriers() async {
        guard !completedOperationBarriers.isEmpty else { return }
        let receipts = completedOperationBarriers
        completedOperationBarriers.removeAll(keepingCapacity: true)
        for receipt in receipts {
            await operationLeaseHarness.completeBarrier(receipt)
        }
    }

    func acquireOperationLease(
        owner: SMBFacadeOwner,
        tree: SMBTreeIdentity?
    ) async -> SMBOperationLease? {
        if let tree, case .some = treeLifecycle[tree] { return nil }
        let sessionIdentity = SMBSessionIncarnationIdentity(
            sessionInstance: sessionInstanceIdentity,
            generation: Self.initialWireGeneration
        )
        return await operationLeaseHarness.acquire(owner: owner, session: sessionIdentity, tree: tree)
    }

    func releaseOperationLease(_ lease: SMBOperationLease) async {
        await operationLeaseHarness.release(lease)
    }

    func closeFacade(
        owner: SMBFacadeOwner,
        joinEvenInsideLease: Bool = false,
        sessionCloseBarrierDeadline: Bool = false,
        cleanup: @escaping @Sendable () async -> SMBOperationCloseOutcome
    ) async -> SMBOperationCloseDisposition {
        let timeoutTask: Task<Void, Never>?
        var isWaitingForBarrier = false
        if sessionCloseBarrierDeadline {
            await operationLeaseHarness.stopAdmission(owner)
            isWaitingForBarrier = await operationLeaseHarness.hasBlockedWork(owner: owner)
        }
        if isWaitingForBarrier {
            let deadline = sessionTime.now().advanced(by: cleanupTimeout)
            let sleeper = cleanupTimeoutSleeper
            let time = sessionTime
            let harness = operationLeaseHarness
            let executor = sessionExecutor
            timeoutTask = Task.detached(executorPreference: executor) {
                while !Task.isCancelled {
                    let now = time.now()
                    if now >= deadline {
                        await harness.expireClose(owner)
                        return
                    }
                    do {
                        try await sleeper(now.duration(to: deadline))
                    } catch {
                        if !Task.isCancelled {
                            await harness.expireClose(owner)
                        }
                        return
                    }
                }
            }
        } else {
            timeoutTask = nil
        }
        let disposition = await operationLeaseHarness.close(
            owner: owner,
            joinEvenInsideLease: joinEvenInsideLease,
            cleanup: cleanup
        )
        timeoutTask?.cancel()
        await timeoutTask?.value
        return disposition
    }

    private func transitionTreeLifecycle(
        _ tree: SMBTreeIdentity,
        owner: SMBRequestIdentity,
        event: SMBTreeLifecycleEvent
    ) -> SMBTreeLifecycleState? {
        let current = treeLifecycle[tree]
        if let current, current.owner != owner { return current.state }
        let next: SMBTreeLifecycleState
        switch event {
        case .beginQuarantine:
            guard current == nil else { return current?.state }
            next = .quarantined
        case .retire:
            guard current != nil else { return nil }
            next = .retired
        case .retireUnknown:
            guard current != nil else { return nil }
            next = .retiredUnknown
        case .forgetRetired:
            guard let current, current.state == .retired else { return current?.state }
            treeLifecycle.removeValue(forKey: tree)
            if treeIdentityByTreeId[tree.treeId] == tree {
                treeIdentityByTreeId.removeValue(forKey: tree.treeId)
            }
            return nil
        }
        treeLifecycle[tree] = (owner, next)
        return next
    }

    private func transitionTreeCleanupLedger(
        _ tree: SMBTreeIdentity,
        owner: SMBRequestIdentity,
        event: SMBCleanupLedgerTransition
    ) -> SMBCleanupAttemptState? {
        let currentEntry = treeCleanupLedger[tree]
        if let currentEntry, currentEntry.owner != owner { return currentEntry.state }
        let current = currentEntry?.state
        let next: SMBCleanupAttemptState?
        switch event {
        case .beginAttempt:
            next = current ?? .sending
        case .retireUnsentForDeadline:
            if case .some(.sending) = current { next = .retiredUnknown } else { next = current }
        case .abandonUnsent:
            if case .some(.sending) = current { next = nil } else { next = current }
        case .beginDrain(let messageId):
            if case .some(.sending) = current { next = .draining(messageId) } else { next = current }
        case .finalResponse(let messageId, let succeeded):
            switch current {
            case .some(.sending): next = succeeded ? nil : .retiredUnknown
            case .some(.draining(let currentMessageId)) where currentMessageId == messageId:
                next = succeeded ? nil : .retiredUnknown
            case .some(.retiredUnknown): next = succeeded ? nil : current
            case .some(.draining), .none: next = current
            }
        case .treeDisconnected:
            next = current
        case .terminal:
            next = nil
        }
        if next != current {
            if let next {
                treeCleanupLedger[tree] = SMBCleanupLedgerEntry(owner: owner, state: next)
            } else {
                treeCleanupLedger.removeValue(forKey: tree)
            }
        }
        return treeCleanupLedger[tree]?.state
    }

    private func updateActivePostAuthRecord(
        _ identity: SMBRequestIdentity,
        _ update: (inout SMBSessionActiveRequestRecord) -> Void
    ) {
        guard var record = activePostAuthRequestRecords[identity],
              record.transferOwner == nil else { return }
        update(&record)
    }

    private func messageId(for identity: SMBRequestIdentity) -> UInt64? {
        activePostAuthRequestRecords[identity]?.messageId ?? pendingMessageIdByIdentity[identity]
    }

    private func storePendingResponse(messageId: UInt64, pending: SMBPendingResponse) {
        pendingMessageIdByIdentity[pending.requestIdentity] = messageId
        pendingResponses[messageId] = pending
    }

    private func normalizeActiveRequestRecordAtTerminalJoin(_ record: SMBSessionActiveRequestRecord) {
        if record.caller == .pending {
            record.caller = wireFailure is CancellationError ? .cancelled : .transportError
        }
        switch record.send {
        case .notStarted:
            record.send = .neverSubmitted
        case .committed:
            record.send = .failed
        case .neverSubmitted, .fullySent, .failed:
            break
        }
        record.wire = .sessionTerminal
        record.credit = .discardedOnTerminal
        record.creditRefundPending = false
        record.queuedRequestOwned = false
        record.unselectedControlOwned = false
        record.originalSendOwned = false
        record.selectedCancelOwned = false
        record.outstandingCreditGrantAcknowledgements = 0
        record.cleanupTimeoutTask = nil
        record.cleanupTimeoutIdentity = nil
        record.wireDrainDeadline = nil
        record.wireDrainTask = nil
        record.wireDrainTimerIdentity = nil
        record.creditCancellationToken = nil
        treeCreditPreparations.removeValue(forKey: record.identity)
    }

    @discardableResult
    private func removePendingResponse(messageId: UInt64) -> SMBPendingResponse? {
        guard let pending = pendingResponses.removeValue(forKey: messageId) else { return nil }
        pendingMessageIdByIdentity.removeValue(forKey: pending.requestIdentity)
        queuedControlSends.removeAll { $0.requestIdentity == pending.requestIdentity }
        reclaimActivePostAuthRequestRecordIfEligible(pending.requestIdentity)
        resumeCancelledRequestDrainWaiters()
        return pending
    }

    private func reclaimActivePostAuthRequestRecordIfEligible(_ identity: SMBRequestIdentity) {
        guard let record = activePostAuthRequestRecords[identity] else { return }
        guard
              record.caller != .pending,
              !record.creditRefundPending,
              !record.queuedRequestOwned,
              !record.unselectedControlOwned,
              !record.originalSendOwned,
              !record.selectedCancelOwned,
              record.cleanupTimeoutTask == nil,
              record.cleanupTimeoutIdentity == nil,
              record.wireDrainDeadline == nil,
              record.wireDrainTask == nil,
              record.wireDrainTimerIdentity == nil,
              treeCreditPreparations[identity] == nil,
              pendingMessageIdByIdentity[identity] == nil else {
            return
        }

        if let owner = record.transferOwner {
            let deliveryUnresolved: Bool
            switch owner.deliveryState {
            case .pending, .active: deliveryUnresolved = true
            case .delivered, .failed, .discarded, .notApplicable: deliveryUnresolved = false
            }
            guard SMBTransferRecordReclamation.isReady(
                hasExternalOwner: owner.hasExternalOwner,
                reservationPending: owner.reservationPending,
                slotReleased: owner.slotReleased,
                deliveryUnresolved: deliveryUnresolved,
                retirementReceiptComplete: owner.retirementReceipt.map(\.isComplete) ?? true,
                outstandingCreditGrantAcknowledgements: record.outstandingCreditGrantAcknowledgements
            ) else {
                return
            }
        } else if record.outstandingCreditGrantAcknowledgements > 0 {
            return
        }

        if let messageId = record.messageId,
           pendingResponses[messageId]?.requestIdentity == identity {
            return
        }

        switch record.send {
        case .neverSubmitted:
            guard record.messageId == nil else { return }
            switch record.wire {
            case .notApplicable, .sessionTerminal: break
            case .waiting, .statusPending, .finalAccepted: return
            }
            switch record.credit {
            case .notApplicable, .refunded, .discardedOnTerminal: break
            case .waiting, .reserved, .prepared, .committed: return
            }
        case .fullySent:
            guard record.messageId != nil else { return }
            switch record.wire {
            case .finalAccepted, .sessionTerminal: break
            case .notApplicable, .waiting, .statusPending: return
            }
            switch record.credit {
            case .committed, .refunded, .discardedOnTerminal: break
            case .notApplicable, .waiting, .reserved, .prepared: return
            }
        case .failed:
            guard record.wire == .sessionTerminal else { return }
            switch record.credit {
            case .notApplicable, .refunded, .discardedOnTerminal: break
            case .waiting, .reserved, .prepared, .committed: return
            }
        case .notStarted, .committed:
            return
        }

        completeOperationBarrierIfWireWorkIsComplete(for: identity)
        guard operationBarrierByRequest[identity] == nil else { return }
        guard activePostAuthRequestRecords.removeValue(forKey: identity) != nil else { return }
        if !requestReclaimWaiters.isEmpty, let waiters = requestReclaimWaiters.removeValue(forKey: identity) {
            for waiter in waiters { waiter.resume() }
        }
        if let owner = record.transferOwner {
            owner.window.reclaimEpochOwner()
            signalTransferWindowOwnerChange(owner.handle.key.transferIdentifier)
        }
        if let messageId = record.messageId {
            activePostAuthRequestRecordReapedHookForTesting?(messageId)
        }
    }

    private func acknowledgeFinalCreditGrant(for effect: SMBValidatedResponseEffect) {
        guard effect.credits != nil,
              case .final = effect.kind,
              let identity = effect.requestIdentity,
              let record = activePostAuthRequestRecords[identity],
              record.outstandingCreditGrantAcknowledgements > 0 else {
            return
        }
        if let owner = record.transferOwner, let ticket = owner.ticket {
            _ = transitionTransferRequest(
                owner.handle.key.transferIdentifier,
                .finalCreditGrantAcknowledged(ticket)
            )
        } else {
            record.outstandingCreditGrantAcknowledgements -= 1
            reclaimActivePostAuthRequestRecordIfEligible(identity)
        }
        finalCreditGrantAcknowledgedHookForTesting?()
        sessionExecutor.recordExecutionContextForTesting(.creditGrantAcknowledgement)
    }

    func drainCancelledRequestsBeforeDisconnect() async -> Bool {
        let hasCancelledRequests = pendingResponses.values.contains(where: {
            $0.usesSenderLoop && $0.cancellationRequested
        })
        guard hasCancelledRequests else {
            guard readerLifecycle.isTerminal else { return true }
            await closeTransportAndWait(cause: "client_close_terminal_drain")
            return false
        }

        let drained: Bool
        do {
            try await waitForCancelledRequestsToDrain()
            drained = true
        } catch {
            drained = false
        }
        guard readerLifecycle.isTerminal else { return drained }
        await closeTransportAndWait(cause: "client_close_terminal_drain")
        return false
    }

    private func waitForCancelledRequestsToDrain() async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard pendingResponses.values.contains(where: { $0.usesSenderLoop && $0.cancellationRequested }) else {
                    continuation.resume()
                    return
                }
                cancelledRequestDrainWaiters.append(SMBCancelledRequestDrainWaiter(
                    id: waiterID,
                    continuation: continuation
                ))
                resumeSatisfiedTestingCountWaiters()
            }
        } onCancel: {
            Task(executorPreference: sessionExecutor) { await self.cancelCancelledRequestDrainWaiter(waiterID) }
        }
    }

    private func resumeCancelledRequestDrainWaiters() {
        var remaining: [SMBCancelledRequestDrainWaiter] = []
        var ready: [CheckedContinuation<Void, Error>] = []
        for waiter in cancelledRequestDrainWaiters {
            let stillPending = pendingResponses.values.contains { $0.usesSenderLoop && $0.cancellationRequested }
            if stillPending {
                remaining.append(waiter)
            } else {
                ready.append(waiter.continuation)
            }
        }
        cancelledRequestDrainWaiters = remaining
        if !ready.isEmpty {
            resumeSatisfiedTestingCountWaiters()
        }
        ready.forEach { $0.resume() }
    }

    private func cancelCancelledRequestDrainWaiter(_ id: UUID) {
        guard let index = cancelledRequestDrainWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = cancelledRequestDrainWaiters.remove(at: index)
        resumeSatisfiedTestingCountWaiters()
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func performDemuxSend(
        packet: [UInt8],
        messageId: UInt64,
        generation: UInt64,
        diagnosticSessionId: String,
        send: @escaping SMBWireSendClosure
    ) async {
        do {
            try await Self.sendAndLog(
                packet: packet,
                messageId: messageId,
                diagnosticSessionId: diagnosticSessionId,
                send: { packet, messageId in
                    try await send(packet, messageId, nil)
                }
            )
            await sendDidSucceed(messageId: messageId, generation: generation)
        } catch {
            SMBPerfLog.line("[wire] send_failed session=\(diagnosticSessionId) message_id=\(messageId) error=\(Self.diagnosticError(error))")
            let isCancellation = error is CancellationError
            let isTransferSend = pendingResponses[messageId].map { pending in
                if case .transfer = pending.completionTarget { return true }
                return false
            } ?? false
            let responseError: Error = isCancellation
                ? error
                : (wireFailure ?? SMBTransportError.connectionClosed)
            // Every failure after continuation registration terminates this transaction,
            // even when an earlier close made the terminal transition a no-op.
            failPendingResponse(messageId: messageId, error: responseError)
            if !isCancellation || isTransferSend {
                let cause = isTransferSend ? "transfer_send_failure" : "send_failure"
                closeTransport(cause: cause, diagnosticError: error)
            }
        }
    }

    /// FileIds are never returned by the public API (SMBDirectoryEntry.fileId is a file
    /// index). Open/read/write/list/stat/watch/ACL/reparse/rename/copy paths keep each wire
    /// FileId in a local operation scope and await all work using it before either CLOSE
    /// helper runs. This admission check is a backstop for any later internal path: once a
    /// CLOSE attempt starts, no new handle operation may use that 16-byte identity until a
    /// successful CLOSE response resolves it. A failed or unknown identity stays retired.
    private func treeIdentityForRequest(treeId: UInt32, command: UInt16) -> SMBTreeIdentity? {
        switch command {
        case SMB2Commands.sessionSetup, SMB2Commands.treeConnect,
             SMB2Commands.echo, SMB2Commands.logoff, SMB2Commands.cancel:
            return nil
        default:
            return treeIdentityByTreeId[treeId] ?? ensureTreeIdentity(treeId: treeId)
        }
    }

    private func validateFileIdAdmission(
        packet: [UInt8],
        command: UInt16,
        cleanupFileId: [UInt8]?,
        treeIdentity: SMBTreeIdentity?
    ) throws {
        guard let offset = Self.fileIdOffsetInRequest(command: command) else {
            if cleanupFileId != nil {
                throw SMBCodecError.invalidValue("cleanup CLOSE packet does not carry a FileId")
            }
            return
        }
        guard offset + 16 <= packet.count else { throw SMBCodecError.truncated }
        guard let treeIdentity else {
            if cleanupFileId != nil {
                throw SMBCodecError.invalidValue("cleanup CLOSE has no Tree identity")
            }
            return
        }
        let packetKey = SMBFileIdLedgerKey(packet: packet, offset: offset, treeIdentity: treeIdentity)
        if let cleanupFileId {
            guard command == SMB2Commands.close,
                  cleanupFileId.count == 16,
                  packetKey == SMBFileIdLedgerKey(bytes: cleanupFileId, treeIdentity: treeIdentity) else {
                throw SMBCodecError.invalidValue("cleanup CLOSE FileId does not match its ledger key")
            }
            return
        }
        guard cleanupLedger[packetKey] == nil else {
            throw SMBCodecError.invalidValue("SMB FileId is unresolved after CLOSE")
        }
    }

    private func validateTreeAdmission(
        treeId: UInt32,
        command: UInt16,
        operation: String,
        owner: SMBRequestIdentity,
        cleanupTreeIdentity: SMBTreeIdentity?,
        typedTransferRefusal: Bool = false
    ) throws {
        switch command {
        case SMB2Commands.sessionSetup, SMB2Commands.treeConnect,
             SMB2Commands.echo, SMB2Commands.logoff, SMB2Commands.cancel:
            return
        default:
            break
        }
        let currentIdentity = treeIdentityByTreeId[treeId]
        if let cleanupTreeIdentity {
            guard cleanupTreeIdentity.treeId == treeId,
                  currentIdentity == cleanupTreeIdentity,
                  let state = treeLifecycle[cleanupTreeIdentity],
                  state.owner == owner,
                  state.state == .quarantined else {
                throw SMBError.treeUnavailable(treeId: treeId, operation: operation)
            }
            return
        }
        if let currentIdentity, case .some = treeLifecycle[currentIdentity] {
            let callerError = SMBError.treeUnavailable(treeId: treeId, operation: operation)
            if typedTransferRefusal {
                throw SMBTransferAdmissionRefusal(
                    scope: .tree(currentIdentity),
                    operation: operation,
                    callerError: callerError
                )
            }
            throw callerError
        }
    }

    private func validateFileIdAdmission(
        packet: [UInt8],
        command: UInt16,
        cleanupKey: SMBFileIdLedgerKey?,
        treeIdentity: SMBTreeIdentity?,
        operation: String? = nil,
        typedTransferRefusal: Bool = false
    ) throws {
        guard let offset = Self.fileIdOffsetInRequest(command: command) else {
            if cleanupKey != nil {
                throw SMBCodecError.invalidValue("cleanup CLOSE packet does not carry a FileId")
            }
            return
        }
        guard offset + 16 <= packet.count else { throw SMBCodecError.truncated }
        guard let treeIdentity else {
            if cleanupKey != nil {
                throw SMBCodecError.invalidValue("cleanup CLOSE has no Tree identity")
            }
            return
        }
        let fileKey = SMBFileIdLedgerKey(packet: packet, offset: offset, treeIdentity: treeIdentity)
        if let cleanupKey {
            guard command == SMB2Commands.close, fileKey == cleanupKey else {
                throw SMBCodecError.invalidValue("cleanup CLOSE FileId does not match its ledger key")
            }
            return
        }
        guard cleanupLedger[fileKey] == nil else {
            let callerError = SMBCodecError.invalidValue("SMB FileId is unresolved after CLOSE")
            if typedTransferRefusal {
                throw SMBTransferAdmissionRefusal(
                    scope: .file(fileKey),
                    operation: operation ?? transferOperationName(for: command),
                    callerError: callerError
                )
            }
            throw callerError
        }
    }

    private func validateFileIdAdmission(
        command: UInt16,
        treeId: UInt32,
        fileId: [UInt8],
        cleanupFileId: [UInt8]?
    ) throws {
        guard Self.fileIdOffsetInRequest(command: command) != nil else {
            if cleanupFileId != nil {
                throw SMBCodecError.invalidValue("cleanup CLOSE packet does not carry a FileId")
            }
            return
        }
        guard fileId.count == 16 else {
            throw SMBCodecError.invalidValue("SMB FileId must be 16 bytes")
        }
        let treeIdentity = treeIdentityByTreeId[treeId] ?? ensureTreeIdentity(treeId: treeId)
        guard let treeIdentity else {
            throw SMBCodecError.invalidValue("SMB FileId has no Tree identity")
        }
        if let cleanupFileId {
            guard command == SMB2Commands.close, fileId == cleanupFileId else {
                throw SMBCodecError.invalidValue("cleanup CLOSE FileId does not match its ledger key")
            }
            return
        }
        guard cleanupLedger[SMBFileIdLedgerKey(bytes: fileId, treeIdentity: treeIdentity)] == nil else {
            throw SMBCodecError.invalidValue("SMB FileId is unresolved after CLOSE")
        }
    }

    private static func fileIdOffsetInRequest(command: UInt16) -> Int? {
        switch command {
        case SMB2Commands.close, SMB2Commands.flush, SMB2Commands.lock,
             SMB2Commands.ioctl, SMB2Commands.queryDirectory, SMB2Commands.changeNotify:
            SMB2Header.encodedSize + 8
        case SMB2Commands.read, SMB2Commands.write, SMB2Commands.setInfo:
            SMB2Header.encodedSize + 16
        case SMB2Commands.queryInfo:
            SMB2Header.encodedSize + 24
        default:
            nil
        }
    }

    private func retireCleanupBeforeCommit(
        identity: SMBRequestIdentity,
        record: SMBSessionActiveRequestRecord
    ) {
        softExpiredCleanupOwners.insert(identity)
        record.caller = .timedOut
        record.send = .neverSubmitted
        record.queuedRequestOwned = false
        record.cleanupTimeoutTask?.cancel()
        record.cleanupTimeoutTask = nil
        record.cleanupTimeoutIdentity = nil
        _ = record.creditCancellationToken?.cancel()
        if let cleanupKey = record.cleanupKey {
            transitionCleanupLedger(cleanupKey, owner: identity, .retireUnsentForDeadline)
        }
        if let tree = record.cleanupTreeIdentity {
            _ = transitionTreeCleanupLedger(tree, owner: identity, event: .retireUnsentForDeadline)
            _ = transitionTreeLifecycle(tree, owner: identity, event: .retireUnknown)
        }
    }

    private func startCleanupIntentTimeout(
        identity: SMBRequestIdentity,
        timerIdentity: UUID,
        deadlines: SMBCleanupDeadlines
    ) -> Task<Void, Never> {
        let now = sessionTime.now()
        let delay = now < deadlines.softAt ? now.duration(to: deadlines.softAt) : .zero
        let sleeper = cleanupTimeoutSleeper
        let executor = sessionExecutor
        let wakeHook = cleanupTimeoutWakeHookForTesting
        return Task.detached(executorPreference: executor) { [weak self] in
            do { try await sleeper(delay) } catch { return }
            executor.recordExecutionContextForTesting(.cleanupTimeoutWake)
            if let wakeHook { await wakeHook(identity) }
            await self?.cleanupIntentSoftDeadlineDidFire(
                identity: identity,
                timerIdentity: timerIdentity,
                deadlines: deadlines
            )
        }
    }

    private func cleanupIntentSoftDeadlineDidFire(
        identity: SMBRequestIdentity,
        timerIdentity: UUID,
        deadlines: SMBCleanupDeadlines
    ) async {
        let record = activePostAuthRequestRecords[identity]
        let treeEntry = treeCleanupIntents.first { $0.value.owner == identity }
        let treeIntent = treeEntry?.value
        let pendingEntry = pendingResponses.first { $0.value.requestIdentity == identity }
        let pendingAtStart = pendingEntry?.value
        let timerIsCurrent: Bool
        if let currentIdentity = record?.cleanupTimeoutIdentity, currentIdentity == timerIdentity {
            timerIsCurrent = true
        } else if let treeIntent, treeIntent.timeoutIdentity == timerIdentity {
            timerIsCurrent = true
        } else if pendingAtStart?.cleanupTimeoutIdentity == timerIdentity {
            timerIsCurrent = true
        } else {
            timerIsCurrent = false
        }
        cleanupTimeoutIdentityCheckHookForTesting?(timerIsCurrent)
        guard timerIsCurrent else { return }
        let now = sessionTime.now()
        if now < deadlines.softAt {
            let replacement = startCleanupIntentTimeout(
                identity: identity,
                timerIdentity: timerIdentity,
                deadlines: deadlines
            )
            if let record { record.cleanupTimeoutTask = replacement }
            if let tree = record?.cleanupTreeIdentity ?? treeEntry?.key,
               var intent = treeCleanupIntents[tree], intent.owner == identity {
                intent.timeoutTask = replacement
                treeCleanupIntents[tree] = intent
            }
            if let messageId = record?.messageId,
               var pending = pendingResponses[messageId], pending.requestIdentity == identity {
                pending.cleanupTimeoutTask = replacement
                pendingResponses[messageId] = pending
            }
            if let pendingEntry,
               var pending = pendingResponses[pendingEntry.key],
               pending.requestIdentity == identity {
                pending.cleanupTimeoutTask = replacement
                pendingResponses[pendingEntry.key] = pending
            }
            return
        }
        softExpiredCleanupOwners.insert(identity)

        guard let record else {
            if let pendingEntry,
               var pending = pendingResponses[pendingEntry.key],
               pending.requestIdentity == identity {
                let messageId = pendingEntry.key
                pending.cleanupTimeoutTask = nil
                pending.cleanupTimeoutIdentity = nil
                switch pending.sendPhase {
                case .registered:
                    removePendingResponse(messageId: messageId)
                    pending.sendTask?.cancel()
                    if let fileId = pending.cleanupFileId {
                        transitionCleanupLedger(fileId, owner: identity, .retireUnsentForDeadline)
                    }
                    if let tree = pending.cleanupTreeIdentity {
                        _ = transitionTreeCleanupLedger(tree, owner: identity, event: .retireUnsentForDeadline)
                        _ = transitionTreeLifecycle(tree, owner: identity, event: .retireUnknown)
                    }
                    pending.continuationResumed = true
                    resolvePendingCompletion(
                        pending.completionTarget,
                        with: .failure(SMBTransportError.timedOut)
                    )
                    resumePendingCountWaiters()
                case .sending, .sent:
                    _ = applyCleanupDeadlineEvent(
                        .softTimeout,
                        at: now,
                        messageId: messageId,
                        pending: &pending,
                        record: nil
                    )
                }
                if let treeIntent, let tree = treeEntry?.key {
                    _ = transitionTreeLifecycle(tree, owner: treeIntent.owner, event: .retireUnknown)
                    await operationLeaseHarness.expireClose(treeIntent.facadeOwner)
                }
                return
            }
            if let treeIntent, let tree = treeEntry?.key {
                softExpiredCleanupOwners.insert(identity)
                _ = transitionTreeCleanupLedger(tree, owner: treeIntent.owner, event: .retireUnsentForDeadline)
                _ = transitionTreeLifecycle(tree, owner: treeIntent.owner, event: .retireUnknown)
                var updatedIntent = treeIntent
                updatedIntent.timeoutTask = nil
                updatedIntent.timeoutIdentity = nil
                treeCleanupIntents[tree] = updatedIntent
                await operationLeaseHarness.expireClose(treeIntent.facadeOwner)
            }
            cleanupSoftDeadlineAppliedHookForTesting?()
            return
        }
        record.cleanupTimeoutTask = nil
        record.cleanupTimeoutIdentity = nil

        if let messageId = record.messageId,
           var pending = pendingResponses[messageId],
           pending.requestIdentity == identity {
            _ = applyCleanupDeadlineEvent(
                .softTimeout,
                at: now,
                messageId: messageId,
                pending: &pending,
                record: record
            )
            return
        }

        let refusalError: Error
        if let tree = record.cleanupTreeIdentity {
            _ = transitionTreeCleanupLedger(tree, owner: identity, event: .retireUnsentForDeadline)
            _ = transitionTreeLifecycle(tree, owner: identity, event: .retireUnknown)
            if let intent = treeCleanupIntents[tree] {
                await operationLeaseHarness.expireClose(intent.facadeOwner)
            }
            refusalError = SMBTransportError.timedOut
        } else {
            if let cleanupKey = record.cleanupKey {
                transitionCleanupLedger(cleanupKey, owner: identity, .retireUnsentForDeadline)
            }
            refusalError = SMBTransportError.timedOut
        }
        record.caller = .timedOut
        record.send = .neverSubmitted
        record.queuedRequestOwned = false
        cancelledBeforeEnqueue.insert(identity)
        var queuedRefund: UInt16?
        if let index = queuedPostAuthRequests.firstIndex(where: { $0.identity == identity }) {
            let item = queuedPostAuthRequests.remove(at: index)
            queuedRefund = item.reservedCharge
            failQueuedPostAuthRequest(item, error: refusalError)
            resumeSatisfiedTestingCountWaiters()
        }
        let creditCancellationToken = record.creditCancellationToken
        let lateGrantRefund = creditCancellationToken?.cancel()
        if let tree = record.treeIdentity {
            _ = await creditWindow.cancelWaiters(
                treeIdentity: tree,
                requestIdentities: [identity],
                error: refusalError
            )
        }
        let refundIsPending: Bool
        if lateGrantRefund != nil {
            refundIsPending = true
        } else {
            refundIsPending = queuedRefund != nil
        }
        if refundIsPending { record.creditRefundPending = true }
        if let lateGrantRefund {
            await creditCancellationToken?.refundInterleavingHookForTesting?(.refundPending(charge: lateGrantRefund))
        }
        if let lateGrantRefund {
            await refundCredit(charge: lateGrantRefund)
        }
        if let queuedRefund { await refundCredit(charge: queuedRefund) }
        record.creditRefundPending = false
        if refundIsPending {
            if wireFailure != nil {
                record.credit = .discardedOnTerminal
            } else {
                record.credit = .refunded
            }
        }
        reclaimActivePostAuthRequestRecordIfEligible(identity)
        await completeReadyOperationBarriers()
        cleanupSoftDeadlineAppliedHookForTesting?()
    }

    private func startCleanupHardDeadline(
        messageId: UInt64,
        owner: SMBRequestIdentity,
        timerIdentity: UUID,
        deadlines: SMBCleanupDeadlines
    ) -> Task<Void, Never> {
        let now = sessionTime.now()
        let delay = now < deadlines.hardAt ? now.duration(to: deadlines.hardAt) : .zero
        let sleeper = cleanupTimeoutSleeper
        let executor = sessionExecutor
        return Task.detached(executorPreference: executor) { [weak self] in
            do { try await sleeper(delay) } catch { return }
            executor.recordExecutionContextForTesting(.cleanupDrainTimeoutWake)
            await self?.cleanupHardDeadlineDidFire(
                messageId: messageId,
                owner: owner,
                timerIdentity: timerIdentity,
                deadlines: deadlines
            )
        }
    }

    private func cleanupHardDeadlineDidFire(
        messageId: UInt64,
        owner: SMBRequestIdentity,
        timerIdentity: UUID,
        deadlines: SMBCleanupDeadlines
    ) {
        guard var pending = pendingResponses[messageId],
              pending.requestIdentity == owner,
              pending.cleanupDrainIdentity == timerIdentity,
              pending.cleanupTombstone else { return }
        let now = sessionTime.now()
        if now < deadlines.hardAt {
            pendingResponses[messageId]?.cleanupDrainTask = startCleanupHardDeadline(
                messageId: messageId,
                owner: owner,
                timerIdentity: timerIdentity,
                deadlines: deadlines
            )
            return
        }
        let record = activePostAuthRequestRecords[owner]
        _ = applyCleanupDeadlineEvent(
            .hardTimeout,
            at: now,
            messageId: messageId,
            pending: &pending,
            record: record
        )
    }

    /// A best-effort CLOSE deadline can win while its precommit credit wait is unwinding.
    /// The catch path must establish the same FileId tombstone even if the cancellation
    /// handler's actor job has not run yet; once present, enqueue cleanup must preserve it.
    private func retireCleanupFileIdForDeadlineIfNeeded(
        _ cleanupKey: SMBFileIdLedgerKey?,
        owner: SMBRequestIdentity
    ) -> Bool {
        guard let cleanupKey else { return false }
        let wasAlreadyRetired: Bool
        if let entry = cleanupLedger[cleanupKey], entry.owner == owner, case .retiredUnknown = entry.state {
            wasAlreadyRetired = true
        } else {
            wasAlreadyRetired = false
        }
        let deadlineCancellation = softExpiredCleanupOwners.contains(owner)
        if deadlineCancellation {
            transitionCleanupLedger(cleanupKey, owner: owner, .retireUnsentForDeadline)
        }
        if wasAlreadyRetired { return true }
        return deadlineCancellation
    }

    private func startRequestTimeout(
        messageId: UInt64,
        command: UInt16,
        generation: UInt64,
        identity: UUID,
        deadline: ContinuousClock.Instant
    ) -> Task<Void, Never> {
        let sleeper = requestTimeoutSleeper
        let executor = sessionExecutor
        let now = sessionTime.now()
        let delay = now < deadline ? now.duration(to: deadline) : .zero
        return Task.detached(executorPreference: executor) { [weak self] in
            do {
                try await sleeper(delay)
            } catch {
                return
            }
            executor.recordExecutionContextForTesting(.requestTimeoutWake)
            await self?.requestDidTimeOut(
                messageId: messageId,
                command: command,
                generation: generation,
                identity: identity
            )
        }
    }

    /// All FileId cleanup-ledger writes use this transition table. Each live entry retains the
    /// request identity that created its current attempt. Per-attempt transitions from any other
    /// identity are no-ops; terminal is a session-wide clear and intentionally ignores identity.
    ///
    /// | State (owner) | Incoming owner matches | Incoming owner differs | terminal (global) |
    /// |---|---|---|---|
    /// | absent | beginAttempt => sending(owner); other transitions no-op | no entry to mismatch | absent |
    /// | sending(owner) | beginAttempt => unchanged; retire => retiredUnknown(owner); abandon => absent; beginDrain(mid) => draining(mid, owner); final(same request) => success absent / failure retiredUnknown(owner) | no-op; owner and state unchanged | absent |
    /// | draining(mid, owner) | beginAttempt / retire / abandon / beginDrain unchanged; final(same mid) => success absent / failure retiredUnknown(owner); other mid unchanged | no-op; owner and state unchanged | absent |
    /// | retiredUnknown(owner) | beginAttempt / retire / abandon / beginDrain unchanged; final(same request) => success absent / failure unchanged | no-op; owner and state unchanged | absent |
    @discardableResult
    private func transitionCleanupLedger(
        _ key: SMBFileIdLedgerKey?,
        owner: SMBRequestIdentity? = nil,
        _ transition: SMBCleanupLedgerTransition
    ) -> SMBCleanupAttemptState? {
        if case .treeDisconnected(let tree) = transition {
            guard let owner,
                  let lifecycle = treeLifecycle[tree],
                  lifecycle.owner == owner,
                  lifecycle.state == .retired else { return nil }
            let retiredKeys = cleanupLedger.compactMap { key, entry -> SMBFileIdLedgerKey? in
                guard key.treeIdentity == tree,
                      case .retiredUnknown = entry.state else { return nil }
                return key
            }
            for retiredKey in retiredKeys {
                cleanupLedger.removeValue(forKey: retiredKey)
            }
            if !retiredKeys.isEmpty {
                resumeCleanupLedgerCountWaiters()
            }
            return nil
        }
        if case .terminal = transition {
            if !cleanupLedger.isEmpty {
                cleanupLedger.removeAll()
                resumeCleanupLedgerCountWaiters()
            }
            return nil
        }
        guard let key else { return nil }
        guard let owner else { return cleanupLedger[key]?.state }

        let currentEntry = cleanupLedger[key]
        if let currentEntry, currentEntry.owner != owner {
            return currentEntry.state
        }
        if currentEntry == nil {
            guard case .beginAttempt = transition else { return nil }
        }
        let current = currentEntry?.state
        let next: SMBCleanupAttemptState?
        switch transition {
        case .beginAttempt:
            next = current ?? .sending
        case .retireUnsentForDeadline:
            if case .some(.sending) = current {
                next = .retiredUnknown
            } else {
                next = current
            }
        case .abandonUnsent:
            if case .some(.sending) = current {
                next = nil
            } else {
                next = current
            }
        case .beginDrain(let messageId):
            if case .some(.sending) = current {
                next = .draining(messageId)
            } else {
                next = current
            }
        case .finalResponse(let messageId, let succeeded):
            switch current {
            case .some(.sending):
                next = succeeded ? nil : .retiredUnknown
            case .some(.draining(let drainingMessageId)) where drainingMessageId == messageId:
                next = succeeded ? nil : .retiredUnknown
            case .some(.retiredUnknown):
                next = succeeded ? nil : current
            case .some(.draining), .none:
                next = current
            }
        case .terminal:
            next = current
        case .treeDisconnected:
            next = current
        }

        if next != current {
            if let next {
                cleanupLedger[key] = SMBCleanupLedgerEntry(owner: owner, state: next)
            } else {
                cleanupLedger.removeValue(forKey: key)
            }
            resumeCleanupLedgerCountWaiters()
        }
        return cleanupLedger[key]?.state
    }

    nonisolated private static func sendAndLog(
        packet: [UInt8],
        messageId: UInt64,
        diagnosticSessionId: String,
        send: @Sendable ([UInt8], UInt64) async throws -> Void
    ) async throws {
        try await send(packet, messageId)
        guard SMBPerfLog.effectiveIsEnabled else { return }
        // Scheduling may still invert sent/recv; causality needs transport observation, so consumers reject inversions as invalid.
        let timestamp = SMBPerfLog.timestampNanoseconds()
        SMBPerfLog.line(
            "[wire] sent session=\(diagnosticSessionId) message_id=\(messageId) ts_ns=\(timestamp)"
        )
    }

    private func sendUnsigned(
        _ packet: [UInt8],
        messageId: UInt64? = nil,
        generation: UInt64,
        creditReservation: SMBPreReservedCredit? = nil,
        preparedCreditCharge: UInt16? = nil,
        creditRequestAlreadyApplied: Bool = false
    ) async throws {
        // Deliberately NOT patched here. sendUnsigned carries the NEGOTIATE / SESSION_SETUP
        // preauth messages (via unsignedWireTransaction), whose exact sent bytes must match
        // the copies folded into the SMB 3.1.1 preauth-integrity hash (see setup path). A
        // CreditRequest patch here would desync client/server key derivation and fail every
        // signed/encrypted op. Post-auth traffic is patched in sendSigned before it delegates
        // here for anonymous (unsigned) sessions.
        try Task.checkCancellation()
        try await sendPlaintext(
            packet,
            messageId: messageId,
            generation: generation,
            creditReservation: creditReservation,
            preparedCreditCharge: preparedCreditCharge
        )
    }

    /// MS-SMB2 §3.2.5.3.1: a session whose SESSION_SETUP response sets SMB2_SESSION_FLAG_ENCRYPT_DATA must
    /// not send plaintext. Without an encryption key (anonymous session, or a server that did not advertise
    /// encryption support) fail closed instead of letting sendSigned fall back to signed/unsigned plaintext.
    private func requireEncryptionKeyIfDemanded(_ sessionFlags: UInt16) throws {
        // The caller's policy is checked first so every refusal under it reports securityPolicyNotMet.
        if securityPolicy.requireEncryption, encryptionKey == nil {
            throw SMBError.securityPolicyNotMet(
                "encryption is required but the session has no SMB encryption key (server without encryption, guest, null or anonymous)"
            )
        }
        if (sessionFlags & SMB2SessionSetup.sessionFlagEncryptData) != 0, encryptionKey == nil {
            throw SMBError.protocolError("SESSION_SETUP requires encryption but no SMB encryption key was negotiated")
        }
    }

    private func sendSigned(
        _ packet: [UInt8],
        messageId: UInt64? = nil,
        generation: UInt64,
        creditReservation: SMBPreReservedCredit? = nil,
        preparedCreditCharge: UInt16? = nil,
        creditRequestAlreadyApplied: Bool = false
    ) async throws {
        // Single credit-patch point for all post-auth traffic: sendSigned handles every
        // signedWireTransaction op, so patching once here (before signing/sealing) covers signed,
        // encrypted, and anonymous paths while leaving the preauth NEGOTIATE/SESSION_SETUP messages
        // (sent directly via sendUnsigned) untouched for 3.1.1 preauth-integrity.
        var packet = packet
        if !creditRequestAlreadyApplied {
            applyCreditRequest(to: &packet)
        }
        guard isGenerationActive(generation) else { throw SMBTransportError.connectionClosed }
        try Task.checkCancellation()
        if encryptionKey != nil {
            try await sendEncrypted(
                packet,
                messageId: messageId,
                generation: generation,
                creditReservation: creditReservation,
                preparedCreditCharge: preparedCreditCharge
            )
            return
        }
        // No signing key means an anonymous/guest session (NTLM anonymous yields no session key
        // material). Such sessions cannot sign; the server granted access without requiring signing
        // (signingRequired was false at NEGOTIATE), so send the packet unsigned.
        guard signingKey != nil else {
            try await sendUnsigned(
                packet,
                messageId: messageId,
                generation: generation,
                creditReservation: creditReservation,
                preparedCreditCharge: preparedCreditCharge,
                creditRequestAlreadyApplied: creditRequestAlreadyApplied
            )
            return
        }
        packet = try signedPacket(packet)
        try await sendPlaintext(
            packet,
            messageId: messageId,
            generation: generation,
            creditReservation: creditReservation,
            preparedCreditCharge: preparedCreditCharge
        )
    }

    private func sendValidateNegotiateSigned(
        _ packet: [UInt8],
        messageId: UInt64,
        encrypt: Bool,
        generation: UInt64,
        preparedCreditCharge: UInt16? = nil,
        creditRequestAlreadyApplied: Bool = false
    ) async throws {
        var packet = packet
        if !creditRequestAlreadyApplied {
            applyCreditRequest(to: &packet)
        }
        guard isGenerationActive(generation) else { throw SMBTransportError.connectionClosed }
        guard signingKey != nil else {
            throw SMBCodecError.invalidValue("VALIDATE_NEGOTIATE_INFO request requires a signing key")
        }
        // MS-SMB2 §3.2.5.5 requires signing before §3.1.4.3 applies transform encryption.
        packet = try signedPacket(packet)
        if encrypt {
            guard encryptionKey != nil else {
                throw SMBCodecError.invalidValue("VALIDATE_NEGOTIATE_INFO requires unavailable SMB encryption")
            }
            try await sendEncrypted(
                packet,
                messageId: messageId,
                generation: generation,
                preparedCreditCharge: preparedCreditCharge
            )
        } else {
            try await sendPlaintext(
                packet,
                messageId: messageId,
                generation: generation,
                preparedCreditCharge: preparedCreditCharge
            )
        }
        validateNegotiateSentCountForTestingStorage += 1
    }

    private func signedPacket(_ packet: [UInt8]) throws -> [UInt8] {
        guard let signingKey else {
            throw SMBCodecError.invalidValue("SMB packet signing requires a signing key")
        }
        var packet = packet
        packet[16] |= UInt8(SMB2Flags.signed & 0xff)
        for index in 48..<64 { packet[index] = 0 }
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
        for index in 0..<16 { packet[48 + index] = signature[index] }
        return packet
    }

    private func recordCleanupFullSendCompletion(messageId: UInt64?, generation: UInt64) -> UInt64? {
        guard isGenerationActive(generation),
              let messageId,
              let pending = pendingResponses[messageId],
              pending.usesSenderLoop,
              pending.cleanupDeadlines != nil,
              let record = activePostAuthRequestRecords[pending.requestIdentity] else {
            return nil
        }
        record.fullSendCompletedAt = sessionTime.now()
        completeOperationBarrierIfWireWorkIsComplete(for: pending.requestIdentity)
        return messageId
    }

    private func sendPlaintext(
        _ packet: [UInt8],
        messageId: UInt64?,
        generation: UInt64,
        creditReservation: SMBPreReservedCredit? = nil,
        preparedCreditCharge: UInt16? = nil
    ) async throws {
        let reservedCharge: UInt16
        if let preparedCreditCharge {
            reservedCharge = preparedCreditCharge
        } else {
            reservedCharge = try await claimOrReserveCredit(
                packet,
                generation: generation,
                creditReservation: creditReservation
            )
        }
        let committed = preparedCreditCharge != nil
        guard isGenerationActive(generation) else {
            if !committed { await refundCredit(charge: reservedCharge) }
            throw SMBTransportError.connectionClosed
        }
        guard !Task.isCancelled else {
            if !committed { await refundCredit(charge: reservedCharge) }
            throw CancellationError()
        }
        if let messageId, !markSendStarted(messageId: messageId, generation: generation) {
            if !committed { await refundCredit(charge: reservedCharge) }
            throw CancellationError()
        }
        do {
            try await transport.send(DirectTCPFraming.segments([packet]))
            guard isGenerationActive(generation) else { throw SMBTransportError.connectionClosed }
            if let cleanupMessageId = recordCleanupFullSendCompletion(
                messageId: messageId,
                generation: generation
            ), let hook = cleanupFullSendBoundaryHookForTesting {
                await hook(cleanupMessageId)
            }
        } catch {
            terminalizeSendFailureBeforeCreditRefund(messageId: messageId, error: error)
            await creditFailureTask?.value
            await refundCredit(charge: reservedCharge)
            throw error
        }
    }

    private func sendEncrypted(
        _ packet: [UInt8],
        messageId: UInt64? = nil,
        generation: UInt64,
        creditReservation: SMBPreReservedCredit? = nil,
        preparedCreditCharge: UInt16? = nil
    ) async throws {
        // Callers patch credits before signing/sealing; do not patch the packet again here.
        guard let encryptionKey else { throw SMBCodecError.invalidValue("missing SMB encryption key") }
        let nonceLength = encryptionAlgorithm.nonceLength
        let nonce = nextTransformNonce(length: nonceLength)
        let nonce16 = nonce + Array(repeating: UInt8(0), count: 16 - nonceLength)
        var header = SMB3TransformHeader(
            signature: Array(repeating: 0, count: 16),
            nonce: nonce16,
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
        try Task.checkCancellation()
        let reservedCharge: UInt16
        if let preparedCreditCharge {
            reservedCharge = preparedCreditCharge
        } else {
            reservedCharge = try await claimOrReserveCredit(
                packet,
                generation: generation,
                creditReservation: creditReservation
            )
        }
        let committed = preparedCreditCharge != nil
        guard isGenerationActive(generation) else {
            if !committed { await refundCredit(charge: reservedCharge) }
            throw SMBTransportError.connectionClosed
        }
        guard !Task.isCancelled else {
            if !committed { await refundCredit(charge: reservedCharge) }
            throw CancellationError()
        }
        if let messageId, !markSendStarted(messageId: messageId, generation: generation) {
            if !committed { await refundCredit(charge: reservedCharge) }
            throw CancellationError()
        }
        do {
            try await transport.send(DirectTCPFraming.segments([try header.encode(), sealed.ciphertext]))
            guard isGenerationActive(generation) else { throw SMBTransportError.connectionClosed }
            if let cleanupMessageId = recordCleanupFullSendCompletion(
                messageId: messageId,
                generation: generation
            ), let hook = cleanupFullSendBoundaryHookForTesting {
                await hook(cleanupMessageId)
            }
        } catch {
            terminalizeSendFailureBeforeCreditRefund(messageId: messageId, error: error)
            await creditFailureTask?.value
            await refundCredit(charge: reservedCharge)
            throw error
        }
    }

    private func terminalizeSendFailureBeforeCreditRefund(messageId: UInt64?, error: Error) {
        let isCancellation = error is CancellationError
        var isTransferSend = false
        if let messageId,
           let pending = pendingResponses[messageId],
           case .transfer = pending.completionTarget {
            isTransferSend = true
        }
        if isCancellation {
            if !isTransferSend { return }
        }
        if messageId == nil {
            // Untracked sends (CANCEL) previously recorded the transport error as the wire's
            // first fault before closing; keep that error for the other in-flight requests.
            failWire(error: error)
        }
        let cause = isTransferSend ? "transfer_send_failure" : "send_failure"
        beginSessionFaultTerminalization(cause: cause, error: error)
    }

    private func verifySigned(_ frame: SMBReceivedFrame) throws {
        if frame.decryptedFromTransform { return }
        let packet = frame.bytes
        guard let signingKey else {
            // Anonymous sessions have no signing key; accept unsigned replies even when the server
            // advertises required signing, following the MS-SMB2 anonymous-session exception.
            return
        }
        let header = try SMB2Header.decode(packet)
        guard (header.flags & SMB2Flags.signed) != 0 else {
            guard !signingRequired else {
                throw SMBCodecError.invalidValue("SMB response missing required signature")
            }
            return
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
    }

    func verifySignedForTesting(_ packet: [UInt8]) throws {
        try verifySigned(SMBReceivedFrame(
            bytes: packet,
            transformSessionId: 0,
            generation: Self.initialWireGeneration
        ))
    }

    private func startReaderIfNeeded(generation: UInt64) {
        guard case .dormant(let currentGeneration) = readerLifecycle,
              currentGeneration == generation else {
            return
        }
        let handle = UUID()
        readerHandle = handle
        readerLifecycle = .running(generation: generation, handle: handle)
        let exitHook = readerTaskExitHookForTesting
        let task = Task(executorPreference: sessionExecutor) { [self] in
            sessionExecutor.recordExecutionContextForTesting(.readerTask)
            let failure = await runActorRawReader(generation: generation, handle: handle)
            if let exitHook { await exitHook(handle) }
            await self.readerDidExit(generation: generation, handle: handle, error: failure)
        }
        readerTasks[handle] = task
    }

    /// Receive suspension leaves the session actor available to senders. Framing, decrypt,
    /// credit grant ordering and dispatch then run on that same actor without a frame-level
    /// actor handoff. Like the master receiveLoop, this task reads only while a sent request
    /// still owes a wire response (including a cancelled request's final-response tombstone).
    private func runActorRawReader(generation: UInt64, handle: UUID) async -> Error? {
        sessionExecutor.recordExecutionContextForTesting(.readerLoop)
        do {
            while true {
                try Task.checkCancellation()
                // A dormant reader can remain scheduled after send completion retires its
                // request. It must not read alongside a replacement reader for this epoch.
                guard isCurrentReader(generation: generation, handle: handle) else { return nil }
                guard hasReaderEligibleResponseOutstanding else {
                    makeReaderDormantIfIdle(generation: generation, handle: handle)
                    return nil
                }
                let body = try await receiveRawFrame()
                try Task.checkCancellation()
                guard try await processRawFrame(body, generation: generation, handle: handle) else { return nil }
            }
        } catch {
            return error
        }
    }

    private func isCurrentReader(generation: UInt64, handle: UUID) -> Bool {
        guard isGenerationActive(generation),
              case .running(let currentGeneration, let currentHandle) = readerLifecycle else {
            return false
        }
        return currentGeneration == generation && currentHandle == handle
    }

    private func receiveRawFrame() async throws -> [UInt8] {
        let header = try await receiveExactly(4)
        let length = try DirectTCPFraming.length(from: header)
        return try await receiveExactly(length)
    }

    private func receiveExactly(_ count: Int) async throws -> [UInt8] {
        var bytes: [UInt8] = []
        while bytes.count < count {
            try Task.checkCancellation()
            let chunk = try await transport.receive(maxLength: count - bytes.count)
            guard !chunk.isEmpty else { throw SMBTransportError.connectionClosed }
            bytes += chunk
        }
        try Task.checkCancellation()
        return bytes
    }

    private func processRawFrame(_ body: [UInt8], generation: UInt64, handle: UUID) async throws -> Bool {
        guard isGenerationActive(generation) else { return false }
        let decryptedFromTransform = body.starts(with: SMB3TransformHeader.protocolId)
        if debugLogger.isEnabled {
            // Framing consumes the 4-byte header before this actor-isolated method sees the
            // body; re-create it here so the trace keeps issue 102 #19's metadata line.
            let label = "SMB response"
            if let header = try? DirectTCPFraming.segments([body]).first {
                debugDump("\(label) direct-TCP header length=\(body.count)", header, provenance: .metadata)
            }
            debugDump(label, body, provenance: decryptedFromTransform ? .ciphertext : .plaintext)
        }
        let packet: [UInt8]
        let transformSessionId: UInt64
        if decryptedFromTransform {
            let decrypted = try decryptTransform(body)
            packet = decrypted.plaintext
            transformSessionId = decrypted.sessionId
        } else {
            packet = body
            transformSessionId = 0
        }
        let frame = SMBReceivedFrame(
            bytes: packet,
            transformSessionId: transformSessionId,
            generation: generation
        )
        let effects = try validateResponseFrame(frame)
        try commitResponseEffects(effects, generation: generation, deferReadPayloadDecode: true)
        // Correlation state, final acceptance time, and caller release are committed before
        // this one credit-window hop. A delayed credit acknowledgement cannot move the final
        // acceptance time or release an unvalidated slice.
        await recordCreditGrants(effects, generation: generation)
        await completeReadyOperationBarriers()
        guard isGenerationActive(generation) else { return false }
        guard hasReaderEligibleResponseOutstanding else {
            // Commit the stop and lifecycle transition in this actor turn, with no await
            // after the final dispatch. A send completion therefore sees either this reader
            // as running or the dormant state and starts a replacement; it cannot fall into
            // the gap before the old Task returns.
            makeReaderDormantIfIdle(generation: generation, handle: handle)
            return false
        }
        return true
    }

    private func readerDidExit(generation: UInt64, handle: UUID, error: Error?) {
        // The dictionary is the complete set of Tasks that shutdown must join. Removing
        // this handle and the return below have no suspension point between them.
        readerTasks.removeValue(forKey: handle)
        switch readerLifecycle {
        case .running(let currentGeneration, let currentHandle)
            where currentGeneration == generation && currentHandle == handle:
            let failure = error ?? SMBTransportError.connectionClosed
            // Reader cancellation/error while the epoch is active is terminal even if
            // there are no callers or cleanup records left to observe it.
            terminateForReceiveFault(failure, cause: "receive_failure")
            readerLifecycle = .stopped(generation: generation)
            readerHandle = nil
        case .stopping(let currentGeneration, let currentHandle, _)
            where currentGeneration == generation && currentHandle == handle:
            readerLifecycle = .stopped(generation: generation)
            readerHandle = nil
        default:
            // A stale reader cannot clear a newer handle or recreate an active lifecycle.
            break
        }
    }

    /// An early final satisfies this request's response obligation even if the transport's
    /// full-send callback has not returned yet. Keep the send owner in the pending ledger,
    /// but stop reading before the next frame so a later response cannot be consumed before
    /// its request is committed. A cancelled request remains eligible as a tombstone until
    /// its final arrives, and STATUS_PENDING remains eligible until a final is accepted.
    private var hasReaderEligibleResponseOutstanding: Bool {
        pendingResponses.values.contains {
            $0.sendPhase == .sent || ($0.usesSenderLoop && $0.sendPhase == .sending && !$0.finalSeen)
        }
    }

    /// Once the last response-eligible record is gone, the reader stops before another
    /// receive. A duplicate or unsolicited frame arriving while dormant stays in the
    /// transport until a later send. The caller gate is separate from response correlation
    /// so a valid early final can be held without replay.
    private func makeReaderDormantIfIdle(generation: UInt64, handle: UUID? = nil) {
        guard !hasReaderEligibleResponseOutstanding,
              case .running(let currentGeneration, let currentHandle) = readerLifecycle,
              currentGeneration == generation,
              handle == nil || handle == currentHandle else {
            return
        }
        readerLifecycle = .dormant(generation: generation)
        readerTasks[currentHandle]?.cancel()
        readerHandle = nil
    }

    private func terminateForReceiveFault(_ error: Error, cause: String) {
        if pendingResponses.values.contains(where: { $0.cleanupFileId != nil }) {
            beginSessionFaultTerminalization(cause: "cleanup_close_receive_failure", error: error)
        } else {
            failWire(error: error)
            beginSessionFaultTerminalization(cause: cause, error: error)
        }
    }

    private func splitResponseChain(
        _ frame: SMBReceivedFrame,
        firstHeader: SMB2Header
    ) throws -> [SMBResponseSlice] {
        var slices: [SMBResponseSlice] = []
        var offset = 0
        var header = firstHeader
        while true {
            let remaining = frame.bytes.count - offset
            guard remaining >= SMB2Header.encodedSize else {
                throw SMBCodecError.invalidValue("SMB2 compound response has a short header at offset \(offset)")
            }
            logReceivedResponseHeader(header)
            let end: Int
            if header.nextCommand == 0 {
                end = frame.bytes.count
            } else {
                let next = Int(header.nextCommand)
                guard next >= SMB2Header.encodedSize,
                      next.isMultiple(of: 8),
                      next <= remaining - SMB2Header.encodedSize else {
                    throw SMBCodecError.invalidValue(
                        "SMB2 compound response NextCommand is out of bounds or unaligned at offset \(offset)"
                    )
                }
                end = offset + next
            }
            let sliceFrame = SMBReceivedFrame(
                bytes: offset == 0 && end == frame.bytes.count
                    ? frame.bytes
                    : Array(frame.bytes[offset..<end]),
                transformSessionId: frame.transformSessionId,
                generation: frame.generation
            )
            slices.append(SMBResponseSlice(frame: sliceFrame, header: header))
            if header.nextCommand == 0 { return slices }
            offset = end
            let headerBytes = Array(frame.bytes[offset..<(offset + SMB2Header.encodedSize)])
            header = try SMB2Header.decode(headerBytes)
        }
    }

    private func logReceivedResponseHeader(_ header: SMB2Header) {
        SMBPerfLog.line(
            "[wire] recv session=\(diagnosticSessionId) message_id=\(header.messageId) command=\(header.command) " +
                "status=0x\(String(format: "%08x", header.status))\(header.status == SMB2Status.pending ? " STATUS_PENDING" : "") " +
                "ts_ns=\(SMBPerfLog.timestampNanoseconds())"
        )
    }

    /// Decodes once, then keeps a single un-compounded response out of the temporary arrays.
    /// Both forms below call `validateResponseSlice`, so the single-frame route enforces the
    /// same per-slice authentication, correlation, policy, and speculative-state rules.
    private func validateResponseFrame(_ frame: SMBReceivedFrame) throws -> SMBValidatedResponseBatch {
        guard frame.bytes.count >= SMB2Header.encodedSize else { throw SMBCodecError.truncated }
        let firstHeader = try SMB2Header.decode(frame.bytes)
        if firstHeader.nextCommand == 0 {
            logReceivedResponseHeader(firstHeader)
            var stagedStates: [SMBRequestIdentity: SMBResponseCorrelationState] = [:]
            let effect = try validateResponseSlice(
                frame,
                header: firstHeader,
                stagedStates: &stagedStates,
                tracksWireOrderState: false
            )
            return .single(effect)
        }

        let slices = try splitResponseChain(frame, firstHeader: firstHeader)
        return .compound(try validateResponseChain(slices))
    }

    private func validateResponseChain(_ slices: [SMBResponseSlice]) throws -> [SMBValidatedResponseEffect] {
        var effects: [SMBValidatedResponseEffect] = []
        var stagedStates: [SMBRequestIdentity: SMBResponseCorrelationState] = [:]
        let tracksWireOrderState = slices.count > 1
        effects.reserveCapacity(slices.count)
        if tracksWireOrderState {
            stagedStates.reserveCapacity(slices.count)
        }

        for (index, slice) in slices.enumerated() {
            effects.append(try validateResponseSlice(
                slice.frame,
                header: slice.header,
                stagedStates: &stagedStates,
                tracksWireOrderState: tracksWireOrderState
            ))
            responseSliceValidatedHookForTesting?(index)
        }
        return effects
    }

    private func validateResponseSlice(
        _ frame: SMBReceivedFrame,
        header: SMB2Header,
        stagedStates: inout [SMBRequestIdentity: SMBResponseCorrelationState],
        tracksWireOrderState: Bool
    ) throws -> SMBValidatedResponseEffect {
        if frame.decryptedFromTransform {
            try verifyTransformResponseSessionId(frame, header: header)
        }

        // MessageId-free notifications are discarded before signature verification, as
        // required by MS-SMB2 §3.2.5.1.3. Transform SessionId binding is checked above; they
        // have no request to authenticate or credit.
        if header.command == SMB2Commands.oplockBreak || header.messageId == UInt64.max {
            return SMBValidatedResponseEffect(
                messageId: header.messageId,
                requestIdentity: nil,
                credits: nil,
                kind: .ignored
            )
        }

        let pendingAtArrival = pendingResponses[header.messageId]
        if pendingAtArrival?.finalSeen == true {
            // A final accepted in an earlier frame is no longer wire-outstanding, so drop this
            // frame before its protection checks, including the encrypted-request policy below:
            // a later plaintext frame for a finished request must not fail the shared session.
            // Same-chain duplicates still reach the staged finalSeen guard below because pending
            // state commits after the whole chain.
            return SMBValidatedResponseEffect(
                messageId: header.messageId,
                requestIdentity: nil,
                credits: nil,
                kind: .ignored
            )
        }

        if encryptionKey != nil,
           !frame.decryptedFromTransform,
           let pendingAtArrival,
           pendingAtArrival.generation == frame.generation,
           pendingAtArrival.sendPhase != .registered,
           case .encryptedRequest = pendingAtArrival.responseProtectionPolicy {
            throw SMBCodecError.invalidValue(
                "plaintext SMB response to an encrypted request MessageId \(header.messageId) " +
                    "command=\(header.command) status=0x\(String(header.status, radix: 16))"
            )
        }

        let isInterim = try SMB2AsyncInterim.isInterim(header)
        let protection: SMBVerifiedResponseProtection = isInterim && !frame.decryptedFromTransform
            ? .unprotected
            : try verifyResponseProtection(frame, header: header)
        guard let pending = pendingAtArrival,
              pending.generation == frame.generation,
              pending.sendPhase != .registered else {
            // Unknown and not-yet-committed requests are discarded without retaining a
            // MID-keyed replay candidate. A later request reusing this MID gets no frame.
            return SMBValidatedResponseEffect(
                messageId: header.messageId,
                requestIdentity: nil,
                credits: nil,
                kind: .ignored
            )
        }

        let identity = pending.requestIdentity
        var state: SMBResponseCorrelationState
        if tracksWireOrderState, let stagedState = stagedStates[identity] {
            state = stagedState
        } else {
            state = SMBResponseCorrelationState(
                messageId: header.messageId,
                expectedCommand: pending.expectedCommand,
                expectedSessionId: pending.expectedSessionId,
                expectedTreeId: pending.expectedTreeId,
                longPoll: pending.longPoll,
                cleanupFileId: pending.cleanupFileId,
                cleanupTreeIdentity: pending.cleanupTreeIdentity,
                responseProtectionPolicy: pending.responseProtectionPolicy,
                asyncId: pending.asyncId,
                pendingCount: pending.pendingCount,
                finalSeen: pending.finalSeen
            )
        }
        guard state.messageId == header.messageId else {
            throw SMBCodecError.invalidValue("SMB response identity was rebound to another MessageId")
        }
        try validateResponseHeader(header, isInterim: isInterim, state: state)
        guard !state.finalSeen else {
            throw SMBCodecError.invalidValue("SMB duplicate or post-final response for MessageId \(header.messageId)")
        }

        if !isInterim, signingRequired, signingKey != nil {
            guard protection == .signature || protection == .authenticatedEncryption else {
                throw SMBCodecError.invalidValue("SMB response missing required signature")
            }
        }

        if isInterim {
            guard let interimAsyncId = header.asyncId, interimAsyncId != 0 else {
                throw SMBCodecError.invalidValue("SMB2 STATUS_PENDING interim carries a zero AsyncId")
            }
            if let storedAsyncId = state.asyncId, storedAsyncId != interimAsyncId {
                throw SMBCodecError.invalidValue(
                    "SMB2 interim AsyncId mismatch \(interimAsyncId)/\(storedAsyncId)"
                )
            }
            // issue 106: cross-identity AsyncId uniqueness is not checked here; enforcing it
            // requires an AsyncId-to-identity index.
            state.asyncId = interimAsyncId
            state.pendingCount += 1
            if !state.longPoll && state.pendingCount > SMB2AsyncInterim.maxPendingResponses {
                let label = state.cleanupFileId == nil ? "SMB2" : "SMB2 cleanup CLOSE"
                throw SMBCodecError.invalidValue("too many \(label) STATUS_PENDING responses")
            }
            if tracksWireOrderState {
                stagedStates[identity] = state
            }
            return SMBValidatedResponseEffect(
                messageId: header.messageId,
                requestIdentity: identity,
                credits: header.credits,
                kind: .interim(asyncId: interimAsyncId, pendingCount: state.pendingCount)
            )
        }

        if case .signatureOrAEADRequired = state.responseProtectionPolicy {
            guard protection == .signature || protection == .authenticatedEncryption else {
                throw SMBCodecError.invalidValue(
                    "VALIDATE_NEGOTIATE_INFO response has no authenticated protection"
                )
            }
        }
        state.finalSeen = true
        if tracksWireOrderState {
            stagedStates[identity] = state
        }
        let acceptedAt = sessionTime.now()
        return SMBValidatedResponseEffect(
            messageId: header.messageId,
            requestIdentity: identity,
            credits: header.credits,
            kind: .final(
                asyncId: state.asyncId,
                pendingCount: state.pendingCount,
                frame: frame,
                status: header.status,
                sendPhase: pending.sendPhase,
                acceptedAt: acceptedAt
            )
        )
    }

    private func validateResponseHeader(
        _ header: SMB2Header,
        isInterim: Bool,
        state: SMBResponseCorrelationState
    ) throws {
        guard header.command == state.expectedCommand else {
            throw SMBCodecError.invalidValue(
                "SMB response correlation mismatch command=\(header.command)/\(state.expectedCommand)"
            )
        }
        if state.cleanupFileId != nil || state.cleanupTreeIdentity != nil {
            guard header.sessionId == state.expectedSessionId else {
                throw SMBCodecError.invalidValue(
                    "SMB cleanup response correlation mismatch session=\(header.sessionId)/\(state.expectedSessionId)"
                )
            }
        } else {
            // SESSION_SETUP and legacy responses may carry zero before authentication.
            guard state.expectedSessionId == 0 || header.sessionId == 0 || header.sessionId == state.expectedSessionId else {
                throw SMBCodecError.invalidValue(
                    "SMB response correlation mismatch session=\(header.sessionId)/\(state.expectedSessionId)"
                )
            }
        }
        if isInterim {
            return
        }
        if header.isAsync {
            guard let storedAsyncId = state.asyncId, header.asyncId == storedAsyncId else {
                throw SMBCodecError.invalidValue(
                    "SMB2 async final AsyncId mismatch \(header.asyncId.map(String.init) ?? "nil")/\(state.asyncId.map(String.init) ?? "no interim")"
                )
            }
        } else {
            guard state.asyncId == nil else {
                throw SMBCodecError.invalidValue("SMB2 sync final response after async interim (message id \(header.messageId))")
            }
            if state.cleanupFileId != nil || state.cleanupTreeIdentity != nil {
                guard header.treeId == state.expectedTreeId else {
                    throw SMBCodecError.invalidValue(
                        "SMB cleanup response correlation mismatch tree=\(header.treeId)/\(state.expectedTreeId)"
                    )
                }
            } else {
                guard state.expectedTreeId == 0 || header.treeId == 0 || header.treeId == state.expectedTreeId else {
                    throw SMBCodecError.invalidValue(
                        "SMB response correlation mismatch tree=\(header.treeId)/\(state.expectedTreeId)"
                    )
                }
            }
        }
    }

    private func verifyResponseProtection(
        _ frame: SMBReceivedFrame,
        header: SMB2Header
    ) throws -> SMBVerifiedResponseProtection {
        if frame.decryptedFromTransform {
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
            packet: frame.bytes,
            sender: .server
        )
        guard AESCCM.constantTimeEqual(expected, header.signature) else {
            throw SMBCodecError.invalidValue("SMB signature verification failed")
        }
        return .signature
    }

    private func verifyTransformResponseSessionId(
        _ frame: SMBReceivedFrame,
        header: SMB2Header
    ) throws {
        guard frame.transformSessionId != 0,
              header.sessionId == frame.transformSessionId else {
            throw SMBCodecError.invalidValue(
                "SMB3 transform inner session id mismatch \(header.sessionId)/\(frame.transformSessionId)"
            )
        }
    }

    private func commitResponseEffects(
        _ effects: SMBValidatedResponseBatch,
        generation: UInt64,
        deferReadPayloadDecode: Bool = false
    ) throws {
        switch effects {
        case .single(let effect):
            guard isGenerationActive(generation) else { return }
            // Validation and commit run in one actor turn with no suspension between them.
            // The slice validator already checked the pending identity and send phase.
            applyResponseEffect(effect, deferReadPayloadDecode: deferReadPayloadDecode)
        case .compound(let compoundEffects):
            try commitResponseEffects(
                compoundEffects,
                generation: generation,
                deferReadPayloadDecode: deferReadPayloadDecode
            )
        }
    }

    private func commitResponseEffects(
        _ effects: [SMBValidatedResponseEffect],
        generation: UInt64,
        deferReadPayloadDecode: Bool = false
    ) throws {
        guard isGenerationActive(generation) else { return }
        // Preflight every identity before any record or continuation changes. Actor isolation
        // and the non-suspending commit make rebinding impossible between validation and here.
        for effect in effects {
            try preflightResponseEffect(effect, generation: generation)
        }

        for effect in effects {
            applyResponseEffect(effect, deferReadPayloadDecode: deferReadPayloadDecode)
        }
    }

    private func preflightResponseEffect(
        _ effect: SMBValidatedResponseEffect,
        generation: UInt64
    ) throws {
        guard let identity = effect.requestIdentity else { return }
        guard let pending = pendingResponses[effect.messageId],
              pending.requestIdentity == identity,
              pending.generation == generation,
              pending.sendPhase != .registered else {
            throw SMBCodecError.invalidValue("SMB response request identity changed before commit")
        }
    }

    private func applyResponseEffect(
        _ effect: SMBValidatedResponseEffect,
        deferReadPayloadDecode: Bool
    ) {
        receivedPacketDispatchCountForTestingStorage += 1
        resumeReceivedPacketDispatchWaiters()
        guard let identity = effect.requestIdentity else {
            debugLine("discarded SMB response for unknown MessageId \(effect.messageId)")
            return
        }
        switch effect.kind {
        case .ignored:
            return
        case .interim(let asyncId, let pendingCount):
            guard var pending = pendingResponses[effect.messageId],
                  pending.requestIdentity == identity else { return }
            pending.asyncId = asyncId
            pending.pendingCount = pendingCount
            pendingResponses[effect.messageId] = pending
            if case .transfer(let ticket) = pending.completionTarget {
                _ = transitionTransferRequest(
                    ticket.transferIdentifier,
                    .wireStatusPending(ticket, asyncId: asyncId)
                )
            } else {
                updateActivePostAuthRecord(identity) { $0.wire = .statusPending(asyncId: asyncId) }
            }
            debugLine("\(pending.label) accepted interim STATUS_PENDING AsyncId=\(asyncId)")
        case .final(let asyncId, let pendingCount, let frame, let status, let sendPhase, let acceptedAt):
            guard advanceCleanupAtFinalAcceptance(messageId: effect.messageId, acceptedAt: acceptedAt) else {
                return
            }
            if let pending = pendingResponses[effect.messageId],
               pending.requestIdentity == identity,
               let timeoutIdentity = pending.timeoutIdentity,
               let responseDeadline = pending.responseDeadline,
               acceptedAt >= responseDeadline {
                requestDidTimeOut(
                    messageId: effect.messageId,
                    command: pending.expectedCommand,
                    generation: pending.generation,
                    identity: timeoutIdentity
                )
                return
            }
            lastFinalAcceptanceForTestingStorage = acceptedAt
            if let pending = pendingResponses[effect.messageId],
               pending.requestIdentity == identity,
               case .transfer(let ticket) = pending.completionTarget {
                _ = transitionTransferRequest(
                    ticket.transferIdentifier,
                    .wireFinalAccepted(ticket, at: acceptedAt, hasGrant: effect.credits != nil)
                )
            }
            if var pending = pendingResponses[effect.messageId],
               pending.requestIdentity == identity,
               pending.usesSenderLoop {
                let activeRecord = activePostAuthRequestRecords[identity]
                guard let activeRecord else { return }
                if let deadline = activeRecord.wireDrainDeadline, acceptedAt >= deadline {
                    pending.wireDrainExpired = true
                    if case .transfer(let ticket) = pending.completionTarget {
                        _ = transitionTransferRequest(
                            ticket.transferIdentifier,
                            .callerTerminal(ticket, state: .timedOut, wire: .sessionTerminal)
                        )
                    } else {
                        updateActivePostAuthRecord(identity) { $0.wire = .sessionTerminal }
                    }
                    if let timerIdentity = activeRecord.wireDrainTimerIdentity {
                        terminalWireDrainTimerIdentities.insert(timerIdentity)
                    }
                    pendingResponses[effect.messageId] = pending
                    beginWireDrainTerminalization(
                        timerIdentity: activeRecord.wireDrainTimerIdentity,
                        cause: "wire_drain_final_at_or_after_deadline",
                        error: SMBTransportError.timedOut
                    )
                    return
                }
                pending.asyncId = asyncId
                pending.pendingCount = pendingCount
                pending.finalSeen = true
                pending.acceptedFinalFrame = frame
                pending.acceptedFinalStatus = status
                if sendPhase == .sending {
                    pending.earlyReadPayloadLength = stopReadTransferForEarlyFinal(
                        pending.completionTarget,
                        frame: frame,
                        status: status,
                        at: acceptedAt
                    )
                    pending.earlyWriteResult = stopWriteTransferForEarlyFinal(
                        pending.completionTarget,
                        frame: frame,
                        status: status,
                        at: acceptedAt
                    )
                }
                if case .transfer = pending.completionTarget {
                    // Transfer wire state is projected through transitionTransferRequest above.
                } else {
                    activeRecord.wire = .finalAccepted
                    activeRecord.finalAcceptedAt = acceptedAt
                    if effect.credits != nil {
                        activeRecord.outstandingCreditGrantAcknowledgements += 1
                    }
                }
                if pending.cancelQueued {
                    queuedControlSends.removeAll { $0.requestIdentity == identity }
                    pending.cancelQueued = false
                    updateActivePostAuthRecord(identity) { $0.unselectedControlOwned = false }
                }
                pendingResponses[effect.messageId] = pending
                completeOperationBarrierIfWireWorkIsComplete(for: identity)
                completeOrdinaryDrainIfReady(
                    messageId: effect.messageId,
                    conditionCompletedAt: acceptedAt
                )
                return
            }
            if sendPhase == .sent {
                finishAcceptedFinal(
                    messageId: effect.messageId,
                    frame: frame,
                    status: status,
                    deferReadPayloadDecode: deferReadPayloadDecode
                )
                return
            }
            guard var pending = pendingResponses[effect.messageId],
                  pending.requestIdentity == identity else { return }
            pending.asyncId = asyncId
            pending.pendingCount = pendingCount
            pending.finalSeen = true
            pending.acceptedFinalFrame = frame
            pending.acceptedFinalStatus = status
            if sendPhase == .sending {
                pending.earlyReadPayloadLength = stopReadTransferForEarlyFinal(
                    pending.completionTarget,
                    frame: frame,
                    status: status,
                    at: acceptedAt
                )
                pending.earlyWriteResult = stopWriteTransferForEarlyFinal(
                    pending.completionTarget,
                    frame: frame,
                    status: status,
                    at: acceptedAt
                )
            }
            pendingResponses[effect.messageId] = pending
        }
    }

    private func advanceCleanupAtFinalAcceptance(
        messageId: UInt64,
        acceptedAt: ContinuousClock.Instant
    ) -> Bool {
        guard var pending = pendingResponses[messageId], pending.cleanupDeadlines != nil else { return true }
        let record = activePostAuthRequestRecords[pending.requestIdentity]
        let disposition = applyCleanupDeadlineEvent(
            .finalAccepted,
            at: acceptedAt,
            messageId: messageId,
            pending: &pending,
            record: record
        )
        return disposition != .terminal
    }

    @discardableResult
    private func applyCleanupDeadlineEvent(
        _ event: SMBCleanupDeadlineEvent,
        at eventTime: ContinuousClock.Instant,
        messageId: UInt64,
        pending: inout SMBPendingResponse,
        record: SMBSessionActiveRequestRecord?
    ) -> SMBCleanupDeadlineDisposition {
        guard let deadlines = pending.cleanupDeadlines else { return .beforeSoft }

        let fullSendCompletedAt: ContinuousClock.Instant?
        let sendOwnerRecoveredAt: ContinuousClock.Instant?
        if let record {
            fullSendCompletedAt = record.fullSendCompletedAt
            sendOwnerRecoveredAt = record.originalSendOwnerRecoveredAt
        } else if pending.sendPhase == .sent {
            // parkCleanupPendingForTesting models the already-sent legacy cleanup path.
            fullSendCompletedAt = deadlines.intentAt
            sendOwnerRecoveredAt = deadlines.intentAt
        } else {
            fullSendCompletedAt = nil
            sendOwnerRecoveredAt = nil
        }

        let disposition = deadlines.disposition(
            for: event,
            at: eventTime,
            fullSendCompletedAt: fullSendCompletedAt,
            finalAcceptedAt: record?.finalAcceptedAt,
            sendOwnerRecoveredAt: sendOwnerRecoveredAt
        )
        switch disposition {
        case .beforeSoft:
            break
        case .completedBeforeSoft:
            clearCleanupSoftDeadline(messageId: messageId, pending: &pending, record: record)
        case .draining, .completedAfterSoft:
            enterCleanupDrain(messageId: messageId, pending: &pending, record: record, deadlines: deadlines)
        case .terminal:
            if let record { record.wire = .sessionTerminal }
            pendingResponses[messageId] = pending
            beginSessionFaultTerminalization(
                cause: "cleanup_deadline_at_or_after_fixed_boundary",
                error: SMBTransportError.timedOut
            )
        }
        return disposition
    }

    private func clearCleanupSoftDeadline(
        messageId: UInt64,
        pending: inout SMBPendingResponse,
        record: SMBSessionActiveRequestRecord?
    ) {
        record?.cleanupTimeoutTask?.cancel()
        if let record {
            record.cleanupTimeoutTask = nil
            record.cleanupTimeoutIdentity = nil
        }
        pending.cleanupTimeoutTask?.cancel()
        pending.cleanupTimeoutTask = nil
        pending.cleanupTimeoutIdentity = nil
        if let tree = pending.cleanupTreeIdentity,
           var intent = treeCleanupIntents[tree], intent.owner == pending.requestIdentity {
            intent.timeoutTask?.cancel()
            intent.timeoutTask = nil
            intent.timeoutIdentity = nil
            treeCleanupIntents[tree] = intent
        }
        pendingResponses[messageId] = pending
    }

    private func enterCleanupDrain(
        messageId: UInt64,
        pending: inout SMBPendingResponse,
        record: SMBSessionActiveRequestRecord?,
        deadlines: SMBCleanupDeadlines
    ) {
        let owner = pending.requestIdentity
        clearCleanupSoftDeadline(messageId: messageId, pending: &pending, record: record)
        pending.cleanupTombstone = true
        let shouldResumeCaller = !pending.continuationResumed
        pending.continuationResumed = true
        record?.caller = .timedOut
        if let fileId = pending.cleanupFileId {
            transitionCleanupLedger(fileId, owner: owner, .beginDrain(messageId: messageId))
        }
        if let tree = pending.cleanupTreeIdentity {
            _ = transitionTreeCleanupLedger(tree, owner: owner, event: .beginDrain(messageId: messageId))
        }
        if pending.cleanupDrainIdentity == nil {
            let timerIdentity = UUID()
            pending.cleanupDrainIdentity = timerIdentity
            pending.cleanupDrainTask = startCleanupHardDeadline(
                messageId: messageId,
                owner: owner,
                timerIdentity: timerIdentity,
                deadlines: deadlines
            )
        }
        pendingResponses[messageId] = pending
        if shouldResumeCaller {
            resolvePendingCompletion(
                pending.completionTarget,
                with: .failure(SMBTransportError.timedOut)
            )
        }
        cleanupSoftDeadlineAppliedHookForTesting?()
    }

    private func stopReadTransferForEarlyFinal(
        _ target: SMBPendingResponseCompletionTarget,
        frame: SMBReceivedFrame,
        status: UInt32,
        at acceptedAt: ContinuousClock.Instant
    ) -> UInt32? {
        guard case .transfer(let ticket) = target,
              let state = readTransfers[ticket.transferIdentifier],
              ticket.epoch == state.window.epoch else {
            return nil
        }

        if status == SMB2Status.endOfFile {
            stopReadTransfer(
                state,
                for: .readBoundary(
                    offset: ticket.offset,
                    requestedLength: ticket.requestedLength,
                    receivedLength: 0
                ),
                at: acceptedAt
            )
            return nil
        }
        guard status == SMB2Status.success else {
            do {
                try SMBErrorMapper.throwIfFailure(status: status, operation: "READ")
                stopReadTransfer(
                    state,
                    for: .readBoundary(
                        offset: ticket.offset,
                        requestedLength: ticket.requestedLength,
                        receivedLength: 0
                    ),
                    at: acceptedAt
                )
            } catch {
                stopReadTransfer(state, for: .offsetFailure(offset: ticket.offset, error: error), at: acceptedAt)
            }
            return nil
        }

        do {
            let payloadLength = try SMB2Read.responsePayloadLength(frame.bytes)
            guard payloadLength <= Int(ticket.requestedLength) else {
                throw SMBCodecError.invalidValue("SMB read returned more data than requested")
            }
            if payloadLength < Int(ticket.requestedLength) {
                stopReadTransfer(
                    state,
                    for: .readBoundary(
                        offset: ticket.offset,
                        requestedLength: ticket.requestedLength,
                        receivedLength: UInt32(payloadLength)
                    ),
                    at: acceptedAt
                )
            }
            return UInt32(payloadLength)
        } catch {
            stopReadTransfer(state, for: .offsetFailure(offset: ticket.offset, error: error), at: acceptedAt)
            return nil
        }
    }

    private func resolvePendingCompletion(
        _ target: SMBPendingResponseCompletionTarget,
        with result: Result<SMBReceivedFrame, Error>
    ) {
        switch target {
        case .transaction(let continuation):
            switch result {
            case .success(let frame):
                continuation.resume(returning: frame)
            case .failure(let error):
                continuation.resume(throwing: error)
            }
        case .transfer(let ticket):
            switch result {
            case .success:
                break
            case .failure(let error):
                failTransferRequest(ticket, error: error)
            }
        }
    }

    private func finishAcceptedFinal(
        messageId: UInt64,
        frame: SMBReceivedFrame,
        status: UInt32,
        deferReadPayloadDecode: Bool = false,
        prevalidatedReadPayloadLength: UInt32? = nil,
        prevalidatedWriteResult: SMBTransferFinalResult? = nil
    ) {
        if let pending = pendingResponses[messageId], pending.usesSenderLoop {
            guard let activeRecord = activePostAuthRequestRecords[pending.requestIdentity] else { return }
            let wireDrainSatisfied: Bool
            if activeRecord.wireDrainDeadline == nil {
                wireDrainSatisfied = true
            } else {
                wireDrainSatisfied = pending.wireDrainCompleted
            }
            guard
                  pending.sendPhase == .sent,
                  activeRecord.send == .fullySent,
                  activeRecord.wire == .finalAccepted,
                  !pending.cancelQueued,
                  !pending.cancelSendOwned,
                  !activeRecord.unselectedControlOwned,
                  !activeRecord.originalSendOwned,
                  !activeRecord.selectedCancelOwned,
                  wireDrainSatisfied else {
                return
            }
        }
        if let pending = pendingResponses[messageId] {
            updateActivePostAuthRecord(pending.requestIdentity) {
                if $0.caller == .pending { $0.caller = .success }
            }
        }
        guard var pending = removePendingResponse(messageId: messageId) else { return }
        pending.timeoutTask?.cancel()
        pending.cleanupTimeoutTask?.cancel()
        pending.cleanupDrainTask?.cancel()
        pending.wireDrainTask?.cancel()
        if let cleanupFileId = pending.cleanupFileId {
            transitionCleanupLedger(
                cleanupFileId,
                owner: pending.requestIdentity,
                .finalResponse(messageId: messageId, succeeded: status == SMB2Status.success)
            )
            softExpiredCleanupOwners.remove(pending.requestIdentity)
        }
        if let cleanupTree = pending.cleanupTreeIdentity {
            _ = transitionTreeCleanupLedger(
                cleanupTree,
                owner: pending.requestIdentity,
                event: .finalResponse(messageId: messageId, succeeded: status == SMB2Status.success)
            )
            _ = transitionTreeLifecycle(
                cleanupTree,
                owner: pending.requestIdentity,
                event: status == SMB2Status.success ? .retire : .retireUnknown
            )
            if status == SMB2Status.success {
                _ = transitionCleanupLedger(
                    nil,
                    owner: pending.requestIdentity,
                    .treeDisconnected(cleanupTree)
                )
            }
            finishTreeCleanupIntent(
                cleanupTree,
                owner: pending.requestIdentity,
                forgetRetired: status == SMB2Status.success
            )
        }
        if !pending.continuationResumed {
            pending.continuationResumed = true
            if case .transfer(let ticket) = pending.completionTarget {
                if writeTransfers[ticket.transferIdentifier] != nil {
                    completeWriteTransferRequest(
                        ticket,
                        frame: frame,
                        status: status,
                        prevalidatedResult: prevalidatedWriteResult ?? pending.earlyWriteResult
                    )
                } else {
                    completeReadTransferRequest(
                        ticket,
                        frame: frame,
                        status: status,
                        deferPayloadDecode: deferReadPayloadDecode,
                        prevalidatedPayloadLength: prevalidatedReadPayloadLength
                    )
                }
            } else {
                resolvePendingCompletion(pending.completionTarget, with: .success(frame))
            }
        }
    }

    private func dispatchReceivedPacket(_ frame: SMBReceivedFrame) async throws {
        guard isGenerationActive(frame.generation) else { return }
        let effects = try validateResponseFrame(frame)
        try commitResponseEffects(effects, generation: frame.generation)
        await completeReadyOperationBarriers()
    }

    private func markSendStarted(messageId: UInt64, generation: UInt64) -> Bool {
        guard isGenerationActive(generation),
              var pending = pendingResponses[messageId],
              pending.generation == generation else {
            return false
        }
        pending.sendPhase = .sending
        pendingResponses[messageId] = pending
        if case .transfer(let ticket) = pending.completionTarget {
            transferSendStarted(ticket)
        }
        return true
    }

    private func sendDidSucceed(messageId: UInt64, generation: UInt64) async {
        if pendingResponses[messageId]?.usesSenderLoop == true {
            _ = markRequestSent(messageId: messageId, generation: generation)
            return
        }
        let target = reconcileSuccessfulSend(messageId: messageId, generation: generation)
        guard let target else { return }
        if let pending = pendingResponses[messageId], pending.usesSenderLoop {
            completeOrdinaryDrainIfReady(
                messageId: messageId,
                conditionCompletedAt: sessionTime.now()
            )
            return
        }
        do {
            _ = try await sendCancelWithoutGate(target: target, generation: generation)
        } catch {
            handleCancelSendFailure(error, generation: generation)
        }
    }

    /// Reconcile the full-send callback with receive correlation already bound to this
    /// RequestIdentity. An accepted early final is released only at this caller gate.
    private func reconcileSuccessfulSend(messageId: UInt64, generation: UInt64) -> SMB2Cancel.Target? {
        guard isGenerationActive(generation) else { return nil }
        let target = markRequestSent(messageId: messageId, generation: generation)
        if hasReaderEligibleResponseOutstanding {
            startReaderIfNeeded(generation: generation)
        } else {
            makeReaderDormantIfIdle(generation: generation)
        }
        return target
    }

    @discardableResult
    private func markRequestSent(messageId: UInt64, generation: UInt64) -> SMB2Cancel.Target? {
        guard isGenerationActive(generation),
              var pending = pendingResponses[messageId],
              pending.generation == generation else { return nil }
        var originalOwnerRecoveredAt: ContinuousClock.Instant?
        if pending.usesSenderLoop,
           let activeRecord = activePostAuthRequestRecords[pending.requestIdentity] {
            let ownerRecoveredAt = sessionTime.now()
            originalOwnerRecoveredAt = ownerRecoveredAt
            if pending.cleanupDeadlines != nil {
                let disposition = applyCleanupDeadlineEvent(
                    .sendOwnerRecovered,
                    at: ownerRecoveredAt,
                    messageId: messageId,
                    pending: &pending,
                    record: activeRecord
                )
                if disposition == .terminal { return nil }
            }
            activeRecord.originalSendOwnerRecoveredAt = ownerRecoveredAt
            if let deadline = activeRecord.wireDrainDeadline, ownerRecoveredAt >= deadline {
                pending.wireDrainExpired = true
                updateActivePostAuthRecord(pending.requestIdentity) { $0.wire = .sessionTerminal }
                if let timerIdentity = activeRecord.wireDrainTimerIdentity {
                    terminalWireDrainTimerIdentities.insert(timerIdentity)
                }
                pendingResponses[messageId] = pending
                beginWireDrainTerminalization(
                    timerIdentity: activeRecord.wireDrainTimerIdentity,
                    cause: "wire_drain_original_owner_after_deadline",
                    error: SMBTransportError.timedOut
                )
                return nil
            }
        }
        let isTransferRequest: Bool
        if case .transfer = pending.completionTarget {
            isTransferRequest = true
        } else {
            isTransferRequest = false
        }
        if pending.usesSenderLoop,
           pending.cleanupFileId == nil,
           pending.cleanupTreeIdentity == nil,
           requestTimeout == nil,
           !isTransferRequest {
            requestSentCountForTestingStorage += 1
            pending.sendPhase = .sent
            if let activeRecord = activePostAuthRequestRecords[pending.requestIdentity] {
                activeRecord.send = .fullySent
                activeRecord.originalSendOwned = false
            }
            pendingResponses[messageId] = pending
            completeOperationBarrierIfWireWorkIsComplete(for: pending.requestIdentity)
            resumeRequestSentCountWaiters()
            completeOrdinaryDrainIfReady(
                messageId: messageId,
                conditionCompletedAt: ownerRecoveryDecisionTime(originalOwnerRecoveredAt)
            )
            return nil
        }
        requestSentCountForTestingStorage += 1
        pending.sendPhase = .sent
        if pending.usesSenderLoop {
            if case .transfer = pending.completionTarget {
                // Transfer send ownership is updated only by transitionTransferRequest.
            } else {
                updateActivePostAuthRecord(pending.requestIdentity) {
                    $0.send = .fullySent
                    $0.originalSendOwned = false
                }
            }
        }
        pendingResponses[messageId] = pending
        completeOperationBarrierIfWireWorkIsComplete(for: pending.requestIdentity)
        resumeRequestSentCountWaiters()
        if case .transfer(let ticket) = pending.completionTarget {
            let transferStopped: Bool
            if let readState = readTransfers[ticket.transferIdentifier] {
                transferStopped = readState.window.isStopped
            } else if let writeState = writeTransfers[ticket.transferIdentifier] {
                transferStopped = writeState.window.isStopped
            } else {
                transferStopped = false
            }
            let acceptedAt: ContinuousClock.Instant?
            if requestTimeout != nil || transferStopped == true {
                acceptedAt = sessionTime.now()
            } else {
                acceptedAt = nil
            }
            let responseDeadline: ContinuousClock.Instant? = requestTimeout.flatMap { timeout in
                guard !pending.finalSeen else { return nil }
                return acceptedAt.map { $0.advanced(by: timeout) }
            }
            transferFullySent(ticket, responseDeadline: responseDeadline, at: acceptedAt)
        }
        if pending.finalSeen,
           let frame = pending.acceptedFinalFrame,
           let status = pending.acceptedFinalStatus {
            if pending.usesSenderLoop {
                completeOrdinaryDrainIfReady(
                    messageId: messageId,
                    conditionCompletedAt: ownerRecoveryDecisionTime(originalOwnerRecoveredAt)
                )
                return nil
            }
            let deferReadPayloadDecode: Bool
            if case .transfer(let ticket) = pending.completionTarget,
               readTransfers[ticket.transferIdentifier] != nil {
                deferReadPayloadDecode = true
            } else { deferReadPayloadDecode = false }
            finishAcceptedFinal(
                messageId: messageId,
                frame: frame,
                status: status,
                deferReadPayloadDecode: deferReadPayloadDecode,
                prevalidatedReadPayloadLength: pending.earlyReadPayloadLength,
                prevalidatedWriteResult: pending.earlyWriteResult
            )
            return nil
        }
        if pending.cleanupFileId != nil || pending.cleanupTreeIdentity != nil {
            // A full send stays in `sending` until the absolute soft deadline. The deadline
            // transition alone creates the caller tombstone and hard-drain timer.
        } else if pending.cancellationRequested {
            // Keep the cancellation tombstone: a later interim must still be able to
            // store its AsyncId so the final response can be correlated (issues/078).
        } else if pending.requestTimeoutPolicy.isEligible, let requestTimeout {
            let command = pending.expectedCommand
            let identity = UUID()
            let responseDeadline = sessionTime.now().advanced(by: requestTimeout)
            pending.responseDeadline = responseDeadline
            pending.timeoutIdentity = identity
            pending.timeoutTask = startRequestTimeout(
                messageId: messageId,
                command: command,
                generation: generation,
                identity: identity,
                deadline: responseDeadline
            )
        }
        pendingResponses[messageId] = pending
        if pending.usesSenderLoop {
            completeOrdinaryDrainIfReady(
                messageId: messageId,
                conditionCompletedAt: ownerRecoveryDecisionTime(originalOwnerRecoveredAt)
            )
            return nil
        }
        guard pendingResponses[messageId]?.cancellationRequested == true else {
            return nil
        }
        if let asyncId = pendingResponses[messageId]?.asyncId {
            return .async(messageId: messageId, asyncId: asyncId)
        }
        return .sync(messageId: messageId)
    }

    private func ownerRecoveryDecisionTime(_ captured: ContinuousClock.Instant?) -> ContinuousClock.Instant {
        if let captured { return captured }
        return sessionTime.now()
    }

    private func requestDidTimeOut(messageId: UInt64, command: UInt16, generation: UInt64, identity: UUID) {
        // Check eligibility before removal: cancellation may invalidate a timer whose
        // callback is already queued for actor delivery.
        guard isGenerationActive(generation),
              let current = pendingResponses[messageId],
              current.generation == generation,
              current.timeoutIdentity == identity,
              !current.continuationResumed,
              !current.cleanupTombstone else {
            return
        }
        if let deadline = current.responseDeadline {
            let now = sessionTime.now()
            if now < deadline {
                var pending = current
                pending.timeoutTask = startRequestTimeout(
                    messageId: messageId,
                    command: command,
                    generation: generation,
                    identity: identity,
                    deadline: deadline
                )
                pendingResponses[messageId] = pending
                return
            }
        }
        if case .transfer(let ticket) = current.completionTarget {
            _ = transitionTransferRequest(
                ticket.transferIdentifier,
                .callerTerminal(ticket, state: .timedOut, wire: .sessionTerminal)
            )
        } else {
            updateActivePostAuthRecord(current.requestIdentity) {
                $0.caller = .timedOut
                $0.wire = .sessionTerminal
            }
        }
        guard var pending = removePendingResponse(messageId: messageId) else { return }
        pending.timeoutTask?.cancel()
        pending.timeoutTask = nil
        pending.timeoutIdentity = nil
        pending.continuationResumed = true
        SMBPerfLog.line(
            "[wire] request_timeout session=\(diagnosticSessionId) message_id=\(messageId) " +
                "command=\(command) send_started=\(pending.sendPhase == .registered ? 0 : 1)"
        )
        resolvePendingCompletion(
            pending.completionTarget,
            with: .failure(SMBTransportError.timedOut)
        )
        // A timed-out sent MessageId cannot be abandoned while the connection remains usable:
        // closing the whole session avoids creating a CommandSequenceWindow hole. Credits are
        // deliberately not refunded because the request reached the wire.
        beginSessionFaultTerminalization(cause: "request_timeout", error: SMBTransportError.timedOut)
        requestTimeoutCompletionCountForTestingStorage += 1
    }

    private func failPendingResponse(messageId: UInt64, error: Error) {
        guard var pending = pendingResponses[messageId] else { return }
        if case .transfer(let ticket) = pending.completionTarget {
            let callerState: SMBRequestCallerState
            if error is CancellationError {
                callerState = .cancelled
            } else if let transportError = error as? SMBTransportError, transportError == .timedOut {
                callerState = .timedOut
            } else {
                callerState = .transportError
            }
            _ = transitionTransferRequest(
                ticket.transferIdentifier,
                .callerTerminal(
                    ticket,
                    state: callerState,
                    wire: error is CancellationError ? nil : .sessionTerminal
                )
            )
        }
        pending.timeoutTask?.cancel()
        pending.timeoutTask = nil
        pending.timeoutIdentity = nil
        if pending.sendPhase != .registered {
            if error is CancellationError {
                pending.cancellationRequested = true
                pendingResponses[messageId] = pending
            } else {
                removePendingResponse(messageId: messageId)
            }
        } else {
            removePendingResponse(messageId: messageId)
            pending.sendTask?.cancel()
        }
        // Cancellation releases the caller but the wire response is unfinished — retain the
        // same record until its final response so it can keep correlating late frames.
        if !pending.continuationResumed {
            pending.continuationResumed = true
            resolvePendingCompletion(pending.completionTarget, with: .failure(error))
            if pending.sendPhase != .registered, pending.cancellationRequested {
                pendingResponses[messageId] = pending
                if ordinaryCancellationTombstoneCount > Self.maxCancellationTombstones {
                    beginSessionFaultTerminalization(
                        cause: "cancel_tombstone_limit",
                        error: SMBCodecError.invalidValue("SMB cancelled request tombstone limit exceeded")
                    )
                }
            }
        }
    }

    private var ordinaryCancellationTombstoneCount: Int {
        pendingResponses.values.filter {
            $0.cleanupFileId == nil && $0.cancellationRequested && $0.continuationResumed
        }.count
    }

    /// Resolves the CANCEL form in the same actor turn that observes the cancellation:
    /// if an interim already stored an AsyncId the async form is required, otherwise sync.
    /// The decision is atomic (no suspension between reading the pending state and
    /// choosing the form) and at most one CANCEL is ever produced per request; however
    /// the actual send suspends afterwards, so an interim processed in that window can
    /// make an already-decided sync CANCEL stale on the wire. That is harmless: servers
    /// fall back to MessageId lookup for sync CANCEL (MS-SMB2 §3.3.5.16).
    private func cancelInFlightRequest(messageId: UInt64, generation: UInt64) -> SMB2Cancel.Target? {
        guard isGenerationActive(generation),
              let pending = pendingResponses[messageId],
              pending.generation == generation,
              !pending.cancellationRequested else { return nil }
        let wasSent = pending.sendPhase == .sent
        let asyncId = pendingResponses[messageId]?.asyncId
        failPendingResponse(messageId: messageId, error: CancellationError())
        guard wasSent, isGenerationActive(generation) else { return nil }
        if let asyncId {
            return .async(messageId: messageId, asyncId: asyncId)
        }
        return .sync(messageId: messageId)
    }

    private func failAllPendingResponses(error: Error) {
        let pending = pendingResponses
        let queued = queuedPostAuthRequests
        queuedPostAuthRequests.removeAll()
        queuedControlSends.removeAll()
        let livePending = pending.filter { !$0.value.continuationResumed }
        if SMBPerfLog.effectiveIsEnabled {
            let details = livePending.sorted { $0.key < $1.key }.prefix(16).map {
                "\($0.key):\($0.value.expectedCommand):\($0.value.continuationResumed ? 1 : 0)"
            }
            let remaining = livePending.count - details.count
            let detail = details.joined(separator: ",") + (remaining > 0 ? ",(+\(remaining) more)" : "")
            // `resumed` counts cancellation tombstones (already-resumed records kept for
            // late-frame correlation). Losing that number makes a post-mortem unable to tell
            // "no victims" from "all victims were already cancelled".
            let resumed = pending.count - livePending.count
            SMBPerfLog.line("[wire] victim session=\(diagnosticSessionId) count=\(pending.count) resumed=\(resumed) pending=\(livePending.count) detail=\(detail)")
        }
        pendingResponses.removeAll()
        pendingMessageIdByIdentity.removeAll()
        resumeCancelledRequestDrainWaiters()
        cancelledBeforeEnqueue.removeAll()
        for identity in Array(activePostAuthRequestRecords.keys) {
            guard activePostAuthRequestRecords[identity]?.transferOwner == nil else { continue }
            updateActivePostAuthRecord(identity) { record in
                if record.caller == .pending {
                    record.caller = error is CancellationError ? .cancelled : .transportError
                }
                if case .notStarted = record.send { record.send = .neverSubmitted }
                record.wire = .sessionTerminal
                record.credit = .discardedOnTerminal
                record.queuedRequestOwned = false
                record.unselectedControlOwned = false
            }
            completeOperationBarrierIfWireWorkIsComplete(for: identity)
        }
        for item in queued {
            failQueuedPostAuthRequest(item, error: error)
        }
        for var waiter in pending.values {
            waiter.timeoutTask?.cancel()
            waiter.cleanupTimeoutTask?.cancel()
            waiter.cleanupDrainTask?.cancel()
            if waiter.wireDrainExpired, let timerIdentity = waiter.wireDrainIdentity {
                terminalWireDrainTimerIdentities.insert(timerIdentity)
            } else {
                waiter.wireDrainTask?.cancel()
            }
            // A cancelled tombstone may still own a blocked send task. It must be cancelled
            // even though its continuation has already been resumed.
            waiter.sendTask?.cancel()
            // A cancellation tombstone may have already resumed its continuation;
            // wire failure must not resume it a second time.
            if waiter.continuationResumed { continue }
            waiter.continuationResumed = true
            // failAllPendingResponses is only reached after the receive side has
            // declared the shared wire dead. Cancelling a send that already started
            // is therefore safe: the transport/socket is being torn down as a unit,
            // and it prevents a blocked send task from surviving session failure.
            resolvePendingCompletion(waiter.completionTarget, with: .failure(error))
        }
        // Credit waiters are only ever resumed by grants from received responses; once the
        // receive path is dead they must be drained too (issues/010 §B invariant: every
        // session-owned continuation is resumed by some terminal event).
        if creditFailureTask == nil {
            let creditWindow = creditWindow
            let executor = sessionExecutor
            creditFailureTask = Task(executorPreference: executor) {
                executor.recordExecutionContextForTesting(.creditFailureTask)
                await creditWindow.failAllWaiters(error)
            }
        }
    }

    private func failWire(error: Error, recordFirstFault: Bool = true) {
        let firstFault = wireFailure == nil
        let failure = wireFailure ?? error
        wireFailure = failure
        if firstFault, recordFirstFault {
            SMBPerfLog.line("[wire] first_fault session=\(diagnosticSessionId) error=\(Self.diagnosticError(error))")
        }
        resumeAllTestingCountWaiters()
        failAllPendingResponses(error: failure)
        markReadTransfersSessionFailure(failure)
        markWriteTransfersSessionFailure(failure)
    }

    /// Reads the non-Sendable write transfer state outside `||`: its autoclosures would capture
    /// `state`, which the Linux Swift 6.2 compiler rejects (SendingRisksDataRace).
    private func isWriteTransferAdmissionBlocked(
        _ state: SMBSessionWriteTransfer,
        at now: ContinuousClock.Instant
    ) -> Bool {
        if state.window.isStopped { return true }
        if let deadline = state.operationDeadline, now >= deadline { return true }
        return !isGenerationActive(state.generation)
    }

    private func isGenerationActive(_ generation: UInt64) -> Bool {
        readerLifecycle.activeGeneration == generation && wireFailure == nil
    }

    private func reserveCredit(
        _ packet: [UInt8],
        generation: UInt64,
        treeIdentity: SMBTreeIdentity? = nil,
        requestIdentity: SMBRequestIdentity? = nil,
        cancellationToken: SMBTreeCreditCancellationToken? = nil
    ) async throws -> UInt16 {
        guard isGenerationActive(generation) else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        // The packet was produced by our own encoders; a decode failure means an internal
        // bug. Failing here keeps the credit window in sync with what is actually sent —
        // a silent charge=1 fallback would drift the window against the embedded
        // CreditCharge (issues/012).
        let header = try SMB2Header.decode(packet)
        // MS-SMB2 §3.2.4.1.2: CANCEL is exempt from the credit window — it must go out
        // while the request it cancels still holds the window (e.g. a parked CHANGE_NOTIFY
        // owns the last credit); gating it here would deadlock the cancellation path.
        if header.command == SMB2Commands.cancel {
            return 0
        }
        // MS-SMB2 §3.2.4.1.2: CreditCharge 0 and 1 both consume one credit. Reserving 0
        // would let charge-0 requests inflate the window (each response still grants), so
        // the effective charge is what gets reserved and later refunded on send failure.
        let effectiveCharge = max(1, header.creditCharge)
        let fastReservation: UInt32?
        if let treeIdentity, let requestIdentity {
            if let cancellationToken {
                fastReservation = creditWindow.reserveIfAvailable(
                    charge: effectiveCharge,
                    treeIdentity: treeIdentity,
                    requestIdentity: requestIdentity,
                    cancellationToken: cancellationToken
                )
            } else {
                fastReservation = creditWindow.reserveIfAvailable(
                    charge: effectiveCharge,
                    treeIdentity: treeIdentity,
                    requestIdentity: requestIdentity
                )
            }
        } else {
            fastReservation = creditWindow.reserveIfAvailable(charge: effectiveCharge)
        }
        if fastReservation != nil {
            sessionExecutor.recordExecutionContextForTesting(.creditReservationFastPath)
            debugLine("SMB credit charge=\(effectiveCharge) balance=\(creditWindow.balanceSnapshot)")
            return effectiveCharge
        }
        let balance: UInt32
        if let treeIdentity, let requestIdentity {
            let scopedToken: SMBTreeCreditCancellationToken
            if let cancellationToken {
                scopedToken = cancellationToken
            } else {
                scopedToken = SMBTreeCreditCancellationToken(
                    tree: treeIdentity,
                    request: requestIdentity,
                    refundInterleavingHookForTesting: cleanupCreditRefundInterleavingHookForTesting
                )
                activePostAuthRequestRecords[requestIdentity]?.creditCancellationToken = scopedToken
            }
            balance = try await creditWindow.reserve(
                charge: effectiveCharge,
                treeIdentity: treeIdentity,
                requestIdentity: requestIdentity,
                cancellationToken: scopedToken
            )
        } else {
            balance = try await creditWindow.reserve(
                charge: effectiveCharge,
                messageId: header.messageId,
                command: header.command
            )
        }
        guard isGenerationActive(generation) else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        debugLine("SMB credit charge=\(effectiveCharge) balance=\(balance)")
        return effectiveCharge
    }

    private func claimOrReserveCredit(
        _ packet: [UInt8],
        header suppliedHeader: SMB2Header? = nil,
        generation: UInt64,
        creditReservation: SMBPreReservedCredit?,
        treeIdentity: SMBTreeIdentity? = nil,
        requestIdentity: SMBRequestIdentity? = nil,
        cancellationToken: SMBTreeCreditCancellationToken? = nil
    ) async throws -> UInt16 {
        guard let creditReservation else {
            return try await reserveCredit(
                packet,
                generation: generation,
                treeIdentity: treeIdentity,
                requestIdentity: requestIdentity,
                cancellationToken: cancellationToken
            )
        }
        guard isGenerationActive(generation) else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        let header: SMB2Header
        if let suppliedHeader {
            header = suppliedHeader
        } else {
            header = try SMB2Header.decode(packet)
        }
        guard header.command == SMB2Commands.read || header.command == SMB2Commands.write else {
            throw SMBCodecError.invalidValue("pre-reserved credits are valid only for variable-length READ/WRITE")
        }
        let charge = max(1, header.creditCharge)
        guard charge <= creditReservation.charge else {
            throw SMBCodecError.invalidValue("variable-length request exceeds its reserved SMB credits")
        }
        guard let unusedCharge = creditReservation.claim(for: charge) else {
            throw CancellationError()
        }
        if unusedCharge > 0 {
            await refundCredit(charge: unusedCharge)
        }
        guard isGenerationActive(generation) else {
            await refundCredit(charge: charge)
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        return charge
    }

    private func reserveVariableCredit(
        maximumPayloadLength: UInt32,
        command: UInt16,
        generation: UInt64,
        treeIdentity: SMBTreeIdentity?,
        requestIdentity: SMBRequestIdentity
    ) async throws -> SMBPreReservedCredit {
        guard maximumPayloadLength > 0, isGenerationActive(generation) else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        guard let treeIdentity else {
            throw SMBError.treeUnavailable(treeId: 0, operation: command == SMB2Commands.read ? "READ" : "WRITE")
        }
        let operation = command == SMB2Commands.read ? "READ" : "WRITE"
        try validateTreeAdmission(
            treeId: treeIdentity.treeId,
            command: command,
            operation: operation,
            owner: requestIdentity,
            cleanupTreeIdentity: nil
        )
        let maximumCharge = SMB2Credit.charge(forPayloadLength: UInt64(maximumPayloadLength))
        let charge: UInt16
        if let immediateCharge = creditWindow.reserveUpToIfAvailable(
            maximumCharge: maximumCharge,
            treeIdentity: treeIdentity,
            requestIdentity: requestIdentity
        ) {
            sessionExecutor.recordExecutionContextForTesting(.creditReservationFastPath)
            charge = immediateCharge
        } else {
            let cancellationToken = SMBTreeCreditCancellationToken(tree: treeIdentity, request: requestIdentity)
            treeCreditPreparations[requestIdentity] = SMBTreeCreditPreparation(
                treeIdentity: treeIdentity,
                cancellationToken: cancellationToken
            )
            do {
                charge = try await creditWindow.reserveUpTo(
                    maximumCharge: maximumCharge,
                    treeIdentity: treeIdentity,
                    requestIdentity: requestIdentity,
                    cancellationToken: cancellationToken
                )
            } catch {
                if cancellationToken.isCancelled || treeLifecycle[treeIdentity] != nil {
                    treeCreditPreparations.removeValue(forKey: requestIdentity)
                    completeOperationBarrierIfWireWorkIsComplete(
                        for: requestIdentity,
                        progress: .precommitRetirementSettled
                    )
                    await completeReadyOperationBarriers()
                    throw SMBError.treeUnavailable(treeId: treeIdentity.treeId, operation: operation)
                }
                treeCreditPreparations.removeValue(forKey: requestIdentity)
                completeOperationBarrierIfWireWorkIsComplete(
                    for: requestIdentity,
                    progress: .precommitRetirementSettled
                )
                await completeReadyOperationBarriers()
                throw error
            }
            if treeLifecycle[treeIdentity] != nil {
                await refundCredit(charge: charge)
                treeCreditPreparations.removeValue(forKey: requestIdentity)
                completeOperationBarrierIfWireWorkIsComplete(
                    for: requestIdentity,
                    progress: .precommitRetirementSettled
                )
                await completeReadyOperationBarriers()
                throw SMBError.treeUnavailable(treeId: treeIdentity.treeId, operation: operation)
            }
            treeCreditPreparations.removeValue(forKey: requestIdentity)
            return SMBPreReservedCredit(
                charge: charge,
                treeIdentity: treeIdentity,
                requestIdentity: requestIdentity,
                cancellationToken: cancellationToken
            )
        }
        guard isGenerationActive(generation) else {
            await refundCredit(charge: charge)
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        guard treeLifecycle[treeIdentity] == nil else {
            await refundCredit(charge: charge)
            throw SMBError.treeUnavailable(treeId: treeIdentity.treeId, operation: operation)
        }
        return SMBPreReservedCredit(
            charge: charge,
            treeIdentity: treeIdentity,
            requestIdentity: requestIdentity
        )
    }

    private func refundUnclaimedCredit(_ reservation: SMBPreReservedCredit) async {
        if let charge = reservation.releaseUnclaimed() {
            await refundCredit(charge: charge)
        }
    }

    private func reserveTransferCredit(
        maximumCharge: UInt16,
        waitIfUnavailable: Bool,
        command: UInt16,
        treeId: UInt32,
        generation: UInt64,
        requestIdentity: SMBRequestIdentity
    ) async throws -> SMBTransferCreditPreparation {
        guard isGenerationActive(generation),
              let treeIdentity = treeIdentityByTreeId[treeId] ?? ensureTreeIdentity(treeId: treeId) else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        let operation = command == SMB2Commands.read ? "READ" : "WRITE"
        try validateTreeAdmission(
            treeId: treeId,
            command: command,
            operation: operation,
            owner: requestIdentity,
            cleanupTreeIdentity: nil
        )

        let shouldRegisterRetirementToken = waitIfUnavailable
        if waitIfUnavailable, let hook = transferCreditSnapshotHookForTesting {
            let observedBalance = creditWindow.balanceSnapshot
            await hook(treeIdentity, observedBalance)
        }
        try validateTreeAdmission(
            treeId: treeId,
            command: command,
            operation: operation,
            owner: requestIdentity,
            cleanupTreeIdentity: nil
        )

        if waitIfUnavailable,
           let reservation = creditWindow.reserveUpToIfAvailableWithBalance(
               maximumCharge: maximumCharge,
               treeIdentity: treeIdentity,
               requestIdentity: requestIdentity
           ) {
            sessionExecutor.recordExecutionContextForTesting(.creditReservationFastPath)
            return SMBTransferCreditPreparation(
                charge: reservation.charge,
                balance: reservation.balance,
                requestIdentity: requestIdentity,
                treeIdentity: treeIdentity,
                cancellationToken: nil
            )
        }

        let cancellationToken: SMBTreeCreditCancellationToken?
        if shouldRegisterRetirementToken {
            let grantAcceptanceGate: (@Sendable (UInt16) -> Task<Void, Never>?)?
            if let hook = transferCreditGrantAcceptanceGateForTesting {
                grantAcceptanceGate = { charge in hook(requestIdentity, charge) }
            } else {
                grantAcceptanceGate = nil
            }
            let token = SMBTreeCreditCancellationToken(
                tree: treeIdentity,
                request: requestIdentity,
                grantClaimedBeforeAcceptForTesting: grantAcceptanceGate
            )
            cancellationToken = token
            treeCreditPreparations[requestIdentity] = SMBTreeCreditPreparation(
                treeIdentity: treeIdentity,
                cancellationToken: token
            )
        } else {
            cancellationToken = nil
        }

        let reservation: (charge: UInt16, balance: UInt32)
        do {
            if let cancellationToken {
                reservation = try await creditWindow.reserveUpToWithBalance(
                    maximumCharge: maximumCharge,
                    waitIfUnavailable: waitIfUnavailable,
                    treeIdentity: treeIdentity,
                    requestIdentity: requestIdentity,
                    cancellationToken: cancellationToken
                )
            } else {
                reservation = try await creditWindow.reserveUpToWithBalance(
                    maximumCharge: maximumCharge,
                    waitIfUnavailable: waitIfUnavailable,
                    command: command
                )
            }
        } catch {
            if cancellationToken?.isCancelled == true || treeLifecycle[treeIdentity] != nil {
                if let hook = transferCreditRetirementHookForTesting {
                    await hook(requestIdentity)
                }
                treeCreditPreparations.removeValue(forKey: requestIdentity)
                completeOperationBarrierIfWireWorkIsComplete(
                    for: requestIdentity,
                    progress: .precommitRetirementSettled
                )
                await completeReadyOperationBarriers()
                if let refusal = activePostAuthRequestRecords[requestIdentity]?.transferOwner?.admissionRefusal {
                    throw refusal.callerError
                }
                throw SMBError.treeUnavailable(treeId: treeId, operation: operation)
            }
            treeCreditPreparations.removeValue(forKey: requestIdentity)
            completeOperationBarrierIfWireWorkIsComplete(
                for: requestIdentity,
                progress: .precommitRetirementSettled
            )
            await completeReadyOperationBarriers()
            throw error
        }
        if let refusal = activePostAuthRequestRecords[requestIdentity]?.transferOwner?.admissionRefusal {
            if reservation.charge > 0 { await refundCredit(charge: reservation.charge) }
            treeCreditPreparations.removeValue(forKey: requestIdentity)
            completeOperationBarrierIfWireWorkIsComplete(
                for: requestIdentity,
                progress: .precommitRetirementSettled
            )
            await completeReadyOperationBarriers()
            throw refusal.callerError
        }
        if treeLifecycle[treeIdentity] != nil {
            if reservation.charge > 0 { await refundCredit(charge: reservation.charge) }
            treeCreditPreparations.removeValue(forKey: requestIdentity)
            completeOperationBarrierIfWireWorkIsComplete(
                for: requestIdentity,
                progress: .precommitRetirementSettled
            )
            await completeReadyOperationBarriers()
            throw SMBError.treeUnavailable(treeId: treeId, operation: operation)
        }
        treeCreditPreparations.removeValue(forKey: requestIdentity)
        return SMBTransferCreditPreparation(
            charge: reservation.charge,
            balance: reservation.balance,
            requestIdentity: requestIdentity,
            treeIdentity: treeIdentity,
            cancellationToken: cancellationToken
        )
    }

    private func applyCreditRequest(to packet: inout [UInt8]) {
        let balance = creditWindow.balanceSnapshot
        SMB2Credit.patchCreditRequest(into: &packet, balance: balance, target: SMB2Credit.targetWindowCredits)
    }

    private func refundCredit(charge: UInt16) async {
        let balance = await creditWindow.refund(charge: charge)
        debugLine("SMB credit refund=\(charge) balance=\(balance)")
        if charge > 0 {
            signalReadTransfersForCreditAvailability()
            signalWriteTransfersForCreditAvailability()
        }
    }

    private func recordCreditGrants(_ effects: [SMBValidatedResponseEffect], generation: UInt64) async {
        var totalCredits: UInt64 = 0
        var receiptCount = 0
        var finalGrantEffects: [SMBValidatedResponseEffect] = []
        for effect in effects {
            guard let credits = effect.credits else { continue }
            totalCredits += UInt64(credits)
            receiptCount += 1
            if case .final = effect.kind {
                finalGrantEffects.append(effect)
            }
        }
        let balance = await applyCreditGrants(
            totalCredits: totalCredits,
            receiptCount: receiptCount,
            generation: generation
        )
        finalGrantEffects.forEach(acknowledgeFinalCreditGrant)
        guard let balance else { return }
        for effect in effects {
            if let credits = effect.credits {
                debugLine("SMB response credit grant=\(credits) balance=\(balance)")
            }
        }
    }

    private func recordCreditGrants(_ effects: SMBValidatedResponseBatch, generation: UInt64) async {
        switch effects {
        case .single(let effect):
            await recordCreditGrant(effect, generation: generation)
        case .compound(let compoundEffects):
            await recordCreditGrants(compoundEffects, generation: generation)
        }
    }

    private func recordCreditGrant(_ effect: SMBValidatedResponseEffect, generation: UInt64) async {
        guard let credits = effect.credits else { return }
        let balance = await applyCreditGrants(
            totalCredits: UInt64(credits),
            receiptCount: 1,
            generation: generation
        )
        acknowledgeFinalCreditGrant(for: effect)
        guard let balance else { return }
        debugLine("SMB response credit grant=\(credits) balance=\(balance)")
    }

    private func applyCreditGrants(
        totalCredits: UInt64,
        receiptCount: Int,
        generation: UInt64
    ) async -> UInt32? {
        guard receiptCount > 0, isGenerationActive(generation) else { return nil }
        let balance: UInt32
        if let immediateBalance = creditWindow.grantIfUncontended(
            totalCredits: totalCredits,
            receiptCount: receiptCount
        ) {
            balance = immediateBalance
        } else {
            balance = await creditWindow.grant(totalCredits: totalCredits, receiptCount: receiptCount)
        }
        if let hook = creditGrantAfterAwaitHookForTesting { await hook() }
        guard isGenerationActive(generation) else { return nil }
        if totalCredits > 0 {
            signalReadTransfersForCreditAvailability()
            signalWriteTransfersForCreditAvailability()
        }
        return balance
    }

    private func decryptTransform(_ packet: [UInt8]) throws -> (plaintext: [UInt8], sessionId: UInt64) {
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
        let perfStart = ContinuousClock.now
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
        SMBPerfLog.line(
            "decrypt cipher=\(encryptionAlgorithm.logLabel) bytes=\(ciphertext.count) ms=\(SMBPerfLog.milliseconds(ContinuousClock.now - perfStart))"
        )
        debugDump("decrypted \(packet.count)-byte SMB3 transform", plaintext)
        return (plaintext, header.sessionId)
    }

    /// MS-SMB2 §3.2.4.1.6: the next MessageId must advance by the CreditCharge of the
    /// request being sent, so a multi-credit READ/WRITE consumes `charge` sequence numbers.
    private func nextMessageId(charge: UInt16 = 1) -> UInt64 {
        if postAuthActive {
            return Self.postAuthMessageIdPlaceholder
        }
        defer { messageId += UInt64(max(1, charge)) }
        return messageId
    }

    private func commitNextMessageId(charge: UInt16) -> UInt64 {
        let selected = messageId
        messageId += UInt64(max(1, charge))
        return selected
    }

    private func nextTransformNonce(length: Int = 11) -> [UInt8] {
        defer { transformNonceCounter += 1 }
        return Self.transformNonce(counter: transformNonceCounter, length: length)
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

    // READ 1 リクエストの local 上限。READ は「投げて応答を待つ」直列往復なので、
    // チャンクが小さいとスループット上限が RTT × チャンクで決まる (64 KiB × ~19ms
    // RTT = 実測 3.3 MB/s、obaket issue 389)。1 MiB に上げると往復回数が 1/16 に
    // なる。実際のリクエスト長は negotiate の maxRead と credit 残高
    // (1 MiB = 16 credits) で常に clamp されるため、サーバ制約は破らない。
    // write 側 (`localWriteChunkLimit` / `creditAwareWriteChunkSize`) は別途計測して
    // から判断する (読みだけが preview 律速のため先行)。
    // internal: SMBeePerformanceRegressionTests が期待チャンク数の導出に参照する。
    static let localReadChunkLimit = 1024 * 1024

    private func negotiatedReadChunkSize() -> Int {
        let transformOverhead = encryptionKey == nil ? 0 : SMB3TransformHeader.encodedSize
        return SMBTransferLimits.negotiatedChunkSize(localLimit: Self.localReadChunkLimit, negotiatedLimit: maxReadSize, transformOverhead: transformOverhead)
    }

    private func negotiatedWriteChunkSize() -> Int {
        let transformOverhead = encryptionKey == nil ? 0 : SMB3TransformHeader.encodedSize
        return SMBTransferLimits.negotiatedChunkSize(
            localLimit: SMBClientSession.localWriteChunkLimit,
            negotiatedLimit: maxWriteSize,
            transformOverhead: transformOverhead
        )
    }

    private func creditCappedLength(_ requested: UInt32) async -> UInt32 {
        let balance = await creditWindow.balance
        let cap = min(UInt64(max(1, balance)) * UInt64(SMB2Credit.unitSize), UInt64(UInt32.max))
        return min(requested, UInt32(cap))
    }

    private nonisolated func joinSMBPath(_ parent: String, _ child: String) -> String {
        let trimmedParent = SMBPathSeparator.trimmingBoundarySeparators(parent, kind: .smb)
        if trimmedParent.isEmpty { return child }
        return "\(trimmedParent)\\\(child)"
    }

    private func debugDump(_ label: String, _ bytes: [UInt8]) {
        debugDump(label, bytes, provenance: .plaintext)
    }

    private func debugDump(_ label: String, _ bytes: [UInt8], provenance: SMBWireDataProvenance) {
        debugLogger.dump(
            label,
            bytes: bytes,
            provenance: provenance,
            encryptedSession: encryptionKey != nil
        )
    }

    private func debugLine(_ message: String) {
        debugLogger.line(message)
    }

    /// Runs the callback from this actor's executor and keeps debug timing out of release builds.
    func invokeSyncUserCallback(label: String, operation: @escaping @Sendable () -> Void) async {
        let executor = sessionExecutor
        let logger = debugLogger
        let sessionID = diagnosticSessionId
        await withTaskExecutorPreference(executor, isolation: nil) {
            await runSMBUserSyncCallbackOnPreferredExecutor(
                operation,
                label: label,
                logger: logger,
                sessionID: sessionID
            )
        }
    }

    func invokeSyncUserCallback<Value: Sendable>(
        label: String,
        callback: (@Sendable (Value) -> Void)?,
        with value: Value
    ) async {
        guard let callback else { return }
        await invokeSyncUserCallback(label: label) { callback(value) }
    }

    /// Runs the callback from this actor's executor. Suspending the callback releases the
    /// executor so cancellation, close, and deadline jobs for this session can run.
    func invokeAsyncUserCallback<Result: Sendable>(
        label: String,
        operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        let executor = sessionExecutor
        let logger = debugLogger
        let sessionID = diagnosticSessionId
        return try await withTaskExecutorPreference(executor, isolation: nil) {
            try await runSMBUserAsyncCallbackOnPreferredExecutor(
                operation,
                label: label,
                logger: logger,
                sessionID: sessionID
            )
        }
    }

}

extension SMBSession {
    private func transitionTransferRequest(
        _ transferIdentifier: UInt64,
        _ event: SMBTransferRequestTransition
    ) -> SMBTransferRequestTransitionResult {
        let readState = readTransfers[transferIdentifier]
        let writeState = writeTransfers[transferIdentifier]
        guard let window = readState?.window ?? writeState?.window else { return .none }

        switch event {
        case .beginPreparing(let identity, let candidateLength, let countsTowardWireDrain, let supplierOwned):
            guard activePostAuthRequestRecords[identity] == nil,
                  let slotIndex = window.beginPreparing(
                    candidateLength: candidateLength,
                    countsTowardWireDrain: countsTowardWireDrain,
                    requestIdentity: identity,
                    externalOwner: supplierOwned
                  ),
                  let key = window.preparingRequestKey(slotIndex: slotIndex) else {
                return .slot(nil)
            }
            let treeId = readState?.treeId ?? writeState?.treeId ?? 0
            guard let treeIdentity = treeIdentityByTreeId[treeId] ?? ensureTreeIdentity(treeId: treeId) else {
                _ = window.revokePreparing(slotIndex: slotIndex, at: nil)
                return .slot(nil)
            }
            let fileId = readState?.fileId ?? writeState?.fileId ?? []
            let command = readState == nil ? SMB2Commands.write : SMB2Commands.read
            let deadline = readState?.operationDeadline ?? writeState?.operationDeadline
            let requestHandle = SMBTransferRequestHandle(key: key)
            let record = SMBSessionActiveRequestRecord(
                identity: identity,
                command: command,
                sessionId: sessionId,
                treeId: treeId,
                fileId: SMBFileIdLedgerKey(bytes: fileId, treeIdentity: treeIdentity),
                cleanupKey: nil,
                treeIdentity: treeIdentity,
                cleanupTreeIdentity: nil,
                cleanupDeadlines: nil,
                creditCancellationToken: nil,
                maximumCreditCharge: max(1, SMB2Credit.charge(forPayloadLength: UInt64(candidateLength))),
                longPoll: false,
                requestTimeoutPolicy: .eligible,
                responseProtectionPolicy: encryptionKey == nil ? .sessionDefault : .encryptedRequest,
                operationDeadline: deadline
            )
            record.transferOwner = SMBTransferRequestOwner(
                handle: requestHandle,
                window: window,
                supplierOwned: supplierOwned
            )
            window.registerEpochOwner()
            activePostAuthRequestRecords[identity] = record
            return .slot(slotIndex)

        case .reservationPending(let slotIndex):
            window.markPreparingReservationPending(slotIndex: slotIndex)
            if let key = window.preparingRequestKey(slotIndex: slotIndex),
               let record = activePostAuthRequestRecords[key.requestIdentity],
               record.transferOwner?.handle.key == key {
                record.transferOwner?.reservationPending = true
                record.credit = .waiting
            }
            return .none

        case .reservationSettled(let slotIndex, let charge, let cancellationToken):
            guard let key = window.preparingRequestKey(slotIndex: slotIndex),
                  let record = activePostAuthRequestRecords[key.requestIdentity],
                  record.transferOwner?.handle.key == key else { return .none }
            record.transferOwner?.reservationPending = false
            record.transferOwner?.reservedCharge = charge
            record.creditCancellationToken = cancellationToken
            if charge > 0 {
                record.credit = .reserved(maximumCharge: record.maximumCreditCharge)
            } else {
                record.credit = .notApplicable
            }
#if DEBUG
            reportTransferRequestOwnershipForTesting(record)
#endif
            return .none

        case .supplierReturned(let slotIndex):
            guard let key = window.preparingRequestKey(slotIndex: slotIndex),
                  let record = activePostAuthRequestRecords[key.requestIdentity],
                  record.transferOwner?.handle.key == key else {
                return .none
            }
            record.transferOwner?.supplierOwned = false
            window.clearPreparingExternalOwner(slotIndex: slotIndex)
            return .none

        case .sourceEOF(let slotIndex, let time):
            guard let key = window.preparingRequestKey(slotIndex: slotIndex),
                  let record = activePostAuthRequestRecords[key.requestIdentity],
                  record.transferOwner?.handle.key == key else {
                _ = window.revokePreparingForSourceEOF(slotIndex: slotIndex, at: time)
                return .none
            }
            record.transferOwner?.supplierOwned = false
            _ = window.revokePreparingForSourceEOF(slotIndex: slotIndex, at: time)
            closeNoTicketTransferRequest(record, refunded: false)
            reportTransferRequestOwnershipForTesting(record)
            reclaimActivePostAuthRequestRecordIfEligible(key.requestIdentity)
            return .none

        case .revokePreparing(let slotIndex, let time):
            let key = window.preparingRequestKey(slotIndex: slotIndex)
            guard window.revokePreparing(slotIndex: slotIndex, at: time) else { return .bool(false) }
            if let key, let record = activePostAuthRequestRecords[key.requestIdentity],
               record.transferOwner?.handle.key == key {
                record.transferOwner?.supplierOwned = false
                if record.transferOwner?.retirementReceipt != nil {
                    record.transferOwner?.slotReleased = true
                    if record.transferOwner?.retirementRefundsPending == 0 {
                        record.transferOwner?.retirementRefundAcknowledged = true
                        record.creditRefundPending = false
                    }
                } else {
                    closeNoTicketTransferRequest(record, refunded: (record.transferOwner?.reservedCharge ?? 0) > 0)
                }
                closeTransferRetirementReceiptIfReady(record)
                reportTransferRequestOwnershipForTesting(record)
                reclaimActivePostAuthRequestRecordIfEligible(key.requestIdentity)
            }
            return .bool(true)

        case .commit(let slotIndex, let identity, let messageID, let requestedLength, let time):
            guard let record = activePostAuthRequestRecords[identity],
                  let owner = record.transferOwner,
                  let ticket = window.commit(
                    slotIndex: slotIndex,
                    requestIdentity: identity,
                    messageID: messageID,
                    requestedLength: requestedLength,
                    at: time,
                    requestHandle: owner.handle
                  ) else {
                return .ticket(nil)
            }
            record.transferOwner?.ticket = ticket
            record.credit = .prepared(
                maximumCharge: record.maximumCreditCharge,
                actualCharge: record.transferOwner?.reservedCharge ?? 0
            )
            return .ticket(ticket)

        case .selectedPrecommit(let ticket):
            guard let record = transferRecord(for: ticket),
                  window.setExternalOwner(true, for: ticket) else { return .none }
            record.queuedRequestOwned = false
            record.transferOwner?.selectedPrecommitOwned = true
            record.transferOwner?.packetOwned = true
            reportTransferRequestOwnershipForTesting(record)
            return .none

        case .precommitRejected(let ticket, let caller):
            guard let record = transferRecord(for: ticket) else { return .none }
            if record.caller == .pending { record.caller = caller }
            if case .notStarted = record.send { record.send = .neverSubmitted }
            record.queuedRequestOwned = false
            return .none

        case .selectedPrecommitReturned(let ticket, let time):
            guard let record = transferRecord(for: ticket) else { return .none }
            record.transferOwner?.selectedPrecommitOwned = false
            record.transferOwner?.packetOwned = false
            _ = window.setExternalOwner(false, for: ticket)
            finishUnsentRetirementSlotIfReady(record, ticket: ticket, window: window, at: time)
            closeTransferRetirementReceiptIfReady(record)
            reportTransferRequestOwnershipForTesting(record)
            reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
            return .none

        case .wireCommitted(let ticket, let messageId, let charge):
            guard let record = transferRecord(for: ticket) else { return .none }
            record.transferOwner?.selectedPrecommitOwned = false
            record.transferOwner?.packetOwned = false
            _ = window.setExternalOwner(false, for: ticket)
            record.messageId = messageId
            record.send = .committed(messageId: messageId, charge: charge)
            record.credit = .committed(actualCharge: charge)
            record.wire = .waiting
            record.queuedRequestOwned = false
            record.originalSendOwned = true
            return .none

        case .wireStatusPending(let ticket, let asyncId):
            guard let record = transferRecord(for: ticket) else { return .none }
            record.wire = .statusPending(asyncId: asyncId)
            return .none

        case .wireFinalAccepted(let ticket, let acceptedAt, let hasGrant):
            guard let record = transferRecord(for: ticket) else { return .none }
            record.wire = .finalAccepted
            record.finalAcceptedAt = acceptedAt
            if hasGrant { record.outstandingCreditGrantAcknowledgements += 1 }
            return .none

        case .finalCreditGrantAcknowledged(let ticket):
            guard let record = transferRecord(for: ticket),
                  record.outstandingCreditGrantAcknowledgements > 0 else { return .none }
            record.outstandingCreditGrantAcknowledgements -= 1
            closeTransferRetirementReceiptIfReady(record)
            reportTransferRequestOwnershipForTesting(record)
            reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
            return .none

        case .callerTerminal(let ticket, let callerState, let wireState):
            guard let record = transferRecord(for: ticket) else { return .none }
            if record.caller == .pending { record.caller = callerState }
            if let wireState { record.wire = wireState }
            return .none

        case .retirementRefundAcknowledged(let ticket, let time):
            guard let record = transferRecord(for: ticket) else { return .none }
            if let pendingRefunds = record.transferOwner?.retirementRefundsPending, pendingRefunds > 0 {
                record.transferOwner?.retirementRefundsPending = pendingRefunds - 1
                let refundsComplete = pendingRefunds == 1
                record.transferOwner?.retirementRefundAcknowledged = refundsComplete
                if refundsComplete {
                    record.credit = .refunded
                    record.creditRefundPending = false
                }
            } else if record.wire != .sessionTerminal {
                record.credit = .refunded
                record.creditRefundPending = false
            }
            finishUnsentRetirementSlotIfReady(record, ticket: ticket, window: window, at: time)
            closeTransferRetirementReceiptIfReady(record)
            reportTransferRequestOwnershipForTesting(record)
            reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
            signalTransferWindowOwnerChange(transferIdentifier)
            return .none

        case .preparationRetirementAcknowledged(let identity, _):
            guard let record = activePostAuthRequestRecords[identity],
                  let pendingRefunds = record.transferOwner?.retirementRefundsPending,
                  pendingRefunds > 0 else { return .none }
            record.transferOwner?.retirementRefundsPending = pendingRefunds - 1
            record.transferOwner?.retirementRefundAcknowledged = pendingRefunds == 1
            if pendingRefunds == 1 { record.creditRefundPending = false }
            closeTransferRetirementReceiptIfReady(record)
            reportTransferRequestOwnershipForTesting(record)
            reclaimActivePostAuthRequestRecordIfEligible(identity)
            return .none

        case .sendStarted(let ticket):
            return .bool(window.markSendStarted(ticket))

        case .retireUnsent(let ticket, let time):
            return retireUnsentTransferRequestInTransition(ticket, window: window, at: time)

        case .admissionRefusal(let ticket, let refusal, let time):
            guard let record = transferRecord(for: ticket),
                  let owner = record.transferOwner,
                  refusal.scope.matches(treeIdentity: record.treeIdentity, fileId: record.fileId) else {
                return .retirementDecision(.committedNeedsWireDrain(ticket.requestIdentity), shouldStartPump: false)
            }
            // A wire commit that won the race keeps the existing drain / terminal policy: the
            // refusal neither records a caller error on it nor stops its window.
            guard record.messageId == nil else {
                return retireUnsentTransferRequestInTransition(ticket, window: window, at: time)
            }
            record.admissionRefusal = refusal
            owner.admissionRefusal = refusal
            let reason = SMBTransferStopReason.offsetFailure(offset: ticket.offset, error: refusal.callerError)
            owner.window.stop(
                for: reason,
                at: time,
                cleanupTimeout: cleanupTimeout,
                operationDeadline: record.operationDeadline
            )
            return retireUnsentTransferRequestInTransition(ticket, window: window, at: time)

        case .admissionRefusalPreparation(let identity, let refusal, let time):
            guard let record = activePostAuthRequestRecords[identity],
                  let owner = record.transferOwner,
                  refusal.scope.matches(treeIdentity: record.treeIdentity, fileId: record.fileId) else { return .none }
            record.admissionRefusal = refusal
            owner.admissionRefusal = refusal
            let reason = SMBTransferStopReason.offsetFailure(
                offset: owner.window.requestFrontier,
                error: refusal.callerError
            )
            owner.window.stop(
                for: reason,
                at: time,
                cleanupTimeout: cleanupTimeout,
                operationDeadline: record.operationDeadline
            )
            record.caller = .noWireWork
            record.send = .neverSubmitted
            record.wire = .notApplicable
            record.transferOwner?.deliveryState = .notApplicable
            if owner.reservationPending, record.transferOwner?.retirementReceipt == nil {
                let receipt = SMBRetirementReceipt(
                    identity: identity,
                    completion: SMBRetirementReceiptCompletion()
                )
                record.transferOwner?.retirementReceipt = receipt
                owner.handle.receiptSlot = receipt
                record.transferOwner?.retirementQueueRemovalAcknowledged = true
                record.transferOwner?.retirementRefundAcknowledged = false
                record.transferOwner?.retirementRefundsPending = 1
                record.creditRefundPending = true
            }
            if !owner.reservationPending, !owner.supplierOwned, owner.reservedCharge == 0 {
                let slotIndex = owner.handle.key.slotIndex
                _ = owner.window.revokePreparing(slotIndex: slotIndex, at: time)
                closeNoTicketTransferRequest(record, refunded: false)
                reportTransferRequestOwnershipForTesting(record)
                closeTransferRetirementReceiptIfReady(record)
                reclaimActivePostAuthRequestRecordIfEligible(identity)
            }
            reportTransferRequestOwnershipForTesting(record)
            return .none

        case .finishUnsentRetirement(let ticket, let time):
            guard let record = transferRecord(for: ticket),
                  record.transferOwner?.canReleaseRetiringSlot == true,
                  window.finishUnsentRetirement(ticket, at: time) else { return .bool(false) }
            record.transferOwner?.slotReleased = true
            closeTransferRetirementReceiptIfReady(record)
            reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
            signalTransferWindowOwnerChange(transferIdentifier)
            return .bool(true)

        case .fullySent(let ticket, let responseDeadline, let time):
            guard window.markFullySent(ticket, responseDeadline: responseDeadline, at: time),
                  let record = transferRecord(for: ticket) else { return .bool(false) }
            record.send = .fullySent
            record.originalSendOwned = false
            return .bool(true)

        case .sendOwnerReturned(let ticket, let time):
            return .bool(window.markSendOwnerFinished(ticket, at: time))

        case .acceptFinal(let ticket, let result, let time):
            guard window.acceptFinal(result, for: ticket, at: time),
                  let record = transferRecord(for: ticket) else { return .bool(false) }
            if record.caller == .pending { record.caller = .success }
            if record.messageId == nil {
                if case .notStarted = record.send { record.send = .neverSubmitted }
                record.wire = .notApplicable
            } else {
                record.wire = .finalAccepted
            }
            reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
            return .bool(true)

        case .finishDecode(let ticket, let result, let time):
            let completed: Bool
            if window.terminallyClosed,
               let record = transferRecord(for: ticket),
               record.transferOwner?.decodeOwned == true {
                completed = window.releaseTerminalOwnedSlot(ticket)
                if completed {
                    record.transferOwner?.decodeOwned = false
                    record.transferOwner?.deliveryState = .discarded
                    record.transferOwner?.slotReleased = window.isSlotVacant(ticket.slotIndex)
                }
            } else {
                completed = window.finishPendingReadDecode(result, for: ticket, at: time)
            }
            if completed, let record = transferRecord(for: ticket) {
                record.transferOwner?.decodeOwned = false
                if !window.terminallyClosed {
                    _ = window.setExternalOwner(false, for: ticket)
                }
                reportTransferRequestOwnershipForTesting(record)
                reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
            }
            return .bool(completed)

        case .beginDecode(let ticket):
            guard let record = transferRecord(for: ticket), window.isPendingReadDecode(for: ticket) else {
                return .bool(false)
            }
            record.transferOwner?.decodeOwned = true
            _ = window.setExternalOwner(true, for: ticket)
            reportTransferRequestOwnershipForTesting(record)
            return .bool(true)

        case .beginDelivery:
            guard let retirement = window.beginNextRetirement(),
                  let record = transferRecord(for: retirement.ticket) else {
                return .retirement(nil)
            }
            record.transferOwner?.deliveryOwned = true
            record.transferOwner?.deliveryState = .active
            _ = window.setExternalOwner(true, for: retirement.ticket)
            reportTransferRequestOwnershipForTesting(record)
            return .retirement(retirement)

        case .finishDelivery(let ticket, let advanceFrontier, let outcome):
            guard let record = transferRecord(for: ticket) else { return .bool(false) }
            let finished: Bool
            if window.terminallyClosed, record.transferOwner?.deliveryOwned == true {
                finished = window.releaseTerminalOwnedSlot(ticket)
            } else {
                finished = window.finishRetirement(ticket, advanceFrontier: advanceFrontier)
                    && window.releaseRetiredSlot(ticket)
            }
            guard finished else { return .bool(false) }
            record.transferOwner?.deliveryOwned = false
            record.transferOwner?.deliveryState = window.terminallyClosed ? .discarded : outcome
            record.transferOwner?.slotReleased = window.isSlotVacant(ticket.slotIndex)
            if !window.terminallyClosed {
                _ = window.setExternalOwner(false, for: ticket)
            }
            reportTransferRequestOwnershipForTesting(record)
            reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
            signalTransferWindowOwnerChange(transferIdentifier)
            return .bool(true)

        case .releaseSlot(let ticket):
            let released = window.releaseRetiredSlot(ticket)
            if released, let record = transferRecord(for: ticket) {
                record.transferOwner?.slotReleased = true
                reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
            }
            return .bool(released)

        case .discardCompleted(let ticket, let forStop):
            let discarded = forStop
                ? window.discardCompletedSlotForStop(ticket)
                : window.discardCompletedSlot(ticket)
            guard discarded, let record = transferRecord(for: ticket) else { return .bool(false) }
            _ = window.releaseRetiredSlot(ticket)
            record.transferOwner?.deliveryState = .discarded
            record.transferOwner?.deliveryOwned = false
            record.transferOwner?.slotReleased = true
            reportTransferRequestOwnershipForTesting(record)
            reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
            return .bool(true)

        case .stop(let reason, let time, let cleanupTimeout, let operationDeadline):
            window.stop(for: reason, at: time, cleanupTimeout: cleanupTimeout, operationDeadline: operationDeadline)
            return .none

        case .terminalClose:
            window.markTerminalClose()
            return .none

        case .terminalJoin(let time):
            window.markTerminalSendOwnersJoined(at: time)
            let ownedRecords = Array(activePostAuthRequestRecords.values.filter { $0.transferOwner?.window === window })
            for record in ownedRecords {
                normalizeActiveRequestRecordAtTerminalJoin(record)
                guard let owner = record.transferOwner else { continue }
                owner.reservationPending = false
                owner.selectedPrecommitOwned = false
                owner.packetOwned = false
                owner.retirementRefundsPending = 0
                owner.retirementRefundAcknowledged = true
                owner.retirementTimerAcknowledged = true
                if owner.ticket == nil {
                    owner.deliveryState = owner.hasExternalOwner ? owner.deliveryState : .notApplicable
                } else if !owner.hasExternalOwner, owner.deliveryState == .pending {
                    owner.deliveryState = .discarded
                }
                if let ticket = owner.ticket {
                    _ = window.setExternalOwner(owner.hasExternalOwner, for: ticket)
                }
            }
            window.reclaimSlotsAfterTerminalJoin()
            for record in ownedRecords {
                if let owner = record.transferOwner,
                   !owner.hasExternalOwner,
                   window.isSlotVacant(owner.handle.key.slotIndex) {
                    record.transferOwner?.slotReleased = true
                }
                closeTransferRetirementReceiptIfReady(record)
                reportTransferRequestOwnershipForTesting(record)
                reclaimActivePostAuthRequestRecordIfEligible(record.identity)
            }
            return .none

        case .beginNextEpoch(let offset):
            return .epoch(window.beginNextEpoch(at: offset))
        }
    }

    private func transferRecord(for ticket: SMBTransferTicket) -> SMBSessionActiveRequestRecord? {
        guard let record = activePostAuthRequestRecords[ticket.requestIdentity],
              record.transferOwner?.handle.key == ticket.requestKey else { return nil }
        return record
    }

    private func closeNoTicketTransferRequest(_ record: SMBSessionActiveRequestRecord, refunded: Bool) {
        guard let owner = record.transferOwner else { return }
        let terminallyClosed = owner.window.terminallyClosed
        owner.deliveryState = .notApplicable
        owner.slotReleased = true
        owner.supplierOwned = false
        owner.reservationPending = false
        if !terminallyClosed {
            record.caller = .noWireWork
            record.send = .neverSubmitted
            record.wire = .notApplicable
            if owner.reservedCharge == 0 {
                record.credit = .notApplicable
            } else if refunded {
                record.credit = .refunded
            }
        }
    }

    private func closeTransferRetirementReceiptIfReady(_ record: SMBSessionActiveRequestRecord) {
        guard let owner = record.transferOwner,
              owner.canCloseRetirementReceipt,
              record.outstandingCreditGrantAcknowledgements == 0,
              !record.creditRefundPending,
              let receipt = owner.retirementReceipt,
              !receipt.isComplete else { return }
        receipt.markComplete()
    }

    private func finishUnsentRetirementSlotIfReady(
        _ record: SMBSessionActiveRequestRecord,
        ticket: SMBTransferTicket,
        window: SMBTransferWindow,
        at time: ContinuousClock.Instant
    ) {
        guard record.transferOwner?.canReleaseRetiringSlot == true,
              window.finishUnsentRetirement(ticket, at: time) else { return }
        record.transferOwner?.slotReleased = true
    }

    private func retireUnsentTransferRequestInTransition(
        _ ticket: SMBTransferTicket,
        window: SMBTransferWindow,
        at time: ContinuousClock.Instant
    ) -> SMBTransferRequestTransitionResult {
        guard let record = transferRecord(for: ticket) else {
            if let receipt = ticket.requestHandle.receiptSlot {
                return .retirementDecision(.alreadyRetired(receipt), shouldStartPump: false)
            }
            return .retirementDecision(.committedNeedsWireDrain(ticket.requestIdentity), shouldStartPump: false)
        }
        if let receipt = record.transferOwner?.retirementReceipt {
            reportTransferRequestOwnershipForTesting(record, duplicateRetirementObserved: true)
            return .retirementDecision(.alreadyRetired(receipt), shouldStartPump: false)
        }
        guard window.retireUnsent(ticket, at: time) else {
            return .retirementDecision(.committedNeedsWireDrain(ticket.requestIdentity), shouldStartPump: false)
        }
        let receipt = SMBRetirementReceipt(
            identity: ticket.requestIdentity,
            completion: SMBRetirementReceiptCompletion()
        )
        record.transferOwner?.retirementReceipt = receipt
        ticket.requestHandle.receiptSlot = receipt
        if let queuedIndex = queuedPostAuthRequests.firstIndex(where: { $0.identity == ticket.requestIdentity }) {
            _ = queuedPostAuthRequests.remove(at: queuedIndex)
        }
        record.queuedRequestOwned = false
        record.transferOwner?.deliveryState = .notApplicable
        record.transferOwner?.retirementQueueRemovalAcknowledged = true
        record.transferOwner?.retirementRefundAcknowledged = false
        record.caller = .noWireWork
        record.send = .neverSubmitted
        record.wire = .notApplicable
        record.transferOwner?.supplierOwned = false
        let lateGrant = record.creditCancellationToken?.cancel() ?? 0
        let reservedCharge = record.transferOwner?.reservedCharge ?? 0
        let refunds = [reservedCharge, lateGrant].filter { $0 > 0 }
        record.transferOwner?.retirementRefundsPending = refunds.count
        record.transferOwner?.retirementRefundAcknowledged = refunds.isEmpty
        let shouldStartPump = !refunds.isEmpty
        reportTransferRequestOwnershipForTesting(record)
        if shouldStartPump {
            record.creditRefundPending = true
            for charge in refunds {
                transferRetirementRefundWorklist.append(
                    SMBTransferRetirementRefundWork(
                        requestIdentity: ticket.requestIdentity,
                        transferIdentifier: ticket.transferIdentifier,
                        ticket: ticket,
                        charge: charge
                    )
                )
            }
        } else {
            record.credit = .notApplicable
            finishUnsentRetirementSlotIfReady(record, ticket: ticket, window: window, at: time)
            closeTransferRetirementReceiptIfReady(record)
            reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
        }
        return .retirementDecision(.retiredLocally(receipt), shouldStartPump: shouldStartPump)
    }

    private func reportTransferRequestOwnershipForTesting(
        _ record: SMBSessionActiveRequestRecord,
        duplicateRetirementObserved: Bool = false
    ) {
        guard let hook = transferRequestOwnershipHookForTesting,
              let owner = record.transferOwner else { return }
        let key = owner.handle.key
        hook(SMBTransferRequestOwnershipSnapshot(
            identity: record.identity,
            command: record.command,
            transferIdentifier: key.transferIdentifier,
            slotIndex: key.slotIndex,
            slotSequence: key.slotSequence,
            caller: record.caller,
            send: record.send,
            wire: record.wire,
            credit: record.credit,
            packetOwned: owner.packetOwned,
            selectedPrecommitOwned: owner.selectedPrecommitOwned,
            slotReleased: owner.slotReleased,
            slotVacant: owner.window.isSlotVacant(key.slotIndex),
            duplicateRetirementObserved: duplicateRetirementObserved,
            offset: owner.ticket?.offset,
            supplierOwned: owner.supplierOwned,
            decodeOwned: owner.decodeOwned,
            deliveryUnresolved: owner.deliveryState == .pending || owner.deliveryState == .active,
            deliveryOwned: owner.deliveryOwned,
            deliveryDiscarded: owner.deliveryState == .discarded,
            reservedCharge: owner.reservedCharge,
            outstandingCreditGrantAcknowledgements: record.outstandingCreditGrantAcknowledgements,
            retirementReceiptIdentifier: owner.retirementReceipt?.id,
            retirementReceiptComplete: owner.retirementReceipt?.isComplete ?? false,
            retirementRefundsPending: owner.retirementRefundsPending,
            epochOutstandingOwnerCount: owner.window.epochOutstandingOwnerCount
        ))
    }

    private func signalTransferWindowOwnerChange(_ transferIdentifier: UInt64) {
        if let state = readTransfers[transferIdentifier] {
            signalReadTransfer(state)
        } else if let state = writeTransfers[transferIdentifier] {
            signalWriteTransfer(state)
        }
    }

    private func retireStoppedTransferTickets(in window: SMBTransferWindow) {
        let tickets = activePostAuthRequestRecords.values.compactMap { record -> SMBTransferTicket? in
            guard record.transferOwner?.window === window,
                  let ticket = record.transferOwner?.ticket,
                  record.messageId == nil else { return nil }
            return ticket
        }
        for ticket in tickets {
            _ = retireUnsentTransferRequest(ticket)
        }
    }

    private func retireUnsentTransferRequest(
        _ ticket: SMBTransferTicket
    ) -> SMBUnsentRetirementDecision {
        guard case .retirementDecision(let decision, let shouldStartPump) = transitionTransferRequest(
            ticket.transferIdentifier,
            .retireUnsent(ticket, at: sessionTime.now())
        ) else {
            if let receipt = ticket.requestHandle.receiptSlot {
                return .alreadyRetired(receipt)
            }
            return .committedNeedsWireDrain(ticket.requestIdentity)
        }
        resumeSatisfiedTestingCountWaiters()
        if shouldStartPump {
            startTransferRetirementEffectPumpIfNeeded()
        }
        return decision
    }

    private func startTransferRetirementEffectPumpIfNeeded() {
        guard !transferRetirementRefundWorklist.isEmpty else { return }
        if transferRetirementEffectPumpTask != nil {
            wakeTransferRetirementEffectPump()
            return
        }
        // This coordinator owns one structured child Task per dispatched refund. The live child
        // Task count is bounded by the number of currently running retirement effects; queued
        // effects do not create Tasks until the pump registers them with its task group. A fixed
        // worker count would serialize independent retirement effects and is intentionally avoided.
        transferRetirementEffectPumpCompletedChildren = 0
#if DEBUG
        transferRetirementEffectPumpStartCountForTestingStorage += 1
#endif
        transferRetirementEffectPumpTask = Task(executorPreference: sessionExecutor) { [weak self] in
            await self?.runTransferRetirementEffectPump()
        }
    }

    private func wakeTransferRetirementEffectPump() {
        transferRetirementEffectPumpWakeRevision &+= 1
        let continuation = transferRetirementEffectPumpWakeContinuation
        transferRetirementEffectPumpWakeContinuation = nil
        continuation?.resume()
    }

    private func waitForTransferRetirementEffectPumpWake(after revision: UInt64) async {
        guard transferRetirementEffectPumpWakeRevision == revision else { return }
        await withCheckedContinuation { continuation in
            guard transferRetirementEffectPumpWakeRevision == revision else {
                continuation.resume()
                return
            }
            transferRetirementEffectPumpWakeContinuation = continuation
        }
    }

    private func transferRetirementEffectPumpChildDidComplete() {
        transferRetirementEffectPumpCompletedChildren += 1
        wakeTransferRetirementEffectPump()
    }

    private func runTransferRetirementEffectPump() async {
        await withTaskGroup(of: Void.self) { group in
            var activeChildCount = 0
            while true {
                let observedWakeRevision = transferRetirementEffectPumpWakeRevision
                while !transferRetirementRefundWorklist.isEmpty {
                    let work = transferRetirementRefundWorklist.removeFirst()
                    activeChildCount += 1
                    group.addTask { [weak self] in
                        guard let self else { return }
                        await self.runTransferRetirementRefundEffect(work)
                        await self.transferRetirementEffectPumpChildDidComplete()
                    }
                }
                while transferRetirementEffectPumpCompletedChildren > 0 {
                    _ = await group.next()
                    transferRetirementEffectPumpCompletedChildren -= 1
                    activeChildCount -= 1
                }
                if activeChildCount == 0 && transferRetirementRefundWorklist.isEmpty {
                    break
                }
                await waitForTransferRetirementEffectPumpWake(after: observedWakeRevision)
            }
        }
        transferRetirementEffectPumpWakeContinuation = nil
        transferRetirementEffectPumpTask = nil
        if !transferRetirementRefundWorklist.isEmpty {
            startTransferRetirementEffectPumpIfNeeded()
        }
    }

    private func runTransferRetirementRefundEffect(
        _ work: SMBTransferRetirementRefundWork
    ) async {
        if let hook = cleanupCreditRefundInterleavingHookForTesting {
            await hook(.refundPending(charge: work.charge))
        }
        await refundCredit(charge: work.charge)
        if let ticket = work.ticket {
            _ = transitionTransferRequest(
                work.transferIdentifier,
                .retirementRefundAcknowledged(ticket, at: sessionTime.now())
            )
        } else {
            _ = transitionTransferRequest(
                work.transferIdentifier,
                .preparationRetirementAcknowledged(work.requestIdentity, at: sessionTime.now())
            )
        }
        await completeReadyOperationBarriers()
        resumeSatisfiedTestingCountWaiters()
    }

    fileprivate func beginWriteTransfer(
        treeId: UInt32,
        fileId: [UInt8],
        offset: UInt64,
        operationDeadline: ContinuousClock.Instant?,
        retireSuccessfulWritesInline: Bool
    ) throws -> SMBWriteTransferHandle {
        guard let generation = readerLifecycle.activeGeneration else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        try validateFileIdAdmission(command: SMB2Commands.write, treeId: treeId, fileId: fileId, cleanupFileId: nil)
        nextTransferIdentifier &+= 1
        let handle = SMBWriteTransferHandle(identifier: nextTransferIdentifier, generation: generation)
        writeTransfers[handle.identifier] = SMBSessionWriteTransfer(
            handle: handle,
            generation: generation,
            treeId: treeId,
            fileId: fileId,
            startingOffset: offset,
            operationDeadline: operationDeadline,
            retireSuccessfulWritesInline: retireSuccessfulWritesInline
        )
        return handle
    }

    fileprivate func stopWriteTransferForCancellation(_ handle: SMBWriteTransferHandle) {
        guard let state = writeTransfers[handle.identifier] else { return }
        stopWriteTransferForOwnerCancellation(state, at: sessionTime.now())
    }

    fileprivate func stepWriteTransfer(
        _ handle: SMBWriteTransferHandle,
        sourceBuffer: [UInt8]?,
        sourceCursor: Int,
        sourceNeedsCreditHint: Bool,
        finishing: SMBWriteTransferDriverFinish?
    ) async -> SMBWriteTransferDriverAction {
        var creditWaitRevision: UInt64?
        var committedBytesFromBuffer = 0
        var bufferCursor = sourceCursor
        switch finishing {
        case .retired(let ticket, let advanceFrontier):
            guard writeTransfers[handle.identifier] != nil else { return .complete }
            _ = transitionTransferRequest(
                handle.identifier,
                .finishDelivery(
                    ticket,
                    advanceFrontier: advanceFrontier,
                    outcome: advanceFrontier ? .delivered : .discarded
                )
            )
        case .protocolFailure(let ticket, let error):
            guard let state = writeTransfers[handle.identifier] else { return .complete }
            stopWriteTransfer(
                state,
                for: .offsetFailure(offset: ticket.offset, error: error),
                at: sessionTime.now()
            )
        case .sourceEOF(let slotIndex):
            guard let state = writeTransfers[handle.identifier] else { return .complete }
            _ = transitionTransferRequest(
                handle.identifier,
                .sourceEOF(slotIndex: slotIndex, at: sessionTime.now())
            )
            state.sourceEOF = true
            signalWriteTransfer(state)
        case .sourceFailure(let slotIndex, let offset, let error):
            guard let state = writeTransfers[handle.identifier] else { return .complete }
            let now = sessionTime.now()
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: now))
            if Task.isCancelled {
                stopWriteTransferForOwnerCancellation(state, at: now)
            } else if let deadline = state.operationDeadline, now >= deadline {
                stopWriteTransfer(state, for: .operationDeadline, at: now)
            } else {
                stopWriteTransfer(state, for: .offsetFailure(offset: offset, error: error), at: now)
            }
        case .suppliedChunk(let slotIndex, let offset, let maximumLength):
            guard let sourceBuffer else {
                return .failed(SMBCodecError.invalidValue("WRITE source buffer was not retained by its owner"))
            }
            _ = transitionTransferRequest(handle.identifier, .supplierReturned(slotIndex: slotIndex))
            let commit = await commitWriteTransferRequest(
                handle,
                slotIndex: slotIndex,
                offset: offset,
                sourceBuffer: sourceBuffer,
                sourceIndex: bufferCursor,
                maximumLength: maximumLength
            )
            switch commit {
            case .committed(let length, let balance, let reservationCreditRevision):
                creditWaitRevision = balance == 0 ? reservationCreditRevision : nil
                committedBytesFromBuffer += Int(length)
                bufferCursor += Int(length)
            case .wait(_, let reservationCreditRevision):
                creditWaitRevision = reservationCreditRevision
            case .stopped:
                break
            case .complete:
                return .complete
            }
        case nil:
            break
        }

        while true {
            guard let state = writeTransfers[handle.identifier] else { return .complete }
            if Task.isCancelled {
                stopWriteTransferForOwnerCancellation(state, at: sessionTime.now())
                creditWaitRevision = nil
            } else if let deadline = state.operationDeadline,
                      sessionTime.now() >= deadline,
                      !state.operationDeadlineStopRecorded {
                stopWriteTransfer(state, for: .operationDeadline, at: sessionTime.now())
                creditWaitRevision = nil
            }

            let hasReadyRetirement = state.window.hasReadyRetirement
            let terminalPriorityStop = state.window.selectedStopReason().map(Self.isTransferStopTerminalPriority) == true
            if committedBytesFromBuffer > 0, hasReadyRetirement, !terminalPriorityStop {
                return .committed(length: committedBytesFromBuffer)
            }
            if let retirement = nextWriteTransferRetirement(handle) {
                return .retirement(retirement)
            }
            if state.window.terminallyClosed {
                if committedBytesFromBuffer > 0 {
                    return .committed(length: committedBytesFromBuffer)
                }
                await closeTransportAndWait(cause: "write_transfer_terminal_drain")
                switch await finishWriteTransferAfterDrain(handle) {
                case .wait(let revision):
                    await waitForWriteTransferEvent(handle, after: revision)
                    continue
                case .finished(let error):
                    if let error { return .failed(error) }
                    return .complete
                }
            }
            if state.window.isStopped, state.window.wireDrained {
                if committedBytesFromBuffer > 0 {
                    return .committed(length: committedBytesFromBuffer)
                }
                switch await finishWriteTransferAfterDrain(handle) {
                case .wait(let revision):
                    await waitForWriteTransferEvent(handle, after: revision)
                    continue
                case .finished(let error):
                    if let error { return .failed(error) }
                    return .complete
                }
            }
            if state.sourceEOF, state.window.wireDrained {
                if committedBytesFromBuffer > 0 {
                    return .committed(length: committedBytesFromBuffer)
                }
                switch await finishWriteTransferAfterDrain(handle) {
                case .wait(let revision):
                    await waitForWriteTransferEvent(handle, after: revision)
                    continue
                case .finished(let error):
                    if let error { return .failed(error) }
                    return .complete
                }
            }
            if let creditWaitRevision {
                if creditWaitRevision == state.creditRevision {
                    if !state.window.isStopped {
                        if state.window.committedSlotCount > 0 {
                            if committedBytesFromBuffer > 0,
                               sourceBuffer.map({ bufferCursor >= $0.count }) ?? true {
                                return .committed(length: committedBytesFromBuffer)
                            }
                            await waitForWriteTransferEvent(handle, after: state.revision)
                            continue
                        }
                    }
                }
            }
            creditWaitRevision = nil

            if committedBytesFromBuffer > 0,
               sourceBuffer.map({ bufferCursor >= $0.count }) ?? true {
                return .committed(length: committedBytesFromBuffer)
            }

            if !state.window.isStopped, !state.sourceEOF,
               !state.window.hasReadyRetirement,
               state.window.committedSlotCount < SMBTransferWindow.maximumSlotCount {
                let candidateLength = min(
                    negotiatedWriteChunkSize(),
                    Int(SMBTransferWindow.maximumSlotLength)
                )
                guard candidateLength > 0 else {
                    let error = SMBCodecError.invalidValue("SMB negotiated write size is zero")
                    stopWriteTransfer(
                        state,
                        for: .offsetFailure(offset: state.window.requestFrontier, error: error),
                        at: sessionTime.now()
                    )
                    continue
                }
                let supplierPreparation = sourceBuffer == nil && sourceNeedsCreditHint
                guard let preparationIdentity = makeRequestIdentity(generation: state.generation) else {
                    let error = SMBCodecError.invalidValue("SMB request sequence exhausted")
                    stopWriteTransfer(
                        state,
                        for: .offsetFailure(offset: state.window.requestFrontier, error: error),
                        at: sessionTime.now()
                    )
                    continue
                }
                let preparing = transitionTransferRequest(
                    handle.identifier,
                    .beginPreparing(
                        identity: preparationIdentity,
                        candidateLength: UInt32(candidateLength),
                        countsTowardWireDrain: !supplierPreparation,
                        supplierOwned: sourceBuffer == nil
                    )
                )
                guard case .slot(let slotIndex?) = preparing else {
                    await waitForWriteTransferEvent(handle, after: state.revision)
                    continue
                }
                let supplierLength: Int?
                if let sourceBuffer, bufferCursor < sourceBuffer.count {
                    let length = min(sourceBuffer.count - bufferCursor, candidateLength)
                    let commit = await commitWriteTransferRequest(
                        handle,
                        slotIndex: slotIndex,
                        offset: state.window.requestFrontier,
                        sourceBuffer: sourceBuffer,
                        sourceIndex: bufferCursor,
                        maximumLength: length
                    )
                    switch commit {
                    case .committed(let length, let balance, let reservationCreditRevision):
                        creditWaitRevision = balance == 0 ? reservationCreditRevision : nil
                        committedBytesFromBuffer += Int(length)
                        bufferCursor += Int(length)
                        if bufferCursor >= sourceBuffer.count {
                            return .committed(length: committedBytesFromBuffer)
                        }
                        continue
                    case .wait(_, let reservationCreditRevision):
                        if committedBytesFromBuffer > 0,
                           bufferCursor >= sourceBuffer.count {
                            return .committed(length: committedBytesFromBuffer)
                        }
                        creditWaitRevision = reservationCreditRevision
                        continue
                    case .stopped:
                        creditWaitRevision = nil
                        continue
                    case .complete:
                        return .complete
                    }
                } else if sourceNeedsCreditHint {
                    // Snapshot the revision before awaiting the balance: a grant processed while this
                    // read is suspended bumps creditRevision, and waiting on the post-await value
                    // would miss that wakeup.
                    let revisionBeforeBalance = state.creditRevision
                    let balance = await creditWindow.balance
                    let now = sessionTime.now()
                    let admissionBlocked = isWriteTransferAdmissionBlocked(state, at: now)
                    if Task.isCancelled || admissionBlocked {
                        _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: now))
                        if Task.isCancelled {
                            stopWriteTransferForOwnerCancellation(state, at: now)
                        } else if let deadline = state.operationDeadline, now >= deadline {
                            stopWriteTransfer(state, for: .operationDeadline, at: now)
                        } else if !state.window.isStopped {
                            stopWriteTransfer(
                                state,
                                for: .sessionFailure(wireFailure ?? SMBTransportError.connectionClosed),
                                at: now
                            )
                        }
                        continue
                    }
                    if balance == 0 {
                        if state.window.committedSlotCount == 0 {
                            supplierLength = min(candidateLength, SMB2Credit.unitSize)
                        } else {
                            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: nil))
                            creditWaitRevision = revisionBeforeBalance
                            continue
                        }
                    } else {
                        let creditLimit = min(
                            UInt64(balance) * UInt64(SMB2Credit.unitSize),
                            UInt64(UInt32.max)
                        )
                        let length = Int(min(UInt64(candidateLength), creditLimit))
                        supplierLength = length
                    }
                } else {
                    supplierLength = candidateLength
                }
                let preparation = SMBWriteTransferPreparation(
                    slotIndex: slotIndex,
                    offset: state.window.requestFrontier,
                    candidateLength: UInt32(candidateLength),
                    supplierLength: supplierLength
                )
                if committedBytesFromBuffer > 0 {
                    return .committed(length: committedBytesFromBuffer)
                }
                return .preparation(preparation)
            }
            if committedBytesFromBuffer > 0 {
                return .committed(length: committedBytesFromBuffer)
            }
            await waitForWriteTransferEvent(handle, after: state.revision)
        }
    }

    private func commitWriteTransferRequest(
        _ handle: SMBWriteTransferHandle,
        slotIndex: Int,
        offset: UInt64,
        sourceBuffer: [UInt8],
        sourceIndex: Int,
        maximumLength: Int
    ) async -> SMBWriteTransferCommitResult {
        guard let state = writeTransfers[handle.identifier] else { return .complete }
        guard let preparationKey = state.window.preparingRequestKey(slotIndex: slotIndex) else {
            return .stopped(revision: state.revision)
        }
        let requestIdentity = preparationKey.requestIdentity
        guard let preparation = state.window.preparingOffsetAndLength(slotIndex: slotIndex),
              preparation.offset == offset,
              sourceIndex >= 0,
              sourceIndex < sourceBuffer.count,
              maximumLength > 0,
              maximumLength <= sourceBuffer.count - sourceIndex,
              maximumLength <= Int(preparation.candidateLength) else {
            let now = sessionTime.now()
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: now))
            let error = SMBCodecError.invalidValue("invalid SMB WRITE transfer preparation")
            stopWriteTransfer(state, for: .offsetFailure(offset: offset, error: error), at: now)
            return .stopped(revision: state.revision)
        }
        let admissionCheckTime = sessionTime.now()
        let deadlineReachedBeforeReservation = state.operationDeadline.map { admissionCheckTime >= $0 } ?? false
        let windowStopped = state.window.isStopped
        let generationActive = isGenerationActive(state.generation)
        if Task.isCancelled || windowStopped || deadlineReachedBeforeReservation || !generationActive {
            _ = transitionTransferRequest(
                handle.identifier,
                .revokePreparing(slotIndex: slotIndex, at: admissionCheckTime)
            )
            if Task.isCancelled {
                stopWriteTransferForOwnerCancellation(state, at: admissionCheckTime)
            } else if deadlineReachedBeforeReservation {
                stopWriteTransfer(state, for: .operationDeadline, at: admissionCheckTime)
            } else if !state.window.isStopped {
                stopWriteTransfer(
                    state,
                    for: .sessionFailure(wireFailure ?? SMBTransportError.connectionClosed),
                    at: admissionCheckTime
                )
            }
            return .stopped(revision: state.revision)
        }
        guard let generation = readerLifecycle.activeGeneration,
              generation == state.generation else {
            let now = sessionTime.now()
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: now))
            stopWriteTransfer(
                state,
                for: .sessionFailure(wireFailure ?? SMBTransportError.connectionClosed),
                at: now
            )
            return .stopped(revision: state.revision)
        }

        let maximumCharge = SMB2Credit.charge(forPayloadLength: UInt64(maximumLength))
        let waitIfUnavailable = state.window.committedSlotCount == 0
        let revisionBeforeReservation = state.revision
        let creditRevisionBeforeReservation = state.creditRevision
        _ = transitionTransferRequest(handle.identifier, .reservationPending(slotIndex: slotIndex))
        let preparationCredit: SMBTransferCreditPreparation
        do {
            preparationCredit = try await reserveTransferCredit(
                maximumCharge: maximumCharge,
                waitIfUnavailable: waitIfUnavailable,
                command: SMB2Commands.write,
                treeId: state.treeId,
                generation: generation,
                requestIdentity: requestIdentity
            )
        } catch {
            let failureTime = sessionTime.now()
            _ = transitionTransferRequest(
                handle.identifier,
                .reservationSettled(slotIndex: slotIndex, charge: 0, cancellationToken: nil)
            )
            _ = transitionTransferRequest(
                handle.identifier,
                .revokePreparing(slotIndex: slotIndex, at: failureTime)
            )
            if let refusal = activePostAuthRequestRecords[requestIdentity]?.transferOwner?.admissionRefusal {
                stopWriteTransfer(
                    state,
                    for: .offsetFailure(offset: offset, error: refusal.callerError),
                    at: failureTime
                )
            } else if Task.isCancelled {
                stopWriteTransferForOwnerCancellation(state, at: failureTime)
            } else if isTreeUnavailable(error) {
                stopWriteTransfer(
                    state,
                    for: .offsetFailure(offset: offset, error: error),
                    at: failureTime
                )
            } else {
                stopWriteTransfer(
                    state,
                    for: .sessionFailure(wireFailure ?? error),
                    at: failureTime
                )
            }
            await completeReadyOperationBarriers()
            return .stopped(revision: state.revision)
        }
        _ = transitionTransferRequest(
            handle.identifier,
            .reservationSettled(
                slotIndex: slotIndex,
                charge: preparationCredit.charge,
                cancellationToken: preparationCredit.cancellationToken
            )
        )
        let reserved = (charge: preparationCredit.charge, balance: preparationCredit.balance)

        let afterReservationTime = sessionTime.now()
        let operationDeadlineReached = state.operationDeadline.map { afterReservationTime >= $0 } ?? false
        let reservationCancelled = Task.isCancelled
        let windowStoppedAfterReservation = state.window.isStopped
        let generationActiveAfterReservation = isGenerationActive(state.generation)
        if reservationCancelled || windowStoppedAfterReservation || operationDeadlineReached
            || !generationActiveAfterReservation {
            if reserved.charge > 0 { await refundCredit(charge: reserved.charge) }
            _ = transitionTransferRequest(
                handle.identifier,
                .revokePreparing(slotIndex: slotIndex, at: sessionTime.now())
            )
            if reservationCancelled {
                stopWriteTransferForOwnerCancellation(state, at: afterReservationTime)
            } else if operationDeadlineReached {
                stopWriteTransfer(state, for: .operationDeadline, at: afterReservationTime)
            } else if !state.window.isStopped {
                stopWriteTransfer(
                    state,
                    for: .sessionFailure(wireFailure ?? SMBTransportError.connectionClosed),
                    at: afterReservationTime
                )
            }
            return .stopped(revision: state.revision)
        }

        guard reserved.charge > 0 else {
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: nil))
            return .wait(
                revision: revisionBeforeReservation,
                creditRevision: creditRevisionBeforeReservation
            )
        }

        let requestLength = min(
            maximumLength,
            Int(clamping: UInt64(reserved.charge) * UInt64(SMB2Credit.unitSize))
        )
        let requestData = Array(sourceBuffer[sourceIndex..<(sourceIndex + requestLength)])
        let creditReservation = SMBPreReservedCredit(
            charge: reserved.charge,
            treeIdentity: preparationCredit.treeIdentity,
            requestIdentity: preparationCredit.requestIdentity,
            cancellationToken: preparationCredit.cancellationToken
        )
        let requestMessageID = nextMessageId(
            charge: SMB2Credit.charge(forPayloadLength: UInt64(requestLength))
        )
        let packet: [UInt8]
        let requestHeader: SMB2Header
        do {
            try validateFileIdAdmission(command: SMB2Commands.write, treeId: state.treeId, fileId: state.fileId, cleanupFileId: nil)
            packet = try SMB2Write.encodeRequest(
                messageId: requestMessageID,
                sessionId: sessionId,
                treeId: state.treeId,
                fileId: state.fileId,
                offset: offset,
                data: requestData
            )
            requestHeader = try SMB2Header.decode(packet)
        } catch {
            await refundUnclaimedCredit(creditReservation)
            let failureTime = sessionTime.now()
            _ = transitionTransferRequest(
                handle.identifier,
                .revokePreparing(slotIndex: slotIndex, at: failureTime)
            )
            stopWriteTransfer(
                state,
                for: .offsetFailure(offset: offset, error: error),
                at: failureTime
            )
            return .stopped(revision: state.revision)
        }

        guard case .ticket(let ticket?) = transitionTransferRequest(
            handle.identifier,
            .commit(
                slotIndex: slotIndex,
                identity: requestIdentity,
                messageID: requestMessageID,
                requestedLength: UInt32(requestLength),
                at: nil
            )
        ) else {
            await refundUnclaimedCredit(creditReservation)
            let now = sessionTime.now()
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: now))
            if !state.window.isStopped {
                stopWriteTransfer(
                    state,
                    for: .sessionFailure(wireFailure ?? SMBTransportError.connectionClosed),
                    at: now
                )
            }
            return .stopped(revision: state.revision)
        }

        debugDump("WRITE request", packet)
        if postAuthActive {
            do {
                _ = try await enqueuePostAuthRequest(
                    identity: requestIdentity,
                    packet: packet,
                    header: requestHeader,
                    generation: generation,
                    responseLabel: "WRITE transfer response",
                    longPoll: false,
                    requestTimeoutPolicy: .eligible,
                    responseProtectionPolicy: encryptionKey == nil ? .sessionDefault : .encryptedRequest,
                    cleanupKey: nil,
                    treeIdentity: preparationCredit.treeIdentity,
                    cleanupTreeIdentity: nil,
                    cleanupDeadlines: nil,
                    creditReservation: creditReservation,
                    sendKind: .signed,
                    transferTicket: ticket
                )
            } catch {
                if let refusal = activePostAuthRequestRecords[requestIdentity]?.transferOwner?.admissionRefusal {
                    refuseTransferRequestForAdmission(ticket, refusal: refusal)
                } else if isTreeUnavailable(error) {
                    refuseTransferRequestForTree(ticket, error: error)
                } else {
                    terminateTransferAdmissionFailure(ticket, error: error)
                    await creditFailureTask?.value
                }
                await refundUnclaimedCredit(creditReservation)
                return .stopped(revision: state.revision)
            }
        } else {
            _ = transitionTransferRequest(
                ticket.transferIdentifier,
                .wireCommitted(ticket, messageId: requestHeader.messageId, charge: reserved.charge)
            )
            registerPendingResponse(
                packet: packet,
                requestHeader: requestHeader,
                requestIdentity: requestIdentity,
                generation: generation,
                label: "WRITE transfer response",
                requestTimeoutPolicy: .eligible,
                responseProtectionPolicy: encryptionKey == nil ? .sessionDefault : .encryptedRequest,
                completionTarget: .transfer(ticket),
                send: { [weak self] packet, messageId, preparedCreditCharge in
                    guard let self else { throw CancellationError() }
                    try await self.sendSigned(
                        packet,
                        messageId: messageId,
                        generation: generation,
                        creditReservation: preparedCreditCharge == nil ? creditReservation : nil,
                        preparedCreditCharge: preparedCreditCharge,
                        creditRequestAlreadyApplied: preparedCreditCharge != nil
                    )
                }
            )
        }
        signalWriteTransfer(state)
        return .committed(
            length: UInt32(requestLength),
            creditBalance: reserved.balance,
            creditRevision: creditRevisionBeforeReservation
        )
    }

    fileprivate func stepReadTransfer(
        _ handle: SMBReadTransferHandle,
        finishing: SMBReadTransferDriverFinish?
    ) async -> SMBReadTransferDriverAction {
        switch finishing {
        case .retirement(let retirementFinish):
            finishReadTransferRetirement(
                handle,
                ticket: retirementFinish.ticket,
                advanceFrontier: retirementFinish.advanceFrontier,
                callbackError: retirementFinish.callbackError,
                callerCancelled: retirementFinish.callerCancelled
            )
        case .decodedRead(let ticket, let result):
            finishReadTransferDecode(handle, ticket: ticket, result: result)
        case nil:
            break
        }

        var creditWaitRevision: UInt64?
        while true {
            guard let state = readTransfers[handle.identifier] else { return .complete }
            if Task.isCancelled {
                stopReadTransferForOwnerCancellation(state, at: sessionTime.now())
                creditWaitRevision = nil
            } else if let deadline = state.operationDeadline,
                      sessionTime.now() >= deadline,
                      !state.operationDeadlineStopRecorded {
                stopReadTransfer(state, for: .operationDeadline, at: sessionTime.now())
                creditWaitRevision = nil
            }
            if let retirement = nextReadTransferRetirement(handle) {
                return .retirement(retirement)
            }
            if let decode = nextReadTransferDecode(handle) {
                return .decode(decode)
            }
            if let creditWaitRevision,
               creditWaitRevision == state.creditRevision,
               !state.window.isStopped {
                await waitForReadTransferEvent(handle, after: state.revision)
                continue
            }
            creditWaitRevision = nil

            let admission = await admitReadTransferRequest(handle)
            switch admission {
            case .retry:
                continue
            case .wait(let revision, let admissionCreditRevision):
                creditWaitRevision = admissionCreditRevision
                guard let current = readTransfers[handle.identifier] else { return .complete }
                if current.window.requestFrontier >= current.endOffset, current.window.wireDrained {
                    switch await finishReadTransferAfterDrain(handle) {
                    case .wait(let currentRevision):
                        await waitForReadTransferEvent(handle, after: currentRevision)
                    case .rebase:
                        creditWaitRevision = nil
                    case .finished(let error):
                        if let error { return .failed(error) }
                        return .complete
                    }
                } else {
                    await waitForReadTransferEvent(handle, after: revision)
                }
            case .stopped(let revision):
                creditWaitRevision = nil
                guard let current = readTransfers[handle.identifier] else { return .complete }
                if current.window.terminallyClosed {
                    await closeTransportAndWait(cause: "read_transfer_terminal_drain")
                }
                guard let currentAfterClose = readTransfers[handle.identifier] else { return .complete }
                if currentAfterClose.window.wireDrained {
                    switch await finishReadTransferAfterDrain(handle) {
                    case .wait(let currentRevision):
                        await waitForReadTransferEvent(handle, after: currentRevision)
                    case .rebase:
                        creditWaitRevision = nil
                    case .finished(let error):
                        if let error { return .failed(error) }
                        return .complete
                    }
                } else {
                    await waitForReadTransferEvent(handle, after: max(revision, currentAfterClose.revision))
                }
            case .committed(let balance, let reservationCreditRevision):
                guard let current = readTransfers[handle.identifier] else { return .complete }
                creditWaitRevision = balance == 0 && current.creditRevision == reservationCreditRevision
                    ? reservationCreditRevision
                    : nil
            case .complete:
                return .complete
            }
        }
    }

    fileprivate func beginReadTransfer(
        treeId: UInt32,
        fileId: [UInt8],
        offset: UInt64,
        length: UInt64,
        operationDeadline: ContinuousClock.Instant?
    ) throws -> SMBReadTransferHandle {
        let (endOffset, overflow) = offset.addingReportingOverflow(length)
        guard !overflow else { throw SMBCodecError.invalidValue("SMB read offset overflow") }
        guard let generation = readerLifecycle.activeGeneration else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        try validateFileIdAdmission(command: SMB2Commands.read, treeId: treeId, fileId: fileId, cleanupFileId: nil)
        nextTransferIdentifier &+= 1
        let handle = SMBReadTransferHandle(identifier: nextTransferIdentifier, generation: generation)
        readTransfers[handle.identifier] = SMBSessionReadTransfer(
            handle: handle,
            generation: generation,
            treeId: treeId,
            fileId: fileId,
            startingOffset: offset,
            endOffset: endOffset,
            operationDeadline: operationDeadline
        )
        return handle
    }

    private func waitForReadTransferEvent(_ handle: SMBReadTransferHandle, after revision: UInt64) async {
        guard let state = readTransfers[handle.identifier], state.revision == revision else { return }
        await withCheckedContinuation { continuation in
            guard let current = readTransfers[handle.identifier], current.revision == revision else {
                continuation.resume()
                return
            }
            current.eventWaiters.append(continuation)
        }
    }

    fileprivate func admitReadTransferRequest(_ handle: SMBReadTransferHandle) async -> SMBReadTransferAdmissionResult {
        guard let state = readTransfers[handle.identifier] else { return .complete }
        if Task.isCancelled {
            stopReadTransferForOwnerCancellation(state, at: sessionTime.now())
            return .stopped(revision: state.revision)
        }
        if let deadline = state.operationDeadline {
            let now = sessionTime.now()
            if now >= deadline {
                stopReadTransfer(state, for: .operationDeadline, at: now)
                return .stopped(revision: state.revision)
            }
        }
        guard !state.window.isStopped, isGenerationActive(state.generation) else {
            if !state.window.isStopped {
                stopReadTransfer(
                    state,
                    for: .sessionFailure(wireFailure ?? SMBTransportError.connectionClosed),
                    at: sessionTime.now()
                )
            }
            return .stopped(revision: state.revision)
        }
        guard !state.window.hasReadyRetirement else { return .retry }
        let requestFrontier = state.window.requestFrontier
        guard requestFrontier < state.endOffset else {
            return .wait(revision: state.revision, creditRevision: nil)
        }
        let remaining = state.endOffset - requestFrontier
        let candidateLength = UInt32(min(
            remaining,
            UInt64(min(negotiatedReadChunkSize(), Int(SMBTransferWindow.maximumSlotLength)))
        ))
        guard let preparationIdentity = makeRequestIdentity(generation: state.generation) else {
            let error = SMBCodecError.invalidValue("SMB request sequence exhausted")
            stopReadTransfer(
                state,
                for: .offsetFailure(offset: requestFrontier, error: error),
                at: sessionTime.now()
            )
            return .stopped(revision: state.revision)
        }
        let preparing = transitionTransferRequest(
            handle.identifier,
            .beginPreparing(
                identity: preparationIdentity,
                candidateLength: candidateLength,
                countsTowardWireDrain: true,
                supplierOwned: false
            )
        )
        guard case .slot(let slotIndex?) = preparing else {
            return .wait(revision: state.revision, creditRevision: nil)
        }

        let maximumCharge = SMB2Credit.charge(forPayloadLength: UInt64(candidateLength))
        let waitIfUnavailable = state.window.committedSlotCount == 0
        let revisionBeforeReservation = state.revision
        let creditRevisionBeforeReservation = state.creditRevision
        _ = transitionTransferRequest(handle.identifier, .reservationPending(slotIndex: slotIndex))
        let preparationCredit: SMBTransferCreditPreparation
        do {
            preparationCredit = try await reserveTransferCredit(
                maximumCharge: maximumCharge,
                waitIfUnavailable: waitIfUnavailable,
                command: SMB2Commands.read,
                treeId: state.treeId,
                generation: state.generation,
                requestIdentity: preparationIdentity
            )
        } catch {
            let failureTime = sessionTime.now()
            _ = transitionTransferRequest(
                handle.identifier,
                .reservationSettled(slotIndex: slotIndex, charge: 0, cancellationToken: nil)
            )
            _ = transitionTransferRequest(
                handle.identifier,
                .revokePreparing(slotIndex: slotIndex, at: failureTime)
            )
            if let refusal = activePostAuthRequestRecords[preparationIdentity]?.transferOwner?.admissionRefusal {
                stopReadTransfer(
                    state,
                    for: .offsetFailure(offset: requestFrontier, error: refusal.callerError),
                    at: failureTime
                )
            } else if Task.isCancelled {
                stopReadTransferForOwnerCancellation(state, at: failureTime)
            } else if isTreeUnavailable(error) {
                stopReadTransfer(
                    state,
                    for: .offsetFailure(offset: requestFrontier, error: error),
                    at: failureTime
                )
            } else {
                stopReadTransfer(state, for: .sessionFailure(wireFailure ?? error), at: failureTime)
            }
            signalReadTransfer(state)
            await completeReadyOperationBarriers()
            return .stopped(revision: state.revision)
        }
        _ = transitionTransferRequest(
            handle.identifier,
            .reservationSettled(
                slotIndex: slotIndex,
                charge: preparationCredit.charge,
                cancellationToken: preparationCredit.cancellationToken
            )
        )
        let reserved = (charge: preparationCredit.charge, balance: preparationCredit.balance)

        let afterReservationTime: ContinuousClock.Instant?
        let operationDeadlineReached: Bool
        if let deadline = state.operationDeadline {
            let time = sessionTime.now()
            afterReservationTime = time
            operationDeadlineReached = time >= deadline
        } else {
            afterReservationTime = nil
            operationDeadlineReached = false
        }
        let reservationCancelled = Task.isCancelled
        if reservationCancelled || state.window.isStopped || operationDeadlineReached {
            let observedAt = afterReservationTime ?? sessionTime.now()
            if reserved.charge > 0 {
                await refundCredit(charge: reserved.charge)
            }
            _ = transitionTransferRequest(
                handle.identifier,
                .revokePreparing(slotIndex: slotIndex, at: sessionTime.now())
            )
            if reservationCancelled {
                stopReadTransferForOwnerCancellation(state, at: observedAt)
            } else if operationDeadlineReached {
                stopReadTransfer(state, for: .operationDeadline, at: observedAt)
            }
            signalReadTransfer(state)
            return .stopped(revision: state.revision)
        }

        if state.window.hasReadyRetirement {
            if reserved.charge > 0 {
                await refundCredit(charge: reserved.charge)
            }
            let time = state.window.isStopped ? sessionTime.now() : nil
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: time))
            return .retry
        }

        guard reserved.charge > 0 else {
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: nil))
            return .wait(
                revision: revisionBeforeReservation,
                creditRevision: creditRevisionBeforeReservation
            )
        }

        let reservation = SMBPreReservedCredit(
            charge: reserved.charge,
            treeIdentity: preparationCredit.treeIdentity,
            requestIdentity: preparationCredit.requestIdentity,
            cancellationToken: preparationCredit.cancellationToken
        )
        let deadlineReachedBeforeSend: Bool
        if let deadline = state.operationDeadline {
            deadlineReachedBeforeSend = sessionTime.now() >= deadline
        } else {
            deadlineReachedBeforeSend = false
        }
        // Read the non-Sendable transfer state before the condition: `||` takes autoclosures, and
        // the Linux Swift 6.2 compiler rejects capturing `state` in them (SendingRisksDataRace).
        let windowStopped = state.window.isStopped
        let generationActive = isGenerationActive(state.generation)
        if Task.isCancelled || windowStopped || !generationActive || deadlineReachedBeforeSend {
            await refundUnclaimedCredit(reservation)
            let observedAt = sessionTime.now()
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: observedAt))
            if Task.isCancelled {
                stopReadTransferForOwnerCancellation(state, at: observedAt)
            } else if let deadline = state.operationDeadline, observedAt >= deadline {
                stopReadTransfer(state, for: .operationDeadline, at: observedAt)
            } else {
                stopReadTransfer(
                    state,
                    for: .sessionFailure(wireFailure ?? SMBTransportError.connectionClosed),
                    at: observedAt
                )
            }
            signalReadTransfer(state)
            return .stopped(revision: state.revision)
        }

        let requestLength = UInt32(min(UInt64(candidateLength), reservation.payloadLimit))
        let requestMessageID = nextMessageId(
            charge: SMB2Credit.charge(forPayloadLength: UInt64(requestLength))
        )
        let packet: [UInt8]
        let requestHeader: SMB2Header
        do {
            try validateFileIdAdmission(command: SMB2Commands.read, treeId: state.treeId, fileId: state.fileId, cleanupFileId: nil)
            packet = try SMB2Read.encodeRequest(
                messageId: requestMessageID,
                sessionId: sessionId,
                treeId: state.treeId,
                fileId: state.fileId,
                offset: requestFrontier,
                length: requestLength
            )
            requestHeader = try SMB2Header.decode(packet)
        } catch {
            await refundUnclaimedCredit(reservation)
            let failureTime = sessionTime.now()
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: failureTime))
            stopReadTransfer(
                state,
                for: .offsetFailure(offset: requestFrontier, error: error),
                at: failureTime
            )
            signalReadTransfer(state)
            return .stopped(revision: state.revision)
        }

        let generation = state.generation
        let requestIdentity = preparationIdentity
        guard case .ticket(let ticket?) = transitionTransferRequest(
            handle.identifier,
            .commit(
                slotIndex: slotIndex,
                identity: requestIdentity,
                messageID: requestMessageID,
                requestedLength: requestLength,
                at: nil
            )
        ) else {
            await refundUnclaimedCredit(reservation)
            let time = state.window.isStopped ? sessionTime.now() : nil
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: time))
            signalReadTransfer(state)
            return .stopped(revision: state.revision)
        }

        debugDump("READ request", packet)
        if postAuthActive {
            do {
                _ = try await enqueuePostAuthRequest(
                    identity: requestIdentity,
                    packet: packet,
                    header: requestHeader,
                    generation: generation,
                    responseLabel: "READ transfer response",
                    longPoll: false,
                    requestTimeoutPolicy: .eligible,
                    responseProtectionPolicy: encryptionKey == nil ? .sessionDefault : .encryptedRequest,
                    cleanupKey: nil,
                    treeIdentity: preparationCredit.treeIdentity,
                    cleanupTreeIdentity: nil,
                    cleanupDeadlines: nil,
                    creditReservation: reservation,
                    sendKind: .signed,
                    transferTicket: ticket
                )
            } catch {
                if let refusal = activePostAuthRequestRecords[requestIdentity]?.transferOwner?.admissionRefusal {
                    refuseTransferRequestForAdmission(ticket, refusal: refusal)
                } else if isTreeUnavailable(error) {
                    refuseTransferRequestForTree(ticket, error: error)
                } else {
                    terminateTransferAdmissionFailure(ticket, error: error)
                    await creditFailureTask?.value
                }
                await refundUnclaimedCredit(reservation)
                return .stopped(revision: state.revision)
            }
        } else {
            _ = transitionTransferRequest(
                ticket.transferIdentifier,
                .wireCommitted(ticket, messageId: requestHeader.messageId, charge: reservation.charge)
            )
            registerPendingResponse(
                packet: packet,
                requestHeader: requestHeader,
                requestIdentity: requestIdentity,
                generation: generation,
                label: "READ transfer response",
                requestTimeoutPolicy: .eligible,
                responseProtectionPolicy: encryptionKey == nil ? .sessionDefault : .encryptedRequest,
                completionTarget: .transfer(ticket),
                send: { [weak self] packet, messageId, preparedCreditCharge in
                    guard let self else { throw CancellationError() }
                    try await self.sendSigned(
                        packet,
                        messageId: messageId,
                        generation: generation,
                        creditReservation: preparedCreditCharge == nil ? reservation : nil,
                        preparedCreditCharge: preparedCreditCharge,
                        creditRequestAlreadyApplied: preparedCreditCharge != nil
                    )
                }
            )
        }
        return .committed(creditBalance: reserved.balance, creditRevision: creditRevisionBeforeReservation)
    }

    fileprivate func nextReadTransferRetirement(_ handle: SMBReadTransferHandle) -> SMBTransferRetirement? {
        guard let state = readTransfers[handle.identifier] else { return nil }
        if state.window.selectedStopReason().map(Self.isReadTransferStopTerminalPriority) == true {
            discardCompletedReadTransferSlots(state)
            return nil
        }
        if case .retirement(let retirement) = transitionTransferRequest(handle.identifier, .beginDelivery) {
            return retirement
        }
        return nil
    }

    fileprivate func nextReadTransferDecode(_ handle: SMBReadTransferHandle) -> SMBReadTransferDecodeWork? {
        guard let state = readTransfers[handle.identifier],
              let (ticket, frame) = state.pendingReadDecodes.first else {
            return nil
        }
        state.pendingReadDecodes.removeValue(forKey: ticket)
        guard case .bool(true) = transitionTransferRequest(handle.identifier, .beginDecode(ticket)) else { return nil }
        return SMBReadTransferDecodeWork(ticket: ticket, frame: frame)
    }

    fileprivate func finishReadTransferRetirement(
        _ handle: SMBReadTransferHandle,
        ticket: SMBTransferTicket,
        advanceFrontier: Bool,
        callbackError: Error? = nil,
        callerCancelled: Bool = false
    ) {
        guard let state = readTransfers[handle.identifier] else { return }
        let now = sessionTime.now()
        if callerCancelled {
            stopReadTransferForOwnerCancellation(state, at: now)
        } else if let callbackError {
            stopReadTransfer(
                state,
                for: .offsetFailure(offset: ticket.offset, error: callbackError),
                at: now
            )
        }
        let deliveryOutcome: SMBTransferDeliveryState
        if let callbackError {
            _ = callbackError
            deliveryOutcome = .failed
        } else if callerCancelled || !advanceFrontier {
            deliveryOutcome = .discarded
        } else {
            deliveryOutcome = .delivered
        }
        _ = transitionTransferRequest(
            handle.identifier,
            .finishDelivery(
                ticket,
                advanceFrontier: advanceFrontier && callbackError == nil && !callerCancelled,
                outcome: deliveryOutcome
            )
        )
    }

    private func finishReadTransferDecode(
        _ handle: SMBReadTransferHandle,
        ticket: SMBTransferTicket,
        result: SMBTransferFinalResult
    ) {
        guard let state = readTransfers[handle.identifier] else { return }
        let completionTime: ContinuousClock.Instant?
        if case .failure = result {
            completionTime = sessionTime.now()
        } else {
            completionTime = state.window.isStopped ? sessionTime.now() : nil
        }
        guard case .bool(true) = transitionTransferRequest(
            handle.identifier,
            .finishDecode(ticket, result: result, at: completionTime)
        ) else { return }
        if case .failure(let error, _) = result {
            stopReadTransfer(
                state,
                for: .offsetFailure(offset: ticket.offset, error: error),
                at: completionTime ?? sessionTime.now()
            )
        } else {
            signalReadTransfer(state)
        }
    }

    fileprivate func stopReadTransferForCancellation(_ handle: SMBReadTransferHandle) {
        guard let state = readTransfers[handle.identifier] else { return }
        stopReadTransferForOwnerCancellation(state, at: sessionTime.now())
    }

    fileprivate func finishReadTransferAfterDrain(_ handle: SMBReadTransferHandle) async -> SMBReadTransferDrainResult {
        guard let state = readTransfers[handle.identifier] else { return .finished(nil) }
        guard state.window.wireDrained else { return .wait(revision: state.revision) }

        let drainedAt = sessionTime.now()
        if state.window.drainDeadlineHasWon(at: drainedAt) {
            _ = transitionTransferRequest(
                handle.identifier,
                .stop(
                    .sessionFailure(SMBTransportError.timedOut),
                    at: drainedAt,
                    cleanupTimeout: cleanupTimeout,
                    operationDeadline: state.operationDeadline
                )
            )
            await closeTransportAndWait(
                cause: "read_transfer_drain_timeout",
                diagnosticError: SMBTransportError.timedOut
            )
        }

        if state.window.terminallyClosed {
            _ = transitionTransferRequest(handle.identifier, .terminalJoin(at: sessionTime.now()))
        } else {
            discardCompletedReadTransferSlots(state)
        }

        guard state.window.epochReady() else {
            return .wait(revision: state.revision)
        }

        if case .readBoundary(let boundaryOffset, let requestedLength, let receivedLength)? = state.window.selectedStopReason(),
           receivedLength > 0,
           receivedLength < requestedLength {
            let (nextOffset, overflow) = boundaryOffset.addingReportingOverflow(UInt64(receivedLength))
            guard !overflow,
                  case .epoch(true) = transitionTransferRequest(
                    handle.identifier,
                    .beginNextEpoch(offset: nextOffset)
                  ) else {
                let error = SMBCodecError.invalidValue("invalid short READ rebase offset")
                await removeReadTransfer(state)
                return .finished(error)
            }
            await cancelReadTransferDrainTimer(state)
            signalReadTransfer(state)
            return .rebase
        }

        let error: Error?
        if case .readBoundary? = state.window.selectedStopReason() {
            let received = state.window.retireFrontier >= state.startingOffset
                ? state.window.retireFrontier - state.startingOffset
                : 0
            error = SMBReadTransferShortRead(expected: state.endOffset - state.startingOffset, received: received)
        } else {
            // Not `??`: its autoclosure would capture the non-Sendable `state` (see the admission check).
            if let selected = state.window.selectedError() {
                error = selected
            } else if state.window.terminallyClosed {
                error = wireFailure
            } else {
                error = nil
            }
        }
        await removeReadTransfer(state)
        return .finished(error)
    }

    private static func isReadTransferStopTerminalPriority(_ reason: SMBTransferStopReason) -> Bool {
        switch reason {
        case .callerCancelled, .operationDeadline, .sessionFailure:
            true
        case .offsetFailure, .readBoundary:
            false
        }
    }

    private func completeReadTransferRequest(
        _ ticket: SMBTransferTicket,
        frame: SMBReceivedFrame,
        status: UInt32,
        deferPayloadDecode: Bool,
        prevalidatedPayloadLength: UInt32?
    ) {
        guard let state = readTransfers[ticket.transferIdentifier], ticket.epoch == state.window.epoch else { return }
        let result: SMBTransferFinalResult
        var boundaryLength: UInt32?
        var deferredDecodeFrame: SMBReceivedFrame?
        if status == SMB2Status.endOfFile {
            result = .success(payload: [])
            boundaryLength = 0
        } else if status != SMB2Status.success {
            do {
                try SMBErrorMapper.throwIfFailure(status: status, operation: "READ")
                result = .success(payload: [])
                boundaryLength = 0
            } catch {
                result = .failure(error: error, isSessionFatal: false)
            }
        } else {
            do {
                if deferPayloadDecode {
                    let payloadLength: Int
                    if let prevalidatedPayloadLength {
                        payloadLength = Int(prevalidatedPayloadLength)
                    } else {
                        payloadLength = try SMB2Read.responsePayloadLength(frame.bytes)
                    }
                    guard payloadLength <= Int(ticket.requestedLength) else {
                        throw SMBCodecError.invalidValue("SMB read returned more data than requested")
                    }
                    result = .pendingReadDecode
                    deferredDecodeFrame = frame
                    if payloadLength < Int(ticket.requestedLength) {
                        boundaryLength = UInt32(payloadLength)
                    }
                } else {
                    let payload = try SMB2Read.decodeResponse(frame.bytes)
                    guard payload.count <= Int(ticket.requestedLength) else {
                        throw SMBCodecError.invalidValue("SMB read returned more data than requested")
                    }
                    result = .success(payload: payload)
                    if payload.count < Int(ticket.requestedLength) {
                        boundaryLength = UInt32(payload.count)
                    }
                }
            } catch {
                result = .failure(error: error, isSessionFatal: false)
            }
        }
        let acceptanceTime = state.window.isStopped ? sessionTime.now() : nil
        guard case .bool(true) = transitionTransferRequest(
            ticket.transferIdentifier,
            .acceptFinal(ticket, result: result, at: acceptanceTime)
        ) else { return }
        if let deferredDecodeFrame {
            state.pendingReadDecodes[ticket] = deferredDecodeFrame
        }
        var stopped = false
        switch result {
        case .failure(let error, _):
            stopReadTransfer(
                state,
                for: .offsetFailure(offset: ticket.offset, error: error),
                at: sessionTime.now()
            )
            stopped = true
        case .pendingReadDecode:
            if let boundaryLength {
                stopReadTransfer(
                    state,
                    for: .readBoundary(
                        offset: ticket.offset,
                        requestedLength: ticket.requestedLength,
                        receivedLength: boundaryLength
                    ),
                    at: sessionTime.now()
                )
                stopped = true
            }
        case .success:
            if let boundaryLength {
                stopReadTransfer(
                    state,
                    for: .readBoundary(
                        offset: ticket.offset,
                        requestedLength: ticket.requestedLength,
                        receivedLength: boundaryLength
                    ),
                    at: sessionTime.now()
                )
                stopped = true
            }
        }
        if !stopped { signalReadTransfer(state) }
    }

    private func failReadTransferRequest(_ ticket: SMBTransferTicket, error: Error) {
        guard let state = readTransfers[ticket.transferIdentifier], ticket.epoch == state.window.epoch else { return }
        let failureTime = sessionTime.now()
        _ = transitionTransferRequest(
            ticket.transferIdentifier,
            .acceptFinal(ticket, result: .failure(error: error, isSessionFatal: true), at: failureTime)
        )
        stopReadTransfer(state, for: .sessionFailure(error), at: failureTime)
    }

    private func readTransferSendStarted(_ ticket: SMBTransferTicket) {
        guard let state = readTransfers[ticket.transferIdentifier] else { return }
        if case .bool(true) = transitionTransferRequest(ticket.transferIdentifier, .sendStarted(ticket)),
           state.window.isStopped {
            signalReadTransfer(state)
        }
    }

    private func readTransferFullySent(
        _ ticket: SMBTransferTicket,
        responseDeadline: ContinuousClock.Instant?,
        at time: ContinuousClock.Instant?
    ) {
        guard let state = readTransfers[ticket.transferIdentifier] else { return }
        if case .bool(true) = transitionTransferRequest(
            ticket.transferIdentifier,
            .fullySent(ticket, responseDeadline: responseDeadline, at: time)
        ) {
            if state.window.isStopped {
                scheduleReadTransferDrainTimer(state)
                signalReadTransfer(state)
            }
        }
    }

    private func readTransferSendOwnerFinished(_ ticket: SMBTransferTicket) {
        guard let state = readTransfers[ticket.transferIdentifier] else { return }
        let time = state.window.isStopped ? sessionTime.now() : nil
        if case .bool(true) = transitionTransferRequest(
            ticket.transferIdentifier,
            .sendOwnerReturned(ticket, at: time)
        ), state.window.isStopped {
            signalReadTransfer(state)
        }
    }

    private func stopReadTransferForOwnerCancellation(_ state: SMBSessionReadTransfer, at time: ContinuousClock.Instant) {
        if let deadline = state.operationDeadline, time >= deadline {
            stopReadTransfer(state, for: .operationDeadline, at: time)
        } else {
            stopReadTransfer(state, for: .callerCancelled, at: time)
        }
    }

    private func stopReadTransfer(
        _ state: SMBSessionReadTransfer,
        for reason: SMBTransferStopReason,
        at time: ContinuousClock.Instant
    ) {
        if case .operationDeadline = reason { state.operationDeadlineStopRecorded = true }
        _ = transitionTransferRequest(
            state.handle.identifier,
            .stop(reason, at: time, cleanupTimeout: cleanupTimeout, operationDeadline: state.operationDeadline)
        )
        retireStoppedTransferTickets(in: state.window)
        scheduleReadTransferDrainTimer(state)
        signalReadTransfer(state)
    }

    private func scheduleReadTransferDrainTimer(_ state: SMBSessionReadTransfer) {
        guard state.window.isStopped, !state.window.wireDrained, let deadline = state.window.drainDeadline else { return }
        state.drainTimer?.cancel()
        let identity = UUID()
        state.drainTimerIdentity = identity
        let now = sessionTime.now()
        let duration = now < deadline ? now.duration(to: deadline) : .zero
        let sleeper = cleanupTimeoutSleeper
        let transferIdentifier = state.handle.identifier
        let executor = sessionExecutor
#if DEBUG
        let cancellationHook = readTransferDrainTimerCancellationHookForTesting
#endif
        state.drainTimer = Task.detached(executorPreference: executor) { [weak self] in
            do {
                try await sleeper(duration)
            } catch {
#if DEBUG
                await cancellationHook?(identity)
#endif
                return
            }
            executor.recordExecutionContextForTesting(.readTransferDrainTimerWake)
            await self?.readTransferDrainDeadlineDidFire(transferIdentifier, identity: identity)
        }
    }

    private func readTransferDrainDeadlineDidFire(_ identifier: UInt64, identity: UUID) {
        guard let state = readTransfers[identifier], state.drainTimerIdentity == identity else { return }
        state.drainTimer = nil
        state.drainTimerIdentity = nil
        let now = sessionTime.now()
        if state.window.drainDeadlineHasWon(at: now) {
            _ = transitionTransferRequest(
                identifier,
                .stop(
                    .sessionFailure(SMBTransportError.timedOut),
                    at: now,
                    cleanupTimeout: cleanupTimeout,
                    operationDeadline: state.operationDeadline
                )
            )
            signalReadTransfer(state)
            beginTransferDrainTerminalization(
                cause: "read_transfer_drain_timeout",
                error: SMBTransportError.timedOut
            )
        }
        signalReadTransfer(state)
    }

    private func discardCompletedReadTransferSlots(_ state: SMBSessionReadTransfer) {
        var changed = false
        for ticket in state.window.completedTickets {
            if case .bool(true) = transitionTransferRequest(
                state.handle.identifier,
                .discardCompleted(ticket, forStop: true)
            ) {
                changed = true
            }
        }
        if changed { signalReadTransfer(state) }
    }

    private func signalReadTransfer(_ state: SMBSessionReadTransfer) {
        state.revision &+= 1
        let waiters = state.eventWaiters
        state.eventWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func signalReadTransfersForCreditAvailability() {
        for state in readTransfers.values {
            state.creditRevision &+= 1
            signalReadTransfer(state)
        }
    }

    private func cancelReadTransferDrainTimer(_ state: SMBSessionReadTransfer) async {
        let timer = state.drainTimer
#if DEBUG
        let timerIdentity = state.drainTimerIdentity
#endif
        state.drainTimer = nil
        state.drainTimerIdentity = nil
#if DEBUG
        if let timerIdentity { readTransferDrainTimerWillJoinHookForTesting?(timerIdentity) }
#endif
        timer?.cancel()
        await timer?.value
    }

#if DEBUG
    func waitForReadTransfersStoppedForTesting() async {
        while let state = readTransfers.values.first(where: { !$0.window.isStopped }) {
            await waitForReadTransferEvent(state.handle, after: state.revision)
        }
    }

    func waitForWriteTransfersStoppedForTesting() async {
        while let state = writeTransfers.values.first(where: { !$0.window.isStopped }) {
            await waitForWriteTransferEvent(state.handle, after: state.revision)
        }
    }

    func readTransferCallbackLeaseCountsForTesting() -> (delivery: Int, retirement: Int) {
        readTransfers.values.reduce(into: (delivery: 0, retirement: 0)) { counts, state in
            let stateCounts = state.window.callbackLeaseCountsForTesting
            counts.delivery += stateCounts.delivery
            counts.retirement += stateCounts.retirement
        }
    }
#endif

    private func removeReadTransfer(_ state: SMBSessionReadTransfer) async {
        readTransfers.removeValue(forKey: state.handle.identifier)
        state.pendingReadDecodes.removeAll()
        let waiters = state.eventWaiters
        state.eventWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await cancelReadTransferDrainTimer(state)
    }

    private func completeWriteTransferRequest(
        _ ticket: SMBTransferTicket,
        frame: SMBReceivedFrame,
        status: UInt32,
        prevalidatedResult: SMBTransferFinalResult?
    ) {
        guard let state = writeTransfers[ticket.transferIdentifier],
              ticket.epoch == state.window.epoch else { return }
        let result = prevalidatedResult ?? decodeWriteTransferFinal(
            ticket,
            frame: frame,
            status: status
        )
        let completionTime = state.window.isStopped ? sessionTime.now() : nil
        guard case .bool(true) = transitionTransferRequest(
            ticket.transferIdentifier,
            .acceptFinal(ticket, result: result, at: completionTime)
        ) else { return }
        if case .failure(let error, _) = result {
            stopWriteTransfer(
                state,
                for: .offsetFailure(offset: ticket.offset, error: error),
                at: completionTime ?? sessionTime.now()
            )
        }
        if state.retireSuccessfulWritesInline {
            retireWritePrefixWithoutCallback(state)
        }
        signalWriteTransfer(state)
    }

    private func retireWritePrefixWithoutCallback(_ state: SMBSessionWriteTransfer) {
        while case .retirement(let retirement?) = transitionTransferRequest(
            state.handle.identifier,
            .beginDelivery
        ) {
            let advanceFrontier: Bool
            if case .success = retirement.result {
                advanceFrontier = true
            } else {
                advanceFrontier = false
            }
            _ = transitionTransferRequest(
                state.handle.identifier,
                .finishDelivery(
                    retirement.ticket,
                    advanceFrontier: advanceFrontier,
                    outcome: advanceFrontier ? .delivered : .discarded
                )
            )
            guard advanceFrontier else { break }
        }
    }

    private func decodeWriteTransferFinal(
        _ ticket: SMBTransferTicket,
        frame: SMBReceivedFrame,
        status: UInt32
    ) -> SMBTransferFinalResult {
        do {
            guard status == SMB2Status.success else {
                try SMBErrorMapper.throwIfFailure(status: status, operation: "WRITE")
                throw SMBCodecError.invalidValue("WRITE final response was not successful")
            }
            let count = try SMB2Write.decodeResponseCount(frame.bytes)
            guard count == ticket.requestedLength else {
                throw SMBCodecError.invalidValue(
                    "short SMB write: expected \(ticket.requestedLength) bytes, got \(count)"
                )
            }
            return .success(payload: [])
        } catch {
            return .failure(error: error, isSessionFatal: false)
        }
    }

    private func stopWriteTransferForEarlyFinal(
        _ target: SMBPendingResponseCompletionTarget,
        frame: SMBReceivedFrame,
        status: UInt32,
        at acceptedAt: ContinuousClock.Instant
    ) -> SMBTransferFinalResult? {
        guard case .transfer(let ticket) = target,
              let state = writeTransfers[ticket.transferIdentifier],
              ticket.epoch == state.window.epoch else {
            return nil
        }
        let result = decodeWriteTransferFinal(ticket, frame: frame, status: status)
        if case .failure(let error, _) = result {
            stopWriteTransfer(
                state,
                for: .offsetFailure(offset: ticket.offset, error: error),
                at: acceptedAt
            )
        }
        return result
    }

    private func failTransferRequest(_ ticket: SMBTransferTicket, error: Error) {
        let callerState: SMBRequestCallerState
        if error is CancellationError {
            callerState = .cancelled
        } else if let transportError = error as? SMBTransportError, transportError == .timedOut {
            callerState = .timedOut
        } else {
            callerState = .transportError
        }
        _ = transitionTransferRequest(
            ticket.transferIdentifier,
            .callerTerminal(ticket, state: callerState, wire: nil)
        )
        if readTransfers[ticket.transferIdentifier] != nil {
            failReadTransferRequest(ticket, error: error)
            return
        }
        guard let state = writeTransfers[ticket.transferIdentifier],
              ticket.epoch == state.window.epoch else { return }
        let failureTime = sessionTime.now()
        _ = transitionTransferRequest(
            ticket.transferIdentifier,
            .acceptFinal(ticket, result: .failure(error: error, isSessionFatal: true), at: failureTime)
        )
        stopWriteTransfer(state, for: .sessionFailure(error), at: failureTime)
    }

    private func transferSendStarted(_ ticket: SMBTransferTicket) {
        if readTransfers[ticket.transferIdentifier] != nil {
            readTransferSendStarted(ticket)
        } else if let state = writeTransfers[ticket.transferIdentifier],
                  case .bool(true) = transitionTransferRequest(ticket.transferIdentifier, .sendStarted(ticket)),
                  state.window.isStopped {
            signalWriteTransfer(state)
        }
    }

    private func transferFullySent(
        _ ticket: SMBTransferTicket,
        responseDeadline: ContinuousClock.Instant?,
        at time: ContinuousClock.Instant?
    ) {
        if readTransfers[ticket.transferIdentifier] != nil {
            readTransferFullySent(ticket, responseDeadline: responseDeadline, at: time)
        } else if let state = writeTransfers[ticket.transferIdentifier],
                  case .bool(true) = transitionTransferRequest(
                    ticket.transferIdentifier,
                    .fullySent(ticket, responseDeadline: responseDeadline, at: time)
                  ) {
            if state.window.isStopped {
                scheduleWriteTransferDrainTimer(state)
                signalWriteTransfer(state)
            }
        }
    }

    private func transferSendOwnerFinished(_ ticket: SMBTransferTicket) {
        if readTransfers[ticket.transferIdentifier] != nil {
            readTransferSendOwnerFinished(ticket)
        } else if let state = writeTransfers[ticket.transferIdentifier] {
            let time = state.window.isStopped ? sessionTime.now() : nil
            if case .bool(true) = transitionTransferRequest(
                ticket.transferIdentifier,
                .sendOwnerReturned(ticket, at: time)
            ), state.window.isStopped {
                signalWriteTransfer(state)
            }
        }
    }

    private func nextWriteTransferRetirement(
        _ handle: SMBWriteTransferHandle
    ) -> SMBTransferRetirement? {
        guard let state = writeTransfers[handle.identifier] else { return nil }
        if state.window.selectedStopReason().map(Self.isTransferStopTerminalPriority) == true {
            discardCompletedWriteTransferSlots(state)
            return nil
        }
        if case .retirement(let retirement) = transitionTransferRequest(handle.identifier, .beginDelivery) {
            return retirement
        }
        return nil
    }

    private func waitForWriteTransferEvent(_ handle: SMBWriteTransferHandle, after revision: UInt64) async {
        guard let state = writeTransfers[handle.identifier], state.revision == revision else { return }
        await withCheckedContinuation { continuation in
            guard let current = writeTransfers[handle.identifier], current.revision == revision else {
                continuation.resume()
                return
            }
            current.eventWaiters.append(continuation)
        }
    }

    private func stopWriteTransferForOwnerCancellation(
        _ state: SMBSessionWriteTransfer,
        at time: ContinuousClock.Instant
    ) {
        if let deadline = state.operationDeadline, time >= deadline {
            stopWriteTransfer(state, for: .operationDeadline, at: time)
        } else {
            stopWriteTransfer(state, for: .callerCancelled, at: time)
        }
    }

    private func stopWriteTransfer(
        _ state: SMBSessionWriteTransfer,
        for reason: SMBTransferStopReason,
        at time: ContinuousClock.Instant
    ) {
        if case .operationDeadline = reason { state.operationDeadlineStopRecorded = true }
        _ = transitionTransferRequest(
            state.handle.identifier,
            .stop(reason, at: time, cleanupTimeout: cleanupTimeout, operationDeadline: state.operationDeadline)
        )
        retireStoppedTransferTickets(in: state.window)
        scheduleWriteTransferDrainTimer(state)
        signalWriteTransfer(state)
    }

    private func scheduleWriteTransferDrainTimer(_ state: SMBSessionWriteTransfer) {
        guard state.window.isStopped, !state.window.wireDrained,
              let deadline = state.window.drainDeadline else { return }
        if state.drainTimer != nil,
           let scheduledDeadline = state.drainTimerDeadline,
           scheduledDeadline <= deadline {
            return
        }
        state.drainTimer?.cancel()
        let identity = UUID()
        state.drainTimerIdentity = identity
        state.drainTimerDeadline = deadline
        let now = sessionTime.now()
        let duration = now < deadline ? now.duration(to: deadline) : .zero
        let sleeper = cleanupTimeoutSleeper
        let transferIdentifier = state.handle.identifier
        let executor = sessionExecutor
        state.drainTimer = Task.detached(executorPreference: executor) { [weak self] in
            do {
                try await sleeper(duration)
            } catch {
                return
            }
            executor.recordExecutionContextForTesting(.writeTransferDrainTimerWake)
            await self?.writeTransferDrainDeadlineDidFire(transferIdentifier, identity: identity)
        }
        writeTransferDrainTimerScheduledHookForTesting?()
    }

    private func writeTransferDrainDeadlineDidFire(_ identifier: UInt64, identity: UUID) {
        guard let state = writeTransfers[identifier], state.drainTimerIdentity == identity else { return }
        state.drainTimer = nil
        state.drainTimerIdentity = nil
        state.drainTimerDeadline = nil
        let now = sessionTime.now()
        if state.window.drainDeadlineHasWon(at: now) {
            _ = transitionTransferRequest(
                identifier,
                .stop(
                    .sessionFailure(SMBTransportError.timedOut),
                    at: now,
                    cleanupTimeout: cleanupTimeout,
                    operationDeadline: state.operationDeadline
                )
            )
            signalWriteTransfer(state)
            beginTransferDrainTerminalization(
                cause: "write_transfer_drain_timeout",
                error: SMBTransportError.timedOut
            )
        }
        signalWriteTransfer(state)
    }

    /// Drain timer callbacks must not await the join they trigger. The transfer driver may
    /// still be suspended in a user callback, while this separate task joins the wire owners
    /// and reclaims the session's active request records.
    private func beginTransferDrainTerminalization(cause: String, error: Error) {
        terminateTransportWithoutJoin(cause: cause, diagnosticError: error)
        scheduleTerminalJoin(cause: cause, diagnosticError: error)
    }

    private func finishWriteTransferAfterDrain(_ handle: SMBWriteTransferHandle) async -> SMBWriteTransferDrainResult {
        guard let state = writeTransfers[handle.identifier] else { return .finished(nil) }
        guard state.window.wireDrained else { return .wait(revision: state.revision) }
        let drainedAt = sessionTime.now()
        if state.window.drainDeadlineHasWon(at: drainedAt) {
            _ = transitionTransferRequest(
                handle.identifier,
                .stop(
                    .sessionFailure(SMBTransportError.timedOut),
                    at: drainedAt,
                    cleanupTimeout: cleanupTimeout,
                    operationDeadline: state.operationDeadline
                )
            )
            await closeTransportAndWait(
                cause: "write_transfer_drain_timeout",
                diagnosticError: SMBTransportError.timedOut
            )
        }
        if state.window.terminallyClosed {
            _ = transitionTransferRequest(handle.identifier, .terminalJoin(at: sessionTime.now()))
        } else {
            discardCompletedWriteTransferSlots(state)
        }
        guard state.window.epochReady() else { return .wait(revision: state.revision) }
        let error: Error?
        if let selected = state.window.selectedError() {
            error = selected
        } else if state.window.terminallyClosed {
            error = wireFailure
        } else {
            error = nil
        }
        await removeWriteTransfer(state)
        return .finished(error)
    }

    private func discardCompletedWriteTransferSlots(_ state: SMBSessionWriteTransfer) {
        for ticket in state.window.completedTickets {
            _ = transitionTransferRequest(
                state.handle.identifier,
                .discardCompleted(ticket, forStop: true)
            )
        }
    }

    private func signalWriteTransfer(_ state: SMBSessionWriteTransfer) {
        state.revision &+= 1
        let waiters = state.eventWaiters
        state.eventWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func signalWriteTransfersForCreditAvailability() {
        for state in writeTransfers.values {
            state.creditRevision &+= 1
            signalWriteTransfer(state)
        }
    }

    private func cancelWriteTransferDrainTimer(_ state: SMBSessionWriteTransfer) async {
        let timer = state.drainTimer
        state.drainTimer = nil
        state.drainTimerIdentity = nil
        state.drainTimerDeadline = nil
        timer?.cancel()
        await timer?.value
    }

    private func removeWriteTransfer(_ state: SMBSessionWriteTransfer) async {
        writeTransfers.removeValue(forKey: state.handle.identifier)
        let waiters = state.eventWaiters
        state.eventWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await cancelWriteTransferDrainTimer(state)
    }

    private func markWriteTransfersSessionFailure(_ error: Error) {
        let now = sessionTime.now()
        for state in writeTransfers.values {
            if !state.window.isStopped {
                stopWriteTransfer(state, for: .sessionFailure(error), at: now)
            } else {
                _ = transitionTransferRequest(
                    state.handle.identifier,
                    .stop(
                        .sessionFailure(error),
                        at: now,
                        cleanupTimeout: cleanupTimeout,
                        operationDeadline: state.operationDeadline
                    )
                )
                retireStoppedTransferTickets(in: state.window)
                signalWriteTransfer(state)
            }
        }
    }

    private func markWriteTransfersTerminalClose(_ error: Error) {
        markWriteTransfersSessionFailure(error)
        for state in writeTransfers.values {
            _ = transitionTransferRequest(state.handle.identifier, .terminalClose)
            signalWriteTransfer(state)
        }
    }

    private func markWriteTransfersTerminalJoinComplete() {
        for state in writeTransfers.values {
            _ = transitionTransferRequest(
                state.handle.identifier,
                .terminalJoin(at: sessionTime.now())
            )
            signalWriteTransfer(state)
        }
    }

    private static func isTransferStopTerminalPriority(_ reason: SMBTransferStopReason) -> Bool {
        switch reason {
        case .callerCancelled, .operationDeadline, .sessionFailure:
            true
        case .offsetFailure, .readBoundary:
            false
        }
    }

    private func markReadTransfersSessionFailure(_ error: Error) {
        let now = sessionTime.now()
        for state in readTransfers.values {
            if !state.window.isStopped {
                stopReadTransfer(state, for: .sessionFailure(error), at: now)
            } else {
                _ = transitionTransferRequest(
                    state.handle.identifier,
                    .stop(
                        .sessionFailure(error),
                        at: now,
                        cleanupTimeout: cleanupTimeout,
                        operationDeadline: state.operationDeadline
                    )
                )
                retireStoppedTransferTickets(in: state.window)
                signalReadTransfer(state)
            }
        }
    }

    private func markReadTransfersTerminalClose(_ error: Error) {
        markReadTransfersSessionFailure(error)
        for state in readTransfers.values {
            _ = transitionTransferRequest(state.handle.identifier, .terminalClose)
            signalReadTransfer(state)
        }
    }

    private func markReadTransfersTerminalJoinComplete() {
        for state in readTransfers.values {
            state.pendingReadDecodes.removeAll()
            _ = transitionTransferRequest(
                state.handle.identifier,
                .terminalJoin(at: sessionTime.now())
            )
            signalReadTransfer(state)
        }
    }
}

private final class SMBWriteTransferSourceBox: Sendable {
    let nextChunk: @Sendable (Int) async throws -> [UInt8]
    let usesCreditAwareHint: Bool
    let isUserSupplier: Bool
    let initialData: [UInt8]?

    init(
        usesCreditAwareHint: Bool = true,
        isUserSupplier: Bool = true,
        initialData: [UInt8]? = nil,
        nextChunk: @escaping @Sendable (Int) async throws -> [UInt8]
    ) {
        self.usesCreditAwareHint = usesCreditAwareHint
        self.isUserSupplier = isUserSupplier
        self.initialData = initialData
        self.nextChunk = nextChunk
    }
}

private func smbWriteTransfer(
    session: SMBSession,
    treeId: UInt32,
    fileId: [UInt8],
    offset: UInt64,
    source: SMBWriteTransferSourceBox,
    onSupplied: SMBWriteTransferProgressDelivery? = nil,
    onAcknowledged: SMBWriteTransferProgressDelivery? = nil
) async throws {
    let operationDeadline = SMBOperationDeadline.operationContext?.deadline
    let handle = try await session.beginWriteTransfer(
        treeId: treeId,
        fileId: fileId,
        offset: offset,
        operationDeadline: operationDeadline,
        retireSuccessfulWritesInline: onAcknowledged == nil
    )
    let executionExecutor = session.sessionExecutor
    let writeBody: @Sendable () async throws -> Void = {
        executionExecutor.recordExecutionContextForTesting(.writeDriver)
        var recordedWriteStep = false
        var buffer: [UInt8] = []
        var cursor = 0
        if let initialData = source.initialData {
            buffer = initialData
        }
        var suppliedOffset = offset
        var acknowledgedBytes: UInt64 = 0
        var finishing: SMBWriteTransferDriverFinish?
        while true {
            let action = await session.stepWriteTransfer(
                handle,
                sourceBuffer: cursor < buffer.count ? buffer : nil,
                sourceCursor: cursor,
                sourceNeedsCreditHint: source.usesCreditAwareHint,
                finishing: finishing
            )
            if !recordedWriteStep {
                executionExecutor.recordExecutionContextForTesting(.writeDriverAfterStep)
                recordedWriteStep = true
            }
            finishing = nil
            switch action {
            case .preparation(let preparation):
                if cursor < buffer.count {
                    let length = min(
                        buffer.count - cursor,
                        Int(preparation.candidateLength)
                    )
                    finishing = .suppliedChunk(
                        slotIndex: preparation.slotIndex,
                        offset: preparation.offset,
                        maximumLength: length
                    )
                    continue
                }
                guard let supplierLength = preparation.supplierLength else {
                    finishing = .sourceFailure(
                        slotIndex: preparation.slotIndex,
                        offset: preparation.offset,
                        error: SMBCodecError.invalidValue("WRITE supplier length was not prepared")
                    )
                    continue
                }
                do {
                    let supplied: [UInt8]
                    if source.isUserSupplier {
                        supplied = try await session.invokeAsyncUserCallback(label: "write.supplier") {
                            try await source.nextChunk(supplierLength)
                        }
                    } else {
                        supplied = try await source.nextChunk(supplierLength)
                    }
                    guard !supplied.isEmpty else {
                        finishing = .sourceEOF(slotIndex: preparation.slotIndex)
                        continue
                    }
                    let nextOffset = preparation.offset.addingReportingOverflow(UInt64(supplied.count))
                    guard !nextOffset.overflow else {
                        finishing = .sourceFailure(
                            slotIndex: preparation.slotIndex,
                            offset: preparation.offset,
                            error: SMBCodecError.invalidValue("SMB write offset overflow")
                        )
                        continue
                    }
                    suppliedOffset = nextOffset.partialValue
                    let callbackOffset = suppliedOffset
                    switch onSupplied {
                    case .callback(let callback):
                        await session.invokeSyncUserCallback(label: "write.onProgress") {
                            callback(callbackOffset)
                        }
                    case .transferEmitter(let emitter):
                        emitter.emit(bytesTransferred: callbackOffset)
                    case nil:
                        break
                    }
                    buffer = supplied
                    cursor = 0
                    let length = min(buffer.count, Int(preparation.candidateLength))
                    finishing = .suppliedChunk(
                        slotIndex: preparation.slotIndex,
                        offset: preparation.offset,
                        maximumLength: length
                    )
                } catch {
                    finishing = .sourceFailure(
                        slotIndex: preparation.slotIndex,
                        offset: preparation.offset,
                        error: error
                    )
                }
            case .committed(let length):
                cursor += Int(length)
            case .retirement(let retirement):
                switch retirement.result {
                case .success:
                    acknowledgedBytes += UInt64(retirement.ticket.requestedLength)
                    let callbackAcknowledgedBytes = acknowledgedBytes
                    switch onAcknowledged {
                    case .callback(let callback):
                        await session.invokeSyncUserCallback(label: "write.onProgress") {
                            callback(callbackAcknowledgedBytes)
                        }
                    case .transferEmitter(let emitter):
                        emitter.emit(bytesTransferred: callbackAcknowledgedBytes)
                    case nil:
                        break
                    }
                    finishing = .retired(ticket: retirement.ticket, advanceFrontier: true)
                case .failure:
                    finishing = .retired(ticket: retirement.ticket, advanceFrontier: false)
                case .pendingReadDecode:
                    finishing = .protocolFailure(
                        ticket: retirement.ticket,
                        error: SMBCodecError.invalidValue("WRITE response reached retirement before decode")
                    )
                }
            case .complete:
                return
            case .failed(let error):
                throw error
            }
        }
    }

    try await withTaskCancellationHandler {
        try await withTaskExecutorPreference(session.sessionExecutor) {
            try await writeBody()
        }
    } onCancel: {
        Task(executorPreference: executionExecutor) {
            executionExecutor.recordExecutionContextForTesting(.writeCancellationTask)
            await session.stopWriteTransferForCancellation(handle)
        }
    }
}

enum SMB2Status {
    static let success: UInt32 = 0x0000_0000
    static let pending: UInt32 = 0x0000_0103
    static let notifyEnumDir: UInt32 = 0x0000_010c
    static let bufferOverflow: UInt32 = 0x8000_0005
    static let noMoreFiles: UInt32 = 0x8000_0006
    static let noSuchFile: UInt32 = 0xc000_000f
    static let invalidParameter: UInt32 = 0xc000_000d
    static let invalidDeviceRequest: UInt32 = 0xc000_0010
    static let endOfFile: UInt32 = 0xc000_0011
    static let cancelled: UInt32 = 0xc000_0120
    static let moreProcessingRequired: UInt32 = 0xc000_0016
    static let accessDenied: UInt32 = 0xc000_0022
    static let objectNameInvalid: UInt32 = 0xc000_0033
    static let objectNameNotFound: UInt32 = 0xc000_0034
    static let objectNameCollision: UInt32 = 0xc000_0035
    static let objectPathNotFound: UInt32 = 0xc000_003a
    static let sharingViolation: UInt32 = 0xc000_0043
    static let fileLockConflict: UInt32 = 0xc000_0054
    static let lockNotGranted: UInt32 = 0xc000_0055
    static let rangeNotLocked: UInt32 = 0xc000_007e
    static let logonFailure: UInt32 = 0xc000_006d
    static let diskFull: UInt32 = 0xc000_007f
    static let fileIsADirectory: UInt32 = 0xc000_00ba
    static let notSupported: UInt32 = 0xc000_00bb
    static let networkNameDeleted: UInt32 = 0xc000_00c9
    static let directoryNotEmpty: UInt32 = 0xc000_0101
    static let notADirectory: UInt32 = 0xc000_0103
}

private struct SMBServerSideCopyFallback: Error {
    static let allowedStatuses: Set<UInt32> = [
        SMB2Status.notSupported,
        SMB2Status.invalidDeviceRequest
    ]
}

private struct SMBCopyChunkLimitError: Error {
    var limits: SMB2CopyChunkLimits
}

private struct SMB2CopyChunkLimits {
    var maxChunks: UInt32 = SMB2CopyChunk.defaultMaxChunks
    var maxChunkSize: UInt32 = SMB2CopyChunk.defaultMaxChunkSize
    var maxTotalSize: UInt32 = SMB2CopyChunk.defaultMaxTotalSize

    static func decode(_ output: [UInt8]) throws -> SMB2CopyChunkLimits {
        let response = try SMB2CopyChunk.decodeCopyChunkResponse(output)
        return SMB2CopyChunkLimits(
            maxChunks: response.chunksWritten,
            maxChunkSize: response.chunkBytesWritten,
            maxTotalSize: response.totalBytesWritten
        )
    }
}

enum SMB2Flags {
    static let asyncCommand: UInt32 = 0x0000_0002
    static let signed: UInt32 = 0x0000_0008
}

enum SMB2AsyncInterim {
    static let maxPendingResponses = 16

    static func isInterim(_ header: SMB2Header) throws -> Bool {
        guard header.status == SMB2Status.pending else { return false }
        guard header.isAsync else {
            throw SMBCodecError.invalidValue("SMB2 STATUS_PENDING response missing ASYNC_COMMAND flag")
        }
        return true
    }
}
