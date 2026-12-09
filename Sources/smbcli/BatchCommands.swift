import ArgumentParser
import Foundation
import SMBee
#if os(Linux)
import Glibc
#else
import Darwin
#endif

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
        discussion: "Quote glob patterns so the shell does not expand them."
    )

    @Argument(help: "smb://user@host[:445]/share/directory")
    var remoteDirectory: String

    @Argument(help: "File glob pattern, for example '*.log'")
    var pattern: String

    @Argument(help: "Existing local destination directory")
    var localDirectory: String

    @Option(name: .long, help: "Exclude files matching this glob. Repeatable.")
    var exclude: [String] = []

    @Flag(help: "Print planned transfers without downloading")
    var dryRun = false

    @Flag(help: "Output newline-delimited JSON actions and a final summary")
    var json = false

    @Flag(help: "Skip files whose local destination already exists")
    var noOverwrite = false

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
        debug.apply()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: localDirectory, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ValidationError("Local destination directory does not exist: \(localDirectory)")
        }

        let (endpoint, credential) = try makeReadEndpointAndCredential(url: remoteDirectory, auth: auth)
        try await transport.withOperationDeadline {
            let session = try await SMBClient.connect(host: endpoint.host, port: endpoint.port, share: endpoint.share, credential: credential, timeout: transport.duration)
            try await withBatchSession(session) {
                let files: [RemoteBatchFile]
                if recursive {
                    files = try await remoteRecursiveBatchGlobEntries(session: session, rootPath: endpoint.path, include: pattern, exclude: exclude)
                } else {
                    let entries = try await remoteDirectoryEntries(session: session, path: endpoint.path)
                    for entry in entries { try validateRemoteEntryName(entry.name) }
                    files = batchGlobEntries(entries, include: pattern, exclude: exclude).map {
                        RemoteBatchFile(name: $0.name, relativePath: $0.name)
                    }
                }
                if files.isEmpty {
                    writeStandardError("Warning: no files matched \(pattern)\n")
                    return
                }

                try await download(files: files, endpoint: endpoint, credential: credential, session: session)
            }
        }
    }

    private func download(files: [RemoteBatchFile], endpoint: SMBURLParser.ReadURL, credential: SMBCredential, session: SMBClientSession) async throws {
        var transferred = 0
        var skipped = 0
        for file in files {
            let remotePath = try SMBPath.join(endpoint.path, file.relativePath)
            let localFile = file.localFile(under: URL(fileURLWithPath: localDirectory))
            if noOverwrite, FileManager.default.fileExists(atPath: localFile.path) {
                skipped += 1
                writeBatchAction(
                    kind: .skip,
                    source: remotePath,
                    destination: localFile.path,
                    json: json
                )
                continue
            }
            if dryRun {
                writeBatchAction(
                    kind: .download,
                    source: remotePath,
                    destination: localFile.path,
                    json: json,
                    dryRun: true
                )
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
                writeStandardError("\(file.relativePath)\n")
            }
            try await withBatchFileContext(path: remotePath) {
                try await session.download(path: remotePath, localFile: localFile, overwrite: !noOverwrite, onProgress: onProgress)
            }
            progressWriter?.finish()
            transferred += 1
            writeBatchAction(kind: .download, source: remotePath, destination: localFile.path, json: json)
        }
        let count = dryRun ? files.count - skipped : transferred
        writeBatchSummary(command: "mget", action: dryRun ? "planned" : "downloaded", count: count, skipped: skipped, dryRun: dryRun, json: json)
    }
}

struct MPut: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mput",
        abstract: "Upload files matching a glob from one local directory",
        discussion: "Quote glob patterns so the shell does not expand them."
    )

    @Argument(help: "Local source directory")
    var localDirectory: String

    @Argument(help: "File glob pattern, for example '*.log'")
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

    @Flag(help: "Skip files whose remote destination already exists")
    var noOverwrite = false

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
            writeStandardError("Warning: no files matched \(pattern)\n")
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
            if noOverwrite, dryRun || atomic.atomicReplace, try await withBatchFileContext(path: remotePath, {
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
                writeStandardError("\(file.name)\n")
            }
            let uploaded = try await withBatchFileContext(path: remotePath) {
                try await uploadUnlessNameIsTaken(noOverwrite: noOverwrite) {
                    try await session.upload(
                        path: remotePath, fileURL: file.url, overwrite: !noOverwrite, atomicReplace: atomic.atomicReplace, onProgress: onProgress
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

/// `mput --no-overwrite` asks the server whether the name is taken instead of matching a listing: the server decides
/// whether names that differ only in case are the same file, and a directory with the name blocks the upload too
/// (issue 140). "Not found" means free, and a sharing violation means another client has the name open. Any other failure
/// (Ctrl-C, a lost connection, access denied, which can also come from the parent) stops the batch instead of being read
/// as free (issue 173).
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

/// With `--no-overwrite` the upload creates the file with FILE_CREATE, which fails when the name is taken (also by another
/// client after `remoteNameIsTaken` said it was free): a name collision for a file, and on Samba 4.19
/// STATUS_FILE_IS_A_DIRECTORY for a directory (measured 2026-12-09, smb302-encrypted-required). Both count as a skip, as
/// a name collision does in `SMBClient.uploadDirectory(skipExisting:)`. Returns false for that skip.
func uploadUnlessNameIsTaken(noOverwrite: Bool, _ upload: () async throws -> Void) async throws -> Bool {
    do {
        try await upload()
        return true
    } catch SMBError.nameCollision where noOverwrite {
        return false
    } catch SMBError.fileIsADirectory where noOverwrite {
        return false
    }
}

/// Makes the parent directories of remote paths on one session, and asks the server about each ancestor only once per run
/// (issue 203). A name collision is not read as "the directory exists": a plain file with that name collides too, so the
/// ancestor is stat'ed once and a file stops the run (issue 195, record 7) with the status the server gives a path through
/// a file. Measured on Samba (2026-12-09): a CREATE of `file\\child` answers STATUS_OBJECT_PATH_NOT_FOUND, so the exit code
/// stays the one the upload's own CREATE gave before this check.
///
/// An ancestor that exists costs the failed MKDIR and a stat (CREATE, QUERY_INFO, CLOSE; a directory's stat sends a second
/// CREATE) once per run, where each file used to cost one failed MKDIR per ancestor. A batch of a few files into a deep
/// existing tree therefore sends more than before; the check is what tells a directory from a file.
final class RemoteParentDirectoryMaker {
    private let session: SMBClientSession
    private let namesFailedDirectory: Bool
    private var confirmed: Set<String> = []

    /// `namesFailedDirectory` wraps a failure in `SMBCLIFileFailure` named by the directory, for batches that report which
    /// path failed (issue 222).
    init(session: SMBClientSession, namesFailedDirectory: Bool) {
        self.session = session
        self.namesFailedDirectory = namesFailedDirectory
    }

    func makeParents(of remotePath: String) async throws {
        for path in try remoteParentDirectoryPaths(for: remotePath) where !confirmed.contains(path) {
            if namesFailedDirectory {
                try await withBatchFileContext(path: path) { try await makeOrConfirmDirectory(path) }
            } else {
                try await makeOrConfirmDirectory(path)
            }
            confirmed.insert(path)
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

func globMatches(_ pattern: String, _ name: String) -> Bool {
    fnmatch(pattern, name, 0) == 0
}

func isExcludedByGlob(_ name: String, exclude patterns: [String]) -> Bool {
    patterns.contains { globMatches($0, name) }
}

func batchGlobEntries(_ entries: [SMBDirectoryEntry], include pattern: String, exclude: [String]) -> [SMBDirectoryEntry] {
    entries
        .filter { !$0.isDirectory }
        .filter { globMatches(pattern, $0.name) }
        .filter { !isExcludedByGlob($0.name, exclude: exclude) }
        .sorted { $0.name < $1.name }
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
        .filter { globMatches(pattern, $0) }
        .filter { !isExcludedByGlob($0, exclude: exclude) }
        .compactMap { name in
            let url = directoryURL.appendingPathComponent(name)
            return try isLocalBatchUploadCandidate(url) ? LocalBatchFile(name: name, url: url) : nil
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
        guard try isLocalBatchUploadCandidate(child.url), globMatches(pattern, child.name) else {
            continue
        }
        files.append(LocalBatchFile(name: childPath, url: child.url.standardizedFileURL))
    }
}

private func remoteRecursiveBatchGlobEntries(
    session: SMBClientSession,
    rootPath: String,
    include pattern: String,
    exclude: [String]
) async throws -> [RemoteBatchFile] {
    var files: [RemoteBatchFile] = []
    try await appendRemoteRecursiveBatchGlobEntries(
        session: session, rootPath: rootPath, relativeDirectory: "",
        include: pattern, exclude: exclude, files: &files
    )
    return files.sorted { $0.relativePath < $1.relativePath }
}

private func appendRemoteRecursiveBatchGlobEntries(
    session: SMBClientSession,
    rootPath: String,
    relativeDirectory: String,
    include pattern: String,
    exclude: [String],
    files: inout [RemoteBatchFile]
) async throws {
    let directoryPath = relativeDirectory.isEmpty ? rootPath : try SMBPath.join(rootPath, relativeDirectory)
    let entries = try await remoteDirectoryEntries(session: session, path: directoryPath)
    for entry in entries {
        try validateRemoteEntryName(entry.name)
        let relativePath = relativeDirectory.isEmpty ? entry.name : try SMBPath.join(relativeDirectory, entry.name)
        if entry.isDirectory {
            try await appendRemoteRecursiveBatchGlobEntries(
                session: session, rootPath: rootPath, relativeDirectory: relativePath,
                include: pattern, exclude: exclude, files: &files
            )
        } else if globMatches(pattern, entry.name),
                  !isExcludedByGlob(entry.name, exclude: exclude),
                  !isExcludedByGlob(relativePath, exclude: exclude) {
            files.append(RemoteBatchFile(name: entry.name, relativePath: relativePath))
        }
    }
}

func validateRemoteEntryName(_ name: String) throws {
    do {
        try SMBPath.validateDirectoryEntryName(name)
    } catch {
        throw SMBError.protocolError("invalid remote directory entry name")
    }
}

private func appendRemoteRecursiveBatchGlobEntries(
    endpoint: SMBURLParser.ReadURL,
    credential: SMBCredential,
    relativeDirectory: String,
    include pattern: String,
    exclude: [String],
    timeout: Duration?,
    files: inout [RemoteBatchFile]
) async throws {
    let directoryPath = relativeDirectory.isEmpty ? endpoint.path : try SMBPath.join(endpoint.path, relativeDirectory)
    let entries = try await remoteDirectoryEntries(endpoint: endpoint, credential: credential, path: directoryPath, timeout: timeout)
    for entry in entries {
        let relativePath = relativeDirectory.isEmpty ? entry.name : try SMBPath.join(relativeDirectory, entry.name)
        if entry.isDirectory {
            try await appendRemoteRecursiveBatchGlobEntries(
                endpoint: endpoint,
                credential: credential,
                relativeDirectory: relativePath,
                include: pattern,
                exclude: exclude,
                timeout: timeout,
                files: &files
            )
            continue
        }
        guard globMatches(pattern, entry.name),
              !isExcludedByGlob(entry.name, exclude: exclude),
              !isExcludedByGlob(relativePath, exclude: exclude)
        else {
            continue
        }
        files.append(RemoteBatchFile(name: entry.name, relativePath: relativePath))
    }
}

private func remoteDirectoryEntries(
    endpoint: SMBURLParser.ReadURL,
    credential: SMBCredential,
    path: String? = nil,
    timeout: Duration?
) async throws -> [SMBDirectoryEntry] {
    let collector = DirectoryEntryCollector()
    try await SMBee.withDirectoryStream(
        host: endpoint.host,
        port: endpoint.port,
        credential: credential,
        share: endpoint.share,
        path: path ?? endpoint.path,
        timeout: timeout
    ) { entry in
        collector.append(entry)
    }
    return collector.entries
}

private func remoteDirectoryEntries(session: SMBClientSession, path: String) async throws -> [SMBDirectoryEntry] {
    let collector = DirectoryEntryCollector()
    try await session.withDirectoryStream(path: path) { entry in
        collector.append(entry)
    }
    return collector.entries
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

private func writeBatchAction(kind: BatchActionKind, source: String, destination: String, json: Bool, dryRun: Bool = false) {
    print(batchActionLine(kind: kind, source: source, destination: destination, json: json, dryRun: dryRun))
}

private func writeBatchSummary(command: String, action: String, count: Int, skipped: Int, dryRun: Bool, json: Bool) {
    print(batchSummaryLine(command: command, action: action, count: count, skipped: skipped, dryRun: dryRun, json: json))
}
