import ArgumentParser
import Foundation
import SMBee

func withBatchSession<T: Sendable>(
    _ session: SMBClientSession,
    operation: () async throws -> T
) async throws -> T {
    do {
        let result = try await operation()
        await session.close()
        return result
    } catch {
        await session.close()
        throw error
    }
}

struct MGet: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mget",
        abstract: "Download files matching a glob from one SMB directory",
        discussion: "Quote glob patterns so the shell does not expand them. Patterns match case-sensitively and compare names as written, without Unicode normalization (an NFC pattern does not match an NFD name). Reparse points (symlinks, junctions) are not downloaded or entered, as with get -r. One mget would have picked (a file that matches the pattern, and with --recursive any directory) and that --exclude does not drop is printed as a skip and counted as skipped."
    )

    @Argument(help: "smb://user@host[:445]/share/directory")
    var remoteDirectory: String

    @Argument(help: "File glob pattern, for example '*.log'. Matched against the file name only, also with --recursive")
    var pattern: String

    @Argument(help: "Existing local destination directory")
    var localDirectory: String

    @Option(
        name: .long,
        help: "Exclude files matching this glob. With --recursive it is matched against the name and the relative path (/ or \\ as the separator) and also skips matching directories, as get -r does. Repeatable."
    )
    var exclude: [String] = []

    @Flag(help: "Print planned transfers without downloading")
    var dryRun = false

    @Flag(help: "Output newline-delimited JSON actions and a final summary")
    var json = false

    // --no-overwrite is the older name of this flag (issue 129). get and put fail on an existing destination with
    // --no-overwrite; mget and mput always skipped, and scripts read that skip as exit 0, so the older name keeps skipping.
    @Flag(
        name: [.customLong("skip-existing"), .customLong("no-overwrite")],
        help: "Skip files whose local destination already exists (a symbolic link too). --no-overwrite is the older name: unlike get's --no-overwrite, it skips instead of failing"
    )
    var skipExisting = false

    @Flag(name: .shortAndLong, help: "Recursively match files below the remote directory")
    var recursive = false

    @Flag(help: "Show per-file transfer progress")
    var progress = false

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    func run() async throws {
        try await run(output: .shared)
    }

    func run(output: SMBCLIStandardError) async throws {
        debug.apply()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: localDirectory, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ValidationError("Local destination directory does not exist: \(localDirectory)")
        }

        let (endpoint, credential) = try makeReadEndpointAndCredential(url: remoteDirectory, auth: auth)
        try await transport.withOperationDeadline {
            let session = try await SMBClient.connect(host: endpoint.host, port: endpoint.port, share: endpoint.share, credential: credential, timeout: transport.duration)
            try await withBatchSession(session) {
                let listing = try await remoteBatchGlobEntries(
                    session: session, rootPath: endpoint.path, include: pattern, exclude: exclude, recursive: recursive
                )
                if listing.isEmpty {
                    writeStandardErrorLine("Warning: no files matched \(pattern)")
                    // The summary still ends the output, as docs/smbcli-json.md promises (issue 229).
                    writeBatchSummary(command: "mget", action: dryRun ? "planned" : "downloaded", count: 0, skipped: 0, dryRun: dryRun, json: json, output: output)
                    return
                }

                try await download(listing: listing, endpoint: endpoint, session: session, output: output)
            }
        }
    }

    private func download(listing: RemoteBatchListing, endpoint: SMBURLParser.ReadURL, session: SMBClientSession, output: SMBCLIStandardError) async throws {
        let files = listing.files
        var transferred = 0
        var skipped = 0
        let reparseSkips = try listing.reparseSkipActions(remoteRoot: endpoint.path, localDirectory: localDirectory)
        for skip in reparseSkips {
            writeBatchAction(kind: .skip, source: skip.source, destination: skip.destination, json: json, output: output)
        }
        for file in files {
            let remotePath = try SMBPath.join(endpoint.path, file.relativePath)
            let localFile = file.localFile(under: URL(fileURLWithPath: localDirectory))
            if skipExisting, localNameIsTaken(localFile) {
                skipped += 1
                writeBatchAction(kind: .skip, source: remotePath, destination: localFile.path, json: json, output: output)
                continue
            }
            if dryRun {
                writeBatchAction(kind: .download, source: remotePath, destination: localFile.path, json: json, dryRun: true, output: output)
                continue
            }
            try FileManager.default.createDirectory(at: localFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            let progressWriter = progress ? TransferProgressWriter() : nil
            defer { progressWriter?.finish() }
            var onProgress: (@Sendable (SMBTransferProgress) -> Void)?
            if let progressWriter {
                onProgress = { progressWriter.emit($0) }
            }
            if progressWriter != nil {
                writeStandardErrorLine(file.relativePath)
            }
            let downloaded = try await withBatchFileContext(path: remotePath) {
                guard !skipExisting else {
                    return try await session.downloadSkippingExisting(path: remotePath, localFile: localFile, onProgress: onProgress)
                }
                try await session.download(path: remotePath, localFile: localFile, overwrite: true, onProgress: onProgress)
                return true
            }
            progressWriter?.finish()
            guard downloaded else {
                skipped += 1
                writeBatchAction(kind: .skip, source: remotePath, destination: localFile.path, json: json, output: output)
                continue
            }
            transferred += 1
            writeBatchAction(kind: .download, source: remotePath, destination: localFile.path, json: json, output: output)
        }
        let count = dryRun ? files.count - skipped : transferred
        writeBatchSummary(
            command: "mget", action: dryRun ? "planned" : "downloaded", count: count,
            skipped: skipped + reparseSkips.count, dryRun: dryRun, json: json, output: output
        )
    }
}

struct MPut: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mput",
        abstract: "Upload files matching a glob from one local directory",
        discussion: "Quote glob patterns so the shell does not expand them. Patterns match case-sensitively and compare names as written, without Unicode normalization (an NFC pattern does not match an NFD name)."
    )

    @Argument(help: "Local source directory")
    var localDirectory: String

    @Argument(help: "File glob pattern, for example '*.log'. Matched against the file name only, also with --recursive")
    var pattern: String

    @Argument(help: "smb://user@host[:445]/share/directory")
    var remoteDirectory: String

    @Option(
        name: .long,
        help: "Exclude files matching this glob. With --recursive it is matched against the name and the relative path (/ or \\ as the separator) and also skips matching directories, as put -r does. Repeatable."
    )
    var exclude: [String] = []

    @Flag(help: "Print planned transfers without uploading")
    var dryRun = false

    @Flag(help: "Output newline-delimited JSON actions and a final summary")
    var json = false

    // --no-overwrite is the older name of this flag; see MGet.skipExisting (issue 129).
    @Flag(
        name: [.customLong("skip-existing"), .customLong("no-overwrite")],
        help: "Skip files whose remote destination already exists. --no-overwrite is the older name: unlike put's --no-overwrite, it skips instead of failing"
    )
    var skipExisting = false

    @Flag(name: .shortAndLong, help: "Recursively match files below the local directory")
    var recursive = false

    @Flag(help: "Show per-file transfer progress")
    var progress = false

    @OptionGroup
    var atomic: AtomicReplaceOptions

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    func run() async throws {
        debug.apply()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: localDirectory, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ValidationError("Local source directory does not exist: \(localDirectory)")
        }

        let files = recursive
            ? try localRecursiveBatchGlobEntries(directory: localDirectory, include: pattern, exclude: exclude)
            : try localBatchGlobEntries(directory: localDirectory, include: pattern, exclude: exclude)
        if files.isEmpty {
            writeStandardErrorLine("Warning: no files matched \(pattern)")
            writeBatchSummary(command: "mput", action: dryRun ? "planned" : "uploaded", count: 0, skipped: 0, dryRun: dryRun, json: json)
            return
        }

        let (endpoint, credential) = try makeEndpointAndCredential(url: remoteDirectory, auth: auth)
        try await transport.withOperationDeadline {
            let session = try await SMBClient.connect(host: endpoint.host, port: endpoint.port, share: endpoint.share, credential: credential, timeout: transport.duration)
            try await withBatchSession(session) {
                try await upload(files: files, endpoint: endpoint, credential: credential, session: session)
            }
        }
    }

    private func upload(
        files: [LocalBatchFile],
        endpoint: SMBURLParser.ReadURL,
        credential: SMBCredential,
        session: SMBClientSession
    ) async throws {
        var transferred = 0
        var skipped = 0
        let parents = RemoteParentDirectoryMaker(session: session, namesFailedDirectory: true)
        for file in files {
            let remotePath = try SMBPath.join(endpoint.path, file.name)
            // Without --dry-run or --atomic-replace the upload's own CREATE decides, so no file costs a stat; an existing
            // name fails that CREATE before anything is sent. A dry run sends no CREATE, and an atomic upload would learn of
            // the name only at the rename, after sending the whole file (issue 140).
            if skipExisting, dryRun || atomic.atomicReplace, try await withBatchFileContext(path: remotePath, {
                try await remoteNameIsTaken { _ = try await session.stat(path: remotePath) }
            }) {
                skipped += 1
                writeBatchAction(
                    kind: .skip,
                    source: file.url.path,
                    destination: remotePath,
                    json: json
                )
                continue
            }
            if dryRun {
                writeBatchAction(
                    kind: .upload,
                    source: file.url.path,
                    destination: remotePath,
                    json: json,
                    dryRun: true
                )
                continue
            }
            try await parents.makeParents(of: remotePath)
            let progressWriter = progress ? TransferProgressWriter() : nil
            defer { progressWriter?.finish() }
            var onProgress: (@Sendable (SMBTransferProgress) -> Void)?
            if let progressWriter {
                onProgress = { progressWriter.emit($0) }
            }
            if progressWriter != nil {
                writeStandardErrorLine(file.name)
            }
            let uploaded = try await withBatchFileContext(path: remotePath) {
                try await uploadUnlessNameIsTaken(skipExisting: skipExisting) {
                    try await session.upload(
                        path: remotePath, fileURL: file.url, overwrite: !skipExisting, atomicReplace: atomic.atomicReplace, onProgress: onProgress
                    )
                }
            }
            progressWriter?.finish()
            guard uploaded else {
                skipped += 1
                writeBatchAction(kind: .skip, source: file.url.path, destination: remotePath, json: json)
                continue
            }
            transferred += 1
            writeBatchAction(kind: .upload, source: file.url.path, destination: remotePath, json: json)
        }
        let count = dryRun ? files.count - skipped : transferred
        writeBatchSummary(command: "mput", action: dryRun ? "planned" : "uploaded", count: count, skipped: skipped, dryRun: dryRun, json: json)
    }

}

/// `put`, `cp` and `mput` with `--skip-existing` ask the server whether the name is taken: the server decides
/// whether names that differ only in case are the same file, and a directory with the name blocks the upload too
/// (issue 140). "Not found" means free, and a sharing violation means another client has the name open. Any other failure
/// (Ctrl-C, a lost connection, access denied, which can also come from the parent) is thrown instead of being read as free
/// (issue 173).
func remoteNameIsTaken(_ stat: () async throws -> Void) async throws -> Bool {
    do {
        try await stat()
        return true
    } catch SMBError.notFound {
        return false
    } catch SMBError.sharingViolation {
        return true
    }
}

/// With `--skip-existing` the upload creates the file with FILE_CREATE, which fails when the name is taken (also by another
/// client after `remoteNameIsTaken` said it was free): a name collision for a file, and on Samba 4.19
/// STATUS_FILE_IS_A_DIRECTORY for a directory (measured 2026-12-09, smb302-encrypted-required). Both count as a skip, as
/// they do in `SMBClient.uploadDirectory(skipExisting:)`. Returns false for that skip.
func uploadUnlessNameIsTaken(skipExisting: Bool, _ upload: () async throws -> Void) async throws -> Bool {
    do {
        try await upload()
        return true
    } catch let error as SMBError where error.isTakenNameOnFileCreate && skipExisting {
        return false
    }
}

/// Whether `get --skip-existing` has a local name to keep: a file, or a symbolic link, also a dangling one. A directory (or a
/// link to one) is a mistaken destination rather than a file to keep, and fails as it does without the flag.
func localFileNameIsTaken(_ file: URL) throws -> Bool {
    var isDirectory: ObjCBool = false
    if FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory) {
        guard !isDirectory.boolValue else { throw SMBCodecError.localDestination(.isDirectory) }
        return true
    }
    return localNameIsTaken(file)
}

/// Whether anything holds the local name, also a dangling symbolic link, which `fileExists` reports as missing.
func localNameIsTaken(_ file: URL) -> Bool {
    FileManager.default.fileExists(atPath: file.path)
        || (try? FileManager.default.destinationOfSymbolicLink(atPath: file.path)) != nil
}

/// `get --skip-existing` keeps a local name that was taken after the command looked. Returns false for that skip.
func downloadUnlessNameIsTaken(skipExisting: Bool, _ download: () async throws -> Void) async throws -> Bool {
    do {
        try await download()
        return true
    } catch SMBCodecError.localDestination(.alreadyExists) where skipExisting {
        return false
    }
}

/// Makes the parent directories of remote paths on one session, and asks the server about each ancestor only once per run
/// (issue 203). A name collision is not read as "the directory exists": a plain file with that name collides too, so the
/// ancestor is stat'ed once and a file stops the run (issue 195, record 7) with the status the server gives a path through
/// a file. Measured on Samba (2026-12-09): a CREATE of `file\\child` answers STATUS_OBJECT_PATH_NOT_FOUND, so the exit code
/// stays the one the upload's own CREATE gave before this check.
///
/// An ancestor that exists costs the failed MKDIR and a stat (CREATE and CLOSE; a directory's stat sends a second CREATE)
/// once per run, where each file used to cost one failed MKDIR per ancestor. A batch of a few files into a deep
/// existing tree therefore sends more than before; the check is what tells a directory from a file.
final class RemoteParentDirectoryMaker {
    private let session: SMBClientSession
    private let namesFailedDirectory: Bool
    // A server can keep NFC and NFD siblings distinct even though Swift String equality folds them (issue 273).
    private var confirmed: Set<[UInt8]> = []

    /// `namesFailedDirectory` wraps a failure in `SMBCLIFileFailure` named by the directory, for batches that report which
    /// path failed (issue 222).
    init(session: SMBClientSession, namesFailedDirectory: Bool) {
        self.session = session
        self.namesFailedDirectory = namesFailedDirectory
    }

    func makeParents(of remotePath: String) async throws {
        for path in try remoteParentDirectoryPaths(for: remotePath) {
            let spelling = Array(path.utf8)
            guard !confirmed.contains(spelling) else { continue }
            if namesFailedDirectory {
                try await withBatchFileContext(path: path) { try await makeOrConfirmDirectory(path) }
            } else {
                try await makeOrConfirmDirectory(path)
            }
            confirmed.insert(spelling)
        }
    }

    private func makeOrConfirmDirectory(_ path: String) async throws {
        do {
            try await session.makeDirectory(path: path)
        } catch SMBError.nameCollision {
            guard try await session.stat(path: path).isDirectory else {
                throw SMBError.notFound(status: 0xc000_003a, operation: "MKDIR") // STATUS_OBJECT_PATH_NOT_FOUND
            }
        }
    }
}

func remoteParentDirectoryPaths(for remotePath: String) throws -> [String] {
    let components = SMBPath.splitSMBPathComponents(remotePath)
    guard components.count > 1 else { return [] }

    var current = ""
    var parentPaths: [String] = []
    parentPaths.reserveCapacity(components.count - 1)
    for component in components.dropLast() {
        current = try SMBPath.join(current, component)
        parentPaths.append(current)
    }
    return parentPaths
}

struct LocalBatchFile: Equatable {
    var name: String
    var url: URL
}

struct RemoteBatchFile: Equatable {
    var name: String
    var relativePath: String

    /// `relativePath` is joined with SMB separators, which POSIX does not split, so it is appended one component at a time.
    func localFile(under directory: URL) -> URL {
        SMBPath.splitSMBPathComponents(relativePath).reduce(directory) { $0.appendingPathComponent($1) }
    }
}

func localBatchGlobEntries(directory: String, include pattern: String, exclude: [String]) throws -> [LocalBatchFile] {
    let directoryURL = URL(fileURLWithPath: directory)
    return try FileManager.default.contentsOfDirectory(atPath: directory)
        .filter { smbGlobMatches(pattern, $0) }
        .filter { !recursiveEntryIsExcluded(name: $0, relativePath: $0, exclude: exclude) }
        .compactMap { name in
            let url = directoryURL.appendingPathComponent(name)
            guard try isLocalBatchUploadCandidate(url) else { return nil }
            try smbValidateLocalNameForUpload(url)
            return LocalBatchFile(name: name, url: url)
        }
        .sorted { $0.name < $1.name }
}

/// `mput` with or without `-r` sends only regular files. A symlink is skipped even when it points at a file, because the
/// target may be outside the directory being sent (issue 162, done/028); FIFOs, sockets and devices can block the read.
/// The resource values describe the link itself, not its target, so `isRegularFile` is false for every symlink
/// (measured on Darwin and Linux, 2026-12-05); `fileExists(atPath:)` follows the link and must not be used here.
func isLocalBatchUploadCandidate(_ url: URL) throws -> Bool {
    try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
}

/// Walks with the library's `smbLocalDirectoryChildren` and depth limit, so `mput -r` sends the files `put -r` sends
/// (issue 141). `--exclude` is matched as `put -r --exclude` matches it (`recursiveEntryIsExcluded`: the name or the
/// relative path, with `/` or `\` as the separator) and also prunes a directory. The pattern argument matches files only.
///
/// A directory that cannot be read (mode 000, or one macOS privacy protection guards, such as `~/.Trash` now that hidden
/// entries are walked) stops the batch before anything is sent, as it stops `put -r` without `--continue-on-error`. The
/// enumerator used before skipped it without a word, so the batch looked complete. `--exclude` leaves it out.
func localRecursiveBatchGlobEntries(directory: String, include pattern: String, exclude: [String]) throws -> [LocalBatchFile] {
    var files: [LocalBatchFile] = []
    try appendLocalRecursiveBatchGlobEntries(
        directory: URL(fileURLWithPath: directory).standardizedFileURL, relativePath: "", depth: 0,
        include: pattern, exclude: exclude, files: &files
    )
    return files.sorted { $0.name < $1.name }
}

private func appendLocalRecursiveBatchGlobEntries(
    directory: URL,
    relativePath: String,
    depth: Int,
    include pattern: String,
    exclude: [String],
    files: inout [LocalBatchFile]
) throws {
    try SMBPath.validateRecursionDepth(depth)
    let children: [SMBLocalDirectoryChild]
    do {
        children = try smbLocalDirectoryChildren(of: directory)
    } catch {
        throw SMBCLIFileFailure(path: directory.path, underlying: error)
    }
    for child in children {
        let childPath = relativePath.isEmpty ? child.name : relativePath + "\\" + child.name
        if recursiveEntryIsExcluded(name: child.name, relativePath: childPath, exclude: exclude) { continue }
        if child.isDirectory {
            try appendLocalRecursiveBatchGlobEntries(
                directory: child.url, relativePath: childPath, depth: depth + 1,
                include: pattern, exclude: exclude, files: &files
            )
            continue
        }
        guard try isLocalBatchUploadCandidate(child.url), smbGlobMatches(pattern, child.name) else {
            continue
        }
        files.append(LocalBatchFile(name: childPath, url: child.url.standardizedFileURL))
    }
}

/// The files `mget` downloads, and the reparse points it would have picked but skips (reported as skip actions).
struct RemoteBatchListing: Equatable {
    struct SkipAction: Equatable {
        var source: String
        var destination: String
    }

    var files: [RemoteBatchFile] = []
    var skippedReparsePoints: [RemoteBatchFile] = []

    /// Nothing matched: no file to download and no reparse point to report.
    var isEmpty: Bool { files.isEmpty && skippedReparsePoints.isEmpty }

    /// The skip lines mget prints, before its downloads, for the reparse points it picked.
    func reparseSkipActions(remoteRoot: String, localDirectory: String) throws -> [SkipAction] {
        try skippedReparsePoints.map {
            SkipAction(
                source: try SMBPath.join(remoteRoot, $0.relativePath),
                destination: $0.localFile(under: URL(fileURLWithPath: localDirectory)).path
            )
        }
    }
}

/// `mget` and `mget -r` walk with the same rules; without `recursive` the walk stops at the root directory.
func remoteBatchGlobEntries(
    session: SMBClientSession,
    rootPath: String,
    include pattern: String,
    exclude: [String],
    recursive: Bool
) async throws -> RemoteBatchListing {
    var listing = RemoteBatchListing()
    try await appendRemoteBatchGlobEntries(
        session: session, rootPath: rootPath, relativeDirectory: "", depth: 0,
        include: pattern, exclude: exclude, recursive: recursive, listing: &listing
    )
    listing.files.sort { $0.relativePath < $1.relativePath }
    listing.skippedReparsePoints.sort { $0.relativePath < $1.relativePath }
    return listing
}

private func appendRemoteBatchGlobEntries(
    session: SMBClientSession,
    rootPath: String,
    relativeDirectory: String,
    depth: Int,
    include pattern: String,
    exclude: [String],
    recursive: Bool,
    listing: inout RemoteBatchListing
) async throws {
    // The same walk rules as the library's `get -r` (`SMBDirectoryTransfer.download`): a depth limit, and reparse
    // points are neither entered nor downloaded, so a server that shows a link to a parent cannot make the walk endless
    // (issue 129). Unlike `get -r`, which reports every reparse point, mget reports only the ones it would have picked.
    try SMBPath.validateRecursionDepth(depth)
    let directoryPath = relativeDirectory.isEmpty ? rootPath : try SMBPath.join(rootPath, relativeDirectory)
    let entries = try await remoteDirectoryEntries(session: session, path: directoryPath)
    for entry in entries {
        try validateRemoteEntryName(entry.name, in: directoryPath)
        let relativePath = relativeDirectory.isEmpty ? entry.name : try SMBPath.join(relativeDirectory, entry.name)
        if recursiveEntryIsExcluded(name: entry.name, relativePath: relativePath, exclude: exclude) {
            continue
        }
        let picked = entry.isDirectory ? recursive : smbGlobMatches(pattern, entry.name)
        if entry.isReparsePoint {
            if picked {
                listing.skippedReparsePoints.append(RemoteBatchFile(name: entry.name, relativePath: relativePath))
            }
        } else if entry.isDirectory {
            if recursive {
                try await appendRemoteBatchGlobEntries(
                    session: session, rootPath: rootPath, relativeDirectory: relativePath, depth: depth + 1,
                    include: pattern, exclude: exclude, recursive: recursive, listing: &listing
                )
            }
        } else if picked {
            listing.files.append(RemoteBatchFile(name: entry.name, relativePath: relativePath))
        }
    }
}

/// Names the entry, the reason and its directory (issue 229). The name is the server's; the text output escapes its
/// controls line by line (issue 167).
func validateRemoteEntryName(_ name: String, in directory: String) throws {
    guard let problem = SMBPath.componentProblem(name) else { return }
    throw SMBCLIFileFailure(
        // The share root is "": name it as SMB does.
        path: directory.isEmpty ? "\\" : directory,
        underlying: SMBError.protocolError("invalid remote directory entry name \"\(name)\": it \(problem.reason)")
    )
}

/// A directory that holds names SMBee cannot decode ends the walk before anything is transferred, as `get -r` records
/// it: the left-out entries could match the pattern, and finishing as complete would hide them (issue 195 記録 9).
private func remoteDirectoryEntries(session: SMBClientSession, path: String) async throws -> [SMBDirectoryEntry] {
    try await session.list(path: path) { count in
        throw SMBCLIFileFailure(path: path, underlying: SMBCodecError.invalidValue(SMBUndecodableNames.leftOutMessage(count: count)))
    }
}

enum BatchActionKind: String, Encodable {
    case download
    case upload
    case skip
}

private struct BatchActionOutput: Encodable {
    let action: BatchActionKind
    let source: String
    let destination: String
}

private struct BatchSummaryOutput: Encodable {
    let command: String
    let action: String
    let count: Int
    let skipped: Int
    let dryRun: Bool
    // JSON 契約のフィールド (SMBCLIBatchTests が "ok": true を assert する)。Swift 側から名前で
    // 読まれないため、unused_declaration は synthesized encode(to:) の参照を数えず誤検出する。
    // swiftlint:disable:next unused_declaration
    let ok = true
}

/// `dryRun` marks a planned transfer in the text line (`would download …`); the JSON record already has `dryRun` in
/// the summary object and keeps its shape (issue 227).
func batchActionLine(kind: BatchActionKind, source: String, destination: String, json: Bool, dryRun: Bool = false) -> String {
    guard json else {
        return "\(dryRun ? "would " : "")\(kind.rawValue) \(source) -> \(destination)"
    }
    guard let data = try? JSONEncoder().encode(BatchActionOutput(action: kind, source: source, destination: destination)),
          let result = String(bytes: data, encoding: .utf8) else {
        return "{\"ok\":false,\"error\":\"failed to encode batch action\"}"
    }
    return result
}

func batchSummaryLine(command: String, action: String, count: Int, skipped: Int, dryRun: Bool, json: Bool) -> String {
    guard json else {
        if skipped == 0 {
            return "\(action): \(count)"
        }
        return "\(action): \(count), skipped: \(skipped)"
    }
    guard let data = try? JSONEncoder().encode(BatchSummaryOutput(command: command, action: action, count: count, skipped: skipped, dryRun: dryRun)),
          let result = String(bytes: data, encoding: .utf8) else {
        return "{\"ok\":false,\"error\":\"failed to encode batch summary\"}"
    }
    return result
}

private func writeBatchAction(kind: BatchActionKind, source: String, destination: String, json: Bool, dryRun: Bool = false, output: SMBCLIStandardError = .shared) {
    output.writeLine(batchActionLine(kind: kind, source: source, destination: destination, json: json, dryRun: dryRun))
}

private func writeBatchSummary(command: String, action: String, count: Int, skipped: Int, dryRun: Bool, json: Bool, output: SMBCLIStandardError = .shared) {
    output.writeLine(batchSummaryLine(command: command, action: action, count: count, skipped: skipped, dryRun: dryRun, json: json))
}
