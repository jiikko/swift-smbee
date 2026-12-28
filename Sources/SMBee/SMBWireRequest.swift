import Foundation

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

/// The READ that goes out in the frame of a CREATE and reads the file that the CREATE opens (MS-SMB2 §3.2.4.1.4).
///
/// Until the frame is sent the two are one request, the CREATE with the credits of both. Then each of them has a MessageId, a
/// record and a response of its own. They have one caller, which waits for both responses, in one frame or in two and in any order.
final class SMBCompoundedRead {
    static let label = "READ response"
    static let createCharge: UInt16 = 1

    /// The next one after those that the CREATE takes with its credits (§3.2.4.1.5).
    static func messageId(afterCreate messageId: UInt64) -> UInt64 { messageId + UInt64(createCharge) }

    let identity: SMBRequestIdentity
    /// As `SMB2Compound.related` made it, without its MessageId.
    let packet: [UInt8]
    let charge: UInt16
    private(set) var response: SMBReceivedFrame?
    private var createResponse: SMBReceivedFrame?
    fileprivate var caller: CheckedContinuation<SMBReceivedFrame, Error>?

    /// Returns the response to the CREATE when both are there.
    func accept(_ response: SMBReceivedFrame, to command: UInt16) -> SMBReceivedFrame? {
        if command == SMB2Commands.create { createResponse = response } else { self.response = response }
        return self.response == nil ? nil : createResponse
    }

    init(identity: SMBRequestIdentity, packet: [UInt8], charge: UInt16) {
        self.identity = identity
        self.packet = packet
        self.charge = charge
    }
}

/// What the session knows of one request.
final class SMBWireRequest {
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
    private(set) var messageId: UInt64?
    let maximumCreditCharge: UInt16
    let longPoll: Bool
    let requestTimeoutPolicy: SMBRequestTimeoutPolicy
    let responseProtectionPolicy: SMBResponseProtectionPolicy
    let operationDeadline: ContinuousClock.Instant?
    /// The caller that waits for the response. A transfer's request has none: its window takes the response. The one caller of a
    /// CREATE and a READ in one frame is in `compound`.
    private var continuation: CheckedContinuation<SMBReceivedFrame, Error>?
    var caller: SMBRequestCallerState = .pending
    var send: SMBRequestSendState = .notStarted
    var wire: SMBRequestWireState = .notApplicable
    var credit: SMBRequestCreditState = .waiting
    var creditRefundPending = false
    private(set) var cancel: SMBRequestCancelState = .idle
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
    private(set) var finalAcceptedAt: ContinuousClock.Instant?
    var outstandingCreditGrantAcknowledgements = 0
    var admissionRefusal: SMBTransferAdmissionRefusal?
    let transferOwner: SMBTransferRequestOwner?
    /// For a CREATE and for the READ that goes out in its frame.
    let compound: SMBCompoundedRead?

    func setContinuation(_ caller: CheckedContinuation<SMBReceivedFrame, Error>) {
        if let compound { compound.caller = caller } else { continuation = caller }
    }

    /// Gives up the continuation, so that a caller is answered once.
    func takeContinuation() -> CheckedContinuation<SMBReceivedFrame, Error>? {
        if let compound {
            defer { compound.caller = nil }
            return compound.caller
        }
        defer { continuation = nil }
        return continuation
    }

    /// For a request that has been sent. A request whose caller has gone stays until its final response, but a transfer's
    /// request leaves with its answer.
    var isUnanswered: Bool { transferOwner != nil || continuation != nil || compound?.caller != nil }

    /// For a request that has been sent: its caller has gone, and it stays until its final response.
    var isCancelledTombstone: Bool { caller == .cancelled }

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

    var responseExpectation: SMBResponseExpectation {
        SMBResponseExpectation(
            identity: identity,
            command: command,
            sessionId: sessionId,
            treeId: treeId,
            isFileCleanup: cleanupKey != nil,
            isTreeCleanup: cleanupTreeIdentity != nil,
            longPoll: longPoll,
            followsInFrame: compound != nil && command != SMB2Commands.create,
            protectionPolicy: responseProtectionPolicy,
            hasFinalResponse: hasFinalResponse,
            progress: SMBResponseProgress(asyncId: asyncId, interimCount: interimCount)
        )
    }

    /// The request of a tree still has work the tree's cleanup waits for: it has not been sent, it was never submitted but
    /// its credit is unsettled, or it was sent and credit grants are still to be acknowledged.
    var holdsTreeWork: Bool {
        switch send {
        case .notStarted: true
        case .neverSubmitted: credit != .refunded && credit != .discardedOnTerminal
        case .committed, .fullySent: outstandingCreditGrantAcknowledgements > 0
        case .failed: false
        }
    }

    /// The final response has come, and neither the request nor its CANCEL is being sent any more.
    var canFinishFinalResponse: Bool { hasFinalResponse && isFullySent && cancel == .idle }

    /// The barrier that makes the cleanup of a tree wait for this request can end. The credits that the session prepares for
    /// the request are not known here.
    var isWireWorkComplete: Bool {
        guard outstandingCreditGrantAcknowledgements == 0,
              !creditRefundPending,
              transferOwner?.retirementReceipt?.isComplete != false,
              cancel == .idle else { return false }
        switch send {
        case .neverSubmitted:
            return caller != .pending && messageId == nil && (credit == .refunded || credit == .notApplicable)
        case .fullySent:
            return wire == .finalAccepted
                && originalSendOwnerRecoveredAt != nil
                && (cleanupDeadlines == nil || fullSendCompletedAt != nil)
                && wireDrainTimer == nil
        case .notStarted, .committed, .failed:
            return false
        }
    }

    /// Nothing of the request is left to settle, so its session can forget it. The credits that the session prepares for the
    /// request are not known here.
    var isReclaimable: Bool {
        guard caller != .pending, !creditRefundPending, cancel == .idle, wireDrainTimer == nil else { return false }
        if let transferOwner {
            guard transferOwner.isReclaimable(
                outstandingCreditGrantAcknowledgements: outstandingCreditGrantAcknowledgements
            ) else { return false }
        } else if outstandingCreditGrantAcknowledgements > 0 {
            return false
        }
        switch send {
        case .neverSubmitted:
            guard messageId == nil else { return false }
            switch wire {
            case .notApplicable, .sessionTerminal: return isCreditReturned
            case .waiting, .statusPending, .finalAccepted: return false
            }
        case .fullySent:
            guard messageId != nil else { return false }
            switch wire {
            case .finalAccepted, .sessionTerminal: break
            case .notApplicable, .waiting, .statusPending: return false
            }
            switch credit {
            case .committed, .refunded, .discardedOnTerminal: return true
            case .notApplicable, .waiting, .reserved, .prepared: return false
            }
        case .failed:
            return wire == .sessionTerminal && isCreditReturned
        case .notStarted, .committed:
            return false
        }
    }

    private var isCreditReturned: Bool {
        switch credit {
        case .notApplicable, .refunded, .discardedOnTerminal: true
        case .waiting, .reserved, .prepared, .committed: false
        }
    }

    /// The request leaves without having been sent.
    func endUnsent(caller: SMBRequestCallerState) {
        self.caller = caller
        send = .neverSubmitted
    }

    /// A transfer takes back a request that was not sent. The caller of the transfer hears of it from the window.
    func endWithoutWireWork() {
        endUnsent(caller: .noWireWork)
        wire = .notApplicable
    }

    /// The request has its MessageId and its credits, and the sender loop owns its send from here.
    func commit(messageId: UInt64, charge: UInt16) {
        self.messageId = messageId
        send = .committed(messageId: messageId, charge: charge)
        credit = .committed(actualCharge: charge)
        wire = .waiting
    }

    /// Commits this CREATE and the READ in its frame, and returns the record of the READ. It is a request of the same caller to the
    /// same tree, so all that limits this one limits it too.
    func commit(with compound: SMBCompoundedRead, messageId: UInt64) -> SMBWireRequest {
        commit(messageId: messageId, charge: SMBCompoundedRead.createCharge)
        let read = SMBWireRequest(
            identity: compound.identity,
            command: SMB2Commands.read,
            label: SMBCompoundedRead.label,
            sessionId: sessionId,
            treeId: treeId,
            // The CLOSE of the file waits for the caller, and the caller for this READ.
            fileId: nil,
            cleanupKey: nil,
            // Nothing asks this record for its tree yet: only a tree of `withTree` is taken down while it has requests, and a prefix read
            // is on the tree of the session.
            treeIdentity: treeIdentity,
            cleanupTreeIdentity: nil,
            cleanupDeadlines: nil,
            creditCancellationToken: nil,
            maximumCreditCharge: compound.charge,
            longPoll: false,
            requestTimeoutPolicy: requestTimeoutPolicy,
            responseProtectionPolicy: responseProtectionPolicy,
            operationDeadline: operationDeadline,
            compound: compound
        )
        read.commit(messageId: SMBCompoundedRead.messageId(afterCreate: messageId), charge: compound.charge)
        return read
    }

    func finishSend() { send = .fullySent }

    fileprivate func queueCancel() { cancel = .queued }

    fileprivate func startCancel() { cancel = .sending }

    fileprivate func endCancel() { cancel = .idle }

    /// `hasGrant`: the response carries credits, and the record stays until the credit window has taken them.
    func acceptFinal(at time: ContinuousClock.Instant, hasGrant: Bool) {
        wire = .finalAccepted
        finalAcceptedAt = time
        if hasGrant { outstandingCreditGrantAcknowledgements += 1 }
    }

    /// Leaves what a task may still be doing for the request to `settleAfterTerminalJoin`.
    func endWithSession(_ failure: Error?) {
        if caller == .pending { caller = failure.map(SMBRequestCallerState.init(failure:)) ?? .transportError }
        if case .notStarted = send { send = .neverSubmitted }
        wire = .sessionTerminal
        credit = .discardedOnTerminal
    }

    /// The connection is closed, and no task will report on the wire work of the request any more. The driver of a transfer may
    /// still be in a callback of its caller: that is for the transfer's own state to keep.
    func settleAfterTerminalJoin(_ failure: Error?) {
        endWithSession(failure)
        if case .committed = send { send = .failed }
        creditRefundPending = false
        cancel = .idle
        outstandingCreditGrantAcknowledgements = 0
        wireDrainTimer = nil
        creditCancellationToken = nil
    }

    func stopResponseTimer() {
        guard let timer = responseTimer else { return }
        timer.task.cancel()
        responseTimer = nil
    }

    func stopCleanupHardTimer() {
        guard let timer = cleanupHardTimer else { return }
        timer.task.cancel()
        cleanupHardTimer = nil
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
        operationDeadline: ContinuousClock.Instant?,
        transferOwner: SMBTransferRequestOwner? = nil,
        compound: SMBCompoundedRead? = nil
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
        self.transferOwner = transferOwner
        self.compound = compound
    }
}

/// The requests of one session. A request joins when the session starts to prepare it, and leaves when nothing of it is left to
/// settle. While its final response is still to come or to be finished, it is also found by its MessageId.
struct SMBWireRequestTable {
    private var byIdentity: [SMBRequestIdentity: SMBWireRequest] = [:]
    private var byMessageId: [UInt64: SMBWireRequest] = [:]
    private var removalWaiters: [SMBRequestIdentity: [CheckedContinuation<Void, Never>]] = [:]

    var all: Dictionary<SMBRequestIdentity, SMBWireRequest>.Values { byIdentity.values }

    var awaitingResponse: Dictionary<UInt64, SMBWireRequest>.Values { byMessageId.values }

    var removalWaiterCount: Int { removalWaiters.values.reduce(0) { $0 + $1.count } }

    subscript(identity: SMBRequestIdentity) -> SMBWireRequest? { byIdentity[identity] }

    subscript(awaitingResponse messageId: UInt64) -> SMBWireRequest? { byMessageId[messageId] }

    func isAwaitingResponse(_ request: SMBWireRequest) -> Bool {
        guard let messageId = request.messageId else { return false }
        return byMessageId[messageId] === request
    }

    mutating func insert(_ request: SMBWireRequest) {
        byIdentity[request.identity] = request
    }

    mutating func awaitResponse(to request: SMBWireRequest) {
        guard let messageId = request.messageId else { preconditionFailure("a request waits for its response after its commit") }
        byMessageId[messageId] = request
    }

    /// Lets go of the frame of a final response too: the request may stay until its transfer has delivered the data.
    mutating func stopAwaitingResponse(messageId: UInt64) -> SMBWireRequest? {
        guard let request = byMessageId.removeValue(forKey: messageId) else { return nil }
        request.heldFinal = nil
        return request
    }

    mutating func stopAwaitingResponses() -> [UInt64: SMBWireRequest] {
        defer { byMessageId.removeAll() }
        for request in byMessageId.values { request.heldFinal = nil }
        return byMessageId
    }

    /// `false` when the request has left already; the continuation is not kept then.
    mutating func waitForRemoval(of identity: SMBRequestIdentity, _ continuation: CheckedContinuation<Void, Never>) -> Bool {
        guard byIdentity[identity] != nil else { return false }
        removalWaiters[identity, default: []].append(continuation)
        return true
    }

    mutating func remove(_ request: SMBWireRequest) {
        guard byIdentity.removeValue(forKey: request.identity) != nil, !removalWaiters.isEmpty else { return }
        for waiter in removalWaiters.removeValue(forKey: request.identity) ?? [] { waiter.resume() }
    }
}

enum SMBRequestSendKind {
    /// NEGOTIATE and SESSION_SETUP. The preauth integrity hash of SMB 3.1.1 has their bytes already (`SMBSessionHandshake`), so a
    /// change on the way to the wire would give the client and the server different keys.
    case unsigned
    case signed
    case validateNegotiate(encrypt: Bool)

    /// Whether the session still writes the credit request and the MessageId into the packet.
    var completesHeader: Bool {
        switch self {
        case .unsigned: false
        case .signed, .validateNegotiate: true
        }
    }
}

struct SMBQueuedRequest {
    let record: SMBWireRequest
    var packet: [UInt8]?
    let reservedCharge: UInt16
    let sendKind: SMBRequestSendKind
}

/// What the sender loop of a session has still to send. The CANCELs go before the requests: the connection ends unless the final
/// response to a cancelled request comes in time.
///
/// The methods return what they take out and answer nobody. Failing a transfer's request comes back here for the transfer's other
/// requests, and Swift traps when the queue is changed during a change.
struct SMBSendQueue {
    private(set) var cancels: [SMBWireRequest] = []
    private(set) var requests: [SMBQueuedRequest] = []

    var isEmpty: Bool { cancels.isEmpty && requests.isEmpty }

    mutating func append(_ request: SMBQueuedRequest) {
        assert(request.record.caller == .pending && request.record.send == .notStarted, "whatever ends a request takes it out")
        requests.append(request)
    }

    mutating func appendCancel(of request: SMBWireRequest) {
        request.queueCancel()
        cancels.append(request)
    }

    /// Not one call with `takeRequest()`: an enum that carried either of the two took 0.3% more instructions per READ of 64 KiB.
    mutating func takeCancel() -> SMBWireRequest? {
        guard !cancels.isEmpty else { return nil }
        let request = cancels.removeFirst()
        request.startCancel()
        return request
    }

    /// The CANCEL that `takeCancel()` gave has been sent.
    func endCancel(of request: SMBWireRequest) {
        assert(request.cancel == .sending, "a CANCEL that still waits is taken out")
        request.endCancel()
    }

    /// Nil while a CANCEL waits.
    mutating func takeRequest() -> SMBQueuedRequest? {
        cancels.isEmpty && !requests.isEmpty ? requests.removeFirst() : nil
    }

    @discardableResult
    mutating func remove(_ request: SMBWireRequest) -> SMBQueuedRequest? {
        guard let index = requests.firstIndex(where: { $0.record === request }) else { return nil }
        return requests.remove(at: index)
    }

    /// For the cleanup of `tree`. The TREE_DISCONNECT of the cleanup itself stays.
    mutating func removeRequests(of tree: SMBTreeIdentity) -> [SMBQueuedRequest] {
        func isStopped(_ request: SMBWireRequest) -> Bool {
            request.treeIdentity == tree && request.cleanupTreeIdentity == nil
        }
        let removed = requests.filter { isStopped($0.record) }
        requests.removeAll { isStopped($0.record) }
        return removed
    }

    /// The final response to the request has come. A CANCEL that is being sent already is left to the sender loop.
    mutating func removeCancel(of request: SMBWireRequest) {
        guard request.cancel == .queued else { return }
        cancels.removeAll { $0 === request }
        request.endCancel()
    }

    mutating func removeAll() -> [SMBQueuedRequest] {
        for request in cancels { request.endCancel() }
        cancels.removeAll()
        defer { requests.removeAll() }
        return requests
    }
}
