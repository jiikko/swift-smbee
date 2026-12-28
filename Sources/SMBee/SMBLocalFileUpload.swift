import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Fails when `SMBClientSession.upload(path:fileURL:)` would refuse `file`. For a caller that has something to do before that
/// upload: connecting, skipping a name that is taken, or making the parent directories.
package func smbRequireUploadableFile(_ file: URL) throws {
    let handle = try SMBLocalFileUpload.openSource(file)
    defer { smbCloseIgnoringFailure(handle) }
    _ = try SMBLocalFileUpload(of: file, handle: handle, onProgress: nil)
}

/// Sends one local file to the destination of an upload: all of it, or what a resume still has to send. Fails when the file
/// changed after the upload started.
struct SMBLocalFileUpload {
    private let handle: FileHandle
    private let snapshot: SMBLocalFileSnapshot
    private let onProgress: (@Sendable (SMBTransferProgress) -> Void)?

    /// Opens `file` for `init`. A kind that `init` refuses is refused here by its path already, because opening it can wait (a
    /// named pipe, until someone writes to it) or act on the device. `init` still decides: the path can name another file by
    /// the time it is opened.
    static func openSource(_ file: URL) throws -> FileHandle {
        let status = file.withUnsafeFileSystemRepresentation { path -> stat? in
            var status = stat()
            guard let path, stat(path, &status) == 0 else { return nil }
            return status
        }
        // Without a status the open fails too, with an error that says why.
        if let status { try requireSentKind(status, of: file) }
        // The caller closes it.
        // swiftlint:disable:next file_handle_closed_by_defer
        return try FileHandle(forReadingFrom: file)
    }

    /// Make this before the destination is opened: that can already empty what is there, and this refuses a source that cannot
    /// say how much it holds.
    /// - Parameter handle: From `openSource(file)`. Stays the caller's to close, after `write` ended.
    init(of file: URL, handle: FileHandle, onProgress: (@Sendable (SMBTransferProgress) -> Void)?) throws {
        try Self.requireKnownSize(of: file, handle: handle)
        self.handle = handle
        self.snapshot = try SMBLocalFileSnapshot(handle: handle)
        self.onProgress = onProgress
    }

    /// `write` sends as many bytes as the file said it holds. A terminal, a device and most files under /proc say 0 whatever
    /// they hold, and a pipe says 0 or what is waiting in it. A file under /sys says a whole page and is left to fail in
    /// `write`: reading the last byte of every source to find such a file could fetch the whole of one that is still in
    /// iCloud Drive.
    private static func requireKnownSize(of file: URL, handle: FileHandle) throws {
        let status = try smbLocalFileStatus(handle)
        try requireSentKind(status, of: file)
        guard try status.st_size > 0 || (handle.read(upToCount: 1) ?? Data()).isEmpty else {
            throw SMBCodecError.invalidValue("local source reports a size of 0 but is not empty: \(file.path)")
        }
    }

    private static func requireSentKind(_ status: stat, of file: URL) throws {
        guard status.st_mode & S_IFMT == S_IFREG || isNullDevice(status) else {
            throw SMBCodecError.invalidValue("local source is not a regular file: \(file.path)")
        }
    }

    /// The one device that is sent. Reading another one to see whether it is empty could wait: a terminal answers when a line
    /// is typed.
    private static func isNullDevice(_ status: stat) -> Bool {
        var null = stat()
        return status.st_mode & S_IFMT == S_IFCHR && stat("/dev/null", &null) == 0 && status.st_rdev == null.st_rdev
    }

    var size: UInt64 { snapshot.size }

    func write(to target: SMBUploadTarget, isolation: isolated (any Actor)? = #isolation) async throws {
        if target.resumedSize > 0 {
            try await compareResumedPart(of: target)
        }
        // Made after the resume's prefix check, so the rate counts from the first WRITE as a read's counts from its
        // first READ (issue 308).
        let progress = SMBTransferProgressEmitter(totalBytes: size - target.resumedSize, onProgress: onProgress)
        let source = try SMBLocalUploadSource(
            handle: handle,
            totalBytes: size,
            initialOffset: target.resumedSize,
            progress: progress
        )
        try await progress.finish(after: {
            try await target.session.write(treeId: target.treeId, fileId: target.fileId, offset: target.resumedSize) { maxLength in
                try await source.nextChunk(maximumLength: maxLength)
            }
        })
        guard source.bytesTransferred == size else {
            throw SMBCodecError.invalidValue("local source file ended before its initial size")
        }
        try checkUnchanged()
        try await target.session.flush(treeId: target.treeId, fileId: target.fileId)
        try checkUnchanged()
    }

    private func compareResumedPart(of target: SMBUploadTarget, isolation: isolated (any Actor)? = #isolation) async throws {
        let comparer = try SMBUploadResumePrefixComparer(handle: handle)
        let progress = SMBReadStreamProgress()
        try await SMBClient.streamRead(
            session: target.session,
            treeId: target.treeId,
            fileId: target.fileId,
            offset: 0,
            length: target.resumedSize,
            progress: progress,
            allowsShortRead: true,
            onChunk: .library { remote in
                try await comparer.compare(remote)
            }
        )
        guard progress.received == target.resumedSize else {
            throw SMBUploadResumePrefixComparer.mismatch
        }
        let verifiedSize = try await target.session.queryInfo(treeId: target.treeId, fileId: target.fileId).size
        guard verifiedSize == target.resumedSize else {
            throw SMBCodecError.invalidValue("remote file changed during upload resume validation")
        }
    }

    private func checkUnchanged() throws {
        guard try SMBLocalFileSnapshot(handle: handle) == snapshot else {
            throw SMBCodecError.invalidValue("local source file changed during upload")
        }
    }
}
