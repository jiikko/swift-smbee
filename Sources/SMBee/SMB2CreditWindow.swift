import Foundation

private final class SMB2CreditWindowFastState: @unchecked Sendable {
    struct Reservation: Sendable {
        let charge: UInt16
        let remainingBalance: UInt32
    }

    private let lock = NSLock()
    private var available: UInt32
    private var failed = false
    private var waitersPending = false
    private var servicingWaiters = false
    private var acquisitionHookInstalled = false
    private var grantHookInstalled = false
    private var receivedGrantReceiptCount = 0

    init(initialCredits: UInt32) {
        available = initialCredits
    }

    var balance: UInt32 {
        lock.withLock { available }
    }

    var grantReceiptCount: Int {
        lock.withLock { receivedGrantReceiptCount }
    }

    func setAcquisitionHookInstalled(_ installed: Bool) {
        lock.withLock { acquisitionHookInstalled = installed }
    }

    func setGrantHookInstalled(_ installed: Bool) {
        lock.withLock { grantHookInstalled = installed }
    }

    func tryReserve(
        upTo requestedCharge: UInt16,
        minimumCharge: UInt16,
        onlyWithoutHooks: Bool
    ) -> Reservation? {
        lock.withLock {
            guard !failed, !servicingWaiters,
                  !onlyWithoutHooks || !acquisitionHookInstalled,
                  requestedCharge > 0, minimumCharge > 0,
                  available >= UInt32(minimumCharge) else {
                return nil
            }
            let charge = min(UInt32(requestedCharge), available)
            available -= charge
            return Reservation(charge: UInt16(charge), remainingBalance: available)
        }
    }

    func reserveForWaiter(upTo requestedCharge: UInt16) -> Reservation? {
        lock.withLock {
            guard !failed, requestedCharge > 0, available > 0 else { return nil }
            let charge = min(UInt32(requestedCharge), available)
            available -= charge
            return Reservation(charge: UInt16(charge), remainingBalance: available)
        }
    }

    func grantSynchronously(totalCredits: UInt64, receiptCount: Int) -> UInt32? {
        lock.withLock {
            guard isUncontended, !grantHookInstalled else { return nil }
            return applyGrant(totalCredits: totalCredits, receiptCount: receiptCount)
        }
    }

    func grantFromActor(totalCredits: UInt64, receiptCount: Int) -> UInt32 {
        lock.withLock {
            guard !failed else { return available }
            servicingWaiters = waitersPending
            return applyGrant(totalCredits: totalCredits, receiptCount: receiptCount)
        }
    }

    func refundSynchronously(_ charge: UInt16) -> UInt32? {
        lock.withLock {
            guard isUncontended, charge > 0 else { return nil }
            available = SMB2Credit.balanceAfterReceiving(current: available, granted: charge)
            return available
        }
    }

    func refund(_ charge: UInt16) -> UInt32 {
        lock.withLock {
            guard !failed, charge > 0 else { return available }
            servicingWaiters = waitersPending
            available = SMB2Credit.balanceAfterReceiving(current: available, granted: charge)
            return available
        }
    }

    func setWaitersPending(_ pending: Bool) {
        lock.withLock { waitersPending = pending }
    }

    func beginWaiterDrain() {
        lock.withLock { servicingWaiters = waitersPending }
    }

    func endWaiterDrain(waitersPending: Bool) {
        lock.withLock {
            self.waitersPending = waitersPending
            servicingWaiters = false
        }
    }

    func markFailed() {
        lock.withLock { failed = true }
    }

    /// Read under `lock`: no waiter is queued or being served, so credits can land without the actor's drain.
    private var isUncontended: Bool {
        !failed && !waitersPending && !servicingWaiters
    }

    private func applyGrant(totalCredits: UInt64, receiptCount: Int) -> UInt32 {
        let (sum, overflow) = UInt64(available).addingReportingOverflow(totalCredits)
        available = overflow || sum > UInt64(UInt32.max) ? UInt32.max : UInt32(sum)
        receivedGrantReceiptCount += receiptCount
        return available
    }
}

actor SMB2CreditWindow {
    private enum State {
        case active
        case failed(Error)
    }

    private struct Waiter {
        let charge: UInt16
        let minimumCharge: UInt16
        let id: UInt64
        let messageId: UInt64?
        let command: UInt16?
        let treeIdentity: SMBTreeIdentity?
        let requestIdentity: SMBRequestIdentity?
        let cancellationToken: SMBTreeCreditCancellationToken?
        let enqueuedAt: ContinuousClock.Instant?
        let continuation: CheckedContinuation<SMB2CreditWindowFastState.Reservation, Error>
    }

    private struct PendingWaiterCountObserver {
        let id: UInt64
        let target: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private nonisolated let fastState: SMB2CreditWindowFastState
    private var grantActorHookForTesting: (@Sendable () async -> Void)?
    private let diagnosticSessionId: String
    private var waiters: [Waiter] = []
    private var scopedReservationTokens: [SMBRequestIdentity: SMBTreeCreditCancellationToken] = [:]
    private var waiterCountWaiters: [PendingWaiterCountObserver] = []
    private var nextWaiterId: UInt64 = 0
    private var nextWaiterCountObserverId: UInt64 = 0
    private var state: State = .active
    private var reservationAcquiredHookForTesting: (@Sendable (UInt16) async -> Void)?

    init(initialCredits: UInt32 = 1, diagnosticSessionId: String) {
        fastState = SMB2CreditWindowFastState(initialCredits: initialCredits)
        self.diagnosticSessionId = diagnosticSessionId
    }

    var balance: UInt32 {
        fastState.balance
    }

    nonisolated var balanceSnapshot: UInt32 {
        fastState.balance
    }

    nonisolated func reserveIfAvailable(charge: UInt16) -> UInt32? {
        fastState.tryReserve(upTo: charge, minimumCharge: charge, onlyWithoutHooks: true)?.remainingBalance
    }

    /// Synchronous Tree-scoped reservation for the uncontended path. The caller remains
    /// in its actor turn, so no cancellation token or additional actor hop is needed.
    nonisolated func reserveIfAvailable(
        charge: UInt16,
        treeIdentity: SMBTreeIdentity,
        requestIdentity: SMBRequestIdentity
    ) -> UInt32? {
        guard treeIdentity.sessionInstance == requestIdentity.sessionInstance,
              treeIdentity.generation == requestIdentity.generation else { return nil }
        return fastState.tryReserve(upTo: charge, minimumCharge: charge, onlyWithoutHooks: true)?.remainingBalance
    }

    /// Tree-scoped uncontended reservation. It preserves the synchronous fast path while
    /// atomically claiming the request's one-shot cancellation token.
    nonisolated func reserveIfAvailable(
        charge: UInt16,
        treeIdentity: SMBTreeIdentity,
        requestIdentity: SMBRequestIdentity,
        cancellationToken: SMBTreeCreditCancellationToken
    ) -> UInt32? {
        guard cancellationToken.tree == treeIdentity,
              cancellationToken.request == requestIdentity,
              !cancellationToken.isCancelled,
              let reservation = fastState.tryReserve(
                  upTo: charge,
                  minimumCharge: charge,
                  onlyWithoutHooks: true
              ) else {
            return nil
        }
        switch cancellationToken.claimGrant(charge: reservation.charge) {
        case .owned:
            guard cancellationToken.acceptGrant() else { return nil }
            return reservation.remainingBalance
        case .refundOnce, .rejected:
            _ = fastState.refund(reservation.charge)
            return nil
        }
    }

    nonisolated func reserveUpToIfAvailable(
        maximumCharge: UInt16,
        treeIdentity: SMBTreeIdentity,
        requestIdentity: SMBRequestIdentity
    ) -> UInt16? {
        guard treeIdentity.sessionInstance == requestIdentity.sessionInstance,
              treeIdentity.generation == requestIdentity.generation else {
            return nil
        }
        return fastState.tryReserve(upTo: maximumCharge, minimumCharge: 1, onlyWithoutHooks: true)?.charge
    }

    nonisolated func reserveUpToIfAvailableWithBalance(
        maximumCharge: UInt16,
        treeIdentity: SMBTreeIdentity,
        requestIdentity: SMBRequestIdentity
    ) -> (charge: UInt16, balance: UInt32)? {
        guard treeIdentity.sessionInstance == requestIdentity.sessionInstance,
              treeIdentity.generation == requestIdentity.generation,
              let reservation = fastState.tryReserve(
                  upTo: maximumCharge,
                  minimumCharge: 1,
                  onlyWithoutHooks: true
              ) else {
            return nil
        }
        return (reservation.charge, reservation.remainingBalance)
    }

    nonisolated func grantIfUncontended(totalCredits: UInt64, receiptCount: Int) -> UInt32? {
        fastState.grantSynchronously(totalCredits: totalCredits, receiptCount: receiptCount)
    }

    /// With no waiter queued or being served there is nobody for `refund` to resume, so the refund lands in the
    /// caller's actor turn. A waiter enqueued just after this rechecks the balance (`resumeReadyWaiters` after append).
    nonisolated func refundIfUncontended(charge: UInt16) -> UInt32? {
        fastState.refundSynchronously(charge)
    }

    var pendingWaiterCount: Int {
        waiters.count
    }

    func waitForPendingWaiterCount(atLeast count: Int) async {
        let id = nextWaiterCountObserverId
        nextWaiterCountObserverId &+= 1
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || waiters.count >= count || isFailed {
                    continuation.resume()
                } else {
                    waiterCountWaiters.append(PendingWaiterCountObserver(
                        id: id,
                        target: count,
                        continuation: continuation
                    ))
                }
            }
        } onCancel: {
            Task { await self.cancelPendingWaiterCountObserver(id: id) }
        }
    }

    var pendingWaiterCountObserverCountForTesting: Int {
        waiterCountWaiters.count
    }

    var pendingWaiterRequestIdentitiesForTesting: [SMBRequestIdentity?] {
        waiters.map(\.requestIdentity)
    }

    func setReservationAcquiredHookForTesting(_ hook: (@Sendable (UInt16) async -> Void)?) {
        reservationAcquiredHookForTesting = hook
        fastState.setAcquisitionHookInstalled(hook != nil)
    }

    func reserve(
        charge requestedCharge: UInt16,
        messageId: UInt64? = nil,
        command: UInt16? = nil
    ) async throws -> UInt32 {
        let reservation = try await reserveCredits(
            upTo: requestedCharge,
            minimumCharge: requestedCharge,
            messageId: messageId,
            command: command
        )
        await reservationAcquiredHookForTesting?(reservation.charge)
        return reservation.remainingBalance
    }

    func reserve(
        charge requestedCharge: UInt16,
        command: UInt16,
        treeIdentity: SMBTreeIdentity,
        requestIdentity: SMBRequestIdentity,
        cancellationToken: SMBTreeCreditCancellationToken
    ) async throws -> UInt32 {
        try await withScopedReservation(
            treeIdentity: treeIdentity,
            requestIdentity: requestIdentity,
            cancellationToken: cancellationToken
        ) {
            let reservation = try await reserveCredits(
                upTo: requestedCharge,
                minimumCharge: requestedCharge,
                messageId: nil,
                command: command,
                treeIdentity: treeIdentity,
                requestIdentity: requestIdentity,
                cancellationToken: cancellationToken
            )
            try await acceptScopedGrant(reservation, cancellationToken: cancellationToken)
            return reservation.remainingBalance
        }
    }

    /// Reserves credits for one Tree-scoped request. The caller creates the token before
    /// entering this actor; Tree quarantine can therefore cancel before waiter registration.
    /// Production requests use this overload after Tree identity and request owner capture.
    func reserveUpTo(
        maximumCharge: UInt16,
        command: UInt16,
        treeIdentity: SMBTreeIdentity,
        requestIdentity: SMBRequestIdentity,
        cancellationToken: SMBTreeCreditCancellationToken
    ) async throws -> UInt16 {
        try await withScopedReservation(
            treeIdentity: treeIdentity,
            requestIdentity: requestIdentity,
            cancellationToken: cancellationToken
        ) {
            let reservation = try await reserveUpToResult(
                maximumCharge: maximumCharge,
                waitIfUnavailable: true,
                messageId: nil,
                command: command,
                treeIdentity: treeIdentity,
                requestIdentity: requestIdentity,
                cancellationToken: cancellationToken
            )
            try await acceptScopedGrant(reservation, cancellationToken: cancellationToken)
            return reservation.charge
        }
    }

    /// Performs the same immediate reservation as `reserveUpTo`, but optionally returns
    /// charge zero instead of joining the FIFO waiter queue. A non-waiting attempt does not
    /// consume credits ahead of an already parked waiter.
    func reserveUpTo(
        maximumCharge: UInt16,
        waitIfUnavailable: Bool,
        messageId: UInt64? = nil,
        command: UInt16? = nil
    ) async throws -> UInt16 {
        try await reserveUpToResult(
            maximumCharge: maximumCharge,
            waitIfUnavailable: waitIfUnavailable,
            messageId: messageId,
            command: command
        ).charge
    }

    /// Reserves credits and returns the remaining shared balance from the same actor turn.
    /// READ admission uses the balance to avoid a second, empty reservation after consuming
    /// the last credit in a single-credit stream.
    func reserveUpToWithBalance(
        maximumCharge: UInt16,
        waitIfUnavailable: Bool,
        messageId: UInt64? = nil,
        command: UInt16? = nil
    ) async throws -> (charge: UInt16, balance: UInt32) {
        let reservation = try await reserveUpToResult(
            maximumCharge: maximumCharge,
            waitIfUnavailable: waitIfUnavailable,
            messageId: messageId,
            command: command
        )
        return (reservation.charge, reservation.remainingBalance)
    }

    /// Tree-scoped transfer preparation. The token is registered before this actor can park
    /// the waiter, so quarantine can cancel either an already parked or a late-arriving wait.
    func reserveUpToWithBalance(
        maximumCharge: UInt16,
        waitIfUnavailable: Bool,
        command: UInt16,
        treeIdentity: SMBTreeIdentity,
        requestIdentity: SMBRequestIdentity,
        cancellationToken: SMBTreeCreditCancellationToken
    ) async throws -> (charge: UInt16, balance: UInt32) {
        try await withScopedReservation(
            treeIdentity: treeIdentity,
            requestIdentity: requestIdentity,
            cancellationToken: cancellationToken
        ) {
            let reservation = try await reserveUpToResult(
                maximumCharge: maximumCharge,
                waitIfUnavailable: waitIfUnavailable,
                messageId: nil,
                command: command,
                treeIdentity: treeIdentity,
                requestIdentity: requestIdentity,
                cancellationToken: cancellationToken
            )
            try await acceptScopedGrant(reservation, cancellationToken: cancellationToken)
            return (reservation.charge, reservation.remainingBalance)
        }
    }

    /// The token stays registered until `body` returns, so tree quarantine can cancel the reservation at any point up to
    /// the grant's acceptance. A token for another tree or request, or a second reservation for the same request, is refused.
    private func withScopedReservation<Result: Sendable>(
        treeIdentity: SMBTreeIdentity,
        requestIdentity: SMBRequestIdentity,
        cancellationToken: SMBTreeCreditCancellationToken,
        _ body: () async throws -> Result
    ) async throws -> Result {
        guard cancellationToken.tree == treeIdentity,
              cancellationToken.request == requestIdentity,
              scopedReservationTokens[requestIdentity] == nil else {
            throw CancellationError()
        }
        scopedReservationTokens[requestIdentity] = cancellationToken
        defer { scopedReservationTokens.removeValue(forKey: requestIdentity) }
        guard !cancellationToken.isCancelled else { throw CancellationError() }
        return try await body()
    }

    /// Takes a claimed grant for its caller. Until then tree quarantine can cancel the token and refund the grant once, so a
    /// cancellation that wins throws here. A charge of zero claimed nothing (`reserveCredits`), so there is nothing to accept.
    /// The token's hooks run between the claim and the acceptance; `reservationAcquiredHookForTesting` runs after it, while
    /// the caller owns the credits.
    private func acceptScopedGrant(
        _ reservation: SMB2CreditWindowFastState.Reservation,
        cancellationToken: SMBTreeCreditCancellationToken
    ) async throws {
        // Optional-chained so an unset hook adds no suspension between claim and accept.
        await cancellationToken.refundInterleavingHookForTesting?(.grantClaimedBeforeAccept(charge: reservation.charge))
        if let grantGate = cancellationToken.grantClaimedBeforeAcceptForTesting?(reservation.charge) {
            await grantGate.value
        }
        guard reservation.charge > 0 else { return }
        guard cancellationToken.acceptGrant() else { throw CancellationError() }
        await reservationAcquiredHookForTesting?(reservation.charge)
    }

    private func reserveUpToResult(
        maximumCharge: UInt16,
        waitIfUnavailable: Bool,
        messageId: UInt64?,
        command: UInt16?,
        treeIdentity: SMBTreeIdentity? = nil,
        requestIdentity: SMBRequestIdentity? = nil,
        cancellationToken: SMBTreeCreditCancellationToken? = nil
    ) async throws -> SMB2CreditWindowFastState.Reservation {
        let reservation = try await reserveCredits(
            upTo: maximumCharge,
            minimumCharge: 1,
            messageId: messageId,
            command: command,
            waitIfUnavailable: waitIfUnavailable,
            preserveWaiterFIFO: !waitIfUnavailable,
            treeIdentity: treeIdentity,
            requestIdentity: requestIdentity,
            cancellationToken: cancellationToken
        )
        if cancellationToken == nil, waitIfUnavailable || reservation.charge > 0 {
            await reservationAcquiredHookForTesting?(reservation.charge)
        }
        return reservation
    }

    private func reserveCredits(
        upTo requestedCharge: UInt16,
        minimumCharge: UInt16,
        messageId: UInt64?,
        command: UInt16?,
        waitIfUnavailable: Bool = true,
        preserveWaiterFIFO: Bool = false,
        treeIdentity: SMBTreeIdentity? = nil,
        requestIdentity: SMBRequestIdentity? = nil,
        cancellationToken: SMBTreeCreditCancellationToken? = nil
    ) async throws -> SMB2CreditWindowFastState.Reservation {
        if case .failed(let error) = state {
            throw error
        }
        if let cancellationToken, cancellationToken.isCancelled {
            throw CancellationError()
        }
        guard requestedCharge > 0, minimumCharge > 0 else {
            return SMB2CreditWindowFastState.Reservation(charge: 0, remainingBalance: balance)
        }
        if !preserveWaiterFIFO || waiters.isEmpty,
           let reservation = fastState.tryReserve(
               upTo: requestedCharge,
               minimumCharge: minimumCharge,
               onlyWithoutHooks: false
           ) {
            if let cancellationToken {
                let claim = cancellationToken.claimGrant(charge: reservation.charge)
                switch claim {
                case .owned:
                    break
                case .refundOnce, .rejected:
                    _ = fastState.refund(reservation.charge)
                    throw CancellationError()
                }
            }
            return reservation
        }
        guard waitIfUnavailable else {
            return SMB2CreditWindowFastState.Reservation(charge: 0, remainingBalance: balance)
        }
        let id = nextWaiterId
        nextWaiterId += 1
        // A waiter blocks until the server grants credits; if no response is coming
        // (cancelled operation, dead session) that wait must not outlive the task
        // (issues/013). Cancellation removes the waiter and throws.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if case .failed(let error) = state {
                    continuation.resume(throwing: error)
                    return
                }
                if let cancellationToken, cancellationToken.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let enqueuedAt = SMBPerfLog.effectiveIsEnabled ? ContinuousClock.now : nil
                fastState.setWaitersPending(true)
                waiters.append(Waiter(
                    charge: requestedCharge,
                    minimumCharge: minimumCharge,
                    id: id,
                    messageId: messageId,
                    command: command,
                    treeIdentity: treeIdentity,
                    requestIdentity: requestIdentity,
                    cancellationToken: cancellationToken,
                    enqueuedAt: enqueuedAt,
                    continuation: continuation
                ))
                resumeWaiterCountWaiters()
                SMBPerfLog.wire(
                    "credit_wait",
                    session: diagnosticSessionId,
                    "\(Self.identityFields(messageId: messageId, requestIdentity: requestIdentity, command: command))" +
                        "charge=\(requestedCharge) available=\(balance) waiters=\(waiters.count) " +
                        "ts_ns=\(SMBPerfLog.timestampNanoseconds())"
                )
                resumeReadyWaiters()
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    /// Teardown drain: every parked waiter is resumed with `error`. Without this, waiters
    /// leak when the session dies while credits are exhausted (issues/010 §B — grant only
    /// arrives from received responses, which stop on transport failure).
    func failAllWaiters(_ error: Error) {
        SMBPerfLog.wire("victim_credit_waiters", session: diagnosticSessionId, "count=\(waiters.count)")
        fastState.markFailed()
        state = .failed(error)
        let parked = waiters
        waiters.removeAll()
        fastState.setWaitersPending(false)
        resumeAllWaiterCountObservers()
        for waiter in parked {
            waiter.continuation.resume(throwing: error)
        }
    }

    /// Cancels only the selected requests in one Tree incarnation. The shared credit window
    /// remains active, so unrelated Tree waiters and the transport retain their FIFO state.
    @discardableResult
    func cancelWaiters(
        treeIdentity: SMBTreeIdentity,
        requestIdentities: Set<SMBRequestIdentity>,
        error: Error
    ) -> Int {
        guard !requestIdentities.isEmpty else { return 0 }

        for requestIdentity in requestIdentities {
            guard let token = scopedReservationTokens[requestIdentity], token.tree == treeIdentity else { continue }
            if let charge = token.cancel() { _ = fastState.refund(charge) }
        }

        fastState.beginWaiterDrain()
        var cancelledCount = 0
        var retained: [Waiter] = []
        retained.reserveCapacity(waiters.count)
        for waiter in waiters {
            let matchesTree = waiter.treeIdentity == treeIdentity
            var matchesRequest = false
            if let requestIdentity = waiter.requestIdentity {
                matchesRequest = requestIdentities.contains(requestIdentity)
            }
            if matchesTree && matchesRequest {
                if let token = waiter.cancellationToken, let charge = token.cancel() {
                    _ = fastState.refund(charge)
                }
                cancelledCount += 1
                waiter.continuation.resume(throwing: error)
            } else {
                retained.append(waiter)
            }
        }
        waiters = retained
        resumeReadyWaiters()
        return cancelledCount
    }

    private func cancelWaiter(id: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        fastState.beginWaiterDrain()
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
        resumeWaiterCountWaiters()
        resumeReadyWaiters()
    }

    func grant(_ credits: UInt16) async -> UInt32 {
        await grant(totalCredits: UInt64(credits), receiptCount: 1)
    }

    /// Applies all validated slices from one response chain in a single actor hop while
    /// retaining one receipt count per slice. Adding nonnegative grants in one saturated
    /// batch is equivalent to applying them individually in wire order.
    func grant(totalCredits: UInt64, receiptCount: Int) async -> UInt32 {
        await grantActorHookForTesting?()
        if case .failed = state { return balance }
        _ = fastState.grantFromActor(totalCredits: totalCredits, receiptCount: receiptCount)
        resumeReadyWaiters()
        return balance
    }

    func grantReceiptCountForTesting() -> Int {
        fastState.grantReceiptCount
    }

    func setGrantActorHookForTesting(_ hook: (@Sendable () async -> Void)?) {
        grantActorHookForTesting = hook
        fastState.setGrantHookInstalled(hook != nil)
    }

    func refund(charge requestedCharge: UInt16) -> UInt32 {
        if case .failed = state { return balance }
        let refundedBalance = fastState.refund(requestedCharge)
        resumeReadyWaiters()
        return refundedBalance
    }

    private func resumeReadyWaiters() {
        // FIFO on purpose: only the head waiter is considered, even when a later waiter's
        // smaller charge would fit the current balance. First-fit would let a stream of
        // small requests starve a large multi-credit READ/WRITE indefinitely; the cost is
        // head-of-line blocking while the window refills (issues/012 §3).
        // The fast path (`SMB2CreditWindowFastState.tryReserve`) still lets a new reservation take credit while
        // waiters are queued, but only what a drain left after the head: every grant reaches this drain first.
        // Making new reservations queue behind the head instead would turn a fixed-charge head that the balance
        // cannot cover (QUERY_DIRECTORY sized from an earlier balance) into a whole-session stall when the server
        // throttles grants and only a parked request (CHANGE_NOTIFY) is in flight. Revisit with a trace of a
        // fixed-charge request starving under a credit-capped server (issue 211, record 1).
        fastState.beginWaiterDrain()
        while let waiter = waiters.first, balance >= UInt32(waiter.minimumCharge) {
            waiters.removeFirst()
            guard let reservation = fastState.reserveForWaiter(upTo: waiter.charge) else { break }
            if let cancellationToken = waiter.cancellationToken {
                let claim = cancellationToken.claimGrant(charge: reservation.charge)
                switch claim {
                case .owned:
                    break
                case .refundOnce, .rejected:
                    _ = fastState.refund(reservation.charge)
                    waiter.continuation.resume(throwing: CancellationError())
                    continue
                }
            }
            if let enqueuedAt = waiter.enqueuedAt {
                SMBPerfLog.wire(
                    "credit_granted",
                    session: diagnosticSessionId,
                    "\(Self.identityFields(messageId: waiter.messageId, requestIdentity: waiter.requestIdentity, command: waiter.command))" +
                        "charge=\(reservation.charge) " +
                        "waited_ms=\(SMBPerfLog.milliseconds(ContinuousClock.now - enqueuedAt)) " +
                        "ts_ns=\(SMBPerfLog.timestampNanoseconds())"
                )
            }
            waiter.continuation.resume(returning: reservation)
        }
        fastState.endWaiterDrain(waitersPending: !waiters.isEmpty)
        resumeWaiterCountWaiters()
    }

    private func resumeWaiterCountWaiters() {
        var remaining: [PendingWaiterCountObserver] = []
        for observer in waiterCountWaiters {
            if waiters.count >= observer.target {
                observer.continuation.resume()
            } else {
                remaining.append(observer)
            }
        }
        waiterCountWaiters = remaining
    }

    private func resumeAllWaiterCountObservers() {
        let observers = waiterCountWaiters
        waiterCountWaiters.removeAll()
        for observer in observers {
            observer.continuation.resume()
        }
    }

    private func cancelPendingWaiterCountObserver(id: UInt64) {
        guard let index = waiterCountWaiters.firstIndex(where: { $0.id == id }) else { return }
        let observer = waiterCountWaiters.remove(at: index)
        observer.continuation.resume()
    }

    private var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    private static func identityFields(messageId: UInt64?, requestIdentity: SMBRequestIdentity?, command: UInt16?) -> String {
        var fields = ""
        if let messageId {
            fields += "message_id=\(messageId) "
        }
        if let requestIdentity {
            fields += "request=\(requestIdentity.requestSequence) "
        }
        if let command {
            fields += "command=\(command) "
        }
        return fields
    }
}

enum SMBTreeCreditGrantClaim: Sendable {
    case owned
    case refundOnce
    case rejected
}

enum SMBCleanupCreditRefundInterleavingPoint: Sendable {
    case grantClaimedBeforeAccept(charge: UInt16)
    case refundPending(charge: UInt16)
}

/// Short-lived cancel/grant arbitration for one scoped reservation. It is created before
/// entering the credit actor so quarantine can win before a waiter is registered.
final class SMBTreeCreditCancellationToken: @unchecked Sendable {
    private enum State {
        case active
        case cancelled
        case grantPending(UInt16)
        case accepted
        case refundIssued
    }

    private let lock = NSLock()
    private var state: State = .active
    let refundInterleavingHookForTesting:
        (@Sendable (SMBCleanupCreditRefundInterleavingPoint) async -> Void)?
    let grantClaimedBeforeAcceptForTesting: (@Sendable (UInt16) -> Task<Void, Never>?)?
    let tree: SMBTreeIdentity
    let request: SMBRequestIdentity

    init(
        tree: SMBTreeIdentity,
        request: SMBRequestIdentity,
        refundInterleavingHookForTesting:
            (@Sendable (SMBCleanupCreditRefundInterleavingPoint) async -> Void)? = nil,
        grantClaimedBeforeAcceptForTesting: (@Sendable (UInt16) -> Task<Void, Never>?)? = nil
    ) {
        self.tree = tree
        self.request = request
        self.refundInterleavingHookForTesting = refundInterleavingHookForTesting
        self.grantClaimedBeforeAcceptForTesting = grantClaimedBeforeAcceptForTesting
    }

    var isCancelled: Bool {
        lock.withLock {
            switch state {
            case .cancelled, .refundIssued: return true
            case .active, .grantPending, .accepted: return false
            }
        }
    }

    var hasClaimedOrAcceptedGrant: Bool {
        lock.withLock {
            switch state {
            case .grantPending, .accepted: return true
            case .active, .cancelled, .refundIssued: return false
            }
        }
    }

    func claimGrant(charge: UInt16) -> SMBTreeCreditGrantClaim {
        lock.withLock {
            switch state {
            case .active:
                state = .grantPending(charge)
                return .owned
            case .cancelled:
                state = .refundIssued
                return .refundOnce
            case .grantPending, .accepted, .refundIssued:
                return .rejected
            }
        }
    }

    func acceptGrant() -> Bool {
        lock.withLock {
            guard case .grantPending = state else { return false }
            state = .accepted
            return true
        }
    }

    /// Returns a claimed but not yet delivered grant exactly once. A grant already accepted
    /// by its caller belongs to that caller's later precommit retirement path.
    func cancel() -> UInt16? {
        lock.withLock {
            switch state {
            case .active:
                state = .cancelled
                return nil
            case .grantPending(let charge):
                state = .refundIssued
                return charge
            case .cancelled, .accepted, .refundIssued:
                return nil
            }
        }
    }
}
