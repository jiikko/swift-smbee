import Foundation

/// Stable session-local identity for a request before it has a wire MessageId.
/// The legacy transaction path attaches this identity to its existing pending record;
/// it does not use the identity to allocate or send packets yet.
struct SMBRequestIdentity: Hashable, Sendable {
    let sessionInstance: UUID
    let generation: UInt64
    // A per-session counter, not a UUID: identities are minted on every request, and on Linux
    // UUID() reads the system random source each time (issue 010 showed per-request costs show up
    // in the Linux performance gate). sessionInstance already makes the triple unique across sessions.
    let requestSequence: UInt64

    func hash(into hasher: inout Hasher) {
        // Request maps are scoped to one SMBSession, where this nonwrapping sequence is unique.
        // Equality still checks the full identity tuple, including the cross-session UUID.
        hasher.combine(requestSequence)
    }
}

/// Clock and sleeper used together by request retirement and future wire deadlines.
/// Task.sleep uses the same monotonic clock as ContinuousClock and retains the current
/// production timer behavior. Tests inject both closures from one virtual time source.
struct SMBSessionMonotonicTime: Sendable {
    let now: @Sendable () -> ContinuousClock.Instant
    let sleep: @Sendable (Duration) async throws -> Void

    static func production() -> SMBSessionMonotonicTime {
        let clock = ContinuousClock()
        return SMBSessionMonotonicTime(
            now: { clock.now },
            sleep: { try await Task.sleep(for: $0) }
        )
    }
}

enum SMBRequestCallerState: Equatable, Sendable {
    case pending
    case noWireWork
    case success
    case localRefusal
    case cancelled
    case timedOut
    case transportError
}

enum SMBRequestSendState: Equatable, Sendable {
    case notStarted
    case neverSubmitted
    case committed(messageId: UInt64, charge: UInt16)
    case fullySent
    case failed
}

enum SMBRequestWireState: Equatable, Sendable {
    case notApplicable
    case waiting
    case statusPending(asyncId: UInt64)
    case finalAccepted
    case sessionTerminal
}

enum SMBRequestCreditState: Equatable, Sendable {
    case notApplicable
    case waiting
    case reserved(maximumCharge: UInt16)
    case prepared(maximumCharge: UInt16, actualCharge: UInt16)
    case committed(actualCharge: UInt16)
    case refunded
    case discardedOnTerminal
}

enum SMBOperationBarrierProgress {
    case stateChanged
    case precommitRetirementSettled
    case terminalJoinCompleted
}

struct SMBRequestRecordSnapshot: Sendable {
    let identity: SMBRequestIdentity
    let caller: SMBRequestCallerState
    let send: SMBRequestSendState
    let wire: SMBRequestWireState
    let credit: SMBRequestCreditState
    let outstandingAcknowledgements: Int
}

final class SMBRetirementReceiptCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isComplete: Bool { lock.withLock { completed } }

    func wait() async {
        await withCheckedContinuation { continuation in
            let alreadyCompleted = lock.withLock { () -> Bool in
                if completed { return true }
                waiters.append(continuation)
                return false
            }
            if alreadyCompleted {
                continuation.resume()
            }
        }
    }

    func complete() {
        let parked = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard !completed else { return [] }
            completed = true
            defer { waiters.removeAll() }
            return waiters
        }
        parked.forEach { $0.resume() }
    }
}

/// Immutable handle-side receipt. Copies and duplicate retire calls share one completion.
struct SMBRetirementReceipt: Sendable, Equatable {
    let identity: SMBRequestIdentity
    private let receiptUUID: UUID
    private let completion: SMBRetirementReceiptCompletion

    init(identity: SMBRequestIdentity, completion: SMBRetirementReceiptCompletion) {
        self.identity = identity
        self.receiptUUID = UUID()
        self.completion = completion
    }

    var id: UUID { receiptUUID }
    var isComplete: Bool { completion.isComplete }

    func wait() async {
        await completion.wait()
    }

    func markComplete() {
        completion.complete()
    }

    static func == (lhs: SMBRetirementReceipt, rhs: SMBRetirementReceipt) -> Bool {
        lhs.receiptUUID == rhs.receiptUUID
    }
}

/// Preparation identity and the only post-reclamation route to its retirement receipt.
/// `receiptSlot` is read and written only by the owning SMBSession actor.
final class SMBTransferRequestHandle: @unchecked Sendable, Hashable {
    let key: SMBTransferRequestKey
    var receiptSlot: SMBRetirementReceipt?

    init(key: SMBTransferRequestKey) {
        self.key = key
    }

    static func == (lhs: SMBTransferRequestHandle, rhs: SMBTransferRequestHandle) -> Bool {
        lhs.key == rhs.key
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(key)
    }
}

enum SMBUnsentRetirementDecision: Sendable {
    case retiredLocally(SMBRetirementReceipt)
    case alreadyRetired(SMBRetirementReceipt)
    case committedNeedsWireDrain(SMBRequestIdentity)
}
