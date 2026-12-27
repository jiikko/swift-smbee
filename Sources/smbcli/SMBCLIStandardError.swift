import Foundation
import SMBee
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The one writer of smbcli's stderr and stdout. `TransferProgressWriter` keeps a progress line open with `\r` and no
/// newline; a warning, an error or an interrupt message written while it is open starts on a line of its own (issue 253).
/// Text goes out through `SMBCLIOutput.terminalSafeLine` / `terminalSafeText`, so a name the server chose cannot drive
/// the terminal (issue 167); only `writeData` (a file's bytes for `cat`) is written as it is.
///
/// What goes to stderr has the passwords that `SMBCLITypedPasswords` finds on the command line hidden (issue 349). What goes
/// to stdout has not: the lines of a `get -r` say where the files went, and a mistyped URL that it takes for a local
/// directory (`smb//user:password@nas/share`) is the name of that directory.
///
/// Each write is one sink call made under the lock, so a write from another thread (the progress queue, the interrupt
/// notice queue, the warning handler) cannot land between the newline and the text.
final class SMBCLIStandardError: @unchecked Sendable {
    static let shared = SMBCLIStandardError(
        standardError: { FileHandle.standardError.write(Data($0.utf8)) },
        standardOutput: { FileHandle.standardOutput.write($0) },
        standardOutputSharesStandardError: smbcliStandardStreamsShareAFile(),
        standardErrorIsTerminal: isatty(STDERR_FILENO) != 0,
        typedPasswords: .ofThisProcess
    )

    private let lock = NSLock()
    private var progressLineOpen = false
    private let standardError: @Sendable (String) -> Void
    private let standardOutput: @Sendable (Data) -> Void
    /// When stdout goes elsewhere (a file, a pipe), a stdout line does not land on the progress line, and closing the
    /// line for it would make the progress scroll one line per file instead of rewriting itself.
    private let standardOutputSharesStandardError: Bool
    private let standardErrorIsTerminal: Bool

    init(
        standardError: @escaping @Sendable (String) -> Void,
        standardOutput: @escaping @Sendable (Data) -> Void,
        standardOutputSharesStandardError: Bool,
        standardErrorIsTerminal: Bool,
        typedPasswords: SMBCLITypedPasswords
    ) {
        self.standardError = { standardError(typedPasswords.hidden(in: $0)) }
        self.standardOutput = standardOutput
        self.standardOutputSharesStandardError = standardOutputSharesStandardError
        self.standardErrorIsTerminal = standardErrorIsTerminal
    }

    /// Only a person at a terminal is told what smbcli waits for: a script reading stderr through a pipe or a CI log
    /// gets the same lines as before (issue 229, ユーザー決定 2026-12-17).
    func writeWaitingNotice(_ line: String) {
        guard standardErrorIsTerminal else { return }
        writeErrorLine(line)
    }

    func writeProgress(_ text: String) {
        lock.withLock {
            standardError("\r" + SMBCLIOutput.terminalSafeLine(text))
            progressLineOpen = true
        }
    }

    func endProgressLine() {
        lock.withLock {
            guard progressLineOpen else { return }
            standardError("\n")
            progressLineOpen = false
        }
    }

    func write(_ text: String) {
        lock.withLock {
            standardError((progressLineOpen ? "\n" : "") + SMBCLIOutput.terminalSafeText(text))
            progressLineOpen = false
        }
    }

    /// One line of stderr; a line break inside `line` is escaped like any other control.
    func writeErrorLine(_ line: String) {
        write(SMBCLIOutput.terminalSafeLine(line) + "\n")
    }

    /// One line of stdout; a line break inside `line` is escaped like any other control.
    func writeLine(_ line: String) {
        writeStandardOutput(Data((SMBCLIOutput.terminalSafeLine(line) + "\n").utf8))
    }

    /// A JSON document (one line, or pretty-printed) and its trailing newline.
    func writeJSON(_ json: String) {
        writeStandardOutput(Data((SMBCLIOutput.terminalSafeText(json) + "\n").utf8))
    }

    /// Bytes that are the output itself (a file's content), written as they are.
    func writeData(_ data: Data) {
        writeStandardOutput(data)
    }

    private func writeStandardOutput(_ data: Data) {
        lock.withLock {
            if progressLineOpen && standardOutputSharesStandardError {
                standardError("\n")
                progressLineOpen = false
            }
            standardOutput(data)
        }
    }
}

/// Whether fds 1 and 2 are the same file (a terminal both streams print to). When either `fstat` fails, it answers
/// true: an extra line break is easier to read than an action line glued to a progress line.
func smbcliStandardStreamsShareAFile() -> Bool {
    var output = stat()
    var error = stat()
    guard fstat(STDOUT_FILENO, &output) == 0, fstat(STDERR_FILENO, &error) == 0 else { return true }
    return output.st_dev == error.st_dev && output.st_ino == error.st_ino
}

/// Text that is already split into lines by its writer (a failure report, a usage message, a JSON document).
func writeStandardError(_ string: String) {
    SMBCLIStandardError.shared.write(string)
}

/// One line of stderr; a line break inside `line` is escaped like any other control.
func writeStandardErrorLine(_ line: String) {
    SMBCLIStandardError.shared.writeErrorLine(line)
}

func writeWaitingNotice(_ line: String) {
    if let sink = SMBCLIWaitingNoticeTestOverride.sink {
        sink(line)
        return
    }
    SMBCLIStandardError.shared.writeWaitingNotice(line)
}

/// Commands write to the process's stderr, whose terminal check a test cannot change; a test that runs a command
/// in process sets this to see which notices it asks for.
enum SMBCLIWaitingNoticeTestOverride {
    nonisolated(unsafe) static var sink: (@Sendable (String) -> Void)?
}

/// `share/path` as a person reads it in a notice.
func noticePath(share: String, path: String) -> String {
    path.isEmpty ? share : "\(share)/\(path)"
}

func printLine(_ line: String) {
    SMBCLIStandardError.shared.writeLine(line)
}

func printJSON(_ json: String) {
    SMBCLIStandardError.shared.writeJSON(json)
}
