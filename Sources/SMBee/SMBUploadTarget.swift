import Foundation

/// How ``withUploadTarget(on:treeId:path:_:reconnected:isolation:_:)`` opens the destination.
enum SMBUploadTargetOpening {
    case whole(overwrite: Bool, atomicReplace: Bool)
    /// Continues the file at the path, or creates it when there is none. One larger than `sourceSize` is refused.
    case resuming(sourceSize: UInt64)
}

/// The open destination of an upload or a copy. It carries the connection that opened it, because the FileId may name another
/// open on the one that follows a reconnect (issue 132).
struct SMBUploadTarget: Sendable {
    let session: SMBSession
    let treeId: UInt32
    let fileId: [UInt8]
    /// What a resume found at the destination, and so where it goes on. 0 for the other uploads, also over an existing file.
    let resumedSize: UInt64
    fileprivate let path: String
    /// Set by `atomicReplace`: the data is written here and renamed over `path` only once it is complete.
    fileprivate let temporaryPath: String?
    fileprivate let replaceIfExists: Bool
    /// The CREATE made a new file at `path`, so a failure deletes it again instead of leaving a partly written file.
    fileprivate let createdDestination: Bool
}

/// Opens the destination at `path`, runs `body` with it in the caller's isolation, and ends it: commits it when `body`
/// returned, and abandons it when `body` or the commit threw (issue 192). `body` flushes what it wrote, so that it can check
/// its source once more between the flush and the commit.
///
/// - Parameter reconnected: The connection that has replaced `session` for the caller, asked for only after a failure. The
///   CLOSE goes to `session` even so, but that connection is closed by then, and the temporary file of an atomic upload is
///   deleted on the new one.
func withUploadTarget(
    on session: SMBSession,
    treeId: UInt32,
    path: String,
    _ opening: SMBUploadTargetOpening,
    reconnected: () -> (session: SMBSession, treeId: UInt32)? = { nil },
    isolation: isolated (any Actor)? = #isolation,
    _ body: (SMBUploadTarget) async throws -> Void
) async throws {
    let target = try await session.openUploadTarget(treeId: treeId, path: path, opening)
    do {
        try await body(target)
        try await session.commitUploadTarget(target)
    } catch {
        if target.temporaryPath != nil, let current = reconnected() {
            await session.abandonUploadTarget(target, deletingTemporary: false)
            await current.session.deleteAbandonedUploadTemporary(treeId: current.treeId, target)
        } else {
            await session.abandonUploadTarget(target)
        }
        throw error
    }
}

/// The bytes a streaming upload's supplier returned. A stream that supplies a count other than `totalBytes` fails instead of
/// completing (the file-backed upload refuses a source whose size changed the same way).
final class SMBSuppliedByteCount: @unchecked Sendable {
    private let lock = NSLock()
    private var total: UInt64 = 0

    var value: UInt64 { lock.withLock { total } }

    func add(_ count: Int) {
        lock.withLock { total += UInt64(count) }
    }
}

extension SMBSession {
    /// The temporary name does not include the destination's name: a long name would reach the server's length limit
    /// sooner, a `:` would name an alternate data stream, and a leading `_` would read as an AppleDouble `._` file.
    private static func uploadTemporaryPath(beside path: String) throws -> String {
        let normalized = try SMBPath.normalize(path)
        guard !normalized.isEmpty else {
            throw SMBCodecError.invalidValue("upload destination must not be the share root")
        }
        var components = SMBPathSeparator.split(normalized, kind: .backslash)
        components.removeLast()
        components.append(".smbee-\(UUID().uuidString).tmp")
        return components.joined(separator: "\\")
    }

    fileprivate func openUploadTarget(treeId: UInt32, path: String, _ opening: SMBUploadTargetOpening) async throws -> SMBUploadTarget {
        switch opening {
        case .whole(let overwrite, atomicReplace: true):
            let temporaryPath = try Self.uploadTemporaryPath(beside: path)
            // The upload target leaves open: withUploadTarget commits or abandons it.
            // swiftlint:disable:next no_unscoped_smb_create
            let fileId = try await create(treeId: treeId, request: .uploadTemporary(path: temporaryPath))
            return SMBUploadTarget(
                session: self,
                treeId: treeId,
                fileId: fileId,
                resumedSize: 0,
                path: path,
                temporaryPath: temporaryPath,
                replaceIfExists: overwrite,
                createdDestination: false
            )
        case .whole(let overwrite, atomicReplace: false):
            // The upload target leaves open: withUploadTarget commits or abandons it.
            // swiftlint:disable:next no_unscoped_smb_create
            let opened = try await createOpenedFile(treeId: treeId, request: .upload(path: path, overwrite: overwrite))
            return SMBUploadTarget(
                session: self,
                treeId: treeId,
                fileId: opened.fileId,
                resumedSize: 0,
                path: path,
                temporaryPath: nil,
                replaceIfExists: overwrite,
                createdDestination: opened.createAction == SMB2Create.createActionCreated
            )
        case .resuming(let sourceSize):
            let opened = try await openForUploadResume(treeId: treeId, path: path)
            guard opened.size <= sourceSize else {
                await bestEffortClose(treeId: treeId, fileId: opened.fileId)
                throw SMBCodecError.invalidValue("remote file is larger than local source")
            }
            return SMBUploadTarget(
                session: self,
                treeId: treeId,
                fileId: opened.fileId,
                resumedSize: opened.size,
                path: path,
                temporaryPath: nil,
                replaceIfExists: false,
                // False also for a file this resume made: a failure keeps what it wrote, and the next resume continues from
                // it after comparing every byte.
                createdDestination: false
            )
        }
    }

    /// Opens the resume target and reads how much of it is already there, from the CREATE response (issue 202).
    /// A missing file is created with FILE_CREATE: if another client creates it between the two CREATEs, the upload
    /// fails with a name collision instead of truncating that file.
    private func openForUploadResume(treeId: UInt32, path: String) async throws -> (fileId: [UInt8], size: UInt64) {
        do {
            // The upload target leaves open: withUploadTarget commits or abandons it.
            // swiftlint:disable:next no_unscoped_smb_create
            let opened = try await openHandle(treeId: treeId, request: .uploadResume(path: path))
            return (opened.fileId, opened.stat.size)
        } catch SMBError.notFound {
            // The upload target leaves open: withUploadTarget commits or abandons it.
            // swiftlint:disable:next no_unscoped_smb_create
            return (try await create(treeId: treeId, request: .upload(path: path, overwrite: false)), 0)
        }
    }

    /// Renames the temporary file over the destination through the handle that wrote it (opening it again by path would let
    /// another client swap the file in between). A rename error throws with the handle still open, for the caller to abandon.
    /// Nothing throws once the rename succeeded, so a failure after it never deletes the destination it just installed.
    fileprivate func commitUploadTarget(_ target: SMBUploadTarget) async throws {
        if target.temporaryPath != nil {
            try await rename(treeId: target.treeId, fileId: target.fileId, newPath: target.path, replaceIfExists: target.replaceIfExists)
        }
        await bestEffortClose(treeId: target.treeId, fileId: target.fileId)
    }

    /// - Parameter deletingTemporary: false when the temporary file is deleted on another connection
    ///   (``deleteAbandonedUploadTemporary(treeId:_:)``), so this one only closes the handle.
    fileprivate func abandonUploadTarget(_ target: SMBUploadTarget, deletingTemporary: Bool = true) async {
        let deadlineError = await runDetachedCleanup { session in
            await session.cleanUpAbandonedUploadTarget(target, deletingTemporary: deletingTemporary)
        }
        if let deadlineError {
            // Only a created destination or a temporary file can be left behind; for the others only the CLOSE is late.
            let leftBehind = target.createdDestination || (deletingTemporary && target.temporaryPath != nil)
            noteUploadCleanup(step: "deadline", target, error: deadlineError, leftBehind: leftBehind)
        }
    }

    /// Deletes the temporary file of an upload whose handle was opened on an earlier connection of the same client session.
    /// The name is unique to that upload (`.smbee-<UUID>.tmp`), so deleting it by path cannot reach another open.
    fileprivate func deleteAbandonedUploadTemporary(treeId: UInt32, _ target: SMBUploadTarget) async {
        guard target.temporaryPath != nil else { return }
        let deadlineError = await runDetachedCleanup { session in
            await session.deleteAbandonedTemporary(treeId: treeId, target)
        }
        if let deadlineError {
            noteUploadCleanup(step: "deadline", target, error: deadlineError, leftBehind: true)
        }
    }

    private func cleanUpAbandonedUploadTarget(_ target: SMBUploadTarget, deletingTemporary: Bool) async {
        if target.createdDestination {
            await deleteCreatedDestinationIfUnchanged(target)
            return
        }
        await bestEffortClose(treeId: target.treeId, fileId: target.fileId)
        if deletingTemporary {
            await deleteAbandonedTemporary(treeId: target.treeId, target)
        }
    }

    private func deleteAbandonedTemporary(treeId: UInt32, _ target: SMBUploadTarget) async {
        guard let temporaryPath = target.temporaryPath else { return }
        // By path rather than a delete disposition on the handle: if the rename went through but its response was lost,
        // the handle now names the destination, while the temporary name is gone and the delete finds nothing.
        do {
            try await deleteNonRecursive(treeId: treeId, path: temporaryPath, directory: false)
        } catch SMBError.notFound {
            // Nothing is left behind: the destination holds the complete new contents, though the caller gets the error.
            noteUploadCleanup(step: "temporary_missing", target, error: nil, leftBehind: false)
        } catch {
            noteUploadCleanup(step: "delete_temporary", target, error: error)
        }
    }

    /// Deletes the destination the failed upload created, unless the path now names another file: the IndexNumber read
    /// through our handle has to match the one read through a second open of the path. The second open is taken while our
    /// handle is still open, so the server cannot have given the number to a new file in between. Servers that answer 0
    /// identify nothing, so the file stays.
    ///
    /// Not detected: another client that opened the same file while ours was open (a FILE_OVERWRITE_IF of the same path)
    /// and wrote into it. Detecting that would need the upload's open to deny write sharing, which would stop every other
    /// client from writing the file during any upload; two clients writing one new path mix its contents either way.
    /// Revisit with an E2E that shows one client's late failure deleting the other's completed upload of the same new path.
    private func deleteCreatedDestinationIfUnchanged(_ target: SMBUploadTarget) async {
        let treeId = target.treeId
        let created: UInt64
        do {
            created = try await queryInternalIndexNumber(treeId: treeId, fileId: target.fileId)
        } catch {
            noteUploadCleanup(step: "query_created", target, error: error)
            await bestEffortClose(treeId: treeId, fileId: target.fileId)
            return
        }
        guard created != 0 else {
            noteUploadCleanup(step: "index_number_zero", target, error: nil)
            await bestEffortClose(treeId: treeId, fileId: target.fileId)
            return
        }
        let reopened: [UInt8]
        do {
            // Closed below after target.fileId: the delete happens when the last handle closes.
            // swiftlint:disable:next no_unscoped_smb_create
            reopened = try await create(treeId: treeId, request: .deleteAfterCheck(path: target.path))
        } catch {
            noteUploadCleanup(step: "reopen_created", target, error: error)
            await bestEffortClose(treeId: treeId, fileId: target.fileId)
            return
        }
        do {
            let current = try await queryInternalIndexNumber(treeId: treeId, fileId: reopened)
            if current == created {
                try await setDeletePending(treeId: treeId, fileId: reopened)
            } else {
                noteUploadCleanup(step: "created_replaced", target, error: nil)
            }
        } catch {
            noteUploadCleanup(step: "delete_created", target, error: error)
        }
        // The file goes when its last handle closes.
        await bestEffortClose(treeId: treeId, fileId: target.fileId)
        await bestEffortClose(treeId: treeId, fileId: reopened)
    }

    private func noteUploadCleanup(step: String, _ target: SMBUploadTarget, error: Error?, leftBehind: Bool = true) {
        noteUploadCleanup(step: step, fileId: target.fileId, temporaryPath: target.temporaryPath, error: error, leftBehind: leftBehind)
    }
}
