import Foundation

/// What one session reports about itself: its warnings to the caller, and the lines of its debug and perf logs.
///
/// It holds no part of the session, so it can report after the session is gone: the `deinit` of a session closes the
/// transport, and that close may still fail.
struct SMBSessionDiagnostics: Sendable {
    private static let sessionNumberLock = NSLock()
    nonisolated(unsafe) private static var nextSessionNumber: UInt64 = 1

    /// Tells the sessions of one process apart in the warnings and in the `[warn]`, `[upload]` and `[wire]` lines. A counter
    /// in base 36 rather than a UUID: short, not a secret, never the same twice in a process, and the same in every run.
    let sessionId: String
    let debugLogger: SMBSessionDebugLogger
    private let warningHandler: SMBWarningHandler?

    init(debugLogger: SMBSessionDebugLogger, warningHandler: SMBWarningHandler?) {
        sessionId = Self.sessionNumberLock.withLock {
            defer { Self.nextSessionNumber += 1 }
            return String(Self.nextSessionNumber, radix: 36)
        }
        self.debugLogger = debugLogger
        self.warningHandler = warningHandler
    }

    // Carries the error's free text. SMBee's own errors hold no path, but a caller's transport or credential provider can throw
    // text with a path or a secret, which then reaches warnings and debug logs. Limit `error=` to the type and fixed values
    // (status) when the warning formatter next changes or such a leak is reported (issue 195).
    static func describe(_ error: Error) -> String {
        let description = String(describing: error).replacingOccurrences(of: "\n", with: " ")
        return "\(String(reflecting: type(of: error))): \(description)"
    }

    /// How a line names a file. Never by its path: the perf log is what gets attached to bug reports.
    static func fileIdPrefix(_ fileId: [UInt8]) -> String {
        fileId.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// A `[wire]` line of the perf log.
    func wire(_ event: String, _ detail: @autoclosure () -> String) {
        SMBPerfLog.line("[wire] \(event) session=\(sessionId) \(detail())")
    }

    /// Reports a failure that the session absorbed (issue 187). `detail` is `key=value` pairs; this adds the session ID
    /// and `error`. Also written to the debug and perf logs, so `SMBEE_DEBUG` / `SMBEE_PERF=1` show it without a handler.
    func warn(_ reason: SMBWarningReason, _ detail: String = "", error: Error? = nil) {
        var message = "\(reason.rawValue) session=\(sessionId)"
        if !detail.isEmpty { message += " \(detail)" }
        if let error { message += " error=\(Self.describe(error))" }
        send(reason, message: message, logLine: "[warn] \(message)")
    }

    /// A failed upload's cleanup did not end as planned. With `leftBehind`, a temporary file or a partly written destination
    /// may remain on the server. A temporary file is named by its `.smbee-<UUID>.tmp` name, without the directory.
    func warnUploadCleanup(step: String, fileId: [UInt8], temporaryPath: String?, error: Error?, leftBehind: Bool = true) {
        var line = "[upload] \(leftBehind ? "cleanup_incomplete" : "cleanup_unexpected") session=\(sessionId)"
        line += " step=\(step) file=\(Self.fileIdPrefix(fileId))"
        if let temporaryPath, let name = SMBPathSeparator.split(temporaryPath, kind: .backslash).last {
            line += " temporary=\(name)"
        }
        line += " error=\(error.map(Self.describe) ?? "none")"
        send(leftBehind ? .uploadCleanupIncomplete : .uploadCleanupUnexpected, message: line, logLine: line)
    }

    private func send(_ reason: SMBWarningReason, message: String, logLine: String) {
        warningHandler?(SMBWarning(reason: reason.rawValue, message: message))
        debugLogger.line(logLine)
        if SMBPerfLog.effectiveIsEnabled {
            SMBPerfLog.line(logLine)
        }
    }
}
