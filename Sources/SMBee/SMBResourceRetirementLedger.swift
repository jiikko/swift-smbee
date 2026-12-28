import Foundation

enum SMBCleanupAttemptState: Equatable {
    case sending
    case draining(UInt64)
    case retiredUnknown
}

struct SMBCleanupLedgerEntry: Equatable {
    let owner: SMBRequestIdentity
    let state: SMBCleanupAttemptState
}

enum SMBCleanupLedgerTransition {
    case beginAttempt
    case retireUnsentForDeadline
    case abandonUnsent
    case beginDrain(messageId: UInt64)
    case finalResponse(messageId: UInt64, succeeded: Bool)
    case treeDisconnected(SMBTreeIdentity)
    case terminal
}

enum SMBTreeLifecycleState: Equatable, Sendable {
    case quarantined
    case retired
    case retiredUnknown
}

enum SMBTreeLifecycleEvent: Sendable {
    case beginQuarantine
    case retire
    case retireUnknown
    case forgetRetired
}

/// The FileId and Tree cleanup ledgers, the Tree lifecycle and the TreeId to Tree identity map of
/// one SMBSession (issue 121). The FileId ledger was broken twice by writes outside one state machine
/// (a retirement record dropped, then a sent `.draining` overwritten), so each map is written only by
/// its transition below. SMBSession mutates this value in place through its stored property.
struct SMBResourceRetirementLedger {
    private(set) var cleanupLedger: [SMBFileIdLedgerKey: SMBCleanupLedgerEntry] = [:]
    private(set) var treeCleanupLedger: [SMBTreeIdentity: SMBCleanupLedgerEntry] = [:]
    private var treeLifecycle: [SMBTreeIdentity: (owner: SMBRequestIdentity, state: SMBTreeLifecycleState)] = [:]
    private(set) var treeIdentityByTreeId: [UInt32: SMBTreeIdentity] = [:]
    private var nextTreeIncarnationSequence: UInt64 = 0

    /// The cleanups that ended for their caller with the resource possibly still open on the server: unanswered or unsent at
    /// the soft deadline, or refused. One that still has time (`.sending`) is not counted. Every operation that closes its
    /// handle has one of those, so a count of them follows how many operations run at once, not how the server answers.
    var failedCleanupCount: Int {
        cleanupLedger.values.count { $0.state != .sending } + treeCleanupLedger.values.count { $0.state != .sending }
    }

    /// Whether a CLOSE of `fileKey` was started and has not resolved: a resolved attempt leaves no entry. Every admission
    /// of a request on a FileId asks this (issue 293 A).
    func hasUnresolvedClose(_ fileKey: SMBFileIdLedgerKey) -> Bool {
        cleanupLedger[fileKey] != nil
    }

    /// Whether the cleanup of `tree` was begun. From then on the tree admits no request but its own TREE_DISCONNECT. A tree
    /// whose TREE_DISCONNECT succeeded before its deadline is forgotten together with its TreeId; any other stays refused.
    func hasBegunCleanup(of tree: SMBTreeIdentity) -> Bool {
        treeLifecycle[tree] != nil
    }

    /// Whether `owner` may send the TREE_DISCONNECT of `tree`: it began the cleanup, and neither the server's answer nor the
    /// deadline of an unsent request has ended it. A session that closes disconnects its own tree without a cleanup.
    func admitsTreeDisconnect(of tree: SMBTreeIdentity, owner: SMBRequestIdentity) -> Bool {
        guard let lifecycle = treeLifecycle[tree] else { return false }
        return lifecycle.owner == owner && lifecycle.state == .quarantined
    }

    mutating func registerTreeIdentity(
        treeId: UInt32,
        sessionInstance: UUID,
        generation: UInt64
    ) -> SMBTreeIdentity {
        nextTreeIncarnationSequence &+= 1
        let identity = SMBTreeIdentity(
            sessionInstance: sessionInstance,
            generation: generation,
            treeId: treeId,
            incarnationSequence: nextTreeIncarnationSequence
        )
        treeIdentityByTreeId[treeId] = identity
        return identity
    }

    /// The per-attempt table that FileId and Tree cleanup share. Only the Tree ledger reaches
    /// `.treeDisconnected` and `.terminal` here; the FileId ledger handles both before this.
    static func nextAttemptState(
        after current: SMBCleanupAttemptState?,
        _ transition: SMBCleanupLedgerTransition
    ) -> SMBCleanupAttemptState? {
        switch transition {
        case .beginAttempt:
            return current ?? .sending
        case .retireUnsentForDeadline:
            if case .some(.sending) = current { return .retiredUnknown }
            return current
        case .abandonUnsent:
            if case .some(.sending) = current { return nil }
            return current
        case .beginDrain(let messageId):
            if case .some(.sending) = current { return .draining(messageId) }
            return current
        case .finalResponse(let messageId, let succeeded):
            switch current {
            case .some(.sending):
                return succeeded ? nil : .retiredUnknown
            case .some(.draining(let drainingMessageId)) where drainingMessageId == messageId:
                return succeeded ? nil : .retiredUnknown
            case .some(.retiredUnknown):
                return succeeded ? nil : current
            case .some(.draining), .none:
                return current
            }
        case .treeDisconnected:
            return current
        case .terminal:
            return nil
        }
    }

    /// All FileId cleanup-ledger writes use this transition table. Each live entry retains the
    /// request identity that created its current attempt. Per-attempt transitions from any other
    /// identity are no-ops; terminal is a session-wide clear and intentionally ignores identity.
    /// `changed` tells SMBSession to wake the waiters that count the ledger.
    ///
    /// | State (owner) | Incoming owner matches | Incoming owner differs | terminal (global) |
    /// |---|---|---|---|
    /// | absent | beginAttempt => sending(owner); other transitions no-op | no entry to mismatch | absent |
    /// | sending(owner) | beginAttempt => unchanged; retire => retiredUnknown(owner); abandon => absent; beginDrain(mid) => draining(mid, owner); final(same request) => success absent / failure retiredUnknown(owner) | no-op; owner and state unchanged | absent |
    /// | draining(mid, owner) | beginAttempt / retire / abandon / beginDrain unchanged; final(same mid) => success absent / failure retiredUnknown(owner); other mid unchanged | no-op; owner and state unchanged | absent |
    /// | retiredUnknown(owner) | beginAttempt / retire / abandon / beginDrain unchanged; final(same request) => success absent / failure unchanged | no-op; owner and state unchanged | absent |
    mutating func transitionCleanupLedger(
        _ key: SMBFileIdLedgerKey?,
        owner: SMBRequestIdentity?,
        _ transition: SMBCleanupLedgerTransition
    ) -> (state: SMBCleanupAttemptState?, changed: Bool) {
        if case .treeDisconnected(let tree) = transition {
            guard let owner,
                  let lifecycle = treeLifecycle[tree],
                  lifecycle.owner == owner,
                  lifecycle.state == .retired else { return (nil, false) }
            let retiredKeys = cleanupLedger.compactMap { key, entry -> SMBFileIdLedgerKey? in
                guard key.treeIdentity == tree,
                      case .retiredUnknown = entry.state else { return nil }
                return key
            }
            for retiredKey in retiredKeys {
                cleanupLedger.removeValue(forKey: retiredKey)
            }
            return (nil, !retiredKeys.isEmpty)
        }
        if case .terminal = transition {
            guard !cleanupLedger.isEmpty else { return (nil, false) }
            cleanupLedger.removeAll()
            return (nil, true)
        }
        guard let key else { return (nil, false) }
        guard let owner else { return (cleanupLedger[key]?.state, false) }

        let currentEntry = cleanupLedger[key]
        if let currentEntry, currentEntry.owner != owner {
            return (currentEntry.state, false)
        }
        if currentEntry == nil {
            guard case .beginAttempt = transition else { return (nil, false) }
        }
        let current = currentEntry?.state
        let next = Self.nextAttemptState(after: current, transition)
        guard next != current else { return (current, false) }
        if let next {
            cleanupLedger[key] = SMBCleanupLedgerEntry(owner: owner, state: next)
        } else {
            cleanupLedger.removeValue(forKey: key)
        }
        return (next, true)
    }

    /// A tree's cleanup attempt and its lifecycle move together: the attempt begins as the tree is quarantined, and every
    /// end of the attempt retires the tree, known (`.retire`) only when the TREE_DISCONNECT succeeded (issue 293 E).
    mutating func beginTreeCleanup(_ tree: SMBTreeIdentity, owner: SMBRequestIdentity) {
        _ = transitionTreeLifecycle(tree, owner: owner, event: .beginQuarantine)
        _ = transitionTreeCleanupLedger(tree, owner: owner, event: .beginAttempt)
    }

    mutating func retireTreeCleanupUnsentForDeadline(_ tree: SMBTreeIdentity, owner: SMBRequestIdentity) {
        _ = transitionTreeCleanupLedger(tree, owner: owner, event: .retireUnsentForDeadline)
        _ = transitionTreeLifecycle(tree, owner: owner, event: .retireUnknown)
    }

    mutating func resolveTreeCleanup(_ tree: SMBTreeIdentity, owner: SMBRequestIdentity, messageId: UInt64, succeeded: Bool) {
        _ = transitionTreeCleanupLedger(tree, owner: owner, event: .finalResponse(messageId: messageId, succeeded: succeeded))
        _ = transitionTreeLifecycle(tree, owner: owner, event: succeeded ? .retire : .retireUnknown)
    }

    mutating func transitionTreeCleanupLedger(
        _ tree: SMBTreeIdentity,
        owner: SMBRequestIdentity,
        event: SMBCleanupLedgerTransition
    ) -> SMBCleanupAttemptState? {
        let currentEntry = treeCleanupLedger[tree]
        if let currentEntry, currentEntry.owner != owner { return currentEntry.state }
        let current = currentEntry?.state
        let next = Self.nextAttemptState(after: current, event)
        if next != current {
            if let next {
                treeCleanupLedger[tree] = SMBCleanupLedgerEntry(owner: owner, state: next)
            } else {
                treeCleanupLedger.removeValue(forKey: tree)
            }
        }
        return treeCleanupLedger[tree]?.state
    }

    mutating func transitionTreeLifecycle(
        _ tree: SMBTreeIdentity,
        owner: SMBRequestIdentity,
        event: SMBTreeLifecycleEvent
    ) -> SMBTreeLifecycleState? {
        let current = treeLifecycle[tree]
        if let current, current.owner != owner { return current.state }
        let next: SMBTreeLifecycleState
        switch event {
        case .beginQuarantine:
            guard current == nil else { return current?.state }
            next = .quarantined
        case .retire:
            guard current != nil else { return nil }
            next = .retired
        case .retireUnknown:
            guard current != nil else { return nil }
            next = .retiredUnknown
        case .forgetRetired:
            guard let current, current.state == .retired else { return current?.state }
            treeLifecycle.removeValue(forKey: tree)
            if treeIdentityByTreeId[tree.treeId] == tree {
                treeIdentityByTreeId.removeValue(forKey: tree.treeId)
            }
            return nil
        }
        treeLifecycle[tree] = (owner, next)
        return next
    }
}
