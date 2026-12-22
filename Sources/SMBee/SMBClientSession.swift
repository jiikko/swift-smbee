import Foundation

enum SMBClientCloseEvent: Sendable, Equatable {
    case joinedExistingCleanup
    case returnedWithoutJoining
}

/// When the destination already exists, download and upload write over it unless `overwrite: false` is passed, while copy
/// and rename fail unless asked to replace it: see ``SMBee`` ("Existing destinations").
public actor SMBClientSession {
    private static let closeSetupTimeout: Duration = .seconds(5)

    // Both prefix APIs share this bound. readPrefix needs it because it retains the complete
    // result. For withPrefixReadStream it keeps the prefix API from being used as an unbounded
    // download (issues/070): prefix reads are for small heads (the obaket thumbnail consumer reads
    // at most 4 MiB), and larger reads belong to withReadStream(range:). It does not bound how
    // long the handle stays open — a slow onChunk or server does; only a caller deadline does.
    // `readPrefix` and `withPrefixReadStream` each check this before sending anything (with different messages), and the shared
    // `SMBClient.prefixRead` does not. When the two entries become one, move the check to the start of the shared path, still
    // before the CREATE (issue 155).
    static let maxPrefixReadLength: UInt64 = 64 * 1024 * 1024

    /// Everything needed to rebuild a dropped connection for opt-in watch resubscribe.
    /// Only sessions created via `connect(...)` carry this; `withTree`-derived sessions do not.
    struct ReconnectInfo: Sendable {
        let host: String
        let port: UInt16
        let share: String
        let credentialProvider: SMBCredentialProvider
        let makeTransport: @Sendable () -> SMBTransport
        let requestTimeout: Duration?
        let requestTimeoutSleeper: @Sendable (Duration) async throws -> Void
        let securityPolicy: SMBSecurityPolicy
        let warningHandler: SMBWarningHandler?
    }

    private var liveSession: SMBSession
    private var treeId: UInt32
    private let facadeOwner = SMBFacadeOwnerAllocator.make()
    private var childTrees: [UUID: SMBClientTreeSession] = [:]
    private var treeSetupSessions: [UUID: SMBSession] = [:]
    private let reconnectInfo: ReconnectInfo?
    private var keepAliveTask: Task<Void, Never>?
    private var isClosed = false
    /// Published in the same synchronous section as `isClosed = true`, so a concurrent `close()` always finds the
    /// shared cleanup to join (issue 208). The preparation (registering the facade and setting each child Tree's close
    /// intent) is a separate task: a `close()` called inside an operation lease returns without joining the cleanup, and
    /// it must still return only after the children refuse new operations, since the harness stops admission only once
    /// the close worker reaches `closeFacade`.
    private var closePreparationTask: Task<Void, Never>?
    private var closeTask: Task<Void, Never>?
    private var closePreparationHookForTesting: (@Sendable () async -> Void)?
    private var withTreeBeforeLeaseHookForTesting: (@Sendable () async -> Void)?
    private var closeSetupDeadlineTask: Task<Void, Never>?
    private var closeSetupDrainWaiterID: UUID?
    private var closeSetupDrainContinuation: CheckedContinuation<Void, Never>?
    private var closeSetupDeadlineExpired = false
    private let closeSetupDeadlineSleeper: @Sendable (Duration) async throws -> Void
    private let keepAliveSleeper: @Sendable (Duration) async throws -> Void
    private let reconnectBackoffSleeper: @Sendable (Duration) async throws -> Void
    /// Ages a watch's accepted resubscription (issue 310). Tests pass a clock they move.
    private let watchClock: @Sendable () -> ContinuousClock.Instant
    /// The waits between a watch's failed reconnects, one per watch. `close()` cancels them so a closed session does not
    /// keep a watch task alive for the rest of a backoff.
    private var reconnectBackoffTasks: [UUID: Task<Void, Error>] = [:]
    private var sessionGeneration: UInt64 = 0
    private var reconnectTask: Task<Void, Never>?
    private var reconnectTaskID: UUID?
    private var reconnectWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var reconnectCandidate: (taskID: UUID, session: SMBSession)?

    init(
        session: SMBSession,
        treeId: UInt32,
        reconnectInfo: ReconnectInfo? = nil,
        closeSetupDeadlineSleeper: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        keepAliveSleeper: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        reconnectBackoffSleeper: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        watchClock: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.liveSession = session
        self.treeId = treeId
        self.reconnectInfo = reconnectInfo
        self.closeSetupDeadlineSleeper = closeSetupDeadlineSleeper
        self.keepAliveSleeper = keepAliveSleeper
        self.reconnectBackoffSleeper = reconnectBackoffSleeper
        self.watchClock = watchClock
    }

    func retainsAuthenticationCredentialForTesting() async -> Bool {
        await liveSession.retainsAuthenticationCredentialForTesting()
    }

    func wireSessionForTesting() -> SMBSession {
        liveSession
    }

    /// The dialect, signing and encryption of the current connection. After a reconnect this
    /// describes the new connection, which is held to the same `SMBSecurityPolicy`.
    public func negotiatedSecurity() async throws -> SMBNegotiatedSecurity {
        try ensureOpen()
        guard let security = await liveSession.negotiatedSecurity() else {
            throw SMBError.connectionLost(operation: "NEGOTIATED_SECURITY")
        }
        return security
    }

    func facadeOwnerForTesting() -> SMBFacadeOwner {
        facadeOwner
    }

    /// Builds the symlink fixture of `SMBReparsePointE2ETests`. Creating symlinks is not public API (user decision
    /// 2026-12-11, issue 186 記録 5). A symlink placed on the Samba host's disk is not expected to substitute: Samba 4.22 is
    /// expected (unmeasured) to follow it for non-POSIX SMB2 clients instead of reporting IO_REPARSE_TAG_SYMLINK. Re-evaluate if symlink creation becomes public.
    func installSymbolicLinkReparsePointForTesting(path: String, target: String) async throws {
        try ensureOpen()
        let (session, treeId) = (liveSession, treeId)
        try await withOpenedHandle(on: session, treeId: treeId, request: .setReparsePoint(path: path)) { opened in
            try await session.setSymbolicLinkReparsePoint(
                treeId: treeId,
                fileId: opened.fileId,
                target: target
            )
        }
    }

    /// Tear down the current connection and establish a fresh session + tree from the
    /// stored reconnect info. Throws `SMBError.connectionLost` if this session was not
    /// created with reconnect support.
    private func reconnect(
        expectedGeneration: UInt64,
        onRequest: (@Sendable () -> Void)? = nil
    ) async throws {
        onRequest?()
        guard !isClosed else {
            throw SMBError.connectionLost(operation: "RECONNECT")
        }
        guard expectedGeneration == sessionGeneration else { return }
        let waiterID = UUID()
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard !isClosed else {
                    continuation.resume(throwing: SMBError.connectionLost(operation: "RECONNECT"))
                    return
                }
                guard expectedGeneration == sessionGeneration else {
                    continuation.resume()
                    return
                }
                reconnectWaiters[waiterID] = continuation
                guard reconnectTask == nil else { return }
                let taskID = UUID()
                reconnectTaskID = taskID
                reconnectTask = Task {
                    do {
                        try await self.performReconnect(taskID: taskID)
                        self.finishReconnect(taskID: taskID, result: .success(()))
                    } catch {
                        self.finishReconnect(taskID: taskID, result: .failure(error))
                    }
                }
            }
        }, onCancel: {
            Task { await self.cancelReconnectWaiter(waiterID) }
        })
    }

    func setClosePreparationHookForTesting(_ hook: (@Sendable () async -> Void)?) {
        closePreparationHookForTesting = hook
    }

    /// Runs in `withTree` after the child is published and before it takes the operation leases.
    func setWithTreeBeforeLeaseHookForTesting(_ hook: (@Sendable () async -> Void)?) {
        withTreeBeforeLeaseHookForTesting = hook
    }

    /// Test entry point keeps deterministic concurrency tests on the same reconnect path.
    func reconnectForTesting(onRequest: @escaping @Sendable () -> Void) async throws {
        try await reconnect(expectedGeneration: sessionGeneration, onRequest: onRequest)
    }

    /// The stat decoded from the CREATE response and the QUERY_INFO of the same handle, for the E2E that measures whether
    /// the server reports the same values in both (issue 202).
    func createAndQueryInfoStatsForTesting(path: String, directory: Bool) async throws -> (create: SMBFileStat, queryInfo: SMBFileStat) {
        try ensureOpen()
        let (session, treeId) = (liveSession, treeId)
        return try await withOpenedHandle(on: session, treeId: treeId, request: .readMetadata(path: path, directory: directory)) { opened in
            (opened.stat, try await session.queryInfo(treeId: treeId, fileId: opened.fileId))
        }
    }

    func reconnectTaskForTesting() -> Task<Void, Never>? {
        reconnectTask
    }

    func keepAliveTaskForTesting() -> Task<Void, Never>? {
        keepAliveTask
    }

    func treeSetupCountForTesting() -> Int {
        treeSetupSessions.count
    }

    private func performReconnect(taskID: UUID) async throws {
        guard !isClosed else {
            throw SMBError.connectionLost(operation: "RECONNECT")
        }
        guard let info = reconnectInfo else {
            throw SMBError.connectionLost(operation: "RECONNECT")
        }
        let oldSession = liveSession
        await oldSession.closeTransportAndWait(cause: "reconnect_old_session")
        try Task.checkCancellation()
        guard !isClosed else {
            throw SMBError.connectionLost(operation: "RECONNECT")
        }
        let credential: SMBCredential
        do {
            credential = try await info.credentialProvider()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The provider is the caller's: an error it throws says nothing about the connection, even as an
            // `SMBTransportError`, so the watch does not retry it (issue 267, as 265 does for callbacks).
            throw SMBCallerCallbackError(underlying: error)
        }
        try Task.checkCancellation()
        guard !isClosed else {
            throw SMBError.connectionLost(operation: "RECONNECT")
        }
        let newSession = SMBClient.makeSession(
            host: info.host,
            port: info.port,
            credential: credential,
            transport: info.makeTransport(),
            securityPolicy: info.securityPolicy,
            requestTimeout: info.requestTimeout,
            sessionTime: .production(),
            requestTimeoutSleeper: info.requestTimeoutSleeper,
            debugLogger: .environment,
            warningHandler: info.warningHandler
        )
        reconnectCandidate = (taskID, newSession)
        do {
            try await newSession.connect()
            try Task.checkCancellation()
            guard !isClosed else {
                throw SMBError.connectionLost(operation: "RECONNECT")
            }
            let newTreeId = try await newSession.treeConnect(share: info.share)
            try Task.checkCancellation()
            guard !isClosed else {
                throw SMBError.connectionLost(operation: "RECONNECT")
            }
            liveSession = newSession
            treeId = newTreeId
            sessionGeneration &+= 1
            reconnectCandidate = nil
        } catch {
            await newSession.closeTransportAndWait(cause: "reconnect_new_session", diagnosticError: error)
            if reconnectCandidate?.taskID == taskID {
                reconnectCandidate = nil
            }
            throw error
        }
    }

    private func finishReconnect(taskID: UUID, result: Result<Void, Error>) {
        guard reconnectTaskID == taskID else { return }
        reconnectTask = nil
        reconnectTaskID = nil
        if reconnectCandidate?.taskID == taskID {
            reconnectCandidate = nil
        }
        let waiters = Array(reconnectWaiters.values)
        reconnectWaiters.removeAll()
        waiters.forEach { $0.resume(with: result) }
    }

    private func cancelReconnectWaiter(_ waiterID: UUID) async {
        guard let continuation = reconnectWaiters.removeValue(forKey: waiterID) else { return }
        continuation.resume(throwing: CancellationError())
        guard reconnectWaiters.isEmpty, let taskID = reconnectTaskID else { return }
        let candidate = reconnectCandidate?.taskID == taskID ? reconnectCandidate?.session : nil
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectTaskID = nil
        reconnectCandidate = nil
        if let candidate {
            await candidate.closeTransportAndWait(cause: "reconnect_cancelled")
        }
    }

    public func close() async {
        await close(onEvent: nil)
    }

    func closeForTesting(onEvent: @escaping @Sendable (SMBClientCloseEvent) -> Void) async {
        await close(onEvent: onEvent)
    }

    private func close(onEvent: (@Sendable (SMBClientCloseEvent) -> Void)?) async {
        if let closeTask {
            guard !SMBOperationTaskContext.hasActiveLease() else {
                await closePreparationTask?.value
                onEvent?(.returnedWithoutJoining)
                return
            }
            onEvent?(.joinedExistingCleanup)
            await closeTask.value
            return
        }

        isClosed = true
        let closingSession = liveSession
        let closingTreeId = treeId
        let closingChildren = Array(childTrees.values)
        let waiters = Array(reconnectWaiters.values)
        reconnectWaiters.removeAll()
        waiters.forEach { $0.resume(throwing: SMBError.connectionLost(operation: "RECONNECT")) }
        let candidateSession = reconnectCandidate?.session
        self.reconnectCandidate = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectTaskID = nil
        let keepAliveTask = self.keepAliveTask
        self.keepAliveTask = nil
        keepAliveTask?.cancel()
        let backoffTasks = Array(reconnectBackoffTasks.values)
        reconnectBackoffTasks.removeAll()
        backoffTasks.forEach { $0.cancel() }

        let facadeOwner = self.facadeOwner
        let preparationHook = closePreparationHookForTesting
        let preparation = Task {
            await closingSession.registerFacade(owner: facadeOwner)
            await preparationHook?()
            for child in closingChildren {
                await child.prepareCloseIntentForParentClose()
            }
        }
        closePreparationTask = preparation
        let task = Task {
            await preparation.value
            let disposition = await closingSession.closeFacade(
                owner: facadeOwner,
                joinEvenInsideLease: true,
                sessionCloseBarrierDeadline: true
            ) {
                await self.performClose(
                    session: closingSession,
                    treeId: closingTreeId,
                    candidateSession: candidateSession,
                    keepAliveTask: keepAliveTask
                )
                return .success
            }
            if case .joined(.failed) = disposition {
                // The graceful close (drain, TREE_DISCONNECT, LOGOFF) did not finish in time; dropping the connection
                // leaves the server to time the session out.
                closingSession.warn(.closeBarrierTimeout)
                await closingSession.closeTransportAndWait(
                    cause: "client_close_operation_barrier_timeout",
                    diagnosticError: SMBTransportError.timedOut
                )
            }
        }
        closeTask = task
        guard !SMBOperationTaskContext.hasActiveLease() else {
            await preparation.value
            onEvent?(.returnedWithoutJoining)
            return
        }
        await task.value
    }

    private func performClose(
        session closingSession: SMBSession,
        treeId closingTreeId: UInt32,
        candidateSession: SMBSession?,
        keepAliveTask: Task<Void, Never>?
    ) async {
        if let candidateSession {
            await candidateSession.closeTransportAndWait(cause: "client_close_during_reconnect")
        }
        await waitForTreeSetupsOrCloseDeadline()
        await keepAliveTask?.value
        let cancelledRequestsDrained = await closingSession.drainCancelledRequestsBeforeDisconnect()

        let children = Array(childTrees.values)
        childTrees.removeAll()
        for child in children {
            await child.closeForParentClose()
        }
        guard cancelledRequestsDrained else { return }
        await closingSession.disconnect(treeId: closingTreeId)
    }

    private func waitForTreeSetupsOrCloseDeadline() async {
        guard !treeSetupSessions.isEmpty else { return }
        let waiterID = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            closeSetupDrainWaiterID = waiterID
            closeSetupDrainContinuation = continuation
            closeSetupDeadlineTask = Task {
                do {
                    try await self.closeSetupDeadlineSleeper(Self.closeSetupTimeout)
                } catch {
                    guard !Task.isCancelled else { return }
                }
                await self.closeTreeSetupDeadlineDidFire(waiterID: waiterID)
            }
        }
    }

    private func closeTreeSetupDeadlineDidFire(waiterID: UUID) async {
        guard closeSetupDrainWaiterID == waiterID,
              let continuation = closeSetupDrainContinuation
        else {
            return
        }
        closeSetupDrainWaiterID = nil
        closeSetupDrainContinuation = nil
        closeSetupDeadlineTask = nil
        closeSetupDeadlineExpired = true
        let setupSessions = Array(treeSetupSessions.values)
        for setupSession in setupSessions {
            await setupSession.closeTransport(cause: "client_close_tree_setup_deadline")
        }
        continuation.resume()
    }

    private func finishTreeSetup(_ setupID: UUID) {
        treeSetupSessions[setupID] = nil
        guard treeSetupSessions.isEmpty,
              let continuation = closeSetupDrainContinuation
        else {
            return
        }
        closeSetupDrainWaiterID = nil
        closeSetupDrainContinuation = nil
        closeSetupDeadlineTask?.cancel()
        closeSetupDeadlineTask = nil
        continuation.resume()
    }

    public func echo() async throws {
        try ensureOpen()
        try await liveSession.echo()
    }

    /// Hold an SMB2 byte-range lock on `path` while `body` runs.
    ///
    /// The lock is taken on a dedicated open handle and released (UNLOCK + CLOSE) when `body`
    /// returns or throws. The lock lasts only as long as the connection: a `close()` of this session,
    /// a lost connection or a timed-out request drops it while `body` runs, and `body` is not told.
    /// When `body` returns and the UNLOCK then fails, `withFileLock` throws
    /// ``SMBError/cleanupFailed(resource:underlying:)`` for the file instead of the result, because the
    /// body may have run without the lock; a cancellation that stops the UNLOCK throws `CancellationError`.
    /// When `body` throws, its error is kept. SMB byte-range locks are per-open-handle: an exclusive lock taken here
    /// also blocks this session's own read/write operations on the locked range, because those
    /// operations open their own handles. Use `shared: true` to coordinate readers.
    ///
    /// - Parameters:
    ///   - offset: Byte offset of the locked range.
    ///   - length: Byte length of the locked range. `0` is sent as is: MS-FSA treats a zero-length range as a valid
    ///     lock. How Samba and Windows servers answer it has not been measured.
    ///   - shared: `true` for a shared (read) lock, `false` for an exclusive lock.
    ///   - failImmediately: `true` to fail with `SMBError.lockConflict` instead of blocking
    ///     when the range is already locked by another open.
    public func withFileLock<T: Sendable>(
        path: String,
        offset: UInt64,
        length: UInt64,
        shared: Bool = false,
        failImmediately: Bool = true,
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        try ensureOpen()
        let session = liveSession
        let treeId = treeId
        return try await withOpenedHandle(on: session, treeId: treeId, request: .byteRangeLock(path: path)) { opened in
            let fileId = opened.fileId
            try await session.lock(
                treeId: treeId,
                fileId: fileId,
                elements: [.lock(offset: offset, length: length, shared: shared, failImmediately: failImmediately)]
            )
            let result: T
            do {
                result = try await body()
            } catch {
                await session.bestEffortUnlock(treeId: treeId, fileId: fileId, offset: offset, length: length)
                throw error
            }
            if let unlockFailure = await session.unlockAfterLockedBody(treeId: treeId, fileId: fileId, offset: offset, length: length) {
                throw unlockFailure
            }
            return result
        }
    }

    /// Start sending periodic authenticated SMB2 ECHO requests for this persistent session.
    ///
    /// Each tick uses the connection the session holds at that moment, so after a reconnect the ECHOs go to the new
    /// connection. If an ECHO fails with an error other than `CancellationError`, this closes the underlying
    /// connection, not the session facade. The loop skips ECHOs until an auto-reconnecting watch on this session
    /// reconnects; keepalive and ordinary operations do not reconnect it themselves. An ECHO that throws
    /// `CancellationError` ends the loop without closing the connection. The loop also ends on
    /// ``stopKeepAlive()``, on ``close()``, and when
    /// the last reference to this session is released without calling ``close()``.
    public func startKeepAlive(interval: Duration = .seconds(60)) throws {
        try ensureOpen()
        guard interval > .zero, interval <= .seconds(7 * 24 * 60 * 60) else {
            throw SMBCodecError.invalidValue("keep-alive interval must be greater than zero and at most 7 days")
        }
        keepAliveTask?.cancel()
        let sleeper = keepAliveSleeper
        // Holds this facade weakly and looks the connection up per tick, so a session released without `close()` stops
        // the loop and lets `SMBSession.deinit` close the transport, and a reconnect moves the ECHOs to the new
        // connection (issue 172, user decision 2026-12-06). This is the exception to issue 132's "keep the session an
        // operation started with": a keepalive has no operation that started on the old connection.
        // This session-owned task must not inherit a short-lived caller's deadline or a task-local handler
        // that captures the facade. Keep the startup priority, not the caller's operation scope.
        keepAliveTask = Task.detached(priority: Task.currentPriority) { [weak self] in
            while !Task.isCancelled {
                do {
                    try await sleeper(interval)
                } catch {
                    break
                }
                guard let session = await self?.keepAliveSession() else { break }
                // A closed connection has nothing to keep alive until an auto-reconnecting watch reconnects.
                guard await session.isWireLive else { continue }
                // A stopKeepAlive() that landed during the lookups above must not take a MessageId for one more ECHO.
                guard !Task.isCancelled else { break }
                do {
                    try await session.echo()
                } catch is CancellationError {
                    break
                } catch {
                    // Not `warnRequestFailure`: no caller's operation sees a failed ECHO, so a lost connection found
                    // here warns too. Quiet when the session already warned that it ended the wire
                    // (`session_closed_on_fault`, `cleanup_ledger_limit`; issue 188). Known extra warning: the wire can
                    // still end between the `isWireLive` read and the ECHO's reply on a close nobody warned about,
                    // because the session closed it on purpose (`reconnect_old_session`) or another operation hit the
                    // first fault, which that operation's caller already got. At most one per connection, as later
                    // ticks skip the closed wire.
                    await session.warnUnlessWireEndReported(.keepaliveFailed, error: error)
                    await session.closeTransportAndWait(cause: "keepalive_echo", diagnosticError: error)
                }
            }
        }
    }

    private func keepAliveSession() -> SMBSession? {
        isClosed ? nil : liveSession
    }

    /// Stop the periodic keepalive task if one is active. An ECHO already sent is cancelled; the connection stays open.
    public func stopKeepAlive() {
        keepAliveTask?.cancel()
        keepAliveTask = nil
    }

    /// Connects `share` on this session's authentication, runs `operation` with it, and disconnects it.
    ///
    /// The tree session lists, stats, reads links, lists shares, resolves SIDs and asks for DFS referrals. It does not
    /// read or write files: connect a session to that share for that.
    public func withTree<T: Sendable>(
        share: String,
        operation: @Sendable (SMBClientTreeSession) async throws -> T
    ) async throws -> T {
        try ensureOpen()
        let setupID = UUID()
        let setupSession = liveSession
        treeSetupSessions[setupID] = setupSession
        let connected: SMBConnectedTree
        do {
            connected = try await setupSession.connectTree(share: share)
        } catch {
            finishTreeSetup(setupID)
            throw error
        }
        let childTreeId = connected.treeId
        guard !(isClosed && closeSetupDeadlineExpired) else {
            finishTreeSetup(setupID)
            throw SMBError.connectionLost(operation: "SESSION")
        }
        guard let childIdentity = await setupSession.treeIdentity(treeId: childTreeId) else {
            finishTreeSetup(setupID)
            throw SMBError.protocolError("TREE_CONNECT did not publish its Tree identity")
        }
        await setupSession.registerFacade(owner: facadeOwner)
        let child = await SMBClientTreeSession.make(
            session: setupSession,
            treeId: childTreeId,
            treeIdentity: childIdentity,
            parent: facadeOwner
        )
        let childOwner = child.facadeOwner
        let childID = UUID()
        // The child retains the exact wire session and TreeId that TREE_CONNECT returned, so
        // close cannot accidentally apply a stale TreeId to a replacement reconnect session.
        childTrees[childID] = child
        finishTreeSetup(setupID)
        func closeChild() async -> SMBOperationCloseOutcome {
            let cleanup = await child.closeReporting(joinEvenInsideLease: true)
            childTrees[childID] = nil
            await setupSession.retireFacade(owner: childOwner)
            return cleanup
        }
        // The closing session owns the child from here (`closeForParentClose` in `performClose`) and `withTree` returns
        // without waiting for its TREE_DISCONNECT, so its failure is not reported: the session is ending the connection
        // anyway (issue 253).
        guard !isClosed else {
            throw SMBError.connectionLost(operation: "SESSION")
        }
        // Before the body runs, a cleanup failure is only warned: `cleanupFailed` from `withTree` means the body ran.
        func retireChildBeforeBody() async {
            let cleanup = await closeChild()
            await setupSession.warnTreeCleanupFailure(cleanup, treeId: childTreeId)
        }
        // A session close that wins the race for the leases owns the child, as for the guard above (issue 307). No production
        // path denies these leases without `isClosed`: only the session close stops admission, and only the child's own
        // close or the session close quarantines the tree. The second arm is a defence for a future path.
        func errorForMissingLease() async -> Error {
            guard !isClosed else { return SMBError.connectionLost(operation: "SESSION") }
            await retireChildBeforeBody()
            return SMBError.treeUnavailable(treeId: childTreeId, operation: "WITH_TREE")
        }
        // The server connected the tree that the client refuses; disconnect it so it does not stay connected for as long
        // as this session does (issue 297).
        if let refusal = connected.refusal {
            await retireChildBeforeBody()
            throw refusal
        }
        await withTreeBeforeLeaseHookForTesting?()
        guard let parentLease = await setupSession.acquireOperationLease(owner: facadeOwner, tree: nil) else {
            throw await errorForMissingLease()
        }
        guard let childLease = await setupSession.acquireOperationLease(owner: childOwner, tree: childIdentity) else {
            await setupSession.releaseOperationLease(parentLease)
            throw await errorForMissingLease()
        }

        let bodyResult: Result<T, Error> = await SMBOperationTaskContext.withLease(parentLease) {
            await SMBOperationTaskContext.withLease(childLease) {
                do { return .success(try await operation(child)) } catch { return .failure(error) }
            }
        }
        await setupSession.releaseOperationLease(childLease)
        await setupSession.releaseOperationLease(parentLease)
        let cleanup = await closeChild()
        let thrownInstead: Error?
        if let operationContext = SMBOperationDeadline.operationContext,
           Task.isCancelled,
           operationContext.now() >= operationContext.deadline {
            thrownInstead = SMBTransportError.timedOut
        } else if case .failure(let bodyError) = bodyResult {
            thrownInstead = bodyError
        } else if Task.isCancelled {
            thrownInstead = CancellationError()
        } else {
            thrownInstead = nil
        }
        if let thrownInstead {
            // The caller gets this error, not the cleanup's; the warning is the only place the cleanup failure shows.
            await setupSession.warnTreeCleanupFailure(cleanup, treeId: childTreeId)
            throw thrownInstead
        }
        if let cleanupError = cleanup.cleanupError(treeId: childTreeId) {
            throw cleanupError
        }
        return try bodyResult.get()
    }

    /// Enumerate shares over IPC$ using this authenticated session.
    ///
    /// The temporary IPC$ tree is disconnected when enumeration completes; the
    /// session's original tree remains usable for subsequent operations.
    public func listShares() async throws -> [SMBShareInfo] {
        try await withTree(share: "IPC$") { tree in
            try await tree.listShares()
        }
    }

    /// Resolve SIDs to account names over IPC$ using this authenticated session, as the one-shot
    /// `SMBClient.lookupSIDs(host:port:sids:credential:timeout:makeTransport:)` does on its own connection. Positional
    /// result; unmapped SIDs are nil. An empty `sids` returns without connecting IPC$.
    public func lookupSIDs(sids: [String]) async throws -> [SMBResolvedSIDName?] {
        guard !sids.isEmpty else { return [] }
        return try await withTree(share: "IPC$") { tree in
            try await tree.lookupSIDs(sids: sids)
        }
    }

    /// Resolve DFS referral metadata through a scoped DFS-root tree on this session.
    public func dfsReferral(share: String, path: String) async throws -> SMBDfsReferralResult {
        try await withTree(share: share) { tree in
            try await tree.dfsReferral(path: path)
        }
    }

    public func list(path: String = "") async throws -> [SMBDirectoryEntry] {
        try await list(path: path, onUndecodableNames: SMBUndecodableNames.leaveOut)
    }

    package func list(path: String, onUndecodableNames: @escaping SMBUndecodableNames.Handler) async throws -> [SMBDirectoryEntry] {
        try ensureOpen()
        let collector = SMBDirectoryEntryCollector()
        try await liveSession.enumerateDirectory(treeId: treeId, path: path, onUndecodableNames: onUndecodableNames, onEntry: .library { entry in
            collector.append(entry)
        })
        return collector.entries
    }

    /// Resolve the server-side directory entry for `path` by listing its parent
    /// directory and matching the leaf name client-side.
    ///
    /// Use it to recover the **canonical (case-preserved) name** after a write that
    /// was issued with a differently-cased path on a case-insensitive share;
    /// `SMBFileStat` and the SMB2 CREATE response do not carry it. Each call lists
    /// the whole parent directory, so its cost grows with the number of entries
    /// there: avoid calling it per file in a large directory.
    ///
    /// Only `SMBClientSession` provides this: the caller that needs canonical names
    /// (obaket's SMB adapter, issue 505) drives every write through a persistent
    /// session, and `SMBClientTreeSession` exists for scoped one-off trees (IPC$
    /// share enumeration, DFS referral) that never write. Add the tree-session
    /// counterpart when a consumer actually writes through a scoped tree.
    ///
    /// **The parent is enumerated in full and matched client-side.** Using the leaf
    /// as a QUERY_DIRECTORY search pattern would be cheaper, but the match is
    /// performed by the *server* and MS-SMB2 does not specify its semantics: macOS
    /// shares answer a `report.txt` pattern with an entry whose FileName is the
    /// requested spelling rather than the stored `Report.TXT` (measured 2026-08-19
    /// against a real share), which silently defeats the entire purpose of this
    /// call. Only a client-side comparison against the enumerated names is
    /// trustworthy across servers.
    ///
    /// Returns nil for the share root (no leaf to resolve) and when no entry
    /// matches. Names are compared byte-for-byte first, then by canonical equivalence, then
    /// case-insensitively within the same Unicode normalization form, then case- and
    /// normalization-insensitively.
    public func directoryEntry(matching path: String) async throws -> SMBDirectoryEntry? {
        try ensureOpen()
        let components = SMBPath.splitSMBPathComponents(try SMBPath.normalize(path))
        guard let leaf = components.last else { return nil }
        let parent = components.dropLast().joined(separator: "\\")
        return try await directoryEntry(inParent: parent, leaf: leaf)
    }

    private func directoryEntry(inParent parent: String, leaf: String) async throws -> SMBDirectoryEntry? {
        let collector = SMBDirectoryEntryCollector()
        try await liveSession.enumerateDirectory(treeId: treeId, path: parent, onUndecodableNames: SMBUndecodableNames.leaveOut, onEntry: .library { entry in
            collector.append(entry)
        })
        return SMBDirectoryEntrySelection.entry(matching: leaf, from: collector.entries)
    }

    /// - Parameter onEntry: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public func withDirectoryStream(
        path: String = "",
        onEntry: @escaping @Sendable (SMBDirectoryEntry) async throws -> Void
    ) async throws {
        try ensureOpen()
        try await liveSession.enumerateDirectory(treeId: treeId, path: path, onUndecodableNames: SMBUndecodableNames.leaveOut, onEntry: .callerUnclassified(onEntry))
    }

    /// Watch `path` for changes, delivering each event to `onChange` until the task is
    /// cancelled.
    ///
    /// A finite receive timeout on this session's POSIX transport also applies while the
    /// reader waits for a long-poll CHANGE_NOTIFY response. If no data arrives before that
    /// timeout, the receive failure closes the session and affects its other operations.
    /// Use a dedicated watch session created with `timeout: nil` to avoid this; ordinary
    /// requests on a separate session remain bounded by `requestTimeout`. See
    /// <doc:SessionsAndTrees> for transport selection details.
    ///
    /// - Parameter autoReconnect: when true and this session was created via `connect(...)`,
    ///   a dropped connection (transport failure / connection lost) triggers a reconnect and
    ///   the watch resubscribes, rather than propagating the error. Because CHANGE_NOTIFY only
    ///   reports changes while a subscription is registered, events that occur during the
    ///   reconnect gap can be missed. After reconnecting, the watch calls `onChange(.overflow)`
    ///   before it tries to open the directory and subscribe again. Treat this as a request to
    ///   rescan, not confirmation of a new subscription: changes can still be missed while the
    ///   callback runs and until the next subscription is active. Callback errors do not trigger a reconnect.
    ///   If `close()` has ended the watch when an ordinary notification's callback error is handled, the watch returns
    ///   normally; otherwise it throws that error as thrown. A throw from the separate reconnect `.overflow` callback
    ///   propagates. Task cancellation observed while the watch is open throws `CancellationError`.
    /// - Parameter maxReconnectAttempts: consecutive failed reconnects or resubscriptions before the last error propagates.
    ///   A new session or open directory alone does not reset this count. An accepted CHANGE_NOTIFY (an interim
    ///   STATUS_PENDING or a successful notification, including overflow) does, even on a quiet directory. A
    ///   resubscription lost within 10s of being accepted is counted separately, against the same limit and with the same
    ///   waits, and only one that lasts 10s resets that count: a quiet watch on a session whose receive timeout is under
    ///   10s therefore ends after this many timeouts. The first reconnect starts at once; after
    ///   each failed one the watch waits 2s, 4s, 8s and so on, at most 30s, so the 5 attempts it makes when this is not
    ///   given span about 30s. A reconnect that fails for a reason other than the connection (a rejected logon or
    ///   share, a credential provider that throws) propagates at once, and each failed reconnect is reported as an
    ///   ``SMBWarning`` with reason `watch_reconnect_failed`.
    /// - Parameter onChange: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public func withChangeNotifications(
        path: String = "",
        filter: SMBChangeNotifyFilter = .default,
        watchTree: Bool = false,
        autoReconnect: Bool = false,
        maxReconnectAttempts: Int = 5,
        onChange: @escaping @Sendable (SMBChangeNotifyEvent) async throws -> Void
    ) async throws {
        try ensureOpen()
        var reconnectAttempts = 0
        var shortSubscriptions = 0
        var recovery: SMBWatchSubscriptionAcceptance?
        while true {
            guard !isClosed else { return }
            try Task.checkCancellation()
            let watchedSession = liveSession
            let watchedTreeId = treeId
            let watchedGeneration = sessionGeneration
            do {
                try await watchedSession.watchChanges(
                    treeId: watchedTreeId,
                    path: path,
                    filter: filter,
                    watchTree: watchTree,
                    acceptance: recovery,
                    shouldContinue: { await self.isWatchingOpen() },
                    onChange: .caller(onChange)
                )
                return
            } catch let callerError as SMBCallerCallbackError {
                // As for any other error: a watch that `close()` ended returns.
                guard !isClosed else { return }
                throw callerError.underlying
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard !isClosed else { return }
                guard autoReconnect, reconnectInfo != nil, SMBWatchReconnectPolicy.isSubscriptionFailureReconnectable(error) else {
                    throw error
                }
                // The initial loss starts recovery immediately. A rebuilt connection does not reset the
                // budget until this watch (not another watch on the same session) has actually been accepted.
                if let recovery {
                    if let acceptedAt = recovery.acceptedAt {
                        reconnectAttempts = 0
                        if SMBWatchReconnectPolicy.isShortLived(acceptedAt: acceptedAt, lostAt: watchClock()) {
                            // Accepted and lost at once (issue 310): wait and count, or such a server is reconnected forever.
                            shortSubscriptions += 1
                            guard try await waitAfterWatchFailure(
                                error, attempt: shortSubscriptions, limit: maxReconnectAttempts, retryable: true, stage: "short_subscription"
                            ) else { return }
                        } else {
                            shortSubscriptions = 0
                        }
                    } else {
                        reconnectAttempts += 1
                        guard try await waitAfterWatchFailure(
                            error, attempt: reconnectAttempts, limit: maxReconnectAttempts, retryable: true, stage: "resubscribe"
                        ) else { return }
                    }
                }
                while true {
                    guard !isClosed else { return }
                    try Task.checkCancellation()
                    do {
                        try await reconnect(expectedGeneration: watchedGeneration)
                        break
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        guard !isClosed else { return }
                        reconnectAttempts += 1
                        // Classify before unwrapping: a caller's credential error is not a connection failure.
                        let retryable = SMBWatchReconnectPolicy.isReconnectFailureRetryable(error)
                        let failure = SMBCallerCallbackError.callerError(in: error) ?? error
                        guard try await waitAfterWatchFailure(
                            failure, attempt: reconnectAttempts, limit: maxReconnectAttempts, retryable: retryable, stage: "reconnect"
                        ) else { return }
                    }
                }
                guard !isClosed else { return }
                recovery = SMBWatchSubscriptionAcceptance(now: watchClock)
                // The subscription lapsed during the reconnect; signal a full rescan before
                // resubscribing so the caller can reconcile any changes missed in the gap.
                try await liveSession.invokeAsyncUserCallback(label: "watch.onChange.overflow") {
                    try await onChange(.overflow)
                }
            }
        }
    }

    /// Returns false when close ends a backoff. Task cancellation and the last failure still reach the caller.
    private func waitAfterWatchFailure(_ error: Error, attempt: Int, limit: Int, retryable: Bool, stage: String) async throws -> Bool {
        try Task.checkCancellation()
        liveSession.warn(.watchReconnectFailed, "stage=\(stage) attempt=\(attempt) max=\(limit) retryable=\(retryable)", error: error)
        guard retryable, attempt < limit else { throw error }
        do {
            try await waitBeforeReconnect(SMBWatchReconnectPolicy.backoff(afterFailures: attempt))
        } catch {
            guard !isClosed else { return false }
            throw error
        }
        return !isClosed
    }

    private func waitBeforeReconnect(_ delay: Duration) async throws {
        let sleeper = reconnectBackoffSleeper
        let id = UUID()
        let task = Task { try await sleeper(delay) }
        reconnectBackoffTasks[id] = task
        defer { reconnectBackoffTasks[id] = nil }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func isWatchingOpen() -> Bool {
        !isClosed
    }

    public func stat(path: String) async throws -> SMBFileStat {
        try ensureOpen()
        return try await liveSession.stat(treeId: treeId, path: path)
    }

    public func readlink(path: String) async throws -> SMBReparsePoint {
        try ensureOpen()
        return try await liveSession.readlink(treeId: treeId, path: path)
    }

    public func securityInfo(path: String) async throws -> SMBSecurityInfo {
        try ensureOpen()
        return try await liveSession.securityInfo(treeId: treeId, path: path)
    }

    public func setSecurityInfo(path: String, dacl: [SMBAccessControlEntry], force: Bool = false) async throws {
        try await setSecurityInfo(path: path, ownerSID: nil, groupSID: nil, dacl: dacl, force: force)
    }

    /// Write the provided security descriptor components. Non-nil components are set
    /// (AdditionalInformation OWNER/GROUP/DACL bits); nil components are left untouched
    /// by the server. Setting owner/group requires WRITE_OWNER access on the open and,
    /// for arbitrary owners, server-side privilege — setting the caller's own SID is the
    /// portable case. SACL is intentionally unsupported (requires SeSecurityPrivilege).
    /// The DACL's ACEs are written in the order given; ``SMBAccessControlEntry/canonicallyOrdered(_:)``
    /// puts explicit denies first.
    public func setSecurityInfo(
        path: String,
        ownerSID: String?,
        groupSID: String?,
        dacl: [SMBAccessControlEntry]?,
        force: Bool = false
    ) async throws {
        try ensureOpen()
        try await liveSession.setSecurityInfo(treeId: treeId, path: path, ownerSID: ownerSID, groupSID: groupSID, dacl: dacl, force: force)
    }

    /// Mark `path` as a sparse file (FSCTL_SET_SPARSE). Idempotent on servers that
    /// already treat the file as sparse.
    public func setSparse(path: String, sparse: Bool = true) async throws {
        try ensureOpen()
        let (session, treeId) = (liveSession, treeId)
        try await withOpenedHandle(on: session, treeId: treeId, request: .sparse(path: path)) { opened in
            try await session.setSparse(treeId: treeId, fileId: opened.fileId, sparse: sparse)
        }
    }

    /// Zero (punch a hole in) `[offset, offset+length)` via FSCTL_SET_ZERO_DATA. On a sparse
    /// file this deallocates whole clusters; otherwise it writes zeroes. Call `setSparse`
    /// first to reclaim space.
    public func zeroRange(path: String, offset: UInt64, length: UInt64) async throws {
        try ensureOpen()
        let (session, treeId) = (liveSession, treeId)
        try await withOpenedHandle(on: session, treeId: treeId, request: .sparse(path: path)) { opened in
            try await session.setZeroData(treeId: treeId, fileId: opened.fileId, offset: offset, length: length)
        }
    }

    /// Query the allocated (non-hole) byte ranges within `[offset, offset+length)` via
    /// FSCTL_QUERY_ALLOCATED_RANGES. An empty result means the region is fully sparse.
    /// A list longer than one answer (4096 ranges) is read with several queries, so a file written meanwhile can mix
    /// states from different moments, and ranges are joined only where two queries meet.
    public func allocatedRanges(path: String, offset: UInt64 = 0, length: UInt64) async throws -> [SMBAllocatedRange] {
        try ensureOpen()
        // A read-only open: the write access of `.sparse` fails on a read-only share or a read-only user (issue 177).
        // The FSCTL itself asks for no more: bits 14-15 (RequiredAccess) of its control code 0x940CF are FILE_READ_ACCESS.
        let (session, treeId) = (liveSession, treeId)
        return try await withOpenedHandle(on: session, treeId: treeId, request: .read(path: path, directory: false)) { opened in
            let ranges = try await session.queryAllocatedRanges(treeId: treeId, fileId: opened.fileId, offset: offset, length: length)
            return ranges
        }
    }

    public func volumeInfo() async throws -> SMBVolumeInfo {
        try ensureOpen()
        return try await liveSession.volumeInfo(treeId: treeId)
    }

    /// - Parameter knownSize: Same as in `withReadStream(path:range:knownSize:...)`.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public func read(
        path: String,
        range: SMBReadRange? = nil,
        knownSize: UInt64? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws -> [UInt8] {
        try ensureOpen()
        let progress = SMBReadStreamProgress()
        let data: [UInt8]
        do {
            data = try await liveSession.readFile(
                treeId: treeId, path: path, range: range, knownSize: knownSize, progress: progress, onProgress: onProgress
            )
        } catch {
            await progress.finishProgressNotifications()
            throw error
        }
        await progress.finishProgressNotifications()
        return data
    }

    /// - Parameter knownSize: A file size the caller already knows. The read is clamped to it instead of the size in the
    ///   CREATE response; the number of round trips does not change. A value larger than the real size makes the
    ///   read fail as a short read.
    /// - Parameter operationTimeout: Deadline from CREATE through all READs and CLOSE.
    /// - Parameter onChunk: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public nonisolated func withReadStream(
        path: String,
        range: SMBReadRange? = nil,
        knownSize: UInt64? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil,
        operationTimeout: Duration? = nil,
        onChunk: @escaping @Sendable ([UInt8]) async throws -> Void
    ) async throws {
        let progress = SMBReadStreamProgress()
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            do {
                try await self.withReadStreamCore(
                    path: path,
                    range: range,
                    knownSize: knownSize,
                    onProgress: onProgress,
                    progress: progress,
                    onChunk: .caller(onChunk)
                )
            } catch {
                await progress.finishProgressNotifications()
                throw error
            }
            await progress.finishProgressNotifications()
        }
    }

    private func withReadStreamCore(
        path: String,
        range: SMBReadRange?,
        knownSize: UInt64?,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)?,
        progress: SMBReadStreamProgress,
        onChunk: SMBDelivery<[UInt8]>
    ) async throws {
        try ensureOpen()
        try Task.checkCancellation()
        do {
            try await liveSession.streamFile(
                treeId: treeId,
                path: path,
                range: range,
                knownSize: knownSize,
                progress: progress,
                onProgress: onProgress,
                onChunk: onChunk
            )
        } catch {
            if let callerError = SMBCallerCallbackError.callerError(in: error) {
                throw callerError
            }
            if progress.startedYielding, error.isSMBConnectionLoss {
                throw SMBError.connectionLost(operation: "READ")
            }
            throw error
        }
    }

    /// Read up to `maxLength` bytes from offset zero without issuing QUERY_INFO.
    ///
    /// A short success is treated as a best-effort EOF indication: it is not proof of the
    /// file size, but it ends this operation immediately and returns the bytes received.
    /// This API is intentionally session-only for now; the static facade and provider
    /// overloads are omitted because consumers use a persistent `SMBClientSession`.
    /// No `onProgress` is accepted because `maxLength` is not the actual file size and would
    /// report misleading completion for a shorter file.
    ///
    /// - Throws: If `maxLength` exceeds the in-memory accumulation limit.
    public func readPrefix(path: String, maxLength: UInt64) async throws -> [UInt8] {
        try ensureOpen()
        // The zero-length early return below skips every wire call, so this is the only
        // point where a pre-cancelled task gets rejected instead of "succeeding" with [].
        try Task.checkCancellation()
        guard maxLength <= Self.maxPrefixReadLength else {
            throw SMBCodecError.invalidValue("prefix read exceeds the in-memory limit")
        }
        guard maxLength > 0 else { return [] }

        let (session, treeId) = (liveSession, treeId)
        return try await withOpenedHandle(on: session, treeId: treeId, request: .read(path: path, directory: false)) { opened in
            let data = try await SMBClient.prefixRead(
                session: session,
                treeId: treeId,
                fileId: opened.fileId,
                maxLength: maxLength,
                sink: .accumulate
            )
            return data
        }
    }

    /// Stream a best-effort prefix from offset zero without issuing QUERY_INFO.
    ///
    /// A short success is not proof of the file size and ends the operation immediately.
    /// `maxLength` shares `readPrefix`'s limit even though nothing is accumulated, so this API is
    /// not used as an unbounded download; use `withReadStream(range:)` for larger reads. A connection
    /// loss after a chunk was yielded is normalized to `SMBError.connectionLost(operation: "READ")`.
    ///
    /// There is no built-in operation timeout (`withReadStream` takes `operationTimeout:`). A caller that
    /// needs a deadline wraps this call in `SMBOperationDeadline.run(timeout:)`: the cancellation it
    /// raises is observed after each chunk and by an in-flight READ, and the handle is then closed
    /// best-effort. If that CLOSE gets no response either, the session tears down the whole
    /// transport after its cleanup timeout, so the call can return up to that much later than the
    /// deadline and other operations on the same session fail too. A timeout parameter here could
    /// not do more: `SMBOperationDeadline` waits for the operation task, so an `onChunk` that ignores
    /// cancellation still keeps this call (and the handle) alive.
    ///
    /// - Throws: If `maxLength` exceeds the prefix read limit, before any request is sent.
    /// - Parameter onChunk: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public func withPrefixReadStream(
        path: String,
        maxLength: UInt64,
        onChunk: @escaping @Sendable ([UInt8]) async throws -> Void
    ) async throws {
        try ensureOpen()
        // Same as readPrefix: reject a pre-cancelled task before the zero-length early return.
        try Task.checkCancellation()
        guard maxLength <= Self.maxPrefixReadLength else {
            throw SMBCodecError.invalidValue("prefix stream exceeds the prefix read limit; use withReadStream(range:)")
        }
        guard maxLength > 0 else { return }

        let progress = SMBReadStreamProgress()
        let (session, treeId) = (liveSession, treeId)
        do {
            try await withOpenedHandle(on: session, treeId: treeId, request: .read(path: path, directory: false)) { opened in
                let fileId = opened.fileId
                _ = try await SMBClient.prefixRead(
                    session: session,
                    treeId: treeId,
                    fileId: fileId,
                    maxLength: maxLength,
                    sink: .stream(progress: progress, onCallerChunk: onChunk)
                )
            }
        } catch {
            if let callerError = SMBCallerCallbackError.callerError(in: error) {
                throw callerError
            }
            if progress.startedYielding, error.isSMBConnectionLoss {
                throw SMBError.connectionLost(operation: "READ")
            }
            throw error
        }
    }

    public func makeDirectory(path: String) async throws {
        try ensureOpen()
        try await liveSession.makeDirectory(treeId: treeId, path: path)
    }

    /// - Parameter atomicReplace: Write to a temporary file beside `path` and rename it over `path` once complete, so a
    ///   failure leaves `path` as it was. See ``SMBee`` ("Existing destinations").
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public func upload(
        path: String,
        data: [UInt8],
        overwrite: Bool = true,
        atomicReplace: Bool = false,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try ensureOpen()
        // Kept for the whole upload: a reconnect must not move its later requests to the new connection (issue 132).
        let (session, treeId) = (self.liveSession, self.treeId)
        let target = try await session.openUploadTarget(treeId: treeId, path: path, overwrite: overwrite, atomicReplace: atomicReplace)
        do {
            try await session.write(treeId: treeId, fileId: target.fileId, data: data, onProgress: onProgress)
            try await session.flush(treeId: treeId, fileId: target.fileId)
            try await session.commitUploadTarget(treeId: treeId, target)
        } catch {
            await abandonUpload(target, openedOn: session, treeId: treeId)
            throw error
        }
    }

    /// Upload bytes supplied asynchronously. The supplier receives the current credit-aware
    /// maximum chunk size for each request. Returning an empty chunk completes the byte stream.
    /// Progress is emitted after the supplier returns a non-empty chunk and before its WRITE is sent.
    /// A stream that supplies a byte count other than `totalBytes` throws ``SMBCodecError/invalidValue(_:)`` after its
    /// WRITEs, and the upload is abandoned like any other failure: a destination it created is deleted, an existing one
    /// stays as far as it was written unless `atomicReplace` was used.
    /// - Parameter nextChunk: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Parameter atomicReplace: Write to a temporary file beside `path` and rename it over `path` once complete, so a
    ///   failure leaves `path` as it was. See ``SMBee`` ("Existing destinations").
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public func upload(
        path: String,
        overwrite: Bool = true,
        atomicReplace: Bool = false,
        totalBytes: UInt64,
        nextChunk: @escaping @Sendable (Int) async throws -> [UInt8],
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try ensureOpen()
        // Kept for the whole upload: a reconnect must not move its later requests to the new connection (issue 132).
        let (session, treeId) = (self.liveSession, self.treeId)
        let target = try await session.openUploadTarget(treeId: treeId, path: path, overwrite: overwrite, atomicReplace: atomicReplace)
        let fileId = target.fileId
        let progress = SMBTransferProgressEmitter(totalBytes: totalBytes, onProgress: onProgress)
        let progressDelivery: SMBWriteTransferProgressDelivery?
        if onProgress == nil {
            progressDelivery = nil
        } else {
            progressDelivery = .transferEmitter(progress)
        }
        let supplied = SMBSuppliedByteCount()
        let countedNextChunk: @Sendable (Int) async throws -> [UInt8] = { maximumLength in
            let chunk = try await nextChunk(maximumLength)
            supplied.add(chunk.count)
            return chunk
        }
        do {
            try await session.write(
                treeId: treeId,
                fileId: fileId,
                offset: 0,
                nextChunk: countedNextChunk,
                progressDelivery: progressDelivery
            )
            await progress.finish()
            if supplied.value != totalBytes {
                throw SMBCodecError.invalidValue("upload stream supplied \(supplied.value) of \(totalBytes) bytes")
            }
            try await session.flush(treeId: treeId, fileId: fileId)
            try await session.commitUploadTarget(treeId: treeId, target)
        } catch {
            // A callback still queued would reach the caller after the error (issue 174); the download waits the same way.
            await progress.finish()
            await abandonUpload(target, openedOn: session, treeId: treeId)
            throw error
        }
    }

    /// Download a file using this already-connected session.
    ///
    /// The directory that holds `localFile` must exist. The one-shot `SMBClient.download` creates it instead.
    /// - Parameter operationTimeout: Deadline from temporary-file creation through stream cleanup and installation.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public nonisolated func download(
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        operationTimeout: Duration? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await self.downloadCore(
                path: path,
                localFile: localFile,
                overwrite: overwrite,
                onProgress: onProgress
            )
        }
    }

    /// The recursive walk already checked destinations for a fast skip. Apply the same policy when the staged file
    /// is installed, and return false only when another local name (of any kind) holds the destination, not for other transfer failures.
    func downloadSkippingExisting(
        path: String,
        localFile: URL,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)?
    ) async throws -> Bool {
        do {
            try await downloadCore(path: path, localFile: localFile, overwrite: false, skipExisting: true, onProgress: onProgress)
            return true
        } catch is SMBDownloadDestinationCollision {
            try Task.checkCancellation()
            return false
        }
    }

    private func downloadCore(
        path: String,
        localFile: URL,
        overwrite: Bool,
        skipExisting: Bool = false,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)?
    ) async throws {
        try ensureOpen()
        try Task.checkCancellation()
        if !overwrite && !skipExisting && FileManager.default.fileExists(atPath: localFile.path) {
            throw SMBCodecError.localDestination(.alreadyExists)
        }
        let warningSession = liveSession
        let cleanup = SMBLocalCleanup { warningSession.warn($0, $1) }
        let temporaryFile = try makeSMBDownloadTemporaryFile(in: localFile.deletingLastPathComponent())
        let progress = SMBReadStreamProgress()
        try await smbDownloadThroughTemporaryFile(
            to: localFile,
            temporaryFile: temporaryFile,
            overwrite: overwrite,
            skipExisting: skipExisting,
            cleanup: cleanup,
            progress: progress
        ) { handle in
            let sink = SMBDownloadSink(handle: handle)
            try await withReadStreamCore(
                path: path,
                range: nil,
                knownSize: nil,
                onProgress: onProgress,
                progress: progress,
                onChunk: .library { chunk in
                    try await sink.write(chunk)
                }
            )
        }
    }

    /// With `resume: true`, `overwrite` is not used: an existing file is continued after its matching prefix, and a missing
    /// file is created without overwriting, so the upload fails with ``SMBError/nameCollision(status:operation:)`` if
    /// another client creates it first.
    /// - Throws: ``SMBCodecError/invalidValue(_:)`` when `resume` and `atomicReplace` are both true, before anything is sent: a
    ///   resume continues the destination's own contents, which a temporary file would not have.
    /// - Parameter atomicReplace: Write to a temporary file beside `path` and rename it over `path` once complete, so a
    ///   failure leaves `path` as it was. See ``SMBee`` ("Existing destinations").
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public func upload(
        path: String,
        fileURL: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        atomicReplace: Bool = false,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try ensureOpen()
        // Kept for the whole upload: a reconnect must not move its later requests to the new connection (issue 132).
        let (session, treeId) = (self.liveSession, self.treeId)
        guard !(resume && atomicReplace) else {
            throw SMBCodecError.invalidValue("resume and atomicReplace cannot be combined")
        }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { smbCloseIgnoringFailure(handle) }
        let sourceSnapshot = try SMBLocalFileSnapshot(handle: handle)
        let totalBytes = sourceSnapshot.size
        let remoteSize: UInt64
        let target: SMBUploadTarget
        if resume {
            let opened = try await Self.openForUploadResume(session: session, treeId: treeId, path: path)
            remoteSize = opened.remoteSize
            target = .resuming(fileId: opened.fileId, path: path)
            guard remoteSize <= totalBytes else {
                await session.bestEffortClose(treeId: treeId, fileId: target.fileId)
                throw SMBCodecError.invalidValue("remote file is larger than local source")
            }
        } else {
            remoteSize = 0
            target = try await session.openUploadTarget(treeId: treeId, path: path, overwrite: overwrite, atomicReplace: atomicReplace)
        }
        let fileId = target.fileId
        var progress: SMBTransferProgressEmitter?
        do {
            if remoteSize > 0 {
                let comparer = try SMBUploadResumePrefixComparer(handle: handle)
                let readProgress = SMBReadStreamProgress()
                try await SMBClient.streamRead(
                    session: session,
                    treeId: treeId,
                    fileId: fileId,
                    offset: 0,
                    length: remoteSize,
                    progress: readProgress,
                    allowsShortRead: true,
                    onChunk: .library { remote in
                        try await comparer.compare(remote)
                    }
                )
                guard readProgress.received == remoteSize else {
                    throw SMBUploadResumePrefixComparer.mismatch
                }
                let verifiedSize = try await session.queryInfo(treeId: treeId, fileId: fileId).size
                guard verifiedSize == remoteSize else {
                    throw SMBCodecError.invalidValue("remote file changed during upload resume validation")
                }
            }
            try handle.seek(toOffset: remoteSize)
            // Made after the resume's prefix check, so the rate counts from the first WRITE as a read's counts from its
            // first READ (issue 308).
            let transferProgress = SMBTransferProgressEmitter(totalBytes: totalBytes - remoteSize, onProgress: onProgress)
            progress = transferProgress
            let source = SMBLocalUploadSource(
                handle: handle,
                totalBytes: totalBytes,
                initialOffset: remoteSize,
                progress: transferProgress
            )
            try await session.write(
                treeId: treeId,
                fileId: fileId,
                offset: remoteSize
            ) { maxLength in
                try await source.nextChunk(maximumLength: maxLength)
            }
            await transferProgress.finish()
            guard source.bytesTransferred == totalBytes else {
                throw SMBCodecError.invalidValue("local source file ended before its initial size")
            }
            guard try SMBLocalFileSnapshot(handle: handle) == sourceSnapshot else {
                throw SMBCodecError.invalidValue("local source file changed during upload")
            }
            try await session.flush(treeId: treeId, fileId: fileId)
            guard try SMBLocalFileSnapshot(handle: handle) == sourceSnapshot else {
                throw SMBCodecError.invalidValue("local source file changed during upload")
            }
            try await session.commitUploadTarget(treeId: treeId, target)
        } catch {
            // A callback still queued would reach the caller after the error (issue 174); the download waits the same way.
            await progress?.finish()
            await abandonUpload(target, openedOn: session, treeId: treeId)
            throw error
        }
    }

    /// The handle belongs to the connection the upload opened it on, so its CLOSE goes there. After a reconnect that
    /// connection is closed, and the temporary file of an atomic upload (deleted by path, and named uniquely) is deleted on
    /// the current connection instead, as it was before the upload kept its connection (issue 132).
    private func abandonUpload(_ target: SMBUploadTarget, openedOn session: SMBSession, treeId: UInt32) async {
        let (current, currentTreeId) = (self.liveSession, self.treeId)
        guard current !== session, target.temporaryPath != nil, !isClosed else {
            await session.abandonUploadTarget(treeId: treeId, target)
            return
        }
        await session.abandonUploadTarget(treeId: treeId, target, deletingTemporary: false)
        await current.deleteAbandonedUploadTemporary(treeId: currentTreeId, target)
    }

    /// Opens the resume target and reads how much of it is already there, from the CREATE response (issue 202).
    /// A missing file is created with FILE_CREATE: if another client creates it between the two CREATEs, the upload
    /// fails with a name collision instead of truncating that file.
    private static func openForUploadResume(
        session: SMBSession,
        treeId: UInt32,
        path: String
    ) async throws -> (fileId: [UInt8], remoteSize: UInt64) {
        do {
            // The resume target leaves open for the upload that follows.
            // swiftlint:disable:next no_unscoped_smb_create
            let opened = try await session.openHandle(treeId: treeId, request: .uploadResume(path: path))
            return (opened.fileId, opened.stat.size)
        } catch SMBError.notFound {
            // The resume target leaves open for the upload that follows.
            // swiftlint:disable:next no_unscoped_smb_create
            return (try await session.create(treeId: treeId, request: .upload(path: path, overwrite: false)), 0)
        }
    }

    /// - Throws: ``SMBCodecError/invalidValue(_:)`` when `overwrite` is true and `toPath` names `fromPath` (compared ignoring case and Unicode normalization),
    ///   before the source is opened: the overwriting open would truncate the source before it is read.
    /// - Parameter atomicReplace: Write the copy to a temporary file beside `toPath` and rename it over `toPath` once complete,
    ///   so a failure leaves `toPath` as it was. See ``SMBee`` ("Existing destinations").
    public func copy(fromPath: String, toPath: String, overwrite: Bool = false, atomicReplace: Bool = false) async throws {
        try ensureOpen()
        try await liveSession.copyFile(treeId: treeId, fromPath: fromPath, toPath: toPath, overwrite: overwrite, atomicReplace: atomicReplace)
    }

    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Throws: ``SMBError/invalidRecursion(_:)`` when `toPath` is `fromPath` or inside it, and, when `overwrite` is true and `skipExisting` is false, if it is an
    ///   ancestor of `fromPath` that `fromPath` contains again (copying `a\b` into `a` while `a\b\b` exists), before anything is
    ///   written: that copy would overwrite source files before reading them (issue 250).
    public func copyDirectory(
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        dryRun: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try ensureOpen()
        try await liveSession.copyDirectory(
            treeId: treeId,
            fromPath: fromPath,
            toPath: toPath,
            overwrite: overwrite,
            continueOnError: continueOnError,
            skipExisting: skipExisting,
            dryRun: dryRun,
            include: include,
            exclude: exclude,
            perFileTimeout: perFileTimeout,
            onAction: onAction
        )
    }

    /// Downloads the directory tree at `path` over this session. The parameters mean what they mean on the one-shot
    /// `SMBClient.downloadDirectory(host:port:share:path:localDirectory:...)`, which connects and calls this.
    ///
    /// A lost connection, session or share ends the call even with `continueOnError`: the next file could not use it.
    /// - Parameter atomic: Download into a hidden sibling staging directory and move it over `localDirectory` after the
    ///   whole tree succeeds (best-effort; not transactional across filesystems or a crash). `skipExisting` and `resume`
    ///   are ignored with it, and `dryRun` creates no staging directory.
    /// - Parameter onAction: Runs on this transfer's serial callback executor, separate from the wire session.
    ///   Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public func downloadDirectory(
        path: String,
        localDirectory: URL,
        overwrite: Bool = true,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        resume: Bool = false,
        dryRun: Bool = false,
        atomic: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try ensureOpen()
        let warningSession = liveSession
        let cleanup = SMBLocalCleanup { warningSession.warn($0, $1) }
        let targetDirectory = localDirectory.standardizedFileURL
        var stagingDirectory: URL?
        if atomic && !dryRun {
            let parent = targetDirectory.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            stagingDirectory = parent.appendingPathComponent(
                smbSiblingItemName(of: targetDirectory.lastPathComponent, generated: "smbee-\(UUID().uuidString).tmp")
            )
        }
        let failures = SMBRecursiveFailureCollector()
        let actionReporter = onAction.map { _ in SMBRecursiveActionReporter(label: "SMBee.session.download-directory") }
        do {
            try await SMBClient.downloadDirectoryRecursive(
                client: self,
                path: path,
                localDirectory: stagingDirectory ?? targetDirectory,
                actionDirectory: stagingDirectory == nil ? nil : targetDirectory,
                overwrite: overwrite,
                continueOnError: continueOnError,
                skipExisting: atomic ? false : skipExisting,
                resume: atomic ? false : resume,
                dryRun: dryRun,
                include: include,
                exclude: exclude,
                perFileTimeout: perFileTimeout,
                failures: failures,
                actionReporter: actionReporter,
                onAction: onAction,
                onProgress: onProgress,
                depth: 0
            )
            try failures.throwIfNeeded()
            if let stagingDirectory {
                // The final action callback can cancel after the last traversal check.
                // Once installation starts, let it complete without rolling it back: the local I/O run does not
                // observe cancellation. Replacing a tree removes the old one, which can take seconds, so it runs off
                // this actor and leaves the session free for other calls (issue 301).
                try Task.checkCancellation()
                try await SMBLocalFileIO.run {
                    try smbInstallDownloadedItem(
                        stagingDirectory,
                        at: targetDirectory,
                        overwrite: overwrite,
                        fileManager: FileManager.default,
                        cleanup: cleanup
                    )
                }
            }
        } catch {
            if let stagingDirectory {
                await SMBLocalFileIO.run { cleanup.remove(stagingDirectory) }
            }
            throw error
        }
    }

    /// Uploads the local directory tree at `localDirectory` to `path` over this session. The parameters mean what they
    /// mean on the one-shot `SMBClient.uploadDirectory(host:port:share:path:localDirectory:...)`, which connects and
    /// calls this.
    ///
    /// A lost connection, session or share ends the call even with `continueOnError`: the next file could not use it.
    /// - Parameter onAction: Runs on this transfer's serial callback executor, separate from the wire session.
    ///   Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public func uploadDirectory(
        path: String,
        localDirectory: URL,
        overwrite: Bool = true,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        resume: Bool = false,
        dryRun: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try ensureOpen()
        let failures = SMBRecursiveFailureCollector()
        try await SMBClient.uploadDirectoryRecursive(
            client: self,
            path: path,
            localDirectory: localDirectory,
            overwrite: overwrite,
            continueOnError: continueOnError,
            skipExisting: skipExisting,
            resume: resume,
            dryRun: dryRun,
            include: include,
            exclude: exclude,
            perFileTimeout: perFileTimeout,
            failures: failures,
            actionReporter: onAction.map { _ in SMBRecursiveActionReporter(label: "SMBee.session.upload-directory") },
            onAction: onAction,
            onProgress: onProgress,
            depth: 0
        )
        try failures.throwIfNeeded()
    }

    /// - Parameter overwrite: Replace an existing file at `toPath`. When false, an existing `toPath` fails the call. A
    ///   `toPath` that names the file being renamed (a change of letter case) is left to the server. See ``SMBee``
    ///   ("Existing destinations").
    public func rename(fromPath: String, toPath: String, overwrite: Bool = false) async throws {
        try ensureOpen()
        try await liveSession.renamePath(treeId: treeId, fromPath: fromPath, toPath: toPath, overwrite: overwrite)
    }

    @available(*, deprecated, renamed: "rename(fromPath:toPath:overwrite:)", message: "Use overwrite: (same meaning).")
    public func rename(fromPath: String, toPath: String, replaceIfExists: Bool) async throws {
        try await rename(fromPath: fromPath, toPath: toPath, overwrite: replaceIfExists)
    }

    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Throws: ``SMBError/invalidRecursion(_:)`` when `recursive` is true and `path` names the share root (`""`, `/` or `\`), dry runs included.
    ///   With `recursive` true, the server decides whether `path` is a file or a directory; `directory` only saves a round trip.
    ///   A dry run opens `path` read-only to plan its contents, so it throws ``SMBError/notFound(status:operation:)`` for a missing
    ///   path, and it can throw an open error such as ``SMBError/accessDenied(status:operation:)``. A symbolic link at `path`
    ///   that the server follows is deleted as what it points to.
    ///   Without `recursive`, a directory that is not empty throws ``SMBError/directoryNotEmpty(status:operation:)`` and stays
    ///   as it was. A dry run without `recursive` sends nothing, so it reports such a directory as deleted.
    public func delete(
        path: String,
        directory: Bool = false,
        recursive: Bool = false,
        continueOnError: Bool = false,
        dryRun: Bool = false,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try ensureOpen()
        try await liveSession.delete(
            treeId: treeId,
            path: path,
            directory: directory,
            recursive: recursive,
            continueOnError: continueOnError,
            dryRun: dryRun,
            onAction: onAction
        )
    }

    public func updateMetadata(path: String, update: SMBFileMetadataUpdate, directory: Bool = false) async throws {
        try ensureOpen()
        try await liveSession.updateMetadata(treeId: treeId, path: path, directory: directory, update: update)
    }

    private func ensureOpen() throws {
        if isClosed {
            throw SMBError.connectionLost(operation: "SESSION")
        }
    }
}

/// `directoryEntry(matching:)` の結果選択 (pure)。親を全部列挙した項目から、
/// leaf に一致する 1 件を選ぶ (server の pattern は使わない。理由は `directoryEntry(matching:)` の doc)。
///
/// 一致は 4 段で、前の段ほど強い:
/// 1. UTF-8 のバイト一致
/// 2. 正規等価 (`String ==`)。大文字小文字は区別する
/// 3. 大文字小文字だけを無視し、正規化の形 (NFC / NFD) は揃える一致 (`.literal`)
/// 4. 大文字小文字と正規等価を両方無視する一致
///
/// 1 を `String ==` にしない。`==` は正規等価なので、`é` (NFC) と `e\u{301}` (NFD) の
/// 兄弟が並ぶ共有 (Samba は名前をバイトのまま保存する) で、列挙の先に来た別の綴りの
/// 実体を返す。2 を 3 より前に置く。正規化を同一視し大文字小文字を区別する共有
/// (ZFS の `normalization=formC` を Samba の `case sensitive = yes` で出す等) では、
/// 小文字の NFD と大文字の NFC が並ぶとき、小文字の NFC で書いた先は小文字の NFD で、
/// 3 を先にすると大文字の方を返す。4 を消さない。名前を正規化して保存する server では、
/// 書いた綴りと保存形の正規化の形が違い、大文字小文字も畳む server では 4 でしか保存形を
/// 引けない (消すと canonical 名が nil になり、呼び出し側は要求の綴りのまま扱う)。
///
/// 名前だけの照合なので、server の特性 (正規化・大文字小文字を同一視するか) によっては
/// 存在しない名前に別の実体を返す (正規化を区別する共有で、NFD の名前を引き NFC だけが
/// ある等)。また 3・4 は Foundation の full case folding (`ß` → `ss`) なので、
/// server の大文字小文字の畳み方より広い。
enum SMBDirectoryEntrySelection {
    static func entry(matching leaf: String, from entries: [SMBDirectoryEntry]) -> SMBDirectoryEntry? {
        if let exact = entries.first(where: { $0.name.utf8.elementsEqual(leaf.utf8) }) {
            return exact
        }
        if let canonicallyEquivalent = entries.first(where: { $0.name == leaf }) {
            return canonicallyEquivalent
        }
        if let sameForm = entries.first(where: {
            $0.name.compare(leaf, options: [.caseInsensitive, .literal]) == .orderedSame
        }) {
            return sameForm
        }
        return entries.first { $0.name.compare(leaf, options: [.caseInsensitive]) == .orderedSame }
    }
}

/// QUERY_DIRECTORY のページが進んだかを見る指紋。名前は UTF-8 のバイトで入れる。
/// `String` で持たない。`String` の等しさとハッシュは正規等価なので、NFC と NFD の綴りだけが
/// 違う兄弟が別のページに分かれると、2 ページ目を「進まなかった」と読んで列挙を落とす。
enum SMBDirectoryPageFingerprint {
    static func make(_ page: SMB2DirectoryPage) -> [UInt8] {
        // Each field carries its length, so a name holding the bytes of another field cannot make two pages equal.
        var bytes: [UInt8] = []
        func append(_ field: [UInt8]) {
            withUnsafeBytes(of: UInt32(field.count).littleEndian) { bytes.append(contentsOf: $0) }
            bytes.append(contentsOf: field)
        }
        withUnsafeBytes(of: UInt32(page.entries.count).littleEndian) { bytes.append(contentsOf: $0) }
        for entry in page.entries {
            append(Array(entry.name.utf8))
            append(Array("\(entry.fileSize):\(entry.isDirectory)".utf8))
        }
        for name in page.undecodableNames {
            append(name)
        }
        return bytes
    }
}
