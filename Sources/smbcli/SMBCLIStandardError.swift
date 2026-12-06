import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The one writer of smbcli's stderr. `TransferProgressWriter` keeps a progress line open with `\r` and no newline; a
/// warning, an error or an interrupt message written while it is open starts on a line of its own (issue 253).
///
/// Each write is one sink call made under the lock, so a write from another thread (the progress queue, the signal
/// queue, the warning handler) cannot land between the newline and the text.
final class SMBCLIStandardError: @unchecked Sendable {
    static let shared = SMBCLIStandardError(
        standardError: { FileHandle.standardError.write(Data($0.utf8)) },
        standardOutput: { FileHandle.standardOutput.write(Data($0.utf8)) },
        standardOutputSharesStandardError: smbcliStandardStreamsShareAFile()
    )

    private let lock = NSLock()
    private var progressLineOpen = false
    private let standardError: @Sendable (String) -> Void
    private let standardOutput: @Sendable (String) -> Void
    /// When stdout goes elsewhere (a file, a pipe), a stdout line does not land on the progress line, and closing the
    /// line for it would make the progress scroll one line per file instead of rewriting itself.
    private let standardOutputSharesStandardError: Bool

    init(
        standardError: @escaping @Sendable (String) -> Void,
        standardOutput: @escaping @Sendable (String) -> Void,
        standardOutputSharesStandardError: Bool
    ) {
        self.standardError = standardError
        self.standardOutput = standardOutput
        self.standardOutputSharesStandardError = standardOutputSharesStandardError
    }

    func writeProgress(_ text: String) {
        lock.withLock {
            standardError("\r" + text)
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
            standardError((progressLineOpen ? "\n" : "") + text)
            progressLineOpen = false
        }
    }

    func writeStandardOutput(_ text: String) {
        lock.withLock {
            if progressLineOpen && standardOutputSharesStandardError {
                standardError("\n")
                progressLineOpen = false
            }
            standardOutput(text)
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

func writeStandardError(_ string: String) {
    SMBCLIStandardError.shared.write(string)
}
