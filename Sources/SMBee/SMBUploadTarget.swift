import Foundation

/// The open destination of an upload or a copy, and what ending the transfer does to it (issue 192).
/// Callers write through `fileId`, then call ``SMBSession/commitUploadTarget(treeId:_:)`` after the flush, or
/// ``SMBSession/abandonUploadTarget(treeId:_:deletingTemporary:)`` on any failure, including a failed commit. Each closes the handle once.
struct SMBUploadTarget: Sendable {
    let fileId: [UInt8]
    let path: String
    /// Set by `atomicReplace`: the data is written here and renamed over `path` only once it is complete.
    let temporaryPath: String?
    let replaceIfExists: Bool
    /// The CREATE made a new file at `path`, so a failure deletes it again instead of leaving a partly written file.
    let createdDestination: Bool

    /// The single-file resume keeps what a failure wrote: the next resume continues from it after comparing every byte.
    static func resuming(fileId: [UInt8], path: String) -> SMBUploadTarget {
        SMBUploadTarget(fileId: fileId, path: path, temporaryPath: nil, replaceIfExists: false, createdDestination: false)
    }
}

/// The bytes an atomic streaming upload's supplier returned. A stream that ends before `totalBytes` is not renamed over the
/// destination it was meant to replace (the file-backed upload refuses a short source the same way).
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
    static func uploadTemporaryPath(beside path: String) throws -> String {
        let normalized = try SMBPath.normalize(path)
        guard !normalized.isEmpty else {
            throw SMBCodecError.invalidValue("upload destination must not be the share root")
        }
        var components = SMBPathSeparator.split(normalized, kind: .backslash)
        components.removeLast()
        components.append(".smbee-\(UUID().uuidString).tmp")
        return components.joined(separator: "\\")
    }

    func openUploadTarget(treeId: UInt32, path: String, overwrite: Bool, atomicReplace: Bool) async throws -> SMBUploadTarget {
        if atomicReplace {
            let temporaryPath = try Self.uploadTemporaryPath(beside: path)
            // The upload target leaves open: the caller commits or abandons it.
            // swiftlint:disable:next no_unscoped_smb_create
            let fileId = try await create(treeId: treeId, request: .uploadTemporary(path: temporaryPath))
            return SMBUploadTarget(
                fileId: fileId,
                path: path,
                temporaryPath: temporaryPath,
                replaceIfExists: overwrite,
                createdDestination: false
            )
        }
        // The upload target leaves open: the caller commits or abandons it.
        // swiftlint:disable:next no_unscoped_smb_create
        let opened = try await createOpenedFile(treeId: treeId, request: .upload(path: path, overwrite: overwrite))
        return SMBUploadTarget(
            fileId: opened.fileId,
            path: path,
            temporaryPath: nil,
            replaceIfExists: overwrite,
            createdDestination: opened.createAction == SMB2Create.createActionCreated
        )
    }

    /// Renames the temporary file over the destination through the handle that wrote it (opening it again by path would let
    /// another client swap the file in between). A rename error throws with the handle still open, for the caller to abandon.
    /// Nothing throws once the rename succeeded, so a failure after it never deletes the destination it just installed.
    func commitUploadTarget(treeId: UInt32, _ target: SMBUploadTarget) async throws {
        if target.temporaryPath != nil {
            try await rename(treeId: treeId, fileId: target.fileId, newPath: target.path, replaceIfExists: target.replaceIfExists)
        }
        await bestEffortClose(treeId: treeId, fileId: target.fileId)
    }

    /// - Parameter deletingTemporary: false when the temporary file is deleted on another connection
    ///   (``deleteAbandonedUploadTemporary(treeId:_:)``), so this one only closes the handle.
    func abandonUploadTarget(treeId: UInt32, _ target: SMBUploadTarget, deletingTemporary: Bool = true) async {
        let deadlineError = await runDetachedCleanup { session in
            await session.cleanUpAbandonedUploadTarget(treeId: treeId, target, deletingTemporary: deletingTemporary)
        }
        if let deadlineError {
            // Only a created destination or a temporary file can be left behind; for the others only the CLOSE is late.
            let leftBehind = target.createdDestination || (deletingTemporary && target.temporaryPath != nil)
            noteUploadCleanup(step: "deadline", target, error: deadlineError, leftBehind: leftBehind)
        }
    }

    /// Deletes the temporary file of an upload whose handle was opened on an earlier connection of the same client session.
    /// The name is unique to that upload (`.smbee-<UUID>.tmp`), so deleting it by path cannot reach another open.
    func deleteAbandonedUploadTemporary(treeId: UInt32, _ target: SMBUploadTarget) async {
        guard target.temporaryPath != nil else { return }
        let deadlineError = await runDetachedCleanup { session in
            await session.deleteAbandonedTemporary(treeId: treeId, target)
        }
        if let deadlineError {
            noteUploadCleanup(step: "deadline", target, error: deadlineError, leftBehind: true)
        }
    }

    private func cleanUpAbandonedUploadTarget(treeId: UInt32, _ target: SMBUploadTarget, deletingTemporary: Bool) async {
        if target.createdDestination {
            await deleteCreatedDestinationIfUnchanged(treeId: treeId, target)
            return
        }
        await bestEffortClose(treeId: treeId, fileId: target.fileId)
        if deletingTemporary {
            await deleteAbandonedTemporary(treeId: treeId, target)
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
    private func deleteCreatedDestinationIfUnchanged(treeId: UInt32, _ target: SMBUploadTarget) async {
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
