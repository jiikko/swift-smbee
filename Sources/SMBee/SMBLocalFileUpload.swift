import Foundation

/// Sends one local file to the destination of an upload: all of it, or what a resume still has to send. Fails when the file
/// changed after the upload started.
struct SMBLocalFileUpload {
    private let handle: FileHandle
    private let snapshot: SMBLocalFileSnapshot
    private let onProgress: (@Sendable (SMBTransferProgress) -> Void)?

    /// - Parameter handle: Stays the caller's to close, after `write` ended.
    init(handle: FileHandle, onProgress: (@Sendable (SMBTransferProgress) -> Void)?) throws {
        self.handle = handle
        self.snapshot = try SMBLocalFileSnapshot(handle: handle)
        self.onProgress = onProgress
    }

    var size: UInt64 { snapshot.size }

    func write(to target: SMBUploadTarget, isolation: isolated (any Actor)? = #isolation) async throws {
        if target.resumedSize > 0 {
            try await compareResumedPart(of: target)
        }
        try handle.seek(toOffset: target.resumedSize)
        // Made after the resume's prefix check, so the rate counts from the first WRITE as a read's counts from its
        // first READ (issue 308).
        let progress = SMBTransferProgressEmitter(totalBytes: size - target.resumedSize, onProgress: onProgress)
        let source = SMBLocalUploadSource(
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
