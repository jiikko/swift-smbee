import ArgumentParser
import Foundation
import SMBee

// `verifyTransfer` and `verifyRemoteCopyPair` each switch over the mode (no `default`, so a new mode stops the compile).
// A per-endpoint fingerprint on the mode would merge them, but it changes which error comes first on a size mismatch
// (download stats the remote first, upload the local file) and must not run the two hashes in parallel (one more
// connection). Keep the two contracts distinct (issue 147).
enum TransferVerifyMode: String, ExpressibleByArgument {
    case none
    case size
    case hash
}

/// `--verify` found the two copies different, or could not read the local one (issue 224). A failed transfer, not an argument
/// mistake: `cliErrorOutcome` gives it exit 1 (other), and the JSON category stays `other` (docs/smbcli-json.md lists them).
struct SMBCLIVerificationFailure: Error, CustomStringConvertible {
    let path: String
    let reason: String

    var description: String {
        "\(path): \(reason)"
    }
}

/// Checks each file of a recursive transfer. Without `--continue-on-error` the first failure ends the command; with it every
/// file is checked and the failures end as `recursiveOperationIncomplete` (one line per path, exit 1), like a failed transfer
/// under that flag. An error that is not a verification failure (the connection, a local file that cannot be opened) still
/// ends the command at once.
func verifyEach<Item>(
    _ items: some Sequence<Item>,
    continueOnError: Bool,
    _ check: (Item) async throws -> Void
) async throws {
    var failures: [SMBRecursiveFailure] = []
    for item in items {
        do {
            try await check(item)
        } catch let failure as SMBCLIVerificationFailure where continueOnError {
            failures.append(SMBRecursiveFailure(path: failure.path, message: failure.reason))
        }
    }
    if !failures.isEmpty {
        throw SMBError.recursiveOperationIncomplete(failures: failures)
    }
}

private func verifyDownloadedSize(path: String, reader: RemoteVerifyReader, localFile: URL) async throws {
    let stat = try await reader.stat(path)
    let localSize = try localFileSize(localFile)
    guard stat.size == localSize else {
        throw SMBCLIVerificationFailure(path: path, reason: "size verification failed: remote=\(stat.size) local=\(localSize)")
    }
}

private func verifyUploadedSize(path: String, reader: RemoteVerifyReader, localFile: URL) async throws {
    let localSize = try localFileSize(localFile)
    let stat = try await reader.stat(path)
    guard stat.size == localSize else {
        throw SMBCLIVerificationFailure(path: path, reason: "size verification failed: local=\(localSize) remote=\(stat.size)")
    }
}

/// Compare SHA-256 of the local file with a full read-back of the remote file.
private func verifyLocalRemoteHash(path: String, reader: RemoteVerifyReader, localFile: URL) async throws {
    let localHash = try SMBTransferVerification.localSHA256Hex(fileURL: localFile)
    let remoteHash = try await reader.sha256Hex(path)
    guard localHash == remoteHash else {
        throw SMBCLIVerificationFailure(path: path, reason: "hash verification failed: local=\(localHash) remote=\(remoteHash)")
    }
}

/// Single local⇄remote file verification dispatched by mode. `.none` is a no-op.
func verifyTransfer(
    mode: TransferVerifyMode,
    download: Bool,
    path: String,
    reader: RemoteVerifyReader,
    localFile: URL
) async throws {
    switch mode {
    case .none:
        return
    case .size:
        if download {
            try await verifyDownloadedSize(path: path, reader: reader, localFile: localFile)
        } else {
            try await verifyUploadedSize(path: path, reader: reader, localFile: localFile)
        }
    case .hash:
        try await verifyLocalRemoteHash(path: path, reader: reader, localFile: localFile)
    }
}

private func localFileSize(_ url: URL) throws -> UInt64 {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    guard let size = smbFileSizeValue(from: attributes) else {
        throw SMBCLIVerificationFailure(path: url.path, reason: "local file size unavailable")
    }
    return size
}

final class RecursiveTransferVerifier: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SMBRecursiveAction] = []

    // Test observation at construction, not in the per-file callback: a command must not retain a traversal
    // when verification is disabled. The observer is scoped to the command's task.
    @TaskLocal static var didCreate: (@Sendable () -> Void)?

    // Without a verification pass, retaining every file's paths until the traversal ends serves no purpose.
    static func make(mode: TransferVerifyMode) -> RecursiveTransferVerifier? {
        guard mode != .none else { return nil }
        return RecursiveTransferVerifier()
    }

    private init() {
        Self.didCreate?()
    }

    var actions: [SMBRecursiveAction] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func record(_ action: SMBRecursiveAction) {
        switch action.kind {
        case .download, .upload, .copy:
            lock.lock()
            storage.append(action)
            lock.unlock()
        case .delete, .mkdir, .skip:
            break
        }
    }
}

func verifyRecursiveDownloads(
    mode: TransferVerifyMode,
    continueOnError: Bool,
    actions: [SMBRecursiveAction],
    endpoint: SMBURLParser.ReadURL,
    credential: SMBCredential,
    localDirectory: URL,
    transport: TransportOptions
) async throws {
    let downloads = actions.lazy.filter { $0.kind == .download }
    guard !downloads.isEmpty else { return }
    try await withRemoteVerifySession(endpoint: endpoint, credential: credential, transport: transport) { reader in
        try await verifyEach(downloads, continueOnError: continueOnError) { action in
            let pair = try verifiedPair(of: action, remoteRoot: endpoint.path, localDirectory: localDirectory)
            try await verifyTransfer(mode: mode, download: true, path: pair.remotePath, reader: reader, localFile: pair.localFile)
        }
    }
}

func verifyRecursiveUploads(
    mode: TransferVerifyMode,
    continueOnError: Bool,
    actions: [SMBRecursiveAction],
    endpoint: SMBURLParser.ReadURL,
    credential: SMBCredential,
    localDirectory: URL,
    transport: TransportOptions
) async throws {
    let uploads = actions.lazy.filter { $0.kind == .upload }
    guard !uploads.isEmpty else { return }
    try await withRemoteVerifySession(endpoint: endpoint, credential: credential, transport: transport) { reader in
        try await verifyEach(uploads, continueOnError: continueOnError) { action in
            let pair = try verifiedPair(of: action, remoteRoot: endpoint.path, localDirectory: localDirectory)
            try await verifyTransfer(mode: mode, download: false, path: pair.remotePath, reader: reader, localFile: pair.localFile)
        }
    }
}

/// The source and the destination are on the same share (`sameShareEndpoints`), so one reader reads both.
func verifyRemoteCopyPair(
    mode: TransferVerifyMode,
    sourcePath: String,
    destinationPath: String,
    reader: RemoteVerifyReader
) async throws {
    switch mode {
    case .none:
        return
    case .size:
        let sourceStat = try await reader.stat(sourcePath)
        let destinationStat = try await reader.stat(destinationPath)
        guard sourceStat.size == destinationStat.size else {
            throw SMBCLIVerificationFailure(
                path: destinationPath,
                reason: "size verification failed: source=\(sourceStat.size) destination=\(destinationStat.size)"
            )
        }
    case .hash:
        let sourceHash = try await reader.sha256Hex(sourcePath)
        let destinationHash = try await reader.sha256Hex(destinationPath)
        guard sourceHash == destinationHash else {
            throw SMBCLIVerificationFailure(
                path: destinationPath,
                reason: "hash verification failed: source=\(sourceHash) destination=\(destinationHash)"
            )
        }
    }
}

func verifyRecursiveCopies(
    mode: TransferVerifyMode,
    continueOnError: Bool,
    actions: [SMBRecursiveAction],
    source: SMBURLParser.ReadURL,
    destination: SMBURLParser.ReadURL,
    credential: SMBCredential,
    transport: TransportOptions
) async throws {
    let copies = actions.lazy.filter { $0.kind == .copy }
    guard !copies.isEmpty else { return }
    try await withRemoteVerifySession(endpoint: source, credential: credential, transport: transport) { reader in
        try await verifyEach(copies, continueOnError: continueOnError) { action in
            let relativePath = try verifiedRelativePath(of: action)
            try await verifyRemoteCopyPair(
                mode: mode,
                sourcePath: try SMBPath.join(source.path, relativePath),
                destinationPath: try SMBPath.join(destination.path, relativePath),
                reader: reader
            )
        }
    }
}

/// Both files a verification compares come from the action's `relativePath` and the two roots, never from
/// `action.path`: a path built from two different values could name two unrelated files whose contents happen to match.
private func verifiedPair(
    of action: SMBRecursiveAction,
    remoteRoot: String,
    localDirectory: URL
) throws -> (remotePath: String, localFile: URL) {
    let relativePath = try verifiedRelativePath(of: action)
    let localFile = localDirectory.appendingPathComponent(SMBPath.replacingSMBPathSeparators(relativePath, with: "/"))
    return (try SMBPath.join(remoteRoot, relativePath), localFile.standardizedFileURL)
}

/// The paths are joined onto the operation's roots, so they must stay under them: at least one component, none of
/// them empty, `.` or `..`.
func verifiedRelativePath(of action: SMBRecursiveAction) throws -> String {
    let components = SMBPath.splitSMBPathComponents(action.relativePath)
    guard !components.isEmpty,
          components.allSatisfy({ (try? SMBPath.validateDirectoryEntryName($0)) != nil }) else {
        throw ValidationError("recursive action path is outside the operation root: \(action.path)")
    }
    return components.joined(separator: "\\")
}
