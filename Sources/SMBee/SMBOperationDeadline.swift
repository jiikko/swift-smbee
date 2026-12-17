import Foundation

private final class SMBRecursiveItemTimerFired: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func set() {
        lock.lock()
        fired = true
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fired
    }
}

// The clock and the deadline are a pair, but `SMBSession` takes `deadline` out and compares it with its own clock. Both are
// `ContinuousClock` in production, so they disagree only when a test injects `now`. Add `isExpired(at:)` / `remaining(at:)`
// here when `SMBSession`'s deadline comparison next changes; not on its own, since the deadline path needs smoke (issue 155).
struct SMBOperationContext: Sendable {
    let now: @Sendable () -> ContinuousClock.Instant
    let deadline: ContinuousClock.Instant
}

/// Runs an operation with a cooperative client-side deadline.
///
/// A timeout requests cancellation of the operation task and reports
/// `SMBTransportError.timedOut` after that task finishes. Because cancellation is
/// cooperative, this call may return after the configured duration. It does not roll
/// back local or remote side effects that already completed, except that a non-resume upload or copy tries to delete a
/// destination it created and an `atomicReplace` temporary file (best effort; ``SMBee``, "Existing destinations").
/// Callers should inspect or reconcile destination state before retrying mutating operations.
public enum SMBOperationDeadline {
    /// Absolute monotonic deadline inherited by nested operations and their child tasks.
    @TaskLocal static var operationContext: SMBOperationContext?

    /// Per-task clock seam used by deterministic tests. Child tasks inherit the value, so
    /// callers can exercise a public API's deadline without changing production behavior.
    @TaskLocal static var sleeperForTesting: (@Sendable (Duration) async throws -> Void)?
    @TaskLocal static var operationCancellationObserverForTesting: (@Sendable () -> Void)?

    public static func run<T: Sendable>(
        timeout: Duration?,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let time = SMBSessionMonotonicTime.production()
        let sleeper: @Sendable (Duration) async throws -> Void = sleeperForTesting ?? { duration in
            try await time.sleep(duration)
        }
        return try await run(timeout: timeout, time: time, sleeper: sleeper, operation: operation)
    }

    /// Internal callers that own their clock (session cleanup) pass it explicitly; the public
    /// entry above resolves the per-task test sleeper, so exactly one place picks the clock.
    static func run<T: Sendable>(
        timeout: Duration?,
        sleeper: @escaping @Sendable (Duration) async throws -> Void,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let time = SMBSessionMonotonicTime.production()
        return try await run(timeout: timeout, time: time, sleeper: sleeper, operation: operation)
    }

    /// `run` for one item of a recursive operation (`perFileTimeout`). Its own deadline running out cancels the item and
    /// throws `SMBRecursiveItemTimedOut`, so the item is recorded; a request timeout or the operation's deadline stays
    /// `SMBTransportError.timedOut` and ends the operation (issue 190).
    ///
    /// The item's deadline is not put into `operationContext`: each request records that deadline, and a request cancelled
    /// past it ends the connection at once instead of waiting `wireDrainGrace` for its final response. The items share one
    /// session (issue 126), so that would end the run at the first item that ran out. A server that does not answer the
    /// cancelled requests still ends the connection (`wireDrainGrace`, or the cleanup timeout for a READ or WRITE), and
    /// the item returns only once its cancelled requests have ended.
    static func runRecursiveItem<T: Sendable>(
        timeout: Duration?,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard let timeout else {
            return try await operation()
        }
        let time = SMBSessionMonotonicTime.production()
        let base: @Sendable (Duration) async throws -> Void = sleeperForTesting ?? { duration in
            try await time.sleep(duration)
        }
        let fired = SMBRecursiveItemTimerFired()
        let sleeper: @Sendable (Duration) async throws -> Void = { duration in
            try await base(duration)
            fired.set()
        }
        do {
            return try await cancelling(after: timeout, sleeper: sleeper, operation: operation)
        } catch SMBTransportError.timedOut where fired.value {
            throw SMBRecursiveItemTimedOut()
        }
    }

    private static func boundedContext(
        timeout: Duration,
        time: SMBSessionMonotonicTime
    ) -> SMBOperationContext {
        let inherited = operationContext
        let now = inherited?.now ?? time.now
        let candidate = now().advanced(by: timeout)
        let deadline = inherited.map { min($0.deadline, candidate) } ?? candidate
        return SMBOperationContext(now: now, deadline: deadline)
    }

    static func run<T: Sendable>(
        timeout: Duration?,
        time: SMBSessionMonotonicTime,
        sleeper: @escaping @Sendable (Duration) async throws -> Void,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard let timeout else {
            return try await operation()
        }
        let context = boundedContext(timeout: timeout, time: time)
        return try await $operationContext.withValue(context) {
            try await cancelling(after: timeout, sleeper: sleeper, operation: operation)
        }
    }

    /// Cancels `operation` when `sleeper(timeout)` returns and then throws `SMBTransportError.timedOut`.
    private static func cancelling<T: Sendable>(
        after timeout: Duration,
        sleeper: @escaping @Sendable (Duration) async throws -> Void,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let cancellationObserver = operationCancellationObserverForTesting
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                guard let cancellationObserver else {
                    return try await operation()
                }
                return try await withTaskCancellationHandler {
                    try await operation()
                } onCancel: {
                    cancellationObserver()
                }
            }
            group.addTask {
                try await sleeper(timeout)
                throw SMBTransportError.timedOut
            }

            guard let result = try await group.next() else {
                throw CancellationError()
            }
            group.cancelAll()
            return result
        }
    }
}
