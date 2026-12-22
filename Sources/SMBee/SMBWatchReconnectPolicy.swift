import Foundation

/// One watch on one generation. The wire reader marks it synchronously before it can deliver a later disconnect;
/// the facade reads it only after that watch returns. Concurrent watches never share this state.
final class SMBWatchSubscriptionAcceptance: @unchecked Sendable {
    private let lock = NSLock()
    private let now: @Sendable () -> ContinuousClock.Instant
    private var accepted: ContinuousClock.Instant?

    init(now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.now = now
    }

    /// Keeps the first acceptance: a subscription's age runs from when the server first took it.
    func markAccepted() {
        let instant = now()
        lock.withLock { if accepted == nil { accepted = instant } }
    }

    var acceptedAt: ContinuousClock.Instant? {
        lock.withLock { accepted }
    }
}

// The two failure stages intentionally have different dispositions. This policy owns neither a session nor a Task.
enum SMBWatchReconnectPolicy {
    /// Whether a failed reconnect is tried again after a backoff, or its error propagates at once (issue 189). Kept apart
    /// from the one-shot retry (`isSMBConnectionLoss`, issue 191): a server that refuses connections while it restarts is
    /// what this backoff waits out.
    ///
    /// `.invalidAddress` is tried again: whether macOS's getaddrinfo answers `EAI_AGAIN` (`.connectFailed`) or
    /// `EAI_NONAME` (`.invalidAddress`) while offline has not been measured, and a watch should outlive a Wi-Fi switch.
    /// Once that is measured as `EAI_AGAIN`, `.invalidAddress` can propagate at once.
    ///
    /// A status from the server propagates at once, `.notFound` (STATUS_BAD_NETWORK_NAME on TREE_CONNECT) and
    /// `.operationFailed` included, as issue 189 decided: only the connection itself is waited out. A server still
    /// starting could answer BAD_NETWORK_NAME before its shares are published; that has not been observed. To retry
    /// these too, first capture such a server answering it during a restart.
    static func isReconnectFailureRetryable(_ error: Error) -> Bool {
        switch SMBFailureKind(error) {
        case .transportClosed, .transportTimedOut, .connectFailed, .connectionLost, .shareUnavailable, .invalidAddress:
            return true
        case .treeUnavailable, .cleanupFailed, .cancelledStatus, .authentication, .notFound, .operationFailed,
             .cancellation, .unclassified:
            return false
        }
    }

    /// Connection-loss errors that justify a watch reconnect (vs. propagating). `.shareUnavailable`
    /// (STATUS_NETWORK_NAME_DELETED) reconnects: a share that was only dropped comes back with the session, and one that
    /// was removed makes the reconnect's TREE_CONNECT fail with a status that `isReconnectFailureRetryable` propagates.
    static func isSubscriptionFailureReconnectable(_ error: Error) -> Bool {
        switch SMBFailureKind(error) {
        case .transportClosed, .transportTimedOut, .connectFailed, .connectionLost, .shareUnavailable:
            return true
        case .invalidAddress, .treeUnavailable, .cleanupFailed, .cancelledStatus, .authentication, .notFound,
             .operationFailed, .cancellation, .unclassified:
            return false
        }
    }

    /// How long an accepted resubscription must last before its loss starts a fresh budget (issue 310). A shorter one counts
    /// as a failure, so a server that accepts CHANGE_NOTIFY and drops at once cannot keep the watch reconnecting without a
    /// wait or a limit. It is short (user decision 2026-12-22) because a quiet watch on a session whose receive timeout is
    /// below it is lost at every timeout and now ends after `maxReconnectAttempts` of them; ContinuousClock counts a
    /// system sleep, so a watch accepted before a sleep is not short after the wake.
    static let shortestStableSubscription: Duration = .seconds(10)

    static func isShortLived(acceptedAt: ContinuousClock.Instant, lostAt: ContinuousClock.Instant) -> Bool {
        lostAt - acceptedAt < shortestStableSubscription
    }

    /// The wait after the `failures`-th consecutive failed reconnect of a watch: 2s doubled each time, at most 30s.
    static func backoff(afterFailures failures: Int) -> Duration {
        let exponent = min(max(failures - 1, 0), 4)
        return min(.seconds(2 << exponent), .seconds(30))
    }
}
