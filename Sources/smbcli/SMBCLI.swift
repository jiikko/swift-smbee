import ArgumentParser
import Foundation
import SMBee
struct SMBCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "smbcli",
        abstract: "🐝 SMBee command-line client",
        version: SMBee.version,
        subcommands: [
            Probe.self, Ping.self, Shares.self, List.self, Stat.self, Readlink.self, ACL.self, DiskFree.self, Cat.self, Get.self,
            MGet.self, MakeDirectory.self, Put.self, MPut.self, Copy.self, Move.self, Remove.self, Watch.self, Dfs.self,
            SetACL.self, Sparse.self, ByteRangeLock.self
        ]
    )
}

@main
enum SMBCLIMain {
    // @main の entry point。呼び出し元はランタイムなので unused_declaration は誤検出する。
    // swiftlint:disable:next unused_declaration
    static func main() async {
        let command: SMBCLIParsedCommand
        do {
            command = SMBCLIParsedCommand(try await SMBCLI.asyncParseAsRoot())
        } catch {
            exit(with: error, jsonOutput: smbcliJSONOutputRequested(), showsUsage: true)
        }
        let interruption = SMBCLIInterruption(jsonOutput: command.jsonOutput)
        let failure: Error?
        do {
            // The command runs in a Task (SMBCLIInterruption.run), which inherits this handler with the other
            // task-local values, so every session the command builds reports to it.
            try await SMBee.withWarningHandler(reportWarning) {
                try await interruption.run { try await command.run() }
            }
            failure = nil
        } catch {
            failure = error
        }
        if interruption.wasInterrupted {
            interruption.waitForNotice()
            // Whatever the cancelled operation threw (CancellationError, a connection error from the closed transport),
            // or a command that returned anyway with a result the cancellation cut short, the cause is the Ctrl-C.
            if command.stopsOnInterrupt {
                Foundation.exit(SMBCLIExitCode.success)
            }
            exit(with: SMBCLIInterrupted(), jsonOutput: command.jsonOutput, showsUsage: false)
        }
        if let failure {
            exit(with: failure, jsonOutput: command.jsonOutput, showsUsage: false)
        }
    }

    private static func exit(with error: Error, jsonOutput: Bool, showsUsage: Bool) -> Never {
        // `--help` and `--version` end through here as ArgumentParser's clean exit.
        if SMBCLI.exitCode(for: error).isSuccess {
            SMBCLI.exit(withError: error)
        }
        let report = cliFailureReport(error, jsonOutput: jsonOutput, showsUsage: showsUsage)
        // One write: a warning from another thread must not land between the text and its newline.
        writeStandardError(report.standardError)
        if error is SMBCLIInterrupted {
            // `smbcliTerminateByInterrupt` does not flush; `nil` avoids the global `stdout`, which is not Sendable on Linux.
            fflush(nil)
            smbcliTerminateByInterrupt()
        }
        Foundation.exit(report.code)
    }

    /// A plain line, like the other warnings on stderr, also under `--json` (docs/smbcli-json.md keeps diagnostics on
    /// stderr; the JSON error object stays on a line of its own).
    static func reportWarning(_ warning: SMBWarning) {
        writeStandardErrorLine("Warning: \(warning.message)")
    }

}

/// What `smbcli` writes to stderr for a failure, and the exit status. `main` writes it and exits; this does not, so the
/// tests can call it (issue 221).
///
/// `showsUsage` is for an error from parsing the command line: the text is ArgumentParser's message with the usage of
/// the command. An error thrown from `run()` gets no usage, a `ValidationError` included (a `--verify` mismatch is not
/// an argument mistake), and `fullMessage(for:)` would print the root command's usage for it.
func cliFailureReport(_ error: Error, jsonOutput: Bool, showsUsage: Bool) -> (standardError: String, code: Int32) {
    let code = cliErrorOutcome(error).code
    if jsonOutput {
        return (((try? errorJSONString(error)) ?? "{\"ok\":false,\"error\":\"failed to encode error\"}") + "\n", code)
    }
    if showsUsage, SMBCLI.exitCode(for: error) == .validationFailure {
        let message = SMBCLI.fullMessage(for: error)
        return (message.hasSuffix("\n") ? message : message + "\n", code)
    }
    return (cliErrorText(error), code)
}

/// The text `smbcli` writes to stderr for a failure when `--json` is not given and no usage is shown.
/// Each line goes through `terminalSafeLine`, so a line break inside a server-chosen path cannot start a line of its own.
func cliErrorText(_ error: Error) -> String {
    "Error: " + cliErrorLines(error).map(SMBCLIOutput.terminalSafeLine).joined(separator: "\n") + "\n"
}

/// A `validate()` failure reaches `main` wrapped by ArgumentParser, whose description is the
/// `CommandError(commandStack: …, parserError: …)` dump rather than the message (issue 156).
func cliErrorMessage(_ error: Error) -> String {
    cliErrorLines(error).joined(separator: "\n")
}

/// The items a recursive operation failed on, for the JSON `failures` key (issue 229): a consumer reads them without
/// parsing the `error` text.
private func recursiveFailures(in error: Error) -> [SMBRecursiveFailure]? {
    if case let SMBError.recursiveOperationIncomplete(failures) = SMBCLIFileFailure.unwrapped(error) {
        return failures
    }
    return nil
}

/// SMBee's own errors print their sentence. A local file error keeps `message`: its description is not the same on
/// Darwin and Linux (issue 190).
private func cliFailureLines(_ failure: SMBRecursiveFailure) -> [String] {
    if let error = failure.error {
        return cliErrorLines(error)
    }
    if let underlying = failure.underlying, underlying is SMBTransportError || underlying is SMBCodecError {
        return cliErrorLines(underlying)
    }
    return [failure.message]
}

/// The lines of the message as the message structures them; a line can itself hold a line break a server chose.
private func cliErrorLines(_ error: Error) -> [String] {
    if let failure = error as? SMBCLIFileFailure {
        return prefixingFirstLine(cliErrorLines(failure.underlying), with: "\(failure.path): ")
    }
    if case let SMBError.recursiveOperationIncomplete(failures) = error {
        // One line per path, in the text and in the JSON `error` (the library's description gives only the count).
        // `message` is `String(describing:)` of the error, which stays the case dump (issue 222).
        let lines = failures.flatMap { failure in
            prefixingFirstLine(cliFailureLines(failure), with: "\(failure.path): ")
        }
        return ["recursive operation incomplete"] + lines
    }
    guard SMBCLI.exitCode(for: error) == .validationFailure else {
        return [(error as? LocalizedError)?.errorDescription ?? String(describing: error)]
    }
    return [SMBCLI.message(for: error)]
}

private func prefixingFirstLine(_ lines: [String], with prefix: String) -> [String] {
    guard let first = lines.first else { return [prefix] }
    return [prefix + first] + lines.dropFirst()
}

/// `smbcli probe smb://host[:445]` — NEGOTIATE して交渉結果
/// (dialect / signing / encryption) を表示する。最初のマイルストーン。
struct Probe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Negotiate with an SMB server and print the negotiated dialect/signing/encryption"
    )

    @Argument(help: "smb://host[:445]")
    var url: String

    @Flag(help: "Print JSON output")
    var json = false

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    func run() async throws {
        debug.apply()
        let endpoint = try SMBURLParser.parseServerURL(url)
        let result = try await transport.withOperationDeadline {
            try await SMBProbe.probe(
                host: endpoint.host,
                port: endpoint.port,
                makeTransport: { POSIXSocketTransport(timeout: transport.duration) }
            )
        }
        if json {
            printJSON(try SMBCLIOutput.jsonString(for: result))
            return
        }
        printLine("dialect: \(formatHex(result.dialect, width: 4))")
        printLine("signingRequired: \(result.signingRequired)")
        printLine("signing: \(formatOptionalHex(result.signingAlgorithm, width: 4))")
        printLine("cipher: \(formatOptionalHex(result.cipher, width: 4))")
        printLine("preauthHash: \(formatOptionalHex(result.preauthHashAlgorithm, width: 4))")
        printLine("serverGuid: \(result.serverGuid.uuidString)")
        printLine("maxTransactSize: \(result.maxTransactSize)")
        printLine("maxReadSize: \(result.maxReadSize)")
        printLine("maxWriteSize: \(result.maxWriteSize)")
    }

    private func formatOptionalHex(_ value: UInt16?, width: Int) -> String {
        guard let value else { return "none" }
        return formatHex(value, width: width)
    }

    private func formatHex<T: FixedWidthInteger>(_ value: T, width: Int) -> String {
        "0x" + String(format: "%0\(width)x", Int(value))
    }
}

struct List: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ls", abstract: "List an SMB directory")

    @Argument(help: "smb://user@host[:445]/share/path")
    var url: String

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    @Flag(help: "Print JSON output")
    var json = false

    func run() async throws {
        debug.apply()
        let (endpoint, credential) = try makeReadEndpointAndCredential(url: url, auth: auth)
        let collector = DirectoryEntryCollector()
        try await transport.withOperationDeadline {
            try await SMBee.withDirectoryStream(
                host: endpoint.host,
                port: endpoint.port,
                credential: credential,
                share: endpoint.share,
                path: endpoint.path,
                timeout: transport.duration
            ) { entry in
                if json {
                    collector.append(entry)
                    return
                }
                let kind = entry.isDirectory ? "d" : "-"
                printLine("\(kind) \(entry.fileSize) \(entry.name)")
            }
        }
        if json {
            printJSON(try SMBCLIOutput.jsonString(for: collector.entries))
        }
    }
}

struct Ping: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ping", abstract: "Send an authenticated SMB2 ECHO")

    @Argument(help: "smb://user@host[:445]/share")
    var url: String

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    func run() async throws {
        debug.apply()
        let (endpoint, credential) = try makeEndpointAndCredential(url: url, auth: auth)
        try await transport.withOperationDeadline {
            try await SMBee.echo(
                host: endpoint.host,
                port: endpoint.port,
                credential: credential,
                share: endpoint.share,
                timeout: transport.duration
            )
        }
        printLine("ok")
    }
}

final class DirectoryEntryCollector: @unchecked Sendable {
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

struct Watch: AsyncParsableCommand, SMBCLIStopsOnInterrupt {
    static let configuration = CommandConfiguration(commandName: "watch", abstract: "Watch an SMB directory for changes")

    @Argument(help: "smb://user@host[:445]/share/path")
    var url: String

    @Flag(help: "Watch the full subtree")
    var recursive = false

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    @Flag(help: "Print newline-delimited JSON events")
    var json = false

    @Flag(help: "Reconnect and resubscribe if the connection drops (emits an overflow after each reconnect). A failed reconnect is tried again after 2s, 4s, 8s and 16s; a rejected logon or share ends the watch at once")
    var reconnect = false

    func run() async throws {
        debug.apply()
        let (endpoint, credential) = try makeReadEndpointAndCredential(url: url, auth: auth)
        let json = json
        let recursive = recursive
        if !json {
            // Before connecting: the one-shot watch connects inside SMBee.withChangeNotifications.
            writeWaitingNotice("Watching \(noticePath(share: endpoint.share, path: endpoint.path)) for changes; Ctrl-C stops.")
        }
        let emit: @Sendable (SMBChangeNotifyEvent) throws -> Void = { event in
            if json {
                printJSON(try SMBCLIOutput.jsonString(for: event))
            } else {
                switch event {
                case .overflow:
                    printLine("overflow: rescan needed")
                case .changes(let changes):
                    for change in changes {
                        printLine("\(formatChangeAction(change.action)) \(change.name)")
                    }
                }
            }
            // stdout is fully buffered when redirected to a file/pipe (e.g. `watch --json > out.jsonl`),
            // so streamed events would not surface until the process exits. Flush after each event.
            // fflush(nil) flushes all open output streams and avoids referencing the mutable global
            // `stdout` (which is not Sendable under Swift 6 strict concurrency on Linux/Glibc).
            fflush(nil)
        }
        let task = Task {
            try await transport.withOperationDeadline {
                guard reconnect else {
                    try await SMBee.withChangeNotifications(
                        host: endpoint.host,
                        port: endpoint.port,
                        credential: credential,
                        share: endpoint.share,
                        path: endpoint.path,
                        watchTree: recursive,
                        timeout: transport.duration
                    ) { event in try emit(event) }
                    return
                }
                // Reconnect/resubscribe requires the persistent session that carries the
                // connection parameters; the one-shot facade cannot rebuild a dropped link.
                let session = try await SMBee.connect(
                    host: endpoint.host,
                    port: endpoint.port,
                    credential: credential,
                    share: endpoint.share,
                    timeout: transport.duration
                )
                do {
                    try await session.withChangeNotifications(
                        path: endpoint.path,
                        watchTree: recursive,
                        autoReconnect: true
                    ) { event in try emit(event) }
                    await session.close()
                } catch {
                    await session.close()
                    throw error
                }
            }
        }
        defer { task.cancel() }
        // Ctrl-C cancels the command's task (`SMBCLIInterruption`); stopping is how `watch` ends, so it exits 0
        // (`SMBCLIStopsOnInterrupt`) whatever the cancelled task throws.
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func formatChangeAction(_ action: SMBFileChangeAction) -> String {
        switch action {
        case .added: return "added"
        case .removed: return "removed"
        case .modified: return "modified"
        case .renamedOldName: return "renamed-old"
        case .renamedNewName: return "renamed-new"
        case .other(let raw): return "other(\(raw))"
        }
    }
}

struct Shares: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "shares", abstract: "List SMB shares on a server")

    @Argument(help: "smb://user@host[:445]")
    var url: String

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    @Flag(help: "Print JSON output")
    var json = false

    func run() async throws {
        debug.apply()
        let (endpoint, credential) = try makeServerEndpointAndCredential(url: url, auth: auth)
        let shares = try await transport.withOperationDeadline {
            try await SMBee.listShares(
                host: endpoint.host,
                port: endpoint.port,
                credential: credential,
                timeout: transport.duration
            )
        }
        if json {
            printJSON(try SMBCLIOutput.jsonString(for: shares))
            return
        }
        for share in shares {
            printLine(share.name)
        }
    }
}

struct Dfs: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "dfs", abstract: "Resolve DFS referral targets")

    @Argument(help: "smb://user@host[:445]/dfsroot/link")
    var url: String

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    @Flag(help: "Print JSON output")
    var json = false

    func run() async throws {
        debug.apply()
        let (endpoint, credential) = try makeReadEndpointAndCredential(url: url, auth: auth)
        let dfsPath = makeDfsPath(endpoint)
        let result = try await transport.withOperationDeadline {
            try await SMBee.dfsReferral(
                host: endpoint.host,
                port: endpoint.port,
                credential: credential,
                path: dfsPath,
                timeout: transport.duration
            )
        }
        if json {
            printJSON(try SMBCLIOutput.jsonString(for: result))
            return
        }
        printLine("pathConsumed: \(result.pathConsumed)")
        printLine("headerFlags: \(SMBCLIOutput.hex(result.headerFlags, width: 8))")
        for referral in result.referrals {
            let target = referral.networkAddress ?? "(no network address)"
            printLine("\(target) ttl=\(referral.timeToLive) serverType=\(referral.serverType) flags=\(SMBCLIOutput.hex(referral.flags, width: 4))")
        }
    }

    private func makeDfsPath(_ endpoint: SMBURLParser.ReadURL) -> String {
        let suffix = endpoint.path.isEmpty ? endpoint.share : "\(endpoint.share)\\\(endpoint.path)"
        return "\\\\\(endpoint.host)\\\(suffix)"
    }
}

struct Stat: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "stat", abstract: "Stat an SMB path")

    @Argument(help: "smb://user@host[:445]/share/path")
    var url: String

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    @Flag(help: "Print JSON output")
    var json = false

    func run() async throws {
        debug.apply()
        let (endpoint, credential) = try makeReadEndpointAndCredential(url: url, auth: auth)
        let stat = try await transport.withOperationDeadline {
            try await SMBee.stat(
                host: endpoint.host,
                port: endpoint.port,
                credential: credential,
                share: endpoint.share,
                path: endpoint.path,
                timeout: transport.duration
            )
        }
        if json {
            printJSON(try SMBCLIOutput.jsonString(for: stat))
            return
        }
        printLine("size: \(stat.size)")
        printLine("type: \(stat.isDirectory ? "directory" : "file")")
        printLine("attributes: 0x\(String(format: "%08x", stat.attributes))")
        if stat.isReparsePoint {
            if let reparseTag = stat.reparseTag {
                printLine("reparseTag: 0x\(String(format: "%08x", reparseTag))")
            }
            if let reparseKind = stat.reparseKind {
                printLine("reparseKind: \(reparseKind.description)")
            }
        }
        if let creationTime = stat.creationTime {
            printLine("ctime: \(formatDate(creationTime))")
        }
        if let lastAccessTime = stat.lastAccessTime {
            printLine("atime: \(formatDate(lastAccessTime))")
        }
        if let modifiedTime = stat.modifiedTime {
            printLine("mtime: \(formatDate(modifiedTime))")
        }
        if let changeTime = stat.changeTime {
            printLine("chtime: \(formatDate(changeTime))")
        }
    }
}

struct Readlink: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "readlink", abstract: "Read SMB reparse point target data")

    @Argument(help: "smb://user@host[:445]/share/path")
    var url: String

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    @Flag(help: "Print JSON output")
    var json = false

    func run() async throws {
        debug.apply()
        let (endpoint, credential) = try makeReadEndpointAndCredential(url: url, auth: auth)
        let reparsePoint = try await transport.withOperationDeadline {
            try await SMBee.readlink(
                host: endpoint.host,
                port: endpoint.port,
                credential: credential,
                share: endpoint.share,
                path: endpoint.path,
                timeout: transport.duration
            )
        }
        if json {
            printJSON(try SMBCLIOutput.jsonString(for: reparsePoint))
            return
        }
        printLine("tag: \(SMBCLIOutput.hex(reparsePoint.tag, width: 8))")
        printLine("kind: \(reparsePoint.kind.description)")
        if let substituteName = reparsePoint.substituteName {
            printLine("substituteName: \(substituteName)")
        }
        if let printName = reparsePoint.printName {
            printLine("printName: \(printName)")
        }
        if let flags = reparsePoint.flags {
            printLine("flags: \(SMBCLIOutput.hex(flags, width: 8))")
        }
    }
}

struct DiskFree: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "df", abstract: "Show SMB share filesystem usage")

    @Argument(help: "smb://user@host[:445]/share")
    var url: String

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    @Flag(help: "Print JSON output")
    var json = false

    func run() async throws {
        debug.apply()
        let (endpoint, credential) = try makeReadEndpointAndCredential(url: url, auth: auth)
        let info = try await transport.withOperationDeadline {
            try await SMBee.volumeInfo(
                host: endpoint.host,
                port: endpoint.port,
                credential: credential,
                share: endpoint.share,
                timeout: transport.duration
            )
        }
        if json {
            printJSON(try SMBCLIOutput.jsonString(for: info))
            return
        }
        printLine("total: \(formatByteCount(info.totalBytes)) (\(info.totalBytes))")
        printLine("used: \(formatByteCount(info.usedBytes)) (\(info.usedBytes))")
        printLine("available: \(formatByteCount(info.availableBytes)) (\(info.availableBytes))")
        printLine("label: \(info.volumeLabel)")
        printLine("filesystem: \(info.filesystemName)")
    }
}

struct Sparse: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sparse",
        abstract: "Mark a file sparse, punch a hole, or query allocated ranges"
    )

    @Argument(help: "smb://user@host[:445]/share/path")
    var url: String

    @Flag(help: "Mark the file as sparse (FSCTL_SET_SPARSE) before other actions")
    var setSparse = false

    @Option(help: "Punch a hole: byte offset to start zeroing (requires --length)")
    var zeroOffset: UInt64?

    @Option(help: "Punch a hole: number of bytes to zero from --zero-offset")
    var length: UInt64?

    @Flag(help: "Print the allocated (non-hole) ranges after any changes")
    var query = false

    @Flag(help: "Print JSON output")
    var json = false

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    func validate() throws {
        try validateSMBURLs(smbURLArguments)
        if (zeroOffset == nil) != (length == nil) {
            throw ValidationError("--zero-offset and --length must be used together")
        }
        guard setSparse || zeroOffset != nil || query else {
            throw ValidationError("sparse requires --set-sparse, --zero-offset/--length, or --query")
        }
    }

    func run() async throws {
        debug.apply()
        let (endpoint, credential) = try makeReadEndpointAndCredential(url: url, auth: auth)
        try await transport.withOperationDeadline {
            let session = try await SMBee.connect(
                host: endpoint.host,
                port: endpoint.port,
                credential: credential,
                share: endpoint.share,
                timeout: transport.duration
            )
            do {
                if setSparse {
                    try await session.setSparse(path: endpoint.path)
                }
                if let zeroOffset, let length {
                    try await session.zeroRange(path: endpoint.path, offset: zeroOffset, length: length)
                }
                if query {
                    let stat = try await session.stat(path: endpoint.path)
                    let ranges = try await session.allocatedRanges(path: endpoint.path, length: stat.size)
                    if json {
                        printJSON(try sparseRangesJSONString(ranges))
                    } else {
                        for range in ranges {
                            printLine("offset=\(range.offset) length=\(range.length)")
                        }
                    }
                } else if json {
                    printJSON(try successJSONString(command: "sparse", path: endpoint.path))
                }
                await session.close()
            } catch {
                await session.close()
                throw error
            }
        }
    }
}

struct ByteRangeLock: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "lock",
        abstract: "Acquire and release an SMB byte-range lock"
    )

    @Argument(help: "smb://user@host[:445]/share/path")
    var url: String

    @Option(help: "Byte offset")
    var offset: UInt64

    @Option(help: "Number of bytes to lock")
    var length: UInt64

    @Flag(help: "Use a shared (read) lock")
    var shared = false

    @Flag(help: "Wait for the lock instead of failing immediately")
    var wait = false

    @Option(help: "Hold the lock for this many seconds before releasing it")
    var holdSeconds: Double?

    @Flag(help: "Print JSON success output")
    var json = false

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    static func validateOptions(length: UInt64, holdSeconds: Double?) throws {
        // A zero length is most likely a mistake at the command line, so the CLI refuses it. `withFileLock` accepts it,
        // because MS-FSA treats a zero-length lock as valid. Refuse it in the library only with a Samba or Windows
        // measurement, or a cited clause, that rejects a zero-length LOCK (issue 163).
        guard length > 0 else { throw ValidationError("--length must be greater than zero") }
        if let holdSeconds, !holdSeconds.isFinite || holdSeconds < 0 || holdSeconds > 7 * 24 * 60 * 60 {
            throw ValidationError("--hold-seconds must be finite, non-negative, and at most 7 days")
        }
    }

    func run() async throws {
        debug.apply()
        try Self.validateOptions(length: length, holdSeconds: holdSeconds)
        let (endpoint, credential) = try makeEndpointAndCredential(url: url, auth: auth)
        try await transport.withOperationDeadline {
            let session = try await SMBee.connect(
                host: endpoint.host, port: endpoint.port, credential: credential,
                share: endpoint.share, timeout: transport.duration
            )
            let holds = (holdSeconds ?? 0) > 0
            let notifies = !json && (wait || holds)
            do {
                if notifies && wait {
                    writeWaitingNotice(
                        "Waiting for the lock on \(noticePath(share: endpoint.share, path: endpoint.path)) (offset \(offset), length \(length))..."
                    )
                }
                _ = try await session.withFileLock(
                    path: endpoint.path, offset: offset, length: length,
                    shared: shared, failImmediately: !wait
                ) {
                    if let holdSeconds, holds {
                        if notifies {
                            writeWaitingNotice("Holding the lock for \(holdSeconds.rounded() == holdSeconds ? String(Int(holdSeconds)) : String(holdSeconds))s; Ctrl-C releases it.")
                        }
                        try await Task.sleep(for: .milliseconds(Int64((holdSeconds * 1000).rounded())))
                    }
                }
                if notifies { writeWaitingNotice("Released the lock.") }
                await session.close()
            } catch {
                await session.close()
                throw error
            }
        }
        if json { printJSON(try successJSONString(command: "lock", path: endpoint.path)) }
    }
}

struct ACL: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "acl", abstract: "Show SMB owner, group, and DACL information")

    @Argument(help: "smb://user@host[:445]/share/path")
    var url: String

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    @Flag(help: "Print JSON output")
    var json = false

    @Flag(help: "Resolve SIDs to names (well-known table + LSARPC lookup)")
    var resolveSids = false

    func run() async throws {
        debug.apply()
        let (endpoint, credential) = try makeReadEndpointAndCredential(url: url, auth: auth)
        let info = try await transport.withOperationDeadline {
            try await SMBee.securityInfo(
                host: endpoint.host,
                port: endpoint.port,
                credential: credential,
                share: endpoint.share,
                path: endpoint.path,
                timeout: transport.duration
            )
        }
        let resolvedNames = resolveSids
            ? try await lookupUnknownSIDs(info: info, endpoint: endpoint, credential: credential)
            : [:]
        if json {
            printJSON(try SMBCLIOutput.jsonString(for: info, resolveSIDs: resolveSids, resolvedNames: resolvedNames))
            return
        }
        printLine("owner: \(formatSID(info.ownerSID, resolvedNames: resolvedNames))")
        printLine("group: \(formatSID(info.groupSID, resolvedNames: resolvedNames))")
        printLine("control: 0x\(String(format: "%04x", info.controlFlags))")
        guard let dacl = info.dacl else {
            printLine("dacl: null")
            return
        }
        printLine("dacl:")
        for ace in dacl {
            printLine("  type=\(ace.type) flags=0x\(String(format: "%02x", ace.flags)) mask=0x\(String(format: "%08x", ace.accessMask)) sid=\(formatSID(ace.trusteeSID, resolvedNames: resolvedNames))")
        }
    }

    /// Best-effort LSARPC lookup for SIDs the well-known table cannot resolve.
    /// Lookup failures degrade to plain SIDs rather than failing the command.
    private func lookupUnknownSIDs(
        info: SMBSecurityInfo,
        endpoint: SMBURLParser.ReadURL,
        credential: SMBCredential
    ) async throws -> [String: String] {
        var candidates: [String] = []
        for sid in [info.ownerSID, info.groupSID] + (info.dacl ?? []).map(\.trusteeSID) {
            if let sid, SMBWellKnownSID.name(for: sid) == nil, !candidates.contains(sid) {
                candidates.append(sid)
            }
        }
        guard !candidates.isEmpty else { return [:] }
        let names: [SMBResolvedSIDName?]
        do {
            names = try await SMBee.lookupSIDs(
                host: endpoint.host,
                port: endpoint.port,
                credential: credential,
                sids: candidates,
                timeout: transport.duration
            )
        } catch {
            // A Ctrl-C is not a lookup failure: stop instead of printing the ACL as if the lookup had failed (issue 173).
            if Task.isCancelled { throw error }
            writeStandardErrorLine("Warning: could not resolve SID names, showing SIDs: \(error)")
            return [:]
        }
        var map: [String: String] = [:]
        for (sid, name) in zip(candidates, names) {
            if let name {
                map[sid] = name.qualifiedName
            }
        }
        return map
    }

    private func formatSID(_ sid: String?, resolvedNames: [String: String]) -> String {
        guard let sid else { return "none" }
        guard resolveSids, let name = resolvedNames[sid] ?? SMBWellKnownSID.name(for: sid) else { return sid }
        return "\(sid) (\(name))"
    }
}

struct SetACL: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "setacl", abstract: "Replace an SMB file DACL")

    @Argument(help: "smb://user@host[:445]/share/path")
    var url: String

    @Option(name: .long, parsing: .upToNextOption, help: "ACCESS_ALLOWED ACE as SID:MASK, repeatable. Written after every --deny ACE")
    var allow: [String] = []

    @Option(name: .long, parsing: .upToNextOption, help: "ACCESS_DENIED ACE as SID:MASK, repeatable. Written before every --allow ACE")
    var deny: [String] = []

    @Option(name: .long, help: "Set owner SID (S-1-...). Requires WRITE_OWNER access.")
    var owner: String?

    @Option(name: .long, help: "Set group SID (S-1-...). Requires WRITE_OWNER access.")
    var group: String?

    @Flag(help: "Allow a DACL that only denies")
    var force = false

    @Flag(help: "Output a JSON success object")
    var json = false

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    /// Before `run` reads a password (issue 229): a missing or malformed ACE needs no credential to report.
    func validate() throws {
        try validateSMBURLs(smbURLArguments)
        _ = try makeDACL()
    }

    func run() async throws {
        debug.apply()
        let dacl = try makeDACL()
        let (endpoint, credential) = try makeReadEndpointAndCredential(url: url, auth: auth)
        try await transport.withOperationDeadline {
            try await SMBee.setSecurityInfo(
                host: endpoint.host,
                port: endpoint.port,
                share: endpoint.share,
                path: endpoint.path,
                ownerSID: owner,
                groupSID: group,
                dacl: dacl,
                force: force,
                credential: credential,
                timeout: transport.duration
            )
        }
        if json {
            printJSON(try successJSONString(command: "setacl", path: endpoint.path))
        }
    }

    /// `nil` when only the owner or group changes: the DACL is then left as it is.
    func makeDACL() throws -> [SMBAccessControlEntry]? {
        let aces = SMBAccessControlEntry.canonicallyOrdered(
            try allow.map { try parseACE($0, type: 0) } + deny.map { try parseACE($0, type: 1) }
        )
        guard !aces.isEmpty || owner != nil || group != nil else {
            throw ValidationError("setacl requires --allow/--deny ACEs, --owner, or --group")
        }
        return aces.isEmpty ? nil : aces
    }

    private func parseACE(_ value: String, type: UInt8) throws -> SMBAccessControlEntry {
        let parts = value.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else {
            throw ValidationError("ACE must be SID:MASK")
        }
        let maskText = parts[1].hasPrefix("0x") || parts[1].hasPrefix("0X") ? String(parts[1].dropFirst(2)) : parts[1]
        guard let mask = UInt32(maskText, radix: parts[1].hasPrefix("0x") || parts[1].hasPrefix("0X") ? 16 : 10) else {
            throw ValidationError("ACE mask must be decimal or 0x-prefixed hex")
        }
        return SMBAccessControlEntry(type: type, flags: 0, accessMask: mask, trusteeSID: parts[0])
    }
}

struct Cat: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "cat", abstract: "Read an SMB file")

    @Argument(help: "smb://user@host[:445]/share/path")
    var url: String

    @Option(help: "Byte range a-b, counting from 0 and including b (0-9 reads 10 bytes)")
    var range: String?

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    func run() async throws {
        debug.apply()
        let (endpoint, credential) = try makeReadEndpointAndCredential(url: url, auth: auth)
        // ファイル全体をメモリに lift せず streaming で stdout へ流す (大ファイル対応)。
        try await transport.withOperationDeadline {
            try await SMBee.withReadStream(
                host: endpoint.host,
                port: endpoint.port,
                credential: credential,
                share: endpoint.share,
                path: endpoint.path,
                range: try range.map(parseRange),
                timeout: transport.duration
            ) { chunk in
                // Written on the session's executor, unlike a download's file (issue 125 kept it): the session is this
                // command's alone, so only this read waits, and a stdout that does not drain holds the reads back instead
                // of letting them pile up. Move it off if `cat` ever shares its session.
                SMBCLIStandardError.shared.writeData(Data(chunk))
            }
        }
    }
}

struct Get: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "get", abstract: "Download an SMB file")

    @Argument(help: "smb://user@host[:445]/share/path")
    var source: String

    @Argument(help: "Local destination file (a directory with --recursive)")
    var destination: String

    @Flag(help: "Fail if the destination exists (the same as --no-replace)")
    var noOverwrite = false

    @OptionGroup
    var replacement: ReplaceOptions

    @Flag(name: .shortAndLong, help: "Recursively download a directory")
    var recursive = false

    @Flag(help: "Continue recursive transfers after item failures")
    var continueOnError = false

    @Flag(help: "Skip recursive items whose destination already exists")
    var skipExisting = false

    @Flag(
        help: """
        Resume a partial download: a single file continues from the local file's size. With --recursive, files whose \
        local copy has the same size are skipped and the others are downloaded again over it (no byte-level resume). \
        Cannot be used with --no-overwrite or --no-replace
        """
    )
    var resume = false

    @Flag(help: "Show planned recursive actions without modifying destinations (requires --recursive)")
    var dryRun = false

    @Option(help: "Include recursive files matching this glob. Can be repeated")
    var include: [String] = []

    @Option(help: "Exclude recursive files or directories matching this glob. Can be repeated")
    var exclude: [String] = []

    @Flag(help: "Show transfer progress")
    var progress = false

    // `SMBee.download` creates the parents whatever this says (issue 125 kept both entries as they are); the flag stays
    // so that scripts passing it keep working.
    @Flag(help: "Create local parent directories before downloading (get always does; kept for scripts)")
    var createDirs = false

    @Option(help: "Verify completed transfer: none, size, or hash (hash reads content back). A mismatch exits 1; with --recursive the first mismatch stops the check unless --continue-on-error is given")
    var verify: TransferVerifyMode = .none

    @Flag(help: "Output a JSON success object")
    var json = false

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    var replacesExisting: Bool {
        get throws { try replacement.replacesExisting(whenOmitted: true, noOverwrite: noOverwrite) }
    }

    func validate() throws {
        try validateSMBURLs(smbURLArguments)
        try validateTransferDryRun(dryRun: dryRun, recursive: recursive, verify: verify)
        try validateResumeKeepsReplacement(resume: resume, replacesExisting: try replacesExisting)
    }

    func run() async throws {
        debug.apply()
        let overwrite = try replacesExisting
        let (endpoint, credential) = try makeEndpointAndCredential(url: source, auth: auth)
        if recursive {
            let verifier = RecursiveTransferVerifier(mode: verify)
            let localDirectory = URL(fileURLWithPath: destination).standardizedFileURL
            let progressWriter = progress ? TransferProgressWriter() : nil
            defer { progressWriter?.finish() }
            let tally = RecursiveActionTally(counting: .download)
            try await transport.withOperationDeadline {
                try await SMBee.downloadDirectory(
                    host: endpoint.host,
                    port: endpoint.port,
                    credential: credential,
                    share: endpoint.share,
                    path: endpoint.path,
                    localDirectory: URL(fileURLWithPath: destination),
                    overwrite: overwrite,
                    continueOnError: continueOnError,
                    skipExisting: skipExisting,
                    resume: resume,
                    dryRun: dryRun,
                    timeout: transport.duration,
                    include: include,
                    exclude: exclude,
                    perFileTimeout: transport.perFileDuration,
                    onAction: { action in
                        writeRecursiveAction(action, json: json, dryRun: dryRun)
                        verifier?.record(action)
                        tally.record(action)
                    },
                    onProgress: { progress in
                        progressWriter?.emit(progress)
                    }
                )
            }
            progressWriter?.finish()
            if let verifier {
                try await verifyRecursiveDownloads(
                    mode: verify,
                    continueOnError: continueOnError,
                    actions: verifier.actions,
                    endpoint: endpoint,
                    credential: credential,
                    localDirectory: localDirectory,
                    transport: transport
                )
            }
            tally.writeSummary(command: "get", verb: "downloaded", dryRun: dryRun, json: json)
            if json && !dryRun {
                printJSON(try successJSONString(command: "get", path: endpoint.path))
            }
            return
        }
        let progressWriter = progress ? TransferProgressWriter() : nil
        defer { progressWriter?.finish() }
        let onProgress: (@Sendable (SMBTransferProgress) -> Void)?
        if let progressWriter {
            onProgress = { progress in progressWriter.emit(progress) }
        } else {
            onProgress = nil
        }
        let localFile = URL(fileURLWithPath: destination)
        if createDirs {
            try FileManager.default.createDirectory(at: localFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try await transport.withOperationDeadline {
            try await SMBee.download(
                host: endpoint.host,
                port: endpoint.port,
                credential: credential,
                share: endpoint.share,
                path: endpoint.path,
                localFile: localFile,
                overwrite: overwrite,
                resume: resume,
                timeout: transport.duration,
                onProgress: onProgress
            )
        }
        progressWriter?.finish()
        try await verifyTransfer(
            mode: verify,
            download: true,
            path: endpoint.path,
            reader: .oneShot(endpoint: endpoint, credential: credential, transport: transport),
            localFile: URL(fileURLWithPath: destination)
        )
        if json {
            printJSON(try successJSONString(command: "get", path: endpoint.path))
        }
    }
}

struct MakeDirectory: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mkdir", abstract: "Create an SMB directory")

    @Argument(help: "smb://user@host[:445]/share/path")
    var url: String

    @Flag(help: "Output a JSON success object")
    var json = false

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    func run() async throws {
        debug.apply()
        let (endpoint, credential) = try makeEndpointAndCredential(url: url, auth: auth)
        try await transport.withOperationDeadline {
            try await SMBee.makeDirectory(
                host: endpoint.host,
                port: endpoint.port,
                credential: credential,
                share: endpoint.share,
                path: endpoint.path,
                timeout: transport.duration
            )
        }
        if json {
            printJSON(try successJSONString(command: "mkdir", path: endpoint.path))
        }
    }
}

struct Put: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "put", abstract: "Upload a local file to SMB")

    @Argument(help: "Local source file (a directory with --recursive)")
    var source: String

    @Argument(help: "smb://user@host[:445]/share/path")
    var destination: String

    @Flag(help: "Fail if the destination exists (the same as --no-replace)")
    var noOverwrite = false

    @OptionGroup
    var replacement: ReplaceOptions

    @Flag(name: .shortAndLong, help: "Recursively upload a directory")
    var recursive = false

    @Flag(help: "Continue recursive transfers after item failures")
    var continueOnError = false

    @Flag(help: "Skip recursive items whose destination already exists")
    var skipExisting = false

    @Flag(
        help: """
        Resume a partial upload: a single file continues from the destination's size. With --recursive, files whose \
        destination has the same size are skipped and the others go through a temporary file renamed over the \
        destination, as with --atomic-replace. Cannot be used with --no-overwrite or --no-replace. Without --resume, an \
        interrupted upload normally deletes a destination it created
        """
    )
    var resume = false

    @OptionGroup
    var atomic: AtomicReplaceOptions

    @Flag(help: "Show planned recursive actions without modifying destinations (requires --recursive)")
    var dryRun = false

    @Option(help: "Include recursive files matching this glob. Can be repeated")
    var include: [String] = []

    @Option(help: "Exclude recursive files or directories matching this glob. Can be repeated")
    var exclude: [String] = []

    @Flag(help: "Show transfer progress")
    var progress = false

    @Flag(help: "Create remote parent directories before uploading")
    var createDirs = false

    @Option(help: "Verify completed transfer: none, size, or hash (hash reads content back). A mismatch exits 1; with --recursive the first mismatch stops the check unless --continue-on-error is given")
    var verify: TransferVerifyMode = .none

    @Flag(help: "Output a JSON success object")
    var json = false

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    var replacesExisting: Bool {
        get throws { try replacement.replacesExisting(whenOmitted: true, noOverwrite: noOverwrite) }
    }

    func validate() throws {
        try validateSMBURLs(smbURLArguments)
        try validateTransferDryRun(dryRun: dryRun, recursive: recursive, verify: verify)
        try validateResumeKeepsReplacement(resume: resume, replacesExisting: try replacesExisting)
        try atomic.validateCombination(recursive: recursive, resume: resume)
    }

    func run() async throws {
        debug.apply()
        let overwrite = try replacesExisting
        let (endpoint, credential) = try makeEndpointAndCredential(url: destination, auth: auth)
        if recursive {
            let verifier = RecursiveTransferVerifier(mode: verify)
            let localDirectory = URL(fileURLWithPath: source).standardizedFileURL
            let progressWriter = progress ? TransferProgressWriter() : nil
            defer { progressWriter?.finish() }
            let tally = RecursiveActionTally(counting: .upload)
            try await transport.withOperationDeadline {
                try await SMBee.uploadDirectory(
                    host: endpoint.host,
                    port: endpoint.port,
                    credential: credential,
                    share: endpoint.share,
                    path: endpoint.path,
                    localDirectory: URL(fileURLWithPath: source),
                    overwrite: overwrite,
                    continueOnError: continueOnError,
                    skipExisting: skipExisting,
                    resume: resume,
                    dryRun: dryRun,
                    timeout: transport.duration,
                    include: include,
                    exclude: exclude,
                    perFileTimeout: transport.perFileDuration,
                    onAction: { action in
                        writeRecursiveAction(action, json: json, dryRun: dryRun)
                        verifier?.record(action)
                        tally.record(action)
                    },
                    onProgress: { progress in
                        progressWriter?.emit(progress)
                    }
                )
            }
            progressWriter?.finish()
            if let verifier {
                try await verifyRecursiveUploads(
                    mode: verify,
                    continueOnError: continueOnError,
                    actions: verifier.actions,
                    endpoint: endpoint,
                    credential: credential,
                    localDirectory: localDirectory,
                    transport: transport
                )
            }
            tally.writeSummary(command: "put", verb: "uploaded", dryRun: dryRun, json: json)
            if json && !dryRun {
                printJSON(try successJSONString(command: "put", path: endpoint.path))
            }
            return
        }
        if progress {
            let progressWriter = TransferProgressWriter()
            defer { progressWriter.finish() }
            try await transport.withOperationDeadline {
                if createDirs {
                    try await makeRemoteParentDirectories(endpoint: endpoint, credential: credential, remotePath: endpoint.path, transport: transport)
                }
                try await SMBee.upload(
                    host: endpoint.host,
                    port: endpoint.port,
                    credential: credential,
                    share: endpoint.share,
                    path: endpoint.path,
                    fileURL: URL(fileURLWithPath: source),
                    overwrite: overwrite,
                    resume: resume,
                    atomicReplace: atomic.atomicReplace,
                    timeout: transport.duration,
                    onProgress: { progress in progressWriter.emit(progress) }
                )
            }
            progressWriter.finish()
            try await verifyTransfer(
                mode: verify,
                download: false,
                path: endpoint.path,
                reader: .oneShot(endpoint: endpoint, credential: credential, transport: transport),
                localFile: URL(fileURLWithPath: source)
            )
            if json {
                printJSON(try successJSONString(command: "put", path: endpoint.path))
            }
            return
        }
        try await transport.withOperationDeadline {
            if createDirs {
                try await makeRemoteParentDirectories(endpoint: endpoint, credential: credential, remotePath: endpoint.path, transport: transport)
            }
            try await SMBee.upload(
                host: endpoint.host,
                port: endpoint.port,
                credential: credential,
                share: endpoint.share,
                path: endpoint.path,
                localFile: URL(fileURLWithPath: source),
                overwrite: overwrite,
                resume: resume,
                atomicReplace: atomic.atomicReplace,
                timeout: transport.duration
            )
        }
        try await verifyTransfer(
                mode: verify,
                download: false,
                path: endpoint.path,
                reader: .oneShot(endpoint: endpoint, credential: credential, transport: transport),
                localFile: URL(fileURLWithPath: source)
            )
        if json {
            printJSON(try successJSONString(command: "put", path: endpoint.path))
        }
    }
}

struct Move: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mv", abstract: "Rename an SMB path within one share")

    @Argument(help: "smb://user@host[:445]/share/source")
    var source: String

    @Argument(help: "smb://user@host[:445]/share/destination")
    var destination: String

    @OptionGroup
    var replacement: ReplaceOptions

    @Flag(help: "Output a JSON success object")
    var json = false

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    var replacesExisting: Bool {
        get throws { try replacement.replacesExisting(whenOmitted: false) }
    }

    func run() async throws {
        debug.apply()
        let replaceExisting = try replacesExisting
        let (from, to) = try sameShareEndpoints(source: source, destination: destination, commandName: "mv")
        let credential = try makeCredential(username: from.username, password: from.password, auth: auth)
        try await transport.withOperationDeadline {
            try await SMBee.rename(
                host: from.host,
                port: from.port,
                credential: credential,
                share: from.share,
                fromPath: from.path,
                toPath: to.path,
                overwrite: replaceExisting,
                timeout: transport.duration
            )
        }
        if json {
            printJSON(try successJSONString(command: "mv", path: to.path))
        }
    }
}

struct Copy: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "cp", abstract: "Copy an SMB path within one share")

    @Argument(help: "smb://user@host[:445]/share/source")
    var source: String

    @Argument(help: "smb://user@host[:445]/share/destination")
    var destination: String

    @OptionGroup
    var replacement: ReplaceOptions

    @OptionGroup
    var atomic: AtomicReplaceOptions

    @Flag(name: .shortAndLong, help: "Recursively copy a directory")
    var recursive = false

    @Flag(help: "Continue recursive copies after item failures")
    var continueOnError = false

    @Flag(help: "Skip recursive items whose destination already exists")
    var skipExisting = false

    @Flag(help: "Show planned recursive actions without modifying destinations (requires --recursive)")
    var dryRun = false

    @Option(help: "Include recursive files matching this glob. Can be repeated")
    var include: [String] = []

    @Option(help: "Exclude recursive files or directories matching this glob. Can be repeated")
    var exclude: [String] = []

    @Flag(help: "Output a JSON success object")
    var json = false

    @Option(help: "Verify completed copy: none, size, or hash (hash reads content back). A mismatch exits 1; with --recursive the first mismatch stops the check unless --continue-on-error is given")
    var verify: TransferVerifyMode = .none

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    var replacesExisting: Bool {
        get throws { try replacement.replacesExisting(whenOmitted: false) }
    }

    func validate() throws {
        try validateSMBURLs(smbURLArguments)
        try validateTransferDryRun(dryRun: dryRun, recursive: recursive, verify: verify)
        try atomic.validateCombination(recursive: recursive)
    }

    func run() async throws {
        debug.apply()
        let overwrite = try replacesExisting
        let (from, to) = try sameShareEndpoints(source: source, destination: destination, commandName: "cp")
        let credential = try makeCredential(username: from.username, password: from.password, auth: auth)
        if recursive {
            let verifier = RecursiveTransferVerifier(mode: verify)
            let tally = RecursiveActionTally(counting: .copy)
            try await transport.withOperationDeadline {
                try await SMBee.copyDirectory(
                    host: from.host,
                    port: from.port,
                    credential: credential,
                    share: from.share,
                    fromPath: from.path,
                    toPath: to.path,
                    overwrite: overwrite,
                    continueOnError: continueOnError,
                    skipExisting: skipExisting,
                    dryRun: dryRun,
                    timeout: transport.duration,
                    include: include,
                    exclude: exclude,
                    perFileTimeout: transport.perFileDuration
                ) { action in
                    writeRecursiveAction(action, json: json, dryRun: dryRun)
                    verifier?.record(action)
                    tally.record(action)
                }
            }
            if let verifier {
                try await verifyRecursiveCopies(mode: verify, continueOnError: continueOnError, actions: verifier.actions, source: from, destination: to, credential: credential, transport: transport)
            }
            tally.writeSummary(command: "cp", verb: "copied", dryRun: dryRun, json: json)
            if json && !dryRun {
                printJSON(try successJSONString(command: "cp", path: to.path))
            }
            return
        }
        try await transport.withOperationDeadline {
            try await SMBee.copy(
                host: from.host,
                port: from.port,
                credential: credential,
                share: from.share,
                fromPath: from.path,
                toPath: to.path,
                overwrite: overwrite,
                atomicReplace: atomic.atomicReplace,
                timeout: transport.duration
            )
        }
        try await verifyRemoteCopyPair(
            mode: verify,
            sourcePath: from.path,
            destinationPath: to.path,
            reader: .oneShot(endpoint: from, credential: credential, transport: transport)
        )
        if json {
            printJSON(try successJSONString(command: "cp", path: to.path))
        }
    }
}

struct Remove: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "rm", abstract: "Delete an SMB file or empty directory")

    @Argument(help: "smb://user@host[:445]/share/path")
    var url: String

    @Flag(help: "Open the target as a directory")
    var directory = false

    @Flag(name: .shortAndLong, help: "Recursively delete a non-empty directory (the share root is refused)")
    var recursive = false

    @Flag(help: "Continue recursive deletes after item failures")
    var continueOnError = false

    @Flag(help: "Show planned deletes without deleting anything")
    var dryRun = false

    @Flag(help: "Output a JSON success object")
    var json = false

    @OptionGroup
    var auth: AuthOptions

    @OptionGroup
    var transport: TransportOptions

    @OptionGroup
    var debug: DebugOptions

    func run() async throws {
        debug.apply()
        let (endpoint, credential) = try makeEndpointAndCredential(url: url, auth: auth)
        let tally = RecursiveActionTally(counting: .delete)
        try await transport.withOperationDeadline {
            try await SMBee.delete(
                host: endpoint.host,
                port: endpoint.port,
                credential: credential,
                share: endpoint.share,
                path: endpoint.path,
                directory: directory || recursive,
                recursive: recursive,
                continueOnError: continueOnError,
                dryRun: dryRun,
                timeout: transport.duration
            ) { action in
                writeRecursiveAction(action, json: json, dryRun: dryRun)
                tally.record(action)
            }
        }
        if recursive {
            tally.writeSummary(command: "rm", verb: "deleted", dryRun: dryRun, json: json)
        }
        if json && !dryRun {
            printJSON(try successJSONString(command: "rm", path: endpoint.path))
        }
    }
}

struct TransportOptions: ParsableArguments {
    @Option(name: .long, help: "Socket I/O timeout in seconds (connect and each recv/send)")
    var timeout: Double?

    @Option(name: .long, help: "Overall operation timeout in seconds. With --verify, each check of a file (its size, its hash) gets this timeout again")
    var operationTimeout: Double?

    @Option(name: .long, help: "Per-file timeout in seconds for get -r, put -r and cp -r; other commands ignore it")
    var perFileTimeout: Double?

    var duration: Duration? {
        Self.duration(from: timeout)
    }

    var operationDuration: Duration? {
        Self.duration(from: operationTimeout)
    }

    var perFileDuration: Duration? {
        Self.duration(from: perFileTimeout)
    }

    func withOperationDeadline<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try validate()
        return try await SMBOperationDeadline.run(timeout: operationDuration, operation: operation)
    }

    func validate() throws {
        let options: [(name: String, value: Double?)] = [
            ("--timeout", timeout), ("--operation-timeout", operationTimeout), ("--per-file-timeout", perFileTimeout)
        ]
        for (name, value) in options {
            guard let value else { continue }
            guard value.isFinite, value > 0, value <= 7 * 24 * 60 * 60 else {
                // Names the option, as `ByteRangeLock.validateOptions` does (issue 229).
                throw ValidationError("\(name) must be finite, greater than zero, and at most 7 days")
            }
        }
    }

    private static func duration(from seconds: Double?) -> Duration? {
        guard let seconds else { return nil }
        let wholeSeconds = seconds.rounded(.towardZero)
        let fractionalSeconds = seconds - wholeSeconds
        return .seconds(Int64(wholeSeconds)) + .nanoseconds(Int64((fractionalSeconds * 1_000_000_000).rounded()))
    }
}

// `verifyTransfer` and `verifyRemoteCopyPair` each switch over the mode (no `default`, so a new mode stops the compile).
// A per-endpoint fingerprint on the mode would merge them, but it changes which error comes first on a size mismatch
// (download stats the remote first, upload the local file) and must not run the two hashes in parallel (one more
// connection). Left until the verification code is moved for another reason (issue 147).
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

/// Reads the remote side of `--verify`, each call under the operation deadline. A recursive transfer verifies every file
/// on one session (`withRemoteVerifySession`, issue 203); a single file uses one-shot connections.
struct RemoteVerifyReader: Sendable {
    let stat: @Sendable (String) async throws -> SMBFileStat
    let sha256Hex: @Sendable (String) async throws -> String

    static func oneShot(endpoint: SMBURLParser.ReadURL, credential: SMBCredential, transport: TransportOptions) -> RemoteVerifyReader {
        RemoteVerifyReader(
            stat: { path in
                try await transport.withOperationDeadline {
                    try await SMBee.stat(
                        host: endpoint.host,
                        port: endpoint.port,
                        credential: credential,
                        share: endpoint.share,
                        path: path,
                        timeout: transport.duration
                    )
                }
            },
            sha256Hex: { path in
                try await transport.withOperationDeadline {
                    try await SMBTransferVerification.remoteSHA256Hex(
                        host: endpoint.host,
                        port: endpoint.port,
                        credential: credential,
                        share: endpoint.share,
                        path: path,
                        timeout: transport.duration
                    )
                }
            }
        )
    }
}

/// The session of a recursive `--verify`. A file whose check loses the connection is checked again once on a new session,
/// as the one-shot calls it replaced did (`SMBClient.withSession`'s retry on `isSMBConnectionLoss`): a NAS that drops an
/// idle session while a large local file is hashed would otherwise end the run (issue 203).
actor RemoteVerifyConnection {
    private let connect: @Sendable () async throws -> SMBClientSession
    private var session: SMBClientSession

    init(connect: @escaping @Sendable () async throws -> SMBClientSession) async throws {
        self.connect = connect
        session = try await connect()
    }

    func run<T: Sendable>(_ body: @Sendable (SMBClientSession) async throws -> T) async throws -> T {
        do {
            return try await body(session)
        } catch where Self.isConnectionLoss(error) {
            await session.close()
            session = try await connect()
            return try await body(session)
        }
    }

    func close() async {
        await session.close()
    }

    private static func isConnectionLoss(_ error: Error) -> Bool {
        switch SMBFailureKind(error) {
        case .transportClosed, .transportTimedOut:
            true
        case .invalidAddress, .connectFailed, .connectionLost, .shareUnavailable, .treeUnavailable, .cleanupFailed,
             .cancelledStatus, .authentication, .notFound, .operationFailed, .cancellation, .unclassified:
            false
        }
    }
}

func withRemoteVerifySession<T: Sendable>(
    endpoint: SMBURLParser.ReadURL,
    credential: SMBCredential,
    transport: TransportOptions,
    _ body: (RemoteVerifyReader) async throws -> T
) async throws -> T {
    let connection = try await transport.withOperationDeadline {
        try await RemoteVerifyConnection {
            try await SMBClient.connect(
                host: endpoint.host,
                port: endpoint.port,
                share: endpoint.share,
                credential: credential,
                timeout: transport.duration
            )
        }
    }
    let reader = RemoteVerifyReader(
        stat: { path in
            try await transport.withOperationDeadline { try await connection.run { try await $0.stat(path: path) } }
        },
        sha256Hex: { path in
            try await transport.withOperationDeadline {
                try await connection.run { try await SMBTransferVerification.remoteSHA256Hex(session: $0, path: path) }
            }
        }
    )
    do {
        let result = try await body(reader)
        await connection.close()
        return result
    } catch {
        await connection.close()
        throw error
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
private func verifyTransfer(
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

    // Without a verification pass, retaining every file's paths until the traversal ends serves no purpose.
    init?(mode: TransferVerifyMode) {
        guard mode != .none else { return nil }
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

private func verifyRecursiveDownloads(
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
private func verifyRemoteCopyPair(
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

func successJSONString(command: String, path: String? = nil) throws -> String {
    var object: [String: Any] = [
        "ok": true,
        "command": command
    ]
    if let path {
        object["path"] = path
    }
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    guard let string = String(data: data, encoding: .utf8) else {
        throw ValidationError("failed to encode JSON")
    }
    return string
}

struct SMBCLIErrorOutcome: Equatable {
    let code: Int32
    let category: String
}

/// The exit code and the `--json` category of a failure. `exit(with:)` and `errorJSONString` both read it, so the
/// process status and the JSON `exitCode` cannot disagree (issue 139).
func cliErrorOutcome(_ error: Error) -> SMBCLIErrorOutcome {
    let error = SMBCLIFileFailure.unwrapped(error)
    if SMBCLI.exitCode(for: error) == .validationFailure {
        return SMBCLIErrorOutcome(code: SMBCLIExitCode.usage, category: "usage")
    }
    if error is SMBCLIInterrupted {
        return SMBCLIErrorOutcome(code: SMBCLIExitCode.interrupted, category: "interrupted")
    }
    let kind = SMBFailureKind(error)
    switch kind {
    case .transportClosed, .transportTimedOut, .invalidAddress, .connectFailed, .connectionLost, .shareUnavailable, .treeUnavailable,
         .cleanupFailed, .cancelledStatus, .authentication, .notFound, .operationFailed:
        return SMBCLIErrorOutcome(code: SMBCLIExitCode.code(for: kind), category: "smb")
    case .cancellation, .unclassified:
        return SMBCLIErrorOutcome(code: SMBCLIExitCode.other, category: "other")
    }
}

/// The file of an `mget` / `mput` that failed. Those commands expand a pattern, so the user did not type the path, and
/// the error alone (`… (CREATE: 0xC0000034 …)`) does not say which file it was (issue 222). `cliErrorOutcome` and
/// `cliErrorMessage` read through it, so the exit code and the category are the underlying error's.
struct SMBCLIFileFailure: Error {
    let path: String
    let underlying: Error

    /// The error without the file names, for the readers that classify it (exit code, JSON `failures`).
    /// `cliErrorLines` unwraps on its own: it writes each name in front of the message.
    static func unwrapped(_ error: Error) -> Error {
        var error = error
        while let failure = error as? SMBCLIFileFailure {
            error = failure.underlying
        }
        return error
    }
}

/// `put --create-dirs` makes the parents on one session instead of one connection per ancestor (issue 203).
private func makeRemoteParentDirectories(
    endpoint: SMBURLParser.ReadURL,
    credential: SMBCredential,
    remotePath: String,
    transport: TransportOptions
) async throws {
    let session = try await SMBClient.connect(
        host: endpoint.host,
        port: endpoint.port,
        share: endpoint.share,
        credential: credential,
        timeout: transport.duration
    )
    try await withBatchSession(session) {
        try await RemoteParentDirectoryMaker(session: session, namesFailedDirectory: false).makeParents(of: remotePath)
    }
}

/// Runs one file's work of a batch command, naming the file when it fails.
func withBatchFileContext<T>(path: String, _ body: () async throws -> T) async throws -> T {
    do {
        return try await body()
    } catch let error as SMBCLIFileFailure {
        throw error
    } catch {
        throw SMBCLIFileFailure(path: path, underlying: error)
    }
}

func errorJSONString(_ error: Error) throws -> String {
    let outcome = cliErrorOutcome(error)
    var object: [String: Any] = [
        "ok": false,
        "error": cliErrorMessage(error),
        "category": outcome.category,
        "exitCode": Int(outcome.code)
    ]
    if let failures = recursiveFailures(in: error) {
        object["failures"] = failures.map { failure in
            ["path": failure.path, "message": cliFailureLines(failure).joined(separator: "\n")]
        }
    }
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    guard let string = String(data: data, encoding: .utf8) else {
        throw ValidationError("failed to encode JSON")
    }
    return string
}

func sparseRangesJSONString(_ ranges: [SMBAllocatedRange]) throws -> String {
    let objects = ranges.map { ["offset": $0.offset, "length": $0.length] }
    let data = try JSONSerialization.data(withJSONObject: objects, options: [.sortedKeys])
    guard let result = String(bytes: data, encoding: .utf8) else {
        throw ValidationError("failed to encode JSON as UTF-8")
    }
    return result
}

/// Commands call `finish()` on the error path too (a `defer`): the session upload of `mput` can deliver progress after it
/// throws, and that update would reopen the progress line after the `Error:` line.
final class TransferProgressWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private let output: SMBCLIStandardError

    init(output: SMBCLIStandardError = .shared) {
        self.output = output
    }

    func emit(_ progress: SMBTransferProgress) {
        lock.withLock {
            guard !finished else { return }
            output.writeProgress("\(formatTransferProgress(progress))    ")
        }
    }

    func finish() {
        lock.withLock {
            guard !finished else { return }
            finished = true
            output.endProgressLine()
        }
    }}

struct AuthOptions: ParsableArguments {
    @Option(help: "NTLM domain/workgroup")
    var domain: String = ""

    @Option(help: "NT hash as 32 hexadecimal characters")
    var ntHash: String?

    @Flag(help: "Read password from standard input")
    var passwordStdin = false

    @Flag(help: "Authenticate anonymously. A URL without a user also connects anonymously, with a warning on stderr")
    var anonymous = false

    @Flag(help: "Alias for --anonymous")
    var guest = false

    var usesAnonymousAuthentication: Bool {
        anonymous || guest
    }
}

struct DebugOptions: ParsableArguments {
    @Flag(help: "Enable redacted SMB debug logging")
    var debug = false

    @Flag(help: "Dump raw SMB wire hex; implies --debug")
    var traceWire = false

    func apply() {
        if debug || traceWire {
            setenv("SMBEE_DEBUG", "1", 1)
        }
        if traceWire {
            setenv("SMBEE_TRACE_WIRE", "1", 1)
        }
    }
}

func makeReadEndpointAndCredential(url: String, auth: AuthOptions) throws -> (SMBURLParser.ReadURL, SMBCredential) {
    try makeEndpointAndCredential(url: url, auth: auth)
}

// mv / cp は同一 authenticated session / tree 内の操作なので、source と destination が
// 同じ user/host/port/share を指すことを要求する。Move/Copy で重複していた guard を集約し、
// 単体テスト可能な pure helper にした (挙動は従来どおり、不一致で ValidationError)。
/// Refuses a different user, host, port or share before the credential is made, so a refusal never follows the warning
/// for a URL without a user (issue 228).
func sameShareEndpoints(
    source: String,
    destination: String,
    commandName: String
) throws -> (from: SMBURLParser.ReadURL, to: SMBURLParser.ReadURL) {
    let from = try SMBURLParser.parseReadURL(source)
    let to = try SMBURLParser.parseReadURL(destination)
    try validateSameShare(source: from, destination: to, commandName: commandName)
    return (from, to)
}

func validateSameShare(
    source: SMBURLParser.ReadURL,
    destination: SMBURLParser.ReadURL,
    commandName: String
) throws {
    guard source.host == destination.host,
          source.port == destination.port,
          source.username == destination.username,
          source.share == destination.share
    else {
        throw ValidationError("\(commandName) source and destination must use the same user, host, port, and share")
    }
}

/// `--replace` / `--no-replace` mean the same in every command that can write over an existing destination (issue 226).
/// Omitted, each command keeps its own direction (get / put replace, cp / mv fail): changing it would break scripts
/// that rely on it, so issue 226 only names the direction in the help and adds the flag that states it.
struct ReplaceOptions: ParsableArguments {
    @Flag(
        inversion: .prefixedNo,
        exclusivity: .exclusive,
        help: "Replace an existing destination, or fail if it exists (--no-replace). Without either, get and put replace it; cp and mv fail. --skip-existing comes first, and get and put refuse --resume with --no-replace"
    )
    var replace: Bool?

    /// `noOverwrite` is the older `--no-overwrite` of get / put, the same as `--no-replace`.
    func replacesExisting(whenOmitted: Bool, noOverwrite: Bool = false) throws -> Bool {
        guard noOverwrite else { return replace ?? whenOmitted }
        guard replace != true else {
            throw ValidationError("--replace and --no-overwrite cannot be used together")
        }
        return false
    }
}

struct AtomicReplaceOptions: ParsableArguments {
    @Flag(
        help: """
        Write to a temporary .smbee-<UUID>.tmp beside the destination and rename it over the destination once \
        complete, so a failure leaves an existing destination as it was. Whether an existing destination may be \
        replaced is chosen as without this flag (cp needs --replace), and a collision is found only after the \
        transfer, as is a directory at the destination. The result is a new file (the old file ID, ACL, and creation \
        time are not kept); it needs room for a second copy and permission to create and rename in the destination's \
        directory, the rename can fail while another client holds the destination open, and a lost connection can \
        leave the temporary file behind
        """
    )
    var atomicReplace = false

    /// `uploadDirectory` / `copyDirectory` take no `atomicReplace`, and a single-file resume continues the destination in
    /// place, which a rename cannot do (the library refuses the pair).
    func validateCombination(recursive: Bool, resume: Bool = false) throws {
        guard atomicReplace else { return }
        guard !recursive else {
            throw ValidationError("--atomic-replace cannot be used with --recursive")
        }
        guard !resume else {
            throw ValidationError("--atomic-replace cannot be used with --resume")
        }
    }
}

/// `get` / `put` / `cp` plan only recursive transfers: their single-file branch never reads `--dry-run`,
/// so accepting it there would transfer (and overwrite) while the user asked for a plan (issue 156).
/// `rm` is not a caller: its single-path delete honours `--dry-run`.
/// `--resume` writes into an existing destination: a single file is continued whatever `overwrite` says, so a
/// destination the user asked to keep would be changed (issue 225). With `-r` the library keeps files of another size
/// when `overwrite` is false, but the refusal stays the same for both so that `--resume` means one thing.
func validateResumeKeepsReplacement(resume: Bool, replacesExisting: Bool) throws {
    guard resume, !replacesExisting else { return }
    throw ValidationError(
        "--resume writes into an existing destination, so it cannot be used with --no-overwrite or --no-replace. Use --skip-existing with --recursive to keep existing destinations"
    )
}

func validateTransferDryRun(dryRun: Bool, recursive: Bool, verify: TransferVerifyMode) throws {
    guard dryRun else { return }
    guard recursive else {
        throw ValidationError("--dry-run requires --recursive")
    }
    guard verify == .none else {
        throw ValidationError("--verify cannot be used with --dry-run")
    }
}

func makeEndpointAndCredential(url: String, auth: AuthOptions) throws -> (SMBURLParser.ReadURL, SMBCredential) {
    let endpoint = try SMBURLParser.parseReadURL(url)
    return (endpoint, try makeCredential(username: endpoint.username, password: endpoint.password, auth: auth))
}

/// The server-URL counterpart of `makeEndpointAndCredential`, for subcommands that take `smb://user[:pass]@host` without a share.
func makeServerEndpointAndCredential(url: String, auth: AuthOptions) throws -> (SMBURLParser.ServerURL, SMBCredential) {
    let endpoint = try SMBURLParser.parseServerURL(url)
    return (endpoint, try makeCredential(username: endpoint.username, password: endpoint.password, auth: auth))
}

// Credential reading and transfer verification share this file with the commands. Split them out when either is next
// changed (issue 136); the credential side changes with issue 063.
/// `environment` and `warn` are parameters so the tests can give the environment and read the warning.
func makeCredential(
    username: String?,
    password urlPassword: String?,
    auth: AuthOptions,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    warn: (String) -> Void = { writeStandardErrorLine("Warning: \($0)") }
) throws -> SMBCredential {
    let givesSecret = urlPassword != nil || auth.ntHash != nil || auth.passwordStdin
        || environment["SMB_PASSWORD"] != nil || environment["SMB_NT_HASH"] != nil
    if auth.usesAnonymousAuthentication {
        guard username?.isEmpty != false, !givesSecret else {
            throw ValidationError("--anonymous cannot be combined with a username, password, or NT hash")
        }
        return .anonymous
    }
    guard let username, !username.isEmpty else {
        // A URL without a user connects anonymously (done/044 keeps that for scripts), and says so: a forgotten user
        // otherwise shows only as the server's refusal, or as an anonymous session the user did not mean (issue 228).
        guard !givesSecret else {
            throw ValidationError("A password or NT hash was given, but the SMB URL has no username (smb://user@host/share)")
        }
        warn("the SMB URL has no username, so smbcli connects anonymously (pass --anonymous to say so)")
        return .anonymous
    }
    if let ntHash = try readNTHash(options: auth, environment: environment) {
        guard urlPassword == nil, !auth.passwordStdin, environment["SMB_PASSWORD"] == nil else {
            throw ValidationError("Use either an NT hash or a password, not both")
        }
        return try SMBCredential(username: username, ntHash: ntHash, domain: auth.domain)
    }
    guard let password = try urlPassword ?? readPassword(options: auth, environment: environment) else {
        throw ValidationError("Set SMB_PASSWORD, SMB_NT_HASH, pass --password-stdin/--nt-hash, or include a password in the SMB URL")
    }
    return SMBCredential(username: username, password: password, domain: auth.domain)
}

private func readNTHash(options: AuthOptions, environment: [String: String]) throws -> [UInt8]? {
    guard let value = options.ntHash ?? environment["SMB_NT_HASH"] else {
        return nil
    }
    return try parseNTHash(value)
}

private func readPassword(options: AuthOptions, environment: [String: String]) throws -> String? {
    if options.passwordStdin {
        // Only when a person types it: a password piped in arrives without being asked for.
        if isatty(STDIN_FILENO) != 0 {
            writeWaitingNotice("Reading the password from stdin; finish with Ctrl-D.")
        }
        guard let password = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) else {
            throw ValidationError("Password from stdin must be valid UTF-8")
        }
        return password.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
    }
    if let envPassword = environment["SMB_PASSWORD"] {
        return envPassword
    }
    // 最終フォールバック: 対話端末でのみ echo を切ってパスワード入力を促す。
    // 自動化 (パイプ/CI) では stdin が TTY でないため発火せず、既存の
    // ValidationError 経路 (SMB_PASSWORD/--password-stdin 等の要求) を維持する。
    if isatty(STDIN_FILENO) != 0 {
        return try promptPasswordInteractively()
    }
    return nil
}

private func promptPasswordInteractively() throws -> String {
    // getpass は /dev/tty から echo 無効で読み、末尾改行を含めない。
    // Glibc/Darwin 双方で利用可能。
    guard let raw = getpass("SMB password: ") else {
        throw ValidationError("Failed to read password from the terminal")
    }
    return String(cString: raw)
}

func parseNTHash(_ value: String) throws -> [UInt8] {
    let hex = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard hex.count == 32 else {
        throw ValidationError("NT hash must be 32 hexadecimal characters")
    }
    var bytes: [UInt8] = []
    bytes.reserveCapacity(16)
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        guard let byte = UInt8(hex[index..<next], radix: 16) else {
            throw ValidationError("NT hash must contain only hexadecimal characters")
        }
        bytes.append(byte)
        index = next
    }
    return bytes
}

func formatTransferProgress(_ progress: SMBTransferProgress) -> String {
    let transferred = formatByteCount(progress.bytesTransferred)
    let speed = "\(formatByteCount(UInt64(max(0, progress.bytesPerSecond))))/s"
    guard let totalBytes = progress.totalBytes else {
        return "transferred \(transferred) at \(speed)"
    }
    let percent: UInt64
    if totalBytes == 0 {
        percent = 100
    } else {
        percent = min(100, progress.bytesTransferred * 100 / totalBytes)
    }
    return "transferred \(transferred) / \(formatByteCount(totalBytes)) (\(percent)%) at \(speed)"
}

private func formatByteCount(_ bytes: UInt64) -> String {
    let units = ["B", "KiB", "MiB", "GiB"]
    var value = Double(bytes)
    var unitIndex = 0
    while value >= 1024, unitIndex < units.count - 1 {
        value /= 1024
        unitIndex += 1
    }
    if unitIndex == 0 {
        return "\(bytes) \(units[unitIndex])"
    }
    return String(format: "%.1f %@", value, units[unitIndex])
}

/// Under `--dry-run` the text line says what would happen (`would download …`); a skip happens either way. The JSON
/// record keeps its shape (issue 227).
func recursiveActionLine(_ action: SMBRecursiveAction, json: Bool, dryRun: Bool = false) -> String {
    guard json else {
        let would = dryRun && action.kind != .skip ? "would " : ""
        return "\(would)\(action.kind.rawValue) \(action.path)"
    }
    // Newline-delimited JSON, matching `watch --json`: keeps stdout machine-parseable
    // when recursive commands run with --json (issues/010).
    let object: [String: String] = ["action": action.kind.rawValue, "path": action.path, "relativePath": action.relativePath]
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
          let line = String(data: data, encoding: .utf8) else {
        // Same shape as batchActionLine's: a record without the path would read as a real action (issue 195 記録 8).
        return "{\"ok\":false,\"error\":\"failed to encode recursive action\"}"
    }
    return line
}

func writeRecursiveAction(_ action: SMBRecursiveAction, json: Bool = false, dryRun: Bool = false) {
    SMBCLIStandardError.shared.writeLine(recursiveActionLine(action, json: json, dryRun: dryRun))
}

/// Counts a recursive command's actions for the summary line, in the form `mget`/`mput` print (`downloaded: 3,
/// skipped: 1`, or `planned: 3` with `--dry-run`), so the same transfer ends the same way from either command (issue 227).
final class RecursiveActionTally: @unchecked Sendable {
    private let lock = NSLock()
    private let counted: SMBRecursiveAction.Kind
    private var count = 0
    private var skipped = 0

    init(counting kind: SMBRecursiveAction.Kind) {
        counted = kind
    }

    func record(_ action: SMBRecursiveAction) {
        lock.withLock {
            if action.kind == counted {
                count += 1
            } else if action.kind == .skip {
                skipped += 1
            }
        }
    }

    /// The summary line, after `--verify` so that it is not printed on a run that fails. It goes on a line of its own:
    /// blanking the progress line instead would glue the two in a log that takes both streams (issue 227).
    func writeSummary(command: String, verb: String, dryRun: Bool, json: Bool) {
        guard let line = summaryLine(command: command, verb: verb, dryRun: dryRun, json: json) else { return }
        SMBCLIStandardError.shared.writeLine(line)
    }

    func summaryLine(command: String, verb: String, dryRun: Bool, json: Bool) -> String? {
        guard !json else { return nil }
        return lock.withLock {
            batchSummaryLine(
                command: command,
                action: dryRun ? "planned" : verb,
                count: count,
                skipped: skipped,
                dryRun: dryRun,
                json: false
            )
        }
    }
}

func parseRange(_ value: String) throws -> SMBReadRange {
    let parts = value.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 2,
          let start = UInt64(parts[0]),
          let end = UInt64(parts[1]),
          end >= start else {
        throw ValidationError("Range must be in a-b form with b >= a")
    }
    let (length, overflow) = (end - start).addingReportingOverflow(1)
    guard !overflow else {
        throw ValidationError("Range \(value) is longer than \(UInt64.max) bytes")
    }
    return SMBReadRange(offset: start, length: length)
}

private func formatDate(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}
