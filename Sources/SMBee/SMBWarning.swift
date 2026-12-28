/// A failure that SMBee absorbed and continued past: a cleanup that did not get through, or a connection it closed on
/// its own. The operation that was running still returns its own result. Some reasons accompany the operation's error
/// instead, such as `one_shot_connection_lost`; see "Warnings" in ErrorsAndCancellation.
public struct SMBWarning: Sendable, Equatable {
    /// A stable identifier, such as `cleanup_close_failed`, for filtering and counting.
    public let reason: String
    /// One line for a log. It carries the error and, when a session is involved, its diagnostic ID; never credentials or file contents.
    public let message: String

    public init(reason: String, message: String) {
        self.reason = reason
        self.message = message
    }
}

/// The values of ``SMBWarning/reason`` that SMBee sends. `reason` stays a `String` in the public API so that a reason
/// added later does not break a caller's exhaustive `switch`.
enum SMBWarningReason: String, CaseIterable, Sendable {
    case cleanupCloseFailed = "cleanup_close_failed"
    case unlockFailed = "unlock_failed"
    case disconnectFailed = "disconnect_failed"
    case keepaliveFailed = "keepalive_failed"
    case cleanupLedgerLimit = "cleanup_ledger_limit"
    case closeBarrierTimeout = "close_barrier_timeout"
    case lsarCloseFailed = "lsar_close_failed"
    case uploadCleanupIncomplete = "upload_cleanup_incomplete"
    case uploadCleanupUnexpected = "upload_cleanup_unexpected"
    case sessionClosedOnFault = "session_closed_on_fault"
    case oneShotConnectionLost = "one_shot_connection_lost"
    case treeCleanupFailed = "tree_cleanup_failed"
    case localCleanupFailed = "local_cleanup_failed"
    case localRestoreFailed = "local_restore_failed"
    case localPermissionsFailed = "local_permissions_failed"
    case socketOptionFailed = "socket_option_failed"
    case socketCloseFailed = "socket_close_failed"
    case transportInvariantBroken = "transport_invariant_broken"
    case dfsFallbackUnexpectedStatus = "dfs_fallback_unexpected_status"
    case watchReconnectFailed = "watch_reconnect_failed"
    case entryNameUndecodable = "entry_name_undecodable"
    case serverSideCopyRefused = "server_side_copy_refused"
    case compoundedReadRefused = "compounded_read_refused"
}

/// Receives ``SMBWarning`` values. SMBee calls it synchronously from whatever thread the failure is noticed on, possibly
/// several at once, from a task's cancellation handler, or from the `deinit` of a session that is let go. Keep it short
/// and thread-safe, and do not wait in it for an SMBee call or a task, or take a lock held where a session is let go.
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
        switch SMBFailureKind(self) {
        case .cancellation, .transportClosed:
            return true
        case .transportTimedOut, .invalidAddress, .connectFailed, .connectionLost, .shareUnavailable, .treeUnavailable, .cleanupFailed,
             .cancelledStatus, .authentication, .notFound, .operationFailed, .unclassified:
            return false
        }
    }
}
