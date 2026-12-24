import Foundation

struct SMBFacadeOwner: Hashable, Sendable {
    let rawValue: UInt64
}

enum SMBFacadeOwnerAllocator {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var nextValue: UInt64 = 1

    static func make() -> SMBFacadeOwner {
        lock.withLock {
            let value = nextValue
            nextValue &+= 1
            return SMBFacadeOwner(rawValue: value)
        }
    }
}

struct SMBOperationLeaseID: Hashable, Sendable {
    let owner: SMBFacadeOwner
    let sequence: UInt64

    /// The sequence is numbered across the process, not per wire session: `SMBOperationTaskContext` keeps one set of
    /// active IDs for the process, and a reconnect gives the same facade owner a new session while a lease from the old
    /// one can still be active (issue 207).
    private static let lock = NSLock()
    nonisolated(unsafe) private static var nextSequence: UInt64 = 0

    static func make(owner: SMBFacadeOwner) -> SMBOperationLeaseID {
        lock.withLock {
            let sequence = nextSequence
            nextSequence &+= 1
            return SMBOperationLeaseID(owner: owner, sequence: sequence)
        }
    }
}

struct SMBOperationLease: Hashable, Sendable {
    let id: SMBOperationLeaseID
    let session: SMBSessionIncarnationIdentity
    let tree: SMBTreeIdentity?

    var owner: SMBFacadeOwner { id.owner }
}

struct SMBOperationAncestryFrame: Sendable {
    let owner: SMBFacadeOwner
    let leaseID: SMBOperationLeaseID
}

private final class SMBOperationAncestryNode: @unchecked Sendable {
    let frame: SMBOperationAncestryFrame
    let parent: SMBOperationAncestryNode?

    init(frame: SMBOperationAncestryFrame, parent: SMBOperationAncestryNode?) {
        self.frame = frame
        self.parent = parent
    }
}

struct SMBOperationAncestry: Sendable {
    fileprivate let head: SMBOperationAncestryNode?

    fileprivate init(head: SMBOperationAncestryNode? = nil) { self.head = head }

    func appending(_ lease: SMBOperationLease) -> SMBOperationAncestry {
        SMBOperationAncestry(head: SMBOperationAncestryNode(
            frame: SMBOperationAncestryFrame(owner: lease.owner, leaseID: lease.id),
            parent: head
        ))
    }

    var frames: [SMBOperationAncestryFrame] {
        var result: [SMBOperationAncestryFrame] = []
        var node = head
        while let current = node {
            result.append(current.frame)
            node = current.parent
        }
        return result
    }

    var isEmpty: Bool { head == nil }
}

enum SMBOperationTaskContext {
    @TaskLocal static var ancestry = SMBOperationAncestry()
    private static let activeLeaseLock = NSLock()
    nonisolated(unsafe) private static var activeLeaseIDs: Set<SMBOperationLeaseID> = []

    static func withLease<T: Sendable>(
        _ lease: SMBOperationLease,
        operation: @Sendable () async throws -> T
    ) async rethrows -> T {
        let inserted = activeLeaseLock.withLock { activeLeaseIDs.insert(lease.id).inserted }
        precondition(inserted, "operation lease cannot be active twice")
        defer { _ = activeLeaseLock.withLock { activeLeaseIDs.remove(lease.id) } }
        let ancestry = ancestry.appending(lease)
        return try await $ancestry.withValue(ancestry) {
            try await operation()
        }
    }

    static func hasActiveLease(in ancestry: SMBOperationAncestry = SMBOperationTaskContext.ancestry) -> Bool {
        let ids = ancestry.frames.map(\.leaseID)
        return activeLeaseLock.withLock { ids.contains(where: activeLeaseIDs.contains) }
    }
}

enum SMBOperationBarrierKind: Hashable, Sendable {
    case wire
    case retirement
}

struct SMBOperationBarrierReceipt: Hashable, Sendable {
    let owner: SMBFacadeOwner
    let sequence: UInt64
    let kind: SMBOperationBarrierKind
}

/// A cleanup that ran and failed, or ran out of time. `isExpected` is a failure the caller already sees through its own
/// error (a cancellation, a connection that was gone before the request), which a warning would only repeat.
/// `description` is the diagnostic dump a warning carries; `reason` is the sentence `cleanupFailed` gives (issue 302).
struct SMBCleanupFailure: Equatable, Sendable {
    let description: String
    let reason: String
    let isExpected: Bool

    init(description: String, reason: String, isExpected: Bool) {
        self.description = description
        self.reason = reason
        self.isExpected = isExpected
    }

    init(error: any Error, diagnostic: String, isExpected: Bool) {
        self.init(
            description: diagnostic,
            reason: smbReadableDescription(of: error),
            isExpected: isExpected
        )
    }
}

enum SMBOperationCloseOutcome: Equatable, Sendable {
    case success
    case failed(SMBCleanupFailure)
    /// Nothing was sent: no cleanup intent could be registered, the cleanup owner changed, or the Tree is unavailable.
    case notAttempted(String)
    /// The cleanup started and the caller did not join it, so its result is not known here.
    case startedOnly
}

extension SMBOperationCloseOutcome {
    /// The error `withTree` throws after a body that succeeded, when the tree's cleanup did not.
    func cleanupError(treeId: UInt32) -> SMBError? {
        let underlying: String
        switch self {
        case .success:
            return nil
        case .failed(let failure):
            underlying = failure.reason
        case .notAttempted(let reason):
            underlying = reason
        case .startedOnly:
            underlying = "TREE_DISCONNECT was sent and its result is not known yet"
        }
        return SMBError.cleanupFailed(resource: .tree(treeId: treeId), underlying: underlying)
    }
}

enum SMBOperationCloseDisposition: Sendable {
    case startedOnly
    case joined(SMBOperationCloseOutcome)
}

private struct SMBOperationLeaseRecord: Sendable {
    let lease: SMBOperationLease
}

private struct SMBOperationBarrierRecord: Sendable {
    let receipt: SMBOperationBarrierReceipt
}

private enum SMBOperationLifecycleEvent {
    case registerFacade(SMBFacadeOwner, parent: SMBFacadeOwner?, sessionExecutor: SMBSessionExecutor?)
    case retireFacade(SMBFacadeOwner)
    case stopAdmission(SMBFacadeOwner)
    case acquire(SMBFacadeOwner, SMBSessionIncarnationIdentity, SMBTreeIdentity?)
    case release(SMBOperationLeaseID)
    case beginBarrier(SMBFacadeOwner, SMBOperationBarrierKind)
    case completeBarrier(SMBOperationBarrierReceipt)
    case pruneRetiredFacades(SMBFacadeOwner)
    case beginClose(
        SMBFacadeOwner,
        SMBOperationAncestry,
        forceStartOnly: Bool,
        joinEvenInsideLease: Bool,
        @Sendable () async -> SMBOperationCloseOutcome
    )
    case waitForBarrier(SMBFacadeOwner, CheckedContinuation<Void, Never>)
    case expireClose(SMBFacadeOwner)
    case resumeReadyBarrierWaiters
}

enum SMBOperationBarrierWaiterEventForTesting: Sendable {
    case registered
    case resumed
}

private enum SMBOperationLifecycleTransition {
    case registered
    case lease(SMBOperationLease?)
    case barrier(SMBOperationBarrierReceipt)
    case close(Task<SMBOperationCloseOutcome, Never>, shouldJoin: Bool)
    case noChange
}

/// Each `SMBSession` owns one: for every facade (the session and its trees) it decides which operations may start
/// (admission and leases), runs the barriers that wait for those operations, and keeps one shared detached close worker.
actor SMBOperationLifecycle {
    private var facadeParents: [SMBFacadeOwner: SMBFacadeOwner] = [:]
    private var facadeExecutors: [SMBFacadeOwner: SMBSessionExecutor] = [:]
    private var knownFacades: Set<SMBFacadeOwner> = []
    private var leases: [SMBOperationLeaseID: SMBOperationLeaseRecord] = [:]
    private var subtreeLeaseCounts: [SMBFacadeOwner: Int] = [:]
    private var subtreeBarrierCounts: [SMBFacadeOwner: Int] = [:]
    private var barriers: [UInt64: SMBOperationBarrierRecord] = [:]
    private var closing: Set<SMBFacadeOwner> = []
    private var closeWorkers: [SMBFacadeOwner: Task<SMBOperationCloseOutcome, Never>] = [:]
    private var expiredCloses: Set<SMBFacadeOwner> = []
    private var barrierWaiters: [(SMBFacadeOwner, CheckedContinuation<Void, Never>)] = []
    private var nextBarrierSequence: UInt64 = 0
    private let onWorkerEntryForTesting: @Sendable (SMBFacadeOwner) async -> Void
    private var onBarrierEvaluationForTesting: @Sendable (SMBFacadeOwner, Bool) async -> Void
    private var onBarrierWaiterEventForTesting: @Sendable (SMBFacadeOwner, SMBOperationBarrierWaiterEventForTesting) -> Void
    private let onCloseDecisionForTesting: @Sendable (SMBFacadeOwner, Bool) async -> Void

    init(
        onWorkerEntryForTesting: @escaping @Sendable (SMBFacadeOwner) async -> Void = { _ in },
        onBarrierEvaluationForTesting: @escaping @Sendable (SMBFacadeOwner, Bool) async -> Void = { _, _ in },
        onCloseDecisionForTesting: @escaping @Sendable (SMBFacadeOwner, Bool) async -> Void = { _, _ in },
        onBarrierWaiterEventForTesting: @escaping @Sendable (SMBFacadeOwner, SMBOperationBarrierWaiterEventForTesting) -> Void = { _, _ in }
    ) {
        self.onWorkerEntryForTesting = onWorkerEntryForTesting
        self.onBarrierEvaluationForTesting = onBarrierEvaluationForTesting
        self.onCloseDecisionForTesting = onCloseDecisionForTesting
        self.onBarrierWaiterEventForTesting = onBarrierWaiterEventForTesting
    }

    func registerFacade(
        _ owner: SMBFacadeOwner,
        parent: SMBFacadeOwner? = nil,
        sessionExecutor: SMBSessionExecutor? = nil
    ) {
        _ = transitionOperationLifecycle(.registerFacade(owner, parent: parent, sessionExecutor: sessionExecutor))
    }

    func retireFacade(_ owner: SMBFacadeOwner) {
        _ = transitionOperationLifecycle(.retireFacade(owner))
    }

    func stopAdmission(_ owner: SMBFacadeOwner) {
        _ = transitionOperationLifecycle(.stopAdmission(owner))
    }

    func hasBlockedWork(owner: SMBFacadeOwner) -> Bool {
        isBlocked(owner: owner)
    }

    func recordCountsForTesting() -> (
        facades: Int,
        leases: Int,
        barriers: Int,
        closeWorkers: Int,
        parentRecords: Int,
        executorRecords: Int,
        retiredFacades: Int
    ) {
        (
            knownFacades.count,
            leases.count,
            barriers.count,
            closeWorkers.count,
            facadeParents.count,
            facadeExecutors.count,
            retiredFacades.count
        )
    }

    func acquire(
        owner: SMBFacadeOwner,
        session: SMBSessionIncarnationIdentity,
        tree: SMBTreeIdentity? = nil
    ) -> SMBOperationLease? {
        guard case .lease(let lease) = transitionOperationLifecycle(.acquire(owner, session, tree)) else {
            return nil
        }
        return lease
    }

    func release(_ lease: SMBOperationLease) {
        _ = transitionOperationLifecycle(.release(lease.id))
    }

    func beginBarrier(owner: SMBFacadeOwner, kind: SMBOperationBarrierKind) -> SMBOperationBarrierReceipt {
        guard case .barrier(let receipt) = transitionOperationLifecycle(.beginBarrier(owner, kind)) else {
            preconditionFailure("barrier transition must return a receipt")
        }
        return receipt
    }

    func completeBarrier(_ receipt: SMBOperationBarrierReceipt) {
        _ = transitionOperationLifecycle(.completeBarrier(receipt))
    }

    func setBarrierEvaluationHookForTesting(
        _ hook: @escaping @Sendable (SMBFacadeOwner, Bool) async -> Void
    ) {
        onBarrierEvaluationForTesting = hook
    }

    func close(
        owner: SMBFacadeOwner,
        joinEvenInsideLease: Bool = false,
        cleanup: @escaping @Sendable () async -> SMBOperationCloseOutcome
    ) async -> SMBOperationCloseDisposition {
        // "Inside the lease" is the caller's task-local ancestry only. A detached task that a lease holder awaits has none,
        // so it joins and waits for that lease until a deadline frees it: a tree's cleanup soft deadline, or the session
        // close's barrier deadline in `closeFacade` (documented in ErrorsAndCancellation, issue 298). Nothing here can see
        // that the task awaiting this close holds the lease; revisit if Swift exposes the awaiting task. Failing fast when
        // only the same owner's lease blocks was rejected: a close from an unrelated task must still join and wait.
        let ancestry = SMBOperationTaskContext.ancestry
        let forceStartOnly = !joinEvenInsideLease && SMBOperationTaskContext.hasActiveLease(in: ancestry)
        guard case .close(let worker, let shouldJoin) = transitionOperationLifecycle(
            .beginClose(
                owner,
                ancestry,
                forceStartOnly: forceStartOnly,
                joinEvenInsideLease: joinEvenInsideLease,
                cleanup
            )
        ) else {
            return .startedOnly
        }
        await onCloseDecisionForTesting(owner, shouldJoin)
        guard shouldJoin else { return .startedOnly }
        return .joined(await worker.value)
    }

    func expireClose(_ owner: SMBFacadeOwner) {
        _ = transitionOperationLifecycle(.expireClose(owner))
    }

    func isClosingForTesting(_ owner: SMBFacadeOwner) -> Bool { closing.contains(owner) }

    func activeLeaseCountForTesting(for owner: SMBFacadeOwner) -> Int {
        subtreeLeaseCounts[owner, default: 0]
    }

    func activeBarrierCountForTesting(for owner: SMBFacadeOwner) -> Int {
        subtreeBarrierCounts[owner, default: 0]
    }

    private func transitionOperationLifecycle(_ event: SMBOperationLifecycleEvent) -> SMBOperationLifecycleTransition {
        /// Adds `delta` to `start` and each of its ancestors, removing a count that reaches 0.
        func adjustSubtree(_ counts: inout [SMBFacadeOwner: Int], from start: SMBFacadeOwner?, by delta: Int) {
            var candidate = start
            while let current = candidate {
                candidate = facadeParents[current]
                let updated = counts[current, default: 0] + delta
                if updated <= 0 {
                    counts.removeValue(forKey: current)
                } else {
                    counts[current] = updated
                }
            }
        }

        switch event {
        case .registerFacade(let owner, let parent, let sessionExecutor):
            knownFacades.insert(owner)
            if let parent, facadeParents[owner] != parent, !wouldCreateFacadeCycle(owner: owner, parent: parent) {
                let oldParent = facadeParents[owner]
                let leaseCount = subtreeLeaseCounts[owner, default: 0]
                let barrierCount = subtreeBarrierCounts[owner, default: 0]
                adjustSubtree(&subtreeLeaseCounts, from: oldParent, by: -leaseCount)
                adjustSubtree(&subtreeBarrierCounts, from: oldParent, by: -barrierCount)
                facadeParents[owner] = parent
                adjustSubtree(&subtreeLeaseCounts, from: parent, by: leaseCount)
                adjustSubtree(&subtreeBarrierCounts, from: parent, by: barrierCount)
                _ = transitionOperationLifecycle(.resumeReadyBarrierWaiters)
            }
            if let sessionExecutor { facadeExecutors[owner] = sessionExecutor }
            return .registered
        case .retireFacade(let owner):
            knownFacades.remove(owner)
            facadeExecutors.removeValue(forKey: owner)
            closing.remove(owner)
            expiredCloses.remove(owner)
            closeWorkers.removeValue(forKey: owner)
            if isBlocked(owner: owner) {
                retiredFacades.insert(owner)
            } else {
                facadeParents.removeValue(forKey: owner)
                retiredFacades.remove(owner)
            }
            return .noChange
        case .stopAdmission(let owner):
            closing.insert(owner)
            return .noChange
        case .acquire(let owner, let session, let tree):
            guard knownFacades.contains(owner), !isAdmissionStopped(owner) else { return .lease(nil) }
            let id = SMBOperationLeaseID.make(owner: owner)
            let lease = SMBOperationLease(id: id, session: session, tree: tree)
            leases[id] = SMBOperationLeaseRecord(lease: lease)
            adjustSubtree(&subtreeLeaseCounts, from: owner, by: 1)
            return .lease(lease)
        case .release(let id):
            guard let record = leases.removeValue(forKey: id) else { return .noChange }
            adjustSubtree(&subtreeLeaseCounts, from: record.lease.owner, by: -1)
            _ = transitionOperationLifecycle(.pruneRetiredFacades(record.lease.owner))
            _ = transitionOperationLifecycle(.resumeReadyBarrierWaiters)
            return .noChange
        case .beginBarrier(let owner, let kind):
            let receipt = SMBOperationBarrierReceipt(owner: owner, sequence: nextBarrierSequence, kind: kind)
            nextBarrierSequence &+= 1
            barriers[receipt.sequence] = SMBOperationBarrierRecord(receipt: receipt)
            adjustSubtree(&subtreeBarrierCounts, from: owner, by: 1)
            return .barrier(receipt)
        case .completeBarrier(let receipt):
            guard barriers[receipt.sequence]?.receipt == receipt else { return .noChange }
            barriers.removeValue(forKey: receipt.sequence)
            adjustSubtree(&subtreeBarrierCounts, from: receipt.owner, by: -1)
            _ = transitionOperationLifecycle(.pruneRetiredFacades(receipt.owner))
            _ = transitionOperationLifecycle(.resumeReadyBarrierWaiters)
            return .noChange
        case .pruneRetiredFacades(let owner):
            var candidate: SMBFacadeOwner? = owner
            while let current = candidate {
                candidate = facadeParents[current]
                if retiredFacades.contains(current), !isBlocked(owner: current) {
                    retiredFacades.remove(current)
                    facadeParents.removeValue(forKey: current)
                }
            }
            return .noChange
        case .beginClose(let owner, let ancestry, let forceStartOnly, let joinEvenInsideLease, let cleanup):
            closing.insert(owner)
            let worker: Task<SMBOperationCloseOutcome, Never>
            if let existing = closeWorkers[owner] {
                worker = existing
            } else {
                let onWorkerEntry = onWorkerEntryForTesting
                let onBarrierEvaluation = onBarrierEvaluationForTesting
                let work: @Sendable () async -> SMBOperationCloseOutcome = { [self] in
                    await onWorkerEntry(owner)
                    let barrierSatisfied = await waitForBarrier(owner: owner, onEvaluation: onBarrierEvaluation)
                    guard barrierSatisfied else {
                        return .failed(SMBCleanupFailure(
                            description: "operation lease barrier exceeded the cleanup soft deadline",
                            reason: "TREE_DISCONNECT was not sent: operations on the share did not finish within the cleanup time limit",
                            isExpected: false
                        ))
                    }
                    return await cleanup()
                }
                // Never pass a nil executorPreference: code built with Swift 6.2.4 crashes on the macOS 15 Concurrency
                // runtime in swift_task_create_commonImpl (swift_getObjectType on nil) when it is nil (issue 245, macos-15 probe).
                // The owner has no executor when it was registered without one, was never registered, or was retired
                // by another close of the same facade before this one.
                if let executor = facadeExecutors[owner] {
                    worker = Task.detached(executorPreference: executor, operation: work)
                } else {
                    worker = Task.detached(operation: work)
                }
                closeWorkers[owner] = worker
            }
            return .close(
                worker,
                shouldJoin: joinEvenInsideLease || (!forceStartOnly && !hasActiveLease(in: ancestry))
            )
        case .waitForBarrier(let owner, let continuation):
            if !expiredCloses.contains(owner), isBlocked(owner: owner) {
                barrierWaiters.append((owner, continuation))
                onBarrierWaiterEventForTesting(owner, .registered)
            } else {
                continuation.resume()
            }
            return .noChange
        case .expireClose(let owner):
            expiredCloses.insert(owner)
            let ready = barrierWaiters.filter { $0.0 == owner }
            barrierWaiters.removeAll { $0.0 == owner }
            ready.forEach { $0.1.resume() }
            return .noChange
        case .resumeReadyBarrierWaiters:
            var remaining: [(SMBFacadeOwner, CheckedContinuation<Void, Never>)] = []
            for (owner, continuation) in barrierWaiters {
                if isBlocked(owner: owner) {
                    remaining.append((owner, continuation))
                } else {
                    onBarrierWaiterEventForTesting(owner, .resumed)
                    continuation.resume()
                }
            }
            barrierWaiters = remaining
            return .noChange
        }
    }

    private func waitForBarrier(
        owner: SMBFacadeOwner,
        onEvaluation: @escaping @Sendable (SMBFacadeOwner, Bool) async -> Void
    ) async -> Bool {
        let blocked = isBlocked(owner: owner)
        await onEvaluation(owner, blocked)
        if expiredCloses.contains(owner) { return false }
        if blocked {
            // The transition looks again and resumes.
            // swiftlint:disable:next continuation_closure_without_resume
            await withCheckedContinuation { continuation in
                _ = transitionOperationLifecycle(.waitForBarrier(owner, continuation))
            }
        }
        return !expiredCloses.contains(owner)
    }

    private func isBlocked(owner: SMBFacadeOwner) -> Bool {
        subtreeLeaseCounts[owner, default: 0] > 0 || subtreeBarrierCounts[owner, default: 0] > 0
    }

    private var retiredFacades: Set<SMBFacadeOwner> = []

    private func wouldCreateFacadeCycle(owner: SMBFacadeOwner, parent: SMBFacadeOwner) -> Bool {
        var candidate: SMBFacadeOwner? = parent
        while let current = candidate {
            if current == owner { return true }
            candidate = facadeParents[current]
        }
        return false
    }

    private func isAdmissionStopped(_ owner: SMBFacadeOwner) -> Bool {
        var candidate: SMBFacadeOwner? = owner
        while let current = candidate {
            if closing.contains(current) { return true }
            candidate = facadeParents[current]
        }
        return false
    }

    private func hasActiveLease(in ancestry: SMBOperationAncestry) -> Bool {
        ancestry.frames.contains { frame in
            guard let authoritative = leases[frame.leaseID] else { return false }
            return authoritative.lease.owner == frame.owner
        }
    }
}
