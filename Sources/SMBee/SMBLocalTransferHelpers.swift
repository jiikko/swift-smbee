import Dispatch
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

// Groups with different reasons to change share this file: the local file reads of an upload (snapshot, resume prefix,
// source), the download's temporary file and local cleanup, chunk sizes, progress delivery, `SMBRecursiveActionReporter`,
// glob matching and the read sinks. Move a group out when its own behavior next changes, not before (issue 136; the install
// of a downloaded item moved to SMBLocalDownloadInstallation.swift that way, issue 290).
enum SMBDownloadTestSeams {
    /// Lets a deterministic READ test suspend the production decode-return edge.
    @TaskLocal static var beforeReadDecodeFinishForTesting:
        (@Sendable (SMBTransferTicket) -> Task<Void, Never>?)?
    /// Lets deterministic tests hold resume-prefix validation at an async boundary.
    @TaskLocal static var beforeResumePrefixComparison: (@Sendable () async throws -> Void)?
    /// Lets deterministic tests hold after prefix equality has been computed and before it is acted on.
    @TaskLocal static var afterResumePrefixComparison: (@Sendable () async throws -> Void)?
    /// Marks the point at which a validated resume is about to start its append stream.
    @TaskLocal static var beforeResumeAppend: (@Sendable () async throws -> Void)?
    /// Lets deterministic tests exercise cancellation immediately before destination installation.
    @TaskLocal static var beforeDestinationInstall: (@Sendable () async throws -> Void)?
    /// Replaces the result of the exclusive rename, to exercise the hard-link fallback against the real local filesystem.
    @TaskLocal static var noReplaceRenameError: Int32?
    /// Replaces the result of that hard link, to exercise the check-then-rename fallback (exFAT has neither).
    @TaskLocal static var noReplaceLinkError: Int32?
    /// Runs between the check and the ordinary rename of that fallback, to make a name appear in that window.
    @TaskLocal static var beforeCheckedRename: (@Sendable () throws -> Void)?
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
    /// Replaces the removal in `SMBLocalCleanup`, read where the cleanup is built, so tests can fail it.
    @TaskLocal static var removeLocalItem: (@Sendable (URL) throws -> Void)?
}

/// Extracts the `.size` file attribute as `UInt64`. On Darwin the value bridges to `NSNumber`, but on
/// Linux swift-corelibs-foundation it is a plain `Int`, so `as? NSNumber` alone fails there. Handle both.
package func smbFileSizeValue(from attributes: [FileAttributeKey: Any]) -> UInt64? {
    guard let raw = attributes[.size] else { return nil }
    if let number = raw as? NSNumber { return number.uint64Value }
    if let value = raw as? UInt64 { return value }
    if let value = raw as? Int, value >= 0 { return UInt64(value) }
    return nil
}

func smbLocalFileSize(at url: URL) throws -> UInt64 {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    guard let size = smbFileSizeValue(from: attributes) else {
        throw SMBCodecError.invalidValue("local file size unavailable")
    }
    return size
}

func smbLocalFileStatus(_ handle: FileHandle) throws -> stat {
    var status = stat()
    guard fstat(handle.fileDescriptor, &status) == 0 else {
        throw SMBCodecError.invalidValue("unable to inspect local source file: errno \(errno)")
    }
    return status
}

/// Best-effort detection of changes to an opened upload source. Writes that restore mtime (`utimes`,
/// `touch -r`, or `rsync -t --inplace`), `MAP_SHARED` writes whose timestamp update is deferred, and
/// filesystems with coarse mtime granularity (such as exFAT/FAT) can pass undetected.
///
/// The device and the inode are not compared: they stay fixed for an open descriptor, also after the path is
/// replaced.
///
/// `ctime` is deliberately excluded. It advances when mtime is restored, but also for metadata-only
/// changes such as chmod and xattr updates (including Finder tags or quarantine), which could fail
/// an upload while its file contents remain unchanged. Reconsider if upload semantics explicitly
/// make those metadata changes conflicts, or a content-only change signal becomes available without
/// unacceptable upload cost. Content checksums are outside this snapshot's scope.
struct SMBLocalFileSnapshot: Equatable {
    let size: UInt64
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64

    init(handle: FileHandle) throws {
        try self.init(smbLocalFileStatus(handle))
    }

    init(_ value: stat) throws {
        guard value.st_size >= 0 else {
            throw SMBCodecError.invalidValue("local source file reports a negative size (\(value.st_size))")
        }
        size = UInt64(value.st_size)
#if os(Linux)
        let modification = value.st_mtim
#else
        let modification = value.st_mtimespec
#endif
        // On macOS the time of /dev/null changes whenever any process writes to it (measured 2026-12-28).
        let isDevice = value.st_mode & S_IFMT == S_IFCHR
        modificationSeconds = isDevice ? 0 : Int64(modification.tv_sec)
        modificationNanoseconds = isDevice ? 0 : Int64(modification.tv_nsec)
    }
}

/// Runs blocking local file I/O off the session's serial executor, which the transfer callbacks run on (issue 204).
enum SMBLocalFileIO {
    private static let queue = DispatchQueue(label: "SMBee.local-file-io", attributes: .concurrent)

    static func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try body() })
            }
        }
    }

    static func run<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: body())
            }
        }
    }
}

/// Compares the bytes already on the server with the local file from its start, chunk by chunk in offset order, before an
/// upload resumes after them. The caller hands the chunks over one at a time.
final class SMBUploadResumePrefixComparer: @unchecked Sendable {
    static let mismatch = SMBCodecError.invalidValue("remote upload resume prefix does not match local source")

    private let handle: FileHandle

    init(handle: FileHandle) throws {
        self.handle = handle
        try handle.seek(toOffset: 0)
    }

    func compare(_ remote: [UInt8]) async throws {
        try await SMBLocalFileIO.run { [self] in
            let local = try handle.read(upToCount: remote.count) ?? Data()
            guard local.count == remote.count, local.elementsEqual(remote) else {
                throw Self.mismatch
            }
        }
    }
}

/// Serialized file-backed WRITE source. The transfer owner invokes `nextChunk` one at a time.
final class SMBLocalUploadSource: @unchecked Sendable {
    private let handle: FileHandle
    private let totalBytes: UInt64
    private let progress: SMBTransferProgressEmitter
    private let initialOffset: UInt64
    private(set) var bytesTransferred: UInt64

    /// - Parameter handle: Read from `initialOffset` on, so nothing else may read it before the last `nextChunk`.
    init(handle: FileHandle, totalBytes: UInt64, initialOffset: UInt64, progress: SMBTransferProgressEmitter) throws {
        self.handle = handle
        self.totalBytes = totalBytes
        self.initialOffset = initialOffset
        self.bytesTransferred = initialOffset
        self.progress = progress
        try handle.seek(toOffset: initialOffset)
    }

    func nextChunk(maximumLength: Int) async throws -> [UInt8] {
        try await SMBLocalFileIO.run { [self] in
            let remaining = totalBytes - bytesTransferred
            guard remaining > 0 else {
                return []
            }
            let length = min(maximumLength, SMBSession.localWriteChunkLimit, Int(clamping: remaining))
            let data = try handle.read(upToCount: length) ?? Data()
            guard !data.isEmpty else {
                throw SMBCodecError.invalidValue("local source file ended before its initial size")
            }
            bytesTransferred += UInt64(data.count)
            // Progress counts this transfer, not the bytes a resume found on the server (issue 308).
            progress.emit(bytesTransferred: bytesTransferred - initialOffset)
            return Array(data)
        }
    }
}

/// The name of an item SMBee creates beside a local destination: `.<destination>.<generated>`, or `.<generated>` when that
/// would pass the 255-byte file name limit (`NAME_MAX` on Linux, APFS and HFS+). A destination name that fits the limit can
/// still be too long once the generated part (about 50 bytes) is added, and the download would then fail with
/// ENAMETOOLONG before it starts (issue 263). Counted in both UTF-8 forms, since HFS+ stores names decomposed.
func smbSiblingItemName(of destinationName: String, generated: String) -> String {
    let named = ".\(destinationName).\(generated)"
    let byteCount = max(named.utf8.count, named.decomposedStringWithCanonicalMapping.utf8.count)
    return byteCount <= smbLocalFileNameMaxBytes ? named : ".\(generated)"
}

let smbLocalFileNameMaxBytes = 255

/// Removes what a download created beside its destination (a temporary file, a staging directory, a backup) and reports,
/// as `local_cleanup_failed`, a removal that failed unless the item is known to be gone (issue 253). Built where the operation
/// starts with where it reports (its session, or for a one-shot call the handler in scope there), whichever task or thread
/// later runs the cleanup.
///
/// A warning names the item by the part SMBee generated (`smbee-<UUID>.tmp`, `.part`, `smbee-backup-<UUID>`), and the error by
/// domain and code: the directory and the destination's name are the user's paths, which no warning carries.
struct SMBLocalCleanup: Sendable {
    struct Failure: Sendable {
        let reason: SMBWarningReason
        let detail: String
    }

    private let send: @Sendable (SMBWarningReason, String) -> Void
    private let removeItem: @Sendable (URL) throws -> Void

    init(warn: @escaping @Sendable (SMBWarningReason, String) -> Void) {
        send = warn
        removeItem = SMBDownloadTestSeams.removeLocalItem ?? { try FileManager.default.removeItem(at: $0) }
    }

    /// For the one-shot APIs, whose session is closed by the time their cleanup runs: reports to the handler their
    /// sessions take.
    static func withoutSession() -> SMBLocalCleanup {
        let handler = SMBClient.resolvedWarningHandler(nil)
        return SMBLocalCleanup { reason, detail in
            let message = "\(reason.rawValue) \(detail)"
            handler?(SMBWarning(reason: reason.rawValue, message: message))
            if SMBPerfLog.effectiveIsEnabled {
                SMBPerfLog.line("[warn] \(message)")
            }
        }
    }

    func remove(_ url: URL) {
        report(removeReportingLater(url))
    }

    /// For a caller that holds a lock: the handler may call back into it, so it gets the warning after unlocking.
    func removeReportingLater(_ url: URL) -> Failure? {
        do {
            try removeItem(url)
            return nil
        } catch {
            // Already gone (the install moved it, a cancellation removed it): nothing was left behind.
            let lookupError = url.withUnsafeFileSystemRepresentation { path -> Int32 in
                var status = stat()
                guard let path, lstat(path, &status) != 0 else { return 0 }
                return errno
            }
            if lookupError == ENOENT || lookupError == ENOTDIR { return nil }
            return failure(.localCleanupFailed, item: url, error: error)
        }
    }

    func report(_ failure: Failure?) {
        guard let failure else { return }
        send(failure.reason, failure.detail)
    }

    func report(_ reason: SMBWarningReason, item: URL, error: Error) {
        report(failure(reason, item: item, error: error))
    }

    private func failure(_ reason: SMBWarningReason, item: URL, error: Error) -> Failure {
        let name = item.lastPathComponent
        let generated = name.range(of: "smbee-", options: .backwards).map { String(name[$0.lowerBound...]) } ?? "unknown"
        let nsError = error as NSError
        return Failure(reason: reason, detail: "item=\(generated) error=\(nsError.domain):\(nsError.code)")
    }
}

/// Closes a handle whose close failure the caller has nothing to do about: on an error path the temporary file is
/// removed right after, and a read handle leaves nothing on disk.
func smbCloseIgnoringFailure(_ handle: FileHandle) {
    // swiftlint:disable:next unused_try_optional
    try? handle.close()
}

/// The body of the one-shot and the session download (issue 125): `stream` writes the remote file into the temporary
/// file through the handle it gets, and the file is then installed at `destination`. A failure or a cancellation removes
/// the temporary file. Each entry keeps its own policy outside: whether to create the parent directory, resume, the
/// temporary file's name, and how a chunk is written.
func smbDownloadThroughTemporaryFile(
    to destination: URL,
    temporaryFile: (url: URL, handle: FileHandle),
    overwrite: Bool,
    skipExisting: Bool = false,
    cleanup: SMBLocalCleanup,
    progress: SMBReadStreamProgress,
    isolation: isolated (any Actor)? = #isolation,
    stream: (FileHandle) async throws -> Void
) async throws {
    let handle = temporaryFile.handle
    let removal = SMBDownloadTemporaryFileRemoval(url: temporaryFile.url, cleanup: cleanup)
    try await withTaskCancellationHandler {
        do {
            try await stream(handle)
        } catch {
            smbCloseIgnoringFailure(handle)
            removal.removeAfterFailure()
            SMBDownloadTestSeams.beforeStreamReadErrorProgressFinishForTesting?()
            await progress.finishProgressNotifications()
            SMBDownloadTestSeams.beforeStreamReadErrorPropagationForTesting?()
            throw error
        }
        do {
            try handle.close()
            try await SMBDownloadTestSeams.beforeDestinationInstall?()
            try removal.beginInstall()
            SMBDownloadTestSeams.afterDestinationInstallBegins?()
            if skipExisting {
                try smbInstallDownloadedFileSkippingExisting(temporaryFile.url, at: destination, cleanup: cleanup)
            } else {
                try smbInstallDownloadedItem(
                    temporaryFile.url,
                    at: destination,
                    overwrite: overwrite,
                    fileManager: FileManager.default,
                    cleanup: cleanup
                )
            }
        } catch {
            smbCloseIgnoringFailure(handle)
            removal.removeAfterFailure()
            await progress.finishProgressNotifications()
            throw error
        }
        await progress.finishProgressNotifications()
    } onCancel: {
        removal.removeOnCancel()
    }
}

/// Named `.smbee-<UUID>.part`, or with `destinationName`, `.<destination>.smbee-<UUID>.tmp` (see `smbSiblingItemName`).
func makeSMBDownloadTemporaryFile(
    in directory: URL,
    besideDestinationNamed destinationName: String? = nil
) throws -> (url: URL, handle: FileHandle) {
    let fileManager = FileManager.default
    for _ in 0..<8 {
        let name = destinationName.map { smbSiblingItemName(of: $0, generated: "smbee-\(UUID().uuidString).tmp") }
            ?? ".smbee-\(UUID().uuidString).part"
        let url = directory.appendingPathComponent(name)
        if let createTemporaryFile = SMBDownloadTestSeams.createTemporaryFile {
            do {
                return (url, try createTemporaryFile(url))
            } catch {
                // Test seam only: a partial create that the test made.
                // swiftlint:disable:next unused_try_optional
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

/// Removes a download's temporary file: at the moment its task is cancelled, or on its error path. The error path's
/// own removal runs only after the transport teardown it awaits, and `smbcli` exits at most 5 seconds after Ctrl-C whether
/// or not that teardown finished (issue 173). Once the install has begun the file is left to it: removing it mid-install
/// could lose the destination on Linux, where `smbReplaceItem` moves the destination aside before moving the download in.
///
/// A cancellation during the stream removes the file while the handle is still open, which a file system may refuse (the
/// download closes the handle before the install, issue 125). Whenever the cancellation's removal fails, the error path,
/// after the close, tries once more and only then warns. If the process exits before the error path runs (the teardown it
/// awaits hangs past `smbcli`'s 5 seconds), that file is left without a warning.
final class SMBDownloadTemporaryFileRemoval: @unchecked Sendable {
    private enum State {
        case writing
        case removed
        case cancelRemovalFailed
        case installing
    }

    private let lock = NSLock()
    private var state = State.writing
    private let url: URL
    private let cleanup: SMBLocalCleanup

    init(url: URL, cleanup: SMBLocalCleanup) {
        self.url = url
        self.cleanup = cleanup
    }

    func removeOnCancel() {
        lock.withLock {
            guard state == .writing else { return }
            state = cleanup.removeReportingLater(url) == nil ? .removed : .cancelRemovalFailed
        }
    }

    /// The error path, after the install failed or never began. A file the install moved away is already gone.
    func removeAfterFailure() {
        // Under the lock, so a cancellation never sees the file still there after `removeOnCancel` returned.
        let failure: SMBLocalCleanup.Failure? = lock.withLock {
            guard state != .removed else { return nil }
            state = .removed
            return cleanup.removeReportingLater(url)
        }
        cleanup.report(failure)
    }

    /// Throws `CancellationError` when cancellation already removed the file.
    func beginInstall() throws {
        try lock.withLock {
            guard state == .writing else { throw CancellationError() }
            state = .installing
        }
    }
}

/// Throws when the last component of a local `url` cannot be one SMB path component. A `\` is a legal character in a
/// macOS or Linux file name, and joined as it is `a\b.txt` would land in another remote directory (issue 131 L1). Every
/// upload that joins a local name onto a remote path calls this: the recursive walk below and `smbcli mput`.
package func smbValidateLocalNameForUpload(_ url: URL) throws {
    guard SMBPath.componentProblem(url.lastPathComponent) == nil else {
        throw SMBCodecError.invalidValue("local name cannot be sent as one SMB path component: \(url.path)")
    }
}

/// A child of a local directory, as both recursive uploads walk it.
package struct SMBLocalDirectoryChild: Sendable, Equatable {
    package let url: URL
    package let name: String
    package let isDirectory: Bool
}

/// One level of a local directory for the recursive uploads (`SMBee.uploadDirectory` / `smbcli put -r`, and
/// `smbcli mput -r`), so both send the same files (issue 141): hidden entries are included (user decision 2026-12-06),
/// symbolic links are skipped instead of followed, and the children come sorted by name. Each caller checks the depth
/// with `SMBPath.validateRecursionDepth` before it lists a directory.
///
/// A name `smbValidateLocalNameForUpload` refuses stops the whole directory, before the caller's `--exclude` is applied,
/// as a refused remote entry name stops the recursive download. Only excluding the directory gets past it.
package func smbLocalDirectoryChildren(of directory: URL) throws -> [SMBLocalDirectoryChild] {
    // The listing below refuses a file, and a symbolic link to a directory, only on Darwin. On Linux it is empty for them
    // (measured 2026-12-28), and the upload would succeed without sending anything. It fails on both for a missing directory.
    // Not `resourceValues`, whose first answer a `URL` keeps on Darwin.
    if let status = try? smbLinkStatus(directory), status.st_mode & S_IFMT != S_IFDIR {
        let problem = status.st_mode & S_IFMT == S_IFLNK ? "is a symbolic link, which is not followed" : "is not a directory"
        throw SMBCodecError.invalidValue("local source \(problem): \(directory.path)")
    }
    let children: [URL]
    do {
        children = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        )
    } catch {
        throw smbNamingLocalItem(directory, in: error)
    }
    return try children.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { url in
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { return nil }
        try smbValidateLocalNameForUpload(url)
        return SMBLocalDirectoryChild(url: url, name: url.lastPathComponent, isDirectory: values.isDirectory == true)
    }
}

/// `error`, with `url` added when it does not say which item it is about: on Linux the one for a directory that cannot be
/// read does not (measured 2026-12-28).
private func smbNamingLocalItem(_ url: URL, in error: Error) -> Error {
    let error = error as NSError
    guard error.userInfo[NSURLErrorKey] == nil, error.userInfo[NSFilePathErrorKey] == nil else { return error }
    return NSError(domain: error.domain, code: error.code, userInfo: error.userInfo.merging([NSURLErrorKey: url]) { $1 })
}

package func smbGlobMatches(_ pattern: String, _ value: String) -> Bool {
    fnmatch(pattern, value, 0) == 0
}

// The recursive download, upload and copy each check an entry (name, exclude, reparse skip, include, skipExisting) in a
// different order. Fold them into one function returning the decision when one of these checks next changes, and decide
// first whether an excluded reparse point is reported as skipped (issue 146).
func recursiveEntryIsIncluded(name: String, relativePath: String, include: [String]) -> Bool {
    guard !include.isEmpty else { return true }
    return include.contains { recursiveGlobMatches($0, name: name, relativePath: relativePath) }
}

package func recursiveEntryIsExcluded(name: String, relativePath: String, exclude: [String]) -> Bool {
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
        // The caller's closure: `SMBClient.prefixRead` marks its errors.
        onCallerChunk: @Sendable ([UInt8]) async throws -> Void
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

    /// Runs `transfer`, and returns or throws only after the callbacks it queued: one still queued would reach the caller
    /// after the error (issue 174).
    func finish(isolation: isolated (any Actor)? = #isolation, after transfer: () async throws -> Void) async throws {
        do {
            try await transfer()
        } catch {
            await finish()
            throw error
        }
        await finish()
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

/// Recursive download and upload serialize action callbacks on one operation-owned executor for the full walk,
/// separate from the wire session. The one-shot variants use a single wire session for that tree.
final class SMBRecursiveActionReporter: @unchecked Sendable {
    private let callback: @Sendable (SMBRecursiveAction) -> Void
    private let executor: SMBSessionExecutor
    private let logger: SMBSessionDebugLogger
    private let sessionID: String

    init(label: String, callback: @escaping @Sendable (SMBRecursiveAction) -> Void) {
        self.callback = callback
        self.executor = SMBSessionExecutor(label: label)
        self.logger = .environment
        self.sessionID = label
    }

    func report(_ action: SMBRecursiveAction) async {
        let callback = self.callback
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
    // The expected length comes from the server's CREATE response (or the caller's knownSize), so a
    // forged size must not buy an unbounded allocation the server never backs with data: an allocation
    // failure traps. The cap bounds each read; concurrent reads of forged sizes still reserve the cap
    // each (address space, mostly not RSS, until written). Issue 205 records that as an unconfirmed risk.
    // 256 MiB keeps the measured 192 MiB whole-file read free of the doubling copy (peak RSS growth
    // 196 -> 128 MiB, issue 205); a 64 MiB cap would not, because growth past it still doubles through
    // 128 -> 256 MiB. Raise it only after checking that iOS without extended virtual addressing can
    // reserve the new size.
    static let reservationLimit = 256 * 1024 * 1024

    private let lock = NSLock()
    private var storage: [UInt8] = []

    init(expectedLength: UInt64) {
        storage.reserveCapacity(Int(min(expectedLength, UInt64(Self.reservationLimit))))
    }

    var capacity: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.capacity
    }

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
    let handle: FileHandle

    init(handle: FileHandle) {
        self.handle = handle
    }

    func write(_ chunk: [UInt8]) async throws {
        try await SMBLocalFileIO.run { [self] in
            try handle.write(contentsOf: Data(chunk))
        }
    }
}
