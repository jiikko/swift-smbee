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
    /// Lets deterministic tests cancel a download after `SMBDownloadTemporaryFileRemoval.beginInstall()`.
    @TaskLocal static var afterDestinationInstallBegins: (@Sendable () -> Void)?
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
func smbFileSizeValue(from attributes: [FileAttributeKey: Any]) -> UInt64? {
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
struct SMBLocalFileSnapshot: Equatable {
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
final class SMBLocalUploadSource: @unchecked Sendable {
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

/// Puts a finished download (file or staged directory) at `destination`. Without `overwrite`, a destination that appeared
/// during the transfer is refused with the same error as the check before it, and left as it is (issue 160).
func smbInstallDownloadedItem(_ downloaded: URL, at destination: URL, overwrite: Bool, fileManager: FileManager) throws {
    if fileManager.fileExists(atPath: destination.path) {
        guard overwrite else {
            throw SMBCodecError.invalidValue("local destination already exists")
        }
        try smbReplaceItem(at: destination, with: downloaded, fileManager: fileManager)
    } else {
        try fileManager.moveItem(at: downloaded, to: destination)
    }
}

/// Replaces `destination` (file or directory) with `source`. `replaceItemAt` gives an atomic swap on
/// Darwin, but swift-corelibs-foundation implements it unreliably on Linux — it non-deterministically
/// either throws "file doesn't exist" or returns without actually swapping, leaving the old content.
/// So on Linux use a plain remove + move (loses cross-crash atomicity, which is best-effort anyway).
func smbReplaceItem(at destination: URL, with source: URL, fileManager: FileManager) throws {
#if canImport(Darwin)
    _ = try fileManager.replaceItemAt(destination, withItemAt: source)
#else
    let backup = smbReplacementBackupURL(for: destination)
    let hadDestination = fileManager.fileExists(atPath: destination.path)
    if hadDestination { try fileManager.moveItem(at: destination, to: backup) }
    do {
        try fileManager.moveItem(at: source, to: destination)
        if hadDestination { smbRemoveLocalItemIgnoringFailure(at: backup, fileManager: fileManager) }
    } catch {
        if hadDestination, fileManager.fileExists(atPath: backup.path) {
            // The move's own error is what the caller gets. A failed restore leaves the destination missing and
            // the backup beside it, unreported (issue 253).
            // swiftlint:disable:next unused_try_optional
            try? fileManager.moveItem(at: backup, to: destination)
        }
        throw error
    }
#endif
}

/// Where `smbReplaceItem` moves `destination` aside on Linux. Unique per call, so replacements running at the same time in
/// one directory, or a backup left by an earlier failed restore, do not make the move aside fail (issue 149).
func smbReplacementBackupURL(for destination: URL) -> URL {
    destination.deletingLastPathComponent()
        .appendingPathComponent(".\(destination.lastPathComponent).smbee-backup-\(UUID().uuidString)")
}

// Local cleanup whose failure the caller has nothing to do about: the item is often already gone (a temporary file
// that the install moved away, a handle closed earlier on the same path), and the operation's own result or error is
// what reaches the caller. These are the only places where `unused_try_optional` lets a local cleanup failure go.
// A failure that does leave a file behind is not reported yet: these helpers have no warning handler (issue 253).

func smbRemoveLocalItemIgnoringFailure(at url: URL, fileManager: FileManager = .default) {
    // swiftlint:disable:next unused_try_optional
    try? fileManager.removeItem(at: url)
}

func smbCloseIgnoringFailure(_ handle: FileHandle) {
    // swiftlint:disable:next unused_try_optional
    try? handle.close()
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
                smbRemoveLocalItemIgnoringFailure(at: url, fileManager: fileManager)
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

/// Removes a download's temporary file at the moment its task is cancelled. The error path's own removal runs only after
/// the transport teardown it awaits, and `smbcli` exits at most 5 seconds after Ctrl-C whether or not that teardown finished
/// (issue 173). Once the install has begun the file is left to it: removing it mid-install could lose the destination on
/// Linux, where `smbReplaceItem` moves the destination aside before moving the download in.
final class SMBDownloadTemporaryFileRemoval: @unchecked Sendable {
    private enum State {
        case writing
        case removed
        case installing
    }

    private let lock = NSLock()
    private var state = State.writing
    private let url: URL

    init(url: URL) {
        self.url = url
    }

    func removeOnCancel() {
        lock.withLock {
            guard state == .writing else { return }
            state = .removed
            smbRemoveLocalItemIgnoringFailure(at: url)
        }
    }

    /// Throws `CancellationError` when cancellation already removed the file.
    func beginInstall() throws {
        try lock.withLock {
            guard state == .writing else { throw CancellationError() }
            state = .installing
        }
    }
}

func smbGlobMatches(_ pattern: String, _ value: String) -> Bool {
    fnmatch(pattern, value, 0) == 0
}

func recursiveEntryIsIncluded(name: String, relativePath: String, include: [String]) -> Bool {
    guard !include.isEmpty else { return true }
    return include.contains { recursiveGlobMatches($0, name: name, relativePath: relativePath) }
}

func recursiveEntryIsExcluded(name: String, relativePath: String, exclude: [String]) -> Bool {
    exclude.contains { recursiveGlobMatches($0, name: name, relativePath: relativePath) }
}

func recursiveGlobMatches(_ pattern: String, name: String, relativePath: String) -> Bool {
    let normalizedPattern = SMBPathSeparator.replacingSeparators(pattern, kind: .backslash, with: "/")
    let normalizedRelativePath = SMBPathSeparator.replacingSeparators(relativePath, kind: .backslash, with: "/")
    return smbGlobMatches(pattern, name)
        || smbGlobMatches(pattern, relativePath)
        || smbGlobMatches(normalizedPattern, name)
        || smbGlobMatches(normalizedPattern, normalizedRelativePath)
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

final class SMBReadStreamProgress: @unchecked Sendable {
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

enum SMBPrefixReadSink: Sendable {
    case accumulate
    case stream(
        progress: SMBReadStreamProgress,
        onChunk: @Sendable ([UInt8]) async throws -> Void
    )
}

/// Delivers coalesced progress on a dedicated queue. At most one pending snapshot is retained; a
/// slow consumer observes monotonic values and the transfer awaits the final delivery.
final class SMBTransferProgressEmitter: @unchecked Sendable {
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

enum SMBWriteTransferProgressDelivery: Sendable {
    case callback(@Sendable (UInt64) -> Void)
    case transferEmitter(SMBTransferProgressEmitter)
}

/// The one-shot recursive directory facades open short-lived wire sessions per file. Keep
/// their action callbacks serialized on one operation-owned session executor for the full walk.
final class SMBRecursiveActionReporter: @unchecked Sendable {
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
func smbRunRecursiveActionCallback(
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

final class SMBDirectoryEntryCollector: @unchecked Sendable {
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

final class SMBReadAccumulator: @unchecked Sendable {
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

final class SMBDownloadSink: @unchecked Sendable {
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
