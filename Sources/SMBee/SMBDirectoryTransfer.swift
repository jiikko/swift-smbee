import Foundation

/// One recursive download or upload over one session: the choices that hold for the whole tree, and the walk over it (issue
/// 0326). The walk runs outside the session's actor, so its local file reads and writes do not hold other calls up.
///
/// `SMBSession.copyDirectory` and `deleteRecursively` stay apart: they walk inside that actor, a copy has no `resume` and
/// lets `skipExisting` win over `overwrite`, and a delete takes neither.
struct SMBDirectoryTransfer {
    struct Options {
        let overwrite: Bool
        let continueOnError: Bool
        let skipExisting: Bool
        let resume: Bool
        let dryRun: Bool
        let include: [String]
        let exclude: [String]
        let perFileTimeout: Duration?

        // `resume` takes precedence over `skipExisting` (issue 225): a directory is entered to resume its files, and a file whose
        // size differs is replaced when `overwrite` asks for it.
        var skipsExistingFiles: Bool { skipExisting && !(resume && overwrite) }
        var skipsExistingDirectories: Bool { skipExisting && !resume }
    }

    private enum ResumeTarget {
        case missing
        case sameSize
        case differs
    }

    private let session: SMBClientSession
    private let options: Options
    private let actionReporter: SMBRecursiveActionReporter?
    private let onProgress: (@Sendable (SMBTransferProgress) -> Void)?
    private let failures = SMBRecursiveFailureCollector()

    /// - Parameter label: Names the executor `onAction` runs on.
    init(
        session: SMBClientSession,
        label: String,
        options: Options,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)?,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)?
    ) {
        self.session = session
        self.options = options
        self.actionReporter = onAction.map { SMBRecursiveActionReporter(label: label, callback: $0) }
        self.onProgress = onProgress
    }

    /// - Parameter reportedDirectory: The directory the actions name. An atomic download writes to a staging directory instead.
    func download(path: String, to localDirectory: URL, reportedAs reportedDirectory: URL) async throws {
        try await downloadDirectory(path: path, to: localDirectory, reportedAs: reportedDirectory, relativePath: "", depth: 0)
        try failures.throwIfNeeded()
    }

    func upload(_ localDirectory: URL, to path: String) async throws {
        try await uploadDirectory(localDirectory, to: path, relativePath: "", depth: 0)
        try failures.throwIfNeeded()
    }

    private func downloadDirectory(
        path: String, to localDirectory: URL, reportedAs reportedDirectory: URL, relativePath: String, depth: Int
    ) async throws {
        try SMBPath.validateRecursionDepth(depth)
        if !options.dryRun {
            try FileManager.default.createDirectory(at: localDirectory, withIntermediateDirectories: true)
        }
        await report(.mkdir, path: reportedDirectory.path, relativePath: relativePath)
        let entries = try await session.list(
            path: path,
            onUndecodableNames: SMBUndecodableNames.recordFailure(
                in: failures, directory: path, continueOnError: options.continueOnError
            )
        )
        for entry in entries {
            try Task.checkCancellation()
            try SMBPath.validateDirectoryEntryName(entry.name)
            let remoteChild = SMBPathSeparator.joiningSMBChild(entry.name, to: path)
            let relativeChild = SMBPathSeparator.joiningSMBChild(entry.name, to: relativePath)
            let localChild = localDirectory.appendingPathComponent(entry.name)
            let reportedChild = reportedDirectory.appendingPathComponent(entry.name)
            if entry.isReparsePoint {
                await report(.skip, path: reportedChild.path, relativePath: relativeChild)
                continue
            }
            if recursiveEntryIsExcluded(name: entry.name, relativePath: relativeChild, exclude: options.exclude) {
                continue
            }
            if keepsLocalItem(at: localChild, insteadOf: entry) {
                await report(.skip, path: reportedChild.path, relativePath: relativeChild)
                continue
            }
            do {
                if entry.isDirectory {
                    try await downloadDirectory(
                        path: remoteChild, to: localChild, reportedAs: reportedChild, relativePath: relativeChild, depth: depth + 1
                    )
                } else if recursiveEntryIsIncluded(name: entry.name, relativePath: relativeChild, include: options.include) {
                    try await downloadFile(path: remoteChild, to: localChild, reportedAs: reportedChild, relativePath: relativeChild)
                }
            } catch {
                try failures.recordItemFailure(error, path: remoteChild, continueOnError: options.continueOnError)
            }
        }
    }

    private func keepsLocalItem(at url: URL, insteadOf entry: SMBDirectoryEntry) -> Bool {
        if options.resume && !entry.isDirectory && (try? smbLocalFileSize(at: url)) == entry.fileSize { return true }
        let skipsExisting = entry.isDirectory ? options.skipsExistingDirectories : options.skipsExistingFiles
        return skipsExisting && smbLocalNameIsTaken(url)
    }

    private func downloadFile(path: String, to localFile: URL, reportedAs reportedFile: URL, relativePath: String) async throws {
        var downloaded = true
        if !options.dryRun {
            downloaded = try await SMBOperationDeadline.runRecursiveItem(timeout: options.perFileTimeout) {
                if options.skipsExistingFiles {
                    return try await session.downloadSkippingExisting(path: path, localFile: localFile, onProgress: onProgress)
                }
                try await session.download(path: path, localFile: localFile, overwrite: options.overwrite, onProgress: onProgress)
                return true
            }
        }
        await report(downloaded ? .download : .skip, path: reportedFile.path, relativePath: relativePath)
    }

    private func uploadDirectory(_ localDirectory: URL, to path: String, relativePath: String, depth: Int) async throws {
        try SMBPath.validateRecursionDepth(depth)
        let children = try smbLocalDirectoryChildren(of: localDirectory)
        if !SMBPathSeparator.trimmingBoundarySeparators(path, kind: .smb).isEmpty {
            if !options.dryRun {
                let created = try await createRemoteDirectory(at: path)
                if !created && options.skipsExistingDirectories {
                    await report(.skip, path: path, relativePath: relativePath)
                    return
                }
            }
            await report(.mkdir, path: path, relativePath: relativePath)
        }
        for child in children {
            try Task.checkCancellation()
            let remoteChild = SMBPathSeparator.joiningSMBChild(child.name, to: path)
            let relativeChild = SMBPathSeparator.joiningSMBChild(child.name, to: relativePath)
            if recursiveEntryIsExcluded(name: child.name, relativePath: relativeChild, exclude: options.exclude) {
                continue
            }
            do {
                if child.isDirectory {
                    try await uploadDirectory(child.url, to: remoteChild, relativePath: relativeChild, depth: depth + 1)
                } else if recursiveEntryIsIncluded(name: child.name, relativePath: relativeChild, include: options.include) {
                    try await uploadFile(child.url, to: remoteChild, relativePath: relativeChild)
                }
            } catch {
                try failures.recordItemFailure(error, path: remoteChild, continueOnError: options.continueOnError)
            }
        }
    }

    private func uploadFile(_ localFile: URL, to path: String, relativePath: String) async throws {
        do {
            if options.resume {
                let size = try smbLocalFileSize(at: localFile)
                switch try await resumeTarget(at: path, size: size) {
                case .sameSize:
                    await report(.skip, path: path, relativePath: relativePath)
                    return
                case .differs where !options.overwrite && (options.skipExisting || !options.dryRun):
                    // Refused before the transfer: the atomic upload would write the whole file to a temporary
                    // file and only then fail its rename (issue 225). A dry run without `skipExisting` plans the
                    // upload, as it does for an existing destination without `resume`.
                    throw SMBError.nameCollision(status: SMB2Status.objectNameCollision, operation: "UPLOAD")
                case .missing, .differs:
                    break
                }
            }
            if !options.dryRun {
                try await SMBOperationDeadline.runRecursiveItem(timeout: options.perFileTimeout) {
                    try await session.upload(
                        path: path,
                        fileURL: localFile,
                        // A file to skip is created without overwriting, so the server refuses a name that is taken.
                        overwrite: options.overwrite && !options.skipsExistingFiles,
                        atomicReplace: options.resume,
                        onProgress: onProgress
                    )
                }
            }
            await report(.upload, path: path, relativePath: relativePath)
        } catch let error as SMBError where error.isTakenNameOnFileCreate && options.skipsExistingFiles {
            await report(.skip, path: path, relativePath: relativePath)
        }
    }

    private func resumeTarget(at path: String, size: UInt64) async throws -> ResumeTarget {
        do {
            let stat = try await session.stat(path: path)
            return !stat.isDirectory && stat.size == size ? .sameSize : .differs
        } catch SMBError.notFound {
            return .missing
        }
    }

    // Reads any `nameCollision` as "already there", while `copyDirectory` (`SMBSession+Operations.swift`) reuses the directory
    // only with `overwrite` and skips it with `skipExisting`, and the CLI's `RemoteParentDirectoryMaker` stats the name and stops if it is a file.
    // Make them one operation when the session layer gets a shared directory-creation step (issue 146).
    private func createRemoteDirectory(at path: String) async throws -> Bool {
        do {
            try await session.makeDirectory(path: path)
            return true
        } catch SMBError.nameCollision {
            return false
        }
    }

    private func report(_ kind: SMBRecursiveAction.Kind, path: String, relativePath: String) async {
        await actionReporter?.report(SMBRecursiveAction(kind: kind, path: path, relativePath: relativePath))
    }
}
