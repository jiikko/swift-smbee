import Foundation
import XCTest
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// A named pipe that lets go of a reader who waits for a writer, and remembers it: a test that looks for that wait would hang
/// on it. A reader who opens the pipe without waiting is gone too soon to be noticed.
final class SMBWatchedNamedPipe: @unchecked Sendable {
    let path: String
    private let condition = NSCondition()
    private var isWatching = true
    private var hadReader: Bool?

    init(in directory: URL) throws {
        path = directory.appendingPathComponent("pipe").path
        guard mkfifo(path, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        Thread.detachNewThread { [self] in watch() }
    }

    /// Ends the watch.
    func hadWaitingReader() -> Bool {
        condition.withLock {
            isWatching = false
            while true {
                if let hadReader { return hadReader }
                condition.wait()
            }
        }
    }

    private func watch() {
        var hadReader = false
        while condition.withLock({ isWatching }) {
            // Refused while nobody has the pipe open for reading.
            let writer = open(path, O_WRONLY | O_NONBLOCK)
            if writer >= 0 {
                hadReader = true
                close(writer)
            } else if errno == ENOENT {
                // The test ended without asking.
                break
            }
            usleep(1_000)
        }
        condition.withLock {
            self.hadReader = hadReader
            condition.broadcast()
        }
    }
}

extension SMBeeTestCase {
    /// The path of a terminal at which Ctrl-D was typed, so that reading it finds an end instead of waiting for a line.
    func makeEndedTerminal() throws -> String {
        var keyboard: Int32 = -1
        var terminal: Int32 = -1
        guard openpty(&keyboard, &terminal, nil, nil, nil) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // The terminal stays open too, so that what was typed is still there for the next one who opens it.
        addTeardownBlock { [keyboard, terminal] in
            close(keyboard)
            close(terminal)
        }
        // Each read takes one.
        let typed = [UInt8](repeating: 4, count: 16)
        XCTAssertEqual(write(keyboard, typed, typed.count), typed.count)
        return String(cString: try XCTUnwrap(ttyname(terminal)))
    }
}
