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
