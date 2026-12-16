import ArgumentParser
import Dispatch
import Foundation
import SMBee

/// Ctrl-C cancels the running command instead of ending the process, so the library's cleanup runs (issue 173):
/// a download removes its temporary file when its task is cancelled, and the error paths close the transport.
/// The cleanup gets `cleanupLimit`; the limit or a second Ctrl-C ends the process without waiting for it, and waits for
/// its own message at most `reportLimit`.
///
/// Every way out ends with SIGINT itself (`smbcliTerminateByInterrupt`), not `exit(130)`: a shell stops a loop such as
/// `for f in *; do smbcli get …; done` only when the child died of SIGINT, and `$?` still reads 130.
final class SMBCLIInterruption: @unchecked Sendable {
    enum ForcedExit: Equatable {
        case secondInterrupt
        case cleanupTimedOut
    }

    static let cleanupLimit: DispatchTimeInterval = .seconds(5)
    /// How long an exit after Ctrl-C waits for the notice and its own report. Both wait for the output lock, which a write
    /// to a stdout pipe that nobody reads holds forever (issue 264); the exit must not wait with them.
    static let reportLimit: DispatchTimeInterval = .seconds(1)

    private let lock = NSLock()
    private var interrupts = 0
    private var task: Task<Void, Error>?
    private let jsonOutput: Bool
    private let forceExit: @Sendable (ForcedExit) -> Void
    private let scheduleExit: @Sendable (DispatchTimeInterval, @escaping @Sendable () -> Void) -> Void
    private let writeNotice: @Sendable (String) -> Void
    // The handler may block in a task's cancellation handler (a download removing its temporary file on a mount that
    // does not answer), so it does not run on the main queue, and the scheduled exit runs on yet another queue.
    private let signalQueue = DispatchQueue(label: "smbcli.interrupt")
    // The notice waits for the output lock (issue 264), so it is written on its own queue: the signal queue stays free for
    // a second Ctrl-C. What is written after it (main's error, a forced exit's report) first waits for this queue, within
    // `reportLimit`, so the notice still comes first.
    private let noticeQueue: DispatchQueue

    /// `reportForcedExit` and `terminate` replace what the forced exit that `forceExit` leaves out does (tests).
    init(
        jsonOutput: Bool,
        forceExit: (@Sendable (ForcedExit) -> Void)? = nil,
        scheduleExit: @escaping @Sendable (DispatchTimeInterval, @escaping @Sendable () -> Void) -> Void = { delay, exit in
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: exit)
        },
        writeNotice: @escaping @Sendable (String) -> Void = { writeStandardError($0) },
        reportForcedExit: (@Sendable (ForcedExit) -> Void)? = nil,
        terminate: @escaping @Sendable () -> Void = { smbcliTerminateByInterrupt() }
    ) {
        let noticeQueue = DispatchQueue(label: "smbcli.interrupt.notice")
        let report = reportForcedExit ?? { SMBCLIInterruption.reportForcedExit($0, jsonOutput: jsonOutput) }
        self.jsonOutput = jsonOutput
        self.noticeQueue = noticeQueue
        self.forceExit = forceExit ?? { reason in
            smbcliWait(atMost: SMBCLIInterruption.reportLimit) {
                noticeQueue.sync {}
                report(reason)
            }
            terminate()
        }
        self.scheduleExit = scheduleExit
        self.writeNotice = writeNotice
    }

    /// Lets the notice of a Ctrl-C come out before what the caller writes next, waiting at most `reportLimit`.
    func waitForNotice() {
        let queue = noticeQueue
        smbcliWait(atMost: Self.reportLimit) { queue.sync {} }
    }

    var wasInterrupted: Bool {
        lock.withLock { interrupts > 0 }
    }

    /// Runs `operation` in a task that Ctrl-C cancels. SIGINT stays ignored after it returns: the caller exits right after.
    /// A process started with SIGINT ignored (a background job of a non-interactive script) keeps ignoring it.
    func run(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        let inherited = signal(SIGINT, SIG_IGN)
        if smbcliSameSignalHandler(inherited, SIG_IGN) {
            try await operation()
            return
        }
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
        source.setEventHandler { [self, source] in
            // Two Ctrl-C before the handler runs arrive as one event with data 2.
            for _ in 0..<max(1, source.data) {
                receiveInterrupt()
            }
        }
        source.resume()
        defer { source.cancel() }
        try await adopt(Task { try await operation() }).value
    }

    /// A Ctrl-C that arrived before the task existed cancels it here.
    func adopt(_ task: Task<Void, Error>) -> Task<Void, Error> {
        let interrupted = lock.withLock {
            self.task = task
            return interrupts > 0
        }
        if interrupted {
            task.cancel()
        }
        return task
    }

    func receiveInterrupt() {
        let (count, task) = lock.withLock {
            interrupts += 1
            return (interrupts, self.task)
        }
        guard count == 1 else {
            forceExit(.secondInterrupt)
            return
        }
        // Scheduled before what can block: the cancel, whose handlers run here, and the notice, which waits for the output
        // lock (issue 264).
        scheduleExit(Self.cleanupLimit) { [forceExit = self.forceExit] in forceExit(.cleanupTimedOut) }
        if !jsonOutput {
            noticeQueue.async { [writeNotice] in
                writeNotice("Interrupted: cleaning up (press Ctrl-C again to exit now)\n")
            }
        }
        task?.cancel()
    }

    static func reportForcedExit(_ reason: ForcedExit, jsonOutput: Bool) {
        if jsonOutput {
            writeStandardError(((try? errorJSONString(SMBCLIInterrupted())) ?? "{\"ok\":false,\"error\":\"interrupted\"}") + "\n")
            return
        }
        switch reason {
        case .secondInterrupt:
            writeStandardError("Interrupted again: exiting without waiting for the cleanup\n")
        case .cleanupTimedOut:
            writeStandardError("Interrupted: the cleanup did not finish within 5 seconds; exiting\n")
        }
    }
}

/// Runs `work` on another thread and returns when it finishes or after `limit`, whichever comes first; `work` goes on
/// running past the limit.
func smbcliWait(atMost limit: DispatchTimeInterval, for work: @escaping @Sendable () -> Void) {
    let finished = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        work()
        finished.signal()
    }
    _ = finished.wait(timeout: .now() + limit)
}

/// Whether the command line asked for JSON output, for an error raised before the command was parsed (issue 221).
/// docs/smbcli-json.md promises a JSON error whenever `--json` is given, a parse error included. A `--json` after `--`
/// is a positional value; ArgumentParser does not take `--json` as the value of an option, so no other case is skipped.
func smbcliJSONOutputRequested(in arguments: [String] = CommandLine.arguments) -> Bool {
    arguments.prefix { $0 != "--" }.contains("--json")
}

/// A command with a `--json` flag. Once parsing succeeded, the error form follows the parsed value
/// (`SMBCLIParsedCommand.jsonOutput`), not the command line.
protocol SMBCLIJSONOutputCommand {
    var json: Bool { get }
}

extension Probe: SMBCLIJSONOutputCommand {}
extension List: SMBCLIJSONOutputCommand {}
extension Shares: SMBCLIJSONOutputCommand {}
extension Dfs: SMBCLIJSONOutputCommand {}
extension Stat: SMBCLIJSONOutputCommand {}
extension Readlink: SMBCLIJSONOutputCommand {}
extension DiskFree: SMBCLIJSONOutputCommand {}
extension Sparse: SMBCLIJSONOutputCommand {}
extension ByteRangeLock: SMBCLIJSONOutputCommand {}
extension ACL: SMBCLIJSONOutputCommand {}
extension SetACL: SMBCLIJSONOutputCommand {}
extension Get: SMBCLIJSONOutputCommand {}
extension MGet: SMBCLIJSONOutputCommand {}
extension MakeDirectory: SMBCLIJSONOutputCommand {}
extension Put: SMBCLIJSONOutputCommand {}
extension MPut: SMBCLIJSONOutputCommand {}
extension Move: SMBCLIJSONOutputCommand {}
extension Copy: SMBCLIJSONOutputCommand {}
extension Remove: SMBCLIJSONOutputCommand {}
extension Watch: SMBCLIJSONOutputCommand {}

func smbcliSameSignalHandler<Handler>(_ lhs: Handler, _ rhs: Handler) -> Bool {
    withUnsafeBytes(of: lhs) { left in
        withUnsafeBytes(of: rhs) { right in left.elementsEqual(right) }
    }
}

/// Ends the process by SIGINT's own default action. Does not flush stdio: the caller flushes what it means to keep, and the
/// forced exits must end even when stdout is a pipe nobody reads.
func smbcliTerminateByInterrupt() -> Never {
    signal(SIGINT, SIG_DFL)
    // Linux's dispatch blocks SIGINT for its signal source; a blocked SIGINT would stay pending instead of ending the process.
    var interrupt = sigset_t()
    sigemptyset(&interrupt)
    sigaddset(&interrupt, SIGINT)
    pthread_sigmask(SIG_UNBLOCK, &interrupt, nil)
    raise(SIGINT)
    _exit(SMBCLIExitCode.interrupted)
}

/// The error `smbcli` reports for a command that Ctrl-C stopped, whatever the cancelled operation threw.
struct SMBCLIInterrupted: Error, CustomStringConvertible {
    var description: String { "interrupted" }
}

/// A command whose normal way to end is Ctrl-C (`watch`): it exits 0 when interrupted, whatever the cancelled task threw.
protocol SMBCLIStopsOnInterrupt {}

/// Lets the parsed command, which is not `Sendable`, run in the task that `SMBCLIInterruption` cancels.
/// Only that task touches it.
final class SMBCLIParsedCommand: @unchecked Sendable {
    private var command: ParsableCommand

    init(_ command: ParsableCommand) {
        self.command = command
    }

    var stopsOnInterrupt: Bool {
        command is SMBCLIStopsOnInterrupt
    }

    var jsonOutput: Bool {
        (command as? SMBCLIJSONOutputCommand)?.json ?? false
    }

    func run() async throws {
        if var asyncCommand = command as? AsyncParsableCommand {
            try await asyncCommand.run()
        } else {
            try command.run()
        }
    }
}
