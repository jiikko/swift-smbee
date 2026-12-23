import Foundation

enum SMBTransferAdmissionScope: Equatable, Sendable {
    case tree(SMBTreeIdentity)
    case file(SMBFileIdLedgerKey)

    func matches(
        treeIdentity: SMBTreeIdentity?,
        fileId: SMBFileIdLedgerKey?
    ) -> Bool {
        switch self {
        case .tree(let selectedTree):
            return treeIdentity == selectedTree
        case .file(let selectedFile):
            return fileId == selectedFile
        }
    }
}

struct SMBTransferAdmissionRefusal: Error, Sendable {
    let scope: SMBTransferAdmissionScope
    let operation: String
    let callerError: any Error
}

enum SMBTransferDeliveryState: Equatable {
    case pending
    case active
    case delivered
    case failed
    case discarded
    case notApplicable
}

enum SMBTransferRecordReclamation {
    static func isReady(
        hasExternalOwner: Bool,
        reservationPending: Bool,
        slotReleased: Bool,
        deliveryUnresolved: Bool,
        retirementReceiptComplete: Bool,
        outstandingCreditGrantAcknowledgements: Int
    ) -> Bool {
        !hasExternalOwner
            && !reservationPending
            && slotReleased
            && !deliveryUnresolved
            && retirementReceiptComplete
            && outstandingCreditGrantAcknowledgements == 0
    }
}

enum SMBTransferRetiringSlotRelease {
    static func isReady(
        hasReceipt: Bool,
        queueRemovalAcknowledged: Bool,
        refundAcknowledged: Bool,
        refundsPending: Int,
        timerAcknowledged: Bool,
        reservationPending: Bool,
        hasExternalOwner: Bool,
        packetOwned: Bool
    ) -> Bool {
        hasReceipt
            && queueRemovalAcknowledged
            && refundAcknowledged
            && refundsPending == 0
            && timerAcknowledged
            && !reservationPending
            && !hasExternalOwner
            && !packetOwned
    }
}

struct SMBTransferRequestOwnershipSnapshot: Equatable, Sendable {
    let identity: SMBRequestIdentity
    let command: UInt16
    let transferIdentifier: UInt64
    let slotIndex: Int
    let slotSequence: UInt64
    let caller: SMBRequestCallerState
    let send: SMBRequestSendState
    let wire: SMBRequestWireState
    let credit: SMBRequestCreditState
    let packetOwned: Bool
    let selectedPrecommitOwned: Bool
    let slotReleased: Bool
    let slotVacant: Bool
    let duplicateRetirementObserved: Bool
    let offset: UInt64?
    let supplierOwned: Bool
    let decodeOwned: Bool
    let deliveryUnresolved: Bool
    let deliveryOwned: Bool
    let deliveryDiscarded: Bool
    let reservedCharge: UInt16
    let outstandingCreditGrantAcknowledgements: Int
    let retirementReceiptIdentifier: UUID?
    let retirementReceiptComplete: Bool
    let retirementRefundsPending: Int
    let epochOutstandingOwnerCount: Int
}

final class SMBTransferRequestOwner {
    let handle: SMBTransferRequestHandle
    let window: SMBTransferWindow
    var ticket: SMBTransferTicket?
    var supplierOwned: Bool
    var decodeOwned = false
    var deliveryOwned = false
    var selectedPrecommitOwned = false
    var packetOwned = false
    var reservationPending = false
    var slotReleased = false
    var deliveryState: SMBTransferDeliveryState = .pending
    var reservedCharge: UInt16 = 0
    var retirementReceipt: SMBRetirementReceipt?
    var retirementQueueRemovalAcknowledged = false
    var retirementRefundAcknowledged = false
    var retirementRefundsPending = 0
    var retirementTimerAcknowledged = true
    var admissionRefusal: SMBTransferAdmissionRefusal?

    init(handle: SMBTransferRequestHandle, window: SMBTransferWindow, supplierOwned: Bool) {
        self.handle = handle
        self.window = window
        self.supplierOwned = supplierOwned
    }

    var hasExternalOwner: Bool {
        supplierOwned || decodeOwned || deliveryOwned || selectedPrecommitOwned
    }

    /// The receipt closes only after the slot it retires has been released.
    var canCloseRetirementReceipt: Bool {
        canReleaseRetiringSlot && slotReleased
    }

    var canReleaseRetiringSlot: Bool {
        SMBTransferRetiringSlotRelease.isReady(
            hasReceipt: retirementReceipt != nil,
            queueRemovalAcknowledged: retirementQueueRemovalAcknowledged,
            refundAcknowledged: retirementRefundAcknowledged,
            refundsPending: retirementRefundsPending,
            timerAcknowledged: retirementTimerAcknowledged,
            reservationPending: reservationPending,
            hasExternalOwner: hasExternalOwner,
            packetOwned: packetOwned
        )
    }
}

struct SMBTransferRetirementRefundWork: Sendable {
    let requestIdentity: SMBRequestIdentity
    let transferIdentifier: UInt64
    let ticket: SMBTransferTicket?
    let charge: UInt16
}

enum SMBTransferRequestTransition {
    case beginPreparing(
        identity: SMBRequestIdentity,
        candidateLength: UInt32,
        countsTowardWireDrain: Bool,
        supplierOwned: Bool
    )
    case reservationPending(slotIndex: Int)
    case reservationSettled(slotIndex: Int, charge: UInt16, cancellationToken: SMBTreeCreditCancellationToken?)
    case selectedPrecommit(SMBTransferTicket)
    case precommitRejected(SMBTransferTicket, caller: SMBRequestCallerState)
    case selectedPrecommitReturned(SMBTransferTicket, at: ContinuousClock.Instant)
    case wireCommitted(SMBTransferTicket, messageId: UInt64, charge: UInt16)
    case wireStatusPending(SMBTransferTicket, asyncId: UInt64)
    case wireFinalAccepted(SMBTransferTicket, at: ContinuousClock.Instant, hasGrant: Bool)
    case finalCreditGrantAcknowledged(SMBTransferTicket)
    case callerTerminal(SMBTransferTicket, state: SMBRequestCallerState, wire: SMBRequestWireState?)
    case retirementRefundAcknowledged(SMBTransferTicket, at: ContinuousClock.Instant)
    case preparationRetirementAcknowledged(SMBRequestIdentity, at: ContinuousClock.Instant)
    case admissionRefusal(SMBTransferTicket, SMBTransferAdmissionRefusal, at: ContinuousClock.Instant)
    case admissionRefusalPreparation(SMBRequestIdentity, SMBTransferAdmissionRefusal, at: ContinuousClock.Instant)
    case revokePreparing(slotIndex: Int, at: ContinuousClock.Instant?)
    case sourceEOF(slotIndex: Int, at: ContinuousClock.Instant)
    case supplierReturned(slotIndex: Int)
    case commit(
        slotIndex: Int,
        identity: SMBRequestIdentity,
        messageID: UInt64,
        requestedLength: UInt32,
        at: ContinuousClock.Instant?
    )
    case sendStarted(SMBTransferTicket)
    case retireUnsent(SMBTransferTicket, at: ContinuousClock.Instant)
    case finishUnsentRetirement(SMBTransferTicket, at: ContinuousClock.Instant)
    case fullySent(SMBTransferTicket, responseDeadline: ContinuousClock.Instant?, at: ContinuousClock.Instant?)
    case sendOwnerReturned(SMBTransferTicket, at: ContinuousClock.Instant?)
    case acceptFinal(SMBTransferTicket, result: SMBTransferFinalResult, at: ContinuousClock.Instant?)
    case finishDecode(SMBTransferTicket, result: SMBTransferFinalResult, at: ContinuousClock.Instant?)
    case beginDecode(SMBTransferTicket)
    case beginDelivery
    case finishDelivery(
        SMBTransferTicket,
        advanceFrontier: Bool,
        outcome: SMBTransferDeliveryState
    )
    case releaseSlot(SMBTransferTicket)
    case discardCompleted(SMBTransferTicket, forStop: Bool)
    case stop(SMBTransferStopReason, at: ContinuousClock.Instant, cleanupTimeout: Duration, operationDeadline: ContinuousClock.Instant?)
    case terminalClose
    case terminalJoin(at: ContinuousClock.Instant)
    case beginNextEpoch(offset: UInt64)
}

enum SMBTransferRequestTransitionResult {
    case slot(Int?)
    case ticket(SMBTransferTicket?)
    case retirement(SMBTransferRetirement?)
    case bool(Bool)
    case epoch(Bool)
    case retirementDecision(SMBUnsentRetirementDecision, shouldStartPump: Bool)
    case none
}

/// `identity` tells the wake of this timer from the wake of one that had already fired when it was cancelled or replaced.
struct SMBDeadlineTimer {
    let identity: UUID
    let deadline: ContinuousClock.Instant
    var task: Task<Void, Never>
}

/// A final response that waits until the send and the CANCEL of its request have ended.
struct SMBHeldFinalResponse {
    let frame: SMBReceivedFrame
    let status: UInt32
    /// What the transfer took from a final that came while its request was still being sent.
    var readPayloadLength: UInt32?
    var writeResult: SMBTransferFinalResult?
}

/// What the session knows of one request. The session finds it by its MessageId until its final response is finished, and by its
/// identity until nothing of it is left to settle. A request sent before authentication has only the MessageId.
final class SMBSessionActiveRequestRecord {
    let identity: SMBRequestIdentity
    let command: UInt16
    /// Names the request in the logs. The caller of an ordinary request that is refused for its tree gets the name of its
    /// operation from this too.
    let label: String
    let sessionId: UInt64
    let treeId: UInt32
    let fileId: SMBFileIdLedgerKey?
    let cleanupKey: SMBFileIdLedgerKey?
    let treeIdentity: SMBTreeIdentity?
    let cleanupTreeIdentity: SMBTreeIdentity?
    let cleanupDeadlines: SMBCleanupDeadlines?
    var creditCancellationToken: SMBTreeCreditCancellationToken?
    var messageId: UInt64?
    let maximumCreditCharge: UInt16
    let longPoll: Bool
    let requestTimeoutPolicy: SMBRequestTimeoutPolicy
    let responseProtectionPolicy: SMBResponseProtectionPolicy
    let operationDeadline: ContinuousClock.Instant?
    /// The caller that waits for the response. A transfer's request has none: its window takes the response.
    var continuation: CheckedContinuation<SMBReceivedFrame, Error>?
    var caller: SMBRequestCallerState = .pending
    var send: SMBRequestSendState = .notStarted
    var wire: SMBRequestWireState = .notApplicable
    var credit: SMBRequestCreditState = .waiting
    var creditRefundPending = false
    var queuedRequestOwned = false
    var unselectedControlOwned = false
    var originalSendOwned = false
    var selectedCancelOwned = false
    /// The task that sends a request before authentication. The sender loop sends every later request.
    var sendTask: Task<Void, Never>?
    var usesSenderLoop = false
    var fullSendCompletedAt: ContinuousClock.Instant?
    var originalSendOwnerRecoveredAt: ContinuousClock.Instant?
    /// How long the session waits for the response to a request it has sent.
    var responseTimer: SMBDeadlineTimer?
    /// How long the session waits for the response to a cancelled request.
    var wireDrainTimer: SMBDeadlineTimer?
    /// How long the session waits for the response to a CLOSE or TREE_DISCONNECT whose caller was let go at the soft deadline.
    var cleanupHardTimer: SMBDeadlineTimer?
    var interimCount = 0
    var heldFinal: SMBHeldFinalResponse?
    var finalAcceptedAt: ContinuousClock.Instant?
    var outstandingCreditGrantAcknowledgements = 0
    var admissionRefusal: SMBTransferAdmissionRefusal?
    var transferOwner: SMBTransferRequestOwner?

    /// Gives up the continuation, so that a caller is answered once.
    func takeContinuation() -> CheckedContinuation<SMBReceivedFrame, Error>? {
        defer { continuation = nil }
        return continuation
    }

    /// For a request that has been sent. A request whose caller has gone stays until its final response, but a transfer's
    /// request leaves with its answer.
    var isUnanswered: Bool { transferOwner != nil || continuation != nil }

    /// For a request that has been sent: its caller has gone, and it stays until its final response.
    var isCancelledTombstone: Bool { caller == .cancelled }

    /// The request has its MessageId, so its bytes may be on the wire.
    var sendHasStarted: Bool {
        switch send {
        case .committed, .fullySent: true
        case .notStarted, .neverSubmitted, .failed: false
        }
    }

    var isFullySent: Bool {
        if case .fullySent = send { return true }
        return false
    }

    /// AsyncId observed on the first STATUS_PENDING interim (MS-SMB2 §3.2.5.1.5 requires storing it); nil until the request is
    /// seen going async, and after its final response.
    var asyncId: UInt64? {
        if case .statusPending(let asyncId) = wire { return asyncId }
        return nil
    }

    var hasFinalResponse: Bool { wire == .finalAccepted }

    /// The request still holds a queued item, an unselected control, the original send or a selected cancel, so its record
    /// is not reclaimed and its tree is not released yet.
    var ownsSendWork: Bool {
        queuedRequestOwned || unselectedControlOwned || originalSendOwned || selectedCancelOwned
    }

    /// The request of a tree still has work the tree's cleanup waits for: it has not been sent, it was never submitted but
    /// its credit is unsettled or it owns send work, or it was sent and credit grants are still to be acknowledged.
    var holdsTreeWork: Bool {
        switch send {
        case .notStarted:
            return true
        case .neverSubmitted:
            let creditSettled = credit == .refunded || credit == .discardedOnTerminal
            return !creditSettled || ownsSendWork
        case .committed, .fullySent:
            return outstandingCreditGrantAcknowledgements > 0
        case .failed:
            return false
        }
    }

    init(
        identity: SMBRequestIdentity,
        command: UInt16,
        label: String,
        sessionId: UInt64,
        treeId: UInt32,
        fileId: SMBFileIdLedgerKey?,
        cleanupKey: SMBFileIdLedgerKey?,
        treeIdentity: SMBTreeIdentity?,
        cleanupTreeIdentity: SMBTreeIdentity?,
        cleanupDeadlines: SMBCleanupDeadlines?,
        creditCancellationToken: SMBTreeCreditCancellationToken?,
        maximumCreditCharge: UInt16,
        longPoll: Bool,
        requestTimeoutPolicy: SMBRequestTimeoutPolicy,
        responseProtectionPolicy: SMBResponseProtectionPolicy,
        operationDeadline: ContinuousClock.Instant?
    ) {
        self.identity = identity
        self.command = command
        self.label = label
        self.sessionId = sessionId
        self.treeId = treeId
        self.fileId = fileId
        self.cleanupKey = cleanupKey
        self.treeIdentity = treeIdentity
        self.cleanupTreeIdentity = cleanupTreeIdentity
        self.cleanupDeadlines = cleanupDeadlines
        self.creditCancellationToken = creditCancellationToken
        self.maximumCreditCharge = maximumCreditCharge
        self.longPoll = longPoll
        self.requestTimeoutPolicy = requestTimeoutPolicy
        self.responseProtectionPolicy = responseProtectionPolicy
        self.operationDeadline = operationDeadline
    }
}

struct SMBReadTransferHandle: Sendable {
    let identifier: UInt64
    let generation: UInt64
}

struct SMBWriteTransferHandle: Sendable {
    let identifier: UInt64
    let generation: UInt64
}

enum SMBReadTransferAdmissionResult: Sendable {
    case committed(creditBalance: UInt32, creditRevision: UInt64)
    case retry
    case wait(revision: UInt64, creditRevision: UInt64?)
    case stopped(revision: UInt64)
    case complete
}

struct SMBWriteTransferPreparation: Sendable {
    let slotIndex: Int
    let offset: UInt64
    let candidateLength: UInt32
    let supplierLength: Int?
}

enum SMBWriteTransferCommitResult: Sendable {
    case committed(length: UInt32, creditBalance: UInt32, creditRevision: UInt64)
    case wait(creditRevision: UInt64)
    case stopped
    case complete
}

enum SMBWriteTransferDriverFinish: Sendable {
    case retired(ticket: SMBTransferTicket, advanceFrontier: Bool)
    case protocolFailure(ticket: SMBTransferTicket, error: Error)
    case sourceEOF(slotIndex: Int)
    case sourceFailure(slotIndex: Int, offset: UInt64, error: Error)
    case suppliedChunk(slotIndex: Int, offset: UInt64, maximumLength: Int)
}

enum SMBWriteTransferDriverAction: Sendable {
    case preparation(SMBWriteTransferPreparation)
    case committed(length: Int)
    case retirement(SMBTransferRetirement)
    case complete
    case failed(Error)
}

/// The state a READ and a WRITE transfer share: the file, the slots, the tasks waiting for a change, and the timer that bounds the
/// drain. The two kinds hold one instead of conforming to a protocol, because the set is closed at these two (issue 288).
final class SMBSessionTransfer {
    let generation: UInt64
    /// The tree the transfer was admitted on. A TreeId alone can name a later tree (issue 153).
    let treeIdentity: SMBTreeIdentity
    let fileId: [UInt8]
    let operationDeadline: ContinuousClock.Instant?
    let window: SMBTransferWindow
    var operationDeadlineStopRecorded = false
    private(set) var revision: UInt64 = 0
    private(set) var creditRevision: UInt64 = 0
    private(set) var drainTimer: SMBDeadlineTimer?
    private var eventWaiters: [CheckedContinuation<Void, Never>] = []
    private var isRemoved = false

    var identifier: UInt64 { window.transferIdentifier }
    var direction: SMBTransferDirection { window.direction }
    var treeId: UInt32 { treeIdentity.treeId }
    var drainTimeoutCause: String {
        direction == .read ? "read_transfer_drain_timeout" : "write_transfer_drain_timeout"
    }

    init(
        identifier: UInt64,
        direction: SMBTransferDirection,
        generation: UInt64,
        treeIdentity: SMBTreeIdentity,
        fileId: [UInt8],
        startingOffset: UInt64,
        operationDeadline: ContinuousClock.Instant?
    ) {
        self.generation = generation
        self.treeIdentity = treeIdentity
        self.fileId = fileId
        self.operationDeadline = operationDeadline
        self.window = SMBTransferWindow(
            transferIdentifier: identifier,
            direction: direction,
            startingOffset: startingOffset
        )
    }

    func signal() {
        revision &+= 1
        resumeWaiters()
    }

    func signalCreditAvailability() {
        creditRevision &+= 1
        signal()
    }

    /// Nothing signals a transfer the session no longer holds, so a wait that starts after this must not park.
    func markRemoved() {
        isRemoved = true
        resumeWaiters()
    }

    func hasNoEvent(since observedRevision: UInt64) -> Bool {
        !isRemoved && revision == observedRevision
    }

    /// Returns false, with `continuation` already resumed, when there is nothing left to wait for.
    func park(_ continuation: CheckedContinuation<Void, Never>, after observedRevision: UInt64) -> Bool {
        guard hasNoEvent(since: observedRevision) else {
            continuation.resume()
            return false
        }
        eventWaiters.append(continuation)
        return true
    }

    /// Cancels the running timer before `start` makes the next one.
    func replaceDrainTimer(deadline: ContinuousClock.Instant, start: (UUID) -> Task<Void, Never>) {
        drainTimer?.task.cancel()
        let identity = UUID()
        drainTimer = SMBDeadlineTimer(identity: identity, deadline: deadline, task: start(identity))
    }

    /// Returns false for a timer that was replaced or removed while its wake was on the way.
    func consumeDrainTimer(_ identity: UUID) -> Bool {
        guard drainTimer?.identity == identity else { return false }
        drainTimer = nil
        return true
    }

    func takeDrainTimer() -> SMBDeadlineTimer? {
        defer { drainTimer = nil }
        return drainTimer
    }

    private func resumeWaiters() {
        guard !eventWaiters.isEmpty else { return }
        let waiters = eventWaiters
        eventWaiters = []
        waiters.forEach { $0.resume() }
    }
}

/// WRITE protocol state lives on the session actor; the API task owns source callbacks,
/// ordered ACK retirement, drain, and any terminal join.
final class SMBSessionWriteTransfer {
    let transfer: SMBSessionTransfer
    let retireSuccessfulWritesInline: Bool
    var sourceEOF = false

    init(
        handle: SMBWriteTransferHandle,
        treeIdentity: SMBTreeIdentity,
        fileId: [UInt8],
        startingOffset: UInt64,
        operationDeadline: ContinuousClock.Instant?,
        retireSuccessfulWritesInline: Bool
    ) {
        self.transfer = SMBSessionTransfer(
            identifier: handle.identifier,
            direction: .write,
            generation: handle.generation,
            treeIdentity: treeIdentity,
            fileId: fileId,
            startingOffset: startingOffset,
            operationDeadline: operationDeadline
        )
        self.retireSuccessfulWritesInline = retireSuccessfulWritesInline
    }
}

struct SMBReadTransferRetirementFinish: Sendable {
    let ticket: SMBTransferTicket
    let advanceFrontier: Bool
    let callbackError: Error?
    let callerCancelled: Bool
}

struct SMBReadTransferDecodeWork: Sendable {
    let ticket: SMBTransferTicket
    let frame: SMBReceivedFrame
}

enum SMBReadTransferDriverFinish: Sendable {
    case retirement(SMBReadTransferRetirementFinish)
    case decodedRead(ticket: SMBTransferTicket, result: SMBTransferFinalResult)
}

enum SMBReadTransferDriverAction: Sendable {
    case decode(SMBReadTransferDecodeWork)
    case retirement(SMBTransferRetirement)
    case complete
    case failed(Error)
}

enum SMBReadTransferDrainResult: Sendable {
    case wait(revision: UInt64)
    case rebase
    case finished(Error?)
}

enum SMBWriteTransferDrainResult: Sendable {
    case wait(revision: UInt64)
    case finished(Error?)
}

/// The session owns transfer protocol state. The caller's task owns this record's driver,
/// callback execution, ordered retirement, draining, and any terminal join.
final class SMBSessionReadTransfer {
    let transfer: SMBSessionTransfer
    let startingOffset: UInt64
    let endOffset: UInt64
    var pendingReadDecodes: [SMBTransferTicket: SMBReceivedFrame] = [:]

    init(
        handle: SMBReadTransferHandle,
        treeIdentity: SMBTreeIdentity,
        fileId: [UInt8],
        startingOffset: UInt64,
        endOffset: UInt64,
        operationDeadline: ContinuousClock.Instant?
    ) {
        self.transfer = SMBSessionTransfer(
            identifier: handle.identifier,
            direction: .read,
            generation: handle.generation,
            treeIdentity: treeIdentity,
            fileId: fileId,
            startingOffset: startingOffset,
            operationDeadline: operationDeadline
        )
        self.startingOffset = startingOffset
        self.endOffset = endOffset
    }
}
