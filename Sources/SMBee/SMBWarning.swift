/// A failure that SMBee absorbed and continued past: a cleanup that did not get through, or a connection it closed on
/// its own. The operation that was running still returns its own result; the warning is the only place the failure shows.
public struct SMBWarning: Sendable, Equatable {
    /// A stable identifier, such as `cleanup_close_failed`, for filtering and counting.
    public let reason: String
    /// One line for a log. It carries the session's diagnostic ID and the error, never credentials or file contents.
    public let message: String

    public init(reason: String, message: String) {
        self.reason = reason
        self.message = message
    }
}

/// Receives ``SMBWarning`` values. SMBee calls it synchronously from whatever thread the failure is noticed on, possibly
/// several at once, so keep it short and thread-safe.
public typealias SMBWarningHandler = @Sendable (SMBWarning) -> Void

/// The handler that ``SMBClient/withWarningHandler(_:isolation:operation:)`` sets for the sessions built inside it.
/// Read once, where a session is built (`SMBClient.resolvedWarningHandler`); a session keeps what it read, so its detached
/// cleanup tasks, which do not inherit task-local values, still report to it.
enum SMBWarningContext {
    @TaskLocal static var handler: SMBWarningHandler?
}

extension SMBClient {
    /// Sends the warnings of the sessions that `operation` builds to `handler`: those of the one-shot APIs, and those of
    /// a ``connect(host:port:share:credential:timeout:requestTimeout:securityPolicy:makeTransport:warningHandler:)``
    /// called without its own `warningHandler`. A session keeps the handler it was built with, so it goes on reporting to
    /// `handler` after `operation` returns, and a later `withWarningHandler` around a call on it does not change that.
    public static func withWarningHandler<T>(
        _ handler: @escaping SMBWarningHandler,
        isolation: isolated (any Actor)? = #isolation,
        operation: () async throws -> T
    ) async rethrows -> T {
        try await SMBWarningContext.$handler.withValue(handler) { try await operation() }
    }

    /// `explicit` wins over the task-local handler.
    static func resolvedWarningHandler(_ explicit: SMBWarningHandler?) -> SMBWarningHandler? {
        explicit ?? SMBWarningContext.handler
    }
}

extension SMBee {
    /// See ``SMBClient/withWarningHandler(_:isolation:operation:)``.
    public static func withWarningHandler<T>(
        _ handler: @escaping SMBWarningHandler,
        isolation: isolated (any Actor)? = #isolation,
        operation: () async throws -> T
    ) async rethrows -> T {
        try await SMBClient.withWarningHandler(handler, isolation: isolation, operation: operation)
    }
}

extension Error {
    /// A failure that teardown expects and that a warning would only repeat: the caller cancelled, or the connection is
    /// already gone (its loss reaches the caller as the operation's own error). A timeout is not one of them: it leaves a
    /// handle in the session's retirement ledger.
    var isExpectedDuringCleanup: Bool {
        if self is CancellationError { return true }
        switch self as? SMBTransportError {
        case .connectionClosed?, .socketFailure?:
            return true
        default:
            return false
        }
    }
}
