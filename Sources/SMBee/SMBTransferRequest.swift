import Foundation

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
        refundsPending: Int,
        reservationPending: Bool,
        hasExternalOwner: Bool
    ) -> Bool {
        hasReceipt
            && refundsPending == 0
            && !reservationPending
            && !hasExternalOwner
    }
}

/// The ticket of a request keeps this, so the receipt of its retirement is found after the session has forgotten the request.
/// `receiptSlot` is read and written only on the actor of the session.
final class SMBTransferRequestHandle: @unchecked Sendable, Hashable {
    let key: SMBTransferRequestKey
    fileprivate(set) var receiptSlot: SMBRetirementReceipt?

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

/// What a transfer still holds of one of its requests. Only `SMBTransferRequest` changes it.
final class SMBTransferRequestOwner {
    let handle: SMBTransferRequestHandle
    let window: SMBTransferWindow
    fileprivate(set) var ticket: SMBTransferTicket?
    fileprivate(set) var supplierOwned: Bool
    fileprivate(set) var decodeOwned = false
    fileprivate(set) var selectedPrecommitOwned = false
    fileprivate(set) var reservationPending = false
    fileprivate(set) var slotReleased = false
    fileprivate(set) var deliveryState: SMBTransferDeliveryState = .pending
    fileprivate(set) var reservedCharge: UInt16 = 0
    fileprivate(set) var retirementRefundsPending = 0

    init(handle: SMBTransferRequestHandle, window: SMBTransferWindow, supplierOwned: Bool) {
        self.handle = handle
        self.window = window
        self.supplierOwned = supplierOwned
    }

    var retirementReceipt: SMBRetirementReceipt? { handle.receiptSlot }

    var deliveryOwned: Bool { deliveryState == .active }

    var hasExternalOwner: Bool {
        supplierOwned || decodeOwned || deliveryOwned || selectedPrecommitOwned
    }

    var deliveryUnresolved: Bool {
        switch deliveryState {
        case .pending, .active: true
        case .delivered, .failed, .discarded, .notApplicable: false
        }
    }

    func isReclaimable(outstandingCreditGrantAcknowledgements: Int) -> Bool {
        SMBTransferRecordReclamation.isReady(
            hasExternalOwner: hasExternalOwner,
            reservationPending: reservationPending,
            slotReleased: slotReleased,
            deliveryUnresolved: deliveryUnresolved,
            retirementReceiptComplete: retirementReceipt?.isComplete ?? true,
            outstandingCreditGrantAcknowledgements: outstandingCreditGrantAcknowledgements
        )
    }

    fileprivate var canReleaseRetiringSlot: Bool {
        SMBTransferRetiringSlotRelease.isReady(
            hasReceipt: retirementReceipt != nil,
            refundsPending: retirementRefundsPending,
            reservationPending: reservationPending,
            hasExternalOwner: hasExternalOwner
        )
    }
}

/// One request of a transfer: the session's record of it, what the transfer still holds of it, and its slot of the window.
/// Most changes touch more than one of the three, so the changes are methods here.
///
/// `SMBSession.transitionTransferRequest` is the one place that looks a request up to change it (issue 106).
struct SMBTransferRequest {
    let record: SMBWireRequest
    let owner: SMBTransferRequestOwner

    private var window: SMBTransferWindow { owner.window }
    private var slotIndex: Int { owner.handle.key.slotIndex }

    fileprivate init?(_ record: SMBWireRequest?) {
        guard let record, let owner = record.transferOwner else { return nil }
        self.record = record
        self.owner = owner
    }

    func isCovered(by scope: SMBTransferAdmissionScope) -> Bool {
        scope.matches(treeIdentity: record.treeIdentity, fileId: record.fileId)
    }
}

extension SMBWireRequestTable {
    func transferRequest(for ticket: SMBTransferTicket) -> SMBTransferRequest? {
        transferRequest(with: ticket.requestKey)
    }

    func transferRequest(for identity: SMBRequestIdentity) -> SMBTransferRequest? {
        SMBTransferRequest(self[identity])
    }

    func transferRequest(preparing slotIndex: Int, in window: SMBTransferWindow) -> SMBTransferRequest? {
        window.preparingRequestKey(slotIndex: slotIndex).flatMap { transferRequest(with: $0) }
    }

    func transferRequests(of window: SMBTransferWindow) -> [SMBTransferRequest] {
        all.compactMap { $0.transferOwner?.window === window ? SMBTransferRequest($0) : nil }
    }

    private func transferRequest(with key: SMBTransferRequestKey) -> SMBTransferRequest? {
        guard let request = SMBTransferRequest(self[key.requestIdentity]), request.owner.handle.key == key else { return nil }
        return request
    }
}

// MARK: - Preparing

extension SMBTransferRequest {
    func startCreditWait() {
        window.markPreparingReservationPending(slotIndex: slotIndex)
        owner.reservationPending = true
        record.credit = .waiting
    }

    /// `charge` is 0 when the request got no credits.
    func endCreditWait(charge: UInt16, cancellationToken: SMBTreeCreditCancellationToken?) {
        owner.reservationPending = false
        owner.reservedCharge = charge
        record.creditCancellationToken = cancellationToken
        record.credit = charge > 0 ? .reserved(maximumCharge: record.maximumCreditCharge) : .notApplicable
    }

    func supplierReturned() {
        owner.supplierOwned = false
        window.clearPreparingExternalOwner(slotIndex: slotIndex)
    }

    /// The caller has given the reserved credits back before this.
    func revokePreparation(at time: ContinuousClock.Instant?) {
        window.revokePreparing(slotIndex: slotIndex, at: time)
        owner.slotReleased = true
        owner.supplierOwned = false
        owner.deliveryState = .notApplicable
        if !window.terminallyClosed {
            record.endWithoutWireWork()
            record.credit = owner.reservedCharge > 0 ? .refunded : .notApplicable
        }
        closeReceiptIfReady()
    }

    /// `nil` when the window does not take the request any more.
    func issueTicket(messageID: UInt64, requestedLength: UInt32) -> SMBTransferTicket? {
        guard let ticket = window.commit(
            slotIndex: slotIndex,
            requestIdentity: record.identity,
            messageID: messageID,
            requestedLength: requestedLength,
            at: nil,
            requestHandle: owner.handle
        ) else { return nil }
        owner.ticket = ticket
        record.credit = .prepared(maximumCharge: record.maximumCreditCharge, actualCharge: owner.reservedCharge)
        return ticket
    }
}

// MARK: - Sending

extension SMBTransferRequest {
    /// The sender loop has taken the packet out of the send queue. The slot stays until the loop returns it or commits it.
    func select(_ ticket: SMBTransferTicket) -> Bool {
        guard window.setExternalOwner(true, for: ticket) else { return false }
        owner.selectedPrecommitOwned = true
        return true
    }

    /// A request that was taken back while it was selected keeps its caller.
    func rejectBeforeCommit(caller: SMBRequestCallerState) {
        if record.caller == .pending { record.caller = caller }
        if case .notStarted = record.send { record.send = .neverSubmitted }
    }

    func returnSelection(_ ticket: SMBTransferTicket, at time: ContinuousClock.Instant) {
        endSelection(ticket)
        finishRetirementIfReady(ticket, at: time)
    }

    func commitToWire(_ ticket: SMBTransferTicket, messageId: UInt64, charge: UInt16) {
        endSelection(ticket)
        record.commit(messageId: messageId, charge: charge)
    }

    private func endSelection(_ ticket: SMBTransferTicket) {
        owner.selectedPrecommitOwned = false
        window.setExternalOwner(false, for: ticket)
    }

    func finishSend(
        _ ticket: SMBTransferTicket,
        responseDeadline: ContinuousClock.Instant?,
        at time: ContinuousClock.Instant?
    ) -> Bool {
        guard window.markFullySent(ticket, responseDeadline: responseDeadline, at: time) else { return false }
        record.finishSend()
        return true
    }
}

// MARK: - The response and its delivery

extension SMBTransferRequest {
    /// `wire` is nil when the response can still come.
    func endCaller(_ caller: SMBRequestCallerState, wire: SMBRequestWireState?) {
        if record.caller == .pending { record.caller = caller }
        if let wire { record.wire = wire }
    }

    /// `result` is the failure of the session for a request that gets no response, and its MessageId may be missing then.
    func acceptFinal(
        _ result: SMBTransferFinalResult,
        for ticket: SMBTransferTicket,
        at time: ContinuousClock.Instant?
    ) -> Bool {
        guard window.acceptFinal(result, for: ticket, at: time) else { return false }
        if record.caller == .pending { record.caller = .success }
        if record.messageId == nil {
            if case .notStarted = record.send { record.send = .neverSubmitted }
            record.wire = .notApplicable
        } else if case .failure(_, isSessionFatal: true) = result {
            record.wire = .sessionTerminal
        } else {
            record.wire = .finalAccepted
        }
        return true
    }

    /// `false` when the grant has been acknowledged already.
    func acknowledgeCreditGrant() -> Bool {
        guard record.outstandingCreditGrantAcknowledgements > 0 else { return false }
        record.outstandingCreditGrantAcknowledgements -= 1
        closeReceiptIfReady()
        return true
    }

    func beginDecode(_ ticket: SMBTransferTicket) -> Bool {
        guard window.isPendingReadDecode(for: ticket) else { return false }
        owner.decodeOwned = true
        window.setExternalOwner(true, for: ticket)
        return true
    }

    func finishDecode(
        _ result: SMBTransferFinalResult,
        for ticket: SMBTransferTicket,
        at time: ContinuousClock.Instant?
    ) -> Bool {
        if window.terminallyClosed, owner.decodeOwned {
            guard window.releaseTerminalOwnedSlot(ticket) else { return false }
            owner.deliveryState = .discarded
            owner.slotReleased = window.isSlotVacant(ticket.slotIndex)
        } else {
            guard window.finishPendingReadDecode(result, for: ticket, at: time) else { return false }
            if !window.terminallyClosed { window.setExternalOwner(false, for: ticket) }
        }
        owner.decodeOwned = false
        return true
    }

    func beginDelivery(_ ticket: SMBTransferTicket) {
        owner.deliveryState = .active
        window.setExternalOwner(true, for: ticket)
    }

    func finishDelivery(
        _ ticket: SMBTransferTicket,
        advanceFrontier: Bool,
        outcome: SMBTransferDeliveryState
    ) -> Bool {
        if window.terminallyClosed, owner.deliveryOwned {
            guard window.releaseTerminalOwnedSlot(ticket) else { return false }
        } else {
            guard window.finishRetirement(ticket, advanceFrontier: advanceFrontier),
                  window.releaseRetiredSlot(ticket) else { return false }
        }
        owner.deliveryState = window.terminallyClosed ? .discarded : outcome
        owner.slotReleased = window.isSlotVacant(ticket.slotIndex)
        return true
    }

    func discardResult(of ticket: SMBTransferTicket) -> Bool {
        guard window.discardCompletedSlotForStop(ticket) else { return false }
        window.releaseRetiredSlot(ticket)
        owner.deliveryState = .discarded
        owner.slotReleased = true
        return true
    }
}

// MARK: - Taking back a request that was not sent

extension SMBTransferRequest {
    func refuse(
        _ refusal: SMBTransferAdmissionRefusal,
        at offset: UInt64,
        time: ContinuousClock.Instant,
        cleanupTimeout: Duration
    ) {
        record.admissionRefusal = refusal
        window.stop(
            for: .offsetFailure(offset: offset, error: refusal.callerError),
            at: time,
            cleanupTimeout: cleanupTimeout,
            operationDeadline: record.operationDeadline
        )
    }

    /// While its credits or its supplier are still to come back, the code that waits for them sees the refusal and revokes the
    /// preparation.
    func refusePreparation(
        _ refusal: SMBTransferAdmissionRefusal,
        at time: ContinuousClock.Instant,
        cleanupTimeout: Duration
    ) {
        refuse(refusal, at: window.requestFrontier, time: time, cleanupTimeout: cleanupTimeout)
        record.endWithoutWireWork()
        owner.deliveryState = .notApplicable
        if owner.reservationPending, owner.retirementReceipt == nil {
            issueReceipt()
            owner.retirementRefundsPending = 1
            record.creditRefundPending = true
        }
        if !owner.reservationPending, !owner.supplierOwned, owner.reservedCharge == 0 { revokePreparation(at: time) }
    }

    /// The caller gives the credits of `refunds` back, and `acknowledgeRefund` counts them. `nil` when the request is on the wire
    /// or has its result.
    func retireUnsent(
        _ ticket: SMBTransferTicket,
        at time: ContinuousClock.Instant
    ) -> (receipt: SMBRetirementReceipt, refunds: [UInt16])? {
        guard window.retireUnsent(ticket, at: time) else { return nil }
        let receipt = issueReceipt()
        record.endWithoutWireWork()
        owner.deliveryState = .notApplicable
        owner.supplierOwned = false
        let lateGrant = record.creditCancellationToken?.cancel() ?? 0
        let refunds = [owner.reservedCharge, lateGrant].filter { $0 > 0 }
        owner.retirementRefundsPending = refunds.count
        if refunds.isEmpty {
            record.credit = .notApplicable
        } else {
            record.creditRefundPending = true
        }
        finishRetirementIfReady(ticket, at: time)
        return (receipt, refunds)
    }

    func acknowledgeRefund(_ ticket: SMBTransferTicket, at time: ContinuousClock.Instant) {
        if owner.retirementRefundsPending > 0 {
            owner.retirementRefundsPending -= 1
            if owner.retirementRefundsPending == 0 {
                record.credit = .refunded
                record.creditRefundPending = false
            }
        }
        finishRetirementIfReady(ticket, at: time)
    }

    /// For a request that was refused before it had a ticket. `false` when the refund has been acknowledged already.
    func acknowledgePreparationRefund() -> Bool {
        guard owner.retirementRefundsPending > 0 else { return false }
        owner.retirementRefundsPending -= 1
        if owner.retirementRefundsPending == 0 { record.creditRefundPending = false }
        closeReceiptIfReady()
        return true
    }

    @discardableResult
    private func issueReceipt() -> SMBRetirementReceipt {
        let receipt = SMBRetirementReceipt(identity: record.identity, completion: SMBRetirementReceiptCompletion())
        owner.handle.receiptSlot = receipt
        return receipt
    }

    private func finishRetirementIfReady(_ ticket: SMBTransferTicket, at time: ContinuousClock.Instant) {
        if owner.canReleaseRetiringSlot, window.finishUnsentRetirement(ticket, at: time) { owner.slotReleased = true }
        closeReceiptIfReady()
    }

    private func closeReceiptIfReady() {
        guard owner.canReleaseRetiringSlot,
              owner.slotReleased,
              record.outstandingCreditGrantAcknowledgements == 0,
              !record.creditRefundPending,
              let receipt = owner.retirementReceipt,
              !receipt.isComplete else { return }
        receipt.markComplete()
    }
}

// MARK: - The end of the session

extension SMBTransferRequest {
    /// The connection is closed, and no task will report on the wire work of the request any more. The supplier, the decoder and
    /// the consumer can still be in their callbacks: what they hold stays theirs until they give it back.
    func settleAfterTerminalJoin() {
        owner.reservationPending = false
        owner.selectedPrecommitOwned = false
        owner.retirementRefundsPending = 0
        if let ticket = owner.ticket {
            if !owner.hasExternalOwner, owner.deliveryState == .pending { owner.deliveryState = .discarded }
            window.setExternalOwner(owner.hasExternalOwner, for: ticket)
        } else if !owner.hasExternalOwner {
            owner.deliveryState = .notApplicable
        }
    }

    /// The window has given up the slots that nobody holds.
    func slotsReclaimedAfterTerminalJoin() {
        if !owner.hasExternalOwner, window.isSlotVacant(slotIndex) { owner.slotReleased = true }
        closeReceiptIfReady()
    }
}

/// What the tests see of a request after a change.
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

    init(_ request: SMBTransferRequest, duplicateRetirementObserved: Bool) {
        let record = request.record
        let owner = request.owner
        let key = owner.handle.key
        identity = record.identity
        command = record.command
        transferIdentifier = key.transferIdentifier
        slotIndex = key.slotIndex
        slotSequence = key.slotSequence
        caller = record.caller
        send = record.send
        wire = record.wire
        credit = record.credit
        selectedPrecommitOwned = owner.selectedPrecommitOwned
        slotReleased = owner.slotReleased
        slotVacant = owner.window.isSlotVacant(key.slotIndex)
        self.duplicateRetirementObserved = duplicateRetirementObserved
        offset = owner.ticket?.offset
        supplierOwned = owner.supplierOwned
        decodeOwned = owner.decodeOwned
        deliveryUnresolved = owner.deliveryUnresolved
        deliveryOwned = owner.deliveryOwned
        deliveryDiscarded = owner.deliveryState == .discarded
        reservedCharge = owner.reservedCharge
        outstandingCreditGrantAcknowledgements = record.outstandingCreditGrantAcknowledgements
        retirementReceiptIdentifier = owner.retirementReceipt?.id
        retirementReceiptComplete = owner.retirementReceipt?.isComplete ?? false
        retirementRefundsPending = owner.retirementRefundsPending
        epochOutstandingOwnerCount = owner.window.epochOutstandingOwnerCount
    }
}
