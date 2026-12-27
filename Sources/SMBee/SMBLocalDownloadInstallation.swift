import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Puts a finished download (file or staged directory) at `destination`. Without `overwrite`, a destination that appeared
/// during the transfer is refused with the same error as the check before it, and left as it is (issue 160).
func smbInstallDownloadedItem(
    _ downloaded: URL,
    at destination: URL,
    overwrite: Bool,
    fileManager: FileManager,
    cleanup: SMBLocalCleanup
) throws {
    if fileManager.fileExists(atPath: destination.path) {
        guard overwrite else {
            throw SMBCodecError.localDestination(.alreadyExists)
        }
        // A file download cannot discard a directory tree. Inspect the last component without following symlinks.
        // A staged directory still uses the same installer for explicit whole-tree replacement.
        if (try smbLinkStatus(destination)).st_mode & S_IFMT == S_IFDIR,
           (try smbLinkStatus(downloaded)).st_mode & S_IFMT == S_IFREG {
            throw SMBCodecError.localDestination(.isDirectory)
        }
        try smbReplaceItem(at: destination, with: downloaded, fileManager: fileManager, cleanup: cleanup)
    } else {
        try fileManager.moveItem(at: downloaded, to: destination)
    }
}

/// A local name (any kind: file, directory, symbolic link, even a dangling one) won the race to the destination at
/// install time. Only `downloadSkippingExisting` handles this, and its callers report the entry as skipped (issue 281).
struct SMBDownloadDestinationCollision: Error {}

/// Install a *file* without replacing a destination that appears concurrently. A separate existence check followed
/// by an ordinary move does not protect that window, so the staged same-directory file is published under the
/// destination's name only if that name is free: an exclusive rename, or a hard link where the volume does not
/// support it. A volume with neither (exFAT on macOS, measured 2026-12-17) gets the check and an ordinary rename, as
/// before issue 281: there a file or symbolic link created between the two can still be replaced (user decision
/// 2026-12-17, issue 281).
func smbInstallDownloadedFileSkippingExisting(_ downloaded: URL, at destination: URL, cleanup: SMBLocalCleanup) throws {
    var code = SMBDownloadTestSeams.noReplaceRenameError ?? smbRenameWithoutReplacing(downloaded, at: destination)
    if smbNoReplaceRenameIsUnsupported(code) {
        // A link publishes a second name for the closed staged file without replacing an existing name.
        code = SMBDownloadTestSeams.noReplaceLinkError ?? smbPOSIXCall(downloaded, destination) { link($0, $1) }
        if code == 0 {
            cleanup.remove(downloaded)
        } else if smbHardLinkIsUnsupported(code) {
            if (try? smbLinkStatus(destination)) != nil { throw SMBDownloadDestinationCollision() }
            try SMBDownloadTestSeams.beforeCheckedRename?()
            code = smbPOSIXCall(downloaded, destination) { rename($0, $1) }
            // rename(2) does not put a file over a directory: one made since the check is the name being taken.
            if code == EISDIR { throw SMBDownloadDestinationCollision() }
        }
    }
    guard code != 0 else { return }
    // EEXIST is the name being taken, whatever now holds it: skip-existing keeps it (and does not follow a link).
    if code == EEXIST { throw SMBDownloadDestinationCollision() }
    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
}

/// The errors that say the volume or kernel cannot do an exclusive rename, as opposed to the rename itself failing:
/// a denied rename, for example, is not a reason to try linking.
private func smbNoReplaceRenameIsUnsupported(_ code: Int32) -> Bool {
    smbNoReplaceRenameUnsupportedErrors.contains(code)
}

#if canImport(Darwin)
// renamex_np(2): ENOTSUP when RENAME_EXCL is not supported by the volume (exFAT, measured 2026-12-17).
private let smbNoReplaceRenameUnsupportedErrors: Set<Int32> = [ENOTSUP]
#else
// A Linux kernel or filesystem without RENAME_NOREPLACE reports an unsupported flag (EINVAL/EOPNOTSUPP) or syscall
// (ENOSYS), per renameat2(2); not measured on a real volume (issue 281).
private let smbNoReplaceRenameUnsupportedErrors: Set<Int32> = [ENOSYS, EINVAL, EOPNOTSUPP]
#endif

/// The errors that say the volume has no hard links. The staged file is ours, so a Linux EPERM is not the
/// protected_hardlinks refusal but vfat's "does not support hard links" (link(2)).
private func smbHardLinkIsUnsupported(_ code: Int32) -> Bool {
    smbHardLinkUnsupportedErrors.contains(code)
}

#if canImport(Darwin)
// link(2): ENOTSUP on exFAT and FAT (measured 2026-12-17).
private let smbHardLinkUnsupportedErrors: Set<Int32> = [ENOTSUP]
#else
// link(2): EPERM on vfat; EOPNOTSUPP; ENOSYS for a FUSE filesystem that does not implement it. Not measured on a real
// volume (issue 281).
private let smbHardLinkUnsupportedErrors: Set<Int32> = [EPERM, EOPNOTSUPP, ENOSYS]
#endif

/// Runs a two-path call and reads errno before the paths' storage is released.
private func smbPOSIXCall(_ source: URL, _ target: URL, _ call: (UnsafePointer<CChar>, UnsafePointer<CChar>) -> Int32) -> Int32 {
    source.withUnsafeFileSystemRepresentation { source in
        target.withUnsafeFileSystemRepresentation { target in
            guard let source, let target else { return EINVAL }
            return call(source, target) == 0 ? 0 : errno
        }
    }
}

private func smbRenameWithoutReplacing(_ downloaded: URL, at destination: URL) -> Int32 {
#if canImport(Darwin)
    return smbPOSIXCall(downloaded, destination) { renamex_np($0, $1, UInt32(RENAME_EXCL)) }
#else
    guard let rename = SMBLinuxNoReplaceRename.rename else { return ENOSYS }
    return smbPOSIXCall(downloaded, destination) { rename(AT_FDCWD, $0, AT_FDCWD, $1, SMBLinuxNoReplaceRename.noReplace) }
#endif
}

#if os(Linux)
private enum SMBLinuxNoReplaceRename {
    typealias Function = @convention(c) (CInt, UnsafePointer<CChar>, CInt, UnsafePointer<CChar>, CUnsignedInt) -> CInt

    // glibc exposes renameat2 under _GNU_SOURCE, outside the default Swift Glibc import. Look up the libc wrapper
    // once, without requiring a new system-module dependency or a kernel syscall number for each architecture.
    static let rename: Function? = dlsym(nil, "renameat2").map { unsafeBitCast($0, to: Function.self) }
    static let noReplace: CUnsignedInt = 1 // Linux RENAME_NOREPLACE.
}
#endif

/// Replaces `destination` (file or directory) with `source`. `replaceItemAt` gives an atomic swap on
/// Darwin, but swift-corelibs-foundation implements it unreliably on Linux — it non-deterministically
/// either throws "file doesn't exist" or returns without actually swapping, leaving the old content.
/// So on Linux move the destination aside and move `source` in (`smbReplaceItemByMoving`; loses cross-crash atomicity,
/// which is best-effort anyway).
func smbReplaceItem(at destination: URL, with source: URL, fileManager: FileManager, cleanup: SMBLocalCleanup) throws {
#if canImport(Darwin)
    _ = try fileManager.replaceItemAt(destination, withItemAt: source)
#else
    try smbReplaceItemByMoving(at: destination, with: source, fileManager: fileManager, cleanup: cleanup) {
        try fileManager.moveItem(at: $0, to: $1)
    }
#endif
}

/// `smbReplaceItem` on Linux: moves `destination` aside, moves `source` in, then removes the backup. Built on every
/// platform so that tests can fail `moveItem` and the permission steps.
///
/// The installed item takes the replaced item's permission bits (issue 243), so that a destination the user restricted
/// stays restricted, as `replaceItemAt` keeps it on Darwin. They are applied only after the move in: given to a staging
/// directory before it, a mode without write permission (0500) would stop the error path from removing the staged tree.
func smbReplaceItemByMoving(
    at destination: URL,
    with source: URL,
    fileManager: FileManager,
    cleanup: SMBLocalCleanup,
    permissionsToKeep: (URL, URL) throws -> mode_t? = smbPermissionsToKeep,
    setPermissions: (URL, mode_t) throws -> Void = smbSetPermissions,
    moveItem: (URL, URL) throws -> Void
) throws {
    let backup = smbReplacementBackupURL(for: destination)
    let hadDestination = fileManager.fileExists(atPath: destination.path)
    var keptPermissions: mode_t?
    if hadDestination {
        do {
            keptPermissions = try permissionsToKeep(destination, source)
        } catch {
            cleanup.report(.localPermissionsFailed, item: source, error: error)
        }
        try moveItem(destination, backup)
    }
    do {
        try moveItem(source, destination)
    } catch {
        if hadDestination, fileManager.fileExists(atPath: backup.path) {
            do {
                try moveItem(backup, destination)
            } catch let restoreError {
                // The caller gets the first move's error; the warning tells where the previous contents are.
                cleanup.report(.localRestoreFailed, item: backup, error: restoreError)
            }
        }
        throw error
    }
    if let keptPermissions {
        do {
            try setPermissions(destination, keptPermissions)
        } catch {
            // The download is in place; only its mode differs from the item it replaced.
            cleanup.report(.localPermissionsFailed, item: source, error: error)
        }
    }
    if hadDestination { cleanup.remove(backup) }
}

/// The permission bits the item replacing `destination` takes, or nil when it keeps its own: when the two are not both
/// regular files or both directories (a symbolic link included), giving a file's mode to a directory would drop its
/// search permission. Only read/write/execute: setuid, setgid and sticky are not given to downloaded content, and the
/// owner, extended attributes and ACLs are not copied (the owner only root could set).
func smbPermissionsToKeep(_ destination: URL, _ source: URL) throws -> mode_t? {
    let old = try smbLinkStatus(destination)
    let new = try smbLinkStatus(source)
    let kind = old.st_mode & S_IFMT
    guard kind == new.st_mode & S_IFMT, kind == S_IFREG || kind == S_IFDIR else { return nil }
    return old.st_mode & 0o777
}

/// Whether anything holds the local name, also a dangling symbolic link, which `FileManager.fileExists` reports as missing.
package func smbLocalNameIsTaken(_ url: URL) -> Bool {
    (try? smbLinkStatus(url)) != nil
}

private func smbLinkStatus(_ url: URL) throws -> stat {
    try url.withUnsafeFileSystemRepresentation { path in
        var status = stat()
        guard let path, lstat(path, &status) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return status
    }
}

func smbSetPermissions(_ url: URL, _ mode: mode_t) throws {
    try url.withUnsafeFileSystemRepresentation { path in
        guard let path, chmod(path, mode) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

/// Where `smbReplaceItem` moves `destination` aside on Linux. Unique per call, so replacements running at the same time in
/// one directory, or a backup left by an earlier failed restore, do not make the move aside fail (issue 149).
func smbReplacementBackupURL(for destination: URL) -> URL {
    destination.deletingLastPathComponent()
        .appendingPathComponent(smbSiblingItemName(of: destination.lastPathComponent, generated: "smbee-backup-\(UUID().uuidString)"))
}
