import Foundation

/// Identifies one published TREE_CONNECT incarnation. Numeric TreeIds can be reused, so
/// this value also carries the exact session generation and a session-local sequence.
struct SMBTreeIdentity: Hashable, Sendable {
    let sessionInstance: UUID
    let generation: UInt64
    let treeId: UInt32
    let incarnationSequence: UInt64

    static func == (lhs: SMBTreeIdentity, rhs: SMBTreeIdentity) -> Bool {
        lhs.sessionInstance == rhs.sessionInstance
            && lhs.generation == rhs.generation
            && lhs.treeId == rhs.treeId
            && lhs.incarnationSequence == rhs.incarnationSequence
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(sessionInstance)
        hasher.combine(generation)
        hasher.combine(treeId)
        hasher.combine(incarnationSequence)
    }
}

struct SMBSessionIncarnationIdentity: Hashable, Sendable {
    let sessionInstance: UUID
    let generation: UInt64

    static func == (lhs: SMBSessionIncarnationIdentity, rhs: SMBSessionIncarnationIdentity) -> Bool {
        lhs.sessionInstance == rhs.sessionInstance && lhs.generation == rhs.generation
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(sessionInstance)
        hasher.combine(generation)
    }
}

/// Absolute cleanup deadlines are captured when cleanup intent is registered. A request
/// timeout can shorten the hard bound, but nil still leaves the finite hard grace in force.
struct SMBCleanupDeadlines: Sendable, Equatable {
    let intentAt: ContinuousClock.Instant
    let softAt: ContinuousClock.Instant
    let hardAt: ContinuousClock.Instant

    init(
        intentAt: ContinuousClock.Instant,
        softBudget: Duration = .seconds(5),
        hardGrace: Duration = .seconds(60),
        requestTimeout: Duration? = nil
    ) {
        precondition(hardGrace > .zero)
        // softBudget and requestTimeout come from the caller (`cleanupTimeout:` and `requestTimeout:` of the public
        // initializer, which does not throw). A negative one is a deadline already past, so it counts as zero instead of
        // trapping (issue 142).
        let softBudget = max(softBudget, .zero)
        let requestTimeout = requestTimeout.map { max($0, .zero) }
        self.intentAt = intentAt
        softAt = intentAt.advanced(by: softBudget)
        hardAt = softAt.advanced(by: min(requestTimeout ?? hardGrace, hardGrace))
    }

    init(intentAt: ContinuousClock.Instant, softAt: ContinuousClock.Instant, hardAt: ContinuousClock.Instant) {
        self.intentAt = intentAt
        self.softAt = softAt
        self.hardAt = hardAt
    }

    func disposition(
        for event: SMBCleanupDeadlineEvent,
        at eventTime: ContinuousClock.Instant,
        fullSendCompletedAt: ContinuousClock.Instant?,
        finalAcceptedAt: ContinuousClock.Instant?,
        sendOwnerRecoveredAt: ContinuousClock.Instant?
    ) -> SMBCleanupDeadlineDisposition {
        var finalAt = finalAcceptedAt
        var ownerAt = sendOwnerRecoveredAt
        switch event {
        case .finalAccepted:
            finalAt = eventTime
        case .sendOwnerRecovered:
            ownerAt = eventTime
        case .softTimeout, .hardTimeout:
            break
        }

        let fullSendWasBeforeSoft: Bool
        if let fullSendCompletedAt {
            fullSendWasBeforeSoft = fullSendCompletedAt < softAt
        } else {
            fullSendWasBeforeSoft = false
        }
        let finalWasBeforeHard: Bool
        if let finalAt {
            finalWasBeforeHard = finalAt < hardAt
        } else {
            finalWasBeforeHard = true
        }
        let ownerWasBeforeHard: Bool
        if let ownerAt {
            ownerWasBeforeHard = ownerAt < hardAt
        } else {
            ownerWasBeforeHard = true
        }

        if let finalAt, finalAt >= hardAt { return .terminal }
        if let ownerAt, ownerAt >= hardAt { return .terminal }
        if case .hardTimeout = event, eventTime >= hardAt,
           !(finalAt != nil && ownerAt != nil && fullSendWasBeforeSoft && finalWasBeforeHard && ownerWasBeforeHard) {
            return .terminal
        }
        guard fullSendWasBeforeSoft else {
            if eventTime >= softAt || eventTime >= hardAt { return .terminal }
            return .beforeSoft
        }
        if let finalAt, let ownerAt {
            if finalAt < softAt && ownerAt < softAt { return .completedBeforeSoft }
            if finalWasBeforeHard && ownerWasBeforeHard { return .completedAfterSoft }
            return .terminal
        }
        if eventTime >= hardAt { return .terminal }
        if eventTime >= softAt { return .draining }
        switch event {
        case .softTimeout, .hardTimeout:
            return .draining
        case .finalAccepted, .sendOwnerRecovered:
            return .beforeSoft
        }
    }
}

enum SMBCleanupDeadlineEvent: Sendable {
    case softTimeout
    case finalAccepted
    case sendOwnerRecovered
    case hardTimeout
}

enum SMBCleanupDeadlineDisposition: Equatable, Sendable {
    case beforeSoft
    case completedBeforeSoft
    case draining
    case completedAfterSoft
    case terminal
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
