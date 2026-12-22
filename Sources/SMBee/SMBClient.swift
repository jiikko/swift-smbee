import Foundation

/// Demux 済み response frame とその wire 上の出自。SMB3 transform から復号された frame は
/// AEAD で完全性検証済みなので、署名必須の対象は平文で届いた frame だけ (MS-SMB2 §3.2.5.1.3)。
struct SMBReceivedFrame {
    let bytes: [UInt8]
    // Transform SessionIds are required to be nonzero, so zero doubles as the plaintext
    // sentinel without enlarging the hot-path frame value with an Optional payload.
    let transformSessionId: UInt64
    var decryptedFromTransform: Bool { transformSessionId != 0 }
    let generation: UInt64
}

/// A variable length request reserves its CreditCharge before it fixes its payload and
/// MessageId. The send task claims the reservation exactly once; a caller that is cancelled
/// before the send task reaches it refunds the still-unclaimed credits.
private final class SMBPreReservedCredit: @unchecked Sendable {
    private let lock = NSLock()
    let charge: UInt16
    let treeIdentity: SMBTreeIdentity?
    let requestIdentity: SMBRequestIdentity?
    let cancellationToken: SMBTreeCreditCancellationToken?
    private var claimed = false
    private var released = false

    init(
        charge: UInt16,
        treeIdentity: SMBTreeIdentity? = nil,
        requestIdentity: SMBRequestIdentity? = nil,
        cancellationToken: SMBTreeCreditCancellationToken? = nil
    ) {
        self.charge = charge
        self.treeIdentity = treeIdentity
        self.requestIdentity = requestIdentity
        self.cancellationToken = cancellationToken
    }

    var payloadLimit: UInt64 {
        SMB2Credit.payloadCapacity(credits: UInt32(charge))
    }

    /// Claims the reservation and returns unused credits, if the payload is shorter than
    /// the credit-limited maximum.
    func claim(for requiredCharge: UInt16) -> UInt16? {
        lock.withLock {
            guard !claimed, !released, requiredCharge <= charge else { return nil }
            claimed = true
            return charge - requiredCharge
        }
    }

    func releaseUnclaimed() -> UInt16? {
        lock.withLock {
            guard !claimed, !released else { return nil }
            released = true
            return charge
        }
    }
}

/// Wire-path classification for the session request timeout. Ordinary transactions opt in
/// by default; only protocol operations that are expected to wait indefinitely opt out.
enum SMBRequestTimeoutPolicy: Sendable {
    enum Exclusion: Sendable {
        case longPoll
        case blockingLock
    }

    case eligible
    case excluded(Exclusion)

    var isEligible: Bool {
        if case .eligible = self { return true }
        return false
    }
}

private enum SMBPendingResponseSendPhase {
    case registered
    case sending
    case sent
}

enum SMBResponseProtectionPolicy: Sendable {
    case sessionDefault
    case signatureOrAEADRequired
    case encryptedRequest
}

private struct SMBResponseSlice {
    let frame: SMBReceivedFrame
    let header: SMB2Header
}

private struct SMBValidatedResponseEffect {
    enum Kind {
        case ignored
        case interim(asyncId: UInt64, pendingCount: Int)
        case final(
            asyncId: UInt64?,
            pendingCount: Int,
            frame: SMBReceivedFrame,
            status: UInt32,
            sendPhase: SMBPendingResponseSendPhase,
            acceptedAt: ContinuousClock.Instant
        )
    }

    let messageId: UInt64
    let requestIdentity: SMBRequestIdentity?
    let credits: UInt16?
    let kind: Kind
}

private enum SMBValidatedResponseBatch {
    case single(SMBValidatedResponseEffect)
    case compound([SMBValidatedResponseEffect])
}

private struct SMBResponseCorrelationState {
    let messageId: UInt64
    let expectedCommand: UInt16
    let expectedSessionId: UInt64
    let expectedTreeId: UInt32
    let longPoll: Bool
    let cleanupFileId: SMBFileIdLedgerKey?
    let cleanupTreeIdentity: SMBTreeIdentity?
    let responseProtectionPolicy: SMBResponseProtectionPolicy
    var asyncId: UInt64?
    var pendingCount: Int
    var finalSeen: Bool
}

/// A handle and the stat its CREATE response carries (issue 202). The stat is as of the open: after a write through the
/// handle, QUERY_INFO reads the new size.
struct SMBOpenedHandle: Sendable {
    let fileId: [UInt8]
    let stat: SMBFileStat
}

enum SMBOpenedHandleClosing: Sendable {
    case bestEffort
    case reportingFailure
}

// FileId is checked to be 16 bytes at about 13 call sites (guards) and here (a precondition); they agree today. A 16-byte
// value type would replace them all, and is a change of its own, not part of another one (issue 146).
struct SMBFileIdLedgerKey: Hashable, Sendable {
    // FileIds are fixed at 16 bytes. Keeping their two words inline avoids allocating a
    // short Array every time a request is admitted or rechecked before MID commit.
    let treeIdentity: SMBTreeIdentity
    let firstWord: UInt64
    let secondWord: UInt64

    init(bytes: [UInt8], treeIdentity: SMBTreeIdentity) {
        precondition(bytes.count == 16, "SMB FileId ledger keys must contain exactly 16 bytes")
        self.treeIdentity = treeIdentity
        (firstWord, secondWord) = bytes.withUnsafeBytes { rawBytes in
            (
                rawBytes.loadUnaligned(fromByteOffset: 0, as: UInt64.self),
                rawBytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self)
            )
        }
    }

    init(packet: [UInt8], offset: Int, treeIdentity: SMBTreeIdentity) {
        self.treeIdentity = treeIdentity
        (firstWord, secondWord) = packet.withUnsafeBytes { rawBytes in
            (
                rawBytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self),
                rawBytes.loadUnaligned(fromByteOffset: offset + 8, as: UInt64.self)
            )
        }
    }
}

private struct SMBTreeCreditPreparation: Sendable {
    let treeIdentity: SMBTreeIdentity
    let cancellationToken: SMBTreeCreditCancellationToken
}

private struct SMBTransferCreditPreparation: Sendable {
    let charge: UInt16
    let balance: UInt32
    let requestIdentity: SMBRequestIdentity
    let treeIdentity: SMBTreeIdentity
    let cancellationToken: SMBTreeCreditCancellationToken?
}

/// A tree the server connected, and the client's refusal to use it when it has one.
struct SMBConnectedTree: Sendable {
    let treeId: UInt32
    let refusal: SMBError?
}

struct SMBTreeCleanupIntent: Sendable {
    let owner: SMBRequestIdentity
    let facadeOwner: SMBFacadeOwner
    let deadlines: SMBCleanupDeadlines
    var timeoutIdentity: UUID?
    var timeoutTask: Task<Void, Never>?
}

private enum SMBPendingResponseCompletionTarget {
    case transaction(CheckedContinuation<SMBReceivedFrame, Error>)
    // M2 supplies this ticket for transfer responses so the session can update its window.
    case transfer(SMBTransferTicket)
}

private struct SMBPendingResponse {
    let requestIdentity: SMBRequestIdentity
    let generation: UInt64
    let label: String
    let longPoll: Bool
    let requestTimeoutPolicy: SMBRequestTimeoutPolicy
    let responseProtectionPolicy: SMBResponseProtectionPolicy
    let expectedCommand: UInt16
    let expectedSessionId: UInt64
    let expectedTreeId: UInt32
    var pendingCount: Int = 0
    /// AsyncId observed on the first STATUS_PENDING interim (MS-SMB2 §3.2.5.1.5 requires
    /// storing it); nil until the request is seen going async.
    var asyncId: UInt64?
    var finalSeen = false
    var acceptedFinalFrame: SMBReceivedFrame?
    var acceptedFinalStatus: UInt32?
    var earlyReadPayloadLength: UInt32?
    var earlyWriteResult: SMBTransferFinalResult?
    let completionTarget: SMBPendingResponseCompletionTarget
    var sendTask: Task<Void, Never>?
    var timeoutTask: Task<Void, Never>?
    var timeoutIdentity: UUID?
    var responseDeadline: ContinuousClock.Instant?
    var sendPhase: SMBPendingResponseSendPhase
    var cancellationRequested = false
    var continuationResumed = false
    var cleanupFileId: SMBFileIdLedgerKey?
    var cleanupTreeIdentity: SMBTreeIdentity?
    var cleanupDeadlines: SMBCleanupDeadlines?
    var cleanupTombstone = false
    var cleanupTimeoutTask: Task<Void, Never>?
    var cleanupDrainTask: Task<Void, Never>?
    var cleanupTimeoutIdentity: UUID?
    var cleanupDrainIdentity: UUID?
    var wireDrainDeadline: ContinuousClock.Instant?
    var wireDrainTask: Task<Void, Never>?
    var wireDrainIdentity: UUID?
    var wireDrainExpired = false
    var wireDrainCompleted = false
    var cancelQueued = false
    var cancelSendOwned = false
    var usesSenderLoop = false
}

private typealias SMBWireSendClosure = @Sendable ([UInt8], UInt64, UInt16?) async throws -> Void

private enum SMBPostAuthSendKind {
    case signed
    case validateNegotiate(encrypt: Bool)
}

/// How SESSION_SETUP ended, decided once in `SMBSession.connect`.
enum SMBSessionSetupOutcome: Equatable {
    /// The caller asked for anonymous; no key.
    case anonymous
    /// Credentials were sent but the server answered IS_GUEST or IS_NULL (refused, issue 164).
    case mappedToGuestOrNull
    /// The session derives signing and, when offered, encryption keys.
    case keyed

    init(credentialIsAnonymous: Bool, sessionFlags: UInt16) {
        if credentialIsAnonymous {
            self = .anonymous
        } else if (sessionFlags & (SMB2SessionSetup.sessionFlagIsGuest | SMB2SessionSetup.sessionFlagIsNull)) != 0 {
            self = .mappedToGuestOrNull
        } else {
            self = .keyed
        }
    }
}

/// What completes a post-auth request. A transfer's record already holds its response policy
/// (`transitionTransferRequest(.beginPreparing)`), so only a request carries one here.
private enum SMBPostAuthEnqueueTarget {
    case request(SMBResponseProtectionPolicy)
    case transfer(SMBTransferTicket)

    var isTransfer: Bool {
        if case .transfer = self { return true }
        return false
    }
}

private struct SMBQueuedPostAuthRequest {
    let identity: SMBRequestIdentity
    var packet: [UInt8]?
    let command: UInt16
    let sessionId: UInt64
    let treeId: UInt32
    let generation: UInt64
    let responseLabel: String
    let longPoll: Bool
    let requestTimeoutPolicy: SMBRequestTimeoutPolicy
    let cleanupKey: SMBFileIdLedgerKey?
    let treeIdentity: SMBTreeIdentity?
    let cleanupTreeIdentity: SMBTreeIdentity?
    let cleanupDeadlines: SMBCleanupDeadlines?
    let creditCancellationToken: SMBTreeCreditCancellationToken?
    let reservedCharge: UInt16
    let completionTarget: SMBPendingResponseCompletionTarget
    let sendKind: SMBPostAuthSendKind
}

private struct SMBQueuedControlSend {
    let requestIdentity: SMBRequestIdentity
    let generation: UInt64
}

private enum SMBReaderLifecycle {
    case dormant(generation: UInt64)
    case running(generation: UInt64, handle: UUID)
    case stopping(generation: UInt64, handle: UUID, reason: String)
    case stopped(generation: UInt64)

    var activeGeneration: UInt64? {
        switch self {
        case .dormant(let generation), .running(let generation, _):
            generation
        case .stopping, .stopped:
            nil
        }
    }

    var isTerminal: Bool {
        switch self {
        case .stopping, .stopped:
            true
        case .dormant, .running:
            false
        }
    }
}

private enum SMBTestingCountWaitKind: Equatable {
    case pendingResponses
    case cancelledResponseDrainWaiters
    case requestSent
    case requestSentWaiterRegistrations
    case cleanupLedger
    case receivedPacketDispatches
    case senderFrameCount
    case senderLoopExitCount
    case queuedPostAuthRequests
    case queuedControlSends
    case wireDrainTerminalizations
    case requestReclaimWaiters
    case cleanupFullSendCompletions
    case writeSuppliersWaitingForCreditArrivals
}

private struct SMBCancelledRequestDrainWaiter {
    let id: UUID
    let continuation: CheckedContinuation<Void, Error>
}

private struct SMBTestingCountWaiter {
    let id: UInt64
    let kind: SMBTestingCountWaitKind
    let target: Int
    let isAtLeast: Bool
    let continuation: CheckedContinuation<Void, Never>
}

/// この actor は mutable wire state (messageId / sessionId / transformNonce / 鍵 / 交渉値) を隔離する。
/// actor reentrancy により `sendSigned` → response 待機の間で別の wire 操作が入り得るため、response は
/// `messageId` ごとの pending continuation へ demux する。これにより同一 `SMBSession` への並行
/// wire 操作でも複数 request を in-flight にでき、応答取り違えは起きない。READ/WRITE の
/// CreditCharge と server grant は `SMB2CreditWindow` で reserve/grant する。
///
/// 高レベル operation 全体はロックしない。複数 request からなる操作を並行実行した場合の意味論は
/// SMB server と呼び出し元の ordering に依存するため、共有 session API を公開する際に別途整理する。
actor SMBSession {
    nonisolated let sessionExecutor: SMBSessionExecutor
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        sessionExecutor.asUnownedSerialExecutor()
    }

    private static let defaultCleanupTimeout: Duration = .seconds(5)
    private static let defaultWireDrainGrace: Duration = .seconds(60)
    private static let postAuthMessageIdPlaceholder = UInt64.max
    private static let maxCleanupAttempts = 64
    private static let maxCancellationTombstones = 64
    private static let initialWireGeneration: UInt64 = 1
    private static let diagnosticSessionIdLock = NSLock()
    nonisolated(unsafe) private static var nextDiagnosticSessionNumber: UInt64 = 1

    private static func makeDiagnosticSessionId() -> String {
        diagnosticSessionIdLock.withLock {
            let number = nextDiagnosticSessionNumber
            nextDiagnosticSessionNumber += 1
            return String(number, radix: 36)
        }
    }

    // Carries the error's free text. SMBee's own errors hold no path, but a caller's transport or credential provider can throw
    // text with a path or a secret, which then reaches warnings and debug logs. Limit `error=` to the type and fixed values
    // (status) when the warning formatter next changes or such a leak is reported (issue 195).
    static func diagnosticError(_ error: Error) -> String {
        let description = String(describing: error).replacingOccurrences(of: "\n", with: " ")
        return "\(String(reflecting: type(of: error))): \(description)"
    }

    static func fileIdPrefix(_ fileId: [UInt8]) -> String {
        fileId.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    private let host: String
    private let port: UInt16
    private nonisolated let diagnosticSessionId: String
    private let sessionInstanceIdentity = UUID()
    // The source credential is needed only while SESSION_SETUP is being built. Derived session
    // keys are sufficient afterwards; reconnect obtains a fresh value from its provider.
    private var authenticationCredential: SMBCredential?
    private var credentialWasAnonymous = false
    private let securityPolicy: SMBSecurityPolicy
    private let transport: SMBTransport
    private var messageId: UInt64 = 0
    private var sessionId: UInt64 = 0
    private var security = SMBSessionSecurityContext()
    private var sessionFlags: UInt16 = 0
    private var negotiateRequestSnapshot: SMBNegotiateRequestSnapshot?
    private var negotiateResponseResult: SMBProbeResult?
    private var maxReadSize: UInt32 { negotiateResponseResult?.maxReadSize ?? UInt32.max }
    private var maxWriteSize: UInt32 { negotiateResponseResult?.maxWriteSize ?? UInt32.max }
    private var maxTransactSize: UInt32 { negotiateResponseResult?.maxTransactSize ?? UInt32.max }
    private let creditWindow: SMB2CreditWindow
    // Only the first CHANGE_NOTIFY on each recovered watch awaits acceptance. The identity includes the session and generation.
    private var watchAwaitingAcceptance: [SMBRequestIdentity: SMBWatchSubscriptionAcceptance] = [:]
    private var pendingResponses: [UInt64: SMBPendingResponse] = [:]
    private var readTransfers: [UInt64: SMBSessionReadTransfer] = [:]
    private var writeTransfers: [UInt64: SMBSessionWriteTransfer] = [:]
    private var nextTransferIdentifier: UInt64 = 0
    private var activePostAuthRequestRecords: [SMBRequestIdentity: SMBSessionActiveRequestRecord] = [:]
    private var transferRetirementRefundWorklist: [SMBTransferRetirementRefundWork] = []
    private var transferRetirementEffectPumpTask: Task<Void, Never>?
    private var transferRetirementEffectPumpWakeContinuation: CheckedContinuation<Void, Never>?
    private var transferRetirementEffectPumpWakeRevision: UInt64 = 0
    private var transferRetirementEffectPumpCompletedChildren = 0
#if DEBUG
    private var transferRetirementEffectPumpStartCountForTestingStorage = 0
#endif
    private var pendingMessageIdByIdentity: [SMBRequestIdentity: UInt64] = [:]
    private var queuedPostAuthRequests: [SMBQueuedPostAuthRequest] = []
    private var queuedControlSends: [SMBQueuedControlSend] = []
    private var cancelledBeforeEnqueue: Set<SMBRequestIdentity> = []
    private var terminalWireDrainTimerIdentities: Set<UUID> = []
    private var wireDrainTerminalizationCountForTestingStorage = 0
    private var senderLoopTask: Task<Void, Never>?
    private var senderLoopTaskID: UUID?
    private var postAuthActive = false
    private var nextRequestSequence: UInt64 = 0
    private var retirementLedger = SMBResourceRetirementLedger()
    var serverSideCopyRefusalReported = false
    private var treeCleanupIntents: [SMBTreeIdentity: SMBTreeCleanupIntent] = [:]
    /// A Tree whose cleanup intent is being prepared: quarantine has begun but the intent is stored only after the
    /// request barriers, which await. A second preparation for the same Tree waits here for the first one's intent
    /// instead of reading the quarantine as a refusal (issue 210).
    private var treeCleanupIntentPreparationWaiters: [SMBTreeIdentity: [CheckedContinuation<SMBTreeCleanupIntent?, Never>]] = [:]
    private var treeCreditPreparations: [SMBRequestIdentity: SMBTreeCreditPreparation] = [:]
    private var softExpiredCleanupOwners: Set<SMBRequestIdentity> = []
    private let operationLifecycle = SMBOperationLifecycle()
    private var operationBarrierByRequest: [SMBRequestIdentity: SMBOperationBarrierReceipt] = [:]
    private var completedOperationBarriers: [SMBOperationBarrierReceipt] = []
    private var cancelledRequestDrainWaiters: [SMBCancelledRequestDrainWaiter] = []
    private var requestReclaimWaiters: [SMBRequestIdentity: [CheckedContinuation<Void, Never>]] = [:]
    private var testingCountWaiters: [SMBTestingCountWaiter] = []
    private var nextTestingCountWaiterId: UInt64 = 0
    private var requestSentWaiterRegistrationCountForTestingStorage = 0
    private var readerLifecycle = SMBReaderLifecycle.dormant(generation: initialWireGeneration)
    // A reader may become dormant before its Task returns. A later send can start its
    // replacement during that interval, so keep every live Task by handle until it exits.
    private var readerTasks: [UUID: Task<Void, Never>] = [:]
    private var readerHandle: UUID?
    private var readerTaskExitHookForTesting: (@Sendable (UUID) async -> Void)?
    private var sessionDeinitHookForTesting: (@Sendable () -> Void)?
    private var readerTaskJoinSnapshotHookForTesting: (@Sendable (Int) -> Void)?
    private var readerTaskJoinWillAwaitHookForTesting: (@Sendable (UUID) -> Void)?
    private var activePostAuthRequestRecordReapedHookForTesting: (@Sendable (UInt64) -> Void)?
    private var terminalJoinCompletedHookForTesting: (@Sendable () -> Void)?
#if DEBUG
    private var readTransferDrainTimerCancellationHookForTesting: (@Sendable (UUID) async -> Void)?
    private var readTransferDrainTimerWillJoinHookForTesting: (@Sendable (UUID) -> Void)?
#endif
    private var finalCreditGrantAcknowledgedHookForTesting: (@Sendable () -> Void)?
    private var transferRequestOwnershipHookForTesting:
        (@Sendable (SMBTransferRequestOwnershipSnapshot) -> Void)?
    private var responseSliceValidatedHookForTesting: (@Sendable (Int) -> Void)?
    private var cleanupSoftDeadlineAppliedHookForTesting: (@Sendable () -> Void)?
    private var cleanupCreditRefundInterleavingHookForTesting:
        (@Sendable (SMBCleanupCreditRefundInterleavingPoint) async -> Void)?
    private var transferCreditGrantAcceptanceGateForTesting:
        (@Sendable (SMBRequestIdentity, UInt16) -> Task<Void, Never>?)?
    private var cleanupCloseCreditWaitCatchHookForTesting: (@Sendable () -> Void)?
    private var cleanupFileCloseCatchHookForTesting: (@Sendable (SMBRequestIdentity) async -> Void)?
    private var cleanupTimeoutWakeHookForTesting: (@Sendable (SMBRequestIdentity) async -> Void)?
    private var cleanupTimeoutIdentityCheckHookForTesting: (@Sendable (Bool) -> Void)?
    private var writeTransferDrainTimerScheduledHookForTesting: (@Sendable () -> Void)?
    private var treeCleanupIntentPreparedHookForTesting: (@Sendable (SMBTreeIdentity) async -> Void)?
    private var treeCleanupQuarantineBegunHookForTesting: (@Sendable (SMBTreeIdentity) async -> Void)?
    private var transferCreditSnapshotHookForTesting: (@Sendable (SMBTreeIdentity, UInt32) async -> Void)?
    private var transferCreditRetirementHookForTesting: (@Sendable (SMBRequestIdentity) async -> Void)?
    private var cleanupFullSendBoundaryHookForTesting: (@Sendable (UInt64) async -> Void)?
    private var senderPrecommitAdmissionHookForTesting: (@Sendable (UInt16) async -> Void)?
#if DEBUG
    private var postAuthPacketMutationHookForTesting: (@Sendable (UInt16, [UInt8]) -> [UInt8])?
#endif
    private var creditFailureTask: Task<Void, Never>?
    private var activeSendTasks: [UUID: Task<Void, Never>] = [:]
    private var activeCancelTasks: [UUID: Task<Void, Never>] = [:]
    private var connectAttempted = false
    private var connectInFlight = false
    private var connectCompletionWaiters: [CheckedContinuation<Void, Never>] = []
    private var requestSentCountForTestingStorage = 0
    private var senderWakeCountForTestingStorage = 0
    private var senderLoopStartCountForTestingStorage = 0
    private var senderLoopExitCountForTestingStorage = 0
    private var senderFrameCountForTestingStorage = 0
    private var cleanupFullSendCompletionCountForTestingStorage = 0
    private var failNextPostAuthFrameBuildForTestingStorage = false
    private var validateNegotiateSentCountForTestingStorage = 0
    private var validateNegotiateSuccessCountForTestingStorage = 0
    private var requestTimeoutCompletionCountForTestingStorage = 0
    private var receivedPacketDispatchCountForTestingStorage = 0
    /// Credit grants handed to `creditWindow.grant` and refunds handed to `creditWindow.refund` whose balance has not
    /// come back yet (issues 279 and 313).
    private var creditArrivalsInFlight = 0
    private var writeSuppliersParkedForCreditArrivalsForTestingStorage = 0
    private var lastFinalAcceptanceForTestingStorage: ContinuousClock.Instant?
    private var wireFailure: Error?
    /// Set once the session warned that it ended its wire (`session_closed_on_fault`, `cleanup_ledger_limit`), so a
    /// keepalive ECHO that failed on that end, or a one-shot call that lost the connection to it, does not warn again.
    private var wireEndReported = false
    private var creditGrantAfterAwaitHookForTesting: (@Sendable () async -> Void)?
    private var creditRefundBeforeApplyHookForTesting: (@Sendable () async -> Void)?
    private let cleanupTimeout: Duration
    private let requestTimeout: Duration?
    private let wireDrainGrace: Duration
    private let requestTimeoutSleeper: @Sendable (Duration) async throws -> Void
    private let cleanupTimeoutSleeper: @Sendable (Duration) async throws -> Void
    private let sessionTime: SMBSessionMonotonicTime
    private nonisolated let debugLogger: SMBSessionDebugLogger
    private nonisolated let warningHandler: SMBWarningHandler?
    private let unconnectedTreeIds: SMBUnconnectedTreeIds

    /// - Parameter requestTimeout: Per-request response timeout started only after the
    ///   complete request has been sent. It is independent of transport socket timeouts;
    ///   `nil` preserves the existing unbounded response wait.
    /// - Parameter unconnectedTreeIds: `.registerOnFirstUse` when omitted, for the tests that build a session and drive
    ///   requests on a raw TreeId without TREE_CONNECT. `SMBClient.makeSession` passes `.refuse`.
    init(
        host: String,
        port: UInt16,
        credential: SMBCredential,
        transport: SMBTransport,
        securityPolicy: SMBSecurityPolicy = SMBSecurityPolicy(),
        signingKey: [UInt8]? = nil,
        signingAlgorithm: SMBSessionSigningAlgorithm = .aesCMAC,
        signingRequired: Bool = false,
        initialCredits: UInt32 = 1,
        cleanupTimeout: Duration = SMBSession.defaultCleanupTimeout,
        requestTimeout: Duration? = nil,
        wireDrainGrace: Duration = SMBSession.defaultWireDrainGrace,
        sessionTime: SMBSessionMonotonicTime = .production(),
        requestTimeoutSleeper: (@Sendable (Duration) async throws -> Void)? = nil,
        cleanupTimeoutSleeper: (@Sendable (Duration) async throws -> Void)? = nil,
        debugLogger: SMBSessionDebugLogger = .environment,
        warningHandler: SMBWarningHandler? = nil,
        unconnectedTreeIds: SMBUnconnectedTreeIds = .registerOnFirstUse
    ) {
        self.unconnectedTreeIds = unconnectedTreeIds
        // A locked monotonic base-36 ID is short, non-secret, collision-free within a run, and reproducible.
        let diagnosticSessionId = Self.makeDiagnosticSessionId()
        self.sessionExecutor = SMBSessionExecutor(label: "SMBee.session.\(diagnosticSessionId)")
        self.host = host
        self.port = port
        self.diagnosticSessionId = diagnosticSessionId
        self.authenticationCredential = credential
        self.credentialWasAnonymous = credential.isAnonymous
        self.securityPolicy = securityPolicy
        self.transport = transport
        security = SMBSessionSecurityContext(
            signingKey: signingKey,
            signingAlgorithm: signingAlgorithm,
            signingRequired: signingRequired
        )
        self.creditWindow = SMB2CreditWindow(
            initialCredits: initialCredits,
            diagnosticSessionId: diagnosticSessionId
        )
        self.cleanupTimeout = cleanupTimeout
        self.requestTimeout = requestTimeout
        self.wireDrainGrace = wireDrainGrace
        self.sessionTime = sessionTime
        self.requestTimeoutSleeper = requestTimeoutSleeper ?? sessionTime.sleep
        self.cleanupTimeoutSleeper = cleanupTimeoutSleeper ?? sessionTime.sleep
        self.debugLogger = debugLogger
        self.warningHandler = warningHandler
        // The transport is built before its session (`makeTransport`), so it learns where to report here. A wrapped transport
        // or one of another type reports nothing (issue 253). The sink holds the session's values, not the session: the
        // transport may close after the session is gone (its `deinit` closes it), and that close still reports.
        (transport as? POSIXSocketTransport)?.installWarningSink { reason, detail in
            Self.emitWarning(
                reason,
                detail,
                error: nil,
                sessionId: diagnosticSessionId,
                handler: warningHandler,
                logger: debugLogger
            )
        }
    }

    deinit {
        for task in readerTasks.values { task.cancel() }
        if !readerLifecycle.isTerminal {
            transport.close()
            let creditWindow = creditWindow
            let executor = sessionExecutor
            Task(executorPreference: executor) {
                executor.recordExecutionContextForTesting(.creditFailureTask)
                await creditWindow.failAllWaiters(SMBTransportError.connectionClosed)
            }
        }
        sessionDeinitHookForTesting?()
    }

    func connect() async throws {
        guard !connectAttempted,
              !readerLifecycle.isTerminal,
              case .dormant = readerLifecycle else {
            throw SMBTransportError.connectionClosed
        }
        guard let credential = authenticationCredential else {
            throw SMBCodecError.invalidValue("SMB session authentication credential is unavailable")
        }
        // Issue 201 §3: `isAnonymous` is a public var, so a credential can carry a name or a secret and still log on
        // anonymously (NTLM sends neither), which also skips issue 164's guest refusal. Refuse it before any traffic.
        // A credential representation that cannot hold both is issue 063's work.
        if credential.isAnonymous,
           !credential.username.isEmpty || !credential.password.isEmpty || credential.ntHash != nil || !credential.domain.isEmpty {
            throw SMBCodecError.invalidValue("an anonymous credential cannot carry a username, password, NT hash, or domain")
        }
        connectAttempted = true
        connectInFlight = true
        defer { finishConnectAttempt() }
        let generation = Self.initialWireGeneration
        do {
            try Task.checkCancellation()
            try await transport.connect(host: host, port: port)
        } catch {
            if isGenerationActive(generation) {
                let error = SMBTransportError.normalizingConnectError(error)
                failWire(error: error)
                closeTransport(cause: "transport_connect_failure", diagnosticError: error)
                throw error
            } else {
                // A transport may publish its connection after close() returned. Re-close
                // after connect unwinds so that late candidate cannot outlive this session.
                transport.close()
            }
            throw error
        }
        guard isGenerationActive(generation) else {
            // See the publication race above. The second idempotent transport close is
            // intentionally after connect returns, not a new session lifetime.
            transport.close()
            throw SMBTransportError.connectionClosed
        }
        let requestSnapshot = try SMBNegotiateRequestSnapshot.clientOffer(
            clientGuid: UUID(),
            dialects: SMBNegotiateCodec.authenticatedDialects.filter {
                SMBDialect(wireValue: $0).map { $0 >= securityPolicy.minimumDialect } ?? false
            }
        )
        negotiateRequestSnapshot = requestSnapshot
        let negotiate = try SMBNegotiateCodec.encodeRequest(
            snapshot: requestSnapshot,
            messageId: nextMessageId(),
            salt: SMBNegotiateCodec.makePreauthSalt()
        )
        var preauthMessages: [[UInt8]] = []
        debugDump("NEGOTIATE request", negotiate)
        let negotiateResponse = try await sendPreauthRequest(
            negotiate, responseLabel: "NEGOTIATE response",
            preauthMessages: &preauthMessages, foldResponse: true)
        let result: SMBProbeResult
        do {
            result = try SMBNegotiateCodec.decodeResponse(negotiateResponse)
        } catch SMBError.unsupported(let status, "NEGOTIATE")
                    where status == SMB2Status.notSupported && securityPolicy.minimumDialect > .smb300 {
            // The server shares none of the offered dialects (MS-SMB2 3.3.5.4; Samba with `server max protocol = SMB3_02`
            // answers an offer of 3.1.1 only this way). The offer starts at the policy's minimum, so a raised minimum is
            // what it did not meet (issue 304). With the full 3.x offer the status stays as `unsupported`: `protocolError`
            // would say the reply broke the protocol and drop the status.
            throw SMBError.securityPolicyNotMet(
                "the server supports no dialect at or above the required minimum \(securityPolicy.minimumDialect.displayName)"
            )
        }
        negotiateResponseResult = result
        security.signingRequired = result.signingRequired
        guard SMBNegotiateCodec.supportsAuthenticatedConnection(dialect: result.dialect) else {
            throw SMBError.protocolError(SMBNegotiateCodec.authenticatedUnsupportedMessage)
        }
        guard let negotiatedDialect = SMBDialect(wireValue: result.dialect),
              negotiatedDialect >= securityPolicy.minimumDialect else {
            let selected = SMBDialect(wireValue: result.dialect)?.displayName
                ?? "dialect 0x" + String(format: "%04x", Int(result.dialect))
            throw SMBError.securityPolicyNotMet(
                "the server selected \(selected), below the required minimum \(securityPolicy.minimumDialect.displayName)"
            )
        }
        if result.dialect == SMBNegotiateConstants.dialect311 {
            let selection = try SMB311CryptoNegotiation.resolve(result)
            security.signingAlgorithm = selection.signing
            if let encryption = selection.encryption {
                security.encryptionAlgorithm = encryption
            }
        }
        await logNegotiatePerf(result)

        let type1Message = try NTLM.makeType1(domain: credential.domain)
        let type1 = SPNEGO.wrapNegTokenInit(type1Message)
        let challengePacket = try SMB2SessionSetup.encodeRequest(
            messageId: nextMessageId(),
            sessionId: 0,
            securityBlob: type1,
            signed: false
        )
        debugLine("SESSION_SETUP#1 request length=\(challengePacket.count)")
        let challengeResponse = try await sendPreauthRequest(
            challengePacket, responseLabel: "SESSION_SETUP#1 response",
            preauthMessages: &preauthMessages, foldResponse: true)
        let challengeHeader = try SMB2Header.decode(challengeResponse)
        if challengeHeader.status != SMB2Status.moreProcessingRequired {
            try SMBErrorMapper.throwIfFailure(status: challengeHeader.status, operation: "SESSION_SETUP#1")
            // Preserve the legacy mapping for unexpected successful SESSION_SETUP#1 replies.
            throw SMBErrorMapper.map(status: challengeHeader.status, operation: "SESSION_SETUP#1")
        }
        sessionId = challengeHeader.sessionId
        let challengeBlob = try SMB2SessionSetup.decodeResponse(challengeResponse)
        let challengeMessage = try SPNEGO.unwrapNTLMToken(challengeBlob)
        let challenge = try NTLM.parseChallenge(challengeMessage)
        let authenticate = try NTLM.makeType3(
            credential: credential,
            challenge: challenge,
            serverName: host,
            negotiateMessage: type1Message,
            challengeMessage: challengeMessage
        )
        let mechListMIC = credential.isAnonymous ? nil : NTLM.makeMechListMIC(exportedSessionKey: authenticate.exportedSessionKey)
        let authBlob = SPNEGO.wrapNegTokenResp(authenticate.message, mechListMIC: mechListMIC)
        let authPacket = try SMB2SessionSetup.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            securityBlob: authBlob,
            signed: false
        )
        debugLine("SESSION_SETUP#2 request length=\(authPacket.count)")
        // foldResponse: false — MS-SMB2 §3.2.5.3.1: the preauth integrity hash covers
        // messages up to the final SESSION_SETUP *request*. Folding the terminal
        // STATUS_SUCCESS response would derive a signing/encryption key that differs from
        // the server's, so every signed/encrypted 3.1.1 op would fail verification.
        let authResponse = try await sendPreauthRequest(
            authPacket, responseLabel: "SESSION_SETUP#2 response",
            preauthMessages: &preauthMessages, foldResponse: false)
        let authHeader = try SMB2Header.decode(authResponse)
        try SMBErrorMapper.throwIfFailure(status: authHeader.status, operation: "SESSION_SETUP")
        sessionId = authHeader.sessionId
        sessionFlags = try SMB2SessionSetup.decodeSessionFlags(authResponse)
        let outcome = SMBSessionSetupOutcome(credentialIsAnonymous: credential.isAnonymous, sessionFlags: sessionFlags)
        // Swift cannot guarantee zeroization of copied String/Array backing storage. Releasing the
        // session's owning reference as soon as authentication is over still bounds the plaintext credential
        // lifetime, on every outcome, instead of retaining it for the session's life.
        authenticationCredential = nil
        if case .keyed = outcome {
            security.installSessionKeys(
                dialect: result.dialect,
                sessionKey: authenticate.exportedSessionKey,
                preauthMessages: preauthMessages,
                serverSupportsEncryption: result.supportsEncryption
            )
        }
        // After the keys, so its refusal (securityPolicyNotMet) comes before the guest / null one on every outcome.
        try requireEncryptionKeyIfDemanded(sessionFlags)
        switch outcome {
        case .anonymous:
            // ⓥ Anonymous NTLM does not provide session key material, so SMB signing/encryption keys
            // cannot be derived here. If a server requires signing/encryption for guest access, the
            // later signed or encrypted operation is expected to fail until guest E2E coverage defines
            // a server-specific fallback.
            break
        case .mappedToGuestOrNull:
            // issue 164: refused on every dialect. A guest/null session has no key, so every later
            // request and response would be plaintext and unsigned. Its final response carries no
            // signature, so 3.1.1's check (`verifyFinalSessionSetupResponse`) cannot run before this,
            // and 3.0.x has no check, so a fake server or a MITM setting the flag would get that session.
            // Callers that want guest access pass `.anonymous`.
            throw SMBError.protocolError(
                "credentials were mapped to a guest or null session (a server can map an unknown user or a wrong password to guest)"
            )
        case .keyed:
            try security.prepareSigningContext()
            try verifyFinalSessionSetupResponse(authResponse, header: authHeader, dialect: result.dialect)
        }
        postAuthActive = true
    }

    func retainsAuthenticationCredentialForTesting() -> Bool {
        authenticationCredential != nil
    }

    /// nil until SESSION_SETUP has completed, and again once the transport has closed.
    func negotiatedSecurity() -> SMBNegotiatedSecurity? {
        guard postAuthActive,
              !readerLifecycle.isTerminal,
              let result = negotiateResponseResult,
              let dialect = SMBDialect(wireValue: result.dialect) else {
            return nil
        }
        return SMBNegotiatedSecurity(
            dialect: dialect,
            signing: security.hasSigningKey ? security.signingAlgorithm : nil,
            encryption: security.hasEncryptionKey ? security.encryptionAlgorithm : nil,
            isGuest: (sessionFlags & SMB2SessionSetup.sessionFlagIsGuest) != 0,
            isNull: (sessionFlags & SMB2SessionSetup.sessionFlagIsNull) != 0,
            isAnonymous: credentialWasAnonymous
        )
    }

    func sessionFlagsForTesting() -> UInt16 {
        sessionFlags
    }

    func hasSigningKeyForTesting() -> Bool {
        security.hasSigningKey
    }

    func hasPreparedSigningContextForTesting() -> Bool {
        security.hasPreparedSigningContextForTesting
    }

    /// `encryptionKeyLength` is nil unless both the encryption and decryption keys exist and have the same size.
    func negotiatedCryptoForTesting() -> (
        signing: SMBSessionSigningAlgorithm,
        encryption: SMBSessionEncryptionAlgorithm,
        encryptionKeyLength: Int?
    ) {
        (security.signingAlgorithm, security.encryptionAlgorithm, security.encryptionKeyLengthForTesting)
    }

    func validateNegotiateCountsForTesting() -> (sent: Int, succeeded: Int) {
        (validateNegotiateSentCountForTestingStorage, validateNegotiateSuccessCountForTestingStorage)
    }

    func isTransportClosedForTesting() -> Bool {
        readerLifecycle.isTerminal
    }

    func installValidateNegotiateStateForTesting(
        snapshot: SMBNegotiateRequestSnapshot,
        serverResult: SMBProbeResult,
        sessionId: UInt64,
        sessionFlags: UInt16 = 0,
        encryptionKey: [UInt8]? = nil,
        decryptionKey: [UInt8]? = nil
    ) {
        negotiateRequestSnapshot = snapshot
        negotiateResponseResult = serverResult
        self.sessionId = sessionId
        self.sessionFlags = sessionFlags
        security.setEncryptionKeysForTesting(encryption: encryptionKey, decryption: decryptionKey)
    }

    func installEncryptionStateForTesting(
        encryptionKey: [UInt8],
        decryptionKey: [UInt8],
        sessionId: UInt64? = nil,
        algorithm: SMBSessionEncryptionAlgorithm = .aes128CCM
    ) {
        security.setEncryptionKeysForTesting(encryption: encryptionKey, decryption: decryptionKey)
        if let sessionId {
            self.sessionId = sessionId
        }
        security.encryptionAlgorithm = algorithm
    }

    private func logNegotiatePerf(_ result: SMBProbeResult) async {
        guard SMBPerfLog.isEnabled else { return }
        let cipherLabel: String
        if let cipher = result.cipher, let algorithm = SMBSessionEncryptionAlgorithm(wireValue: cipher) {
            cipherLabel = algorithm.logLabel
        } else {
            switch result.cipher {
            case nil where result.dialect == SMBNegotiateConstants.dialect311: cipherLabel = "none(no-encryption-context)"
            case nil: cipherLabel = "none(pre-3.1.1-default:ccm)"
            case SMBNegotiateConstants.noCommonCipher?: cipherLabel = "none(no-common-cipher)"
            case let other?: cipherLabel = "0x\(String(other, radix: 16))"
            }
        }
        let credits = await creditWindow.balance
        SMBPerfLog.line(
            "negotiate dialect=0x\(String(result.dialect, radix: 16)) cipher=\(cipherLabel) signing=\(security.signingAlgorithm.logLabel) maxRead=\(result.maxReadSize) maxWrite=\(result.maxWriteSize) credits=\(credits)"
        )
    }

    func treeConnect(share: String) async throws -> UInt32 {
        let connected = try await connectTree(share: share)
        if let refusal = connected.refusal { throw refusal }
        return connected.treeId
    }

    /// TREE_CONNECT, with a refusal that comes after the server connected the tree returned beside its TreeId: the caller
    /// that keeps the session alive (`withTree`) retires the tree before it throws (issue 297). The callers of
    /// `treeConnect(share:)` close the transport on the refusal, which ends the server's tree with it.
    func connectTree(share: String) async throws -> SMBConnectedTree {
        let packet = try SMB2TreeConnect.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            path: "\\\\\(host)\\\(share)"
        )
        debugDump("TREE_CONNECT request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "TREE_CONNECT response")
        let result = try SMB2TreeConnect.decodeResponse(response)
        // Registered before VALIDATE_NEGOTIATE_INFO, which is sent on the new tree and is admitted only for a known TreeId
        // (issue 153). The validation stays ahead of the encryption check: on a downgrade it closes the transport.
        _ = registerTreeIdentity(treeId: result.treeId)
        try await validateNegotiateAfterTreeConnect(treeId: result.treeId, shareEncryptionRequired: result.encryptionRequired)
        guard !result.encryptionRequired || security.hasEncryptionKey else {
            return SMBConnectedTree(
                treeId: result.treeId,
                refusal: .protocolError("TREE_CONNECT requires encryption but no SMB encryption key was negotiated")
            )
        }
        return SMBConnectedTree(treeId: result.treeId, refusal: nil)
    }

    private func validateNegotiateAfterTreeConnect(treeId: UInt32, shareEncryptionRequired: Bool) async throws {
        // SMBee policy exception: anonymous credentials skip this check and receive no downgrade detection.
        guard let negotiated = negotiateResponseResult,
              negotiated.dialect == SMBNegotiateConstants.dialect300 || negotiated.dialect == SMBNegotiateConstants.dialect302,
              !credentialWasAnonymous
        else {
            return
        }
        do {
            guard let requestSnapshot = negotiateRequestSnapshot else {
                throw SMBCodecError.invalidValue("missing NEGOTIATE request snapshot")
            }
            guard security.hasSigningKey else {
                throw SMBCodecError.invalidValue("VALIDATE_NEGOTIATE_INFO requires a signing key")
            }
            let request = try SMB2ValidateNegotiateInfo.encodeRequest(
                messageId: nextMessageId(),
                sessionId: sessionId,
                treeId: treeId,
                snapshot: requestSnapshot
            )
            debugDump("FSCTL_VALIDATE_NEGOTIATE_INFO request", request)
            let encrypt = securityPolicy.requireEncryption || shareEncryptionRequired ||
                (sessionFlags & SMB2SessionSetup.sessionFlagEncryptData) != 0
            let frame = try await validateNegotiateWireTransaction(packet: request, encrypt: encrypt)
            let response = try SMB2ValidateNegotiateInfo.decodeResponse(frame.bytes)
            guard response.capabilities == negotiated.capabilities,
                  response.serverGuid == negotiated.serverGuid,
                  response.securityMode == negotiated.rawSecurityMode,
                  response.dialect == negotiated.dialect
            else {
                throw SMBCodecError.invalidValue("VALIDATE_NEGOTIATE_INFO response does not match NEGOTIATE")
            }
            validateNegotiateSuccessCountForTestingStorage += 1
        } catch {
            // Fail closed because a 3.0.x tree is not usable until the negotiated parameters are authenticated.
            closeTransport(cause: "validate_negotiate_failure", diagnosticError: error)
            throw error
        }
    }

    func create(treeId: UInt32, path: String, directory: Bool) async throws -> [UInt8] {
        // A CREATE wrapper: returns the handle.
        // swiftlint:disable:next no_unscoped_smb_create
        try await create(treeId: treeId, request: .read(path: path, directory: directory))
    }

    func create(treeId: UInt32, request: SMB2CreateRequest) async throws -> [UInt8] {
        // A CREATE wrapper: returns the handle.
        // swiftlint:disable:next no_unscoped_smb_create
        try await createOpenedFile(treeId: treeId, request: request).fileId
    }

    func createOpenedFile(
        treeId: UInt32,
        request: SMB2CreateRequest
    ) async throws -> (fileId: [UInt8], createAction: UInt32, stat: SMBFileStat) {
        let packet = try SMB2Create.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            request: request
        )
        debugDump("CREATE request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "CREATE response")
        let opened = try SMB2Create.decodeOpenedFile(response)
        debugLine("CREATE response FileId: \(SMBDebug.hex(opened.fileId)) CreateAction: \(opened.createAction)")
        return opened
    }

    /// - Note: `searchPattern` は MS-SMB2 の正式な機能だが、**SMBee 内部に利用者はいない**
    ///   (既定の `"*"` のみ)。canonical name 解決 (`directoryEntry(matching:)`) は当初
    ///   leaf を pattern に渡していたが、macOS 共有が要求表記をそのまま返して canonical を
    ///   隠すため、全列挙 + client 側照合へ切り替えた (obaket issue 505、2026-08-19 実測)。
    ///   server の pattern マッチ意味論に依存する新しい呼び出しを足す前に、その実測を思い出すこと。
    /// Takes a raw closure and does not mark its errors: a public entry goes through `enumerateDirectory` / `watchChanges`,
    /// whose `SMBDelivery` marks a caller's closure (issue 271).
    func queryDirectory(
        treeId: UInt32,
        fileId: [UInt8],
        searchPattern: String = "*",
        onUndecodableNames: @escaping SMBUndecodableNames.Handler,
        onEntry: @escaping @Sendable (SMBDirectoryEntry) async throws -> Void
    ) async throws {
        var restartScan = true
        var pageFingerprints = Set<[UInt8]>()
        while true {
            let page = try await queryDirectoryPage(
                treeId: treeId,
                fileId: fileId,
                restartScan: restartScan,
                searchPattern: searchPattern
            )
            restartScan = false
            guard let page else { return }
            // A page whose every name was refused is not the end of the listing.
            guard !page.entries.isEmpty || !page.undecodableNames.isEmpty else { return }
            guard pageFingerprints.insert(SMBDirectoryPageFingerprint.make(page)).inserted else {
                throw SMBCodecError.invalidValue("QUERY_DIRECTORY response made no progress")
            }
            warnUndecodableNames(page.undecodableNames, operation: "QUERY_DIRECTORY", outcome: "not listed")
            if !page.undecodableNames.isEmpty {
                try await onUndecodableNames(page.undecodableNames.count)
            }
            for entry in page.entries {
                try Task.checkCancellation()
                try await invokeAsyncUserCallback(label: "directory.onEntry") {
                    try await onEntry(entry)
                }
            }
        }
    }

    private func queryDirectoryPage(
        treeId: UInt32,
        fileId: [UInt8],
        restartScan: Bool,
        searchPattern: String = "*"
    ) async throws -> SMB2DirectoryPage? {
        try Task.checkCancellation()
        // Cap the output buffer by the granted credit window: requesting 256KiB with only
        // 1 granted credit would either be rejected by the server (CreditCharge too low)
        // or deadlock waiting for grants that never come. A smaller buffer just pages more.
        // MaxTransactSize caps it first: Samba refuses a larger buffer with INVALID_PARAMETER (issue 179).
        let outputBufferLength = await creditCappedLength(transactOutputLength(SMB2QueryDirectory.outputBufferSize))
        let packet = try SMB2QueryDirectory.encodeRequest(
            messageId: nextMessageId(charge: SMB2Credit.charge(forPayloadLength: UInt64(outputBufferLength))),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            restartScan: restartScan,
            outputBufferLength: outputBufferLength,
            searchPattern: searchPattern
        )
        debugDump("QUERY_DIRECTORY request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "QUERY_DIRECTORY response")
        let header = try SMB2Header.decode(response)
        if header.status == SMB2Status.noMoreFiles || header.status == SMB2Status.noSuchFile {
            // noSuchFile は search pattern が 1 件もマッチしなかったときの標準応答
            // (Windows / Samba)。列挙としては「空」であってエラーではない。
            //
            // ⚠️ 本関数は pattern 指定の有無に関わらず全 QUERY_DIRECTORY 経路が共有する。
            // つまり既定の "*" を使う `list(path:)` / `withDirectoryStream` にも効き、
            // 空 directory に noSuchFile を返す server 実装では throw でなく空配列になる
            // (テスト: testListReturnsEmptyWhenServerReportsNoSuchFile)。
            return nil
        }
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "QUERY_DIRECTORY")
        try Task.checkCancellation()
        return try SMB2QueryDirectory.decodeResponse(response)
    }

    /// Takes a raw closure and does not mark its errors: a public entry goes through `enumerateDirectory` / `watchChanges`,
    /// whose `SMBDelivery` marks a caller's closure (issue 271).
    func changeNotify(
        treeId: UInt32,
        fileId: [UInt8],
        filter: SMBChangeNotifyFilter,
        watchTree: Bool,
        acceptance: SMBWatchSubscriptionAcceptance? = nil,
        shouldContinue: @escaping @Sendable () async -> Bool = { true },
        onChange: @escaping @Sendable (SMBChangeNotifyEvent) async throws -> Void
    ) async throws {
        var firstAcceptance = acceptance
        while true {
            guard await shouldContinue() else { return }
            try Task.checkCancellation()
            let event = try await changeNotifyOnce(treeId: treeId, fileId: fileId, filter: filter, watchTree: watchTree, acceptance: firstAcceptance)
            // A decoded, direct completion (including a rescan) proves acceptance without an interim response.
            firstAcceptance?.markAccepted()
            firstAcceptance = nil
            try Task.checkCancellation()
            try await invokeAsyncUserCallback(label: "changeNotify.onChange") {
                try await onChange(event)
            }
        }
    }

    private func changeNotifyOnce(
        treeId: UInt32,
        fileId: [UInt8],
        filter: SMBChangeNotifyFilter,
        watchTree: Bool,
        acceptance: SMBWatchSubscriptionAcceptance?
    ) async throws -> SMBChangeNotifyEvent {
        let packet = try SMB2ChangeNotify.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            completionFilter: filter,
            watchTree: watchTree,
            outputBufferLength: transactOutputLength(SMB2ChangeNotify.defaultOutputBufferLength)
        )
        debugDump("CHANGE_NOTIFY request", packet)
        let response = try await signedLongPollWireTransaction(packet: packet, responseLabel: "CHANGE_NOTIFY response", acceptance: acceptance)
        let header = try SMB2Header.decode(response)
        if header.status == SMB2Status.notifyEnumDir {
            return .overflow
        }
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "CHANGE_NOTIFY")
        let page = try SMB2ChangeNotify.decodeResponse(response)
        guard page.undecodableNames.isEmpty else {
            // A change that cannot be named is reported as an overflow, which already tells a watcher to rescan:
            // dropping it would leave the watcher believing it saw every change.
            warnUndecodableNames(page.undecodableNames, operation: "CHANGE_NOTIFY", outcome: "reported as an overflow")
            return .overflow
        }
        return .changes(page.changes)
    }

    // Not thinned: a file with a broken name that keeps changing warns on every CHANGE_NOTIFY response (re-reading is a
    // read, so it does not loop). Thin it if that is reported (issue 195).
    /// Gives the count only: warnings never carry a remote path (docs/api-stability.md).
    private nonisolated func warnUndecodableNames(_ names: [[UInt8]], operation: String, outcome: String) {
        guard !names.isEmpty else { return }
        warn(
            .entryNameUndecodable,
            "\(operation): \(SMBUndecodableNames.leftOutMessage(count: names.count)) (an unpaired surrogate or an odd length); \(outcome)"
        )
    }

    func queryInfo(treeId: UInt32, fileId: [UInt8]) async throws -> SMBFileStat {
        let packet = try SMB2QueryInfo.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            outputBufferLength: transactOutputLength(SMB2QueryInfo.defaultOutputBufferLength)
        )
        debugDump("QUERY_INFO request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "QUERY_INFO response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "QUERY_INFO")
        return try await completedStat(
            treeId: treeId, fileId: fileId, created: SMB2QueryInfo.decodeNetworkOpenInformation(response)
        )
    }

    /// FILE_NETWORK_OPEN_INFORMATION (in a QUERY_INFO or a CREATE response, issue 202) has no reparse tag: a reparse
    /// point's is read with FileAttributeTagInformation.
    func completedStat(treeId: UInt32, fileId: [UInt8], created: SMBFileStat) async throws -> SMBFileStat {
        guard created.isReparsePoint else { return created }
        var stat = created
        stat.reparseTag = try await queryAttributeTagInfo(treeId: treeId, fileId: fileId).reparseTag
        return stat
    }

    private func queryAttributeTagInfo(treeId: UInt32, fileId: [UInt8]) async throws -> (attributes: UInt32, reparseTag: UInt32) {
        let packet = try SMB2QueryInfo.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            fileInfoClass: SMB2QueryInfo.fileAttributeTagInformation,
            outputBufferLength: 8
        )
        debugDump("QUERY_INFO attribute tag request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "QUERY_INFO attribute tag response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "QUERY_INFO")
        return try SMB2QueryInfo.decodeAttributeTagInformation(response)
    }

    func queryInternalIndexNumber(treeId: UInt32, fileId: [UInt8]) async throws -> UInt64 {
        let packet = try SMB2QueryInfo.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            fileInfoClass: SMB2QueryInfo.fileInternalInformation,
            outputBufferLength: 8
        )
        debugDump("QUERY_INFO internal request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "QUERY_INFO internal response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "QUERY_INFO")
        return try SMB2QueryInfo.decodeInternalInformation(response)
    }

    func querySecurityInfo(treeId: UInt32, fileId: [UInt8]) async throws -> SMBSecurityInfo {
        let packet = try SMB2QueryInfo.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            infoType: SMB2SecurityInformation.infoType,
            fileInfoClass: 0,
            outputBufferLength: transactOutputLength(SMB2QueryInfo.defaultOutputBufferLength),
            additionalInformation: SMB2SecurityInformation.owner | SMB2SecurityInformation.group | SMB2SecurityInformation.dacl
        )
        debugDump("QUERY_INFO security request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "QUERY_INFO security response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "QUERY_INFO")
        return try SMB2QueryInfo.decodeSecurityInfo(response)
    }

    func volumeInfo(treeId: UInt32, fileId: [UInt8]) async throws -> SMBVolumeInfo {
        let fullSize = try await queryFilesystemFullSizeInfo(treeId: treeId, fileId: fileId)
        let attributes = try await queryFilesystemAttributeInfo(treeId: treeId, fileId: fileId)
        let volume = try await queryFilesystemVolumeInfo(treeId: treeId, fileId: fileId)
        return SMBVolumeInfo(
            totalBytes: fullSize.totalBytes,
            availableBytes: fullSize.availableBytes,
            filesystemName: attributes.filesystemName,
            volumeLabel: volume.volumeLabel,
            maxComponentLength: attributes.maxComponentLength,
            filesystemAttributes: attributes.filesystemAttributes,
            volumeSerialNumber: volume.volumeSerialNumber
        )
    }

    private func queryFilesystemFullSizeInfo(treeId: UInt32, fileId: [UInt8]) async throws -> (totalBytes: UInt64, availableBytes: UInt64) {
        let response = try await queryFilesystemInfo(treeId: treeId, fileId: fileId, fileInfoClass: SMB2QueryInfo.fileFsFullSizeInformation)
        return try SMB2QueryInfo.decodeFullSizeInformation(response)
    }

    private func queryFilesystemAttributeInfo(treeId: UInt32, fileId: [UInt8]) async throws -> (filesystemName: String, maxComponentLength: UInt32, filesystemAttributes: UInt32) {
        let response = try await queryFilesystemInfo(treeId: treeId, fileId: fileId, fileInfoClass: SMB2QueryInfo.fileFsAttributeInformation)
        return try SMB2QueryInfo.decodeAttributeInformation(response)
    }

    private func queryFilesystemVolumeInfo(treeId: UInt32, fileId: [UInt8]) async throws -> (volumeLabel: String, volumeSerialNumber: UInt32) {
        let response = try await queryFilesystemInfo(treeId: treeId, fileId: fileId, fileInfoClass: SMB2QueryInfo.fileFsVolumeInformation)
        return try SMB2QueryInfo.decodeVolumeInformation(response)
    }

    private func queryFilesystemInfo(treeId: UInt32, fileId: [UInt8], fileInfoClass: UInt8) async throws -> [UInt8] {
        let packet = try SMB2QueryInfo.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            infoType: SMB2QueryInfo.infoTypeFilesystem,
            fileInfoClass: fileInfoClass,
            outputBufferLength: transactOutputLength(SMB2QueryInfo.defaultOutputBufferLength)
        )
        debugDump("QUERY_INFO request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "QUERY_INFO response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "QUERY_INFO")
        return response
    }

    func readChunk(treeId: UInt32, fileId: [UInt8], offset: UInt64, length: UInt64) async throws -> [UInt8] {
        (try await readChunkReportingRequestedLength(
            treeId: treeId,
            fileId: fileId,
            offset: offset,
            length: length
        )).data
    }

    // Prefix short-success detection uses the length encoded by this READ. Credits are
    // reserved before assigning that length, so concurrent requests cannot stale its charge.
    func readChunkReportingRequestedLength(
        treeId: UInt32,
        fileId: [UInt8],
        offset: UInt64,
        length: UInt64
    ) async throws -> (data: [UInt8], requestedLength: UInt32) {
        guard length > 0 else { return ([], 0) }
        try Task.checkCancellation()
        guard let generation = readerLifecycle.activeGeneration else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        let treeIdentity = try validateTransferFileAdmission(command: SMB2Commands.read, treeId: treeId, fileId: fileId)
        let requestIdentity = try requireRequestIdentity(generation: generation)
        let maximumLength = UInt32(min(UInt64(negotiatedReadChunkSize()), length))
        let reservation = try await reserveVariableCredit(
            maximumPayloadLength: maximumLength,
            command: SMB2Commands.read,
            generation: generation,
            treeIdentity: treeIdentity,
            requestIdentity: requestIdentity
        )
        let requestLength = UInt32(min(UInt64(maximumLength), reservation.payloadLimit))
        do {
            let packet = try SMB2Read.encodeRequest(
                messageId: nextMessageId(charge: reservation.charge),
                sessionId: sessionId,
                treeId: treeId,
                fileId: fileId,
                offset: offset,
                length: requestLength
            )
            debugDump("READ request", packet)
            let perfCreditsBefore = SMBPerfLog.isEnabled ? await creditWindow.balance : 0
            let perfStart = ContinuousClock.now
            let response = try await signedWireTransaction(
                packet: packet,
                responseLabel: "READ response",
                creditReservation: reservation,
                requestIdentity: requestIdentity
            )
            let header = try SMB2Header.decode(response)
            if header.status == SMB2Status.endOfFile {
                return ([], requestLength)
            }
            try SMBErrorMapper.throwIfFailure(status: header.status, operation: "READ")
            let data = try SMB2Read.decodeResponse(response)
            SMBPerfLog.line(
                "read req=\(requestLength) got=\(data.count) " +
                    "wire=\(SMBPerfLog.milliseconds(ContinuousClock.now - perfStart))ms credits=\(perfCreditsBefore)"
            )
            guard data.count <= Int(requestLength) else {
                throw SMBCodecError.invalidValue("SMB read returned more data than requested")
            }
            try Task.checkCancellation()
            return (data, requestLength)
        } catch {
            await refundUnclaimedCredit(reservation)
            throw error
        }
    }

    func readNamedPipeChunk(
        treeId: UInt32,
        fileId: [UInt8],
        length: UInt64
    ) async throws -> [UInt8] {
        try await readChunk(treeId: treeId, fileId: fileId, offset: 0, length: length)
    }

    func write(
        treeId: UInt32,
        fileId: [UInt8],
        data: [UInt8],
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        let progress = SMBTransferProgressEmitter(totalBytes: UInt64(data.count), onProgress: onProgress)
        let acknowledgementProgress: SMBWriteTransferProgressDelivery?
        if onProgress == nil {
            acknowledgementProgress = nil
        } else {
            acknowledgementProgress = .transferEmitter(progress)
        }
        do {
            try await smbWriteTransfer(
                session: self,
                treeId: treeId,
                fileId: fileId,
                offset: 0,
                source: SMBWriteTransferSourceBox(
                    usesCreditAwareHint: false,
                    isUserSupplier: false,
                    initialData: data,
                    nextChunk: { _ in [] }
                ),
                onAcknowledged: acknowledgementProgress
            )
        } catch {
            // A callback still queued would reach the caller after the error (issue 174).
            await progress.finish()
            throw error
        }
        await progress.finish()
    }

    func write(
        treeId: UInt32,
        fileId: [UInt8],
        offset startOffset: UInt64,
        nextChunk: @escaping @Sendable (Int) throws -> [UInt8]
    ) async throws {
        let source = SMBWriteTransferSourceBox(
            nextChunk: { maximumLength in try nextChunk(maximumLength) }
        )
        try await smbWriteTransfer(
            session: self,
            treeId: treeId,
            fileId: fileId,
            offset: startOffset,
            source: source
        )
    }

    func write(
        treeId: UInt32,
        fileId: [UInt8],
        offset startOffset: UInt64,
        nextChunk: @escaping @Sendable (Int) async throws -> [UInt8],
        progressDelivery: SMBWriteTransferProgressDelivery? = nil
    ) async throws {
        try await smbWriteTransfer(
            session: self,
            treeId: treeId,
            fileId: fileId,
            offset: startOffset,
            source: SMBWriteTransferSourceBox(nextChunk: { maximumLength in try await nextChunk(maximumLength) }),
            onSupplied: progressDelivery
        )
    }

    /// `maxOutputResponse` is not capped by MaxTransactSize the way `transactOutputLength` caps QUERY_INFO: Samba with
    /// `smb2 max trans = 32768` answers a 64 KiB FSCTL_QUERY_ALLOCATED_RANGES (measured 2026-12-05; the DFS referral and the
    /// srvsvc pipe transceive at that limit are not measured), and a smaller cap
    /// makes long answers fail: BUFFER_OVERFLOW, which `dfsReferral` does not accept, or Samba's BUFFER_TOO_SMALL, which
    /// `queryAllocatedRanges` answers with more requests (issue 176). Revisit when a server that refuses it is measured (MS-SMB2 3.3.5.15 lets the server refuse; issue 179).
    func ioctl(
        treeId: UInt32,
        fileId: [UInt8],
        ctlCode: UInt32,
        input: [UInt8],
        maxOutputResponse: UInt32,
        allowedStatuses: Set<UInt32>
    ) async throws -> SMB2IoctlResponse {
        let packet = try SMB2Ioctl.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            ctlCode: ctlCode,
            input: input,
            maxOutputResponse: maxOutputResponse
        )
        debugDump("IOCTL request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "IOCTL response")
        return try SMB2Ioctl.decodeResponseWithStatus(response, allowedStatuses: allowedStatuses.union([SMB2Status.success]))
    }

    func writeChunk(
        treeId: UInt32,
        fileId: [UInt8],
        offset: UInt64,
        data: [UInt8],
        onProgress: (@Sendable (Int) -> Void)? = nil
    ) async throws {
        var cursor = 0
        while let range = try SMBChunkedTransfer.nextWriteRange(cursor: cursor, dataCount: data.count, chunkSize: negotiatedWriteChunkSize()) {
            try Task.checkCancellation()
            guard let generation = readerLifecycle.activeGeneration else {
                throw wireFailure ?? SMBTransportError.connectionClosed
            }
            let treeIdentity = try validateTransferFileAdmission(command: SMB2Commands.write, treeId: treeId, fileId: fileId)
            let maximumLength = range.count
            let requestIdentity = try requireRequestIdentity(generation: generation)
            let reservation = try await reserveVariableCredit(
                maximumPayloadLength: UInt32(maximumLength),
                command: SMB2Commands.write,
                generation: generation,
                treeIdentity: treeIdentity,
                requestIdentity: requestIdentity
            )
            let payloadLength = min(maximumLength, Int(clamping: reservation.payloadLimit))
            let requestData = Array(data[cursor..<(cursor + payloadLength)])
            let nextOffset = offset.addingReportingOverflow(UInt64(cursor))
            guard !nextOffset.overflow else {
                await refundUnclaimedCredit(reservation)
                throw SMBCodecError.invalidValue("SMB write offset overflow")
            }
            do {
                let packet = try SMB2Write.encodeRequest(
                    messageId: nextMessageId(charge: reservation.charge),
                    sessionId: sessionId,
                    treeId: treeId,
                    fileId: fileId,
                    offset: nextOffset.partialValue,
                    data: requestData
                )
                debugDump("WRITE request", packet)
                let perfCreditsBefore = SMBPerfLog.isEnabled ? await creditWindow.balance : 0
                let perfStart = ContinuousClock.now
                let response = try await signedWireTransaction(
                    packet: packet,
                    responseLabel: "WRITE response",
                    creditReservation: reservation,
                    requestIdentity: requestIdentity
                )
                let count = try SMB2Write.decodeResponseCount(response)
                SMBPerfLog.line(
                    "write req=\(requestData.count) got=\(count) " +
                        "wire=\(SMBPerfLog.milliseconds(ContinuousClock.now - perfStart))ms credits=\(perfCreditsBefore)"
                )
                guard count == requestData.count else {
                    throw SMBCodecError.invalidValue("short SMB write: expected \(requestData.count) bytes, got \(count)")
                }
                cursor += Int(count)
                await invokeSyncUserCallback(label: "writeChunk.onProgress", callback: onProgress, with: cursor)
            } catch {
                await refundUnclaimedCredit(reservation)
                throw error
            }
        }
    }

    // The SMB session knows where a DCE/RPC response ends (`DCERPC.validateResponseFragments`): the named pipe read has no
    // other end marker. Moving the fragment loop next to the RPC callers is left until a third RPC is added (counted by the
    // high-level methods, now `listShares` and `lookupSIDs`), when the pipe steps would be shared anyway (issues 146, 151).
    func pipeTransceive(treeId: UInt32, fileId: [UInt8], input: [UInt8], maxOutputResponse: UInt32 = 65_536) async throws -> [UInt8] {
        // The response fragments are matched to this call id; an input without a DCE/RPC header is a caller bug, not
        // a reason to skip the check (issue 195 記録 8).
        let expectedCallId = try DCERPC.callId(input)
        let packet = try SMB2Ioctl.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            ctlCode: SMB2Ioctl.fsctlPipeTransceive,
            input: input,
            maxOutputResponse: maxOutputResponse
        )
        debugDump("IOCTL FSCTL_PIPE_TRANSCEIVE request", packet)
        let response = try await signedWireTransaction(
            packet: packet,
            responseLabel: "IOCTL FSCTL_PIPE_TRANSCEIVE response"
        )
        let decoded = try SMB2Ioctl.decodeResponseWithStatus(
            response,
            allowedStatuses: [SMB2Status.success, SMB2Status.bufferOverflow]
        )
        guard decoded.status == SMB2Status.success || decoded.status == SMB2Status.bufferOverflow else {
            throw SMBErrorMapper.map(status: decoded.status, operation: "IOCTL")
        }
        var output = decoded.output
        var fragmentCount = 1
        while !(try DCERPC.validateResponseFragments(output, expectedCallId: expectedCallId)) {
            try Task.checkCancellation()
            let chunk = try await readNamedPipeChunk(
                treeId: treeId,
                fileId: fileId,
                length: UInt64(negotiatedReadChunkSize())
            )
            guard !chunk.isEmpty else {
                throw SMBCodecError.invalidValue("short DCE/RPC pipe response")
            }
            fragmentCount += 1
            guard fragmentCount <= 256, output.count + chunk.count <= 16 * 1024 * 1024 else {
                throw SMBCodecError.invalidValue("DCE/RPC pipe response exceeds size limit")
            }
            output.append(contentsOf: chunk)
        }
        return output
    }

    func lock(treeId: UInt32, fileId: [UInt8], elements: [SMB2LockElement]) async throws {
        let packet = try SMB2Lock.encodeRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            elements: elements
        )
        debugDump("LOCK request", packet)
        let waitsForConflictingLock = elements.contains { element in
            (element.flags & SMB2LockElement.unlock) == 0 &&
                (element.flags & SMB2LockElement.failImmediately) == 0
        }
        let timeoutPolicy: SMBRequestTimeoutPolicy = waitsForConflictingLock
            ? .excluded(.blockingLock)
            : .eligible
        let response = try await signedWireTransaction(
            packet: packet,
            responseLabel: "LOCK response",
            requestTimeoutPolicy: timeoutPolicy
        )
        try SMB2Lock.decodeResponse(response)
    }

    /// The UNLOCK after a lock's body threw. A failure does not replace the body's error, and the CLOSE that follows
    /// releases the range anyway; it is a warning because the range stays locked until that CLOSE gets through.
    func bestEffortUnlock(treeId: UInt32, fileId: [UInt8], offset: UInt64, length: UInt64) async {
        let wireWasLive = isWireLive
        if let error = await unlockFailure(treeId: treeId, fileId: fileId, offset: offset, length: length) {
            warnRequestFailure(.unlockFailed, "file=\(Self.fileIdPrefix(fileId))", error: error, wireWasLive: wireWasLive)
        }
    }

    /// The UNLOCK after a lock's body returned. Its failure is the result: the UNLOCK goes to the open the lock was taken
    /// on, so it fails when the server dropped that open and its locks during the body (a TREE_DISCONNECT or LOGOFF from
    /// a `close()`, or a lost connection), and the caller must not read the body as having run under the lock (issue
    /// 209). A cancelled UNLOCK does not tell whether the lock held either, so the cancellation is the result.
    func unlockAfterLockedBody(treeId: UInt32, fileId: [UInt8], offset: UInt64, length: UInt64) async -> Error? {
        guard let error = await unlockFailure(treeId: treeId, fileId: fileId, offset: offset, length: length) else { return nil }
        if error is CancellationError { return error }
        return SMBError.cleanupFailed(resource: .file(treeId: treeId, fileId: fileId), underlying: "UNLOCK: " + smbReadableDescription(of: error))
    }

    private func unlockFailure(treeId: UInt32, fileId: [UInt8], offset: UInt64, length: UInt64) async -> Error? {
        do {
            try await lock(treeId: treeId, fileId: fileId, elements: [.unlock(offset: offset, length: length)])
            return nil
        } catch {
            return error
        }
    }

    func flush(treeId: UInt32, fileId: [UInt8]) async throws {
        let packet = try SMB2Flush.encodeRequest(messageId: nextMessageId(), sessionId: sessionId, treeId: treeId, fileId: fileId)
        debugDump("FLUSH request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "FLUSH response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "FLUSH")
    }

    func rename(treeId: UInt32, fileId: [UInt8], newPath: String, replaceIfExists: Bool) async throws {
        let packet = try SMB2SetInfo.encodeRenameRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            newPath: newPath,
            replaceIfExists: replaceIfExists
        )
        debugDump("SET_INFO rename request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "SET_INFO rename response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "SET_INFO rename")
    }

    func setDeletePending(treeId: UInt32, fileId: [UInt8]) async throws {
        let packet = try SMB2SetInfo.encodeDeletePendingRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId
        )
        debugDump("SET_INFO disposition request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "SET_INFO disposition response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "SET_INFO disposition")
    }

    func setBasicInfo(treeId: UInt32, fileId: [UInt8], update: SMBFileMetadataUpdate) async throws {
        let packet = try SMB2SetInfo.encodeBasicInfoRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            update: update
        )
        debugDump("SET_INFO basic request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "SET_INFO basic response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "SET_INFO basic")
    }

    func setSecurityInfo(
        treeId: UInt32,
        fileId: [UInt8],
        ownerSID: String?,
        groupSID: String?,
        dacl: [SMBAccessControlEntry]?,
        force: Bool
    ) async throws {
        let packet = try SMB2SetInfo.encodeSecurityDescriptorRequest(
            messageId: nextMessageId(),
            sessionId: sessionId,
            treeId: treeId,
            fileId: fileId,
            ownerSID: ownerSID,
            groupSID: groupSID,
            dacl: dacl,
            force: force
        )
        debugDump("SET_INFO security request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "SET_INFO security response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "SET_INFO security")
    }

    func close(treeId: UInt32, fileId: [UInt8]) async throws {
        let packet = try SMB2Close.encodeRequest(messageId: nextMessageId(), sessionId: sessionId, treeId: treeId, fileId: fileId)
        debugDump("CLOSE request", packet)
        let response = try await signedWireTransaction(
            packet: packet,
            responseLabel: "CLOSE response",
            cleanupFileId: fileId
        )
        let header = try SMB2Header.decode(response)
        if SMBPerfLog.effectiveIsEnabled {
            SMBPerfLog.line("[wire] close_status session=\(diagnosticSessionId) file=\(Self.fileIdPrefix(fileId)) status=0x\(String(format: "%08x", header.status))")
        }
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "CLOSE")
    }

    func closeCreatedHandle(treeId: UInt32, fileId: [UInt8]) async throws {
        try await close(treeId: treeId, fileId: fileId)
    }

    /// Cleanup path: do not inherit caller cancellation while trying to release a handle.
    func bestEffortClose(treeId: UInt32, fileId: [UInt8]) async {
        let wireWasLive = isWireLive
        let task = Task.detached(executorPreference: sessionExecutor) { [self] in
            sessionExecutor.recordExecutionContextForTesting(.cleanupCloseTask)
            let started = SMBPerfLog.effectiveIsEnabled ? ContinuousClock.now : nil
            do {
                try await self.close(treeId: treeId, fileId: fileId)
            } catch {
                warnRequestFailure(.cleanupCloseFailed, "file=\(Self.fileIdPrefix(fileId))", error: error, wireWasLive: wireWasLive)
                if let started {
                    let elapsed = SMBPerfLog.milliseconds(ContinuousClock.now - started)
                    let timedOut = error is SMBTransportError && (error as? SMBTransportError) == .timedOut
                    SMBPerfLog.line("[wire] cleanup_close_failed session=\(diagnosticSessionId) file=\(Self.fileIdPrefix(fileId)) elapsed_ms=\(elapsed) error=\(Self.diagnosticError(error)) timeout=\(timedOut)")
                }
            }
        }
        await task.value
    }

    /// Cleanup path for a failed upload (issue 192): like ``bestEffortClose(treeId:fileId:)``, the caller's cancellation must
    /// not stop it. A detached task does not inherit the caller's operation deadline, and the cleanup's QUERY_INFO, CREATE and
    /// SET_INFO carry no cleanup deadline of their own (only CLOSE does). At `cleanupTimeout` the chain is cancelled, so it
    /// sends nothing more but its CLOSEs, and this returns `SMBTransportError.timedOut` once the chain has ended. A request
    /// already sent keeps the chain until its final response or its `wireDrainGrace`, which ends the connection.
    ///
    /// Waits for that request instead of returning at `cleanupTimeout`: a SET_INFO delete-pending answered late would
    /// otherwise delete the file that the caller's retry has opened again by then (FILE_OVERWRITE_IF keeps the same file).
    /// Not ``SMBOperationDeadline/run(timeout:operation:)``: its deadline goes into each request's record, and a request
    /// cancelled past that deadline ends the connection at once instead of waiting `wireDrainGrace` for its final response.
    func runDetachedCleanup(_ body: @escaping @Sendable (SMBSession) async -> Void) async -> Error? {
        let timeout = cleanupTimeout
        let sleeper = cleanupTimeoutSleeper
        let task = Task.detached(executorPreference: sessionExecutor) { [self] () -> Error? in
            // Leaving the group waits for the cancelled chain.
            await withTaskGroup(of: Error?.self) { group in
                group.addTask {
                    await body(self)
                    return nil
                }
                group.addTask {
                    do {
                        try await sleeper(timeout)
                        return SMBTransportError.timedOut
                    } catch {
                        return error
                    }
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
        }
        return await task.value
    }

    /// A failed upload's cleanup did not end as planned. With `leftBehind`, a temporary file or a partly written destination
    /// may remain on the server. Goes to the caller's warning handler and to both diagnostic logs.
    /// The file is named by its FileId prefix and a temporary file by its `.smbee-<UUID>.tmp` name, never by its path:
    /// no other diagnostic line logs a remote path, and the perf log is what gets attached to bug reports.
    func noteUploadCleanup(step: String, fileId: [UInt8], temporaryPath: String?, error: Error?, leftBehind: Bool = true) {
        let reason: SMBWarningReason = leftBehind ? .uploadCleanupIncomplete : .uploadCleanupUnexpected
        var line = "[upload] \(leftBehind ? "cleanup_incomplete" : "cleanup_unexpected") session=\(diagnosticSessionId)"
        line += " step=\(step) file=\(Self.fileIdPrefix(fileId))"
        if let temporaryPath, let name = SMBPathSeparator.split(temporaryPath, kind: .backslash).last {
            line += " temporary=\(name)"
        }
        line += " error=\(error.map { Self.diagnosticError($0) } ?? "none")"
        // Not `warn`: the `[upload]` line already goes to the debug and perf logs.
        warningHandler?(SMBWarning(reason: reason.rawValue, message: line))
        debugLine(line)
        if SMBPerfLog.effectiveIsEnabled {
            SMBPerfLog.line(line)
        }
    }

    func treeDisconnect(treeId: UInt32) async throws {
        let packet = try SMB2TreeDisconnect.encodeRequest(messageId: nextMessageId(), sessionId: sessionId, treeId: treeId)
        debugDump("TREE_DISCONNECT request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "TREE_DISCONNECT response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "TREE_DISCONNECT")
    }

    /// Only tests reach this: production retires a tree through `SMBClientTreeSession.closeReporting` (issue 269).
    func bestEffortTreeDisconnectForTesting(treeId: UInt32) async -> SMBOperationCloseOutcome {
        guard let identity = retirementLedger.treeIdentityByTreeId[treeId] else {
            return .notAttempted("TREE_DISCONNECT has no published Tree incarnation")
        }
        let facadeOwner = SMBFacadeOwnerAllocator.make()
        await registerFacade(owner: facadeOwner)
        let intent = await prepareTreeCleanupIntent(identity, facadeOwner: facadeOwner)
        guard let intent else {
            await retireFacade(owner: facadeOwner)
            return .notAttempted("TREE_DISCONNECT Tree is unavailable")
        }
        let disposition = await closeFacade(owner: facadeOwner) {
            await self.performTreeCleanup(intent, identity: identity)
        }
        switch disposition {
        case .startedOnly: return .startedOnly
        case .joined(let outcome):
            await retireFacade(owner: facadeOwner)
            return outcome
        }
    }

    func prepareTreeCleanupIntent(
        _ identity: SMBTreeIdentity,
        facadeOwner: SMBFacadeOwner
    ) async -> SMBTreeCleanupIntent? {
        guard retirementLedger.treeIdentityByTreeId[identity.treeId] == identity,
              isGenerationActive(identity.generation) else {
            return nil
        }
        if let existing = treeCleanupIntents[identity] { return existing }
        if treeCleanupIntentPreparationWaiters[identity] != nil {
            return await withCheckedContinuation { continuation in
                treeCleanupIntentPreparationWaiters[identity, default: []].append(continuation)
            }
        }
        guard retirementLedger.treeLifecycle[identity] == nil else { return nil }

        guard let owner = makeRequestIdentity(generation: identity.generation) else { return nil }
        let deadlines = SMBCleanupDeadlines(
            intentAt: sessionTime.now(),
            softBudget: cleanupTimeout,
            requestTimeout: requestTimeout
        )
        guard retirementLedger.cleanupAttemptCount < Self.maxCleanupAttempts else {
            closeTransportAtCleanupLedgerLimit()
            return nil
        }
        retirementLedger.beginTreeCleanup(identity, owner: owner)
        treeCleanupIntentPreparationWaiters[identity] = []
        if let hook = treeCleanupQuarantineBegunHookForTesting { await hook(identity) }

        let refusal = SMBError.treeUnavailable(treeId: identity.treeId, operation: "TREE_DISCONNECT")
        let refusalTime = sessionTime.now()
        var shouldStartTransferRetirementPump = false
        var treeTransferPreparationRetirementIDs = Set<SMBRequestIdentity>()
        let transferRecords = Array(activePostAuthRequestRecords.values.filter {
            $0.treeIdentity == identity && $0.cleanupTreeIdentity == nil && $0.transferOwner != nil
        })
        for record in transferRecords {
            let operation = transferOperationName(for: record.command)
            let callerError = SMBError.treeUnavailable(treeId: identity.treeId, operation: operation)
            let admissionRefusal = SMBTransferAdmissionRefusal(
                scope: .tree(identity),
                operation: operation,
                callerError: callerError
            )
            let transitionResult: SMBTransferRequestTransitionResult
            if let ticket = record.transferOwner?.ticket {
                transitionResult = transitionTransferRequest(
                    ticket.transferIdentifier,
                    .admissionRefusal(ticket, admissionRefusal, at: refusalTime)
                )
            } else {
                if record.transferOwner?.reservationPending == true {
                    treeTransferPreparationRetirementIDs.insert(record.identity)
                }
                transitionResult = transitionTransferRequest(
                    record.transferOwner?.handle.key.transferIdentifier ?? 0,
                    .admissionRefusalPreparation(record.identity, admissionRefusal, at: refusalTime)
                )
            }
            if case .retirementDecision(_, let startPump) = transitionResult {
                shouldStartTransferRetirementPump = shouldStartTransferRetirementPump || startPump
            }
        }
        if shouldStartTransferRetirementPump { startTransferRetirementEffectPumpIfNeeded() }
        for state in readTransfers.values where state.treeIdentity == identity {
            scheduleReadTransferDrainTimer(state)
            signalReadTransfer(state)
        }
        for state in writeTransfers.values where state.treeIdentity == identity {
            scheduleWriteTransferDrainTimer(state)
            signalWriteTransfer(state)
        }

        let committedRequestIdentities = pendingResponses.values.compactMap { pending -> SMBRequestIdentity? in
            guard let record = activePostAuthRequestRecords[pending.requestIdentity],
                  record.treeIdentity == identity,
                  pending.expectedTreeId == identity.treeId,
                  pending.cleanupTreeIdentity == nil else { return nil }
            return pending.requestIdentity
        }
        for requestIdentity in committedRequestIdentities {
            await beginTreeRequestBarrier(
                requestIdentity,
                tree: identity,
                owner: facadeOwner,
                kind: .wire,
                requiresPendingResponse: true
            )
        }
        let uncommittedRequestIdentities = activePostAuthRequestRecords.values.compactMap { record -> SMBRequestIdentity? in
            guard record.treeIdentity == identity,
                  record.cleanupTreeIdentity == nil else { return nil }
            return record.holdsTreeWork ? record.identity : nil
        }
        for requestIdentity in uncommittedRequestIdentities {
            await beginTreeRequestBarrier(
                requestIdentity,
                tree: identity,
                owner: facadeOwner,
                kind: .retirement,
                requiresPendingResponse: false
            )
        }
        let creditPreparationIdentities = treeCreditPreparations.compactMap { requestIdentity, preparation in
            preparation.treeIdentity == identity ? requestIdentity : nil
        }
        for requestIdentity in creditPreparationIdentities {
            await beginTreeRequestBarrier(
                requestIdentity,
                tree: identity,
                owner: facadeOwner,
                kind: .retirement,
                requiresPendingResponse: false
            )
        }

        let timeoutIdentity = UUID()
        let delay = max(.zero, sessionTime.now().duration(to: deadlines.softAt))
        let sleeper = cleanupTimeoutSleeper
        let executor = sessionExecutor
        let timeoutTask = Task.detached(executorPreference: executor) { [weak self] in
            do { try await sleeper(delay) } catch { return }
            await self?.cleanupIntentSoftDeadlineDidFire(
                identity: owner,
                timerIdentity: timeoutIdentity,
                deadlines: deadlines
            )
        }
        var intent = SMBTreeCleanupIntent(
            owner: owner,
            facadeOwner: facadeOwner,
            deadlines: deadlines,
            timeoutIdentity: timeoutIdentity,
            timeoutTask: timeoutTask
        )
        treeCleanupIntents[identity] = intent

        var selected = Set<SMBRequestIdentity>()
        var retiredByTreePreparation = Set<SMBRequestIdentity>()
        var refunds: [UInt16] = []
        var lateGrantRefunds: [UInt16] = []
        var transferLateGrantRefunds: [(identity: SMBRequestIdentity, charge: UInt16)] = []
        for (requestIdentity, preparation) in treeCreditPreparations where preparation.treeIdentity == identity {
            selected.insert(requestIdentity)
            if let charge = preparation.cancellationToken.cancel() {
                if activePostAuthRequestRecords[requestIdentity]?.transferOwner != nil {
                    transferLateGrantRefunds.append((requestIdentity, charge))
                } else {
                    lateGrantRefunds.append(charge)
                }
            }
        }
        var retained: [SMBQueuedPostAuthRequest] = []
        retained.reserveCapacity(queuedPostAuthRequests.count)
        for item in queuedPostAuthRequests {
            guard item.treeIdentity == identity,
                  item.cleanupTreeIdentity == nil,
                  let record = activePostAuthRequestRecords[item.identity],
                  case .notStarted = record.send else {
                retained.append(item)
                continue
            }
            selected.insert(item.identity)
            retiredByTreePreparation.insert(item.identity)
            if let token = item.creditCancellationToken, let charge = token.cancel() { lateGrantRefunds.append(charge) }
            refunds.append(item.reservedCharge)
            if let cleanupKey = item.cleanupKey {
                transitionCleanupLedger(cleanupKey, owner: item.identity, .retireUnsentForDeadline)
            }
            updateActivePostAuthRecord(item.identity) {
                $0.caller = .localRefusal
                $0.send = .neverSubmitted
                $0.queuedRequestOwned = false
                $0.cleanupTimeoutTask?.cancel()
                $0.cleanupTimeoutTask = nil
                $0.cleanupTimeoutIdentity = nil
            }
            failQueuedPostAuthRequest(item, error: refusal)
        }
        queuedPostAuthRequests = retained
        for record in activePostAuthRequestRecords.values where record.treeIdentity == identity
            && record.cleanupTreeIdentity == nil {
            if record.transferOwner != nil { continue }
            if case .notStarted = record.send {
                selected.insert(record.identity)
                if let token = record.creditCancellationToken, let charge = token.cancel() {
                    lateGrantRefunds.append(charge)
                }
                record.caller = .localRefusal
                record.send = .neverSubmitted
                record.cleanupTimeoutTask?.cancel()
                record.cleanupTimeoutTask = nil
                record.cleanupTimeoutIdentity = nil
                if let cleanupKey = record.cleanupKey {
                    transitionCleanupLedger(cleanupKey, owner: record.identity, .retireUnsentForDeadline)
                }
            }
        }
        if !selected.isEmpty {
            _ = await creditWindow.cancelWaiters(
                treeIdentity: identity,
                requestIdentities: selected,
                error: refusal
            )
        }
        for requestIdentity in treeTransferPreparationRetirementIDs {
            let matchingRefunds = transferLateGrantRefunds.filter { $0.identity == requestIdentity }
            if let record = activePostAuthRequestRecords[requestIdentity],
               let transferOwner = record.transferOwner {
                if matchingRefunds.isEmpty {
                    _ = transitionTransferRequest(
                        transferOwner.handle.key.transferIdentifier,
                        .preparationRetirementAcknowledged(requestIdentity, at: sessionTime.now())
                    )
                } else {
                    for refund in matchingRefunds {
                        transferRetirementRefundWorklist.append(
                            SMBTransferRetirementRefundWork(
                                requestIdentity: requestIdentity,
                                transferIdentifier: transferOwner.handle.key.transferIdentifier,
                                ticket: nil,
                                charge: refund.charge
                            )
                        )
                    }
                    shouldStartTransferRetirementPump = true
                }
            }
        }
        if shouldStartTransferRetirementPump {
            startTransferRetirementEffectPumpIfNeeded()
        }
        for charge in lateGrantRefunds { await refundCredit(charge: charge) }
        for charge in refunds {
            // Let tests hold Tree quarantine's queued-credit refund before it is acknowledged.
            await cleanupCreditRefundInterleavingHookForTesting?(.refundPending(charge: charge))
            await refundCredit(charge: charge)
        }
        for requestIdentity in retiredByTreePreparation {
            updateActivePostAuthRecord(requestIdentity) { $0.credit = .refunded }
            reclaimActivePostAuthRequestRecordIfEligible(requestIdentity)
        }
        await completeReadyOperationBarriers()
        intent = treeCleanupIntents[identity] ?? intent
        let preparedIntent = intent
        treeCleanupIntentPreparationWaiters.removeValue(forKey: identity)?.forEach { $0.resume(returning: preparedIntent) }
        if let hook = treeCleanupIntentPreparedHookForTesting { await hook(identity) }
        return intent
    }

    func performTreeCleanup(_ intent: SMBTreeCleanupIntent, identity: SMBTreeIdentity) async -> SMBOperationCloseOutcome {
        guard treeCleanupIntents[identity]?.owner == intent.owner else {
            return .notAttempted("TREE_DISCONNECT was not sent: another cleanup of the share took over")
        }
        if softExpiredCleanupOwners.contains(intent.owner) || sessionTime.now() >= intent.deadlines.softAt {
            let timedOut = SMBCleanupFailure(
                error: SMBTransportError.timedOut,
                diagnostic: String(describing: SMBTransportError.timedOut),
                isExpected: false
            )
            guard let timerIdentity = intent.timeoutIdentity else {
                return .failed(timedOut)
            }
            await cleanupIntentSoftDeadlineDidFire(
                identity: intent.owner,
                timerIdentity: timerIdentity,
                deadlines: intent.deadlines
            )
            return .failed(timedOut)
        }
        let wireWasLive = isWireLive
        do {
            let packet = try SMB2TreeDisconnect.encodeRequest(
                messageId: nextMessageId(),
                sessionId: sessionId,
                treeId: identity.treeId
            )
            debugDump("TREE_DISCONNECT request", packet)
            let response = try await signedWireTransaction(
                packet: packet,
                responseLabel: "TREE_DISCONNECT response",
                cleanupTreeIdentity: identity,
                cleanupDeadlines: intent.deadlines,
                requestIdentity: intent.owner
            )
            let header = try SMB2Header.decode(response)
            try SMBErrorMapper.throwIfFailure(status: header.status, operation: "TREE_DISCONNECT")
            retirementLedger.resolveTreeCleanup(identity, owner: intent.owner, messageId: header.messageId, succeeded: true)
            _ = transitionCleanupLedger(nil, owner: intent.owner, .treeDisconnected(identity))
            finishTreeCleanupIntent(identity, owner: intent.owner, forgetRetired: true)
            return .success
        } catch {
            let failedAfterSoft = softExpiredCleanupOwners.contains(intent.owner)
            if !failedAfterSoft {
                retirementLedger.retireTreeCleanupUnsentForDeadline(identity, owner: intent.owner)
            }
            finishTreeCleanupIntent(identity, owner: intent.owner, forgetRetired: false)
            return .failed(SMBCleanupFailure(
                error: error,
                diagnostic: Self.diagnosticError(error),
                isExpected: !wireWasLive || error.isExpectedDuringCleanup
            ))
        }
    }

    private func finishTreeCleanupIntent(
        _ identity: SMBTreeIdentity,
        owner: SMBRequestIdentity,
        forgetRetired: Bool
    ) {
        guard let intent = treeCleanupIntents[identity], intent.owner == owner else { return }
        intent.timeoutTask?.cancel()
        treeCleanupIntents.removeValue(forKey: identity)
        if forgetRetired {
            _ = retirementLedger.transitionTreeLifecycle(identity, owner: owner, event: .forgetRetired)
        }
        softExpiredCleanupOwners.remove(owner)
    }

    func logoff() async throws {
        let packet = try SMB2Logoff.encodeRequest(messageId: nextMessageId(), sessionId: sessionId)
        debugDump("LOGOFF request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "LOGOFF response")
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "LOGOFF")
    }

    func echo() async throws {
        let packet = try SMB2Echo.encodeRequest(messageId: nextMessageId(), sessionId: sessionId)
        debugDump("ECHO request", packet)
        let response = try await signedWireTransaction(packet: packet, responseLabel: "ECHO response")
        try SMB2Echo.decodeResponse(response)
    }

    private func sendCancelWithoutGate(target: SMB2Cancel.Target, generation: UInt64) async throws -> Bool {
        guard isGenerationActive(generation) else { return false }
        let packet = try SMB2Cancel.encodeRequest(target: target, sessionId: sessionId)
        debugDump("CANCEL request", packet)
        try await sendSigned(packet, generation: generation)
        return true
    }

    private func handleCancelSendFailure(_ error: Error, generation: UInt64) {
        guard isGenerationActive(generation) else { return }
        failWire(error: error)
        beginSessionFaultTerminalization(cause: "cancel_send_failure", error: error)
        debugLine("CANCEL request failed: \(error)")
    }

    nonisolated private func startCallerCancellation(
        messageId: UInt64,
        identity: SMBRequestIdentity,
        generation: UInt64
    ) {
        if messageId == Self.postAuthMessageIdPlaceholder {
            Task(executorPreference: sessionExecutor) { [weak self] in
                self?.sessionExecutor.recordExecutionContextForTesting(.cancellationTask)
                await self?.scheduleCancel(identity: identity, generation: generation)
            }
        } else {
            Task(executorPreference: sessionExecutor) { [weak self] in
                self?.sessionExecutor.recordExecutionContextForTesting(.cancellationTask)
                await self?.scheduleCancel(messageId: messageId, generation: generation, wait: false)
            }
        }
    }

    private func scheduleCancel(identity: SMBRequestIdentity, generation: UInt64) async {
        sessionExecutor.recordExecutionContextForTesting(.cancellationTask)
        guard isGenerationActive(generation), identity.generation == generation else { return }
        await cancelPostAuthRequest(identity: identity)
    }

    private func scheduleCancel(messageId: UInt64, generation: UInt64, wait: Bool) async {
        guard isGenerationActive(generation) else { return }
        let operationID = UUID()
        let executor = sessionExecutor
        let task = Task(executorPreference: executor) { [weak self] in
            executor.recordExecutionContextForTesting(.cancellationTask)
            guard let self else { return }
            await self.performScheduledCancel(
                operationID: operationID,
                messageId: messageId,
                generation: generation
            )
        }
        activeCancelTasks[operationID] = task
        if wait { await task.value }
    }

    private func performScheduledCancel(operationID: UUID, messageId: UInt64, generation: UInt64) async {
        if let target = cancelInFlightRequest(messageId: messageId, generation: generation),
           isGenerationActive(generation) {
            do {
                _ = try await sendCancelWithoutGate(target: target, generation: generation)
            } catch {
                handleCancelSendFailure(error, generation: generation)
            }
        }
        activeCancelTasks.removeValue(forKey: operationID)
    }

    func disconnect(treeId: UInt32) async {
        let timeout = cleanupTimeout
        let wireWasLive = isWireLive
        let task = Task.detached(executorPreference: sessionExecutor) { [self] in
            sessionExecutor.recordExecutionContextForTesting(.cleanupDisconnectTask)
            var diagnosticError: Error?
            do {
                try await SMBOperationDeadline.run(timeout: timeout, sleeper: cleanupTimeoutSleeper) {
                    try await self.treeDisconnect(treeId: treeId)
                }
                try await SMBOperationDeadline.run(timeout: timeout, sleeper: cleanupTimeoutSleeper) {
                    try await self.logoff()
                }
            } catch {
                diagnosticError = error
                warnRequestFailure(.disconnectFailed, error: error, wireWasLive: wireWasLive)
                // A graceful cleanup response is missing or invalid. The connection is now
                // suspect; closing it is the only bounded way to release server-side state.
            }
            await self.closeTransportAndWait(cause: "disconnect", diagnosticError: diagnosticError)
        }
        await task.value
    }

    /// Every terminal transition also schedules the terminal join. A synchronous close used
    /// to end the session without it (cleanup ledger limit, send failure, validate-negotiate
    /// failure, ...), leaving records whose wire-drain timers were cancelled but never
    /// normalized; a caller waiting for such a record's reclaim never resumed.
    func closeTransport(cause: String = "unspecified", diagnosticError: Error? = nil) {
        guard terminateTransportWithoutJoin(cause: cause, diagnosticError: diagnosticError) else { return }
        scheduleTerminalJoin(cause: cause, diagnosticError: diagnosticError)
    }

    /// The operations that end here see only `connectionClosed`, so the warning is the one place the cause shows.
    private func closeTransportAtCleanupLedgerLimit() {
        let error = SMBCodecError.invalidValue("SMB cleanup ledger limit exceeded")
        warn(.cleanupLedgerLimit, "unresolved_closes=\(retirementLedger.cleanupAttemptCount)", error: error)
        wireEndReported = true
        closeTransport(cause: "cleanup_ledger_limit", diagnosticError: error)
    }

    private func scheduleTerminalJoin(
        cause: String,
        diagnosticError: Error?,
        afterJoin: (@Sendable () async -> Void)? = nil
    ) {
        Task(executorPreference: sessionExecutor) { [self] in
            sessionExecutor.recordExecutionContextForTesting(.terminalizerTask)
            await closeTransportAndWait(cause: cause, diagnosticError: diagnosticError)
            await afterJoin?()
        }
    }

    /// Makes the lifecycle terminal synchronously. Callers either join themselves
    /// (`closeTransportAndWait`, the drain terminalizers) or go through `closeTransport`.
    /// `onFault`: the session ends the wire on a fault it found itself (a request timeout, a send failure, a drain
    /// deadline), not because a caller asked (`close()`, a failed connect or operation, a reconnect), so the operations
    /// that wait on the wire learn of the fault only through what this close gives them.
    @discardableResult
    private func terminateTransportWithoutJoin(cause: String, diagnosticError: Error?, onFault: Bool = false) -> Bool {
        guard !readerLifecycle.isTerminal else { return false }
        // Read before the `failWire` below records `connectionClosed`: with no earlier fault the waiters get that,
        // not the cause.
        let waitersGetTheCause = wireFailure != nil
        if SMBPerfLog.effectiveIsEnabled {
            let diagnostic = diagnosticError.map(Self.diagnosticError) ?? "none"
            SMBPerfLog.line("[wire] close_transport session=\(diagnosticSessionId) cause=\(cause) error=\(diagnostic)")
        }
        let generation = readerLifecycle.activeGeneration ?? Self.initialWireGeneration
        if let readerHandle {
            readerLifecycle = .stopping(generation: generation, handle: readerHandle, reason: cause)
        } else {
            readerLifecycle = .stopped(generation: generation)
        }
        let tasks = Array(activeSendTasks.values) + Array(activeCancelTasks.values)
        for task in tasks { task.cancel() }
        for task in readerTasks.values { task.cancel() }
        transport.close()
        // The waiters get `connectionClosed` here, not `diagnosticError` (issue 188): a `timedOut` would read as the
        // waiter's own request running out of time, and an `invalidValue` or a `CancellationError` would stop a watch's
        // reconnect and smbcli's exit code 5. The cause goes to `session_closed_on_fault` below.
        failWire(error: SMBTransportError.connectionClosed, recordFirstFault: false)
        let terminalError = wireFailure ?? SMBTransportError.connectionClosed
        markReadTransfersTerminalClose(terminalError)
        markWriteTransfersTerminalClose(terminalError)
        transitionCleanupLedger(nil, .terminal)
        if onFault, !waitersGetTheCause, let diagnosticError {
            reportFaultClose(cause: cause, error: diagnosticError)
        }
        return true
    }

    private func reportFaultClose(cause: String, error: Error) {
        // Nothing to add for `connectionClosed` / `socketFailure`, which say what the waiters' `connectionClosed` says,
        // or for a cancellation, which its caller already knows (a Ctrl-C would otherwise end in a warning). A reset that
        // a custom transport reports as something else is reported.
        guard !error.isExpectedDuringCleanup else { return }
        wireEndReported = true
        warn(.sessionClosedOnFault, "cause=\(cause)", error: error)
    }

    /// Explicit teardown observes the owned reader, send operations, CANCEL operations and
    /// credit drain. Fault paths remain synchronous so a reader never joins its own Task.
    func closeTransportAndWait(cause: String = "unspecified", diagnosticError: Error? = nil, onFault: Bool = false) async {
        sessionExecutor.recordExecutionContextForTesting(.closeJoin)
        terminateTransportWithoutJoin(cause: cause, diagnosticError: diagnosticError, onFault: onFault)
        let requestTimerTasks = Array(activePostAuthRequestRecords.values).flatMap { record in
            [record.cleanupTimeoutTask, record.wireDrainTask].compactMap { $0 }
        }
        for task in requestTimerTasks { task.cancel() }
        for task in requestTimerTasks { await task.value }
        // closeTransport made the lifecycle terminal before this snapshot, so no reader
        // can be added after it. Keep overlapping old/new readers in the same join set.
        let readers = Array(readerTasks)
        readerTaskJoinSnapshotHookForTesting?(readers.count)
        let joinWillAwait = readerTaskJoinWillAwaitHookForTesting
        await waitForConnectCompletion()
        let sendTasks = Array(activeSendTasks.values)
        let cancelTasks = Array(activeCancelTasks.values)
        for task in sendTasks { await task.value }
        for task in cancelTasks { await task.value }
        for (handle, reader) in readers {
            joinWillAwait?(handle)
            await reader.value
        }
        await creditFailureTask?.value
        while true {
            startTransferRetirementEffectPumpIfNeeded()
            guard let retirementPump = transferRetirementEffectPumpTask else {
                if transferRetirementRefundWorklist.isEmpty { break }
                continue
            }
            await retirementPump.value
        }
        markReadTransfersTerminalJoinComplete()
        markWriteTransfersTerminalJoinComplete()
        for identity in Array(operationBarrierByRequest.keys) {
            completeOperationBarrierIfWireWorkIsComplete(
                for: identity,
                progress: .terminalJoinCompleted
            )
        }
        for record in Array(activePostAuthRequestRecords.values) where record.transferOwner == nil {
            normalizeActiveRequestRecordAtTerminalJoin(record)
            completeOperationBarrierIfWireWorkIsComplete(
                for: record.identity,
                progress: .terminalJoinCompleted
            )
            reclaimActivePostAuthRequestRecordIfEligible(record.identity)
        }
        await completeReadyOperationBarriers()
        terminalJoinCompletedHookForTesting?()
    }

    private func finishConnectAttempt() {
        connectInFlight = false
        let waiters = connectCompletionWaiters
        connectCompletionWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func waitForConnectCompletion() async {
        guard connectInFlight else { return }
        await withCheckedContinuation { continuation in
            if connectInFlight {
                connectCompletionWaiters.append(continuation)
            } else {
                continuation.resume()
            }
        }
    }

    // Internal-only seams keep deterministic diagnostics tests independent of the process
    // environment. They are not used by production code paths.
    func failWireForTesting(error: Error) {
        failWire(error: error)
    }

    func executionContextForTesting() -> SMBSessionExecutorObservation {
        preconditionIsolated()
        return sessionExecutor.executionContextForTesting(.sessionActor)
    }

    func beginWireDrainTerminalizationForTesting() {
        beginWireDrainTerminalization(
            timerIdentity: nil,
            cause: "test_wire_drain_terminalization",
            error: SMBTransportError.timedOut
        )
    }

    func failPendingResponseForTesting(messageId: UInt64, error: Error = CancellationError()) {
        failPendingResponse(messageId: messageId, error: error)
    }

    func sendDidSucceedForTesting(messageId: UInt64, generation: UInt64? = nil) async {
        await sendDidSucceed(messageId: messageId, generation: generation ?? Self.initialWireGeneration)
    }

    /// Runs full-send completions without a suspension between ordinary requests so tests
    /// can exercise the actor-turn ordering at the reader bootstrap boundary.
    func sendDidSucceedInOrderForTesting(_ messageIds: [UInt64], generation: UInt64? = nil) async -> Int {
        let generation = generation ?? Self.initialWireGeneration
        for messageId in messageIds {
            guard let target = reconcileSuccessfulSend(messageId: messageId, generation: generation) else { continue }
            do {
                _ = try await sendCancelWithoutGate(target: target, generation: generation)
            } catch {
                handleCancelSendFailure(error, generation: generation)
                break
            }
        }
        return readerTasks.count
    }

    func readerHandleForTesting() -> UUID? {
        readerHandle
    }

    func readerTaskForTesting(handle: UUID) -> Task<Void, Never>? {
        readerTasks[handle]
    }

    func readerTaskCountForTesting() -> Int {
        readerTasks.count
    }

    func waitForActiveSendTasksForTesting() async {
        let tasks = Array(activeSendTasks.values)
        for task in tasks { await task.value }
    }

    func setReaderTaskExitHookForTesting(_ hook: (@Sendable (UUID) async -> Void)?) {
        readerTaskExitHookForTesting = hook
    }

    func setSessionDeinitHookForTesting(_ hook: (@Sendable () -> Void)?) {
        sessionDeinitHookForTesting = hook
    }

    func setReaderTaskJoinSnapshotHookForTesting(_ hook: (@Sendable (Int) -> Void)?) {
        readerTaskJoinSnapshotHookForTesting = hook
    }

    func setReaderTaskJoinWillAwaitHookForTesting(_ hook: (@Sendable (UUID) -> Void)?) {
        readerTaskJoinWillAwaitHookForTesting = hook
    }

    func setActivePostAuthRequestRecordReapedHookForTesting(_ hook: (@Sendable (UInt64) -> Void)?) {
        activePostAuthRequestRecordReapedHookForTesting = hook
    }

    func setTerminalJoinCompletedHookForTesting(_ hook: (@Sendable () -> Void)?) {
        terminalJoinCompletedHookForTesting = hook
    }

    func setReadTransferDrainTimerCancellationHookForTesting(_ hook: (@Sendable (UUID) async -> Void)?) {
#if DEBUG
        readTransferDrainTimerCancellationHookForTesting = hook
#else
        _ = hook
        preconditionFailure("setReadTransferDrainTimerCancellationHookForTesting needs a debug build: only debug builds keep the hook")
#endif
    }

    func setReadTransferDrainTimerWillJoinHookForTesting(_ hook: (@Sendable (UUID) -> Void)?) {
#if DEBUG
        readTransferDrainTimerWillJoinHookForTesting = hook
#else
        _ = hook
        preconditionFailure("setReadTransferDrainTimerWillJoinHookForTesting needs a debug build: only debug builds keep the hook")
#endif
    }

    func setTransferRequestOwnershipHookForTesting(
        _ hook: (@Sendable (SMBTransferRequestOwnershipSnapshot) -> Void)?
    ) {
        transferRequestOwnershipHookForTesting = hook
    }

    func setResponseSliceValidatedHookForTesting(_ hook: (@Sendable (Int) -> Void)?) {
        responseSliceValidatedHookForTesting = hook
    }

    func setCleanupSoftDeadlineAppliedHookForTesting(_ hook: (@Sendable () -> Void)?) {
        cleanupSoftDeadlineAppliedHookForTesting = hook
    }

    func setCleanupCreditRefundInterleavingHookForTesting(
        _ hook: (@Sendable (SMBCleanupCreditRefundInterleavingPoint) async -> Void)?
    ) {
        cleanupCreditRefundInterleavingHookForTesting = hook
    }

    func setTransferCreditGrantAcceptanceGateForTesting(
        _ hook: (@Sendable (SMBRequestIdentity, UInt16) -> Task<Void, Never>?)?
    ) {
        transferCreditGrantAcceptanceGateForTesting = hook
    }

    func setCleanupCloseCreditWaitCatchHookForTesting(_ hook: (@Sendable () -> Void)?) {
        cleanupCloseCreditWaitCatchHookForTesting = hook
    }

    func setCleanupFileCloseCatchHookForTesting(
        _ hook: (@Sendable (SMBRequestIdentity) async -> Void)?
    ) {
        cleanupFileCloseCatchHookForTesting = hook
    }

    func setCleanupTimeoutDeliveryHooksForTesting(
        onWake: (@Sendable (SMBRequestIdentity) async -> Void)?,
        onIdentityCheck: (@Sendable (Bool) -> Void)?
    ) {
        cleanupTimeoutWakeHookForTesting = onWake
        cleanupTimeoutIdentityCheckHookForTesting = onIdentityCheck
    }

    func setWriteTransferDrainTimerScheduledHookForTesting(_ hook: (@Sendable () -> Void)?) {
        writeTransferDrainTimerScheduledHookForTesting = hook
    }

    func setTreeCleanupIntentPreparedHookForTesting(_ hook: (@Sendable (SMBTreeIdentity) async -> Void)?) {
        treeCleanupIntentPreparedHookForTesting = hook
    }

    func setTreeCleanupQuarantineBegunHookForTesting(_ hook: (@Sendable (SMBTreeIdentity) async -> Void)?) {
        treeCleanupQuarantineBegunHookForTesting = hook
    }

    func treeCleanupIntentPreparationWaiterCountForTesting(_ identity: SMBTreeIdentity) -> Int {
        treeCleanupIntentPreparationWaiters[identity]?.count ?? 0
    }

    func setTransferCreditSnapshotHookForTesting(
        _ hook: (@Sendable (SMBTreeIdentity, UInt32) async -> Void)?
    ) {
        transferCreditSnapshotHookForTesting = hook
    }

    func setTransferCreditRetirementHookForTesting(
        _ hook: (@Sendable (SMBRequestIdentity) async -> Void)?
    ) {
        transferCreditRetirementHookForTesting = hook
    }

    func setCleanupFullSendBoundaryHookForTesting(_ hook: (@Sendable (UInt64) async -> Void)?) {
        cleanupFullSendBoundaryHookForTesting = hook
    }

    func setSenderPrecommitAdmissionHookForTesting(_ hook: (@Sendable (UInt16) async -> Void)?) {
        senderPrecommitAdmissionHookForTesting = hook
    }

    func setPostAuthPacketMutationHookForTesting(_ hook: (@Sendable (UInt16, [UInt8]) -> [UInt8])?) {
#if DEBUG
        postAuthPacketMutationHookForTesting = hook
#else
        _ = hook
        preconditionFailure("setPostAuthPacketMutationHookForTesting needs a debug build: only debug builds keep the hook")
#endif
    }

    func setCreditReservationAcquiredHookForTesting(_ hook: (@Sendable (UInt16) async -> Void)?) async {
        await creditWindow.setReservationAcquiredHookForTesting(hook)
    }

    func readerDidExitForTesting(generation: UInt64, handle: UUID, error: Error?) {
        readerDidExit(generation: generation, handle: handle, error: error)
    }

    func setCreditGrantAfterAwaitHookForTesting(_ hook: (@Sendable () async -> Void)?) {
        creditGrantAfterAwaitHookForTesting = hook
    }

    func setCreditRefundBeforeApplyHookForTesting(_ hook: (@Sendable () async -> Void)?) {
        creditRefundBeforeApplyHookForTesting = hook
    }

    func setFinalCreditGrantAcknowledgedHookForTesting(_ hook: (@Sendable () -> Void)?) {
        finalCreditGrantAcknowledgedHookForTesting = hook
    }

    func setCreditGrantActorHookForTesting(_ hook: (@Sendable () async -> Void)?) async {
        await creditWindow.setGrantActorHookForTesting(hook)
    }

    func installPerformanceSigningStateForTesting(key: [UInt8]) throws {
        guard postAuthActive,
              negotiateResponseResult?.dialect == SMBNegotiateConstants.dialect302,
              key.count == 16 else {
            throw SMBCodecError.invalidValue("performance signing override requires an authenticated SMB 3.0.2 session and a 16-byte key")
        }
        security.setSigningKeyForTesting(key)
        security.signingAlgorithm = .aesCMAC
        try security.prepareSigningContext()
    }

    func performanceSigningStateForTesting() -> (dialect: UInt16?, algorithm: String, key: [UInt8]?) {
        let algorithm: String
        switch security.signingAlgorithm {
        case .aesCMAC: algorithm = "AES-CMAC"
        case .aesGMAC: algorithm = "AES-GMAC"
        }
        return (negotiateResponseResult?.dialect, algorithm, security.signingKeyForTesting)
    }

    func parkPendingForTesting(
        messageId: UInt64,
        command: UInt16,
        sent: Bool = false,
        sending: Bool = false,
        responseProtectionPolicy: SMBResponseProtectionPolicy = .sessionDefault,
        onRegistered: @Sendable () -> Void = {}
    ) async throws {
        let identity = try requireRequestIdentity(generation: Self.initialWireGeneration)
        _ = try await withCheckedThrowingContinuation { continuation in
            storePendingResponse(messageId: messageId, pending: SMBPendingResponse(
                requestIdentity: identity,
                generation: Self.initialWireGeneration,
                label: "testing",
                longPoll: false,
                requestTimeoutPolicy: .eligible,
                responseProtectionPolicy: responseProtectionPolicy,
                expectedCommand: command,
                expectedSessionId: sessionId,
                expectedTreeId: 0,
                completionTarget: .transaction(continuation),
                sendTask: nil,
                timeoutTask: nil,
                timeoutIdentity: nil,
                sendPhase: sent ? .sent : (sending ? .sending : .registered),
                cancellationRequested: false,
                continuationResumed: false
            ))
            onRegistered()
            resumeSatisfiedTestingCountWaiters()
        }
    }

    func activeRequestIdentityCountForTesting() -> Int {
        activePostAuthRequestRecords.values.filter { $0.wire != .sessionTerminal }.count
            + pendingResponses.values.filter { !$0.usesSenderLoop }.count
    }

    func activePostAuthRequestRecordCountForTesting() -> Int {
        activePostAuthRequestRecords.count
    }

    func transferLifecycleCountsForTesting() -> (
        readTransfers: Int,
        writeTransfers: Int,
        pendingReadDecodes: Int,
        readTimers: Int,
        writeTimers: Int,
        supplierLeases: Int,
        deliveryLeases: Int,
        slotLeases: Int,
        wireOperationBarriers: Int
    ) {
        let owners = activePostAuthRequestRecords.values.compactMap(\.transferOwner)
        return (
            readTransfers.count,
            writeTransfers.count,
            readTransfers.values.reduce(into: 0) { $0 += $1.pendingReadDecodes.count },
            readTransfers.values.filter { $0.drainTimer != nil || $0.drainTimerIdentity != nil }.count,
            writeTransfers.values.filter { $0.drainTimer != nil || $0.drainTimerIdentity != nil }.count,
            owners.filter(\.supplierOwned).count,
            owners.filter { $0.deliveryOwned || $0.decodeOwned }.count,
            owners.filter { !$0.slotReleased }.count,
            operationBarrierByRequest.count
        )
    }

    func transferRetirementEffectPumpStartCountForTesting() -> Int {
#if DEBUG
        transferRetirementEffectPumpStartCountForTestingStorage
#else
        preconditionFailure("transferRetirementEffectPumpStartCountForTesting needs a debug build: only debug builds count the starts")
#endif
    }

    @discardableResult
    func dispatchDuplicateTransferGrantAcknowledgementForTesting(messageId: UInt64) -> Bool {
        guard let record = activePostAuthRequestRecords.values.first(where: { $0.messageId == messageId }),
              let owner = record.transferOwner,
              let ticket = owner.ticket,
              record.outstandingCreditGrantAcknowledgements == 1 else {
            return false
        }
        _ = transitionTransferRequest(
            owner.handle.key.transferIdentifier,
            .finalCreditGrantAcknowledged(ticket)
        )
        guard record.outstandingCreditGrantAcknowledgements == 0 else { return false }
        _ = transitionTransferRequest(
            owner.handle.key.transferIdentifier,
            .finalCreditGrantAcknowledged(ticket)
        )
        return record.outstandingCreditGrantAcknowledgements == 0
    }

    func transferSlotSnapshotForTesting(
        transferIdentifier: UInt64,
        slotIndex: Int
    ) -> SMBTransferWindowSlotSnapshotForTesting? {
        readTransfers[transferIdentifier]?.window.slotSnapshotForTesting(slotIndex)
            ?? writeTransfers[transferIdentifier]?.window.slotSnapshotForTesting(slotIndex)
    }

    func queuedTransferRequestCountForTesting(command: UInt16) -> Int {
        queuedPostAuthRequests.reduce(into: 0) { count, request in
            guard request.command == command else { return }
            if case .transfer = request.completionTarget { count += 1 }
        }
    }

    func senderTaskCountForTesting() -> Int {
        activeSendTasks.count + activeCancelTasks.count + (senderLoopTask == nil ? 0 : 1)
    }

    func activePostAuthRequestDeadlineCountForTesting() -> Int {
        activePostAuthRequestRecords.values.filter { $0.operationDeadline != nil }.count
    }

    func postAuthRequestRecordSnapshotForTesting(messageId: UInt64) -> SMBRequestRecordSnapshot? {
        let pendingIdentity = pendingResponses[messageId]?.requestIdentity
        guard let record = pendingIdentity.flatMap({ activePostAuthRequestRecords[$0] })
                ?? activePostAuthRequestRecords.values.first(where: { $0.messageId == messageId }) else {
            return nil
        }
        return SMBRequestRecordSnapshot(
            identity: record.identity,
            caller: record.caller,
            send: record.send,
            wire: record.wire,
            credit: record.credit,
            outstandingAcknowledgements: record.outstandingCreditGrantAcknowledgements
        )
    }

    func requestIdentityForTesting(messageId: UInt64) -> SMBRequestIdentity? {
        pendingResponses[messageId]?.requestIdentity
    }

    func parkCreditWaiterForTesting(charge: UInt16) async throws {
        _ = try await creditWindow.reserve(charge: charge)
    }

    func creditWaiterCountForTesting() async -> Int {
        await creditWindow.pendingWaiterCount
    }

    /// Leaves out the waiters of TREE_DISCONNECT cleanups, which may start reserving credit as
    /// soon as a Tree's cleanup intent is prepared (issue 122).
    func creditWaiterCountExcludingTreeCleanupForTesting() async -> Int {
        // Owners are read after the waiters, so an intent prepared during the await is included.
        let identities = await creditWindow.pendingWaiterRequestIdentitiesForTesting
        let cleanupOwners = Set(treeCleanupIntents.values.map(\.owner))
        return identities.filter { identity in identity.map { !cleanupOwners.contains($0) } ?? true }.count
    }

    func creditBalanceForTesting() async -> UInt32 {
        await creditWindow.balance
    }

    func creditGrantReceiptCountForTesting() async -> Int {
        await creditWindow.grantReceiptCountForTesting()
    }

    func readerTaskForTesting() -> Task<Void, Never>? {
        guard let readerHandle else { return nil }
        return readerTasks[readerHandle]
    }

    func startRequestTimeoutForTesting(duration: Duration = .zero) -> Task<Void, Never> {
        startRequestTimeout(
            messageId: UInt64.max - 1,
            command: SMB2Commands.echo,
            generation: Self.initialWireGeneration,
            identity: UUID(),
            deadline: sessionTime.now().advanced(by: duration)
        )
    }

    func waitForPendingCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.pendingResponses, atLeast: count)
    }

    func waitForRequestSentCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.requestSent, atLeast: count)
    }

    func waitForRequestSentWaiterRegistrationCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.requestSentWaiterRegistrations, atLeast: count)
    }

    func setSessionIdForTesting(_ sessionId: UInt64) {
        self.sessionId = sessionId
    }

    func pendingAsyncIdForTesting(messageId: UInt64) -> UInt64? {
        pendingResponses[messageId]?.asyncId
    }

    func pendingInterimCountForTesting(messageId: UInt64) -> Int {
        pendingResponses[messageId]?.pendingCount ?? 0
    }

    func pendingFinalSeenForTesting(messageId: UInt64) -> Bool {
        pendingResponses[messageId]?.finalSeen ?? false
    }

    func pendingContinuationResumedForTesting(messageId: UInt64) -> Bool {
        pendingResponses[messageId]?.continuationResumed ?? false
    }

    func lastFinalAcceptanceForTesting() -> ContinuousClock.Instant? {
        lastFinalAcceptanceForTestingStorage
    }

    func markRequestSentWithoutReaderForTesting(messageId: UInt64) {
        _ = markRequestSent(messageId: messageId, generation: Self.initialWireGeneration)
    }

    func parkCleanupPendingForTesting(
        messageId: UInt64,
        sessionId: UInt64,
        treeId: UInt32,
        fileId: [UInt8],
        onRegistered: @Sendable () -> Void = {}
    ) async throws {
        let treeIdentity = ensureTreeIdentity(treeId: treeId) ?? registerTreeIdentity(treeId: treeId)
        let fileKey = SMBFileIdLedgerKey(bytes: fileId, treeIdentity: treeIdentity)
        let requestIdentity = try requireRequestIdentity(generation: Self.initialWireGeneration)
        let deadlines = SMBCleanupDeadlines(
            intentAt: sessionTime.now(),
            softBudget: cleanupTimeout,
            requestTimeout: requestTimeout
        )
        let timerIdentity = UUID()
        transitionCleanupLedger(fileKey, owner: requestIdentity, .beginAttempt)
        _ = try await withCheckedThrowingContinuation { continuation in
            storePendingResponse(messageId: messageId, pending: SMBPendingResponse(
                requestIdentity: requestIdentity,
                generation: Self.initialWireGeneration,
                label: "testing cleanup",
                longPoll: false,
                requestTimeoutPolicy: .eligible,
                responseProtectionPolicy: .sessionDefault,
                expectedCommand: SMB2Commands.close,
                expectedSessionId: sessionId,
                expectedTreeId: treeId,
                completionTarget: .transaction(continuation),
                sendTask: nil,
                timeoutTask: nil,
                timeoutIdentity: nil,
                sendPhase: .registered,
                cancellationRequested: false,
                continuationResumed: false,
                cleanupFileId: fileKey,
                cleanupDeadlines: deadlines,
                cleanupTimeoutTask: startCleanupIntentTimeout(
                    identity: requestIdentity,
                    timerIdentity: timerIdentity,
                    deadlines: deadlines
                ),
                cleanupTimeoutIdentity: timerIdentity
            ))
            onRegistered()
        }
    }

    func pendingCountForTesting() -> Int {
        pendingResponses.values.filter { !$0.continuationResumed }.count
    }

    func wirePendingRecordCountForTesting() -> Int {
        pendingResponses.count
    }

    func waitForCancelledResponseDrainWaiterCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.cancelledResponseDrainWaiters, atLeast: count)
    }

    func cleanupTombstoneCountForTesting() -> Int {
        pendingResponses.values.filter(\.cleanupTombstone).count
    }

    func ordinaryCancellationTombstoneCountForTesting() -> Int {
        ordinaryCancellationTombstoneCount
    }

    func cleanupLedgerCountForTesting() -> Int {
        retirementLedger.cleanupLedger.count
    }

    func softExpiredCleanupOwnerCountForTesting() -> Int {
        softExpiredCleanupOwners.count
    }

    func waitForCleanupLedgerCountForTesting(_ target: Int) async {
        await waitForTestingCount(.cleanupLedger, equalTo: target)
    }

    func fireCleanupDrainTimeoutForTesting(messageId: UInt64, generation: UInt64, identity: UUID) {
        guard let pending = pendingResponses[messageId],
              let deadlines = pending.cleanupDeadlines else { return }
        cleanupHardDeadlineDidFire(
            messageId: messageId,
            owner: pending.requestIdentity,
            timerIdentity: identity,
            deadlines: deadlines
        )
    }

    func waitForCreditWaiterCountForTesting(atLeast count: Int) async {
        await creditWindow.waitForPendingWaiterCount(atLeast: count)
    }

    func testingCountWaiterCountForTesting() -> Int {
        testingCountWaiters.count
    }

    func cleanupAttemptStateForTesting(fileId: [UInt8]) -> String? {
        guard fileId.count == 16 else { return nil }
        let key = SMBFileIdLedgerKey(bytes: fileId, treeIdentity: retirementLedger.treeIdentityByTreeId.values.first ?? SMBTreeIdentity(
            sessionInstance: sessionInstanceIdentity,
            generation: Self.initialWireGeneration,
            treeId: 0,
            incarnationSequence: 0
        ))
        guard let state = retirementLedger.cleanupLedger[key] ?? retirementLedger.cleanupLedger.first(where: {
            $0.key.firstWord == key.firstWord && $0.key.secondWord == key.secondWord
        })?.value else { return nil }
        return switch state.state {
        case .sending:
            "sending"
        case .draining(let messageId):
            "draining:\(messageId)"
        case .retiredUnknown:
            "retiredUnknown"
        }
    }

    func requestDidTimeOutForTesting(messageId: UInt64, command: UInt16) {
        guard let pending = pendingResponses[messageId], let identity = pending.timeoutIdentity else { return }
        requestDidTimeOut(
            messageId: messageId,
            command: command,
            generation: pending.generation,
            identity: identity
        )
    }

    func requestTimeoutIdentityForTesting(messageId: UInt64) -> UUID? {
        pendingResponses[messageId]?.timeoutIdentity
    }

    func setRequestTimeoutIdentityForTesting(messageId: UInt64, identity: UUID) {
        pendingResponses[messageId]?.timeoutIdentity = identity
    }

    func requestDidTimeOutForTesting(
        messageId: UInt64,
        command: UInt16,
        generation: UInt64,
        identity: UUID
    ) {
        requestDidTimeOut(
            messageId: messageId,
            command: command,
            generation: generation,
            identity: identity
        )
    }

    func sentPendingResponseCountForTesting() -> Int {
        pendingResponses.values.filter {
            !$0.continuationResumed && $0.sendPhase == .sent
        }.count
    }

    func requestTimeoutTaskCountForTesting() -> Int {
        pendingResponses.values.filter {
            !$0.continuationResumed && $0.timeoutTask != nil
        }.count
    }

    func requestTimeoutDurationForTesting() -> Duration? {
        requestTimeout
    }

    func requestSentCountForTesting() -> Int {
        requestSentCountForTestingStorage
    }

    func senderLoopStatisticsForTesting() -> (
        wakes: Int,
        starts: Int,
        exits: Int,
        frames: Int,
        queuedRequests: Int,
        queuedControls: Int,
        isRunning: Bool
    ) {
        (
            senderWakeCountForTestingStorage,
            senderLoopStartCountForTestingStorage,
            senderLoopExitCountForTestingStorage,
            senderFrameCountForTestingStorage,
            queuedPostAuthRequests.count,
            queuedControlSends.count,
            senderLoopTask != nil
        )
    }

    func waitForSenderFrameCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.senderFrameCount, atLeast: count)
    }

    /// A transport seeing a cleanup request does not mean the session recorded its full send.
    /// Firing the soft deadline in between makes the send count as at-or-after soft and ends the
    /// session (issue 013), so tests that fire it wait for this count first. The count accumulates over the
    /// session's cleanup requests, so a test that sent one earlier waits for the earlier count plus one.
    func waitForCleanupFullSendCompletionCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.cleanupFullSendCompletions, atLeast: count)
    }

    func waitForSenderLoopExitCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.senderLoopExitCount, atLeast: count)
    }

    func waitForQueuedPostAuthRequestCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.queuedPostAuthRequests, atLeast: count)
    }

    func waitForQueuedControlSendCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.queuedControlSends, atLeast: count)
    }

    func waitForWireDrainTerminalizationCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.wireDrainTerminalizations, atLeast: count)
    }

    func waitForRequestReclaimWaiterCountForTesting(atLeast count: Int) async {
        await waitForTestingCount(.requestReclaimWaiters, atLeast: count)
    }

    func admissionRefusedOrdinaryRecordCountForTesting() -> Int {
        activePostAuthRequestRecords.values.filter { $0.transferOwner == nil && $0.admissionRefusal != nil }.count
    }

    func requestReclaimWaiterCountForTesting() -> Int {
        requestReclaimWaiters.values.reduce(0) { $0 + $1.count }
    }

    func installSenderLoopStateForTesting(sessionId: UInt64 = 1, firstMessageId: UInt64 = 0) {
        self.sessionId = sessionId
        messageId = firstMessageId
        postAuthActive = true
    }

    func echoThroughSenderLoopForTesting(treeId: UInt32 = 0, creditCharge: UInt16 = 1) async throws {
        var packet = try SMB2Header(
            creditCharge: creditCharge,
            command: SMB2Commands.echo,
            messageId: nextMessageId(),
            treeId: treeId,
            sessionId: sessionId
        ).encode()
        packet.append(contentsOf: [4, 0, 0, 0])
        _ = try await signedWireTransaction(packet: packet, responseLabel: "testing ECHO response")
    }

    func treeDisconnectThroughSenderLoopForTesting(treeId: UInt32) async throws {
        try await treeDisconnect(treeId: treeId)
    }

    func flushThroughSenderLoopForTesting(treeId: UInt32, fileId: [UInt8]) async throws {
        try await flush(treeId: treeId, fileId: fileId)
    }

    func readTransferThroughPipelineForTesting(
        treeId: UInt32,
        fileId: [UInt8],
        length: UInt64
    ) async throws -> [UInt8] {
        try await SMBClient.readAll(
            session: self,
            treeId: treeId,
            fileId: fileId,
            offset: 0,
            length: length,
            progress: SMBReadStreamProgress()
        )
    }

    /// Gives `treeId` a new identity, as a TREE_CONNECT that the server answers with a TreeId it used before does.
    @discardableResult
    func reassignTreeIdForTesting(_ treeId: UInt32) -> SMBTreeIdentity {
        registerTreeIdentity(treeId: treeId)
    }

    func retireFileIdForTesting(_ fileId: [UInt8], treeId: UInt32 = 0) {
        guard fileId.count == 16 else { return }
        let treeIdentity = ensureTreeIdentity(treeId: treeId) ?? registerTreeIdentity(treeId: treeId)
        let words = SMBFileIdLedgerKey(bytes: fileId, treeIdentity: treeIdentity)
        let key = retirementLedger.cleanupLedger.keys.first(where: {
            $0.firstWord == words.firstWord && $0.secondWord == words.secondWord
        }) ?? words
        guard let owner = makeRequestIdentity(generation: Self.initialWireGeneration) else { return }
        if !retirementLedger.hasUnresolvedClose(key) {
            transitionCleanupLedger(key, owner: owner, .beginAttempt)
        }
        transitionCleanupLedger(key, owner: owner, .retireUnsentForDeadline)
    }

    func grantCreditsForTesting(_ count: UInt16) async {
        _ = await creditWindow.grant(count)
    }

    func refundCreditsForTesting(_ count: UInt16) async {
        await refundCredit(charge: count)
    }

    func failNextPostAuthFrameBuildForTesting() {
        failNextPostAuthFrameBuildForTestingStorage = true
    }

    func nextMessageIdForTesting() -> UInt64 {
        messageId
    }

    func cancelPostAuthRequestForTesting(identity: SMBRequestIdentity) async {
        await cancelPostAuthRequest(identity: identity)
    }

    func wireDrainDeadlineForTesting(messageId: UInt64) -> ContinuousClock.Instant? {
        pendingResponses[messageId]?.wireDrainDeadline
            ?? activePostAuthRequestRecords.values.first(where: { $0.messageId == messageId })?.wireDrainDeadline
    }

    func wireDrainTimerIdentityForTesting(messageId: UInt64) -> UUID? {
        pendingResponses[messageId]?.wireDrainIdentity
            ?? activePostAuthRequestRecords.values.first(where: { $0.messageId == messageId })?.wireDrainTimerIdentity
    }

    func terminalWireDrainTimerFenceForTesting(_ identity: UUID) -> Bool {
        terminalWireDrainTimerIdentities.contains(identity)
    }

    func requestTimeoutCompletionCountForTesting() -> Int {
        requestTimeoutCompletionCountForTestingStorage
    }

    func receiveLoopRunningForTesting() -> Bool {
        if case .running = readerLifecycle { return true }
        return false
    }

    func receivedPacketDispatchCountForTesting() -> Int {
        receivedPacketDispatchCountForTestingStorage
    }

    func waitForReceivedPacketDispatchCountForTesting(atLeast target: Int) async {
        await waitForTestingCount(.receivedPacketDispatches, atLeast: target)
    }

    func waitForWriteSuppliersParkedForCreditArrivalsForTesting(atLeast target: Int) async {
        await waitForTestingCount(.writeSuppliersWaitingForCreditArrivals, atLeast: target)
    }

    func dispatchReceivedPacketForTesting(_ packet: [UInt8]) async throws {
        try await dispatchReceivedPacketForTesting(packet, generation: Self.initialWireGeneration)
    }

    func dispatchReceivedPacketForTesting(_ packet: [UInt8], generation: UInt64) async throws {
        guard isGenerationActive(generation) else { return }
        try await commitReceivedFrame(SMBReceivedFrame(
            bytes: packet,
            transformSessionId: 0,
            generation: generation
        ))
    }

    func processRawFrameForTesting(_ packet: [UInt8], generation: UInt64, handle: UUID = UUID()) async throws -> Bool {
        try await processRawFrame(packet, generation: generation, handle: handle)
    }

    func dispatchReceivedPacketThenCancelForTesting(
        _ packet: [UInt8],
        cancel: @Sendable () -> Void
    ) async throws {
        try await dispatchReceivedPacketForTesting(packet)
        cancel()
    }

    private func waitForTestingCount(
        _ kind: SMBTestingCountWaitKind,
        atLeast target: Int
    ) async {
        await waitForTestingCount(kind, target: target, isAtLeast: true)
    }

    private func waitForTestingCount(
        _ kind: SMBTestingCountWaitKind,
        equalTo target: Int
    ) async {
        await waitForTestingCount(kind, target: target, isAtLeast: false)
    }

    private func waitForTestingCount(
        _ kind: SMBTestingCountWaitKind,
        target: Int,
        isAtLeast: Bool
    ) async {
        let id = nextTestingCountWaiterId
        nextTestingCountWaiterId &+= 1
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || wireFailure != nil || testingCountSatisfied(kind, target: target, isAtLeast: isAtLeast) {
                    continuation.resume()
                } else {
                    testingCountWaiters.append(SMBTestingCountWaiter(
                        id: id,
                        kind: kind,
                        target: target,
                        isAtLeast: isAtLeast,
                        continuation: continuation
                    ))
                    if kind == .requestSent {
                        requestSentWaiterRegistrationCountForTestingStorage += 1
                        resumeSatisfiedTestingCountWaiters()
                    }
                }
            }
        } onCancel: {
            Task(executorPreference: sessionExecutor) { await self.cancelTestingCountWaiter(id: id) }
        }
    }

    private func testingCountSatisfied(
        _ kind: SMBTestingCountWaitKind,
        target: Int,
        isAtLeast: Bool
    ) -> Bool {
        let value: Int
        switch kind {
        case .pendingResponses:
            value = pendingResponses.values.filter { !$0.continuationResumed }.count
        case .cancelledResponseDrainWaiters:
            value = cancelledRequestDrainWaiters.count
        case .requestSent:
            value = requestSentCountForTestingStorage
        case .requestSentWaiterRegistrations:
            value = requestSentWaiterRegistrationCountForTestingStorage
        case .cleanupLedger:
            value = retirementLedger.cleanupLedger.count
        case .receivedPacketDispatches:
            value = receivedPacketDispatchCountForTestingStorage
        case .senderFrameCount:
            value = senderFrameCountForTestingStorage
        case .senderLoopExitCount:
            value = senderLoopExitCountForTestingStorage
        case .queuedPostAuthRequests:
            value = queuedPostAuthRequests.count
        case .queuedControlSends:
            value = queuedControlSends.count
        case .wireDrainTerminalizations:
            value = wireDrainTerminalizationCountForTestingStorage
        case .requestReclaimWaiters:
            value = requestReclaimWaiters.values.reduce(0) { $0 + $1.count }
        case .cleanupFullSendCompletions:
            value = cleanupFullSendCompletionCountForTestingStorage
        case .writeSuppliersWaitingForCreditArrivals:
            value = writeSuppliersParkedForCreditArrivalsForTestingStorage
        }
        return isAtLeast ? value >= target : value == target
    }

    private func resumeSatisfiedTestingCountWaiters() {
        var remaining: [SMBTestingCountWaiter] = []
        for waiter in testingCountWaiters {
            if testingCountSatisfied(waiter.kind, target: waiter.target, isAtLeast: waiter.isAtLeast) {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        testingCountWaiters = remaining
    }

    private func resumeAllTestingCountWaiters() {
        let waiters = testingCountWaiters
        testingCountWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume()
        }
    }

    private func cancelTestingCountWaiter(id: UInt64) {
        guard let index = testingCountWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = testingCountWaiters.remove(at: index)
        waiter.continuation.resume()
    }

    private func unsignedWireTransaction(packet: [UInt8], responseLabel: String) async throws -> [UInt8] {
        guard let generation = readerLifecycle.activeGeneration else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        return try await demuxedWireTransaction(
            packet: packet,
            responseLabel: responseLabel,
            longPoll: false,
            requestTimeoutPolicy: .eligible,
            // NEGOTIATE and SESSION_SETUP: no key yet. connect checks the final SESSION_SETUP response itself
            // (`verifyFinalSessionSetupResponse`).
            responseProtectionPolicy: .sessionDefault,
            send: { [weak self] packet, messageId, preparedCreditCharge in
                guard let self else { throw CancellationError() }
                try await self.sendUnsigned(
                    packet,
                    messageId: messageId,
                    generation: generation,
                    preparedCreditCharge: preparedCreditCharge,
                    creditRequestAlreadyApplied: preparedCreditCharge != nil
                )
            }
        ).bytes
    }

    /// Sends a NEGOTIATE / SESSION_SETUP request during connection setup, binding
    /// "fold request into the preauth hash → send it → fold the response" into a single
    /// path so the SMB 3.1.1 preauth-integrity hash always covers the exact bytes sent.
    ///
    /// This is a structural guard against the class of bug where a pre-send copy is
    /// appended to `preauthMessages` while a *different* (e.g. credit-patched) byte string
    /// goes on the wire: the derived signing/encryption keys then desync from the server's
    /// and every signed op fails verification. Preauth requests go out via sendUnsigned,
    /// which therefore must not mutate the packet (credit patching happens post-auth in
    /// sendSigned). Do not append a request to `preauthMessages` separately from this call.
    ///
    /// `foldResponse` folds the response into the hash for all but the terminal
    /// SESSION_SETUP#2: MS-SMB2 §3.2.5.3.1 covers messages up to the final SESSION_SETUP
    /// *request*, so folding its STATUS_SUCCESS response would derive keys the server does
    /// not use.
    private func sendPreauthRequest(
        _ packet: [UInt8],
        responseLabel: String,
        preauthMessages: inout [[UInt8]],
        foldResponse: Bool
    ) async throws -> [UInt8] {
        preauthMessages.append(packet)
        let response = try await unsignedWireTransaction(packet: packet, responseLabel: responseLabel)
        if foldResponse {
            preauthMessages.append(response)
        }
        return response
    }

    private func signedWireTransaction(
        packet: [UInt8],
        responseLabel: String,
        requestTimeoutPolicy: SMBRequestTimeoutPolicy = .eligible,
        cleanupFileId: [UInt8]? = nil,
        creditReservation: SMBPreReservedCredit? = nil,
        cleanupTreeIdentity: SMBTreeIdentity? = nil,
        cleanupDeadlines suppliedCleanupDeadlines: SMBCleanupDeadlines? = nil,
        requestIdentity suppliedIdentity: SMBRequestIdentity? = nil
    ) async throws -> [UInt8] {
        let requestHeader = try SMB2Header.decode(packet)
        guard let generation = readerLifecycle.activeGeneration else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        let requestIdentity: SMBRequestIdentity
        if let suppliedIdentity {
            requestIdentity = suppliedIdentity
        } else {
            let identity = try requireRequestIdentity(generation: generation)
            requestIdentity = identity
        }
        let cleanupDeadlines: SMBCleanupDeadlines?
        if let suppliedCleanupDeadlines {
            cleanupDeadlines = suppliedCleanupDeadlines
        } else if cleanupFileId != nil || cleanupTreeIdentity != nil {
            cleanupDeadlines = SMBCleanupDeadlines(
                intentAt: sessionTime.now(),
                softBudget: cleanupTimeout,
                requestTimeout: requestTimeout
            )
        } else {
            cleanupDeadlines = nil
        }
        let transaction: @Sendable () async throws -> SMBReceivedFrame = { [self] in
            try await withTaskCancellationHandler {
                try await demuxedWireTransaction(
                    packet: packet,
                    suppliedRequestHeader: requestHeader,
                    responseLabel: responseLabel,
                    longPoll: false,
                    requestTimeoutPolicy: requestTimeoutPolicy,
                    responseProtectionPolicy: security.responseProtectionPolicy,
                    cleanupFileId: cleanupFileId,
                    cleanupTreeIdentity: cleanupTreeIdentity,
                    cleanupDeadlines: cleanupDeadlines,
                    requestIdentity: requestIdentity,
                    creditReservation: creditReservation,
                    postAuthSendKind: .signed,
                    send: { [weak self] packet, messageId, preparedCreditCharge in
                        guard let self else { throw CancellationError() }
                        try await self.sendSigned(
                            packet,
                            messageId: messageId,
                            generation: generation,
                            creditReservation: preparedCreditCharge == nil ? creditReservation : nil,
                            preparedCreditCharge: preparedCreditCharge,
                            creditRequestAlreadyApplied: preparedCreditCharge != nil
                        )
                    }
                )
            } onCancel: {
                if cleanupFileId != nil || cleanupTreeIdentity != nil {
                    // The cleanup request's single absolute deadline owns retirement.
                    // Explicit caller cancellation is handled by the credit waiter itself.
                    return
                }
                startCallerCancellation(messageId: requestHeader.messageId, identity: requestIdentity, generation: generation)
            }
        }
        let response: SMBReceivedFrame
        do {
            response = try await transaction()
        } catch {
            if cleanupFileId == nil, cleanupTreeIdentity == nil {
                await awaitAbandonedFileIdUseOwners(requestIdentity, command: requestHeader.command, error: error)
            }
            throw error
        }
        return response.bytes
    }

    private func validateNegotiateWireTransaction(packet: [UInt8], encrypt: Bool) async throws -> SMBReceivedFrame {
        let requestHeader = try SMB2Header.decode(packet)
        guard let generation = readerLifecycle.activeGeneration else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        let requestIdentity = try requireRequestIdentity(generation: generation)
        let frame = try await withTaskCancellationHandler {
            try await demuxedWireTransaction(
                packet: packet,
                suppliedRequestHeader: requestHeader,
                responseLabel: "VALIDATE_NEGOTIATE_INFO response",
                longPoll: false,
                requestTimeoutPolicy: .eligible,
                responseProtectionPolicy: encrypt ? .encryptedRequest : .signatureOrAEADRequired,
                requestIdentity: requestIdentity,
                postAuthSendKind: .validateNegotiate(encrypt: encrypt),
                send: { [weak self] packet, messageId, preparedCreditCharge in
                    guard let self else { throw CancellationError() }
                    try await self.sendValidateNegotiateSigned(
                        packet,
                        messageId: messageId,
                        encrypt: encrypt,
                        generation: generation,
                        preparedCreditCharge: preparedCreditCharge,
                        creditRequestAlreadyApplied: preparedCreditCharge != nil
                    )
                }
            )
        } onCancel: {
            startCallerCancellation(messageId: requestHeader.messageId, identity: requestIdentity, generation: generation)
        }
        return frame
    }

    func validateNegotiateWireTransactionForTesting(packet: [UInt8], encrypt: Bool = false) async throws -> [UInt8] {
        try await validateNegotiateWireTransaction(packet: packet, encrypt: encrypt).bytes
    }

    private func signedLongPollWireTransaction(packet: [UInt8], responseLabel: String, acceptance: SMBWatchSubscriptionAcceptance?) async throws -> [UInt8] {
        let requestHeader = try SMB2Header.decode(packet)
        guard let generation = readerLifecycle.activeGeneration else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        let requestIdentity = try requireRequestIdentity(generation: generation)
        if let acceptance { watchAwaitingAcceptance[requestIdentity] = acceptance }
        defer { if acceptance != nil { watchAwaitingAcceptance[requestIdentity] = nil } }
        let response: SMBReceivedFrame
        do {
            response = try await longPollDemuxedWireTransaction(
                packet: packet,
                requestHeader: requestHeader,
                responseLabel: responseLabel,
                requestIdentity: requestIdentity,
                generation: generation
            )
        } catch {
            await awaitAbandonedFileIdUseOwners(requestIdentity, command: requestHeader.command, error: error)
            throw error
        }
        return response.bytes
    }

    private func longPollDemuxedWireTransaction(
        packet: [UInt8],
        requestHeader: SMB2Header,
        responseLabel: String,
        requestIdentity: SMBRequestIdentity,
        generation: UInt64
    ) async throws -> SMBReceivedFrame {
        try await withTaskCancellationHandler {
            try await demuxedWireTransaction(
                packet: packet,
                suppliedRequestHeader: requestHeader,
                responseLabel: responseLabel,
                longPoll: true,
                requestTimeoutPolicy: .excluded(.longPoll),
                responseProtectionPolicy: security.responseProtectionPolicy,
                requestIdentity: requestIdentity,
                postAuthSendKind: .signed,
                send: { [weak self] packet, messageId, preparedCreditCharge in
                    guard let self else { throw CancellationError() }
                    try await self.sendSigned(
                        packet,
                        messageId: messageId,
                        generation: generation,
                        preparedCreditCharge: preparedCreditCharge,
                        creditRequestAlreadyApplied: preparedCreditCharge != nil
                    )
                }
            )
        } onCancel: {
            startCallerCancellation(messageId: requestHeader.messageId, identity: requestIdentity, generation: generation)
        }
    }

    /// A cancelled or timed-out caller returns before its request's wire / credit owners
    /// settle (the cancellation tombstone keeps the pending MID until the final, the CANCEL
    /// answer, or the request's existing fixed wire-drain deadline). Public file operations
    /// send CLOSE right after such an error, so a FileId use is only complete once this
    /// request's canonical record is reclaimed. No new deadline is introduced: every owner
    /// the record waits for is already bounded by the wire-drain deadline or session terminal.
    /// The wait ignores task cancellation because the caller is already cancelled.
    /// An ordinary request only sees `.timedOut` together with session terminalization (request
    /// timeout / wire-drain deadline), so for timeouts the wait is bounded by the terminal join.
    /// `.timedOut` is still waited on so "use complete = wire / credit owners complete" holds
    /// for any future timeout that does not terminalize. Today no test can tell the wait apart:
    /// the terminal close already keeps the follow-up CLOSE off the wire, and the timed-out
    /// record can be reclaimed (wire = sessionTerminal) before this catch runs.
    private func awaitAbandonedFileIdUseOwners(
        _ identity: SMBRequestIdentity,
        command: UInt16,
        error: Error
    ) async {
        guard command != SMB2Commands.close,
              Self.fileIdOffsetInRequest(command: command) != nil,
              Self.isAbandonedCallerError(error),
              activePostAuthRequestRecords[identity]?.transferOwner == nil,
              activePostAuthRequestRecords[identity] != nil else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if activePostAuthRequestRecords[identity] == nil {
                continuation.resume()
            } else {
                requestReclaimWaiters[identity, default: []].append(continuation)
                resumeSatisfiedTestingCountWaiters()
            }
        }
    }

    private static func isAbandonedCallerError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let transportError = error as? SMBTransportError, transportError == .timedOut { return true }
        return false
    }

    private func demuxedWireTransaction(
        packet: [UInt8],
        suppliedRequestHeader: SMB2Header? = nil,
        responseLabel: String,
        longPoll: Bool,
        requestTimeoutPolicy: SMBRequestTimeoutPolicy,
        responseProtectionPolicy: SMBResponseProtectionPolicy,
        cleanupFileId: [UInt8]? = nil,
        cleanupTreeIdentity: SMBTreeIdentity? = nil,
        cleanupDeadlines: SMBCleanupDeadlines? = nil,
        requestIdentity suppliedIdentity: SMBRequestIdentity? = nil,
        creditReservation: SMBPreReservedCredit? = nil,
        postAuthSendKind: SMBPostAuthSendKind? = nil,
        send: @escaping SMBWireSendClosure
    ) async throws -> SMBReceivedFrame {
        let requestHeader: SMB2Header
        if let suppliedRequestHeader {
            requestHeader = suppliedRequestHeader
        } else {
            requestHeader = try SMB2Header.decode(packet)
        }
        guard let generation = readerLifecycle.activeGeneration else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        // A continuation may only be registered while the wire can still make progress.
        // Once failure/close is terminal, fail synchronously instead of creating a pending
        // response that no later closeTransport call can drain.
        if let wireFailure {
            // The receive side may have declared the wire dead without tearing the
            // transport down yet; failing fast here must not skip that teardown.
            closeTransport(cause: "request_after_wire_failure", diagnosticError: wireFailure)
            throw wireFailure
        }
        let requestIdentity: SMBRequestIdentity
        if let suppliedIdentity {
            requestIdentity = suppliedIdentity
        } else {
            let identity = try requireRequestIdentity(generation: generation)
            requestIdentity = identity
        }
        let treeOperation = Self.treeOperationName(responseLabel: responseLabel)
        let requestTreeIdentity = treeIdentityForRequest(
            treeId: requestHeader.treeId,
            command: requestHeader.command
        )
        try validateTreeAdmission(
            treeId: requestHeader.treeId,
            command: requestHeader.command,
            operation: treeOperation,
            owner: requestIdentity,
            cleanupTreeIdentity: cleanupTreeIdentity,
            admittedTreeIdentity: creditReservation?.treeIdentity
        )
        let cleanupKey: SMBFileIdLedgerKey?
        if let cleanupFileId {
            guard let requestTreeIdentity else {
                throw SMBCodecError.invalidValue("cleanup CLOSE has no Tree identity")
            }
            guard cleanupFileId.count == 16 else {
                throw SMBCodecError.invalidValue("cleanup CLOSE FileId does not match its ledger key")
            }
            cleanupKey = SMBFileIdLedgerKey(bytes: cleanupFileId, treeIdentity: requestTreeIdentity)
        } else {
            cleanupKey = nil
        }
        try validateFileIdAdmission(
            packet: packet,
            command: requestHeader.command,
            cleanupKey: cleanupKey,
            treeIdentity: requestTreeIdentity
        )
        if postAuthActive, requestHeader.messageId == Self.postAuthMessageIdPlaceholder {
            guard let postAuthSendKind else {
                throw SMBCodecError.invalidValue("post-auth request is missing its sender kind")
            }
            guard let response = try await enqueuePostAuthRequest(
                identity: requestIdentity,
                packet: packet,
                header: requestHeader,
                generation: generation,
                responseLabel: responseLabel,
                longPoll: longPoll,
                requestTimeoutPolicy: requestTimeoutPolicy,
                target: .request(responseProtectionPolicy),
                cleanupKey: cleanupKey,
                treeIdentity: requestTreeIdentity,
                cleanupTreeIdentity: cleanupTreeIdentity,
                cleanupDeadlines: cleanupDeadlines,
                creditReservation: creditReservation,
                sendKind: postAuthSendKind
            ) else {
                throw SMBCodecError.invalidValue("transaction request did not produce a response")
            }
            return response
        }
        if let cleanupKey {
            try await beginCleanupAttempt(cleanupKey, owner: requestIdentity, command: requestHeader.command)
        }
        return try await withCheckedThrowingContinuation { continuation in
            registerPendingResponse(
                packet: packet,
                requestHeader: requestHeader,
                requestIdentity: requestIdentity,
                generation: generation,
                label: responseLabel,
                longPoll: longPoll,
                requestTimeoutPolicy: requestTimeoutPolicy,
                responseProtectionPolicy: responseProtectionPolicy,
                cleanupFileId: cleanupKey,
                cleanupTreeIdentity: cleanupTreeIdentity,
                cleanupDeadlines: cleanupDeadlines,
                completionTarget: .transaction(continuation),
                send: send
            )
        }
    }

    private func finishSendTask(sendOperationID: UUID, transferTicket: SMBTransferTicket?) {
        if let transferTicket { transferSendOwnerFinished(transferTicket) }
        activeSendTasks.removeValue(forKey: sendOperationID)
    }

    private func registerPendingResponse(
        packet: [UInt8],
        requestHeader: SMB2Header,
        requestIdentity: SMBRequestIdentity,
        generation: UInt64? = nil,
        label: String,
        longPoll: Bool = false,
        requestTimeoutPolicy: SMBRequestTimeoutPolicy,
        responseProtectionPolicy: SMBResponseProtectionPolicy,
        cleanupFileId: SMBFileIdLedgerKey? = nil,
        cleanupTreeIdentity: SMBTreeIdentity? = nil,
        cleanupDeadlines: SMBCleanupDeadlines? = nil,
        completionTarget: SMBPendingResponseCompletionTarget,
        send: @escaping SMBWireSendClosure
    ) {
        let generation = generation ?? readerLifecycle.activeGeneration ?? Self.initialWireGeneration
        let identity = requestIdentity
        let cleanupTimer: (identity: UUID, task: Task<Void, Never>)?
        if let cleanupTreeIdentity, let intent = treeCleanupIntents[cleanupTreeIdentity], intent.owner == identity,
           let timerIdentity = intent.timeoutIdentity,
           let task = intent.timeoutTask {
            cleanupTimer = (timerIdentity, task)
        } else if let cleanupDeadlines {
            let timerIdentity = UUID()
            cleanupTimer = (
                timerIdentity,
                startCleanupIntentTimeout(identity: identity, timerIdentity: timerIdentity, deadlines: cleanupDeadlines)
            )
        } else {
            cleanupTimer = nil
        }
        storePendingResponse(messageId: requestHeader.messageId, pending: SMBPendingResponse(
            requestIdentity: identity,
            generation: generation,
            label: label,
            longPoll: longPoll,
            requestTimeoutPolicy: requestTimeoutPolicy,
            responseProtectionPolicy: responseProtectionPolicy,
            expectedCommand: requestHeader.command,
            expectedSessionId: requestHeader.sessionId,
            expectedTreeId: requestHeader.treeId,
            completionTarget: completionTarget,
            sendTask: nil,
            timeoutTask: nil,
            timeoutIdentity: nil,
            sendPhase: .registered,
            cancellationRequested: false,
            continuationResumed: false,
            cleanupFileId: cleanupFileId,
            cleanupTreeIdentity: cleanupTreeIdentity,
            cleanupDeadlines: cleanupDeadlines,
            cleanupTimeoutTask: cleanupTimer?.task,
            cleanupTimeoutIdentity: cleanupTimer?.identity
        ))
        SMBPerfLog.line(
            "[wire] pending session=\(diagnosticSessionId) message_id=\(requestHeader.messageId) " +
                "command=\(requestHeader.command) label=\(label) ts_ns=\(SMBPerfLog.timestampNanoseconds())"
        )
        let sendOperationID = UUID()
        let diagnosticID = diagnosticSessionId
        let transferTicket: SMBTransferTicket?
        if case .transfer(let ticket) = completionTarget {
            transferTicket = ticket
        } else {
            transferTicket = nil
        }
        // Keep the actor alive and prefer its executor. Actor state after a suspension is
        // updated through an explicit actor call because executor preference does not inherit isolation.
        let executor = sessionExecutor
        let sendTask = Task(executorPreference: executor) {
            executor.recordExecutionContextForTesting(.sendOwnerTask)
            await self.performDemuxSend(
                packet: packet,
                messageId: requestHeader.messageId,
                generation: generation,
                diagnosticSessionId: diagnosticID,
                send: send
            )
            await self.finishSendTask(sendOperationID: sendOperationID, transferTicket: transferTicket)
        }
        activeSendTasks[sendOperationID] = sendTask
        pendingResponses[requestHeader.messageId]?.sendTask = sendTask
    }

    private func enqueuePostAuthRequest(
        identity: SMBRequestIdentity,
        packet: [UInt8],
        header: SMB2Header,
        generation: UInt64,
        responseLabel: String,
        longPoll: Bool,
        requestTimeoutPolicy: SMBRequestTimeoutPolicy,
        target: SMBPostAuthEnqueueTarget,
        cleanupKey: SMBFileIdLedgerKey?,
        treeIdentity: SMBTreeIdentity?,
        cleanupTreeIdentity: SMBTreeIdentity?,
        cleanupDeadlines: SMBCleanupDeadlines?,
        creditReservation: SMBPreReservedCredit?,
        sendKind: SMBPostAuthSendKind
    ) async throws -> SMBReceivedFrame? {
        if let cleanupKey {
            try await beginCleanupAttempt(cleanupKey, owner: identity, command: header.command)
        }
        let maximumCreditCharge = creditReservation?.charge ?? max(1, header.creditCharge)
        let creditCancellationToken = creditReservation?.cancellationToken
        let cleanupTimeoutIdentity: UUID?
        let cleanupTimeoutTask: Task<Void, Never>?
        if let cleanupTreeIdentity, let intent = treeCleanupIntents[cleanupTreeIdentity], intent.owner == identity {
            cleanupTimeoutIdentity = intent.timeoutIdentity
            cleanupTimeoutTask = intent.timeoutTask
        } else if let cleanupDeadlines {
            let timerIdentity = UUID()
            cleanupTimeoutIdentity = timerIdentity
            cleanupTimeoutTask = startCleanupIntentTimeout(
                identity: identity,
                timerIdentity: timerIdentity,
                deadlines: cleanupDeadlines
            )
        } else {
            cleanupTimeoutIdentity = nil
            cleanupTimeoutTask = nil
        }
        let requestFileId: SMBFileIdLedgerKey?
        if let offset = Self.fileIdOffsetInRequest(command: header.command), offset + 16 <= packet.count {
            if let treeIdentity {
                requestFileId = SMBFileIdLedgerKey(packet: packet, offset: offset, treeIdentity: treeIdentity)
            } else {
                requestFileId = nil
            }
        } else {
            requestFileId = nil
        }
        if case .request(let responseProtectionPolicy) = target {
            activePostAuthRequestRecords[identity] = SMBSessionActiveRequestRecord(
                identity: identity,
                command: header.command,
                sessionId: header.sessionId,
                treeId: header.treeId,
                fileId: requestFileId,
                cleanupKey: cleanupKey,
                treeIdentity: treeIdentity,
                cleanupTreeIdentity: cleanupTreeIdentity,
                cleanupDeadlines: cleanupDeadlines,
                creditCancellationToken: creditCancellationToken,
                cleanupTimeoutTask: cleanupTimeoutTask,
                cleanupTimeoutIdentity: cleanupTimeoutIdentity,
                maximumCreditCharge: maximumCreditCharge,
                longPoll: longPoll,
                requestTimeoutPolicy: requestTimeoutPolicy,
                responseProtectionPolicy: responseProtectionPolicy,
                operationDeadline: SMBOperationDeadline.operationContext?.deadline
            )
        }

        var reservedCharge: UInt16 = 0
        do {
            reservedCharge = try await claimOrReserveCredit(
                packet,
                header: header,
                generation: generation,
                creditReservation: creditReservation,
                treeIdentity: treeIdentity,
                requestIdentity: identity,
                cancellationToken: creditCancellationToken
            )
            let settledCancellationToken = activePostAuthRequestRecords[identity]?.creditCancellationToken
            updateActivePostAuthRecord(identity) {
                $0.credit = .reserved(maximumCharge: maximumCreditCharge)
            }
            var preparedPacket = packet
            applyCreditRequest(to: &preparedPacket)
            guard isGenerationActive(generation) else {
                await refundCredit(charge: reservedCharge)
                updateActivePostAuthRecord(identity) {
                    $0.caller = .transportError
                    $0.send = .neverSubmitted
                    $0.credit = .refunded
                }
                throw wireFailure ?? SMBTransportError.connectionClosed
            }
            do {
                try validateTreeAdmission(
                    treeId: header.treeId,
                    command: header.command,
                    operation: admissionOperationName(
                        isTransfer: target.isTransfer,
                        command: header.command,
                        responseLabel: responseLabel
                    ),
                    owner: identity,
                    cleanupTreeIdentity: cleanupTreeIdentity
                )
            } catch {
                await refundCredit(charge: reservedCharge)
                updateActivePostAuthRecord(identity) { $0.credit = .refunded }
                throw error
            }
            let cancelledBeforeRoute = cancelledBeforeEnqueue.remove(identity) != nil
            if cancelledBeforeRoute || (!target.isTransfer && Task.isCancelled) {
                await refundCredit(charge: reservedCharge)
                let cleanupRetiredForDeadline = retireCleanupFileIdForDeadlineIfNeeded(cleanupKey, owner: identity)
                updateActivePostAuthRecord(identity) {
                    $0.caller = cleanupRetiredForDeadline ? .timedOut : .cancelled
                    $0.send = .neverSubmitted
                    $0.credit = .refunded
                    $0.cleanupTimeoutTask?.cancel()
                    $0.cleanupTimeoutTask = nil
                    $0.cleanupTimeoutIdentity = nil
                }
                reclaimActivePostAuthRequestRecordIfEligible(identity)
                await completeReadyOperationBarriers()
                if let cleanupKey, !cleanupRetiredForDeadline {
                    transitionCleanupLedger(cleanupKey, owner: identity, .abandonUnsent)
                }
                throw CancellationError()
            }
            updateActivePostAuthRecord(identity) {
                $0.credit = .prepared(maximumCharge: maximumCreditCharge, actualCharge: reservedCharge)
                $0.queuedRequestOwned = true
            }
            if case .transfer(let transferTicket) = target {
                queuedPostAuthRequests.append(SMBQueuedPostAuthRequest(
                    identity: identity,
                    packet: preparedPacket,
                    command: header.command,
                    sessionId: header.sessionId,
                    treeId: header.treeId,
                    generation: generation,
                    responseLabel: responseLabel,
                    longPoll: longPoll,
                    requestTimeoutPolicy: requestTimeoutPolicy,
                    cleanupKey: cleanupKey,
                    treeIdentity: treeIdentity,
                    cleanupTreeIdentity: cleanupTreeIdentity,
                    cleanupDeadlines: cleanupDeadlines,
                    creditCancellationToken: settledCancellationToken,
                    reservedCharge: reservedCharge,
                    completionTarget: .transfer(transferTicket),
                    sendKind: sendKind
                ))
                resumeSatisfiedTestingCountWaiters()
                SMBPerfLog.line(
                    "[wire] queued session=\(diagnosticSessionId) request=\(identity.requestSequence) " +
                        "command=\(header.command) label=\(responseLabel)"
                )
                startSenderLoopIfNeeded(generation: generation)
                return nil
            }
            return try await withCheckedThrowingContinuation { continuation in
                queuedPostAuthRequests.append(SMBQueuedPostAuthRequest(
                    identity: identity,
                    packet: preparedPacket,
                    command: header.command,
                    sessionId: header.sessionId,
                    treeId: header.treeId,
                    generation: generation,
                    responseLabel: responseLabel,
                    longPoll: longPoll,
                    requestTimeoutPolicy: requestTimeoutPolicy,
                    cleanupKey: cleanupKey,
                    treeIdentity: treeIdentity,
                    cleanupTreeIdentity: cleanupTreeIdentity,
                    cleanupDeadlines: cleanupDeadlines,
                    creditCancellationToken: settledCancellationToken,
                    reservedCharge: reservedCharge,
                    completionTarget: .transaction(continuation),
                    sendKind: sendKind
                ))
                resumeSatisfiedTestingCountWaiters()
                SMBPerfLog.line(
                    "[wire] queued session=\(diagnosticSessionId) request=\(identity.requestSequence) " +
                        "command=\(header.command) label=\(responseLabel)"
                )
                startSenderLoopIfNeeded(generation: generation)
            }
        } catch {
            if cleanupKey != nil, let hook = cleanupFileCloseCatchHookForTesting {
                await hook(identity)
            }
            let cleanupRetiredForDeadline = retireCleanupFileIdForDeadlineIfNeeded(cleanupKey, owner: identity)
            let activeRecordForError = activePostAuthRequestRecords[identity]
            let propagatedError: Error
            if softExpiredCleanupOwners.contains(identity) || cleanupRetiredForDeadline {
                propagatedError = SMBTransportError.timedOut
            } else if activeRecordForError?.messageId == nil,
                      let refusal = activeRecordForError?.admissionRefusal {
                // A File refusal only applies to an owner that never committed. Its CLOSE may
                // have been abandoned and the request committed afterwards; from then on the
                // existing drain / terminal policy (and the caller's own error) applies.
                propagatedError = refusal.callerError
            } else if let refusal = activeRecordForError?.transferOwner?.admissionRefusal {
                propagatedError = refusal.callerError
            } else if isTreeUnavailable(error) || refusedByCreditCancellation(identity),
                      let tree = activeRecordForError?.treeIdentity,
                      activeRecordForError?.cleanupTreeIdentity == nil,
                      case .some = retirementLedger.treeLifecycle[tree] {
                // A refusal of a quarantined tree: treeUnavailable from the admission check, the credit waits or the queued
                // requests failed at quarantine, or the CancellationError the credit window throws when the quarantine has
                // cancelled the request's credit token (a grant claimed but not yet accepted). This names the request's own
                // operation. A failure after admission (a lost connection, a cancellation, a timeout) keeps its own error
                // (issue 293 I).
                let operation = admissionOperationName(
                    isTransfer: target.isTransfer,
                    command: header.command,
                    responseLabel: responseLabel
                )
                propagatedError = SMBError.treeUnavailable(treeId: tree.treeId, operation: operation)
            } else {
                propagatedError = error
            }
            if activePostAuthRequestRecords[identity]?.messageId == nil,
               pendingMessageIdByIdentity[identity] == nil {
                let activeRecord = activePostAuthRequestRecords[identity]
                let isAwaitingLocalRetirementAck = activeRecord?.caller == .cancelled
                    && reservedCharge > 0
                    && activeRecord?.credit != .refunded
                updateActivePostAuthRecord(identity) {
                    if $0.caller == .pending {
                        if propagatedError is CancellationError {
                            $0.caller = cleanupRetiredForDeadline ? .timedOut : .cancelled
                        } else if propagatedError is SMBCodecError || propagatedError is SMBError {
                            $0.caller = .localRefusal
                        } else {
                            $0.caller = .transportError
                        }
                    }
                    if case .notStarted = $0.send { $0.send = .neverSubmitted }
                    $0.cleanupTimeoutTask?.cancel()
                    $0.cleanupTimeoutTask = nil
                    $0.cleanupTimeoutIdentity = nil
                    if reservedCharge == 0 {
                        if wireFailure != nil {
                            $0.credit = .discardedOnTerminal
                        } else if !$0.creditRefundPending,
                                  $0.creditCancellationToken?.hasClaimedOrAcceptedGrant != true {
                            $0.credit = .refunded
                        }
                    }
                }
                let hasOwnedWork = activePostAuthRequestRecords[identity]?.ownsSendWork ?? false
                if !isAwaitingLocalRetirementAck, !hasOwnedWork {
                    reclaimActivePostAuthRequestRecordIfEligible(identity)
                }
            }
            cancelledBeforeEnqueue.remove(identity)
            if let cleanupKey, retirementLedger.cleanupLedger[cleanupKey]?.state == .sending, !cleanupRetiredForDeadline {
                transitionCleanupLedger(cleanupKey, owner: identity, .abandonUnsent)
            }
            if cleanupKey != nil { softExpiredCleanupOwners.remove(identity) }
            cleanupCloseCreditWaitCatchHookForTesting?()
            await completeReadyOperationBarriers()
            throw propagatedError
        }
    }

    private func startSenderLoopIfNeeded(generation: UInt64) {
        guard senderLoopTask == nil,
              !queuedPostAuthRequests.isEmpty || !queuedControlSends.isEmpty else {
            return
        }
        let taskID = UUID()
        senderLoopTaskID = taskID
        senderWakeCountForTestingStorage += 1
        senderLoopStartCountForTestingStorage += 1
        SMBPerfLog.line(
            "[wire] sender_wake session=\(diagnosticSessionId) wakes=\(senderWakeCountForTestingStorage) " +
                "starts=\(senderLoopStartCountForTestingStorage)"
        )
        let task = Task(executorPreference: sessionExecutor) { [self] in
            sessionExecutor.recordExecutionContextForTesting(.senderTask)
            await runSenderLoop(taskID: taskID, generation: generation)
        }
        senderLoopTask = task
        activeSendTasks[taskID] = task
        resumeSatisfiedTestingCountWaiters()
    }

    private func failQueuedPostAuthRequest(_ item: SMBQueuedPostAuthRequest, error: Error) {
        switch item.completionTarget {
        case .transaction(let continuation):
            continuation.resume(throwing: error)
        case .transfer(let ticket):
            if let refusal = error as? SMBTransferAdmissionRefusal {
                refuseTransferRequestForAdmission(ticket, refusal: refusal)
            } else if isTreeUnavailable(error) {
                refuseTransferRequestForTree(ticket, error: error)
            } else {
                failTransferRequest(ticket, error: error)
            }
        }
    }

    /// The request had no MessageId and its credit token was cancelled: the credit window refused it for a retirement
    /// (tree quarantine, file or cleanup retirement), not for the caller's own cancellation.
    private func refusedByCreditCancellation(_ identity: SMBRequestIdentity) -> Bool {
        guard let record = activePostAuthRequestRecords[identity], record.messageId == nil else { return false }
        return record.creditCancellationToken?.isCancelled == true
    }

    private func isTreeUnavailable(_ error: Error) -> Bool {
        let underlyingError: Error
        if let refusal = error as? SMBTransferAdmissionRefusal {
            underlyingError = refusal.callerError
        } else {
            underlyingError = error
        }
        guard let error = underlyingError as? SMBError else { return false }
        if case .treeUnavailable = error { return true }
        return false
    }

    /// The `operation` of a ``SMBError/treeUnavailable(treeId:operation:)`` for a request whose log label is `responseLabel`
    /// ("CREATE response" gives "CREATE"). Every place that refuses an ordinary request for its tree names it this way, so the
    /// same refused request reads the same wherever it was stopped (issue 288).
    static func treeOperationName(responseLabel: String) -> String {
        responseLabel.hasSuffix(" response") ? String(responseLabel.dropLast(" response".count)) : responseLabel
    }

    /// The `operation` a tree admission check reports: a transfer is named by its command, as every other refusal of a
    /// transfer names it, and an ordinary request by its log label.
    private func admissionOperationName(isTransfer: Bool, command: UInt16, responseLabel: String) -> String {
        isTransfer ? transferOperationName(for: command) : Self.treeOperationName(responseLabel: responseLabel)
    }

    private func transferOperationName(for command: UInt16) -> String {
        switch command {
        case SMB2Commands.read: return "READ"
        case SMB2Commands.write: return "WRITE"
        case SMB2Commands.close: return "CLOSE"
        case SMB2Commands.flush: return "FLUSH"
        case SMB2Commands.lock: return "LOCK"
        case SMB2Commands.ioctl: return "IOCTL"
        case SMB2Commands.queryDirectory: return "QUERY_DIRECTORY"
        case SMB2Commands.changeNotify: return "CHANGE_NOTIFY"
        case SMB2Commands.setInfo: return "SET_INFO"
        case SMB2Commands.queryInfo: return "QUERY_INFO"
        default: return "SMB2 command \(command)"
        }
    }

    private func refuseTransferRequestForTree(_ ticket: SMBTransferTicket, error: Error) {
        guard let record = transferRecord(for: ticket),
              let treeIdentity = record.treeIdentity else { return }
        let operation = transferOperationName(for: record.command)
        let refusal: SMBTransferAdmissionRefusal
        if let existing = error as? SMBTransferAdmissionRefusal,
           existing.scope.matches(treeIdentity: record.treeIdentity, fileId: record.fileId) {
            refusal = existing
        } else {
            refusal = SMBTransferAdmissionRefusal(
                scope: .tree(treeIdentity),
                operation: operation,
                callerError: error
            )
        }
        refuseTransferRequestForAdmission(ticket, refusal: refusal)
    }

    private func refuseTransferRequestForAdmission(
        _ ticket: SMBTransferTicket,
        refusal: SMBTransferAdmissionRefusal
    ) {
        let now = sessionTime.now()
        if case .retirementDecision(_, let shouldStartPump) = transitionTransferRequest(
            ticket.transferIdentifier,
            .admissionRefusal(ticket, refusal, at: now)
        ), shouldStartPump {
            startTransferRetirementEffectPumpIfNeeded()
        }
        resumeSatisfiedTestingCountWaiters()
        if let state = readTransfers[ticket.transferIdentifier] {
            scheduleReadTransferDrainTimer(state)
            signalReadTransfer(state)
        } else if let state = writeTransfers[ticket.transferIdentifier] {
            scheduleWriteTransferDrainTimer(state)
            signalWriteTransfer(state)
        }
    }

    /// Runs once per CLOSE (never per READ/WRITE chunk) and scans the active records and Tree
    /// credit preparations. Both are bounded by in-flight requests (the credit window), so a
    /// FileId index was not added: it would be one more structure to keep in step with every
    /// record insert/reclaim on the chunk path. Revisit if CLOSE becomes frequent while many
    /// requests are in flight (e.g. a profile shows this scan in a directory-walk workload).
    private func beginFileCleanupIntent(
        _ fileKey: SMBFileIdLedgerKey,
        owner closingRequest: SMBRequestIdentity
    ) async {
        let callerError = Self.fileIdUnresolvedAfterClose
        var refusalRecords: [SMBSessionActiveRequestRecord] = []
        for record in activePostAuthRequestRecords.values {
            if record.identity == closingRequest { continue }
            if record.fileId != fileKey { continue }
            refusalRecords.append(record)
        }
        var reservationWaiterIdentities = Set<SMBRequestIdentity>()
        var transferPreparationIdentities = Set<SMBRequestIdentity>()
        var lateGrantRefunds: [(identity: SMBRequestIdentity, charge: UInt16)] = []
        var transferPreparationRefunds: [(identity: SMBRequestIdentity, transferIdentifier: UInt64, charge: UInt16)] = []
        var affectedTransferIdentifiers = Set<UInt64>()
        var shouldStartTransferRetirementPump = false
        let refusalTime = sessionTime.now()

        for record in refusalRecords {
            let operation = transferOperationName(for: record.command)
            let refusal = SMBTransferAdmissionRefusal(
                scope: .file(fileKey),
                operation: operation,
                callerError: callerError
            )
            if let transferOwner = record.transferOwner {
                affectedTransferIdentifiers.insert(transferOwner.handle.key.transferIdentifier)
                if let ticket = transferOwner.ticket {
                    if case .retirementDecision(_, let shouldStartPump) = transitionTransferRequest(
                        transferOwner.handle.key.transferIdentifier,
                        .admissionRefusal(ticket, refusal, at: refusalTime)
                    ), shouldStartPump {
                        shouldStartTransferRetirementPump = true
                    }
                } else {
                    if transferOwner.reservationPending {
                        transferPreparationIdentities.insert(record.identity)
                    }
                    _ = transitionTransferRequest(
                        transferOwner.handle.key.transferIdentifier,
                        .admissionRefusalPreparation(record.identity, refusal, at: refusalTime)
                    )
                }
            } else if record.messageId == nil {
                // Committed ordinary requests keep the existing drain / terminal policy.
                record.admissionRefusal = refusal
            }

            if record.creditCancellationToken != nil,
               record.transferOwner?.ticket == nil {
                reservationWaiterIdentities.insert(record.identity)
                if let lateGrant = record.creditCancellationToken?.cancel() {
                    if let transferOwner = record.transferOwner,
                       transferOwner.reservationPending {
                        transferPreparationRefunds.append((
                            record.identity,
                            transferOwner.handle.key.transferIdentifier,
                            lateGrant
                        ))
                    } else {
                        lateGrantRefunds.append((record.identity, lateGrant))
                    }
                }
            }
        }

        for (requestIdentity, preparation) in treeCreditPreparations {
            if preparation.treeIdentity != fileKey.treeIdentity { continue }
            guard let record = activePostAuthRequestRecords[requestIdentity],
                  record.fileId == fileKey else { continue }
            reservationWaiterIdentities.insert(requestIdentity)
            transferPreparationIdentities.insert(requestIdentity)
            if let lateGrant = preparation.cancellationToken.cancel() {
                if let transferIdentifier = record.transferOwner?.handle.key.transferIdentifier {
                    transferPreparationRefunds.append((requestIdentity, transferIdentifier, lateGrant))
                } else {
                    lateGrantRefunds.append((requestIdentity, lateGrant))
                }
            }
        }

        if !reservationWaiterIdentities.isEmpty {
            _ = await creditWindow.cancelWaiters(
                treeIdentity: fileKey.treeIdentity,
                requestIdentities: reservationWaiterIdentities,
                error: callerError
            )
        }

        let transferRefundIdentitySet = Set(transferPreparationRefunds.map(\.identity))
        for requestIdentity in transferPreparationIdentities
        where !transferRefundIdentitySet.contains(requestIdentity) {
            guard let transferIdentifier = activePostAuthRequestRecords[requestIdentity]?.transferOwner?.handle.key.transferIdentifier else {
                continue
            }
            _ = transitionTransferRequest(
                transferIdentifier,
                .preparationRetirementAcknowledged(requestIdentity, at: sessionTime.now())
            )
        }
        for refund in transferPreparationRefunds {
            transferRetirementRefundWorklist.append(
                SMBTransferRetirementRefundWork(
                    requestIdentity: refund.identity,
                    transferIdentifier: refund.transferIdentifier,
                    ticket: nil,
                    charge: refund.charge
                )
            )
            shouldStartTransferRetirementPump = true
        }

        for refund in lateGrantRefunds {
            await refundCredit(charge: refund.charge)
            if let record = activePostAuthRequestRecords[refund.identity], record.transferOwner == nil {
                record.credit = .refunded
                record.creditRefundPending = false
                reclaimActivePostAuthRequestRecordIfEligible(refund.identity)
            }
        }
        if shouldStartTransferRetirementPump {
            startTransferRetirementEffectPumpIfNeeded()
        }
        for transferIdentifier in affectedTransferIdentifiers {
            if let state = readTransfers[transferIdentifier] { signalReadTransfer(state) }
            if let state = writeTransfers[transferIdentifier] { signalWriteTransfer(state) }
        }
        await completeReadyOperationBarriers()
    }

    private func terminateTransferAdmissionFailure(_ ticket: SMBTransferTicket, error: Error) {
        failTransferRequest(ticket, error: error)
        failWire(error: error)
        beginSessionFaultTerminalization(cause: "post_auth_transfer_admission_failure", error: error)
    }

    /// Fault owners close synchronously, then hand the join to a distinct task so they never
    /// await a snapshot that can contain the reader/sender/send owner which found the fault.
    private func beginSessionFaultTerminalization(cause: String, error: Error) {
        terminateTransportWithoutJoin(cause: cause, diagnosticError: error, onFault: true)
        scheduleTerminalJoin(cause: cause, diagnosticError: error)
    }

    /// The sender loop drops a selected request before it takes a MessageId. A transfer request goes back to its window.
    private func returnSelectedRequestBeforeCommit(_ item: inout SMBQueuedPostAuthRequest) async {
        item.packet = nil
        if case .transfer(let ticket) = item.completionTarget {
            _ = transitionTransferRequest(
                ticket.transferIdentifier,
                .selectedPrecommitReturned(ticket, at: sessionTime.now())
            )
            await completeReadyOperationBarriers()
        }
    }

    private func runSenderLoop(taskID: UUID, generation: UInt64) async {
        sessionExecutor.recordExecutionContextForTesting(.senderLoop)
        while isGenerationActive(generation) {
            if !queuedControlSends.isEmpty {
                let control = queuedControlSends.removeFirst()
                do {
                    try await sendQueuedControl(control)
                } catch {
                    handleCancelSendFailure(error, generation: generation)
                    break
                }
                await completeReadyOperationBarriers()
                continue
            }
            guard !queuedPostAuthRequests.isEmpty else { break }
            var item = queuedPostAuthRequests.removeFirst()
            resumeSatisfiedTestingCountWaiters()
            guard item.generation == generation,
                  let activeRecord = activePostAuthRequestRecords[item.identity],
                  activeRecord.caller == .pending,
                  case .notStarted = activeRecord.send else {
                continue
            }
            if case .transfer(let ticket) = item.completionTarget {
                _ = transitionTransferRequest(ticket.transferIdentifier, .selectedPrecommit(ticket))
            }

            // Synchronous on purpose: the stop check, MID allocation and send ownership stay in one
            // actor turn. Only the retired path suspends (credit refund), and it never commits.
            if retireStoppedTransferRequestBeforeCommit(item) {
                await returnSelectedRequestBeforeCommit(&item)
                continue
            }

            if let hook = senderPrecommitAdmissionHookForTesting {
                await hook(item.command)
            }

            if retireStoppedTransferRequestBeforeCommit(item) {
                await returnSelectedRequestBeforeCommit(&item)
                continue
            }
            guard activeRecord.caller == .pending,
                  case .notStarted = activeRecord.send,
                  var packet = item.packet else {
                await returnSelectedRequestBeforeCommit(&item)
                continue
            }

            var committedMessageId: UInt64?
            do {
#if DEBUG
                if let hook = postAuthPacketMutationHookForTesting {
                    packet = hook(item.command, packet)
                }
#endif
                // Scope and generation admission are repeated at the final actor turn before
                // MID allocation. A local refusal therefore cannot leave a sequence hole.
                guard item.command == activeRecord.command,
                      item.sessionId == activeRecord.sessionId,
                      item.treeId == activeRecord.treeId else {
                    throw SMBCodecError.invalidValue("post-auth request descriptor scope changed before commit")
                }
                if let registeredFileId = activeRecord.fileId {
                    guard let offset = Self.fileIdOffsetInRequest(command: activeRecord.command),
                          offset + 16 <= packet.count,
                          let treeIdentity = activeRecord.treeIdentity,
                          SMBFileIdLedgerKey(packet: packet, offset: offset, treeIdentity: treeIdentity) == registeredFileId else {
                        throw SMBCodecError.invalidValue("post-auth request FileId changed before commit")
                    }
                }
                if let deadlines = item.cleanupDeadlines, sessionTime.now() >= deadlines.softAt {
                    retireCleanupBeforeCommit(identity: item.identity, record: activeRecord)
                    throw SMBTransportError.timedOut
                }
                let isTransferAdmission: Bool
                if case .transfer = item.completionTarget {
                    isTransferAdmission = true
                } else {
                    isTransferAdmission = false
                }
                let admissionOperation = admissionOperationName(
                    isTransfer: isTransferAdmission,
                    command: activeRecord.command,
                    responseLabel: item.responseLabel
                )
                try validateTreeAdmission(
                    treeId: item.treeId,
                    command: item.command,
                    operation: admissionOperation,
                    owner: item.identity,
                    cleanupTreeIdentity: item.cleanupTreeIdentity,
                    admittedTreeIdentity: activeRecord.treeIdentity,
                    typedTransferRefusal: isTransferAdmission
                )
                try validateFileIdAdmission(
                    packet: packet,
                    command: activeRecord.command,
                    cleanupKey: activeRecord.cleanupKey,
                    treeIdentity: activeRecord.treeIdentity,
                    operation: admissionOperation,
                    typedTransferRefusal: isTransferAdmission
                )
                guard isGenerationActive(generation) else {
                    throw wireFailure ?? SMBTransportError.connectionClosed
                }
                guard activeRecord.caller == .pending,
                      case .notStarted = activeRecord.send else {
                    throw CancellationError()
                }
                let selectedMessageId = commitNextMessageId(charge: item.reservedCharge)
                committedMessageId = selectedMessageId
                if case .transfer(let ticket) = item.completionTarget {
                    item.packet = nil
                    _ = transitionTransferRequest(
                        ticket.transferIdentifier,
                        .wireCommitted(ticket, messageId: selectedMessageId, charge: item.reservedCharge)
                    )
                } else {
                    updateActivePostAuthRecord(item.identity) {
                        $0.send = .committed(messageId: selectedMessageId, charge: item.reservedCharge)
                        $0.credit = .committed(actualCharge: item.reservedCharge)
                        $0.wire = .waiting
                        $0.queuedRequestOwned = false
                        $0.originalSendOwned = true
                    }
                    activeRecord.messageId = selectedMessageId
                }
                Self.patchMessageId(&packet, to: selectedMessageId)
                item.packet = nil
                let pending = SMBPendingResponse(
                    requestIdentity: item.identity,
                    generation: generation,
                    label: item.responseLabel,
                    longPoll: activeRecord.longPoll,
                    requestTimeoutPolicy: activeRecord.requestTimeoutPolicy,
                    responseProtectionPolicy: activeRecord.responseProtectionPolicy,
                    expectedCommand: item.command,
                    expectedSessionId: item.sessionId,
                    expectedTreeId: item.treeId,
                    completionTarget: item.completionTarget,
                    sendTask: nil,
                    timeoutTask: nil,
                    timeoutIdentity: nil,
                    sendPhase: .sending,
                    cancellationRequested: false,
                    continuationResumed: false,
                    cleanupFileId: activeRecord.cleanupKey,
                    cleanupTreeIdentity: activeRecord.cleanupTreeIdentity,
                    cleanupDeadlines: activeRecord.cleanupDeadlines,
                    cleanupTimeoutTask: activeRecord.cleanupTimeoutTask,
                    cleanupTimeoutIdentity: activeRecord.cleanupTimeoutIdentity,
                    usesSenderLoop: true
                )
                pendingResponses[selectedMessageId] = pending
                SMBPerfLog.line(
                    "[wire] commit session=\(diagnosticSessionId) request=\(item.identity.requestSequence) " +
                        "message_id=\(selectedMessageId) charge=\(item.reservedCharge) " +
                        "command=\(item.command) label=\(item.responseLabel)"
                )
                startReaderIfNeeded(generation: generation)
                if failNextPostAuthFrameBuildForTestingStorage {
                    failNextPostAuthFrameBuildForTestingStorage = false
                    throw SMBCodecError.invalidValue("injected post-auth frame build failure")
                }

                switch item.sendKind {
                case .signed:
                    try await sendSigned(
                        packet,
                        messageId: selectedMessageId,
                        generation: generation,
                        preparedCreditCharge: item.reservedCharge,
                        creditRequestAlreadyApplied: true
                    )
                case .validateNegotiate(let encrypt):
                    try await sendValidateNegotiateSigned(
                        packet,
                        messageId: selectedMessageId,
                        encrypt: encrypt,
                        generation: generation,
                        preparedCreditCharge: item.reservedCharge,
                        creditRequestAlreadyApplied: true
                    )
                }
                senderFrameCountForTestingStorage += 1
                SMBPerfLog.line(
                    "[wire] sender_frame session=\(diagnosticSessionId) " +
                        "frames=\(senderFrameCountForTestingStorage) message_id=\(selectedMessageId)"
                )
                await sendDidSucceed(messageId: selectedMessageId, generation: generation)
                await completeReadyOperationBarriers()
                if case .transfer(let ticket) = item.completionTarget {
                    transferSendOwnerFinished(ticket)
                }
                resumeSatisfiedTestingCountWaiters()
            } catch {
                if let messageId = committedMessageId {
                    SMBPerfLog.line(
                        "[wire] send_failed session=\(diagnosticSessionId) message_id=\(messageId) " +
                            "error=\(Self.diagnosticError(error))"
                    )
                    failWire(error: error)
                    beginSessionFaultTerminalization(cause: "post_auth_send_failure", error: error)
                    break
                }
                let transferAdmissionRefusal = error as? SMBTransferAdmissionRefusal
                let callerError = transferAdmissionRefusal?.callerError ?? error
                let precommitCaller: SMBRequestCallerState
                if callerError is CancellationError {
                    precommitCaller = .cancelled
                } else if callerError is SMBCodecError || transferAdmissionRefusal != nil {
                    precommitCaller = .localRefusal
                } else {
                    precommitCaller = .transportError
                }
                if case .transfer(let ticket) = item.completionTarget {
                    _ = transitionTransferRequest(
                        ticket.transferIdentifier,
                        .precommitRejected(ticket, caller: precommitCaller)
                    )
                } else {
                    updateActivePostAuthRecord(item.identity) {
                        $0.caller = precommitCaller
                        $0.send = .neverSubmitted
                        $0.queuedRequestOwned = false
                        $0.cleanupTimeoutTask?.cancel()
                        $0.cleanupTimeoutTask = nil
                        $0.cleanupTimeoutIdentity = nil
                    }
                }
                await returnSelectedRequestBeforeCommit(&item)
                if let cleanupKey = item.cleanupKey {
                    transitionCleanupLedger(cleanupKey, owner: item.identity, .abandonUnsent)
                }
                let transferTicket: SMBTransferTicket?
                if case .transfer(let ticket) = item.completionTarget {
                    transferTicket = ticket
                } else {
                    transferTicket = nil
                }
                if let transferTicket {
                    if let transferAdmissionRefusal {
                        refuseTransferRequestForAdmission(transferTicket, refusal: transferAdmissionRefusal)
                    } else if isTreeUnavailable(error) {
                        refuseTransferRequestForTree(transferTicket, error: error)
                    } else {
                        terminateTransferAdmissionFailure(transferTicket, error: error)
                        await creditFailureTask?.value
                    }
                }
                if transferTicket == nil {
                    await refundCredit(charge: item.reservedCharge)
                    updateActivePostAuthRecord(item.identity) { $0.credit = .refunded }
                    failQueuedPostAuthRequest(item, error: error)
                }
                reclaimActivePostAuthRequestRecordIfEligible(item.identity)
                await completeReadyOperationBarriers()
                resumeSatisfiedTestingCountWaiters()
            }
        }
        if senderLoopTaskID == taskID {
            senderLoopTask = nil
            senderLoopTaskID = nil
            senderLoopExitCountForTestingStorage += 1
            SMBPerfLog.line(
                "[wire] sender_exit session=\(diagnosticSessionId) exits=\(senderLoopExitCountForTestingStorage)"
            )
            activeSendTasks.removeValue(forKey: taskID)
            resumeSatisfiedTestingCountWaiters()
            // A terminal transition or an enqueue racing with the idle edge can leave new
            // work visible after the loop releases its running flag. Recheck in this same
            // actor turn and start one replacement loop if needed.
            if isGenerationActive(generation) {
                startSenderLoopIfNeeded(generation: generation)
            }
        } else {
            activeSendTasks.removeValue(forKey: taskID)
        }
    }

    /// The transfer driver can stop while the sender loop is suspended in an earlier send.
    /// Recheck that actor-owned stop state at the final turn before allocating a MID.
    private func retireStoppedTransferRequestBeforeCommit(_ item: SMBQueuedPostAuthRequest) -> Bool {
        guard case .transfer(let ticket) = item.completionTarget else { return false }
        let readState = readTransfers[ticket.transferIdentifier]
        let writeState = writeTransfers[ticket.transferIdentifier]
        let isStopped: Bool
        if let readState {
            isStopped = readState.window.isStopped
        } else if let writeState {
            isStopped = writeState.window.isStopped
        } else {
            return false
        }
        guard isStopped else { return false }
        switch retireUnsentTransferRequest(ticket) {
        case .retiredLocally, .alreadyRetired:
            return true
        case .committedNeedsWireDrain:
            return false
        }
    }

    private func sendQueuedControl(_ control: SMBQueuedControlSend) async throws {
        guard control.generation == control.requestIdentity.generation,
              let messageId = messageId(for: control.requestIdentity),
              var pending = pendingResponses[messageId],
              pending.generation == control.generation,
              let activeRecord = activePostAuthRequestRecords[control.requestIdentity] else {
            return
        }
        guard activeRecord.wire != .finalAccepted, !pending.finalSeen else {
            let controlOwnerReleasedAt = sessionTime.now()
            pending.cancelQueued = false
            activeRecord.unselectedControlOwned = false
            pendingResponses[messageId] = pending
            completeOperationBarrierIfWireWorkIsComplete(for: control.requestIdentity)
            completeOrdinaryDrainIfReady(messageId: messageId, conditionCompletedAt: controlOwnerReleasedAt)
            return
        }
        pending.cancelQueued = false
        pending.cancelSendOwned = true
        activeRecord.unselectedControlOwned = false
        activeRecord.selectedCancelOwned = true
        pendingResponses[messageId] = pending
        let target: SMB2Cancel.Target
        if let asyncId = pending.asyncId {
            target = .async(messageId: messageId, asyncId: asyncId)
        } else {
            target = .sync(messageId: messageId)
        }
        guard try await sendCancelWithoutGate(target: target, generation: control.generation) else { return }
        guard isGenerationActive(control.generation) else { return }
        let cancelOwnerRecoveredAt = sessionTime.now()
        senderFrameCountForTestingStorage += 1
        SMBPerfLog.line(
            "[wire] sender_frame session=\(diagnosticSessionId) " +
                "frames=\(senderFrameCountForTestingStorage) cancel_target=\(messageId)"
        )
        guard isGenerationActive(control.generation),
              var current = pendingResponses[messageId],
              current.requestIdentity == control.requestIdentity,
              let currentRecord = activePostAuthRequestRecords[control.requestIdentity] else {
            return
        }
        if let deadline = currentRecord.wireDrainDeadline, cancelOwnerRecoveredAt >= deadline {
            current.wireDrainExpired = true
            currentRecord.wire = .sessionTerminal
            if let timerIdentity = currentRecord.wireDrainTimerIdentity {
                terminalWireDrainTimerIdentities.insert(timerIdentity)
            }
            pendingResponses[messageId] = current
            beginWireDrainTerminalization(
                timerIdentity: currentRecord.wireDrainTimerIdentity,
                cause: "wire_drain_cancel_owner_after_deadline",
                error: SMBTransportError.timedOut
            )
            return
        }
        current.cancelSendOwned = false
        currentRecord.selectedCancelOwned = false
        pendingResponses[messageId] = current
        completeOperationBarrierIfWireWorkIsComplete(for: control.requestIdentity)
        completeOrdinaryDrainIfReady(messageId: messageId, conditionCompletedAt: cancelOwnerRecoveredAt)
    }

    private func cancelPostAuthRequest(identity: SMBRequestIdentity) async {
        guard let record = activePostAuthRequestRecords[identity] else { return }
        // A READ / WRITE transfer request is cancelled by its window (`stopRead/WriteTransferForCancellation`), and the
        // sender loop retires its unsent tickets without touching the wire or the session. Only the transactions'
        // cancellation handlers (and `cancelPostAuthRequestForTesting` with a transaction) call this. Cancelling a
        // transfer here would fail the whole wire with CancellationError, which issue 188 rules out for every fault path
        // (issue 254).
        guard record.transferOwner == nil else {
            preconditionFailure("cancelPostAuthRequest is for transactions; transfer requests are cancelled by their window")
        }
        if let index = queuedPostAuthRequests.firstIndex(where: { $0.identity == identity }) {
            let item = queuedPostAuthRequests.remove(at: index)
            guard case .transaction(let continuation) = item.completionTarget else {
                preconditionFailure("a transaction's record queued a transfer request")
            }
            resumeSatisfiedTestingCountWaiters()
            cancelledBeforeEnqueue.remove(identity)
            updateActivePostAuthRecord(identity) {
                $0.caller = .cancelled
                $0.send = .neverSubmitted
                $0.queuedRequestOwned = false
            }
            continuation.resume(throwing: CancellationError())
            if let cleanupKey = item.cleanupKey {
                transitionCleanupLedger(cleanupKey, owner: item.identity, .abandonUnsent)
            }
            await refundCredit(charge: item.reservedCharge)
            updateActivePostAuthRecord(identity) { $0.credit = .refunded }
            reclaimActivePostAuthRequestRecordIfEligible(identity)
            await completeReadyOperationBarriers()
            return
        }
        guard let messageId = messageId(for: identity),
              var pending = pendingResponses[messageId] else {
            updateActivePostAuthRecord(identity) { $0.caller = .cancelled }
            cancelledBeforeEnqueue.insert(identity)
            return
        }
        guard pending.usesSenderLoop,
              pending.generation == identity.generation,
              let activeRecord = activePostAuthRequestRecords[identity] else { return }
        guard !pending.continuationResumed, activeRecord.caller == .pending else { return }
        pending.cancellationRequested = true
        activeRecord.caller = .cancelled
        pending.timeoutTask?.cancel()
        pending.timeoutTask = nil
        pending.timeoutIdentity = nil
        pending.continuationResumed = true
        resolvePendingCompletion(pending.completionTarget, with: .failure(CancellationError()))
        let cancelAt = sessionTime.now()
        if activeRecord.wireDrainDeadline == nil {
            let graceDeadline = cancelAt.advanced(by: wireDrainGrace)
            let deadline: ContinuousClock.Instant
            if let operationDeadline = activeRecord.operationDeadline {
                deadline = min(graceDeadline, operationDeadline)
            } else {
                deadline = graceDeadline
            }
            let timerIdentity = UUID()
            pending.wireDrainDeadline = deadline
            pending.wireDrainIdentity = timerIdentity
            activeRecord.wireDrainDeadline = deadline
            activeRecord.wireDrainTimerIdentity = timerIdentity
            let timerTask = startWireDrainTimer(
                requestIdentity: identity,
                messageId: messageId,
                generation: identity.generation,
                timerIdentity: timerIdentity,
                deadline: deadline
            )
            pending.wireDrainTask = timerTask
            activeRecord.wireDrainTask = timerTask
        }
        pendingResponses[messageId] = pending
        if ordinaryCancellationTombstoneCount > Self.maxCancellationTombstones {
            beginSessionFaultTerminalization(
                cause: "cancel_tombstone_limit",
                error: SMBCodecError.invalidValue("SMB cancelled request tombstone limit exceeded")
            )
            return
        }
        if activeRecord.wire != .finalAccepted, !pending.finalSeen, !activeRecord.unselectedControlOwned {
            pending.cancelQueued = true
            activeRecord.unselectedControlOwned = true
            queuedControlSends.append(SMBQueuedControlSend(
                requestIdentity: identity,
                generation: identity.generation
            ))
        }
        pendingResponses[messageId] = pending
        startSenderLoopIfNeeded(generation: identity.generation)
        completeOrdinaryDrainIfReady(messageId: messageId, conditionCompletedAt: cancelAt)
        await completeReadyOperationBarriers()
    }

    private func startWireDrainTimer(
        requestIdentity: SMBRequestIdentity,
        messageId: UInt64,
        generation: UInt64,
        timerIdentity: UUID,
        deadline: ContinuousClock.Instant
    ) -> Task<Void, Never> {
        let delay = max(.zero, sessionTime.now().duration(to: deadline))
        let sleep = sessionTime.sleep
        let executor = sessionExecutor
        return Task(executorPreference: executor) { [weak self] in
            do {
                try await sleep(delay)
            } catch {
                return
            }
            executor.recordExecutionContextForTesting(.wireDrainTimerWake)
            await self?.wireDrainDeadlineDidFire(
                requestIdentity: requestIdentity,
                messageId: messageId,
                generation: generation,
                timerIdentity: timerIdentity
            )
        }
    }

    private func wireDrainDeadlineDidFire(
        requestIdentity: SMBRequestIdentity,
        messageId: UInt64,
        generation: UInt64,
        timerIdentity: UUID
    ) {
        guard isGenerationActive(generation),
              var pending = pendingResponses[messageId],
              pending.requestIdentity == requestIdentity,
              pending.generation == generation,
              let activeRecord = activePostAuthRequestRecords[requestIdentity],
              activeRecord.wireDrainTimerIdentity == timerIdentity,
              let deadline = activeRecord.wireDrainDeadline else {
            return
        }
        let now = sessionTime.now()
        if now < deadline {
            let timerTask = startWireDrainTimer(
                requestIdentity: requestIdentity,
                messageId: messageId,
                generation: generation,
                timerIdentity: timerIdentity,
                deadline: deadline
            )
            pending.wireDrainTask = timerTask
            activeRecord.wireDrainTask = timerTask
            pendingResponses[messageId] = pending
            return
        }
        pending.wireDrainExpired = true
        activeRecord.wire = .sessionTerminal
        terminalWireDrainTimerIdentities.insert(timerIdentity)
        pendingResponses[messageId] = pending
        beginWireDrainTerminalization(
            timerIdentity: timerIdentity,
            cause: "wire_drain_deadline",
            error: SMBTransportError.timedOut
        )
    }

    private func completeOrdinaryDrainIfReady(
        messageId: UInt64,
        conditionCompletedAt: ContinuousClock.Instant
    ) {
        // Most requests reach this check once after send completion, before their final
        // response exists. Inspect that flag before copying the large pending value.
        guard pendingResponses[messageId]?.finalSeen == true else { return }
        guard var pending = pendingResponses[messageId],
              pending.usesSenderLoop,
              pending.finalSeen,
              pending.sendPhase == .sent,
              !pending.cancelQueued,
              !pending.cancelSendOwned,
              let activeRecord = activePostAuthRequestRecords[pending.requestIdentity],
              activeRecord.wire == .finalAccepted,
              activeRecord.send == .fullySent,
              !activeRecord.unselectedControlOwned,
              !activeRecord.originalSendOwned,
              !activeRecord.selectedCancelOwned else {
            return
        }
        if let deadline = activeRecord.wireDrainDeadline {
            guard conditionCompletedAt < deadline else {
                pending.wireDrainExpired = true
                activeRecord.wire = .sessionTerminal
                if let timerIdentity = activeRecord.wireDrainTimerIdentity {
                    terminalWireDrainTimerIdentities.insert(timerIdentity)
                }
                pendingResponses[messageId] = pending
                beginWireDrainTerminalization(
                    timerIdentity: activeRecord.wireDrainTimerIdentity,
                    cause: "wire_drain_owner_after_deadline",
                    error: SMBTransportError.timedOut
                )
                return
            }
            pending.wireDrainCompleted = true
            activeRecord.wireDrainTask?.cancel()
            activeRecord.wireDrainTask = nil
            activeRecord.wireDrainTimerIdentity = nil
            activeRecord.wireDrainDeadline = nil
            pending.wireDrainTask?.cancel()
            pending.wireDrainTask = nil
            pending.wireDrainIdentity = nil
            pending.wireDrainDeadline = nil
        }
        pendingResponses[messageId] = pending
        if let frame = pending.acceptedFinalFrame,
           let status = pending.acceptedFinalStatus {
            finishAcceptedFinal(of: pending, messageId: messageId, frame: frame, status: status)
            if !hasReaderEligibleResponseOutstanding {
                makeReaderDormantIfIdle(generation: pending.generation)
            }
        }
    }

    private func finishWireDrainTerminalization(timerTask: Task<Void, Never>?, timerIdentity: UUID?) {
        timerTask?.cancel()
        if let timerIdentity { terminalWireDrainTimerIdentities.remove(timerIdentity) }
        wireDrainTerminalizationCountForTestingStorage += 1
        resumeSatisfiedTestingCountWaiters()
    }

    private func beginWireDrainTerminalization(timerIdentity: UUID?, cause: String, error: Error) {
        let timerTask = timerIdentity.flatMap { identity in
            activePostAuthRequestRecords.values.first(where: { $0.wireDrainTimerIdentity == identity })?.wireDrainTask
        }
        if let timerIdentity,
           let identity = activePostAuthRequestRecords.first(where: { $0.value.wireDrainTimerIdentity == timerIdentity })?.key {
            updateActivePostAuthRecord(identity) { $0.wire = .sessionTerminal }
        }
        terminateTransportWithoutJoin(cause: cause, diagnosticError: error, onFault: true)
        scheduleTerminalJoin(cause: cause, diagnosticError: error) { [self] in
            await finishWireDrainTerminalization(timerTask: timerTask, timerIdentity: timerIdentity)
        }
    }

    // The MessageId offset (24) is written here as a number, as the signature offset (48..<64) is in
    // `SMBSessionCrypto.swift`. When a path that rebuilds headers is added, move the offsets and this patch to `SMB2Header`
    // (a separate commit that changes nothing; smoke once, since it touches signing) and warn on the short packet that this
    // passes through untouched (issue 151). The wire layout is fixed, and no misplaced offset has been found.
    private static func patchMessageId(_ packet: inout [UInt8], to messageId: UInt64) {
        guard packet.count >= SMB2Header.encodedSize else { return }
        for byteIndex in 0..<MemoryLayout<UInt64>.size {
            packet[24 + byteIndex] = UInt8(truncatingIfNeeded: messageId >> (byteIndex * 8))
        }
    }

    private func requireRequestIdentity(generation: UInt64) throws -> SMBRequestIdentity {
        guard let identity = makeRequestIdentity(generation: generation) else { throw Self.requestSequenceExhausted }
        return identity
    }

    private static var requestSequenceExhausted: SMBCodecError {
        .invalidValue("SMB request sequence exhausted")
    }

    private func makeRequestIdentity(generation: UInt64) -> SMBRequestIdentity? {
        guard nextRequestSequence < UInt64.max else { return nil }
        nextRequestSequence += 1
        return SMBRequestIdentity(
            sessionInstance: sessionInstanceIdentity,
            generation: generation,
            requestSequence: nextRequestSequence
        )
    }

    private func registerTreeIdentity(treeId: UInt32) -> SMBTreeIdentity {
        retirementLedger.registerTreeIdentity(
            treeId: treeId,
            sessionInstance: sessionInstanceIdentity,
            generation: Self.initialWireGeneration
        )
    }

    func treeIdentity(treeId: UInt32) -> SMBTreeIdentity? {
        retirementLedger.treeIdentityByTreeId[treeId]
    }

    func ensureTreeIdentity(treeId: UInt32) -> SMBTreeIdentity? {
        if let identity = retirementLedger.treeIdentityByTreeId[treeId] { return identity }
        guard isGenerationActive(Self.initialWireGeneration) else { return nil }
        return registerTreeIdentity(treeId: treeId)
    }

    /// The identity a request on `treeId` runs under, or nil when the TreeId is not a tree of this session.
    private func connectedTreeIdentity(treeId: UInt32) -> SMBTreeIdentity? {
        switch unconnectedTreeIds {
        case .refuse:
            retirementLedger.treeIdentityByTreeId[treeId]
        case .registerOnFirstUse:
            ensureTreeIdentity(treeId: treeId)
        }
    }

    func registerFacade(
        owner: SMBFacadeOwner,
        parent: SMBFacadeOwner? = nil
    ) async {
        await operationLifecycle.registerFacade(owner, parent: parent, sessionExecutor: sessionExecutor)
    }

    func retireFacade(owner: SMBFacadeOwner) async {
        await operationLifecycle.retireFacade(owner)
    }

    func operationLifecycleRecordCountsForTesting() async -> (
        facades: Int,
        leases: Int,
        barriers: Int,
        closeWorkers: Int,
        activeTrees: Int,
        parentRecords: Int,
        executorRecords: Int,
        retiredFacades: Int
    ) {
        let lifecycle = await operationLifecycle.recordCountsForTesting()
        return (
            lifecycle.facades,
            lifecycle.leases,
            lifecycle.barriers,
            lifecycle.closeWorkers,
            retirementLedger.treeIdentityByTreeId.count,
            lifecycle.parentRecords,
            lifecycle.executorRecords,
            lifecycle.retiredFacades
        )
    }

    func setOperationBarrierEvaluationHookForTesting(
        _ hook: @escaping @Sendable (SMBFacadeOwner, Bool) async -> Void
    ) async {
        await operationLifecycle.setBarrierEvaluationHookForTesting(hook)
    }

    private func beginTreeRequestBarrier(
        _ requestIdentity: SMBRequestIdentity,
        tree: SMBTreeIdentity,
        owner: SMBFacadeOwner,
        kind: SMBOperationBarrierKind,
        requiresPendingResponse: Bool
    ) async {
        guard operationBarrierByRequest[requestIdentity] == nil else { return }
        let receipt = await operationLifecycle.beginBarrier(owner: owner, kind: kind)
        let stillOwned: Bool
        if requiresPendingResponse {
            let messageId = activePostAuthRequestRecords[requestIdentity]?.messageId
                ?? pendingMessageIdByIdentity[requestIdentity]
            if let messageId, let pending = pendingResponses[messageId] {
                if let record = activePostAuthRequestRecords[requestIdentity] {
                    stillOwned = record.treeIdentity == tree
                        && pending.requestIdentity == requestIdentity
                        && pending.expectedTreeId == tree.treeId
                        && pending.cleanupTreeIdentity == nil
                } else {
                    stillOwned = false
                }
            } else {
                stillOwned = false
            }
        } else if let preparation = treeCreditPreparations[requestIdentity],
                  preparation.treeIdentity == tree {
            stillOwned = true
        } else if let record = activePostAuthRequestRecords[requestIdentity],
                  record.treeIdentity == tree,
                  record.cleanupTreeIdentity == nil {
            stillOwned = record.holdsTreeWork
        } else {
            stillOwned = false
        }
        guard stillOwned, operationBarrierByRequest[requestIdentity] == nil else {
            await operationLifecycle.completeBarrier(receipt)
            return
        }
        operationBarrierByRequest[requestIdentity] = receipt
    }

    private func completeOperationBarrierIfWireWorkIsComplete(
        for requestIdentity: SMBRequestIdentity,
        progress: SMBOperationBarrierProgress = .stateChanged
    ) {
        guard operationBarrierByRequest[requestIdentity] != nil else { return }
        let workIsComplete: Bool
        if case .terminalJoinCompleted = progress {
            workIsComplete = true
        } else if let record = activePostAuthRequestRecords[requestIdentity] {
            guard record.outstandingCreditGrantAcknowledgements == 0,
                  !record.creditRefundPending,
                  record.transferOwner?.retirementReceipt?.isComplete != false,
                  !record.ownsSendWork,
                  treeCreditPreparations[requestIdentity] == nil,
                  pendingMessageIdByIdentity[requestIdentity] == nil else {
                return
            }
            switch record.send {
            case .neverSubmitted:
                workIsComplete = record.caller != .pending
                    && record.messageId == nil
                    && (record.credit == .refunded || record.credit == .notApplicable)
            case .fullySent:
                workIsComplete = record.wire == .finalAccepted
                    && record.originalSendOwnerRecoveredAt != nil
                    && (record.cleanupDeadlines == nil || record.fullSendCompletedAt != nil)
                    && record.wireDrainDeadline == nil
                    && record.wireDrainTimerIdentity == nil
            case .notStarted, .committed, .failed:
                workIsComplete = false
            }
        } else if case .precommitRetirementSettled = progress {
            workIsComplete = treeCreditPreparations[requestIdentity] == nil
                && pendingMessageIdByIdentity[requestIdentity] == nil
        } else {
            workIsComplete = false
        }
        guard workIsComplete,
              let receipt = operationBarrierByRequest.removeValue(forKey: requestIdentity) else {
            return
        }
        completedOperationBarriers.append(receipt)
    }

    private func completeReadyOperationBarriers() async {
        guard !completedOperationBarriers.isEmpty else { return }
        let receipts = completedOperationBarriers
        completedOperationBarriers.removeAll(keepingCapacity: true)
        for receipt in receipts {
            await operationLifecycle.completeBarrier(receipt)
        }
    }

    func acquireOperationLease(
        owner: SMBFacadeOwner,
        tree: SMBTreeIdentity?
    ) async -> SMBOperationLease? {
        if let tree, case .some = retirementLedger.treeLifecycle[tree] { return nil }
        let sessionIdentity = SMBSessionIncarnationIdentity(
            sessionInstance: sessionInstanceIdentity,
            generation: Self.initialWireGeneration
        )
        return await operationLifecycle.acquire(owner: owner, session: sessionIdentity, tree: tree)
    }

    func releaseOperationLease(_ lease: SMBOperationLease) async {
        await operationLifecycle.release(lease)
    }

    func closeFacade(
        owner: SMBFacadeOwner,
        joinEvenInsideLease: Bool = false,
        sessionCloseBarrierDeadline: Bool = false,
        cleanup: @escaping @Sendable () async -> SMBOperationCloseOutcome
    ) async -> SMBOperationCloseDisposition {
        let timeoutTask: Task<Void, Never>?
        var isWaitingForBarrier = false
        if sessionCloseBarrierDeadline {
            await operationLifecycle.stopAdmission(owner)
            isWaitingForBarrier = await operationLifecycle.hasBlockedWork(owner: owner)
        }
        if isWaitingForBarrier {
            let deadline = sessionTime.now().advanced(by: cleanupTimeout)
            let sleeper = cleanupTimeoutSleeper
            let time = sessionTime
            let lifecycle = operationLifecycle
            let executor = sessionExecutor
            timeoutTask = Task.detached(executorPreference: executor) {
                while !Task.isCancelled {
                    let now = time.now()
                    if now >= deadline {
                        await lifecycle.expireClose(owner)
                        return
                    }
                    do {
                        try await sleeper(now.duration(to: deadline))
                    } catch {
                        if !Task.isCancelled {
                            await lifecycle.expireClose(owner)
                        }
                        return
                    }
                }
            }
        } else {
            timeoutTask = nil
        }
        let disposition = await operationLifecycle.close(
            owner: owner,
            joinEvenInsideLease: joinEvenInsideLease,
            cleanup: cleanup
        )
        timeoutTask?.cancel()
        await timeoutTask?.value
        return disposition
    }

    private func updateActivePostAuthRecord(
        _ identity: SMBRequestIdentity,
        _ update: (inout SMBSessionActiveRequestRecord) -> Void
    ) {
        guard var record = activePostAuthRequestRecords[identity],
              record.transferOwner == nil else { return }
        update(&record)
    }

    private func messageId(for identity: SMBRequestIdentity) -> UInt64? {
        activePostAuthRequestRecords[identity]?.messageId ?? pendingMessageIdByIdentity[identity]
    }

    private func storePendingResponse(messageId: UInt64, pending: SMBPendingResponse) {
        pendingMessageIdByIdentity[pending.requestIdentity] = messageId
        pendingResponses[messageId] = pending
    }

    private func normalizeActiveRequestRecordAtTerminalJoin(_ record: SMBSessionActiveRequestRecord) {
        if record.caller == .pending {
            record.caller = wireFailure is CancellationError ? .cancelled : .transportError
        }
        switch record.send {
        case .notStarted:
            record.send = .neverSubmitted
        case .committed:
            record.send = .failed
        case .neverSubmitted, .fullySent, .failed:
            break
        }
        record.wire = .sessionTerminal
        record.credit = .discardedOnTerminal
        record.creditRefundPending = false
        record.queuedRequestOwned = false
        record.unselectedControlOwned = false
        record.originalSendOwned = false
        record.selectedCancelOwned = false
        record.outstandingCreditGrantAcknowledgements = 0
        record.cleanupTimeoutTask = nil
        record.cleanupTimeoutIdentity = nil
        record.wireDrainDeadline = nil
        record.wireDrainTask = nil
        record.wireDrainTimerIdentity = nil
        record.creditCancellationToken = nil
        treeCreditPreparations.removeValue(forKey: record.identity)
    }

    @discardableResult
    private func removePendingResponse(messageId: UInt64) -> SMBPendingResponse? {
        guard let pending = pendingResponses.removeValue(forKey: messageId) else { return nil }
        pendingMessageIdByIdentity.removeValue(forKey: pending.requestIdentity)
        queuedControlSends.removeAll { $0.requestIdentity == pending.requestIdentity }
        reclaimActivePostAuthRequestRecordIfEligible(pending.requestIdentity)
        resumeCancelledRequestDrainWaiters()
        return pending
    }

    private func reclaimActivePostAuthRequestRecordIfEligible(_ identity: SMBRequestIdentity) {
        guard let record = activePostAuthRequestRecords[identity] else { return }
        guard
              record.caller != .pending,
              !record.creditRefundPending,
              !record.ownsSendWork,
              record.cleanupTimeoutTask == nil,
              record.cleanupTimeoutIdentity == nil,
              record.wireDrainDeadline == nil,
              record.wireDrainTask == nil,
              record.wireDrainTimerIdentity == nil,
              treeCreditPreparations[identity] == nil,
              pendingMessageIdByIdentity[identity] == nil else {
            return
        }

        if let owner = record.transferOwner {
            let deliveryUnresolved: Bool
            switch owner.deliveryState {
            case .pending, .active: deliveryUnresolved = true
            case .delivered, .failed, .discarded, .notApplicable: deliveryUnresolved = false
            }
            guard SMBTransferRecordReclamation.isReady(
                hasExternalOwner: owner.hasExternalOwner,
                reservationPending: owner.reservationPending,
                slotReleased: owner.slotReleased,
                deliveryUnresolved: deliveryUnresolved,
                retirementReceiptComplete: owner.retirementReceipt.map(\.isComplete) ?? true,
                outstandingCreditGrantAcknowledgements: record.outstandingCreditGrantAcknowledgements
            ) else {
                return
            }
        } else if record.outstandingCreditGrantAcknowledgements > 0 {
            return
        }

        if let messageId = record.messageId,
           pendingResponses[messageId]?.requestIdentity == identity {
            return
        }

        switch record.send {
        case .neverSubmitted:
            guard record.messageId == nil else { return }
            switch record.wire {
            case .notApplicable, .sessionTerminal: break
            case .waiting, .statusPending, .finalAccepted: return
            }
            switch record.credit {
            case .notApplicable, .refunded, .discardedOnTerminal: break
            case .waiting, .reserved, .prepared, .committed: return
            }
        case .fullySent:
            guard record.messageId != nil else { return }
            switch record.wire {
            case .finalAccepted, .sessionTerminal: break
            case .notApplicable, .waiting, .statusPending: return
            }
            switch record.credit {
            case .committed, .refunded, .discardedOnTerminal: break
            case .notApplicable, .waiting, .reserved, .prepared: return
            }
        case .failed:
            guard record.wire == .sessionTerminal else { return }
            switch record.credit {
            case .notApplicable, .refunded, .discardedOnTerminal: break
            case .waiting, .reserved, .prepared, .committed: return
            }
        case .notStarted, .committed:
            return
        }

        completeOperationBarrierIfWireWorkIsComplete(for: identity)
        guard operationBarrierByRequest[identity] == nil else { return }
        guard activePostAuthRequestRecords.removeValue(forKey: identity) != nil else { return }
        if !requestReclaimWaiters.isEmpty, let waiters = requestReclaimWaiters.removeValue(forKey: identity) {
            for waiter in waiters { waiter.resume() }
        }
        if let owner = record.transferOwner {
            owner.window.reclaimEpochOwner()
            signalTransferWindowOwnerChange(owner.handle.key.transferIdentifier)
        }
        if let messageId = record.messageId {
            activePostAuthRequestRecordReapedHookForTesting?(messageId)
        }
    }

    private func acknowledgeFinalCreditGrant(for effect: SMBValidatedResponseEffect) {
        guard effect.credits != nil,
              case .final = effect.kind,
              let identity = effect.requestIdentity,
              let record = activePostAuthRequestRecords[identity],
              record.outstandingCreditGrantAcknowledgements > 0 else {
            return
        }
        if let owner = record.transferOwner, let ticket = owner.ticket {
            _ = transitionTransferRequest(
                owner.handle.key.transferIdentifier,
                .finalCreditGrantAcknowledged(ticket)
            )
        } else {
            record.outstandingCreditGrantAcknowledgements -= 1
            reclaimActivePostAuthRequestRecordIfEligible(identity)
        }
        finalCreditGrantAcknowledgedHookForTesting?()
        sessionExecutor.recordExecutionContextForTesting(.creditGrantAcknowledgement)
    }

    func drainCancelledRequestsBeforeDisconnect() async -> Bool {
        let hasCancelledRequests = pendingResponses.values.contains(where: {
            $0.usesSenderLoop && $0.cancellationRequested
        })
        guard hasCancelledRequests else {
            guard readerLifecycle.isTerminal else { return true }
            await closeTransportAndWait(cause: "client_close_terminal_drain")
            return false
        }

        let drained: Bool
        do {
            try await waitForCancelledRequestsToDrain()
            drained = true
        } catch {
            drained = false
        }
        guard readerLifecycle.isTerminal else { return drained }
        await closeTransportAndWait(cause: "client_close_terminal_drain")
        return false
    }

    private func waitForCancelledRequestsToDrain() async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard pendingResponses.values.contains(where: { $0.usesSenderLoop && $0.cancellationRequested }) else {
                    continuation.resume()
                    return
                }
                cancelledRequestDrainWaiters.append(SMBCancelledRequestDrainWaiter(
                    id: waiterID,
                    continuation: continuation
                ))
                resumeSatisfiedTestingCountWaiters()
            }
        } onCancel: {
            Task(executorPreference: sessionExecutor) { await self.cancelCancelledRequestDrainWaiter(waiterID) }
        }
    }

    private func resumeCancelledRequestDrainWaiters() {
        var remaining: [SMBCancelledRequestDrainWaiter] = []
        var ready: [CheckedContinuation<Void, Error>] = []
        for waiter in cancelledRequestDrainWaiters {
            let stillPending = pendingResponses.values.contains { $0.usesSenderLoop && $0.cancellationRequested }
            if stillPending {
                remaining.append(waiter)
            } else {
                ready.append(waiter.continuation)
            }
        }
        cancelledRequestDrainWaiters = remaining
        if !ready.isEmpty {
            resumeSatisfiedTestingCountWaiters()
        }
        ready.forEach { $0.resume() }
    }

    private func cancelCancelledRequestDrainWaiter(_ id: UUID) {
        guard let index = cancelledRequestDrainWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = cancelledRequestDrainWaiters.remove(at: index)
        resumeSatisfiedTestingCountWaiters()
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func performDemuxSend(
        packet: [UInt8],
        messageId: UInt64,
        generation: UInt64,
        diagnosticSessionId: String,
        send: @escaping SMBWireSendClosure
    ) async {
        do {
            try await Self.sendAndLog(
                packet: packet,
                messageId: messageId,
                diagnosticSessionId: diagnosticSessionId,
                send: { packet, messageId in
                    try await send(packet, messageId, nil)
                }
            )
            await sendDidSucceed(messageId: messageId, generation: generation)
        } catch {
            SMBPerfLog.line("[wire] send_failed session=\(diagnosticSessionId) message_id=\(messageId) error=\(Self.diagnosticError(error))")
            let isCancellation = error is CancellationError
            let isTransferSend = pendingResponses[messageId].map { pending in
                if case .transfer = pending.completionTarget { return true }
                return false
            } ?? false
            let responseError: Error = isCancellation
                ? error
                : (wireFailure ?? SMBTransportError.connectionClosed)
            // Every failure after continuation registration terminates this transaction,
            // even when an earlier close made the terminal transition a no-op.
            failPendingResponse(messageId: messageId, error: responseError)
            if !isCancellation || isTransferSend {
                let cause = isTransferSend ? "transfer_send_failure" : "send_failure"
                beginSessionFaultTerminalization(cause: cause, error: error)
            }
        }
    }

    private func treeIdentityForRequest(treeId: UInt32, command: UInt16) -> SMBTreeIdentity? {
        guard Self.commandAddressesATree(command) else { return nil }
        return connectedTreeIdentity(treeId: treeId)
    }

    /// The commands whose TreeId names a connected tree. The others carry a TreeId of 0 or one the server ignores.
    private static func commandAddressesATree(_ command: UInt16) -> Bool {
        switch command {
        case SMB2Commands.negotiate, SMB2Commands.sessionSetup, SMB2Commands.treeConnect,
             SMB2Commands.echo, SMB2Commands.logoff, SMB2Commands.cancel:
            false
        default:
            true
        }
    }

    /// The error of a request on a FileId whose CLOSE has not resolved: the open may still be live on the server, or gone.
    static let fileIdUnresolvedAfterClose = SMBCodecError.invalidValue("SMB FileId is unresolved after CLOSE")

    /// Starts the ledger attempt of a request that retires `cleanupKey`, before the request is registered or queued. A
    /// FileId with an unresolved attempt is refused, and reaching `maxCleanupAttempts` closes the transport.
    private func beginCleanupAttempt(_ cleanupKey: SMBFileIdLedgerKey, owner: SMBRequestIdentity, command: UInt16) async throws {
        guard !retirementLedger.hasUnresolvedClose(cleanupKey) else {
            throw SMBCodecError.invalidValue("SMB FileId already has an unresolved CLOSE attempt")
        }
        guard retirementLedger.cleanupAttemptCount < Self.maxCleanupAttempts else {
            closeTransportAtCleanupLedgerLimit()
            throw SMBTransportError.connectionClosed
        }
        transitionCleanupLedger(cleanupKey, owner: owner, .beginAttempt)
        if command == SMB2Commands.close {
            await beginFileCleanupIntent(cleanupKey, owner: owner)
        }
    }

    private func validateTreeAdmission(
        treeId: UInt32,
        command: UInt16,
        operation: String,
        owner: SMBRequestIdentity,
        cleanupTreeIdentity: SMBTreeIdentity?,
        admittedTreeIdentity: SMBTreeIdentity? = nil,
        typedTransferRefusal: Bool = false
    ) throws {
        guard Self.commandAddressesATree(command) else { return }
        guard let currentIdentity = connectedTreeIdentity(treeId: treeId) else {
            throw SMBError.treeUnavailable(treeId: treeId, operation: operation)
        }
        // A request accepted for one tree is refused once its TreeId names a later tree (issue 153): the wait for
        // credit and the send queue both sit between acceptance and this check.
        func refusal(of tree: SMBTreeIdentity) -> any Error {
            let callerError = SMBError.treeUnavailable(treeId: treeId, operation: operation)
            guard typedTransferRefusal else { return callerError }
            return SMBTransferAdmissionRefusal(scope: .tree(tree), operation: operation, callerError: callerError)
        }
        if let admittedTreeIdentity, admittedTreeIdentity != currentIdentity {
            throw refusal(of: admittedTreeIdentity)
        }
        if let cleanupTreeIdentity {
            guard cleanupTreeIdentity.treeId == treeId,
                  currentIdentity == cleanupTreeIdentity,
                  let state = retirementLedger.treeLifecycle[cleanupTreeIdentity],
                  state.owner == owner,
                  state.state == .quarantined else {
                throw SMBError.treeUnavailable(treeId: treeId, operation: operation)
            }
            return
        }
        if case .some = retirementLedger.treeLifecycle[currentIdentity] {
            throw refusal(of: currentIdentity)
        }
    }

    /// FileIds are never returned by the public API (SMBDirectoryEntry.fileId is a file
    /// index). Open/read/write/list/stat/watch/ACL/reparse/rename/copy paths keep each wire
    /// FileId in a local operation scope and await all work using it before either CLOSE
    /// helper runs. This admission check is a backstop for any later internal path: once a
    /// CLOSE attempt starts, no new handle operation may use that 16-byte identity until a
    /// successful CLOSE response resolves it. A failed or unknown identity stays retired.
    private func validateFileIdAdmission(
        packet: [UInt8],
        command: UInt16,
        cleanupKey: SMBFileIdLedgerKey?,
        treeIdentity: SMBTreeIdentity?,
        operation: String? = nil,
        typedTransferRefusal: Bool = false
    ) throws {
        guard let offset = Self.fileIdOffsetInRequest(command: command) else {
            if cleanupKey != nil {
                throw SMBCodecError.invalidValue("cleanup CLOSE packet does not carry a FileId")
            }
            return
        }
        guard offset + 16 <= packet.count else { throw SMBCodecError.truncated }
        guard let treeIdentity else {
            if cleanupKey != nil {
                throw SMBCodecError.invalidValue("cleanup CLOSE has no Tree identity")
            }
            return
        }
        let fileKey = SMBFileIdLedgerKey(packet: packet, offset: offset, treeIdentity: treeIdentity)
        if let cleanupKey {
            guard command == SMB2Commands.close, fileKey == cleanupKey else {
                throw SMBCodecError.invalidValue("cleanup CLOSE FileId does not match its ledger key")
            }
            return
        }
        guard !retirementLedger.hasUnresolvedClose(fileKey) else {
            let callerError = Self.fileIdUnresolvedAfterClose
            if typedTransferRefusal {
                throw SMBTransferAdmissionRefusal(
                    scope: .file(fileKey),
                    operation: operation ?? transferOperationName(for: command),
                    callerError: callerError
                )
            }
            throw callerError
        }
    }

    /// Admits a READ or WRITE on `fileId` and returns the identity of the tree it is admitted on. A transfer passes the
    /// identity it was begun on as `admittedTreeIdentity`: a TreeId the server reused for another tree is refused
    /// (issue 153).
    @discardableResult
    private func validateTransferFileAdmission(
        command: UInt16,
        treeId: UInt32,
        fileId: [UInt8],
        admittedTreeIdentity: SMBTreeIdentity? = nil
    ) throws -> SMBTreeIdentity {
        guard fileId.count == 16 else {
            throw SMBCodecError.invalidValue("SMB FileId must be 16 bytes")
        }
        guard let treeIdentity = connectedTreeIdentity(treeId: treeId),
              admittedTreeIdentity == nil || admittedTreeIdentity == treeIdentity else {
            throw SMBError.treeUnavailable(treeId: treeId, operation: transferOperationName(for: command))
        }
        guard !retirementLedger.hasUnresolvedClose(SMBFileIdLedgerKey(bytes: fileId, treeIdentity: treeIdentity)) else {
            throw Self.fileIdUnresolvedAfterClose
        }
        return treeIdentity
    }

    private static func fileIdOffsetInRequest(command: UInt16) -> Int? {
        switch command {
        case SMB2Commands.close, SMB2Commands.flush, SMB2Commands.lock,
             SMB2Commands.ioctl, SMB2Commands.queryDirectory, SMB2Commands.changeNotify:
            SMB2Header.encodedSize + 8
        case SMB2Commands.read, SMB2Commands.write, SMB2Commands.setInfo:
            SMB2Header.encodedSize + 16
        case SMB2Commands.queryInfo:
            SMB2Header.encodedSize + 24
        default:
            nil
        }
    }

    private func retireCleanupBeforeCommit(
        identity: SMBRequestIdentity,
        record: SMBSessionActiveRequestRecord
    ) {
        softExpiredCleanupOwners.insert(identity)
        record.caller = .timedOut
        record.send = .neverSubmitted
        record.queuedRequestOwned = false
        record.cleanupTimeoutTask?.cancel()
        record.cleanupTimeoutTask = nil
        record.cleanupTimeoutIdentity = nil
        _ = record.creditCancellationToken?.cancel()
        if let cleanupKey = record.cleanupKey {
            transitionCleanupLedger(cleanupKey, owner: identity, .retireUnsentForDeadline)
        }
        if let tree = record.cleanupTreeIdentity {
            retirementLedger.retireTreeCleanupUnsentForDeadline(tree, owner: identity)
        }
    }

    private func startCleanupIntentTimeout(
        identity: SMBRequestIdentity,
        timerIdentity: UUID,
        deadlines: SMBCleanupDeadlines
    ) -> Task<Void, Never> {
        let now = sessionTime.now()
        let delay = now < deadlines.softAt ? now.duration(to: deadlines.softAt) : .zero
        let sleeper = cleanupTimeoutSleeper
        let executor = sessionExecutor
        let wakeHook = cleanupTimeoutWakeHookForTesting
        return Task.detached(executorPreference: executor) { [weak self] in
            do { try await sleeper(delay) } catch { return }
            executor.recordExecutionContextForTesting(.cleanupTimeoutWake)
            if let wakeHook { await wakeHook(identity) }
            await self?.cleanupIntentSoftDeadlineDidFire(
                identity: identity,
                timerIdentity: timerIdentity,
                deadlines: deadlines
            )
        }
    }

    private func cleanupIntentSoftDeadlineDidFire(
        identity: SMBRequestIdentity,
        timerIdentity: UUID,
        deadlines: SMBCleanupDeadlines
    ) async {
        let record = activePostAuthRequestRecords[identity]
        let treeEntry = treeCleanupIntents.first { $0.value.owner == identity }
        let treeIntent = treeEntry?.value
        let pendingEntry = pendingResponses.first { $0.value.requestIdentity == identity }
        let pendingAtStart = pendingEntry?.value
        let timerIsCurrent: Bool
        if let currentIdentity = record?.cleanupTimeoutIdentity, currentIdentity == timerIdentity {
            timerIsCurrent = true
        } else if let treeIntent, treeIntent.timeoutIdentity == timerIdentity {
            timerIsCurrent = true
        } else if pendingAtStart?.cleanupTimeoutIdentity == timerIdentity {
            timerIsCurrent = true
        } else {
            timerIsCurrent = false
        }
        cleanupTimeoutIdentityCheckHookForTesting?(timerIsCurrent)
        guard timerIsCurrent else { return }
        let now = sessionTime.now()
        if now < deadlines.softAt {
            let replacement = startCleanupIntentTimeout(
                identity: identity,
                timerIdentity: timerIdentity,
                deadlines: deadlines
            )
            if let record { record.cleanupTimeoutTask = replacement }
            if let tree = record?.cleanupTreeIdentity ?? treeEntry?.key,
               var intent = treeCleanupIntents[tree], intent.owner == identity {
                intent.timeoutTask = replacement
                treeCleanupIntents[tree] = intent
            }
            if let messageId = record?.messageId,
               var pending = pendingResponses[messageId], pending.requestIdentity == identity {
                pending.cleanupTimeoutTask = replacement
                pendingResponses[messageId] = pending
            }
            if let pendingEntry,
               var pending = pendingResponses[pendingEntry.key],
               pending.requestIdentity == identity {
                pending.cleanupTimeoutTask = replacement
                pendingResponses[pendingEntry.key] = pending
            }
            return
        }
        softExpiredCleanupOwners.insert(identity)

        guard let record else {
            if let pendingEntry,
               var pending = pendingResponses[pendingEntry.key],
               pending.requestIdentity == identity {
                let messageId = pendingEntry.key
                pending.cleanupTimeoutTask = nil
                pending.cleanupTimeoutIdentity = nil
                switch pending.sendPhase {
                case .registered:
                    removePendingResponse(messageId: messageId)
                    pending.sendTask?.cancel()
                    if let fileId = pending.cleanupFileId {
                        transitionCleanupLedger(fileId, owner: identity, .retireUnsentForDeadline)
                    }
                    if let tree = pending.cleanupTreeIdentity {
                        retirementLedger.retireTreeCleanupUnsentForDeadline(tree, owner: identity)
                    }
                    pending.continuationResumed = true
                    resolvePendingCompletion(
                        pending.completionTarget,
                        with: .failure(SMBTransportError.timedOut)
                    )
                    resumeSatisfiedTestingCountWaiters()
                case .sending, .sent:
                    _ = applyCleanupDeadlineEvent(
                        .softTimeout,
                        at: now,
                        messageId: messageId,
                        pending: &pending,
                        record: nil
                    )
                }
                if let treeIntent, let tree = treeEntry?.key {
                    _ = retirementLedger.transitionTreeLifecycle(tree, owner: treeIntent.owner, event: .retireUnknown)
                    await operationLifecycle.expireClose(treeIntent.facadeOwner)
                }
                return
            }
            if let treeIntent, let tree = treeEntry?.key {
                softExpiredCleanupOwners.insert(identity)
                retirementLedger.retireTreeCleanupUnsentForDeadline(tree, owner: treeIntent.owner)
                var updatedIntent = treeIntent
                updatedIntent.timeoutTask = nil
                updatedIntent.timeoutIdentity = nil
                treeCleanupIntents[tree] = updatedIntent
                await operationLifecycle.expireClose(treeIntent.facadeOwner)
            }
            cleanupSoftDeadlineAppliedHookForTesting?()
            return
        }
        record.cleanupTimeoutTask = nil
        record.cleanupTimeoutIdentity = nil

        if let messageId = record.messageId,
           var pending = pendingResponses[messageId],
           pending.requestIdentity == identity {
            _ = applyCleanupDeadlineEvent(
                .softTimeout,
                at: now,
                messageId: messageId,
                pending: &pending,
                record: record
            )
            return
        }

        let refusalError: Error
        if let tree = record.cleanupTreeIdentity {
            retirementLedger.retireTreeCleanupUnsentForDeadline(tree, owner: identity)
            if let intent = treeCleanupIntents[tree] {
                await operationLifecycle.expireClose(intent.facadeOwner)
            }
            refusalError = SMBTransportError.timedOut
        } else {
            if let cleanupKey = record.cleanupKey {
                transitionCleanupLedger(cleanupKey, owner: identity, .retireUnsentForDeadline)
            }
            refusalError = SMBTransportError.timedOut
        }
        record.caller = .timedOut
        record.send = .neverSubmitted
        record.queuedRequestOwned = false
        cancelledBeforeEnqueue.insert(identity)
        var queuedRefund: UInt16?
        if let index = queuedPostAuthRequests.firstIndex(where: { $0.identity == identity }) {
            let item = queuedPostAuthRequests.remove(at: index)
            queuedRefund = item.reservedCharge
            failQueuedPostAuthRequest(item, error: refusalError)
            resumeSatisfiedTestingCountWaiters()
        }
        let creditCancellationToken = record.creditCancellationToken
        let lateGrantRefund = creditCancellationToken?.cancel()
        if let tree = record.treeIdentity {
            _ = await creditWindow.cancelWaiters(
                treeIdentity: tree,
                requestIdentities: [identity],
                error: refusalError
            )
        }
        let refundIsPending: Bool
        if lateGrantRefund != nil {
            refundIsPending = true
        } else {
            refundIsPending = queuedRefund != nil
        }
        if refundIsPending { record.creditRefundPending = true }
        if let lateGrantRefund {
            await creditCancellationToken?.refundInterleavingHookForTesting?(.refundPending(charge: lateGrantRefund))
        }
        if let lateGrantRefund {
            await refundCredit(charge: lateGrantRefund)
        }
        if let queuedRefund { await refundCredit(charge: queuedRefund) }
        record.creditRefundPending = false
        if refundIsPending {
            if wireFailure != nil {
                record.credit = .discardedOnTerminal
            } else {
                record.credit = .refunded
            }
        }
        reclaimActivePostAuthRequestRecordIfEligible(identity)
        await completeReadyOperationBarriers()
        cleanupSoftDeadlineAppliedHookForTesting?()
    }

    private func startCleanupHardDeadline(
        messageId: UInt64,
        owner: SMBRequestIdentity,
        timerIdentity: UUID,
        deadlines: SMBCleanupDeadlines
    ) -> Task<Void, Never> {
        let now = sessionTime.now()
        let delay = now < deadlines.hardAt ? now.duration(to: deadlines.hardAt) : .zero
        let sleeper = cleanupTimeoutSleeper
        let executor = sessionExecutor
        return Task.detached(executorPreference: executor) { [weak self] in
            do { try await sleeper(delay) } catch { return }
            executor.recordExecutionContextForTesting(.cleanupDrainTimeoutWake)
            await self?.cleanupHardDeadlineDidFire(
                messageId: messageId,
                owner: owner,
                timerIdentity: timerIdentity,
                deadlines: deadlines
            )
        }
    }

    private func cleanupHardDeadlineDidFire(
        messageId: UInt64,
        owner: SMBRequestIdentity,
        timerIdentity: UUID,
        deadlines: SMBCleanupDeadlines
    ) {
        guard var pending = pendingResponses[messageId],
              pending.requestIdentity == owner,
              pending.cleanupDrainIdentity == timerIdentity,
              pending.cleanupTombstone else { return }
        let now = sessionTime.now()
        if now < deadlines.hardAt {
            pendingResponses[messageId]?.cleanupDrainTask = startCleanupHardDeadline(
                messageId: messageId,
                owner: owner,
                timerIdentity: timerIdentity,
                deadlines: deadlines
            )
            return
        }
        let record = activePostAuthRequestRecords[owner]
        _ = applyCleanupDeadlineEvent(
            .hardTimeout,
            at: now,
            messageId: messageId,
            pending: &pending,
            record: record
        )
    }

    /// A best-effort CLOSE deadline can win while its precommit credit wait is unwinding.
    /// The catch path must establish the same FileId tombstone even if the cancellation
    /// handler's actor job has not run yet; once present, enqueue cleanup must preserve it.
    private func retireCleanupFileIdForDeadlineIfNeeded(
        _ cleanupKey: SMBFileIdLedgerKey?,
        owner: SMBRequestIdentity
    ) -> Bool {
        guard let cleanupKey else { return false }
        let wasAlreadyRetired: Bool
        if let entry = retirementLedger.cleanupLedger[cleanupKey], entry.owner == owner, case .retiredUnknown = entry.state {
            wasAlreadyRetired = true
        } else {
            wasAlreadyRetired = false
        }
        let deadlineCancellation = softExpiredCleanupOwners.contains(owner)
        if deadlineCancellation {
            transitionCleanupLedger(cleanupKey, owner: owner, .retireUnsentForDeadline)
        }
        if wasAlreadyRetired { return true }
        return deadlineCancellation
    }

    private func startRequestTimeout(
        messageId: UInt64,
        command: UInt16,
        generation: UInt64,
        identity: UUID,
        deadline: ContinuousClock.Instant
    ) -> Task<Void, Never> {
        let sleeper = requestTimeoutSleeper
        let executor = sessionExecutor
        let now = sessionTime.now()
        let delay = now < deadline ? now.duration(to: deadline) : .zero
        return Task.detached(executorPreference: executor) { [weak self] in
            do {
                try await sleeper(delay)
            } catch {
                return
            }
            executor.recordExecutionContextForTesting(.requestTimeoutWake)
            await self?.requestDidTimeOut(
                messageId: messageId,
                command: command,
                generation: generation,
                identity: identity
            )
        }
    }

    /// The transition table is SMBResourceRetirementLedger.transitionCleanupLedger.
    @discardableResult
    private func transitionCleanupLedger(
        _ key: SMBFileIdLedgerKey?,
        owner: SMBRequestIdentity? = nil,
        _ transition: SMBCleanupLedgerTransition
    ) -> SMBCleanupAttemptState? {
        let result = retirementLedger.transitionCleanupLedger(key, owner: owner, transition)
        if result.changed {
            resumeSatisfiedTestingCountWaiters()
        }
        return result.state
    }

    nonisolated private static func sendAndLog(
        packet: [UInt8],
        messageId: UInt64,
        diagnosticSessionId: String,
        send: @Sendable ([UInt8], UInt64) async throws -> Void
    ) async throws {
        try await send(packet, messageId)
        guard SMBPerfLog.effectiveIsEnabled else { return }
        // Scheduling may still invert sent/recv; causality needs transport observation, so consumers reject inversions as invalid.
        let timestamp = SMBPerfLog.timestampNanoseconds()
        SMBPerfLog.line(
            "[wire] sent session=\(diagnosticSessionId) message_id=\(messageId) ts_ns=\(timestamp)"
        )
    }

    private func sendUnsigned(
        _ packet: [UInt8],
        messageId: UInt64? = nil,
        generation: UInt64,
        creditReservation: SMBPreReservedCredit? = nil,
        preparedCreditCharge: UInt16? = nil,
        creditRequestAlreadyApplied: Bool = false
    ) async throws {
        // Deliberately NOT patched here. sendUnsigned carries the NEGOTIATE / SESSION_SETUP
        // preauth messages (via unsignedWireTransaction), whose exact sent bytes must match
        // the copies folded into the SMB 3.1.1 preauth-integrity hash (see setup path). A
        // CreditRequest patch here would desync client/server key derivation and fail every
        // signed/encrypted op. Post-auth traffic is patched in sendSigned before it delegates
        // here for anonymous (unsigned) sessions.
        try Task.checkCancellation()
        try await sendPlaintext(
            packet,
            messageId: messageId,
            generation: generation,
            creditReservation: creditReservation,
            preparedCreditCharge: preparedCreditCharge
        )
    }

    /// Runs after the guest / null refusal (issue 164), so a credentialed connect mapped to guest keeps that
    /// error. Anonymous sessions do not reach it: they have no key to sign with.
    private func verifyFinalSessionSetupResponse(_ response: [UInt8], header: SMB2Header, dialect: UInt16) throws {
        // 3.0.x is not checked: the server signs this response only under signing, and what an attacker gains by
        // changing its SessionFlags after issue 164 is a failed connect (IS_GUEST / IS_NULL), or, by clearing
        // ENCRYPT_DATA, a VALIDATE_NEGOTIATE IOCTL sent signed but unencrypted (it carries only the NEGOTIATE values;
        // other requests are sealed whenever the session has an encryption key). VALIDATE_NEGOTIATE does not cover
        // SessionFlags, so it is not the reason. Revisit if a 3.0.x flag starts to lower protection (issue 201).
        guard dialect == SMBNegotiateConstants.dialect311 else { return }
        // MS-SMB2 §3.2.5.3.1: a 3.1.1 final SESSION_SETUP response without SMB2_FLAGS_SIGNED is an error.
        guard (header.flags & SMB2Flags.signed) != 0 else {
            throw SMBError.protocolError("the final SESSION_SETUP response of an SMB 3.1.1 session is not signed")
        }
        // §3.2.5.1.3 verifies the signature only when Session.SigningRequired.
        guard security.signingRequired else { return }
        // Under an AES-256 cipher the signing key is derived with L=128 (`installSessionKeys`), which matches Samba
        // but is unverified against Windows (issue 117). Every later request is sealed, so this response is the only
        // place the key would meet the wire; a wrong L would refuse every such connect. Verify here once Windows
        // Server 2022+ is shown to agree.
        if security.hasEncryptionKey, security.encryptionAlgorithm.keyLength == 32 { return }
        _ = try security.verify(response, header: header, decryptedFromTransform: false)
    }

    /// MS-SMB2 §3.2.5.3.1: a session whose SESSION_SETUP response sets SMB2_SESSION_FLAG_ENCRYPT_DATA must
    /// not send plaintext. Without an encryption key (anonymous session, or a server that did not advertise
    /// encryption support) fail closed instead of letting sendSigned fall back to signed/unsigned plaintext.
    private func requireEncryptionKeyIfDemanded(_ sessionFlags: UInt16) throws {
        // The caller's policy is checked first so every refusal under it reports securityPolicyNotMet.
        if securityPolicy.requireEncryption, !security.hasEncryptionKey {
            throw SMBError.securityPolicyNotMet(
                "encryption is required but the session has no SMB encryption key (server without encryption, guest, null or anonymous)"
            )
        }
        if (sessionFlags & SMB2SessionSetup.sessionFlagEncryptData) != 0, !security.hasEncryptionKey {
            throw SMBError.protocolError("SESSION_SETUP requires encryption but no SMB encryption key was negotiated")
        }
    }

    private func sendSigned(
        _ packet: [UInt8],
        messageId: UInt64? = nil,
        generation: UInt64,
        creditReservation: SMBPreReservedCredit? = nil,
        preparedCreditCharge: UInt16? = nil,
        creditRequestAlreadyApplied: Bool = false
    ) async throws {
        // Single credit-patch point for all post-auth traffic: sendSigned handles every
        // signedWireTransaction op, so patching once here (before signing/sealing) covers signed,
        // encrypted, and anonymous paths while leaving the preauth NEGOTIATE/SESSION_SETUP messages
        // (sent directly via sendUnsigned) untouched for 3.1.1 preauth-integrity.
        var packet = packet
        if !creditRequestAlreadyApplied {
            applyCreditRequest(to: &packet)
        }
        guard isGenerationActive(generation) else { throw SMBTransportError.connectionClosed }
        try Task.checkCancellation()
        if security.hasEncryptionKey {
            try await sendEncrypted(
                packet,
                messageId: messageId,
                generation: generation,
                creditReservation: creditReservation,
                preparedCreditCharge: preparedCreditCharge
            )
            return
        }
        // No signing key means an anonymous/guest session (NTLM anonymous yields no session key
        // material). Such sessions cannot sign; the server granted access without requiring signing
        // (signingRequired was false at NEGOTIATE), so send the packet unsigned.
        guard security.hasSigningKey else {
            try await sendUnsigned(
                packet,
                messageId: messageId,
                generation: generation,
                creditReservation: creditReservation,
                preparedCreditCharge: preparedCreditCharge,
                creditRequestAlreadyApplied: creditRequestAlreadyApplied
            )
            return
        }
        packet = try security.sign(packet)
        try await sendPlaintext(
            packet,
            messageId: messageId,
            generation: generation,
            creditReservation: creditReservation,
            preparedCreditCharge: preparedCreditCharge
        )
    }

    private func sendValidateNegotiateSigned(
        _ packet: [UInt8],
        messageId: UInt64,
        encrypt: Bool,
        generation: UInt64,
        preparedCreditCharge: UInt16? = nil,
        creditRequestAlreadyApplied: Bool = false
    ) async throws {
        var packet = packet
        if !creditRequestAlreadyApplied {
            applyCreditRequest(to: &packet)
        }
        guard isGenerationActive(generation) else { throw SMBTransportError.connectionClosed }
        guard security.hasSigningKey else {
            throw SMBCodecError.invalidValue("VALIDATE_NEGOTIATE_INFO request requires a signing key")
        }
        // MS-SMB2 §3.2.5.5 requires signing before §3.1.4.3 applies transform encryption.
        packet = try security.sign(packet)
        if encrypt {
            guard security.hasEncryptionKey else {
                throw SMBCodecError.invalidValue("VALIDATE_NEGOTIATE_INFO requires unavailable SMB encryption")
            }
            try await sendEncrypted(
                packet,
                messageId: messageId,
                generation: generation,
                preparedCreditCharge: preparedCreditCharge
            )
        } else {
            try await sendPlaintext(
                packet,
                messageId: messageId,
                generation: generation,
                preparedCreditCharge: preparedCreditCharge
            )
        }
        validateNegotiateSentCountForTestingStorage += 1
    }

    private func recordCleanupFullSendCompletion(messageId: UInt64?, generation: UInt64) -> UInt64? {
        guard isGenerationActive(generation),
              let messageId,
              let pending = pendingResponses[messageId],
              pending.usesSenderLoop,
              pending.cleanupDeadlines != nil,
              let record = activePostAuthRequestRecords[pending.requestIdentity] else {
            return nil
        }
        record.fullSendCompletedAt = sessionTime.now()
        cleanupFullSendCompletionCountForTestingStorage += 1
        resumeSatisfiedTestingCountWaiters()
        completeOperationBarrierIfWireWorkIsComplete(for: pending.requestIdentity)
        return messageId
    }

    private func sendPlaintext(
        _ packet: [UInt8],
        messageId: UInt64?,
        generation: UInt64,
        creditReservation: SMBPreReservedCredit? = nil,
        preparedCreditCharge: UInt16? = nil
    ) async throws {
        try await sendFramedPacket(
            packet,
            messageId: messageId,
            generation: generation,
            creditReservation: creditReservation,
            preparedCreditCharge: preparedCreditCharge
        ) { [packet] }
    }

    private func sendEncrypted(
        _ packet: [UInt8],
        messageId: UInt64? = nil,
        generation: UInt64,
        creditReservation: SMBPreReservedCredit? = nil,
        preparedCreditCharge: UInt16? = nil
    ) async throws {
        // Callers patch credits before signing/sealing; do not patch the packet again here.
        let sealed = try security.seal(packet, sessionId: sessionId)
        try Task.checkCancellation()
        try await sendFramedPacket(
            packet,
            messageId: messageId,
            generation: generation,
            creditReservation: creditReservation,
            preparedCreditCharge: preparedCreditCharge
        ) { [try sealed.header.encode(), sealed.ciphertext] }
    }

    /// `packet` is the plaintext request, which `claimOrReserveCredit` reads the credit charge from.
    /// `payload` builds what goes on the wire; it runs inside the `do`, so a failure to build it is
    /// terminalized and refunded like a send failure.
    private func sendFramedPacket(
        _ packet: [UInt8],
        messageId: UInt64?,
        generation: UInt64,
        creditReservation: SMBPreReservedCredit?,
        preparedCreditCharge: UInt16?,
        payload: () throws -> [[UInt8]]
    ) async throws {
        let reservedCharge: UInt16
        if let preparedCreditCharge {
            reservedCharge = preparedCreditCharge
        } else {
            reservedCharge = try await claimOrReserveCredit(
                packet,
                generation: generation,
                creditReservation: creditReservation
            )
        }
        let committed = preparedCreditCharge != nil
        guard isGenerationActive(generation) else {
            if !committed { await refundCredit(charge: reservedCharge) }
            throw SMBTransportError.connectionClosed
        }
        guard !Task.isCancelled else {
            if !committed { await refundCredit(charge: reservedCharge) }
            throw CancellationError()
        }
        if let messageId, !markSendStarted(messageId: messageId, generation: generation) {
            if !committed { await refundCredit(charge: reservedCharge) }
            throw CancellationError()
        }
        do {
            try await transport.send(DirectTCPFraming.segments(try payload()))
            guard isGenerationActive(generation) else { throw SMBTransportError.connectionClosed }
            if let cleanupMessageId = recordCleanupFullSendCompletion(
                messageId: messageId,
                generation: generation
            ), let hook = cleanupFullSendBoundaryHookForTesting {
                await hook(cleanupMessageId)
            }
        } catch {
            terminalizeSendFailureBeforeCreditRefund(messageId: messageId, error: error)
            await creditFailureTask?.value
            await refundCredit(charge: reservedCharge)
            throw error
        }
    }

    private func terminalizeSendFailureBeforeCreditRefund(messageId: UInt64?, error: Error) {
        let isCancellation = error is CancellationError
        var isTransferSend = false
        if let messageId,
           let pending = pendingResponses[messageId],
           case .transfer = pending.completionTarget {
            isTransferSend = true
        }
        if isCancellation {
            if !isTransferSend { return }
        }
        if messageId == nil {
            // Untracked sends (CANCEL) previously recorded the transport error as the wire's
            // first fault before closing; keep that error for the other in-flight requests.
            failWire(error: error)
        }
        let cause = isTransferSend ? "transfer_send_failure" : "send_failure"
        beginSessionFaultTerminalization(cause: cause, error: error)
    }

    func verifyResponseProtectionForTesting(_ packet: [UInt8]) throws -> SMBVerifiedResponseProtection {
        try security.verify(packet, header: SMB2Header.decode(packet), decryptedFromTransform: false)
    }

    private func startReaderIfNeeded(generation: UInt64) {
        guard case .dormant(let currentGeneration) = readerLifecycle,
              currentGeneration == generation else {
            return
        }
        let handle = UUID()
        readerHandle = handle
        readerLifecycle = .running(generation: generation, handle: handle)
        let exitHook = readerTaskExitHookForTesting
        let task = Task(executorPreference: sessionExecutor) { [self] in
            sessionExecutor.recordExecutionContextForTesting(.readerTask)
            let failure = await runActorRawReader(generation: generation, handle: handle)
            if let exitHook { await exitHook(handle) }
            await self.readerDidExit(generation: generation, handle: handle, error: failure)
        }
        readerTasks[handle] = task
    }

    /// Receive suspension leaves the session actor available to senders. Framing, decrypt,
    /// credit grant ordering and dispatch then run on that same actor without a frame-level
    /// actor handoff. This task reads only while a sent request
    /// still owes a wire response (including a cancelled request's final-response tombstone).
    private func runActorRawReader(generation: UInt64, handle: UUID) async -> Error? {
        sessionExecutor.recordExecutionContextForTesting(.readerLoop)
        do {
            while true {
                try Task.checkCancellation()
                // A dormant reader can remain scheduled after send completion retires its
                // request. It must not read alongside a replacement reader for this epoch.
                guard isCurrentReader(generation: generation, handle: handle) else { return nil }
                guard hasReaderEligibleResponseOutstanding else {
                    makeReaderDormantIfIdle(generation: generation, handle: handle)
                    return nil
                }
                let body = try await receiveRawFrame()
                try Task.checkCancellation()
                guard try await processRawFrame(body, generation: generation, handle: handle) else { return nil }
            }
        } catch {
            return error
        }
    }

    private func isCurrentReader(generation: UInt64, handle: UUID) -> Bool {
        guard isGenerationActive(generation),
              case .running(let currentGeneration, let currentHandle) = readerLifecycle else {
            return false
        }
        return currentGeneration == generation && currentHandle == handle
    }

    private func receiveRawFrame() async throws -> [UInt8] {
        let header = try await receiveExactly(4)
        let length = try DirectTCPFraming.length(from: header)
        return try await receiveExactly(length)
    }

    private func receiveExactly(_ count: Int) async throws -> [UInt8] {
        var bytes: [UInt8] = []
        while bytes.count < count {
            try Task.checkCancellation()
            let chunk = try await transport.receive(maxLength: count - bytes.count)
            guard !chunk.isEmpty else { throw SMBTransportError.connectionClosed }
            bytes += chunk
        }
        try Task.checkCancellation()
        return bytes
    }

    private func processRawFrame(_ body: [UInt8], generation: UInt64, handle: UUID) async throws -> Bool {
        guard isGenerationActive(generation) else { return false }
        let decryptedFromTransform = body.starts(with: SMB3TransformHeader.protocolId)
        if debugLogger.isEnabled {
            // Framing consumes the 4-byte header before this actor-isolated method sees the
            // body; re-create it here so the trace keeps issue 102 #19's metadata line.
            let label = "SMB response"
            if let header = try? DirectTCPFraming.segments([body]).first {
                debugDump("\(label) direct-TCP header length=\(body.count)", header, provenance: .metadata)
            }
            debugDump(label, body, provenance: decryptedFromTransform ? .ciphertext : .plaintext)
        }
        let packet: [UInt8]
        let transformSessionId: UInt64
        if decryptedFromTransform {
            let decrypted = try decryptTransform(body)
            packet = decrypted.plaintext
            transformSessionId = decrypted.sessionId
        } else {
            packet = body
            transformSessionId = 0
        }
        try await commitReceivedFrame(SMBReceivedFrame(
            bytes: packet,
            transformSessionId: transformSessionId,
            generation: generation
        ))
        guard isGenerationActive(generation) else { return false }
        guard hasReaderEligibleResponseOutstanding else {
            // Commit the stop and lifecycle transition in this actor turn, with no await
            // after the final dispatch. A send completion therefore sees either this reader
            // as running or the dormant state and starts a replacement; it cannot fall into
            // the gap before the old Task returns.
            makeReaderDormantIfIdle(generation: generation, handle: handle)
            return false
        }
        return true
    }

    private func readerDidExit(generation: UInt64, handle: UUID, error: Error?) {
        // The dictionary is the complete set of Tasks that shutdown must join. Removing
        // this handle and the return below have no suspension point between them.
        readerTasks.removeValue(forKey: handle)
        switch readerLifecycle {
        case .running(let currentGeneration, let currentHandle)
            where currentGeneration == generation && currentHandle == handle:
            let failure = error ?? SMBTransportError.connectionClosed
            // Reader cancellation/error while the epoch is active is terminal even if
            // there are no callers or cleanup records left to observe it.
            terminateForReceiveFault(failure, cause: "receive_failure")
            readerLifecycle = .stopped(generation: generation)
            readerHandle = nil
        case .stopping(let currentGeneration, let currentHandle, _)
            where currentGeneration == generation && currentHandle == handle:
            readerLifecycle = .stopped(generation: generation)
            readerHandle = nil
        default:
            // A stale reader cannot clear a newer handle or recreate an active lifecycle.
            break
        }
    }

    /// An early final satisfies this request's response obligation even if the transport's
    /// full-send callback has not returned yet. Keep the send owner in the pending ledger,
    /// but stop reading before the next frame so a later response cannot be consumed before
    /// its request is committed. A cancelled request remains eligible as a tombstone until
    /// its final arrives, and STATUS_PENDING remains eligible until a final is accepted.
    /// A request whose final arrived can stay pending while its CANCEL is still being sent. It must not keep the reader
    /// in a receive: the CANCEL's completion would then cancel that receive, and the socket transports answer a cancelled
    /// receive by closing the connection (issue 319).
    private var hasReaderEligibleResponseOutstanding: Bool {
        pendingResponses.values.contains {
            !$0.finalSeen && ($0.sendPhase == .sent || ($0.usesSenderLoop && $0.sendPhase == .sending))
        }
    }

    /// Once the last response-eligible record is gone, the reader stops before another
    /// receive. A duplicate or unsolicited frame arriving while dormant stays in the
    /// transport until a later send. The caller gate is separate from response correlation
    /// so a valid early final can be held without replay.
    private func makeReaderDormantIfIdle(generation: UInt64, handle: UUID? = nil) {
        guard !hasReaderEligibleResponseOutstanding,
              case .running(let currentGeneration, let currentHandle) = readerLifecycle,
              currentGeneration == generation,
              handle == nil || handle == currentHandle else {
            return
        }
        readerLifecycle = .dormant(generation: generation)
        readerTasks[currentHandle]?.cancel()
        readerHandle = nil
    }

    private func terminateForReceiveFault(_ error: Error, cause: String) {
        if pendingResponses.values.contains(where: { $0.cleanupFileId != nil }) {
            beginSessionFaultTerminalization(cause: "cleanup_close_receive_failure", error: error)
        } else {
            failWire(error: error)
            beginSessionFaultTerminalization(cause: cause, error: error)
        }
    }

    private func splitResponseChain(
        _ frame: SMBReceivedFrame,
        firstHeader: SMB2Header
    ) throws -> [SMBResponseSlice] {
        var slices: [SMBResponseSlice] = []
        var offset = 0
        var header = firstHeader
        while true {
            let remaining = frame.bytes.count - offset
            guard remaining >= SMB2Header.encodedSize else {
                throw SMBCodecError.invalidValue("SMB2 compound response has a short header at offset \(offset)")
            }
            logReceivedResponseHeader(header)
            let end: Int
            if header.nextCommand == 0 {
                end = frame.bytes.count
            } else {
                let next = Int(header.nextCommand)
                guard next >= SMB2Header.encodedSize,
                      next.isMultiple(of: 8),
                      next <= remaining - SMB2Header.encodedSize else {
                    throw SMBCodecError.invalidValue(
                        "SMB2 compound response NextCommand is out of bounds or unaligned at offset \(offset)"
                    )
                }
                end = offset + next
            }
            let sliceFrame = SMBReceivedFrame(
                bytes: offset == 0 && end == frame.bytes.count
                    ? frame.bytes
                    : Array(frame.bytes[offset..<end]),
                transformSessionId: frame.transformSessionId,
                generation: frame.generation
            )
            slices.append(SMBResponseSlice(frame: sliceFrame, header: header))
            if header.nextCommand == 0 { return slices }
            offset = end
            let headerBytes = Array(frame.bytes[offset..<(offset + SMB2Header.encodedSize)])
            header = try SMB2Header.decode(headerBytes)
        }
    }

    private func logReceivedResponseHeader(_ header: SMB2Header) {
        SMBPerfLog.line(
            "[wire] recv session=\(diagnosticSessionId) message_id=\(header.messageId) command=\(header.command) " +
                "status=0x\(String(format: "%08x", header.status))\(header.status == SMB2Status.pending ? " STATUS_PENDING" : "") " +
                "ts_ns=\(SMBPerfLog.timestampNanoseconds())"
        )
    }

    /// Decodes once, then keeps a single un-compounded response out of the temporary arrays.
    /// Both forms below call `validateResponseSlice`, so the single-frame route enforces the
    /// same per-slice authentication, correlation, policy, and speculative-state rules.
    private func validateResponseFrame(_ frame: SMBReceivedFrame) throws -> SMBValidatedResponseBatch {
        guard frame.bytes.count >= SMB2Header.encodedSize else { throw SMBCodecError.truncated }
        let firstHeader = try SMB2Header.decode(frame.bytes)
        if firstHeader.nextCommand == 0 {
            logReceivedResponseHeader(firstHeader)
            var stagedStates: [SMBRequestIdentity: SMBResponseCorrelationState] = [:]
            let effect = try validateResponseSlice(
                frame,
                header: firstHeader,
                stagedStates: &stagedStates,
                tracksWireOrderState: false
            )
            return .single(effect)
        }

        let slices = try splitResponseChain(frame, firstHeader: firstHeader)
        return .compound(try validateResponseChain(slices))
    }

    private func validateResponseChain(_ slices: [SMBResponseSlice]) throws -> [SMBValidatedResponseEffect] {
        var effects: [SMBValidatedResponseEffect] = []
        var stagedStates: [SMBRequestIdentity: SMBResponseCorrelationState] = [:]
        let tracksWireOrderState = slices.count > 1
        effects.reserveCapacity(slices.count)
        if tracksWireOrderState {
            stagedStates.reserveCapacity(slices.count)
        }

        for (index, slice) in slices.enumerated() {
            effects.append(try validateResponseSlice(
                slice.frame,
                header: slice.header,
                stagedStates: &stagedStates,
                tracksWireOrderState: tracksWireOrderState
            ))
            responseSliceValidatedHookForTesting?(index)
        }
        return effects
    }

    private func validateResponseSlice(
        _ frame: SMBReceivedFrame,
        header: SMB2Header,
        stagedStates: inout [SMBRequestIdentity: SMBResponseCorrelationState],
        tracksWireOrderState: Bool
    ) throws -> SMBValidatedResponseEffect {
        if frame.decryptedFromTransform {
            try verifyTransformResponseSessionId(frame, header: header)
        }

        // MessageId-free notifications are discarded before signature verification, as
        // required by MS-SMB2 §3.2.5.1.3. Transform SessionId binding is checked above; they
        // have no request to authenticate or credit.
        if header.command == SMB2Commands.oplockBreak || header.messageId == UInt64.max {
            return SMBValidatedResponseEffect(
                messageId: header.messageId,
                requestIdentity: nil,
                credits: nil,
                kind: .ignored
            )
        }

        let pendingAtArrival = pendingResponses[header.messageId]
        if pendingAtArrival?.finalSeen == true {
            // A final accepted in an earlier frame is no longer wire-outstanding, so drop this
            // frame before its protection checks, including the encrypted-request policy below:
            // a later plaintext frame for a finished request must not fail the shared session.
            // Same-chain duplicates still reach the staged finalSeen guard below because pending
            // state commits after the whole chain.
            return SMBValidatedResponseEffect(
                messageId: header.messageId,
                requestIdentity: nil,
                credits: nil,
                kind: .ignored
            )
        }

        if security.hasEncryptionKey,
           !frame.decryptedFromTransform,
           let pendingAtArrival,
           pendingAtArrival.generation == frame.generation,
           pendingAtArrival.sendPhase != .registered,
           case .encryptedRequest = pendingAtArrival.responseProtectionPolicy {
            throw SMBCodecError.invalidValue(
                "plaintext SMB response to an encrypted request MessageId \(header.messageId) " +
                    "command=\(header.command) status=0x\(String(header.status, radix: 16))"
            )
        }

        let isInterim = try SMB2AsyncInterim.isInterim(header)
        let protection: SMBVerifiedResponseProtection = isInterim && !frame.decryptedFromTransform
            ? .unprotected
            : try security.verify(frame.bytes, header: header, decryptedFromTransform: frame.decryptedFromTransform)
        guard let pending = pendingAtArrival,
              pending.generation == frame.generation,
              pending.sendPhase != .registered else {
            // Unknown and not-yet-committed requests are discarded without retaining a
            // MID-keyed replay candidate. A later request reusing this MID gets no frame.
            return SMBValidatedResponseEffect(
                messageId: header.messageId,
                requestIdentity: nil,
                credits: nil,
                kind: .ignored
            )
        }

        // The CMAC of a message does not depend on its direction, so a request sent back to the client verifies, and its
        // status field reads as success. FLUSH, SET_INFO (rename, delete) and CLOSE look at nothing else, and the bodies of
        // ECHO, LOGOFF and TREE_DISCONNECT are the same both ways (issue 322). Unsigned frames are not checked: whoever can
        // send one back can also set the flag.
        if protection == .signature, (header.flags & SMB2Flags.serverToRedir) == 0 {
            throw SMBCodecError.invalidValue(
                "signed SMB message without SMB2_FLAGS_SERVER_TO_REDIR received as a response, MessageId \(header.messageId) " +
                    "command=\(header.command)"
            )
        }
        let identity = pending.requestIdentity
        var state: SMBResponseCorrelationState
        if tracksWireOrderState, let stagedState = stagedStates[identity] {
            state = stagedState
        } else {
            state = SMBResponseCorrelationState(
                messageId: header.messageId,
                expectedCommand: pending.expectedCommand,
                expectedSessionId: pending.expectedSessionId,
                expectedTreeId: pending.expectedTreeId,
                longPoll: pending.longPoll,
                cleanupFileId: pending.cleanupFileId,
                cleanupTreeIdentity: pending.cleanupTreeIdentity,
                responseProtectionPolicy: pending.responseProtectionPolicy,
                asyncId: pending.asyncId,
                pendingCount: pending.pendingCount,
                finalSeen: pending.finalSeen
            )
        }
        guard state.messageId == header.messageId else {
            throw SMBCodecError.invalidValue("SMB response identity was rebound to another MessageId")
        }
        try validateResponseHeader(header, isInterim: isInterim, state: state)
        guard !state.finalSeen else {
            throw SMBCodecError.invalidValue("SMB duplicate or post-final response for MessageId \(header.messageId)")
        }

        // A signed request (its policy, issue 165) and a session the server declared
        // SIGNING_REQUIRED both need a signed or sealed final response. STATUS_PENDING interim
        // responses stay exempt, as before. Unsigned error finals get no exemption either, so an
        // unsigned STATUS_USER_SESSION_DELETED closes the connection with this codec error instead of
        // failing one request. Samba's client is said to accept a few error statuses unsigned
        // (not checked against its source). Revisit with a capture of a server sending an unsigned
        // error to a signed request on a session it still holds.
        let requestDemandsProtection: Bool
        if case .signatureOrAEADRequired = state.responseProtectionPolicy {
            requestDemandsProtection = true
        } else {
            requestDemandsProtection = false
        }
        if !isInterim, requestDemandsProtection || (security.signingRequired && security.hasSigningKey) {
            guard protection == .signature || protection == .authenticatedEncryption else {
                throw SMBCodecError.invalidValue(
                    "SMB response missing required signature MessageId \(header.messageId) " +
                        "command=\(header.command) status=0x\(String(header.status, radix: 16))"
                )
            }
        }

        if isInterim {
            guard let interimAsyncId = header.asyncId, interimAsyncId != 0 else {
                throw SMBCodecError.invalidValue("SMB2 STATUS_PENDING interim carries a zero AsyncId")
            }
            if let storedAsyncId = state.asyncId, storedAsyncId != interimAsyncId {
                throw SMBCodecError.invalidValue(
                    "SMB2 interim AsyncId mismatch \(interimAsyncId)/\(storedAsyncId)"
                )
            }
            // issue 106: cross-identity AsyncId uniqueness is not checked here; enforcing it
            // requires an AsyncId-to-identity index.
            state.asyncId = interimAsyncId
            state.pendingCount += 1
            if !state.longPoll && state.pendingCount > SMB2AsyncInterim.maxPendingResponses {
                let label = state.cleanupFileId == nil ? "SMB2" : "SMB2 cleanup CLOSE"
                throw SMBCodecError.invalidValue("too many \(label) STATUS_PENDING responses")
            }
            if tracksWireOrderState {
                stagedStates[identity] = state
            }
            return SMBValidatedResponseEffect(
                messageId: header.messageId,
                requestIdentity: identity,
                credits: header.credits,
                kind: .interim(asyncId: interimAsyncId, pendingCount: state.pendingCount)
            )
        }

        state.finalSeen = true
        if tracksWireOrderState {
            stagedStates[identity] = state
        }
        let acceptedAt = sessionTime.now()
        return SMBValidatedResponseEffect(
            messageId: header.messageId,
            requestIdentity: identity,
            credits: header.credits,
            kind: .final(
                asyncId: state.asyncId,
                pendingCount: state.pendingCount,
                frame: frame,
                status: header.status,
                sendPhase: pending.sendPhase,
                acceptedAt: acceptedAt
            )
        )
    }

    private func validateResponseHeader(
        _ header: SMB2Header,
        isInterim: Bool,
        state: SMBResponseCorrelationState
    ) throws {
        guard header.command == state.expectedCommand else {
            throw SMBCodecError.invalidValue(
                "SMB response correlation mismatch command=\(header.command)/\(state.expectedCommand)"
            )
        }
        if state.cleanupFileId != nil || state.cleanupTreeIdentity != nil {
            guard header.sessionId == state.expectedSessionId else {
                throw SMBCodecError.invalidValue(
                    "SMB cleanup response correlation mismatch session=\(header.sessionId)/\(state.expectedSessionId)"
                )
            }
        } else {
            // SESSION_SETUP and legacy responses may carry zero before authentication.
            guard state.expectedSessionId == 0 || header.sessionId == 0 || header.sessionId == state.expectedSessionId else {
                throw SMBCodecError.invalidValue(
                    "SMB response correlation mismatch session=\(header.sessionId)/\(state.expectedSessionId)"
                )
            }
        }
        if isInterim {
            return
        }
        if header.isAsync {
            guard let storedAsyncId = state.asyncId, header.asyncId == storedAsyncId else {
                throw SMBCodecError.invalidValue(
                    "SMB2 async final AsyncId mismatch \(header.asyncId.map(String.init) ?? "nil")/\(state.asyncId.map(String.init) ?? "no interim")"
                )
            }
        } else {
            guard state.asyncId == nil else {
                throw SMBCodecError.invalidValue("SMB2 sync final response after async interim (message id \(header.messageId))")
            }
            if state.cleanupFileId != nil || state.cleanupTreeIdentity != nil {
                guard header.treeId == state.expectedTreeId else {
                    throw SMBCodecError.invalidValue(
                        "SMB cleanup response correlation mismatch tree=\(header.treeId)/\(state.expectedTreeId)"
                    )
                }
            } else {
                guard state.expectedTreeId == 0 || header.treeId == 0 || header.treeId == state.expectedTreeId else {
                    throw SMBCodecError.invalidValue(
                        "SMB response correlation mismatch tree=\(header.treeId)/\(state.expectedTreeId)"
                    )
                }
            }
        }
    }

    private func verifyTransformResponseSessionId(
        _ frame: SMBReceivedFrame,
        header: SMB2Header
    ) throws {
        guard frame.transformSessionId != 0,
              header.sessionId == frame.transformSessionId else {
            throw SMBCodecError.invalidValue(
                "SMB3 transform inner session id mismatch \(header.sessionId)/\(frame.transformSessionId)"
            )
        }
    }

    private func commitResponseEffects(
        _ effects: SMBValidatedResponseBatch,
        generation: UInt64,
        deferReadPayloadDecode: Bool = false
    ) throws {
        switch effects {
        case .single(let effect):
            guard isGenerationActive(generation) else { return }
            // Validation and commit run in one actor turn with no suspension between them.
            // The slice validator already checked the pending identity and send phase.
            applyResponseEffect(effect, deferReadPayloadDecode: deferReadPayloadDecode)
        case .compound(let compoundEffects):
            try commitResponseEffects(
                compoundEffects,
                generation: generation,
                deferReadPayloadDecode: deferReadPayloadDecode
            )
        }
    }

    private func commitResponseEffects(
        _ effects: [SMBValidatedResponseEffect],
        generation: UInt64,
        deferReadPayloadDecode: Bool = false
    ) throws {
        guard isGenerationActive(generation) else { return }
        // Preflight every identity before any record or continuation changes. Actor isolation
        // and the non-suspending commit make rebinding impossible between validation and here.
        for effect in effects {
            try preflightResponseEffect(effect, generation: generation)
        }

        for effect in effects {
            applyResponseEffect(effect, deferReadPayloadDecode: deferReadPayloadDecode)
        }
    }

    private func preflightResponseEffect(
        _ effect: SMBValidatedResponseEffect,
        generation: UInt64
    ) throws {
        guard let identity = effect.requestIdentity else { return }
        guard let pending = pendingResponses[effect.messageId],
              pending.requestIdentity == identity,
              pending.generation == generation,
              pending.sendPhase != .registered else {
            throw SMBCodecError.invalidValue("SMB response request identity changed before commit")
        }
    }

    private func applyResponseEffect(
        _ effect: SMBValidatedResponseEffect,
        deferReadPayloadDecode: Bool
    ) {
        receivedPacketDispatchCountForTestingStorage += 1
        resumeSatisfiedTestingCountWaiters()
        guard let identity = effect.requestIdentity else {
            debugLine("discarded SMB response for unknown MessageId \(effect.messageId)")
            return
        }
        switch effect.kind {
        case .ignored:
            return
        case .interim(let asyncId, let pendingCount):
            guard var pending = pendingResponses[effect.messageId],
                  pending.requestIdentity == identity else { return }
            if pending.longPoll { watchAwaitingAcceptance.removeValue(forKey: identity)?.markAccepted() }
            pending.asyncId = asyncId
            pending.pendingCount = pendingCount
            pendingResponses[effect.messageId] = pending
            if case .transfer(let ticket) = pending.completionTarget {
                _ = transitionTransferRequest(
                    ticket.transferIdentifier,
                    .wireStatusPending(ticket, asyncId: asyncId)
                )
            } else {
                updateActivePostAuthRecord(identity) { $0.wire = .statusPending(asyncId: asyncId) }
            }
            debugLine("\(pending.label) accepted interim STATUS_PENDING AsyncId=\(asyncId)")
        case .final(let asyncId, let pendingCount, let frame, let status, let sendPhase, let acceptedAt):
            guard advanceCleanupAtFinalAcceptance(messageId: effect.messageId, acceptedAt: acceptedAt) else {
                return
            }
            if let pending = pendingResponses[effect.messageId],
               pending.requestIdentity == identity,
               let timeoutIdentity = pending.timeoutIdentity,
               let responseDeadline = pending.responseDeadline,
               acceptedAt >= responseDeadline {
                requestDidTimeOut(
                    messageId: effect.messageId,
                    command: pending.expectedCommand,
                    generation: pending.generation,
                    identity: timeoutIdentity
                )
                return
            }
            lastFinalAcceptanceForTestingStorage = acceptedAt
            if let pending = pendingResponses[effect.messageId],
               pending.requestIdentity == identity,
               case .transfer(let ticket) = pending.completionTarget {
                _ = transitionTransferRequest(
                    ticket.transferIdentifier,
                    .wireFinalAccepted(ticket, at: acceptedAt, hasGrant: effect.credits != nil)
                )
            }
            if var pending = pendingResponses[effect.messageId],
               pending.requestIdentity == identity,
               pending.usesSenderLoop {
                let activeRecord = activePostAuthRequestRecords[identity]
                guard let activeRecord else { return }
                if let deadline = activeRecord.wireDrainDeadline, acceptedAt >= deadline {
                    pending.wireDrainExpired = true
                    if case .transfer(let ticket) = pending.completionTarget {
                        _ = transitionTransferRequest(
                            ticket.transferIdentifier,
                            .callerTerminal(ticket, state: .timedOut, wire: .sessionTerminal)
                        )
                    } else {
                        updateActivePostAuthRecord(identity) { $0.wire = .sessionTerminal }
                    }
                    if let timerIdentity = activeRecord.wireDrainTimerIdentity {
                        terminalWireDrainTimerIdentities.insert(timerIdentity)
                    }
                    pendingResponses[effect.messageId] = pending
                    beginWireDrainTerminalization(
                        timerIdentity: activeRecord.wireDrainTimerIdentity,
                        cause: "wire_drain_final_at_or_after_deadline",
                        error: SMBTransportError.timedOut
                    )
                    return
                }
                recordAcceptedFinal(
                    &pending,
                    asyncId: asyncId,
                    pendingCount: pendingCount,
                    frame: frame,
                    status: status,
                    sendPhase: sendPhase,
                    at: acceptedAt
                )
                if case .transfer = pending.completionTarget {
                    // Transfer wire state is projected through transitionTransferRequest above.
                } else {
                    activeRecord.wire = .finalAccepted
                    activeRecord.finalAcceptedAt = acceptedAt
                    if effect.credits != nil {
                        activeRecord.outstandingCreditGrantAcknowledgements += 1
                    }
                }
                if pending.cancelQueued {
                    queuedControlSends.removeAll { $0.requestIdentity == identity }
                    pending.cancelQueued = false
                    updateActivePostAuthRecord(identity) { $0.unselectedControlOwned = false }
                }
                pendingResponses[effect.messageId] = pending
                completeOperationBarrierIfWireWorkIsComplete(for: identity)
                completeOrdinaryDrainIfReady(
                    messageId: effect.messageId,
                    conditionCompletedAt: acceptedAt
                )
                return
            }
            if sendPhase == .sent {
                finishAcceptedFinal(
                    messageId: effect.messageId,
                    frame: frame,
                    status: status,
                    deferReadPayloadDecode: deferReadPayloadDecode
                )
                return
            }
            guard var pending = pendingResponses[effect.messageId],
                  pending.requestIdentity == identity else { return }
            recordAcceptedFinal(
                &pending,
                asyncId: asyncId,
                pendingCount: pendingCount,
                frame: frame,
                status: status,
                sendPhase: sendPhase,
                at: acceptedAt
            )
            pendingResponses[effect.messageId] = pending
        }
    }

    private func advanceCleanupAtFinalAcceptance(
        messageId: UInt64,
        acceptedAt: ContinuousClock.Instant
    ) -> Bool {
        guard var pending = pendingResponses[messageId], pending.cleanupDeadlines != nil else { return true }
        let record = activePostAuthRequestRecords[pending.requestIdentity]
        let disposition = applyCleanupDeadlineEvent(
            .finalAccepted,
            at: acceptedAt,
            messageId: messageId,
            pending: &pending,
            record: record
        )
        return disposition != .terminal
    }

    @discardableResult
    private func applyCleanupDeadlineEvent(
        _ event: SMBCleanupDeadlineEvent,
        at eventTime: ContinuousClock.Instant,
        messageId: UInt64,
        pending: inout SMBPendingResponse,
        record: SMBSessionActiveRequestRecord?
    ) -> SMBCleanupDeadlineDisposition {
        guard let deadlines = pending.cleanupDeadlines else { return .beforeSoft }

        let fullSendCompletedAt: ContinuousClock.Instant?
        let sendOwnerRecoveredAt: ContinuousClock.Instant?
        if let record {
            fullSendCompletedAt = record.fullSendCompletedAt
            sendOwnerRecoveredAt = record.originalSendOwnerRecoveredAt
        } else if pending.sendPhase == .sent {
            // parkCleanupPendingForTesting models the already-sent legacy cleanup path.
            fullSendCompletedAt = deadlines.intentAt
            sendOwnerRecoveredAt = deadlines.intentAt
        } else {
            fullSendCompletedAt = nil
            sendOwnerRecoveredAt = nil
        }

        let disposition = deadlines.disposition(
            for: event,
            at: eventTime,
            fullSendCompletedAt: fullSendCompletedAt,
            finalAcceptedAt: record?.finalAcceptedAt,
            sendOwnerRecoveredAt: sendOwnerRecoveredAt
        )
        switch disposition {
        case .beforeSoft:
            break
        case .completedBeforeSoft:
            clearCleanupSoftDeadline(messageId: messageId, pending: &pending, record: record)
        case .draining, .completedAfterSoft:
            enterCleanupDrain(messageId: messageId, pending: &pending, record: record, deadlines: deadlines)
        case .terminal:
            if let record { record.wire = .sessionTerminal }
            pendingResponses[messageId] = pending
            beginSessionFaultTerminalization(
                cause: "cleanup_deadline_at_or_after_fixed_boundary",
                error: SMBTransportError.timedOut
            )
        }
        return disposition
    }

    private func clearCleanupSoftDeadline(
        messageId: UInt64,
        pending: inout SMBPendingResponse,
        record: SMBSessionActiveRequestRecord?
    ) {
        record?.cleanupTimeoutTask?.cancel()
        if let record {
            record.cleanupTimeoutTask = nil
            record.cleanupTimeoutIdentity = nil
        }
        pending.cleanupTimeoutTask?.cancel()
        pending.cleanupTimeoutTask = nil
        pending.cleanupTimeoutIdentity = nil
        if let tree = pending.cleanupTreeIdentity,
           var intent = treeCleanupIntents[tree], intent.owner == pending.requestIdentity {
            intent.timeoutTask?.cancel()
            intent.timeoutTask = nil
            intent.timeoutIdentity = nil
            treeCleanupIntents[tree] = intent
        }
        pendingResponses[messageId] = pending
    }

    private func enterCleanupDrain(
        messageId: UInt64,
        pending: inout SMBPendingResponse,
        record: SMBSessionActiveRequestRecord?,
        deadlines: SMBCleanupDeadlines
    ) {
        let owner = pending.requestIdentity
        clearCleanupSoftDeadline(messageId: messageId, pending: &pending, record: record)
        pending.cleanupTombstone = true
        let shouldResumeCaller = !pending.continuationResumed
        pending.continuationResumed = true
        record?.caller = .timedOut
        if let fileId = pending.cleanupFileId {
            transitionCleanupLedger(fileId, owner: owner, .beginDrain(messageId: messageId))
        }
        if let tree = pending.cleanupTreeIdentity {
            _ = retirementLedger.transitionTreeCleanupLedger(tree, owner: owner, event: .beginDrain(messageId: messageId))
        }
        if pending.cleanupDrainIdentity == nil {
            let timerIdentity = UUID()
            pending.cleanupDrainIdentity = timerIdentity
            pending.cleanupDrainTask = startCleanupHardDeadline(
                messageId: messageId,
                owner: owner,
                timerIdentity: timerIdentity,
                deadlines: deadlines
            )
        }
        pendingResponses[messageId] = pending
        if shouldResumeCaller {
            resolvePendingCompletion(
                pending.completionTarget,
                with: .failure(SMBTransportError.timedOut)
            )
        }
        cleanupSoftDeadlineAppliedHookForTesting?()
    }

    /// A final that arrives while the request is still being sent also stops the transfer it belongs to.
    private func recordAcceptedFinal(
        _ pending: inout SMBPendingResponse,
        asyncId: UInt64?,
        pendingCount: Int,
        frame: SMBReceivedFrame,
        status: UInt32,
        sendPhase: SMBPendingResponseSendPhase,
        at acceptedAt: ContinuousClock.Instant
    ) {
        pending.asyncId = asyncId
        pending.pendingCount = pendingCount
        pending.finalSeen = true
        pending.acceptedFinalFrame = frame
        pending.acceptedFinalStatus = status
        guard sendPhase == .sending else { return }
        pending.earlyReadPayloadLength = stopReadTransferForEarlyFinal(
            pending.completionTarget,
            frame: frame,
            status: status,
            at: acceptedAt
        )
        pending.earlyWriteResult = stopWriteTransferForEarlyFinal(
            pending.completionTarget,
            frame: frame,
            status: status,
            at: acceptedAt
        )
    }

    private func stopReadTransferForEarlyFinal(
        _ target: SMBPendingResponseCompletionTarget,
        frame: SMBReceivedFrame,
        status: UInt32,
        at acceptedAt: ContinuousClock.Instant
    ) -> UInt32? {
        guard case .transfer(let ticket) = target,
              let state = readTransfers[ticket.transferIdentifier],
              ticket.epoch == state.window.epoch else {
            return nil
        }

        if status == SMB2Status.endOfFile {
            stopReadTransfer(
                state,
                for: .readBoundary(
                    offset: ticket.offset,
                    requestedLength: ticket.requestedLength,
                    receivedLength: 0
                ),
                at: acceptedAt
            )
            return nil
        }
        guard status == SMB2Status.success else {
            let error = SMBErrorMapper.failure(status: status, operation: "READ")
            stopReadTransfer(state, for: .offsetFailure(offset: ticket.offset, error: error), at: acceptedAt)
            return nil
        }

        do {
            let payloadLength = try SMB2Read.responsePayloadLength(frame.bytes)
            guard payloadLength <= Int(ticket.requestedLength) else {
                throw SMBCodecError.invalidValue("SMB read returned more data than requested")
            }
            if payloadLength < Int(ticket.requestedLength) {
                stopReadTransfer(
                    state,
                    for: .readBoundary(
                        offset: ticket.offset,
                        requestedLength: ticket.requestedLength,
                        receivedLength: UInt32(payloadLength)
                    ),
                    at: acceptedAt
                )
            }
            return UInt32(payloadLength)
        } catch {
            stopReadTransfer(state, for: .offsetFailure(offset: ticket.offset, error: error), at: acceptedAt)
            return nil
        }
    }

    private func resolvePendingCompletion(
        _ target: SMBPendingResponseCompletionTarget,
        with result: Result<SMBReceivedFrame, Error>
    ) {
        switch target {
        case .transaction(let continuation):
            switch result {
            case .success(let frame):
                continuation.resume(returning: frame)
            case .failure(let error):
                continuation.resume(throwing: error)
            }
        case .transfer(let ticket):
            switch result {
            case .success:
                break
            case .failure(let error):
                failTransferRequest(ticket, error: error)
            }
        }
    }

    /// A READ of a live read transfer leaves its payload for the transfer's driver to decode.
    private func finishAcceptedFinal(
        of pending: SMBPendingResponse,
        messageId: UInt64,
        frame: SMBReceivedFrame,
        status: UInt32
    ) {
        let deferReadPayloadDecode: Bool
        if case .transfer(let ticket) = pending.completionTarget,
           readTransfers[ticket.transferIdentifier] != nil {
            deferReadPayloadDecode = true
        } else {
            deferReadPayloadDecode = false
        }
        finishAcceptedFinal(
            messageId: messageId,
            frame: frame,
            status: status,
            deferReadPayloadDecode: deferReadPayloadDecode,
            prevalidatedReadPayloadLength: pending.earlyReadPayloadLength,
            prevalidatedWriteResult: pending.earlyWriteResult
        )
    }

    private func finishAcceptedFinal(
        messageId: UInt64,
        frame: SMBReceivedFrame,
        status: UInt32,
        deferReadPayloadDecode: Bool = false,
        prevalidatedReadPayloadLength: UInt32? = nil,
        prevalidatedWriteResult: SMBTransferFinalResult? = nil
    ) {
        if let pending = pendingResponses[messageId], pending.usesSenderLoop {
            guard let activeRecord = activePostAuthRequestRecords[pending.requestIdentity] else { return }
            let wireDrainSatisfied: Bool
            if activeRecord.wireDrainDeadline == nil {
                wireDrainSatisfied = true
            } else {
                wireDrainSatisfied = pending.wireDrainCompleted
            }
            guard
                  pending.sendPhase == .sent,
                  activeRecord.send == .fullySent,
                  activeRecord.wire == .finalAccepted,
                  !pending.cancelQueued,
                  !pending.cancelSendOwned,
                  !activeRecord.unselectedControlOwned,
                  !activeRecord.originalSendOwned,
                  !activeRecord.selectedCancelOwned,
                  wireDrainSatisfied else {
                return
            }
        }
        if let pending = pendingResponses[messageId] {
            updateActivePostAuthRecord(pending.requestIdentity) {
                if $0.caller == .pending { $0.caller = .success }
            }
        }
        guard var pending = removePendingResponse(messageId: messageId) else { return }
        pending.timeoutTask?.cancel()
        pending.cleanupTimeoutTask?.cancel()
        pending.cleanupDrainTask?.cancel()
        pending.wireDrainTask?.cancel()
        if let cleanupFileId = pending.cleanupFileId {
            transitionCleanupLedger(
                cleanupFileId,
                owner: pending.requestIdentity,
                .finalResponse(messageId: messageId, succeeded: status == SMB2Status.success)
            )
            softExpiredCleanupOwners.remove(pending.requestIdentity)
        }
        if let cleanupTree = pending.cleanupTreeIdentity {
            retirementLedger.resolveTreeCleanup(
                cleanupTree,
                owner: pending.requestIdentity,
                messageId: messageId,
                succeeded: status == SMB2Status.success
            )
            if status == SMB2Status.success {
                _ = transitionCleanupLedger(
                    nil,
                    owner: pending.requestIdentity,
                    .treeDisconnected(cleanupTree)
                )
            }
            finishTreeCleanupIntent(
                cleanupTree,
                owner: pending.requestIdentity,
                forgetRetired: status == SMB2Status.success
            )
        }
        if !pending.continuationResumed {
            pending.continuationResumed = true
            if case .transfer(let ticket) = pending.completionTarget {
                if writeTransfers[ticket.transferIdentifier] != nil {
                    completeWriteTransferRequest(
                        ticket,
                        frame: frame,
                        status: status,
                        prevalidatedResult: prevalidatedWriteResult ?? pending.earlyWriteResult
                    )
                } else {
                    completeReadTransferRequest(
                        ticket,
                        frame: frame,
                        status: status,
                        deferPayloadDecode: deferReadPayloadDecode,
                        prevalidatedPayloadLength: prevalidatedReadPayloadLength
                    )
                }
            } else {
                resolvePendingCompletion(pending.completionTarget, with: .success(frame))
            }
        }
    }

    /// The testing entry points that feed a plaintext packet call this as well: a commit of their own would keep testing
    /// the old steps after `processRawFrame` changes.
    private func commitReceivedFrame(_ frame: SMBReceivedFrame) async throws {
        let effects = try validateResponseFrame(frame)
        try commitResponseEffects(effects, generation: frame.generation, deferReadPayloadDecode: true)
        // Correlation state, final acceptance time, and caller release are committed before
        // this one credit-window hop. A delayed credit acknowledgement cannot move the final
        // acceptance time or release an unvalidated slice.
        await recordCreditGrants(effects, generation: frame.generation)
        await completeReadyOperationBarriers()
    }

    private func markSendStarted(messageId: UInt64, generation: UInt64) -> Bool {
        guard isGenerationActive(generation),
              var pending = pendingResponses[messageId],
              pending.generation == generation else {
            return false
        }
        pending.sendPhase = .sending
        pendingResponses[messageId] = pending
        if case .transfer(let ticket) = pending.completionTarget {
            transferSendStarted(ticket)
        }
        return true
    }

    private func sendDidSucceed(messageId: UInt64, generation: UInt64) async {
        if pendingResponses[messageId]?.usesSenderLoop == true {
            _ = markRequestSent(messageId: messageId, generation: generation)
            return
        }
        let target = reconcileSuccessfulSend(messageId: messageId, generation: generation)
        guard let target else { return }
        do {
            _ = try await sendCancelWithoutGate(target: target, generation: generation)
        } catch {
            handleCancelSendFailure(error, generation: generation)
        }
    }

    /// Reconcile the full-send callback with receive correlation already bound to this
    /// RequestIdentity. An accepted early final is released only at this caller gate.
    private func reconcileSuccessfulSend(messageId: UInt64, generation: UInt64) -> SMB2Cancel.Target? {
        guard isGenerationActive(generation) else { return nil }
        let target = markRequestSent(messageId: messageId, generation: generation)
        if hasReaderEligibleResponseOutstanding {
            startReaderIfNeeded(generation: generation)
        } else {
            makeReaderDormantIfIdle(generation: generation)
        }
        return target
    }

    @discardableResult
    private func markRequestSent(messageId: UInt64, generation: UInt64) -> SMB2Cancel.Target? {
        guard isGenerationActive(generation),
              var pending = pendingResponses[messageId],
              pending.generation == generation else { return nil }
        var originalOwnerRecoveredAt: ContinuousClock.Instant?
        if pending.usesSenderLoop,
           let activeRecord = activePostAuthRequestRecords[pending.requestIdentity] {
            let ownerRecoveredAt = sessionTime.now()
            originalOwnerRecoveredAt = ownerRecoveredAt
            if pending.cleanupDeadlines != nil {
                let disposition = applyCleanupDeadlineEvent(
                    .sendOwnerRecovered,
                    at: ownerRecoveredAt,
                    messageId: messageId,
                    pending: &pending,
                    record: activeRecord
                )
                if disposition == .terminal { return nil }
            }
            activeRecord.originalSendOwnerRecoveredAt = ownerRecoveredAt
            if let deadline = activeRecord.wireDrainDeadline, ownerRecoveredAt >= deadline {
                pending.wireDrainExpired = true
                updateActivePostAuthRecord(pending.requestIdentity) { $0.wire = .sessionTerminal }
                if let timerIdentity = activeRecord.wireDrainTimerIdentity {
                    terminalWireDrainTimerIdentities.insert(timerIdentity)
                }
                pendingResponses[messageId] = pending
                beginWireDrainTerminalization(
                    timerIdentity: activeRecord.wireDrainTimerIdentity,
                    cause: "wire_drain_original_owner_after_deadline",
                    error: SMBTransportError.timedOut
                )
                return nil
            }
        }
        let isTransferRequest: Bool
        if case .transfer = pending.completionTarget {
            isTransferRequest = true
        } else {
            isTransferRequest = false
        }
        if pending.usesSenderLoop,
           pending.cleanupFileId == nil,
           pending.cleanupTreeIdentity == nil,
           requestTimeout == nil,
           !isTransferRequest {
            requestSentCountForTestingStorage += 1
            pending.sendPhase = .sent
            if let activeRecord = activePostAuthRequestRecords[pending.requestIdentity] {
                activeRecord.send = .fullySent
                activeRecord.originalSendOwned = false
            }
            pendingResponses[messageId] = pending
            completeOperationBarrierIfWireWorkIsComplete(for: pending.requestIdentity)
            resumeSatisfiedTestingCountWaiters()
            completeOrdinaryDrainIfReady(
                messageId: messageId,
                conditionCompletedAt: ownerRecoveryDecisionTime(originalOwnerRecoveredAt)
            )
            return nil
        }
        requestSentCountForTestingStorage += 1
        pending.sendPhase = .sent
        if pending.usesSenderLoop {
            if case .transfer = pending.completionTarget {
                // Transfer send ownership is updated only by transitionTransferRequest.
            } else {
                updateActivePostAuthRecord(pending.requestIdentity) {
                    $0.send = .fullySent
                    $0.originalSendOwned = false
                }
            }
        }
        pendingResponses[messageId] = pending
        completeOperationBarrierIfWireWorkIsComplete(for: pending.requestIdentity)
        resumeSatisfiedTestingCountWaiters()
        if case .transfer(let ticket) = pending.completionTarget {
            let transferStopped: Bool
            if let readState = readTransfers[ticket.transferIdentifier] {
                transferStopped = readState.window.isStopped
            } else if let writeState = writeTransfers[ticket.transferIdentifier] {
                transferStopped = writeState.window.isStopped
            } else {
                transferStopped = false
            }
            let acceptedAt: ContinuousClock.Instant?
            if requestTimeout != nil || transferStopped == true {
                acceptedAt = sessionTime.now()
            } else {
                acceptedAt = nil
            }
            let responseDeadline: ContinuousClock.Instant? = requestTimeout.flatMap { timeout in
                guard !pending.finalSeen else { return nil }
                return acceptedAt.map { $0.advanced(by: timeout) }
            }
            transferFullySent(ticket, responseDeadline: responseDeadline, at: acceptedAt)
        }
        if pending.finalSeen,
           let frame = pending.acceptedFinalFrame,
           let status = pending.acceptedFinalStatus {
            if pending.usesSenderLoop {
                completeOrdinaryDrainIfReady(
                    messageId: messageId,
                    conditionCompletedAt: ownerRecoveryDecisionTime(originalOwnerRecoveredAt)
                )
                return nil
            }
            finishAcceptedFinal(of: pending, messageId: messageId, frame: frame, status: status)
            return nil
        }
        if pending.cleanupFileId != nil || pending.cleanupTreeIdentity != nil {
            // A full send stays in `sending` until the absolute soft deadline. The deadline
            // transition alone creates the caller tombstone and hard-drain timer.
        } else if pending.cancellationRequested {
            // Keep the cancellation tombstone: a later interim must still be able to
            // store its AsyncId so the final response can be correlated (issues/078).
        } else if pending.requestTimeoutPolicy.isEligible, let requestTimeout {
            let command = pending.expectedCommand
            let identity = UUID()
            let responseDeadline = sessionTime.now().advanced(by: requestTimeout)
            pending.responseDeadline = responseDeadline
            pending.timeoutIdentity = identity
            pending.timeoutTask = startRequestTimeout(
                messageId: messageId,
                command: command,
                generation: generation,
                identity: identity,
                deadline: responseDeadline
            )
        }
        pendingResponses[messageId] = pending
        if pending.usesSenderLoop {
            completeOrdinaryDrainIfReady(
                messageId: messageId,
                conditionCompletedAt: ownerRecoveryDecisionTime(originalOwnerRecoveredAt)
            )
            return nil
        }
        guard pendingResponses[messageId]?.cancellationRequested == true else {
            return nil
        }
        if let asyncId = pendingResponses[messageId]?.asyncId {
            return .async(messageId: messageId, asyncId: asyncId)
        }
        return .sync(messageId: messageId)
    }

    private func ownerRecoveryDecisionTime(_ captured: ContinuousClock.Instant?) -> ContinuousClock.Instant {
        if let captured { return captured }
        return sessionTime.now()
    }

    private func requestDidTimeOut(messageId: UInt64, command: UInt16, generation: UInt64, identity: UUID) {
        // Check eligibility before removal: cancellation may invalidate a timer whose
        // callback is already queued for actor delivery.
        guard isGenerationActive(generation),
              let current = pendingResponses[messageId],
              current.generation == generation,
              current.timeoutIdentity == identity,
              !current.continuationResumed,
              !current.cleanupTombstone else {
            return
        }
        if let deadline = current.responseDeadline {
            let now = sessionTime.now()
            if now < deadline {
                var pending = current
                pending.timeoutTask = startRequestTimeout(
                    messageId: messageId,
                    command: command,
                    generation: generation,
                    identity: identity,
                    deadline: deadline
                )
                pendingResponses[messageId] = pending
                return
            }
        }
        if case .transfer(let ticket) = current.completionTarget {
            _ = transitionTransferRequest(
                ticket.transferIdentifier,
                .callerTerminal(ticket, state: .timedOut, wire: .sessionTerminal)
            )
        } else {
            updateActivePostAuthRecord(current.requestIdentity) {
                $0.caller = .timedOut
                $0.wire = .sessionTerminal
            }
        }
        guard var pending = removePendingResponse(messageId: messageId) else { return }
        pending.timeoutTask?.cancel()
        pending.timeoutTask = nil
        pending.timeoutIdentity = nil
        pending.continuationResumed = true
        SMBPerfLog.line(
            "[wire] request_timeout session=\(diagnosticSessionId) message_id=\(messageId) " +
                "command=\(command) send_started=\(pending.sendPhase == .registered ? 0 : 1)"
        )
        resolvePendingCompletion(
            pending.completionTarget,
            with: .failure(SMBTransportError.timedOut)
        )
        // A timed-out sent MessageId cannot be abandoned while the connection remains usable:
        // closing the whole session avoids creating a CommandSequenceWindow hole. Credits are
        // deliberately not refunded because the request reached the wire.
        beginSessionFaultTerminalization(cause: "request_timeout", error: SMBTransportError.timedOut)
        requestTimeoutCompletionCountForTestingStorage += 1
    }

    private func failPendingResponse(messageId: UInt64, error: Error) {
        guard var pending = pendingResponses[messageId] else { return }
        if case .transfer(let ticket) = pending.completionTarget {
            let callerState: SMBRequestCallerState
            if error is CancellationError {
                callerState = .cancelled
            } else if let transportError = error as? SMBTransportError, transportError == .timedOut {
                callerState = .timedOut
            } else {
                callerState = .transportError
            }
            _ = transitionTransferRequest(
                ticket.transferIdentifier,
                .callerTerminal(
                    ticket,
                    state: callerState,
                    wire: error is CancellationError ? nil : .sessionTerminal
                )
            )
        }
        pending.timeoutTask?.cancel()
        pending.timeoutTask = nil
        pending.timeoutIdentity = nil
        if pending.sendPhase != .registered {
            if error is CancellationError {
                pending.cancellationRequested = true
                pendingResponses[messageId] = pending
            } else {
                removePendingResponse(messageId: messageId)
            }
        } else {
            removePendingResponse(messageId: messageId)
            pending.sendTask?.cancel()
        }
        // Cancellation releases the caller but the wire response is unfinished — retain the
        // same record until its final response so it can keep correlating late frames.
        if !pending.continuationResumed {
            pending.continuationResumed = true
            resolvePendingCompletion(pending.completionTarget, with: .failure(error))
            if pending.sendPhase != .registered, pending.cancellationRequested {
                pendingResponses[messageId] = pending
                if ordinaryCancellationTombstoneCount > Self.maxCancellationTombstones {
                    beginSessionFaultTerminalization(
                        cause: "cancel_tombstone_limit",
                        error: SMBCodecError.invalidValue("SMB cancelled request tombstone limit exceeded")
                    )
                }
            }
        }
    }

    private var ordinaryCancellationTombstoneCount: Int {
        pendingResponses.values.filter {
            $0.cleanupFileId == nil && $0.cancellationRequested && $0.continuationResumed
        }.count
    }

    /// Resolves the CANCEL form in the same actor turn that observes the cancellation:
    /// if an interim already stored an AsyncId the async form is required, otherwise sync.
    /// The decision is atomic (no suspension between reading the pending state and
    /// choosing the form) and at most one CANCEL is ever produced per request; however
    /// the actual send suspends afterwards, so an interim processed in that window can
    /// make an already-decided sync CANCEL stale on the wire. That is harmless: servers
    /// fall back to MessageId lookup for sync CANCEL (MS-SMB2 §3.3.5.16).
    private func cancelInFlightRequest(messageId: UInt64, generation: UInt64) -> SMB2Cancel.Target? {
        guard isGenerationActive(generation),
              let pending = pendingResponses[messageId],
              pending.generation == generation,
              !pending.cancellationRequested else { return nil }
        let wasSent = pending.sendPhase == .sent
        let asyncId = pendingResponses[messageId]?.asyncId
        failPendingResponse(messageId: messageId, error: CancellationError())
        guard wasSent, isGenerationActive(generation) else { return nil }
        if let asyncId {
            return .async(messageId: messageId, asyncId: asyncId)
        }
        return .sync(messageId: messageId)
    }

    private func failAllPendingResponses(error: Error) {
        let pending = pendingResponses
        let queued = queuedPostAuthRequests
        queuedPostAuthRequests.removeAll()
        queuedControlSends.removeAll()
        let livePending = pending.filter { !$0.value.continuationResumed }
        if SMBPerfLog.effectiveIsEnabled {
            let details = livePending.sorted { $0.key < $1.key }.prefix(16).map {
                "\($0.key):\($0.value.expectedCommand):\($0.value.continuationResumed ? 1 : 0)"
            }
            let remaining = livePending.count - details.count
            let detail = details.joined(separator: ",") + (remaining > 0 ? ",(+\(remaining) more)" : "")
            // `resumed` counts cancellation tombstones (already-resumed records kept for
            // late-frame correlation). Losing that number makes a post-mortem unable to tell
            // "no victims" from "all victims were already cancelled".
            let resumed = pending.count - livePending.count
            SMBPerfLog.line("[wire] victim session=\(diagnosticSessionId) count=\(pending.count) resumed=\(resumed) pending=\(livePending.count) detail=\(detail)")
        }
        pendingResponses.removeAll()
        pendingMessageIdByIdentity.removeAll()
        resumeCancelledRequestDrainWaiters()
        cancelledBeforeEnqueue.removeAll()
        for identity in Array(activePostAuthRequestRecords.keys) {
            guard activePostAuthRequestRecords[identity]?.transferOwner == nil else { continue }
            updateActivePostAuthRecord(identity) { record in
                if record.caller == .pending {
                    record.caller = error is CancellationError ? .cancelled : .transportError
                }
                if case .notStarted = record.send { record.send = .neverSubmitted }
                record.wire = .sessionTerminal
                record.credit = .discardedOnTerminal
                record.queuedRequestOwned = false
                record.unselectedControlOwned = false
            }
            completeOperationBarrierIfWireWorkIsComplete(for: identity)
        }
        for item in queued {
            failQueuedPostAuthRequest(item, error: error)
        }
        for var waiter in pending.values {
            waiter.timeoutTask?.cancel()
            waiter.cleanupTimeoutTask?.cancel()
            waiter.cleanupDrainTask?.cancel()
            if waiter.wireDrainExpired, let timerIdentity = waiter.wireDrainIdentity {
                terminalWireDrainTimerIdentities.insert(timerIdentity)
            } else {
                waiter.wireDrainTask?.cancel()
            }
            // A cancelled tombstone may still own a blocked send task. It must be cancelled
            // even though its continuation has already been resumed.
            waiter.sendTask?.cancel()
            // A cancellation tombstone may have already resumed its continuation;
            // wire failure must not resume it a second time.
            if waiter.continuationResumed { continue }
            waiter.continuationResumed = true
            // Every `failWire` caller also closes the transport, so cancelling a send that
            // already started is safe, and it keeps a blocked send task from surviving the
            // session failure.
            resolvePendingCompletion(waiter.completionTarget, with: .failure(error))
        }
        // Credit waiters are only ever resumed by grants from received responses; once the
        // receive path is dead they must be drained too (issues/010 §B invariant: every
        // session-owned continuation is resumed by some terminal event).
        if creditFailureTask == nil {
            let creditWindow = creditWindow
            let executor = sessionExecutor
            creditFailureTask = Task(executorPreference: executor) {
                executor.recordExecutionContextForTesting(.creditFailureTask)
                await creditWindow.failAllWaiters(error)
            }
        }
    }

    private func failWire(error: Error, recordFirstFault: Bool = true) {
        let firstFault = wireFailure == nil
        let failure = wireFailure ?? error
        wireFailure = failure
        if firstFault, recordFirstFault {
            SMBPerfLog.line("[wire] first_fault session=\(diagnosticSessionId) error=\(Self.diagnosticError(error))")
        }
        resumeAllTestingCountWaiters()
        failAllPendingResponses(error: failure)
        markReadTransfersSessionFailure(failure)
        markWriteTransfersSessionFailure(failure)
    }

    /// Reads the non-Sendable write transfer state outside `||`: its autoclosures would capture
    /// `state`, which the Linux Swift 6.2 compiler rejects (SendingRisksDataRace).
    private func isWriteTransferAdmissionBlocked(
        _ state: SMBSessionWriteTransfer,
        at now: ContinuousClock.Instant
    ) -> Bool {
        if state.window.isStopped { return true }
        if let deadline = state.operationDeadline, now >= deadline { return true }
        return !isGenerationActive(state.generation)
    }

    private func isGenerationActive(_ generation: UInt64) -> Bool {
        readerLifecycle.activeGeneration == generation && wireFailure == nil
    }

    private func reserveCredit(
        _ packet: [UInt8],
        generation: UInt64,
        treeIdentity: SMBTreeIdentity? = nil,
        requestIdentity: SMBRequestIdentity? = nil,
        cancellationToken: SMBTreeCreditCancellationToken? = nil
    ) async throws -> UInt16 {
        guard isGenerationActive(generation) else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        // The packet was produced by our own encoders; a decode failure means an internal
        // bug. Failing here keeps the credit window in sync with what is actually sent —
        // a silent charge=1 fallback would drift the window against the embedded
        // CreditCharge (issues/012).
        let header = try SMB2Header.decode(packet)
        // MS-SMB2 §3.2.4.1.2: CANCEL is exempt from the credit window — it must go out
        // while the request it cancels still holds the window (e.g. a parked CHANGE_NOTIFY
        // owns the last credit); gating it here would deadlock the cancellation path.
        if header.command == SMB2Commands.cancel {
            return 0
        }
        // MS-SMB2 §3.2.4.1.2: CreditCharge 0 and 1 both consume one credit. Reserving 0
        // would let charge-0 requests inflate the window (each response still grants), so
        // the effective charge is what gets reserved and later refunded on send failure.
        let effectiveCharge = max(1, header.creditCharge)
        let fastReservation: UInt32?
        if let treeIdentity, let requestIdentity {
            if let cancellationToken {
                fastReservation = creditWindow.reserveIfAvailable(
                    charge: effectiveCharge,
                    treeIdentity: treeIdentity,
                    requestIdentity: requestIdentity,
                    cancellationToken: cancellationToken
                )
            } else {
                fastReservation = creditWindow.reserveIfAvailable(
                    charge: effectiveCharge,
                    treeIdentity: treeIdentity,
                    requestIdentity: requestIdentity
                )
            }
        } else {
            fastReservation = creditWindow.reserveIfAvailable(charge: effectiveCharge)
        }
        if fastReservation != nil {
            sessionExecutor.recordExecutionContextForTesting(.creditReservationFastPath)
            debugLine("SMB credit charge=\(effectiveCharge) balance=\(creditWindow.balanceSnapshot)")
            return effectiveCharge
        }
        let balance: UInt32
        if let treeIdentity, let requestIdentity {
            let scopedToken: SMBTreeCreditCancellationToken
            if let cancellationToken {
                scopedToken = cancellationToken
            } else {
                scopedToken = SMBTreeCreditCancellationToken(
                    tree: treeIdentity,
                    request: requestIdentity,
                    refundInterleavingHookForTesting: cleanupCreditRefundInterleavingHookForTesting
                )
                activePostAuthRequestRecords[requestIdentity]?.creditCancellationToken = scopedToken
            }
            balance = try await creditWindow.reserve(
                charge: effectiveCharge,
                treeIdentity: treeIdentity,
                requestIdentity: requestIdentity,
                cancellationToken: scopedToken
            )
        } else {
            balance = try await creditWindow.reserve(
                charge: effectiveCharge,
                messageId: header.messageId,
                command: header.command
            )
        }
        guard isGenerationActive(generation) else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        debugLine("SMB credit charge=\(effectiveCharge) balance=\(balance)")
        return effectiveCharge
    }

    private func claimOrReserveCredit(
        _ packet: [UInt8],
        header suppliedHeader: SMB2Header? = nil,
        generation: UInt64,
        creditReservation: SMBPreReservedCredit?,
        treeIdentity: SMBTreeIdentity? = nil,
        requestIdentity: SMBRequestIdentity? = nil,
        cancellationToken: SMBTreeCreditCancellationToken? = nil
    ) async throws -> UInt16 {
        guard let creditReservation else {
            return try await reserveCredit(
                packet,
                generation: generation,
                treeIdentity: treeIdentity,
                requestIdentity: requestIdentity,
                cancellationToken: cancellationToken
            )
        }
        guard isGenerationActive(generation) else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        let header: SMB2Header
        if let suppliedHeader {
            header = suppliedHeader
        } else {
            header = try SMB2Header.decode(packet)
        }
        guard header.command == SMB2Commands.read || header.command == SMB2Commands.write else {
            throw SMBCodecError.invalidValue("pre-reserved credits are valid only for variable-length READ/WRITE")
        }
        let charge = max(1, header.creditCharge)
        guard charge <= creditReservation.charge else {
            throw SMBCodecError.invalidValue("variable-length request exceeds its reserved SMB credits")
        }
        guard let unusedCharge = creditReservation.claim(for: charge) else {
            throw CancellationError()
        }
        if unusedCharge > 0 {
            await refundCredit(charge: unusedCharge)
        }
        guard isGenerationActive(generation) else {
            await refundCredit(charge: charge)
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        return charge
    }

    private func reserveVariableCredit(
        maximumPayloadLength: UInt32,
        command: UInt16,
        generation: UInt64,
        treeIdentity: SMBTreeIdentity?,
        requestIdentity: SMBRequestIdentity
    ) async throws -> SMBPreReservedCredit {
        guard maximumPayloadLength > 0, isGenerationActive(generation) else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        guard let treeIdentity else {
            throw SMBError.treeUnavailable(treeId: 0, operation: command == SMB2Commands.read ? "READ" : "WRITE")
        }
        let operation = command == SMB2Commands.read ? "READ" : "WRITE"
        try validateTreeAdmission(
            treeId: treeIdentity.treeId,
            command: command,
            operation: operation,
            owner: requestIdentity,
            cleanupTreeIdentity: nil
        )
        let maximumCharge = SMB2Credit.charge(forPayloadLength: UInt64(maximumPayloadLength))
        let charge: UInt16
        if let immediateCharge = creditWindow.reserveUpToIfAvailable(
            maximumCharge: maximumCharge,
            treeIdentity: treeIdentity,
            requestIdentity: requestIdentity
        ) {
            sessionExecutor.recordExecutionContextForTesting(.creditReservationFastPath)
            charge = immediateCharge
        } else {
            let cancellationToken = SMBTreeCreditCancellationToken(tree: treeIdentity, request: requestIdentity)
            treeCreditPreparations[requestIdentity] = SMBTreeCreditPreparation(
                treeIdentity: treeIdentity,
                cancellationToken: cancellationToken
            )
            do {
                charge = try await creditWindow.reserveUpTo(
                    maximumCharge: maximumCharge,
                    treeIdentity: treeIdentity,
                    requestIdentity: requestIdentity,
                    cancellationToken: cancellationToken
                )
            } catch {
                if cancellationToken.isCancelled || retirementLedger.treeLifecycle[treeIdentity] != nil {
                    await settleAbandonedCreditPreparation(for: requestIdentity)
                    throw SMBError.treeUnavailable(treeId: treeIdentity.treeId, operation: operation)
                }
                await settleAbandonedCreditPreparation(for: requestIdentity)
                throw error
            }
            if retirementLedger.treeLifecycle[treeIdentity] != nil {
                await refundCredit(charge: charge)
                await settleAbandonedCreditPreparation(for: requestIdentity)
                throw SMBError.treeUnavailable(treeId: treeIdentity.treeId, operation: operation)
            }
            treeCreditPreparations.removeValue(forKey: requestIdentity)
            return SMBPreReservedCredit(
                charge: charge,
                treeIdentity: treeIdentity,
                requestIdentity: requestIdentity,
                cancellationToken: cancellationToken
            )
        }
        guard isGenerationActive(generation) else {
            await refundCredit(charge: charge)
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        guard retirementLedger.treeLifecycle[treeIdentity] == nil else {
            await refundCredit(charge: charge)
            throw SMBError.treeUnavailable(treeId: treeIdentity.treeId, operation: operation)
        }
        return SMBPreReservedCredit(
            charge: charge,
            treeIdentity: treeIdentity,
            requestIdentity: requestIdentity
        )
    }

    /// A credit wait that ends without handing its credit to a request still holds the request's operation barrier open.
    private func settleAbandonedCreditPreparation(for requestIdentity: SMBRequestIdentity) async {
        treeCreditPreparations.removeValue(forKey: requestIdentity)
        completeOperationBarrierIfWireWorkIsComplete(
            for: requestIdentity,
            progress: .precommitRetirementSettled
        )
        await completeReadyOperationBarriers()
    }

    private func refundUnclaimedCredit(_ reservation: SMBPreReservedCredit) async {
        if let charge = reservation.releaseUnclaimed() {
            await refundCredit(charge: charge)
        }
    }

    private func reserveTransferCredit(
        maximumCharge: UInt16,
        waitIfUnavailable: Bool,
        command: UInt16,
        treeIdentity: SMBTreeIdentity,
        generation: UInt64,
        requestIdentity: SMBRequestIdentity
    ) async throws -> SMBTransferCreditPreparation {
        guard isGenerationActive(generation) else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        let treeId = treeIdentity.treeId
        let operation = transferOperationName(for: command)
        guard connectedTreeIdentity(treeId: treeId) == treeIdentity else {
            throw SMBError.treeUnavailable(treeId: treeId, operation: operation)
        }
        try validateTreeAdmission(
            treeId: treeId,
            command: command,
            operation: operation,
            owner: requestIdentity,
            cleanupTreeIdentity: nil
        )

        let shouldRegisterRetirementToken = waitIfUnavailable
        if waitIfUnavailable, let hook = transferCreditSnapshotHookForTesting {
            let observedBalance = creditWindow.balanceSnapshot
            await hook(treeIdentity, observedBalance)
        }
        try validateTreeAdmission(
            treeId: treeId,
            command: command,
            operation: operation,
            owner: requestIdentity,
            cleanupTreeIdentity: nil
        )

        if waitIfUnavailable,
           let reservation = creditWindow.reserveUpToIfAvailableWithBalance(
               maximumCharge: maximumCharge,
               treeIdentity: treeIdentity,
               requestIdentity: requestIdentity
           ) {
            sessionExecutor.recordExecutionContextForTesting(.creditReservationFastPath)
            return SMBTransferCreditPreparation(
                charge: reservation.charge,
                balance: reservation.balance,
                requestIdentity: requestIdentity,
                treeIdentity: treeIdentity,
                cancellationToken: nil
            )
        }

        let cancellationToken: SMBTreeCreditCancellationToken?
        if shouldRegisterRetirementToken {
            let grantAcceptanceGate: (@Sendable (UInt16) -> Task<Void, Never>?)?
            if let hook = transferCreditGrantAcceptanceGateForTesting {
                grantAcceptanceGate = { charge in hook(requestIdentity, charge) }
            } else {
                grantAcceptanceGate = nil
            }
            let token = SMBTreeCreditCancellationToken(
                tree: treeIdentity,
                request: requestIdentity,
                grantClaimedBeforeAcceptForTesting: grantAcceptanceGate
            )
            cancellationToken = token
            treeCreditPreparations[requestIdentity] = SMBTreeCreditPreparation(
                treeIdentity: treeIdentity,
                cancellationToken: token
            )
        } else {
            cancellationToken = nil
        }

        let reservation: (charge: UInt16, balance: UInt32)
        do {
            if let cancellationToken {
                reservation = try await creditWindow.reserveUpToWithBalance(
                    maximumCharge: maximumCharge,
                    waitIfUnavailable: waitIfUnavailable,
                    treeIdentity: treeIdentity,
                    requestIdentity: requestIdentity,
                    cancellationToken: cancellationToken
                )
            } else {
                reservation = try await creditWindow.reserveUpToWithBalance(
                    maximumCharge: maximumCharge,
                    waitIfUnavailable: waitIfUnavailable,
                    command: command
                )
            }
        } catch {
            if cancellationToken?.isCancelled == true || retirementLedger.treeLifecycle[treeIdentity] != nil {
                if let hook = transferCreditRetirementHookForTesting {
                    await hook(requestIdentity)
                }
                await settleAbandonedCreditPreparation(for: requestIdentity)
                if let refusal = activePostAuthRequestRecords[requestIdentity]?.transferOwner?.admissionRefusal {
                    throw refusal.callerError
                }
                throw SMBError.treeUnavailable(treeId: treeId, operation: operation)
            }
            await settleAbandonedCreditPreparation(for: requestIdentity)
            throw error
        }
        if let refusal = activePostAuthRequestRecords[requestIdentity]?.transferOwner?.admissionRefusal {
            if reservation.charge > 0 { await refundCredit(charge: reservation.charge) }
            await settleAbandonedCreditPreparation(for: requestIdentity)
            throw refusal.callerError
        }
        if retirementLedger.treeLifecycle[treeIdentity] != nil {
            if reservation.charge > 0 { await refundCredit(charge: reservation.charge) }
            await settleAbandonedCreditPreparation(for: requestIdentity)
            throw SMBError.treeUnavailable(treeId: treeId, operation: operation)
        }
        treeCreditPreparations.removeValue(forKey: requestIdentity)
        return SMBTransferCreditPreparation(
            charge: reservation.charge,
            balance: reservation.balance,
            requestIdentity: requestIdentity,
            treeIdentity: treeIdentity,
            cancellationToken: cancellationToken
        )
    }

    private func applyCreditRequest(to packet: inout [UInt8]) {
        let balance = creditWindow.balanceSnapshot
        SMB2Credit.patchCreditRequest(into: &packet, balance: balance, target: SMB2Credit.targetWindowCredits)
    }

    private func refundCredit(charge: UInt16) async {
        guard charge > 0 else {
            let balance = await creditWindow.refund(charge: charge)
            debugLine("SMB credit refund=\(charge) balance=\(balance)")
            return
        }
        let balance: UInt32
        if creditRefundBeforeApplyHookForTesting == nil,
           let immediateBalance = creditWindow.refundIfUncontended(charge: charge) {
            balance = immediateBalance
        } else {
            balance = await awaitCreditArrival {
                if let hook = creditRefundBeforeApplyHookForTesting { await hook() }
                return await creditWindow.refund(charge: charge)
            }
        }
        debugLine("SMB credit refund=\(charge) balance=\(balance)")
        signalReadTransfersForCreditAvailability()
        signalWriteTransfersForCreditAvailability()
    }

    /// The actor is free while credits are on their way to the window, and a WRITE whose last slot retired reads a
    /// zero balance until they land: counting them lets its supplier wait instead of shrinking to one credit (issues
    /// 279 and 313). The caller signals write transfers afterwards, so a supplier parked on the count wakes.
    private func awaitCreditArrival(_ apply: () async -> UInt32) async -> UInt32 {
        creditArrivalsInFlight += 1
        let balance = await apply()
        creditArrivalsInFlight -= 1
        return balance
    }

    private func recordCreditGrants(_ effects: [SMBValidatedResponseEffect], generation: UInt64) async {
        var totalCredits: UInt64 = 0
        var receiptCount = 0
        var finalGrantEffects: [SMBValidatedResponseEffect] = []
        for effect in effects {
            guard let credits = effect.credits else { continue }
            totalCredits += UInt64(credits)
            receiptCount += 1
            if case .final = effect.kind {
                finalGrantEffects.append(effect)
            }
        }
        let balance = await applyCreditGrants(
            totalCredits: totalCredits,
            receiptCount: receiptCount,
            generation: generation
        )
        finalGrantEffects.forEach(acknowledgeFinalCreditGrant)
        guard let balance else { return }
        for effect in effects {
            if let credits = effect.credits {
                debugLine("SMB response credit grant=\(credits) balance=\(balance)")
            }
        }
    }

    private func recordCreditGrants(_ effects: SMBValidatedResponseBatch, generation: UInt64) async {
        switch effects {
        case .single(let effect):
            await recordCreditGrant(effect, generation: generation)
        case .compound(let compoundEffects):
            await recordCreditGrants(compoundEffects, generation: generation)
        }
    }

    private func recordCreditGrant(_ effect: SMBValidatedResponseEffect, generation: UInt64) async {
        guard let credits = effect.credits else { return }
        let balance = await applyCreditGrants(
            totalCredits: UInt64(credits),
            receiptCount: 1,
            generation: generation
        )
        acknowledgeFinalCreditGrant(for: effect)
        guard let balance else { return }
        debugLine("SMB response credit grant=\(credits) balance=\(balance)")
    }

    private func applyCreditGrants(
        totalCredits: UInt64,
        receiptCount: Int,
        generation: UInt64
    ) async -> UInt32? {
        guard receiptCount > 0, isGenerationActive(generation) else { return nil }
        let balance: UInt32
        if let immediateBalance = creditWindow.grantIfUncontended(
            totalCredits: totalCredits,
            receiptCount: receiptCount
        ) {
            balance = immediateBalance
        } else {
            balance = await awaitCreditArrival {
                await creditWindow.grant(totalCredits: totalCredits, receiptCount: receiptCount)
            }
            // A supplier parked on this grant must wake even when it carries no credits. A transfer's own final grant
            // also wakes it through signalTransferWindowOwnerChange; a grant from another response does not.
            signalWriteTransfersForCreditAvailability()
        }
        if let hook = creditGrantAfterAwaitHookForTesting { await hook() }
        guard isGenerationActive(generation) else { return nil }
        if totalCredits > 0 {
            signalReadTransfersForCreditAvailability()
            signalWriteTransfersForCreditAvailability()
        }
        return balance
    }

    private func decryptTransform(_ packet: [UInt8]) throws -> (plaintext: [UInt8], sessionId: UInt64) {
        let perfStart = ContinuousClock.now
        let opened = try security.open(packet, sessionId: sessionId)
        SMBPerfLog.line(
            "decrypt cipher=\(security.encryptionAlgorithm.logLabel) bytes=\(packet.count - SMB3TransformHeader.encodedSize) ms=\(SMBPerfLog.milliseconds(ContinuousClock.now - perfStart))"
        )
        debugDump("decrypted \(packet.count)-byte SMB3 transform", opened.plaintext)
        return opened
    }

    /// MS-SMB2 §3.2.4.1.6: the next MessageId must advance by the CreditCharge of the
    /// request being sent, so a multi-credit READ/WRITE consumes `charge` sequence numbers.
    private func nextMessageId(charge: UInt16 = 1) -> UInt64 {
        if postAuthActive {
            return Self.postAuthMessageIdPlaceholder
        }
        defer { messageId += UInt64(max(1, charge)) }
        return messageId
    }

    private func commitNextMessageId(charge: UInt16) -> UInt64 {
        let selected = messageId
        messageId += UInt64(max(1, charge))
        return selected
    }

    // READ 1 リクエストの local 上限。同時に出す READ の数には上限があるので、
    // チャンクが小さいとスループット上限が RTT × チャンクで決まる (1 本ずつ送っていた
    // ときの実測: 64 KiB × ~19ms RTT で 3.3 MB/s、obaket issue 389)。実際のリクエスト長は
    // negotiate の maxRead と credit 残高 (1 MiB = 16 credits) で常に clamp されるため、
    // サーバ制約は破らない。
    // internal: SMBeePerformanceRegressionTests が期待チャンク数の導出に参照する。
    static let localReadChunkLimit = 1024 * 1024
    // Keep writes comparable to reads; credit/negotiated limits still clamp this.
    static let localWriteChunkLimit = 1024 * 1024

    /// An encrypted request carries the transform header inside the negotiated maximum.
    private var transformOverhead: Int {
        security.hasEncryptionKey ? SMB3TransformHeader.encodedSize : 0
    }

    private func negotiatedReadChunkSize() -> Int {
        SMBTransferLimits.negotiatedChunkSize(localLimit: Self.localReadChunkLimit, negotiatedLimit: maxReadSize, transformOverhead: transformOverhead)
    }

    private func negotiatedWriteChunkSize() -> Int {
        SMBTransferLimits.negotiatedChunkSize(localLimit: Self.localWriteChunkLimit, negotiatedLimit: maxWriteSize, transformOverhead: transformOverhead)
    }

    /// The output buffer of QUERY_DIRECTORY, QUERY_INFO and CHANGE_NOTIFY must not exceed the negotiated MaxTransactSize
    /// (MS-SMB2 2.2.4): Samba refuses a larger one with INVALID_PARAMETER instead of truncating (issue 179).
    private func transactOutputLength(_ requested: UInt32) -> UInt32 {
        min(requested, maxTransactSize)
    }

    private func creditCappedLength(_ requested: UInt32) async -> UInt32 {
        let balance = await creditWindow.balance
        let cap = min(SMB2Credit.payloadCapacity(credits: max(1, balance)), UInt64(UInt32.max))
        return min(requested, UInt32(cap))
    }

    private func debugDump(_ label: String, _ bytes: [UInt8]) {
        debugDump(label, bytes, provenance: .plaintext)
    }

    private func debugDump(_ label: String, _ bytes: [UInt8], provenance: SMBWireDataProvenance) {
        debugLogger.dump(
            label,
            bytes: bytes,
            provenance: provenance,
            encryptedSession: security.hasEncryptionKey
        )
    }

    func debugLine(_ message: String) {
        debugLogger.line(message)
    }

    /// Reports a failure that the session absorbed (issue 187). `detail` is `key=value` pairs; this adds the session ID
    /// and `error`. Also written to the debug and perf logs, so `SMBEE_DEBUG` / `SMBEE_PERF=1` show it without a handler.
    nonisolated func warn(_ reason: SMBWarningReason, _ detail: String = "", error: Error? = nil) {
        Self.emitWarning(
            reason,
            detail,
            error: error,
            sessionId: diagnosticSessionId,
            handler: warningHandler,
            logger: debugLogger
        )
    }

    private static func emitWarning(
        _ reason: SMBWarningReason,
        _ detail: String,
        error: Error?,
        sessionId: String,
        handler: SMBWarningHandler?,
        logger: SMBSessionDebugLogger
    ) {
        var message = "\(reason.rawValue) session=\(sessionId)"
        if !detail.isEmpty { message += " \(detail)" }
        if let error { message += " error=\(diagnosticError(error))" }
        handler?(SMBWarning(reason: reason.rawValue, message: message))
        logger.line("[warn] \(message)")
        if SMBPerfLog.effectiveIsEnabled {
            SMBPerfLog.line("[warn] \(message)")
        }
    }

    /// Read before a request whose failure the session absorbs (a cleanup, a keepalive ECHO), for
    /// ``warnRequestFailure(_:_:error:wireWasLive:)``. Once the wire has failed, every request fails with the wire's
    /// first fault (a receive timeout, a signature fault): the caller already got it from its own operation, yet it is
    /// not one of `isExpectedDuringCleanup`'s errors.
    var isWireLive: Bool {
        wireFailure == nil && readerLifecycle.activeGeneration != nil
    }

    /// The warning for a cleanup request that failed, unless the failure repeats what the caller already saw: the wire
    /// was gone before the request, or the error is a cancellation or a lost connection. A request that is in flight
    /// when the wire fails gets the wire's first fault and still warns (CLOSE is spared: a pending CLOSE makes the
    /// reader end the wire with `connectionClosed`).
    /// A cleanup request that timed out itself still warns, though the session also warned that the timeout ended the
    /// wire (`session_closed_on_fault`): this warning carries the request's own reason and detail (the file of a CLOSE or
    /// an UNLOCK).
    nonisolated func warnRequestFailure(_ reason: SMBWarningReason, _ detail: String = "", error: Error, wireWasLive: Bool) {
        guard wireWasLive, !error.isExpectedDuringCleanup else { return }
        warn(reason, detail, error: error)
    }

    /// The warning for a `withTree` whose tree cleanup failed while it throws the body's error, a timeout or a
    /// cancellation instead (issue 253). Not when the wire is gone by now: a soft deadline or a lease barrier that ran out
    /// because the connection closed (a `SMBClientSession.close` during the body) is the close's own warning.
    func warnTreeCleanupFailure(_ outcome: SMBOperationCloseOutcome, treeId: UInt32) {
        guard case .failed(let failure) = outcome, !failure.isExpected, isWireLive else { return }
        warn(.treeCleanupFailed, String(format: "tree=0x%08x", treeId) + " error=\(failure.description)")
    }

    /// A warning about a failure that the end of the wire caused, unless the session already warned that it ended its wire
    /// (issue 188): that warning carries the error with the cause. Used for a failed keepalive ECHO (it timed out, or the
    /// cleanup ledger limit cut it) and for a one-shot call that lost its connection (issue 191).
    func warnUnlessWireEndReported(_ reason: SMBWarningReason, _ detail: String = "", error: Error) {
        guard !wireEndReported else { return }
        warn(reason, detail, error: error)
    }

    /// Runs the callback from this actor's executor and keeps debug timing out of release builds.
    func invokeSyncUserCallback(label: String, operation: @escaping @Sendable () -> Void) async {
        let executor = sessionExecutor
        let logger = debugLogger
        let sessionID = diagnosticSessionId
        await withTaskExecutorPreference(executor, isolation: nil) {
            await runSMBUserSyncCallbackOnPreferredExecutor(
                operation,
                label: label,
                logger: logger,
                sessionID: sessionID
            )
        }
    }

    func invokeSyncUserCallback<Value: Sendable>(
        label: String,
        callback: (@Sendable (Value) -> Void)?,
        with value: Value
    ) async {
        guard let callback else { return }
        await invokeSyncUserCallback(label: label) { callback(value) }
    }

    /// Runs the callback from this actor's executor. Suspending the callback releases the
    /// executor so cancellation, close, and deadline jobs for this session can run.
    func invokeAsyncUserCallback<Result: Sendable>(
        label: String,
        operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        let executor = sessionExecutor
        let logger = debugLogger
        let sessionID = diagnosticSessionId
        return try await withTaskExecutorPreference(executor, isolation: nil) {
            try await runSMBUserAsyncCallbackOnPreferredExecutor(
                operation,
                label: label,
                logger: logger,
                sessionID: sessionID
            )
        }
    }

}

extension SMBSession {
    private func transitionTransferRequest(
        _ transferIdentifier: UInt64,
        _ event: SMBTransferRequestTransition
    ) -> SMBTransferRequestTransitionResult {
        let readState = readTransfers[transferIdentifier]
        let writeState = writeTransfers[transferIdentifier]
        guard let window = readState?.window ?? writeState?.window else { return .none }

        switch event {
        case .beginPreparing(let identity, let candidateLength, let countsTowardWireDrain, let supplierOwned):
            guard activePostAuthRequestRecords[identity] == nil,
                  let slotIndex = window.beginPreparing(
                    candidateLength: candidateLength,
                    countsTowardWireDrain: countsTowardWireDrain,
                    requestIdentity: identity,
                    externalOwner: supplierOwned
                  ),
                  let key = window.preparingRequestKey(slotIndex: slotIndex) else {
                return .slot(nil)
            }
            // Not compared with the TreeId's current identity here: `.slot(nil)` only makes the transfer wait, and a TreeId
            // that names a later tree is refused by `reserveTransferCredit`, which stops the transfer (issue 153).
            guard let treeIdentity = readState?.treeIdentity ?? writeState?.treeIdentity else {
                _ = window.revokePreparing(slotIndex: slotIndex, at: nil)
                return .slot(nil)
            }
            let treeId = treeIdentity.treeId
            let fileId = readState?.fileId ?? writeState?.fileId ?? []
            let command = readState == nil ? SMB2Commands.write : SMB2Commands.read
            let deadline = readState?.operationDeadline ?? writeState?.operationDeadline
            let requestHandle = SMBTransferRequestHandle(key: key)
            let record = SMBSessionActiveRequestRecord(
                identity: identity,
                command: command,
                sessionId: sessionId,
                treeId: treeId,
                fileId: SMBFileIdLedgerKey(bytes: fileId, treeIdentity: treeIdentity),
                cleanupKey: nil,
                treeIdentity: treeIdentity,
                cleanupTreeIdentity: nil,
                cleanupDeadlines: nil,
                creditCancellationToken: nil,
                maximumCreditCharge: max(1, SMB2Credit.charge(forPayloadLength: UInt64(candidateLength))),
                longPoll: false,
                requestTimeoutPolicy: .eligible,
                responseProtectionPolicy: security.responseProtectionPolicy,
                operationDeadline: deadline
            )
            record.transferOwner = SMBTransferRequestOwner(
                handle: requestHandle,
                window: window,
                supplierOwned: supplierOwned
            )
            window.registerEpochOwner()
            activePostAuthRequestRecords[identity] = record
            return .slot(slotIndex)

        case .reservationPending(let slotIndex):
            window.markPreparingReservationPending(slotIndex: slotIndex)
            if let key = window.preparingRequestKey(slotIndex: slotIndex),
               let record = activePostAuthRequestRecords[key.requestIdentity],
               record.transferOwner?.handle.key == key {
                record.transferOwner?.reservationPending = true
                record.credit = .waiting
            }
            return .none

        case .reservationSettled(let slotIndex, let charge, let cancellationToken):
            guard let key = window.preparingRequestKey(slotIndex: slotIndex),
                  let record = activePostAuthRequestRecords[key.requestIdentity],
                  record.transferOwner?.handle.key == key else { return .none }
            record.transferOwner?.reservationPending = false
            record.transferOwner?.reservedCharge = charge
            record.creditCancellationToken = cancellationToken
            if charge > 0 {
                record.credit = .reserved(maximumCharge: record.maximumCreditCharge)
            } else {
                record.credit = .notApplicable
            }
#if DEBUG
            reportTransferRequestOwnershipForTesting(record)
#endif
            return .none

        case .supplierReturned(let slotIndex):
            guard let key = window.preparingRequestKey(slotIndex: slotIndex),
                  let record = activePostAuthRequestRecords[key.requestIdentity],
                  record.transferOwner?.handle.key == key else {
                return .none
            }
            record.transferOwner?.supplierOwned = false
            window.clearPreparingExternalOwner(slotIndex: slotIndex)
            return .none

        case .sourceEOF(let slotIndex, let time):
            guard let key = window.preparingRequestKey(slotIndex: slotIndex),
                  let record = activePostAuthRequestRecords[key.requestIdentity],
                  record.transferOwner?.handle.key == key else {
                _ = window.revokePreparingForSourceEOF(slotIndex: slotIndex, at: time)
                return .none
            }
            record.transferOwner?.supplierOwned = false
            _ = window.revokePreparingForSourceEOF(slotIndex: slotIndex, at: time)
            closeNoTicketTransferRequest(record, refunded: false)
            reportTransferRequestOwnershipForTesting(record)
            reclaimActivePostAuthRequestRecordIfEligible(key.requestIdentity)
            return .none

        case .revokePreparing(let slotIndex, let time):
            let key = window.preparingRequestKey(slotIndex: slotIndex)
            guard window.revokePreparing(slotIndex: slotIndex, at: time) else { return .bool(false) }
            if let key, let record = activePostAuthRequestRecords[key.requestIdentity],
               record.transferOwner?.handle.key == key {
                record.transferOwner?.supplierOwned = false
                if record.transferOwner?.retirementReceipt != nil {
                    record.transferOwner?.slotReleased = true
                    if record.transferOwner?.retirementRefundsPending == 0 {
                        record.transferOwner?.retirementRefundAcknowledged = true
                        record.creditRefundPending = false
                    }
                } else {
                    closeNoTicketTransferRequest(record, refunded: (record.transferOwner?.reservedCharge ?? 0) > 0)
                }
                closeTransferRetirementReceiptIfReady(record)
                reportTransferRequestOwnershipForTesting(record)
                reclaimActivePostAuthRequestRecordIfEligible(key.requestIdentity)
            }
            return .bool(true)

        case .commit(let slotIndex, let identity, let messageID, let requestedLength, let time):
            guard let record = activePostAuthRequestRecords[identity],
                  let owner = record.transferOwner,
                  let ticket = window.commit(
                    slotIndex: slotIndex,
                    requestIdentity: identity,
                    messageID: messageID,
                    requestedLength: requestedLength,
                    at: time,
                    requestHandle: owner.handle
                  ) else {
                return .ticket(nil)
            }
            record.transferOwner?.ticket = ticket
            record.credit = .prepared(
                maximumCharge: record.maximumCreditCharge,
                actualCharge: record.transferOwner?.reservedCharge ?? 0
            )
            return .ticket(ticket)

        case .selectedPrecommit(let ticket):
            guard let record = transferRecord(for: ticket),
                  window.setExternalOwner(true, for: ticket) else { return .none }
            record.queuedRequestOwned = false
            record.transferOwner?.selectedPrecommitOwned = true
            record.transferOwner?.packetOwned = true
            reportTransferRequestOwnershipForTesting(record)
            return .none

        case .precommitRejected(let ticket, let caller):
            guard let record = transferRecord(for: ticket) else { return .none }
            if record.caller == .pending { record.caller = caller }
            if case .notStarted = record.send { record.send = .neverSubmitted }
            record.queuedRequestOwned = false
            return .none

        case .selectedPrecommitReturned(let ticket, let time):
            guard let record = transferRecord(for: ticket) else { return .none }
            record.transferOwner?.selectedPrecommitOwned = false
            record.transferOwner?.packetOwned = false
            _ = window.setExternalOwner(false, for: ticket)
            finishUnsentRetirementSlotIfReady(record, ticket: ticket, window: window, at: time)
            closeTransferRetirementReceiptIfReady(record)
            reportTransferRequestOwnershipForTesting(record)
            reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
            return .none

        case .wireCommitted(let ticket, let messageId, let charge):
            guard let record = transferRecord(for: ticket) else { return .none }
            record.transferOwner?.selectedPrecommitOwned = false
            record.transferOwner?.packetOwned = false
            _ = window.setExternalOwner(false, for: ticket)
            record.messageId = messageId
            record.send = .committed(messageId: messageId, charge: charge)
            record.credit = .committed(actualCharge: charge)
            record.wire = .waiting
            record.queuedRequestOwned = false
            record.originalSendOwned = true
            return .none

        case .wireStatusPending(let ticket, let asyncId):
            guard let record = transferRecord(for: ticket) else { return .none }
            record.wire = .statusPending(asyncId: asyncId)
            return .none

        case .wireFinalAccepted(let ticket, let acceptedAt, let hasGrant):
            guard let record = transferRecord(for: ticket) else { return .none }
            record.wire = .finalAccepted
            record.finalAcceptedAt = acceptedAt
            if hasGrant { record.outstandingCreditGrantAcknowledgements += 1 }
            return .none

        case .finalCreditGrantAcknowledged(let ticket):
            guard let record = transferRecord(for: ticket),
                  record.outstandingCreditGrantAcknowledgements > 0 else { return .none }
            record.outstandingCreditGrantAcknowledgements -= 1
            closeTransferRetirementReceiptIfReady(record)
            reportTransferRequestOwnershipForTesting(record)
            reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
            return .none

        case .callerTerminal(let ticket, let callerState, let wireState):
            guard let record = transferRecord(for: ticket) else { return .none }
            if record.caller == .pending { record.caller = callerState }
            if let wireState { record.wire = wireState }
            return .none

        case .retirementRefundAcknowledged(let ticket, let time):
            guard let record = transferRecord(for: ticket) else { return .none }
            if let pendingRefunds = record.transferOwner?.retirementRefundsPending, pendingRefunds > 0 {
                record.transferOwner?.retirementRefundsPending = pendingRefunds - 1
                let refundsComplete = pendingRefunds == 1
                record.transferOwner?.retirementRefundAcknowledged = refundsComplete
                if refundsComplete {
                    record.credit = .refunded
                    record.creditRefundPending = false
                }
            } else if record.wire != .sessionTerminal {
                record.credit = .refunded
                record.creditRefundPending = false
            }
            finishUnsentRetirementSlotIfReady(record, ticket: ticket, window: window, at: time)
            closeTransferRetirementReceiptIfReady(record)
            reportTransferRequestOwnershipForTesting(record)
            reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
            signalTransferWindowOwnerChange(transferIdentifier)
            return .none

        case .preparationRetirementAcknowledged(let identity, _):
            guard let record = activePostAuthRequestRecords[identity],
                  let pendingRefunds = record.transferOwner?.retirementRefundsPending,
                  pendingRefunds > 0 else { return .none }
            record.transferOwner?.retirementRefundsPending = pendingRefunds - 1
            record.transferOwner?.retirementRefundAcknowledged = pendingRefunds == 1
            if pendingRefunds == 1 { record.creditRefundPending = false }
            closeTransferRetirementReceiptIfReady(record)
            reportTransferRequestOwnershipForTesting(record)
            reclaimActivePostAuthRequestRecordIfEligible(identity)
            return .none

        case .sendStarted(let ticket):
            return .bool(window.markSendStarted(ticket))

        case .retireUnsent(let ticket, let time):
            return retireUnsentTransferRequestInTransition(ticket, window: window, at: time)

        case .admissionRefusal(let ticket, let refusal, let time):
            guard let record = transferRecord(for: ticket),
                  let owner = record.transferOwner,
                  refusal.scope.matches(treeIdentity: record.treeIdentity, fileId: record.fileId) else {
                return .retirementDecision(.committedNeedsWireDrain(ticket.requestIdentity), shouldStartPump: false)
            }
            // A wire commit that won the race keeps the existing drain / terminal policy: the
            // refusal neither records a caller error on it nor stops its window.
            guard record.messageId == nil else {
                return retireUnsentTransferRequestInTransition(ticket, window: window, at: time)
            }
            record.admissionRefusal = refusal
            owner.admissionRefusal = refusal
            let reason = SMBTransferStopReason.offsetFailure(offset: ticket.offset, error: refusal.callerError)
            owner.window.stop(
                for: reason,
                at: time,
                cleanupTimeout: cleanupTimeout,
                operationDeadline: record.operationDeadline
            )
            return retireUnsentTransferRequestInTransition(ticket, window: window, at: time)

        case .admissionRefusalPreparation(let identity, let refusal, let time):
            guard let record = activePostAuthRequestRecords[identity],
                  let owner = record.transferOwner,
                  refusal.scope.matches(treeIdentity: record.treeIdentity, fileId: record.fileId) else { return .none }
            record.admissionRefusal = refusal
            owner.admissionRefusal = refusal
            let reason = SMBTransferStopReason.offsetFailure(
                offset: owner.window.requestFrontier,
                error: refusal.callerError
            )
            owner.window.stop(
                for: reason,
                at: time,
                cleanupTimeout: cleanupTimeout,
                operationDeadline: record.operationDeadline
            )
            record.caller = .noWireWork
            record.send = .neverSubmitted
            record.wire = .notApplicable
            record.transferOwner?.deliveryState = .notApplicable
            if owner.reservationPending, record.transferOwner?.retirementReceipt == nil {
                let receipt = SMBRetirementReceipt(
                    identity: identity,
                    completion: SMBRetirementReceiptCompletion()
                )
                record.transferOwner?.retirementReceipt = receipt
                owner.handle.receiptSlot = receipt
                record.transferOwner?.retirementQueueRemovalAcknowledged = true
                record.transferOwner?.retirementRefundAcknowledged = false
                record.transferOwner?.retirementRefundsPending = 1
                record.creditRefundPending = true
            }
            if !owner.reservationPending, !owner.supplierOwned, owner.reservedCharge == 0 {
                let slotIndex = owner.handle.key.slotIndex
                _ = owner.window.revokePreparing(slotIndex: slotIndex, at: time)
                closeNoTicketTransferRequest(record, refunded: false)
                reportTransferRequestOwnershipForTesting(record)
                closeTransferRetirementReceiptIfReady(record)
                reclaimActivePostAuthRequestRecordIfEligible(identity)
            }
            reportTransferRequestOwnershipForTesting(record)
            return .none

        case .finishUnsentRetirement(let ticket, let time):
            guard let record = transferRecord(for: ticket),
                  record.transferOwner?.canReleaseRetiringSlot == true,
                  window.finishUnsentRetirement(ticket, at: time) else { return .bool(false) }
            record.transferOwner?.slotReleased = true
            closeTransferRetirementReceiptIfReady(record)
            reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
            signalTransferWindowOwnerChange(transferIdentifier)
            return .bool(true)

        case .fullySent(let ticket, let responseDeadline, let time):
            guard window.markFullySent(ticket, responseDeadline: responseDeadline, at: time),
                  let record = transferRecord(for: ticket) else { return .bool(false) }
            record.send = .fullySent
            record.originalSendOwned = false
            return .bool(true)

        case .sendOwnerReturned(let ticket, let time):
            return .bool(window.markSendOwnerFinished(ticket, at: time))

        case .acceptFinal(let ticket, let result, let time):
            guard window.acceptFinal(result, for: ticket, at: time),
                  let record = transferRecord(for: ticket) else { return .bool(false) }
            if record.caller == .pending { record.caller = .success }
            if record.messageId == nil {
                if case .notStarted = record.send { record.send = .neverSubmitted }
                record.wire = .notApplicable
            } else {
                record.wire = .finalAccepted
            }
            reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
            return .bool(true)

        case .finishDecode(let ticket, let result, let time):
            let completed: Bool
            if window.terminallyClosed,
               let record = transferRecord(for: ticket),
               record.transferOwner?.decodeOwned == true {
                completed = window.releaseTerminalOwnedSlot(ticket)
                if completed {
                    record.transferOwner?.decodeOwned = false
                    record.transferOwner?.deliveryState = .discarded
                    record.transferOwner?.slotReleased = window.isSlotVacant(ticket.slotIndex)
                }
            } else {
                completed = window.finishPendingReadDecode(result, for: ticket, at: time)
            }
            if completed, let record = transferRecord(for: ticket) {
                record.transferOwner?.decodeOwned = false
                if !window.terminallyClosed {
                    _ = window.setExternalOwner(false, for: ticket)
                }
                reportTransferRequestOwnershipForTesting(record)
                reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
            }
            return .bool(completed)

        case .beginDecode(let ticket):
            guard let record = transferRecord(for: ticket), window.isPendingReadDecode(for: ticket) else {
                return .bool(false)
            }
            record.transferOwner?.decodeOwned = true
            _ = window.setExternalOwner(true, for: ticket)
            reportTransferRequestOwnershipForTesting(record)
            return .bool(true)

        case .beginDelivery:
            guard let retirement = window.beginNextRetirement(),
                  let record = transferRecord(for: retirement.ticket) else {
                return .retirement(nil)
            }
            record.transferOwner?.deliveryOwned = true
            record.transferOwner?.deliveryState = .active
            _ = window.setExternalOwner(true, for: retirement.ticket)
            reportTransferRequestOwnershipForTesting(record)
            return .retirement(retirement)

        case .finishDelivery(let ticket, let advanceFrontier, let outcome):
            guard let record = transferRecord(for: ticket) else { return .bool(false) }
            let finished: Bool
            if window.terminallyClosed, record.transferOwner?.deliveryOwned == true {
                finished = window.releaseTerminalOwnedSlot(ticket)
            } else {
                finished = window.finishRetirement(ticket, advanceFrontier: advanceFrontier)
                    && window.releaseRetiredSlot(ticket)
            }
            guard finished else { return .bool(false) }
            record.transferOwner?.deliveryOwned = false
            record.transferOwner?.deliveryState = window.terminallyClosed ? .discarded : outcome
            record.transferOwner?.slotReleased = window.isSlotVacant(ticket.slotIndex)
            if !window.terminallyClosed {
                _ = window.setExternalOwner(false, for: ticket)
            }
            reportTransferRequestOwnershipForTesting(record)
            reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
            signalTransferWindowOwnerChange(transferIdentifier)
            return .bool(true)

        case .releaseSlot(let ticket):
            let released = window.releaseRetiredSlot(ticket)
            if released, let record = transferRecord(for: ticket) {
                record.transferOwner?.slotReleased = true
                reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
            }
            return .bool(released)

        case .discardCompleted(let ticket, let forStop):
            let discarded = forStop
                ? window.discardCompletedSlotForStop(ticket)
                : window.discardCompletedSlot(ticket)
            guard discarded, let record = transferRecord(for: ticket) else { return .bool(false) }
            _ = window.releaseRetiredSlot(ticket)
            record.transferOwner?.deliveryState = .discarded
            record.transferOwner?.deliveryOwned = false
            record.transferOwner?.slotReleased = true
            reportTransferRequestOwnershipForTesting(record)
            reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
            return .bool(true)

        case .stop(let reason, let time, let cleanupTimeout, let operationDeadline):
            window.stop(for: reason, at: time, cleanupTimeout: cleanupTimeout, operationDeadline: operationDeadline)
            return .none

        case .terminalClose:
            window.markTerminalClose()
            return .none

        case .terminalJoin(let time):
            window.markTerminalSendOwnersJoined(at: time)
            let ownedRecords = Array(activePostAuthRequestRecords.values.filter { $0.transferOwner?.window === window })
            for record in ownedRecords {
                normalizeActiveRequestRecordAtTerminalJoin(record)
                guard let owner = record.transferOwner else { continue }
                owner.reservationPending = false
                owner.selectedPrecommitOwned = false
                owner.packetOwned = false
                owner.retirementRefundsPending = 0
                owner.retirementRefundAcknowledged = true
                owner.retirementTimerAcknowledged = true
                if owner.ticket == nil {
                    owner.deliveryState = owner.hasExternalOwner ? owner.deliveryState : .notApplicable
                } else if !owner.hasExternalOwner, owner.deliveryState == .pending {
                    owner.deliveryState = .discarded
                }
                if let ticket = owner.ticket {
                    _ = window.setExternalOwner(owner.hasExternalOwner, for: ticket)
                }
            }
            window.reclaimSlotsAfterTerminalJoin()
            for record in ownedRecords {
                if let owner = record.transferOwner,
                   !owner.hasExternalOwner,
                   window.isSlotVacant(owner.handle.key.slotIndex) {
                    record.transferOwner?.slotReleased = true
                }
                closeTransferRetirementReceiptIfReady(record)
                reportTransferRequestOwnershipForTesting(record)
                reclaimActivePostAuthRequestRecordIfEligible(record.identity)
            }
            return .none

        case .beginNextEpoch(let offset):
            return .epoch(window.beginNextEpoch(at: offset))
        }
    }

    private func transferRecord(for ticket: SMBTransferTicket) -> SMBSessionActiveRequestRecord? {
        guard let record = activePostAuthRequestRecords[ticket.requestIdentity],
              record.transferOwner?.handle.key == ticket.requestKey else { return nil }
        return record
    }

    private func closeNoTicketTransferRequest(_ record: SMBSessionActiveRequestRecord, refunded: Bool) {
        guard let owner = record.transferOwner else { return }
        let terminallyClosed = owner.window.terminallyClosed
        owner.deliveryState = .notApplicable
        owner.slotReleased = true
        owner.supplierOwned = false
        owner.reservationPending = false
        if !terminallyClosed {
            record.caller = .noWireWork
            record.send = .neverSubmitted
            record.wire = .notApplicable
            if owner.reservedCharge == 0 {
                record.credit = .notApplicable
            } else if refunded {
                record.credit = .refunded
            }
        }
    }

    private func closeTransferRetirementReceiptIfReady(_ record: SMBSessionActiveRequestRecord) {
        guard let owner = record.transferOwner,
              owner.canCloseRetirementReceipt,
              record.outstandingCreditGrantAcknowledgements == 0,
              !record.creditRefundPending,
              let receipt = owner.retirementReceipt,
              !receipt.isComplete else { return }
        receipt.markComplete()
    }

    private func finishUnsentRetirementSlotIfReady(
        _ record: SMBSessionActiveRequestRecord,
        ticket: SMBTransferTicket,
        window: SMBTransferWindow,
        at time: ContinuousClock.Instant
    ) {
        guard record.transferOwner?.canReleaseRetiringSlot == true,
              window.finishUnsentRetirement(ticket, at: time) else { return }
        record.transferOwner?.slotReleased = true
    }

    private func retireUnsentTransferRequestInTransition(
        _ ticket: SMBTransferTicket,
        window: SMBTransferWindow,
        at time: ContinuousClock.Instant
    ) -> SMBTransferRequestTransitionResult {
        guard let record = transferRecord(for: ticket) else {
            if let receipt = ticket.requestHandle.receiptSlot {
                return .retirementDecision(.alreadyRetired(receipt), shouldStartPump: false)
            }
            return .retirementDecision(.committedNeedsWireDrain(ticket.requestIdentity), shouldStartPump: false)
        }
        if let receipt = record.transferOwner?.retirementReceipt {
            reportTransferRequestOwnershipForTesting(record, duplicateRetirementObserved: true)
            return .retirementDecision(.alreadyRetired(receipt), shouldStartPump: false)
        }
        guard window.retireUnsent(ticket, at: time) else {
            return .retirementDecision(.committedNeedsWireDrain(ticket.requestIdentity), shouldStartPump: false)
        }
        let receipt = SMBRetirementReceipt(
            identity: ticket.requestIdentity,
            completion: SMBRetirementReceiptCompletion()
        )
        record.transferOwner?.retirementReceipt = receipt
        ticket.requestHandle.receiptSlot = receipt
        if let queuedIndex = queuedPostAuthRequests.firstIndex(where: { $0.identity == ticket.requestIdentity }) {
            _ = queuedPostAuthRequests.remove(at: queuedIndex)
        }
        record.queuedRequestOwned = false
        record.transferOwner?.deliveryState = .notApplicable
        record.transferOwner?.retirementQueueRemovalAcknowledged = true
        record.transferOwner?.retirementRefundAcknowledged = false
        record.caller = .noWireWork
        record.send = .neverSubmitted
        record.wire = .notApplicable
        record.transferOwner?.supplierOwned = false
        let lateGrant = record.creditCancellationToken?.cancel() ?? 0
        let reservedCharge = record.transferOwner?.reservedCharge ?? 0
        let refunds = [reservedCharge, lateGrant].filter { $0 > 0 }
        record.transferOwner?.retirementRefundsPending = refunds.count
        record.transferOwner?.retirementRefundAcknowledged = refunds.isEmpty
        let shouldStartPump = !refunds.isEmpty
        reportTransferRequestOwnershipForTesting(record)
        if shouldStartPump {
            record.creditRefundPending = true
            for charge in refunds {
                transferRetirementRefundWorklist.append(
                    SMBTransferRetirementRefundWork(
                        requestIdentity: ticket.requestIdentity,
                        transferIdentifier: ticket.transferIdentifier,
                        ticket: ticket,
                        charge: charge
                    )
                )
            }
        } else {
            record.credit = .notApplicable
            finishUnsentRetirementSlotIfReady(record, ticket: ticket, window: window, at: time)
            closeTransferRetirementReceiptIfReady(record)
            reclaimActivePostAuthRequestRecordIfEligible(ticket.requestIdentity)
        }
        return .retirementDecision(.retiredLocally(receipt), shouldStartPump: shouldStartPump)
    }

    private func reportTransferRequestOwnershipForTesting(
        _ record: SMBSessionActiveRequestRecord,
        duplicateRetirementObserved: Bool = false
    ) {
        guard let hook = transferRequestOwnershipHookForTesting,
              let owner = record.transferOwner else { return }
        let key = owner.handle.key
        hook(SMBTransferRequestOwnershipSnapshot(
            identity: record.identity,
            command: record.command,
            transferIdentifier: key.transferIdentifier,
            slotIndex: key.slotIndex,
            slotSequence: key.slotSequence,
            caller: record.caller,
            send: record.send,
            wire: record.wire,
            credit: record.credit,
            packetOwned: owner.packetOwned,
            selectedPrecommitOwned: owner.selectedPrecommitOwned,
            slotReleased: owner.slotReleased,
            slotVacant: owner.window.isSlotVacant(key.slotIndex),
            duplicateRetirementObserved: duplicateRetirementObserved,
            offset: owner.ticket?.offset,
            supplierOwned: owner.supplierOwned,
            decodeOwned: owner.decodeOwned,
            deliveryUnresolved: owner.deliveryState == .pending || owner.deliveryState == .active,
            deliveryOwned: owner.deliveryOwned,
            deliveryDiscarded: owner.deliveryState == .discarded,
            reservedCharge: owner.reservedCharge,
            outstandingCreditGrantAcknowledgements: record.outstandingCreditGrantAcknowledgements,
            retirementReceiptIdentifier: owner.retirementReceipt?.id,
            retirementReceiptComplete: owner.retirementReceipt?.isComplete ?? false,
            retirementRefundsPending: owner.retirementRefundsPending,
            epochOutstandingOwnerCount: owner.window.epochOutstandingOwnerCount
        ))
    }

    private func signalTransferWindowOwnerChange(_ transferIdentifier: UInt64) {
        if let state = readTransfers[transferIdentifier] {
            signalReadTransfer(state)
        } else if let state = writeTransfers[transferIdentifier] {
            signalWriteTransfer(state)
        }
    }

    private func retireStoppedTransferTickets(in window: SMBTransferWindow) {
        let tickets = activePostAuthRequestRecords.values.compactMap { record -> SMBTransferTicket? in
            guard record.transferOwner?.window === window,
                  let ticket = record.transferOwner?.ticket,
                  record.messageId == nil else { return nil }
            return ticket
        }
        for ticket in tickets {
            _ = retireUnsentTransferRequest(ticket)
        }
    }

    private func retireUnsentTransferRequest(
        _ ticket: SMBTransferTicket
    ) -> SMBUnsentRetirementDecision {
        guard case .retirementDecision(let decision, let shouldStartPump) = transitionTransferRequest(
            ticket.transferIdentifier,
            .retireUnsent(ticket, at: sessionTime.now())
        ) else {
            if let receipt = ticket.requestHandle.receiptSlot {
                return .alreadyRetired(receipt)
            }
            return .committedNeedsWireDrain(ticket.requestIdentity)
        }
        resumeSatisfiedTestingCountWaiters()
        if shouldStartPump {
            startTransferRetirementEffectPumpIfNeeded()
        }
        return decision
    }

    private func startTransferRetirementEffectPumpIfNeeded() {
        guard !transferRetirementRefundWorklist.isEmpty else { return }
        if transferRetirementEffectPumpTask != nil {
            wakeTransferRetirementEffectPump()
            return
        }
        // This coordinator owns one structured child Task per dispatched refund. The live child
        // Task count is bounded by the number of currently running retirement effects; queued
        // effects do not create Tasks until the pump registers them with its task group. A fixed
        // worker count would serialize independent retirement effects and is intentionally avoided.
        transferRetirementEffectPumpCompletedChildren = 0
#if DEBUG
        transferRetirementEffectPumpStartCountForTestingStorage += 1
#endif
        transferRetirementEffectPumpTask = Task(executorPreference: sessionExecutor) { [weak self] in
            await self?.runTransferRetirementEffectPump()
        }
    }

    private func wakeTransferRetirementEffectPump() {
        transferRetirementEffectPumpWakeRevision &+= 1
        let continuation = transferRetirementEffectPumpWakeContinuation
        transferRetirementEffectPumpWakeContinuation = nil
        continuation?.resume()
    }

    private func waitForTransferRetirementEffectPumpWake(after revision: UInt64) async {
        guard transferRetirementEffectPumpWakeRevision == revision else { return }
        await withCheckedContinuation { continuation in
            guard transferRetirementEffectPumpWakeRevision == revision else {
                continuation.resume()
                return
            }
            transferRetirementEffectPumpWakeContinuation = continuation
        }
    }

    private func transferRetirementEffectPumpChildDidComplete() {
        transferRetirementEffectPumpCompletedChildren += 1
        wakeTransferRetirementEffectPump()
    }

    private func runTransferRetirementEffectPump() async {
        await withTaskGroup(of: Void.self) { group in
            var activeChildCount = 0
            while true {
                let observedWakeRevision = transferRetirementEffectPumpWakeRevision
                while !transferRetirementRefundWorklist.isEmpty {
                    let work = transferRetirementRefundWorklist.removeFirst()
                    activeChildCount += 1
                    group.addTask { [weak self] in
                        guard let self else { return }
                        await self.runTransferRetirementRefundEffect(work)
                        await self.transferRetirementEffectPumpChildDidComplete()
                    }
                }
                while transferRetirementEffectPumpCompletedChildren > 0 {
                    _ = await group.next()
                    transferRetirementEffectPumpCompletedChildren -= 1
                    activeChildCount -= 1
                }
                if activeChildCount == 0 && transferRetirementRefundWorklist.isEmpty {
                    break
                }
                await waitForTransferRetirementEffectPumpWake(after: observedWakeRevision)
            }
        }
        transferRetirementEffectPumpWakeContinuation = nil
        transferRetirementEffectPumpTask = nil
        if !transferRetirementRefundWorklist.isEmpty {
            startTransferRetirementEffectPumpIfNeeded()
        }
    }

    private func runTransferRetirementRefundEffect(
        _ work: SMBTransferRetirementRefundWork
    ) async {
        if let hook = cleanupCreditRefundInterleavingHookForTesting {
            await hook(.refundPending(charge: work.charge))
        }
        await refundCredit(charge: work.charge)
        if let ticket = work.ticket {
            _ = transitionTransferRequest(
                work.transferIdentifier,
                .retirementRefundAcknowledged(ticket, at: sessionTime.now())
            )
        } else {
            _ = transitionTransferRequest(
                work.transferIdentifier,
                .preparationRetirementAcknowledged(work.requestIdentity, at: sessionTime.now())
            )
        }
        await completeReadyOperationBarriers()
        resumeSatisfiedTestingCountWaiters()
    }

    fileprivate func beginWriteTransfer(
        treeId: UInt32,
        fileId: [UInt8],
        offset: UInt64,
        operationDeadline: ContinuousClock.Instant?,
        retireSuccessfulWritesInline: Bool
    ) throws -> SMBWriteTransferHandle {
        guard let generation = readerLifecycle.activeGeneration else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        let treeIdentity = try validateTransferFileAdmission(command: SMB2Commands.write, treeId: treeId, fileId: fileId)
        nextTransferIdentifier &+= 1
        let handle = SMBWriteTransferHandle(identifier: nextTransferIdentifier, generation: generation)
        writeTransfers[handle.identifier] = SMBSessionWriteTransfer(
            handle: handle,
            generation: generation,
            treeIdentity: treeIdentity,
            fileId: fileId,
            startingOffset: offset,
            operationDeadline: operationDeadline,
            retireSuccessfulWritesInline: retireSuccessfulWritesInline
        )
        return handle
    }

    fileprivate func stopWriteTransferForCancellation(_ handle: SMBWriteTransferHandle) {
        guard let state = writeTransfers[handle.identifier] else { return }
        stopWriteTransferForOwnerCancellation(state, at: sessionTime.now())
    }

    fileprivate func stepWriteTransfer(
        _ handle: SMBWriteTransferHandle,
        sourceBuffer: [UInt8]?,
        sourceCursor: Int,
        sourceNeedsCreditHint: Bool,
        finishing: SMBWriteTransferDriverFinish?
    ) async -> SMBWriteTransferDriverAction {
        var creditWaitRevision: UInt64?
        // Waiting on grants and refunds in flight happens at most once per step: a contended grant first serves the window's
        // queued waiters, so a supplier that parked on every grant could lose to steady traffic indefinitely.
        var waitedForCreditArrival = false
        var committedBytesFromBuffer = 0
        var bufferCursor = sourceCursor
        switch finishing {
        case .retired(let ticket, let advanceFrontier):
            guard writeTransfers[handle.identifier] != nil else { return .complete }
            _ = transitionTransferRequest(
                handle.identifier,
                .finishDelivery(
                    ticket,
                    advanceFrontier: advanceFrontier,
                    outcome: advanceFrontier ? .delivered : .discarded
                )
            )
        case .protocolFailure(let ticket, let error):
            guard let state = writeTransfers[handle.identifier] else { return .complete }
            stopWriteTransfer(
                state,
                for: .offsetFailure(offset: ticket.offset, error: error),
                at: sessionTime.now()
            )
        case .sourceEOF(let slotIndex):
            guard let state = writeTransfers[handle.identifier] else { return .complete }
            _ = transitionTransferRequest(
                handle.identifier,
                .sourceEOF(slotIndex: slotIndex, at: sessionTime.now())
            )
            state.sourceEOF = true
            signalWriteTransfer(state)
        case .sourceFailure(let slotIndex, let offset, let error):
            guard let state = writeTransfers[handle.identifier] else { return .complete }
            let now = sessionTime.now()
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: now))
            if Task.isCancelled {
                stopWriteTransferForOwnerCancellation(state, at: now)
            } else if let deadline = state.operationDeadline, now >= deadline {
                stopWriteTransfer(state, for: .operationDeadline, at: now)
            } else {
                stopWriteTransfer(state, for: .offsetFailure(offset: offset, error: error), at: now)
            }
        case .suppliedChunk(let slotIndex, let offset, let maximumLength):
            guard let sourceBuffer else {
                return .failed(SMBCodecError.invalidValue("WRITE source buffer was not retained by its owner"))
            }
            _ = transitionTransferRequest(handle.identifier, .supplierReturned(slotIndex: slotIndex))
            let commit = await commitWriteTransferRequest(
                handle,
                slotIndex: slotIndex,
                offset: offset,
                sourceBuffer: sourceBuffer,
                sourceIndex: bufferCursor,
                maximumLength: maximumLength
            )
            switch commit {
            case .committed(let length, let balance, let reservationCreditRevision):
                creditWaitRevision = balance == 0 ? reservationCreditRevision : nil
                committedBytesFromBuffer += Int(length)
                bufferCursor += Int(length)
            case .wait(_, let reservationCreditRevision):
                creditWaitRevision = reservationCreditRevision
            case .stopped:
                break
            case .complete:
                return .complete
            }
        case nil:
            break
        }

        while true {
            guard let state = writeTransfers[handle.identifier] else { return .complete }
            if Task.isCancelled {
                stopWriteTransferForOwnerCancellation(state, at: sessionTime.now())
                creditWaitRevision = nil
            } else if let deadline = state.operationDeadline,
                      sessionTime.now() >= deadline,
                      !state.operationDeadlineStopRecorded {
                stopWriteTransfer(state, for: .operationDeadline, at: sessionTime.now())
                creditWaitRevision = nil
            }

            let hasReadyRetirement = state.window.hasReadyRetirement
            let terminalPriorityStop = state.window.selectedStopReason()?.outranksOffsetFailures == true
            if committedBytesFromBuffer > 0, hasReadyRetirement, !terminalPriorityStop {
                return .committed(length: committedBytesFromBuffer)
            }
            if let retirement = nextWriteTransferRetirement(handle) {
                return .retirement(retirement)
            }
            if state.window.terminallyClosed {
                if committedBytesFromBuffer > 0 {
                    return .committed(length: committedBytesFromBuffer)
                }
                await closeTransportAndWait(cause: "write_transfer_terminal_drain")
                switch await finishWriteTransferAfterDrain(handle) {
                case .wait(let revision):
                    await waitForWriteTransferEvent(handle, after: revision)
                    continue
                case .finished(let error):
                    if let error { return .failed(error) }
                    return .complete
                }
            }
            if state.window.isStopped, state.window.wireDrained {
                if committedBytesFromBuffer > 0 {
                    return .committed(length: committedBytesFromBuffer)
                }
                switch await finishWriteTransferAfterDrain(handle) {
                case .wait(let revision):
                    await waitForWriteTransferEvent(handle, after: revision)
                    continue
                case .finished(let error):
                    if let error { return .failed(error) }
                    return .complete
                }
            }
            if state.sourceEOF, state.window.wireDrained {
                if committedBytesFromBuffer > 0 {
                    return .committed(length: committedBytesFromBuffer)
                }
                switch await finishWriteTransferAfterDrain(handle) {
                case .wait(let revision):
                    await waitForWriteTransferEvent(handle, after: revision)
                    continue
                case .finished(let error):
                    if let error { return .failed(error) }
                    return .complete
                }
            }
            if let creditWaitRevision {
                if creditWaitRevision == state.creditRevision {
                    if !state.window.isStopped {
                        if state.window.committedSlotCount > 0 {
                            if committedBytesFromBuffer > 0,
                               sourceBuffer.map({ bufferCursor >= $0.count }) ?? true {
                                return .committed(length: committedBytesFromBuffer)
                            }
                            await waitForWriteTransferEvent(handle, after: state.revision)
                            continue
                        }
                    }
                }
            }
            creditWaitRevision = nil

            if committedBytesFromBuffer > 0,
               sourceBuffer.map({ bufferCursor >= $0.count }) ?? true {
                return .committed(length: committedBytesFromBuffer)
            }

            if !state.window.isStopped, !state.sourceEOF,
               !state.window.hasReadyRetirement,
               state.window.committedSlotCount < SMBTransferWindow.maximumSlotCount {
                let candidateLength = min(
                    negotiatedWriteChunkSize(),
                    Int(SMBTransferWindow.maximumSlotLength)
                )
                guard candidateLength > 0 else {
                    let error = SMBCodecError.invalidValue("SMB negotiated write size is zero")
                    stopWriteTransfer(
                        state,
                        for: .offsetFailure(offset: state.window.requestFrontier, error: error),
                        at: sessionTime.now()
                    )
                    continue
                }
                let supplierPreparation = sourceBuffer == nil && sourceNeedsCreditHint
                guard let preparationIdentity = makeRequestIdentity(generation: state.generation) else {
                    let error = Self.requestSequenceExhausted
                    stopWriteTransfer(
                        state,
                        for: .offsetFailure(offset: state.window.requestFrontier, error: error),
                        at: sessionTime.now()
                    )
                    continue
                }
                let preparing = transitionTransferRequest(
                    handle.identifier,
                    .beginPreparing(
                        identity: preparationIdentity,
                        candidateLength: UInt32(candidateLength),
                        countsTowardWireDrain: !supplierPreparation,
                        supplierOwned: sourceBuffer == nil
                    )
                )
                guard case .slot(let slotIndex?) = preparing else {
                    await waitForWriteTransferEvent(handle, after: state.revision)
                    continue
                }
                let supplierLength: Int?
                if let sourceBuffer, bufferCursor < sourceBuffer.count {
                    let length = min(sourceBuffer.count - bufferCursor, candidateLength)
                    let commit = await commitWriteTransferRequest(
                        handle,
                        slotIndex: slotIndex,
                        offset: state.window.requestFrontier,
                        sourceBuffer: sourceBuffer,
                        sourceIndex: bufferCursor,
                        maximumLength: length
                    )
                    switch commit {
                    case .committed(let length, let balance, let reservationCreditRevision):
                        creditWaitRevision = balance == 0 ? reservationCreditRevision : nil
                        committedBytesFromBuffer += Int(length)
                        bufferCursor += Int(length)
                        if bufferCursor >= sourceBuffer.count {
                            return .committed(length: committedBytesFromBuffer)
                        }
                        continue
                    case .wait(_, let reservationCreditRevision):
                        if committedBytesFromBuffer > 0,
                           bufferCursor >= sourceBuffer.count {
                            return .committed(length: committedBytesFromBuffer)
                        }
                        creditWaitRevision = reservationCreditRevision
                        continue
                    case .stopped:
                        creditWaitRevision = nil
                        continue
                    case .complete:
                        return .complete
                    }
                } else if sourceNeedsCreditHint {
                    // Snapshot the revision before awaiting the balance: a grant processed while this
                    // read is suspended bumps creditRevision, and waiting on the post-await value
                    // would miss that wakeup.
                    let revisionBeforeBalance = state.creditRevision
                    let balance = await creditWindow.balance
                    let now = sessionTime.now()
                    let admissionBlocked = isWriteTransferAdmissionBlocked(state, at: now)
                    if Task.isCancelled || admissionBlocked {
                        _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: now))
                        if Task.isCancelled {
                            stopWriteTransferForOwnerCancellation(state, at: now)
                        } else if let deadline = state.operationDeadline, now >= deadline {
                            stopWriteTransfer(state, for: .operationDeadline, at: now)
                        } else if !state.window.isStopped {
                            stopWriteTransfer(
                                state,
                                for: .sessionFailure(wireFailure ?? SMBTransportError.connectionClosed),
                                at: now
                            )
                        }
                        continue
                    }
                    if balance == 0 {
                        // The final WRITE can retire and replenish the window while the balance read
                        // is suspended. Do not combine the old zero with the new empty slot set:
                        // the changed revision makes the next iteration recheck instead of waiting.
                        // A grant or refund still in flight has not moved the revision yet (issues 279 and 313).
                        if state.window.committedSlotCount == 0,
                           state.creditRevision == revisionBeforeBalance,
                           creditArrivalsInFlight == 0 || waitedForCreditArrival {
                            supplierLength = min(candidateLength, SMB2Credit.unitSize)
                        } else {
                            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: nil))
                            if creditArrivalsInFlight > 0, !waitedForCreditArrival {
                                waitedForCreditArrival = true
                                // The wait at the top of the loop parks only while a slot is committed, and none is:
                                // park here until the decrement in applyCreditGrants or refundCredit signals this transfer.
                                var parked = false
                                await waitForWriteTransferEvent(handle, after: state.revision) {
                                    parked = true
                                    writeSuppliersParkedForCreditArrivalsForTestingStorage += 1
                                    resumeSatisfiedTestingCountWaiters()
                                }
                                if parked { writeSuppliersParkedForCreditArrivalsForTestingStorage -= 1 }
                                continue
                            }
                            creditWaitRevision = revisionBeforeBalance
                            continue
                        }
                    } else {
                        let creditLimit = min(
                            SMB2Credit.payloadCapacity(credits: balance),
                            UInt64(UInt32.max)
                        )
                        let length = Int(min(UInt64(candidateLength), creditLimit))
                        supplierLength = length
                    }
                } else {
                    supplierLength = candidateLength
                }
                let preparation = SMBWriteTransferPreparation(
                    slotIndex: slotIndex,
                    offset: state.window.requestFrontier,
                    candidateLength: UInt32(candidateLength),
                    supplierLength: supplierLength
                )
                if committedBytesFromBuffer > 0 {
                    return .committed(length: committedBytesFromBuffer)
                }
                return .preparation(preparation)
            }
            if committedBytesFromBuffer > 0 {
                return .committed(length: committedBytesFromBuffer)
            }
            await waitForWriteTransferEvent(handle, after: state.revision)
        }
    }

    private func commitWriteTransferRequest(
        _ handle: SMBWriteTransferHandle,
        slotIndex: Int,
        offset: UInt64,
        sourceBuffer: [UInt8],
        sourceIndex: Int,
        maximumLength: Int
    ) async -> SMBWriteTransferCommitResult {
        guard let state = writeTransfers[handle.identifier] else { return .complete }
        guard let preparationKey = state.window.preparingRequestKey(slotIndex: slotIndex) else {
            return .stopped(revision: state.revision)
        }
        let requestIdentity = preparationKey.requestIdentity
        guard let preparation = state.window.preparingOffsetAndLength(slotIndex: slotIndex),
              preparation.offset == offset,
              sourceIndex >= 0,
              sourceIndex < sourceBuffer.count,
              maximumLength > 0,
              maximumLength <= sourceBuffer.count - sourceIndex,
              maximumLength <= Int(preparation.candidateLength) else {
            let now = sessionTime.now()
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: now))
            let error = SMBCodecError.invalidValue("invalid SMB WRITE transfer preparation")
            stopWriteTransfer(state, for: .offsetFailure(offset: offset, error: error), at: now)
            return .stopped(revision: state.revision)
        }
        let admissionCheckTime = sessionTime.now()
        let deadlineReachedBeforeReservation = state.operationDeadline.map { admissionCheckTime >= $0 } ?? false
        let windowStopped = state.window.isStopped
        let generationActive = isGenerationActive(state.generation)
        if Task.isCancelled || windowStopped || deadlineReachedBeforeReservation || !generationActive {
            _ = transitionTransferRequest(
                handle.identifier,
                .revokePreparing(slotIndex: slotIndex, at: admissionCheckTime)
            )
            if Task.isCancelled {
                stopWriteTransferForOwnerCancellation(state, at: admissionCheckTime)
            } else if deadlineReachedBeforeReservation {
                stopWriteTransfer(state, for: .operationDeadline, at: admissionCheckTime)
            } else if !state.window.isStopped {
                stopWriteTransfer(
                    state,
                    for: .sessionFailure(wireFailure ?? SMBTransportError.connectionClosed),
                    at: admissionCheckTime
                )
            }
            return .stopped(revision: state.revision)
        }
        guard let generation = readerLifecycle.activeGeneration,
              generation == state.generation else {
            let now = sessionTime.now()
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: now))
            stopWriteTransfer(
                state,
                for: .sessionFailure(wireFailure ?? SMBTransportError.connectionClosed),
                at: now
            )
            return .stopped(revision: state.revision)
        }

        let maximumCharge = SMB2Credit.charge(forPayloadLength: UInt64(maximumLength))
        let waitIfUnavailable = state.window.committedSlotCount == 0
        let revisionBeforeReservation = state.revision
        let creditRevisionBeforeReservation = state.creditRevision
        _ = transitionTransferRequest(handle.identifier, .reservationPending(slotIndex: slotIndex))
        let preparationCredit: SMBTransferCreditPreparation
        do {
            preparationCredit = try await reserveTransferCredit(
                maximumCharge: maximumCharge,
                waitIfUnavailable: waitIfUnavailable,
                command: SMB2Commands.write,
                treeIdentity: state.treeIdentity,
                generation: generation,
                requestIdentity: requestIdentity
            )
        } catch {
            let failureTime = sessionTime.now()
            _ = transitionTransferRequest(
                handle.identifier,
                .reservationSettled(slotIndex: slotIndex, charge: 0, cancellationToken: nil)
            )
            _ = transitionTransferRequest(
                handle.identifier,
                .revokePreparing(slotIndex: slotIndex, at: failureTime)
            )
            if let refusal = activePostAuthRequestRecords[requestIdentity]?.transferOwner?.admissionRefusal {
                stopWriteTransfer(
                    state,
                    for: .offsetFailure(offset: offset, error: refusal.callerError),
                    at: failureTime
                )
            } else if Task.isCancelled {
                stopWriteTransferForOwnerCancellation(state, at: failureTime)
            } else if isTreeUnavailable(error) {
                stopWriteTransfer(
                    state,
                    for: .offsetFailure(offset: offset, error: error),
                    at: failureTime
                )
            } else {
                stopWriteTransfer(
                    state,
                    for: .sessionFailure(wireFailure ?? error),
                    at: failureTime
                )
            }
            await completeReadyOperationBarriers()
            return .stopped(revision: state.revision)
        }
        _ = transitionTransferRequest(
            handle.identifier,
            .reservationSettled(
                slotIndex: slotIndex,
                charge: preparationCredit.charge,
                cancellationToken: preparationCredit.cancellationToken
            )
        )
        let reserved = (charge: preparationCredit.charge, balance: preparationCredit.balance)

        let afterReservationTime = sessionTime.now()
        let operationDeadlineReached = state.operationDeadline.map { afterReservationTime >= $0 } ?? false
        let reservationCancelled = Task.isCancelled
        let windowStoppedAfterReservation = state.window.isStopped
        let generationActiveAfterReservation = isGenerationActive(state.generation)
        if reservationCancelled || windowStoppedAfterReservation || operationDeadlineReached
            || !generationActiveAfterReservation {
            if reserved.charge > 0 { await refundCredit(charge: reserved.charge) }
            _ = transitionTransferRequest(
                handle.identifier,
                .revokePreparing(slotIndex: slotIndex, at: sessionTime.now())
            )
            if reservationCancelled {
                stopWriteTransferForOwnerCancellation(state, at: afterReservationTime)
            } else if operationDeadlineReached {
                stopWriteTransfer(state, for: .operationDeadline, at: afterReservationTime)
            } else if !state.window.isStopped {
                stopWriteTransfer(
                    state,
                    for: .sessionFailure(wireFailure ?? SMBTransportError.connectionClosed),
                    at: afterReservationTime
                )
            }
            return .stopped(revision: state.revision)
        }

        guard reserved.charge > 0 else {
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: nil))
            return .wait(
                revision: revisionBeforeReservation,
                creditRevision: creditRevisionBeforeReservation
            )
        }

        let requestLength = min(
            maximumLength,
            Int(clamping: SMB2Credit.payloadCapacity(credits: UInt32(reserved.charge)))
        )
        let requestData = Array(sourceBuffer[sourceIndex..<(sourceIndex + requestLength)])
        let creditReservation = SMBPreReservedCredit(
            charge: reserved.charge,
            treeIdentity: preparationCredit.treeIdentity,
            requestIdentity: preparationCredit.requestIdentity,
            cancellationToken: preparationCredit.cancellationToken
        )
        let requestMessageID = nextMessageId(
            charge: SMB2Credit.charge(forPayloadLength: UInt64(requestLength))
        )
        let packet: [UInt8]
        let requestHeader: SMB2Header
        do {
            try validateTransferFileAdmission(
                command: SMB2Commands.write,
                treeId: state.treeId,
                fileId: state.fileId,
                admittedTreeIdentity: state.treeIdentity
            )
            packet = try SMB2Write.encodeRequest(
                messageId: requestMessageID,
                sessionId: sessionId,
                treeId: state.treeId,
                fileId: state.fileId,
                offset: offset,
                data: requestData
            )
            requestHeader = try SMB2Header.decode(packet)
        } catch {
            await refundUnclaimedCredit(creditReservation)
            let failureTime = sessionTime.now()
            _ = transitionTransferRequest(
                handle.identifier,
                .revokePreparing(slotIndex: slotIndex, at: failureTime)
            )
            stopWriteTransfer(
                state,
                for: .offsetFailure(offset: offset, error: error),
                at: failureTime
            )
            return .stopped(revision: state.revision)
        }

        guard case .ticket(let ticket?) = transitionTransferRequest(
            handle.identifier,
            .commit(
                slotIndex: slotIndex,
                identity: requestIdentity,
                messageID: requestMessageID,
                requestedLength: UInt32(requestLength),
                at: nil
            )
        ) else {
            await refundUnclaimedCredit(creditReservation)
            let now = sessionTime.now()
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: now))
            if !state.window.isStopped {
                stopWriteTransfer(
                    state,
                    for: .sessionFailure(wireFailure ?? SMBTransportError.connectionClosed),
                    at: now
                )
            }
            return .stopped(revision: state.revision)
        }

        debugDump("WRITE request", packet)
        if postAuthActive {
            do {
                _ = try await enqueuePostAuthRequest(
                    identity: requestIdentity,
                    packet: packet,
                    header: requestHeader,
                    generation: generation,
                    responseLabel: "WRITE transfer response",
                    longPoll: false,
                    requestTimeoutPolicy: .eligible,
                    target: .transfer(ticket),
                    cleanupKey: nil,
                    treeIdentity: preparationCredit.treeIdentity,
                    cleanupTreeIdentity: nil,
                    cleanupDeadlines: nil,
                    creditReservation: creditReservation,
                    sendKind: .signed
                )
            } catch {
                if let refusal = activePostAuthRequestRecords[requestIdentity]?.transferOwner?.admissionRefusal {
                    refuseTransferRequestForAdmission(ticket, refusal: refusal)
                } else if isTreeUnavailable(error) {
                    refuseTransferRequestForTree(ticket, error: error)
                } else {
                    terminateTransferAdmissionFailure(ticket, error: error)
                    await creditFailureTask?.value
                }
                await refundUnclaimedCredit(creditReservation)
                return .stopped(revision: state.revision)
            }
        } else {
            _ = transitionTransferRequest(
                ticket.transferIdentifier,
                .wireCommitted(ticket, messageId: requestHeader.messageId, charge: reserved.charge)
            )
            registerPendingResponse(
                packet: packet,
                requestHeader: requestHeader,
                requestIdentity: requestIdentity,
                generation: generation,
                label: "WRITE transfer response",
                requestTimeoutPolicy: .eligible,
                responseProtectionPolicy: security.responseProtectionPolicy,
                completionTarget: .transfer(ticket),
                send: { [weak self] packet, messageId, preparedCreditCharge in
                    guard let self else { throw CancellationError() }
                    try await self.sendSigned(
                        packet,
                        messageId: messageId,
                        generation: generation,
                        creditReservation: preparedCreditCharge == nil ? creditReservation : nil,
                        preparedCreditCharge: preparedCreditCharge,
                        creditRequestAlreadyApplied: preparedCreditCharge != nil
                    )
                }
            )
        }
        signalWriteTransfer(state)
        return .committed(
            length: UInt32(requestLength),
            creditBalance: reserved.balance,
            creditRevision: creditRevisionBeforeReservation
        )
    }

    fileprivate func stepReadTransfer(
        _ handle: SMBReadTransferHandle,
        finishing: SMBReadTransferDriverFinish?
    ) async -> SMBReadTransferDriverAction {
        switch finishing {
        case .retirement(let retirementFinish):
            finishReadTransferRetirement(
                handle,
                ticket: retirementFinish.ticket,
                advanceFrontier: retirementFinish.advanceFrontier,
                callbackError: retirementFinish.callbackError,
                callerCancelled: retirementFinish.callerCancelled
            )
        case .decodedRead(let ticket, let result):
            finishReadTransferDecode(handle, ticket: ticket, result: result)
        case nil:
            break
        }

        var creditWaitRevision: UInt64?
        while true {
            guard let state = readTransfers[handle.identifier] else { return .complete }
            if Task.isCancelled {
                stopReadTransferForOwnerCancellation(state, at: sessionTime.now())
                creditWaitRevision = nil
            } else if let deadline = state.operationDeadline,
                      sessionTime.now() >= deadline,
                      !state.operationDeadlineStopRecorded {
                stopReadTransfer(state, for: .operationDeadline, at: sessionTime.now())
                creditWaitRevision = nil
            }
            if let retirement = nextReadTransferRetirement(handle) {
                return .retirement(retirement)
            }
            if let decode = nextReadTransferDecode(handle) {
                return .decode(decode)
            }
            if let creditWaitRevision,
               creditWaitRevision == state.creditRevision,
               !state.window.isStopped {
                await waitForReadTransferEvent(handle, after: state.revision)
                continue
            }
            creditWaitRevision = nil

            let admission = await admitReadTransferRequest(handle)
            switch admission {
            case .retry:
                continue
            case .wait(let revision, let admissionCreditRevision):
                creditWaitRevision = admissionCreditRevision
                guard let current = readTransfers[handle.identifier] else { return .complete }
                if current.window.requestFrontier >= current.endOffset, current.window.wireDrained {
                    switch await finishReadTransferAfterDrain(handle) {
                    case .wait(let currentRevision):
                        await waitForReadTransferEvent(handle, after: currentRevision)
                    case .rebase:
                        creditWaitRevision = nil
                    case .finished(let error):
                        if let error { return .failed(error) }
                        return .complete
                    }
                } else {
                    await waitForReadTransferEvent(handle, after: revision)
                }
            case .stopped(let revision):
                creditWaitRevision = nil
                guard let current = readTransfers[handle.identifier] else { return .complete }
                if current.window.terminallyClosed {
                    await closeTransportAndWait(cause: "read_transfer_terminal_drain")
                }
                guard let currentAfterClose = readTransfers[handle.identifier] else { return .complete }
                if currentAfterClose.window.wireDrained {
                    switch await finishReadTransferAfterDrain(handle) {
                    case .wait(let currentRevision):
                        await waitForReadTransferEvent(handle, after: currentRevision)
                    case .rebase:
                        creditWaitRevision = nil
                    case .finished(let error):
                        if let error { return .failed(error) }
                        return .complete
                    }
                } else {
                    await waitForReadTransferEvent(handle, after: max(revision, currentAfterClose.revision))
                }
            case .committed(let balance, let reservationCreditRevision):
                guard let current = readTransfers[handle.identifier] else { return .complete }
                creditWaitRevision = balance == 0 && current.creditRevision == reservationCreditRevision
                    ? reservationCreditRevision
                    : nil
            case .complete:
                return .complete
            }
        }
    }

    fileprivate func beginReadTransfer(
        treeId: UInt32,
        fileId: [UInt8],
        offset: UInt64,
        length: UInt64,
        operationDeadline: ContinuousClock.Instant?
    ) throws -> SMBReadTransferHandle {
        let (endOffset, overflow) = offset.addingReportingOverflow(length)
        guard !overflow else { throw SMBCodecError.invalidValue("SMB read offset overflow") }
        guard let generation = readerLifecycle.activeGeneration else {
            throw wireFailure ?? SMBTransportError.connectionClosed
        }
        let treeIdentity = try validateTransferFileAdmission(command: SMB2Commands.read, treeId: treeId, fileId: fileId)
        nextTransferIdentifier &+= 1
        let handle = SMBReadTransferHandle(identifier: nextTransferIdentifier, generation: generation)
        readTransfers[handle.identifier] = SMBSessionReadTransfer(
            handle: handle,
            generation: generation,
            treeIdentity: treeIdentity,
            fileId: fileId,
            startingOffset: offset,
            endOffset: endOffset,
            operationDeadline: operationDeadline
        )
        return handle
    }

    private func waitForReadTransferEvent(_ handle: SMBReadTransferHandle, after revision: UInt64) async {
        guard let state = readTransfers[handle.identifier], state.revision == revision else { return }
        await withCheckedContinuation { continuation in
            guard let current = readTransfers[handle.identifier], current.revision == revision else {
                continuation.resume()
                return
            }
            current.eventWaiters.append(continuation)
        }
    }

    fileprivate func admitReadTransferRequest(_ handle: SMBReadTransferHandle) async -> SMBReadTransferAdmissionResult {
        guard let state = readTransfers[handle.identifier] else { return .complete }
        if Task.isCancelled {
            stopReadTransferForOwnerCancellation(state, at: sessionTime.now())
            return .stopped(revision: state.revision)
        }
        if let deadline = state.operationDeadline {
            let now = sessionTime.now()
            if now >= deadline {
                stopReadTransfer(state, for: .operationDeadline, at: now)
                return .stopped(revision: state.revision)
            }
        }
        guard !state.window.isStopped, isGenerationActive(state.generation) else {
            if !state.window.isStopped {
                stopReadTransfer(
                    state,
                    for: .sessionFailure(wireFailure ?? SMBTransportError.connectionClosed),
                    at: sessionTime.now()
                )
            }
            return .stopped(revision: state.revision)
        }
        guard !state.window.hasReadyRetirement else { return .retry }
        let requestFrontier = state.window.requestFrontier
        guard requestFrontier < state.endOffset else {
            return .wait(revision: state.revision, creditRevision: nil)
        }
        let remaining = state.endOffset - requestFrontier
        let candidateLength = UInt32(min(
            remaining,
            UInt64(min(negotiatedReadChunkSize(), Int(SMBTransferWindow.maximumSlotLength)))
        ))
        guard let preparationIdentity = makeRequestIdentity(generation: state.generation) else {
            let error = Self.requestSequenceExhausted
            stopReadTransfer(
                state,
                for: .offsetFailure(offset: requestFrontier, error: error),
                at: sessionTime.now()
            )
            return .stopped(revision: state.revision)
        }
        let preparing = transitionTransferRequest(
            handle.identifier,
            .beginPreparing(
                identity: preparationIdentity,
                candidateLength: candidateLength,
                countsTowardWireDrain: true,
                supplierOwned: false
            )
        )
        guard case .slot(let slotIndex?) = preparing else {
            return .wait(revision: state.revision, creditRevision: nil)
        }

        let maximumCharge = SMB2Credit.charge(forPayloadLength: UInt64(candidateLength))
        let waitIfUnavailable = state.window.committedSlotCount == 0
        let revisionBeforeReservation = state.revision
        let creditRevisionBeforeReservation = state.creditRevision
        _ = transitionTransferRequest(handle.identifier, .reservationPending(slotIndex: slotIndex))
        let preparationCredit: SMBTransferCreditPreparation
        do {
            preparationCredit = try await reserveTransferCredit(
                maximumCharge: maximumCharge,
                waitIfUnavailable: waitIfUnavailable,
                command: SMB2Commands.read,
                treeIdentity: state.treeIdentity,
                generation: state.generation,
                requestIdentity: preparationIdentity
            )
        } catch {
            let failureTime = sessionTime.now()
            _ = transitionTransferRequest(
                handle.identifier,
                .reservationSettled(slotIndex: slotIndex, charge: 0, cancellationToken: nil)
            )
            _ = transitionTransferRequest(
                handle.identifier,
                .revokePreparing(slotIndex: slotIndex, at: failureTime)
            )
            if let refusal = activePostAuthRequestRecords[preparationIdentity]?.transferOwner?.admissionRefusal {
                stopReadTransfer(
                    state,
                    for: .offsetFailure(offset: requestFrontier, error: refusal.callerError),
                    at: failureTime
                )
            } else if Task.isCancelled {
                stopReadTransferForOwnerCancellation(state, at: failureTime)
            } else if isTreeUnavailable(error) {
                stopReadTransfer(
                    state,
                    for: .offsetFailure(offset: requestFrontier, error: error),
                    at: failureTime
                )
            } else {
                stopReadTransfer(state, for: .sessionFailure(wireFailure ?? error), at: failureTime)
            }
            signalReadTransfer(state)
            await completeReadyOperationBarriers()
            return .stopped(revision: state.revision)
        }
        _ = transitionTransferRequest(
            handle.identifier,
            .reservationSettled(
                slotIndex: slotIndex,
                charge: preparationCredit.charge,
                cancellationToken: preparationCredit.cancellationToken
            )
        )
        let reserved = (charge: preparationCredit.charge, balance: preparationCredit.balance)

        let afterReservationTime: ContinuousClock.Instant?
        let operationDeadlineReached: Bool
        if let deadline = state.operationDeadline {
            let time = sessionTime.now()
            afterReservationTime = time
            operationDeadlineReached = time >= deadline
        } else {
            afterReservationTime = nil
            operationDeadlineReached = false
        }
        let reservationCancelled = Task.isCancelled
        if reservationCancelled || state.window.isStopped || operationDeadlineReached {
            let observedAt = afterReservationTime ?? sessionTime.now()
            if reserved.charge > 0 {
                await refundCredit(charge: reserved.charge)
            }
            _ = transitionTransferRequest(
                handle.identifier,
                .revokePreparing(slotIndex: slotIndex, at: sessionTime.now())
            )
            if reservationCancelled {
                stopReadTransferForOwnerCancellation(state, at: observedAt)
            } else if operationDeadlineReached {
                stopReadTransfer(state, for: .operationDeadline, at: observedAt)
            }
            signalReadTransfer(state)
            return .stopped(revision: state.revision)
        }

        if state.window.hasReadyRetirement {
            if reserved.charge > 0 {
                await refundCredit(charge: reserved.charge)
            }
            let time = state.window.isStopped ? sessionTime.now() : nil
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: time))
            return .retry
        }

        guard reserved.charge > 0 else {
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: nil))
            return .wait(
                revision: revisionBeforeReservation,
                creditRevision: creditRevisionBeforeReservation
            )
        }

        let reservation = SMBPreReservedCredit(
            charge: reserved.charge,
            treeIdentity: preparationCredit.treeIdentity,
            requestIdentity: preparationCredit.requestIdentity,
            cancellationToken: preparationCredit.cancellationToken
        )
        let deadlineReachedBeforeSend: Bool
        if let deadline = state.operationDeadline {
            deadlineReachedBeforeSend = sessionTime.now() >= deadline
        } else {
            deadlineReachedBeforeSend = false
        }
        // Read the non-Sendable transfer state before the condition: `||` takes autoclosures, and
        // the Linux Swift 6.2 compiler rejects capturing `state` in them (SendingRisksDataRace).
        let windowStopped = state.window.isStopped
        let generationActive = isGenerationActive(state.generation)
        if Task.isCancelled || windowStopped || !generationActive || deadlineReachedBeforeSend {
            await refundUnclaimedCredit(reservation)
            let observedAt = sessionTime.now()
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: observedAt))
            if Task.isCancelled {
                stopReadTransferForOwnerCancellation(state, at: observedAt)
            } else if let deadline = state.operationDeadline, observedAt >= deadline {
                stopReadTransfer(state, for: .operationDeadline, at: observedAt)
            } else {
                stopReadTransfer(
                    state,
                    for: .sessionFailure(wireFailure ?? SMBTransportError.connectionClosed),
                    at: observedAt
                )
            }
            signalReadTransfer(state)
            return .stopped(revision: state.revision)
        }

        let requestLength = UInt32(min(UInt64(candidateLength), reservation.payloadLimit))
        let requestMessageID = nextMessageId(
            charge: SMB2Credit.charge(forPayloadLength: UInt64(requestLength))
        )
        let packet: [UInt8]
        let requestHeader: SMB2Header
        do {
            try validateTransferFileAdmission(
                command: SMB2Commands.read,
                treeId: state.treeId,
                fileId: state.fileId,
                admittedTreeIdentity: state.treeIdentity
            )
            packet = try SMB2Read.encodeRequest(
                messageId: requestMessageID,
                sessionId: sessionId,
                treeId: state.treeId,
                fileId: state.fileId,
                offset: requestFrontier,
                length: requestLength
            )
            requestHeader = try SMB2Header.decode(packet)
        } catch {
            await refundUnclaimedCredit(reservation)
            let failureTime = sessionTime.now()
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: failureTime))
            stopReadTransfer(
                state,
                for: .offsetFailure(offset: requestFrontier, error: error),
                at: failureTime
            )
            signalReadTransfer(state)
            return .stopped(revision: state.revision)
        }

        let generation = state.generation
        let requestIdentity = preparationIdentity
        guard case .ticket(let ticket?) = transitionTransferRequest(
            handle.identifier,
            .commit(
                slotIndex: slotIndex,
                identity: requestIdentity,
                messageID: requestMessageID,
                requestedLength: requestLength,
                at: nil
            )
        ) else {
            await refundUnclaimedCredit(reservation)
            let time = state.window.isStopped ? sessionTime.now() : nil
            _ = transitionTransferRequest(handle.identifier, .revokePreparing(slotIndex: slotIndex, at: time))
            signalReadTransfer(state)
            return .stopped(revision: state.revision)
        }

        debugDump("READ request", packet)
        if postAuthActive {
            do {
                _ = try await enqueuePostAuthRequest(
                    identity: requestIdentity,
                    packet: packet,
                    header: requestHeader,
                    generation: generation,
                    responseLabel: "READ transfer response",
                    longPoll: false,
                    requestTimeoutPolicy: .eligible,
                    target: .transfer(ticket),
                    cleanupKey: nil,
                    treeIdentity: preparationCredit.treeIdentity,
                    cleanupTreeIdentity: nil,
                    cleanupDeadlines: nil,
                    creditReservation: reservation,
                    sendKind: .signed
                )
            } catch {
                if let refusal = activePostAuthRequestRecords[requestIdentity]?.transferOwner?.admissionRefusal {
                    refuseTransferRequestForAdmission(ticket, refusal: refusal)
                } else if isTreeUnavailable(error) {
                    refuseTransferRequestForTree(ticket, error: error)
                } else {
                    terminateTransferAdmissionFailure(ticket, error: error)
                    await creditFailureTask?.value
                }
                await refundUnclaimedCredit(reservation)
                return .stopped(revision: state.revision)
            }
        } else {
            _ = transitionTransferRequest(
                ticket.transferIdentifier,
                .wireCommitted(ticket, messageId: requestHeader.messageId, charge: reservation.charge)
            )
            registerPendingResponse(
                packet: packet,
                requestHeader: requestHeader,
                requestIdentity: requestIdentity,
                generation: generation,
                label: "READ transfer response",
                requestTimeoutPolicy: .eligible,
                responseProtectionPolicy: security.responseProtectionPolicy,
                completionTarget: .transfer(ticket),
                send: { [weak self] packet, messageId, preparedCreditCharge in
                    guard let self else { throw CancellationError() }
                    try await self.sendSigned(
                        packet,
                        messageId: messageId,
                        generation: generation,
                        creditReservation: preparedCreditCharge == nil ? reservation : nil,
                        preparedCreditCharge: preparedCreditCharge,
                        creditRequestAlreadyApplied: preparedCreditCharge != nil
                    )
                }
            )
        }
        return .committed(creditBalance: reserved.balance, creditRevision: creditRevisionBeforeReservation)
    }

    fileprivate func nextReadTransferRetirement(_ handle: SMBReadTransferHandle) -> SMBTransferRetirement? {
        guard let state = readTransfers[handle.identifier] else { return nil }
        if state.window.selectedStopReason()?.outranksOffsetFailures == true {
            discardCompletedReadTransferSlots(state)
            return nil
        }
        if case .retirement(let retirement) = transitionTransferRequest(handle.identifier, .beginDelivery) {
            return retirement
        }
        return nil
    }

    fileprivate func nextReadTransferDecode(_ handle: SMBReadTransferHandle) -> SMBReadTransferDecodeWork? {
        guard let state = readTransfers[handle.identifier],
              let (ticket, frame) = state.pendingReadDecodes.first else {
            return nil
        }
        state.pendingReadDecodes.removeValue(forKey: ticket)
        guard case .bool(true) = transitionTransferRequest(handle.identifier, .beginDecode(ticket)) else { return nil }
        return SMBReadTransferDecodeWork(ticket: ticket, frame: frame)
    }

    fileprivate func finishReadTransferRetirement(
        _ handle: SMBReadTransferHandle,
        ticket: SMBTransferTicket,
        advanceFrontier: Bool,
        callbackError: Error? = nil,
        callerCancelled: Bool = false
    ) {
        guard let state = readTransfers[handle.identifier] else { return }
        let now = sessionTime.now()
        if callerCancelled {
            stopReadTransferForOwnerCancellation(state, at: now)
        } else if let callbackError {
            stopReadTransfer(
                state,
                for: .offsetFailure(offset: ticket.offset, error: callbackError),
                at: now
            )
        }
        let deliveryOutcome: SMBTransferDeliveryState
        if callbackError != nil {
            deliveryOutcome = .failed
        } else if callerCancelled || !advanceFrontier {
            deliveryOutcome = .discarded
        } else {
            deliveryOutcome = .delivered
        }
        _ = transitionTransferRequest(
            handle.identifier,
            .finishDelivery(
                ticket,
                advanceFrontier: advanceFrontier && callbackError == nil && !callerCancelled,
                outcome: deliveryOutcome
            )
        )
    }

    private func finishReadTransferDecode(
        _ handle: SMBReadTransferHandle,
        ticket: SMBTransferTicket,
        result: SMBTransferFinalResult
    ) {
        guard let state = readTransfers[handle.identifier] else { return }
        let completionTime: ContinuousClock.Instant?
        if case .failure = result {
            completionTime = sessionTime.now()
        } else {
            completionTime = state.window.isStopped ? sessionTime.now() : nil
        }
        guard case .bool(true) = transitionTransferRequest(
            handle.identifier,
            .finishDecode(ticket, result: result, at: completionTime)
        ) else { return }
        if case .failure(let error, _) = result {
            stopReadTransfer(
                state,
                for: .offsetFailure(offset: ticket.offset, error: error),
                at: completionTime ?? sessionTime.now()
            )
        } else {
            signalReadTransfer(state)
        }
    }

    fileprivate func stopReadTransferForCancellation(_ handle: SMBReadTransferHandle) {
        guard let state = readTransfers[handle.identifier] else { return }
        stopReadTransferForOwnerCancellation(state, at: sessionTime.now())
    }

    fileprivate func finishReadTransferAfterDrain(_ handle: SMBReadTransferHandle) async -> SMBReadTransferDrainResult {
        guard let state = readTransfers[handle.identifier] else { return .finished(nil) }
        guard state.window.wireDrained else { return .wait(revision: state.revision) }

        let drainedAt = sessionTime.now()
        if state.window.drainDeadlineHasWon(at: drainedAt) {
            _ = transitionTransferRequest(
                handle.identifier,
                .stop(
                    .sessionFailure(SMBTransportError.timedOut),
                    at: drainedAt,
                    cleanupTimeout: cleanupTimeout,
                    operationDeadline: state.operationDeadline
                )
            )
            await closeTransportAndWait(
                cause: "read_transfer_drain_timeout",
                diagnosticError: SMBTransportError.timedOut,
                onFault: true
            )
        }

        if state.window.terminallyClosed {
            _ = transitionTransferRequest(handle.identifier, .terminalJoin(at: sessionTime.now()))
        } else {
            discardCompletedReadTransferSlots(state)
        }

        guard state.window.epochReady() else {
            return .wait(revision: state.revision)
        }

        if case .readBoundary(let boundaryOffset, let requestedLength, let receivedLength)? = state.window.selectedStopReason(),
           receivedLength > 0,
           receivedLength < requestedLength {
            let (nextOffset, overflow) = boundaryOffset.addingReportingOverflow(UInt64(receivedLength))
            guard !overflow,
                  case .epoch(true) = transitionTransferRequest(
                    handle.identifier,
                    .beginNextEpoch(offset: nextOffset)
                  ) else {
                let error = SMBCodecError.invalidValue("invalid short READ rebase offset")
                await removeReadTransfer(state)
                return .finished(error)
            }
            await cancelReadTransferDrainTimer(state)
            signalReadTransfer(state)
            return .rebase
        }

        let error: Error?
        if case .readBoundary? = state.window.selectedStopReason() {
            let received = state.window.retireFrontier >= state.startingOffset
                ? state.window.retireFrontier - state.startingOffset
                : 0
            error = SMBReadTransferShortRead(expected: state.endOffset - state.startingOffset, received: received)
        } else {
            // Not `??`: its autoclosure would capture the non-Sendable `state` (see the admission check).
            if let selected = state.window.selectedError() {
                error = selected
            } else if state.window.terminallyClosed {
                error = wireFailure
            } else {
                error = nil
            }
        }
        await removeReadTransfer(state)
        return .finished(error)
    }

    private func completeReadTransferRequest(
        _ ticket: SMBTransferTicket,
        frame: SMBReceivedFrame,
        status: UInt32,
        deferPayloadDecode: Bool,
        prevalidatedPayloadLength: UInt32?
    ) {
        guard let state = readTransfers[ticket.transferIdentifier], ticket.epoch == state.window.epoch else { return }
        let result: SMBTransferFinalResult
        var boundaryLength: UInt32?
        var deferredDecodeFrame: SMBReceivedFrame?
        if status == SMB2Status.endOfFile {
            result = .success(payload: [])
            boundaryLength = 0
        } else if status != SMB2Status.success {
            result = .failure(error: SMBErrorMapper.failure(status: status, operation: "READ"), isSessionFatal: false)
        } else {
            do {
                if deferPayloadDecode {
                    let payloadLength: Int
                    if let prevalidatedPayloadLength {
                        payloadLength = Int(prevalidatedPayloadLength)
                    } else {
                        payloadLength = try SMB2Read.responsePayloadLength(frame.bytes)
                    }
                    guard payloadLength <= Int(ticket.requestedLength) else {
                        throw SMBCodecError.invalidValue("SMB read returned more data than requested")
                    }
                    result = .pendingReadDecode
                    deferredDecodeFrame = frame
                    if payloadLength < Int(ticket.requestedLength) {
                        boundaryLength = UInt32(payloadLength)
                    }
                } else {
                    let payload = try SMB2Read.decodeResponse(frame.bytes)
                    guard payload.count <= Int(ticket.requestedLength) else {
                        throw SMBCodecError.invalidValue("SMB read returned more data than requested")
                    }
                    result = .success(payload: payload)
                    if payload.count < Int(ticket.requestedLength) {
                        boundaryLength = UInt32(payload.count)
                    }
                }
            } catch {
                result = .failure(error: error, isSessionFatal: false)
            }
        }
        let acceptanceTime = state.window.isStopped ? sessionTime.now() : nil
        guard case .bool(true) = transitionTransferRequest(
            ticket.transferIdentifier,
            .acceptFinal(ticket, result: result, at: acceptanceTime)
        ) else { return }
        if let deferredDecodeFrame {
            state.pendingReadDecodes[ticket] = deferredDecodeFrame
        }
        var stopped = false
        switch result {
        case .failure(let error, _):
            stopReadTransfer(
                state,
                for: .offsetFailure(offset: ticket.offset, error: error),
                at: sessionTime.now()
            )
            stopped = true
        case .pendingReadDecode:
            if let boundaryLength {
                stopReadTransfer(
                    state,
                    for: .readBoundary(
                        offset: ticket.offset,
                        requestedLength: ticket.requestedLength,
                        receivedLength: boundaryLength
                    ),
                    at: sessionTime.now()
                )
                stopped = true
            }
        case .success:
            if let boundaryLength {
                stopReadTransfer(
                    state,
                    for: .readBoundary(
                        offset: ticket.offset,
                        requestedLength: ticket.requestedLength,
                        receivedLength: boundaryLength
                    ),
                    at: sessionTime.now()
                )
                stopped = true
            }
        }
        if !stopped { signalReadTransfer(state) }
    }

    private func failReadTransferRequest(_ ticket: SMBTransferTicket, error: Error) {
        guard let state = readTransfers[ticket.transferIdentifier], ticket.epoch == state.window.epoch else { return }
        let failureTime = sessionTime.now()
        _ = transitionTransferRequest(
            ticket.transferIdentifier,
            .acceptFinal(ticket, result: .failure(error: error, isSessionFatal: true), at: failureTime)
        )
        stopReadTransfer(state, for: .sessionFailure(error), at: failureTime)
    }

    private func readTransferSendStarted(_ ticket: SMBTransferTicket) {
        guard let state = readTransfers[ticket.transferIdentifier] else { return }
        if case .bool(true) = transitionTransferRequest(ticket.transferIdentifier, .sendStarted(ticket)),
           state.window.isStopped {
            signalReadTransfer(state)
        }
    }

    private func readTransferFullySent(
        _ ticket: SMBTransferTicket,
        responseDeadline: ContinuousClock.Instant?,
        at time: ContinuousClock.Instant?
    ) {
        guard let state = readTransfers[ticket.transferIdentifier] else { return }
        if case .bool(true) = transitionTransferRequest(
            ticket.transferIdentifier,
            .fullySent(ticket, responseDeadline: responseDeadline, at: time)
        ) {
            if state.window.isStopped {
                scheduleReadTransferDrainTimer(state)
                signalReadTransfer(state)
            }
        }
    }

    private func readTransferSendOwnerFinished(_ ticket: SMBTransferTicket) {
        guard let state = readTransfers[ticket.transferIdentifier] else { return }
        let time = state.window.isStopped ? sessionTime.now() : nil
        if case .bool(true) = transitionTransferRequest(
            ticket.transferIdentifier,
            .sendOwnerReturned(ticket, at: time)
        ), state.window.isStopped {
            signalReadTransfer(state)
        }
    }

    private func stopReadTransferForOwnerCancellation(_ state: SMBSessionReadTransfer, at time: ContinuousClock.Instant) {
        if let deadline = state.operationDeadline, time >= deadline {
            stopReadTransfer(state, for: .operationDeadline, at: time)
        } else {
            stopReadTransfer(state, for: .callerCancelled, at: time)
        }
    }

    private func stopReadTransfer(
        _ state: SMBSessionReadTransfer,
        for reason: SMBTransferStopReason,
        at time: ContinuousClock.Instant
    ) {
        if case .operationDeadline = reason { state.operationDeadlineStopRecorded = true }
        _ = transitionTransferRequest(
            state.handle.identifier,
            .stop(reason, at: time, cleanupTimeout: cleanupTimeout, operationDeadline: state.operationDeadline)
        )
        retireStoppedTransferTickets(in: state.window)
        scheduleReadTransferDrainTimer(state)
        signalReadTransfer(state)
    }

    private func scheduleReadTransferDrainTimer(_ state: SMBSessionReadTransfer) {
        guard state.window.isStopped, !state.window.wireDrained, let deadline = state.window.drainDeadline else { return }
        state.drainTimer?.cancel()
        let identity = UUID()
        state.drainTimerIdentity = identity
        let now = sessionTime.now()
        let duration = now < deadline ? now.duration(to: deadline) : .zero
        let sleeper = cleanupTimeoutSleeper
        let transferIdentifier = state.handle.identifier
        let executor = sessionExecutor
#if DEBUG
        let cancellationHook = readTransferDrainTimerCancellationHookForTesting
#endif
        state.drainTimer = Task.detached(executorPreference: executor) { [weak self] in
            do {
                try await sleeper(duration)
            } catch {
#if DEBUG
                await cancellationHook?(identity)
#endif
                return
            }
            executor.recordExecutionContextForTesting(.readTransferDrainTimerWake)
            await self?.readTransferDrainDeadlineDidFire(transferIdentifier, identity: identity)
        }
    }

    private func readTransferDrainDeadlineDidFire(_ identifier: UInt64, identity: UUID) {
        guard let state = readTransfers[identifier], state.drainTimerIdentity == identity else { return }
        state.drainTimer = nil
        state.drainTimerIdentity = nil
        let now = sessionTime.now()
        if state.window.drainDeadlineHasWon(at: now) {
            _ = transitionTransferRequest(
                identifier,
                .stop(
                    .sessionFailure(SMBTransportError.timedOut),
                    at: now,
                    cleanupTimeout: cleanupTimeout,
                    operationDeadline: state.operationDeadline
                )
            )
            signalReadTransfer(state)
            beginTransferDrainTerminalization(
                cause: "read_transfer_drain_timeout",
                error: SMBTransportError.timedOut
            )
        }
        signalReadTransfer(state)
    }

    private func discardCompletedReadTransferSlots(_ state: SMBSessionReadTransfer) {
        var changed = false
        for ticket in state.window.completedTickets {
            if case .bool(true) = transitionTransferRequest(
                state.handle.identifier,
                .discardCompleted(ticket, forStop: true)
            ) {
                changed = true
            }
        }
        if changed { signalReadTransfer(state) }
    }

    private func signalReadTransfer(_ state: SMBSessionReadTransfer) {
        state.revision &+= 1
        let waiters = state.eventWaiters
        state.eventWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func signalReadTransfersForCreditAvailability() {
        for state in readTransfers.values {
            state.creditRevision &+= 1
            signalReadTransfer(state)
        }
    }

    private func cancelReadTransferDrainTimer(_ state: SMBSessionReadTransfer) async {
        let timer = state.drainTimer
#if DEBUG
        let timerIdentity = state.drainTimerIdentity
#endif
        state.drainTimer = nil
        state.drainTimerIdentity = nil
#if DEBUG
        if let timerIdentity { readTransferDrainTimerWillJoinHookForTesting?(timerIdentity) }
#endif
        timer?.cancel()
        await timer?.value
    }

    func waitForReadTransfersStoppedForTesting() async {
        while let state = readTransfers.values.first(where: { !$0.window.isStopped }) {
            await waitForReadTransferEvent(state.handle, after: state.revision)
        }
    }

    func waitForWriteTransfersStoppedForTesting() async {
        while let state = writeTransfers.values.first(where: { !$0.window.isStopped }) {
            await waitForWriteTransferEvent(state.handle, after: state.revision)
        }
    }

    func readTransferCallbackLeaseCountsForTesting() -> (delivery: Int, retirement: Int) {
        readTransfers.values.reduce(into: (delivery: 0, retirement: 0)) { counts, state in
            let stateCounts = state.window.callbackLeaseCountsForTesting
            counts.delivery += stateCounts.delivery
            counts.retirement += stateCounts.retirement
        }
    }

    private func removeReadTransfer(_ state: SMBSessionReadTransfer) async {
        readTransfers.removeValue(forKey: state.handle.identifier)
        state.pendingReadDecodes.removeAll()
        let waiters = state.eventWaiters
        state.eventWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await cancelReadTransferDrainTimer(state)
    }

    private func completeWriteTransferRequest(
        _ ticket: SMBTransferTicket,
        frame: SMBReceivedFrame,
        status: UInt32,
        prevalidatedResult: SMBTransferFinalResult?
    ) {
        guard let state = writeTransfers[ticket.transferIdentifier],
              ticket.epoch == state.window.epoch else { return }
        let result = prevalidatedResult ?? decodeWriteTransferFinal(
            ticket,
            frame: frame,
            status: status
        )
        let completionTime = state.window.isStopped ? sessionTime.now() : nil
        guard case .bool(true) = transitionTransferRequest(
            ticket.transferIdentifier,
            .acceptFinal(ticket, result: result, at: completionTime)
        ) else { return }
        if case .failure(let error, _) = result {
            stopWriteTransfer(
                state,
                for: .offsetFailure(offset: ticket.offset, error: error),
                at: completionTime ?? sessionTime.now()
            )
        }
        if state.retireSuccessfulWritesInline {
            retireWritePrefixWithoutCallback(state)
        }
        signalWriteTransfer(state)
    }

    private func retireWritePrefixWithoutCallback(_ state: SMBSessionWriteTransfer) {
        while case .retirement(let retirement?) = transitionTransferRequest(
            state.handle.identifier,
            .beginDelivery
        ) {
            let advanceFrontier: Bool
            if case .success = retirement.result {
                advanceFrontier = true
            } else {
                advanceFrontier = false
            }
            _ = transitionTransferRequest(
                state.handle.identifier,
                .finishDelivery(
                    retirement.ticket,
                    advanceFrontier: advanceFrontier,
                    outcome: advanceFrontier ? .delivered : .discarded
                )
            )
            guard advanceFrontier else { break }
        }
    }

    private func decodeWriteTransferFinal(
        _ ticket: SMBTransferTicket,
        frame: SMBReceivedFrame,
        status: UInt32
    ) -> SMBTransferFinalResult {
        do {
            guard status == SMB2Status.success else {
                throw SMBErrorMapper.failure(status: status, operation: "WRITE")
            }
            let count = try SMB2Write.decodeResponseCount(frame.bytes)
            guard count == ticket.requestedLength else {
                throw SMBCodecError.invalidValue(
                    "short SMB write: expected \(ticket.requestedLength) bytes, got \(count)"
                )
            }
            return .success(payload: [])
        } catch {
            return .failure(error: error, isSessionFatal: false)
        }
    }

    private func stopWriteTransferForEarlyFinal(
        _ target: SMBPendingResponseCompletionTarget,
        frame: SMBReceivedFrame,
        status: UInt32,
        at acceptedAt: ContinuousClock.Instant
    ) -> SMBTransferFinalResult? {
        guard case .transfer(let ticket) = target,
              let state = writeTransfers[ticket.transferIdentifier],
              ticket.epoch == state.window.epoch else {
            return nil
        }
        let result = decodeWriteTransferFinal(ticket, frame: frame, status: status)
        if case .failure(let error, _) = result {
            stopWriteTransfer(
                state,
                for: .offsetFailure(offset: ticket.offset, error: error),
                at: acceptedAt
            )
        }
        return result
    }

    private func failTransferRequest(_ ticket: SMBTransferTicket, error: Error) {
        let callerState: SMBRequestCallerState
        if error is CancellationError {
            callerState = .cancelled
        } else if let transportError = error as? SMBTransportError, transportError == .timedOut {
            callerState = .timedOut
        } else {
            callerState = .transportError
        }
        _ = transitionTransferRequest(
            ticket.transferIdentifier,
            .callerTerminal(ticket, state: callerState, wire: nil)
        )
        if readTransfers[ticket.transferIdentifier] != nil {
            failReadTransferRequest(ticket, error: error)
            return
        }
        guard let state = writeTransfers[ticket.transferIdentifier],
              ticket.epoch == state.window.epoch else { return }
        let failureTime = sessionTime.now()
        _ = transitionTransferRequest(
            ticket.transferIdentifier,
            .acceptFinal(ticket, result: .failure(error: error, isSessionFatal: true), at: failureTime)
        )
        stopWriteTransfer(state, for: .sessionFailure(error), at: failureTime)
    }

    private func transferSendStarted(_ ticket: SMBTransferTicket) {
        if readTransfers[ticket.transferIdentifier] != nil {
            readTransferSendStarted(ticket)
        } else if let state = writeTransfers[ticket.transferIdentifier],
                  case .bool(true) = transitionTransferRequest(ticket.transferIdentifier, .sendStarted(ticket)),
                  state.window.isStopped {
            signalWriteTransfer(state)
        }
    }

    private func transferFullySent(
        _ ticket: SMBTransferTicket,
        responseDeadline: ContinuousClock.Instant?,
        at time: ContinuousClock.Instant?
    ) {
        if readTransfers[ticket.transferIdentifier] != nil {
            readTransferFullySent(ticket, responseDeadline: responseDeadline, at: time)
        } else if let state = writeTransfers[ticket.transferIdentifier],
                  case .bool(true) = transitionTransferRequest(
                    ticket.transferIdentifier,
                    .fullySent(ticket, responseDeadline: responseDeadline, at: time)
                  ) {
            if state.window.isStopped {
                scheduleWriteTransferDrainTimer(state)
                signalWriteTransfer(state)
            }
        }
    }

    private func transferSendOwnerFinished(_ ticket: SMBTransferTicket) {
        if readTransfers[ticket.transferIdentifier] != nil {
            readTransferSendOwnerFinished(ticket)
        } else if let state = writeTransfers[ticket.transferIdentifier] {
            let time = state.window.isStopped ? sessionTime.now() : nil
            if case .bool(true) = transitionTransferRequest(
                ticket.transferIdentifier,
                .sendOwnerReturned(ticket, at: time)
            ), state.window.isStopped {
                signalWriteTransfer(state)
            }
        }
    }

    private func nextWriteTransferRetirement(
        _ handle: SMBWriteTransferHandle
    ) -> SMBTransferRetirement? {
        guard let state = writeTransfers[handle.identifier] else { return nil }
        if state.window.selectedStopReason()?.outranksOffsetFailures == true {
            discardCompletedWriteTransferSlots(state)
            return nil
        }
        if case .retirement(let retirement) = transitionTransferRequest(handle.identifier, .beginDelivery) {
            return retirement
        }
        return nil
    }

    private func waitForWriteTransferEvent(
        _ handle: SMBWriteTransferHandle,
        after revision: UInt64,
        onParked: () -> Void = {}
    ) async {
        guard let state = writeTransfers[handle.identifier], state.revision == revision else { return }
        await withCheckedContinuation { continuation in
            guard let current = writeTransfers[handle.identifier], current.revision == revision else {
                continuation.resume()
                return
            }
            current.eventWaiters.append(continuation)
            onParked()
        }
    }

    private func stopWriteTransferForOwnerCancellation(
        _ state: SMBSessionWriteTransfer,
        at time: ContinuousClock.Instant
    ) {
        if let deadline = state.operationDeadline, time >= deadline {
            stopWriteTransfer(state, for: .operationDeadline, at: time)
        } else {
            stopWriteTransfer(state, for: .callerCancelled, at: time)
        }
    }

    private func stopWriteTransfer(
        _ state: SMBSessionWriteTransfer,
        for reason: SMBTransferStopReason,
        at time: ContinuousClock.Instant
    ) {
        if case .operationDeadline = reason { state.operationDeadlineStopRecorded = true }
        _ = transitionTransferRequest(
            state.handle.identifier,
            .stop(reason, at: time, cleanupTimeout: cleanupTimeout, operationDeadline: state.operationDeadline)
        )
        retireStoppedTransferTickets(in: state.window)
        scheduleWriteTransferDrainTimer(state)
        signalWriteTransfer(state)
    }

    private func scheduleWriteTransferDrainTimer(_ state: SMBSessionWriteTransfer) {
        guard state.window.isStopped, !state.window.wireDrained,
              let deadline = state.window.drainDeadline else { return }
        if state.drainTimer != nil,
           let scheduledDeadline = state.drainTimerDeadline,
           scheduledDeadline <= deadline {
            return
        }
        state.drainTimer?.cancel()
        let identity = UUID()
        state.drainTimerIdentity = identity
        state.drainTimerDeadline = deadline
        let now = sessionTime.now()
        let duration = now < deadline ? now.duration(to: deadline) : .zero
        let sleeper = cleanupTimeoutSleeper
        let transferIdentifier = state.handle.identifier
        let executor = sessionExecutor
        state.drainTimer = Task.detached(executorPreference: executor) { [weak self] in
            do {
                try await sleeper(duration)
            } catch {
                return
            }
            executor.recordExecutionContextForTesting(.writeTransferDrainTimerWake)
            await self?.writeTransferDrainDeadlineDidFire(transferIdentifier, identity: identity)
        }
        writeTransferDrainTimerScheduledHookForTesting?()
    }

    private func writeTransferDrainDeadlineDidFire(_ identifier: UInt64, identity: UUID) {
        guard let state = writeTransfers[identifier], state.drainTimerIdentity == identity else { return }
        state.drainTimer = nil
        state.drainTimerIdentity = nil
        state.drainTimerDeadline = nil
        let now = sessionTime.now()
        if state.window.drainDeadlineHasWon(at: now) {
            _ = transitionTransferRequest(
                identifier,
                .stop(
                    .sessionFailure(SMBTransportError.timedOut),
                    at: now,
                    cleanupTimeout: cleanupTimeout,
                    operationDeadline: state.operationDeadline
                )
            )
            signalWriteTransfer(state)
            beginTransferDrainTerminalization(
                cause: "write_transfer_drain_timeout",
                error: SMBTransportError.timedOut
            )
        }
        signalWriteTransfer(state)
    }

    /// Drain timer callbacks must not await the join they trigger. The transfer driver may
    /// still be suspended in a user callback, while this separate task joins the wire owners
    /// and reclaims the session's active request records.
    private func beginTransferDrainTerminalization(cause: String, error: Error) {
        terminateTransportWithoutJoin(cause: cause, diagnosticError: error, onFault: true)
        scheduleTerminalJoin(cause: cause, diagnosticError: error)
    }

    private func finishWriteTransferAfterDrain(_ handle: SMBWriteTransferHandle) async -> SMBWriteTransferDrainResult {
        guard let state = writeTransfers[handle.identifier] else { return .finished(nil) }
        guard state.window.wireDrained else { return .wait(revision: state.revision) }
        let drainedAt = sessionTime.now()
        if state.window.drainDeadlineHasWon(at: drainedAt) {
            _ = transitionTransferRequest(
                handle.identifier,
                .stop(
                    .sessionFailure(SMBTransportError.timedOut),
                    at: drainedAt,
                    cleanupTimeout: cleanupTimeout,
                    operationDeadline: state.operationDeadline
                )
            )
            await closeTransportAndWait(
                cause: "write_transfer_drain_timeout",
                diagnosticError: SMBTransportError.timedOut,
                onFault: true
            )
        }
        if state.window.terminallyClosed {
            _ = transitionTransferRequest(handle.identifier, .terminalJoin(at: sessionTime.now()))
        } else {
            discardCompletedWriteTransferSlots(state)
        }
        guard state.window.epochReady() else { return .wait(revision: state.revision) }
        let error: Error?
        if let selected = state.window.selectedError() {
            error = selected
        } else if state.window.terminallyClosed {
            error = wireFailure
        } else {
            error = nil
        }
        await removeWriteTransfer(state)
        return .finished(error)
    }

    private func discardCompletedWriteTransferSlots(_ state: SMBSessionWriteTransfer) {
        for ticket in state.window.completedTickets {
            _ = transitionTransferRequest(
                state.handle.identifier,
                .discardCompleted(ticket, forStop: true)
            )
        }
    }

    private func signalWriteTransfer(_ state: SMBSessionWriteTransfer) {
        state.revision &+= 1
        let waiters = state.eventWaiters
        state.eventWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func signalWriteTransfersForCreditAvailability() {
        for state in writeTransfers.values {
            state.creditRevision &+= 1
            signalWriteTransfer(state)
        }
    }

    private func cancelWriteTransferDrainTimer(_ state: SMBSessionWriteTransfer) async {
        let timer = state.drainTimer
        state.drainTimer = nil
        state.drainTimerIdentity = nil
        state.drainTimerDeadline = nil
        timer?.cancel()
        await timer?.value
    }

    private func removeWriteTransfer(_ state: SMBSessionWriteTransfer) async {
        writeTransfers.removeValue(forKey: state.handle.identifier)
        let waiters = state.eventWaiters
        state.eventWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await cancelWriteTransferDrainTimer(state)
    }

    private func markWriteTransfersSessionFailure(_ error: Error) {
        let now = sessionTime.now()
        for state in writeTransfers.values {
            if !state.window.isStopped {
                stopWriteTransfer(state, for: .sessionFailure(error), at: now)
            } else {
                _ = transitionTransferRequest(
                    state.handle.identifier,
                    .stop(
                        .sessionFailure(error),
                        at: now,
                        cleanupTimeout: cleanupTimeout,
                        operationDeadline: state.operationDeadline
                    )
                )
                retireStoppedTransferTickets(in: state.window)
                signalWriteTransfer(state)
            }
        }
    }

    private func markWriteTransfersTerminalClose(_ error: Error) {
        markWriteTransfersSessionFailure(error)
        for state in writeTransfers.values {
            _ = transitionTransferRequest(state.handle.identifier, .terminalClose)
            signalWriteTransfer(state)
        }
    }

    private func markWriteTransfersTerminalJoinComplete() {
        for state in writeTransfers.values {
            _ = transitionTransferRequest(
                state.handle.identifier,
                .terminalJoin(at: sessionTime.now())
            )
            signalWriteTransfer(state)
        }
    }

    private func markReadTransfersSessionFailure(_ error: Error) {
        let now = sessionTime.now()
        for state in readTransfers.values {
            if !state.window.isStopped {
                stopReadTransfer(state, for: .sessionFailure(error), at: now)
            } else {
                _ = transitionTransferRequest(
                    state.handle.identifier,
                    .stop(
                        .sessionFailure(error),
                        at: now,
                        cleanupTimeout: cleanupTimeout,
                        operationDeadline: state.operationDeadline
                    )
                )
                retireStoppedTransferTickets(in: state.window)
                signalReadTransfer(state)
            }
        }
    }

    private func markReadTransfersTerminalClose(_ error: Error) {
        markReadTransfersSessionFailure(error)
        for state in readTransfers.values {
            _ = transitionTransferRequest(state.handle.identifier, .terminalClose)
            signalReadTransfer(state)
        }
    }

    private func markReadTransfersTerminalJoinComplete() {
        for state in readTransfers.values {
            state.pendingReadDecodes.removeAll()
            _ = transitionTransferRequest(
                state.handle.identifier,
                .terminalJoin(at: sessionTime.now())
            )
            signalReadTransfer(state)
        }
    }
}

// streamRead と smbWriteTransfer (下) は、SMBSession の fileprivate な step の口
// (beginReadTransfer / stepReadTransfer / beginWriteTransfer / stepWriteTransfer など 11 個) を呼ぶ driver。
// fileprivate は「step の順番を守る driver だけが呼ぶ」を compiler に守らせるためのもので、
// 口は SMBSession の private な stored property に触るので SMBSession と同じファイルから動かせない。
// driver を別ファイルへ移すと 11 個を internal に上げることになるので、ここに置く (issue 119 Phase 2b で判断)。
// step の口を private な状態に触らない collaborator へ切り出せたら、driver ごと別ファイルへ移せる。
extension SMBClient {
    static func streamRead(
        session: SMBSession,
        treeId: UInt32,
        fileId: [UInt8],
        offset: UInt64,
        length: UInt64,
        progress: SMBReadStreamProgress,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil,
        allowsShortRead: Bool = false,
        onChunk delivery: SMBDelivery<[UInt8]>
    ) async throws {
        let onChunk = delivery.callable
        let transferProgress = SMBTransferProgressEmitter(totalBytes: length, onProgress: onProgress)
        progress.installTransferProgressEmitter(transferProgress)
        guard length > 0 else {
            return
        }
        let operationDeadline = SMBOperationDeadline.operationContext?.deadline
        let handle = try await session.beginReadTransfer(
            treeId: treeId,
            fileId: fileId,
            offset: offset,
            length: length,
            operationDeadline: operationDeadline
        )
        let perfStart = ContinuousClock.now
        let executionExecutor = session.sessionExecutor
        let readBody: @Sendable () async throws -> Void = {
            executionExecutor.recordExecutionContextForTesting(.readDriver)
            var recordedReadStep = false
            var finishing: SMBReadTransferDriverFinish?
            while true {
                let action = await session.stepReadTransfer(handle, finishing: finishing)
                if !recordedReadStep {
                    executionExecutor.recordExecutionContextForTesting(.readDriverAfterStep)
                    recordedReadStep = true
                }
                finishing = nil
                switch action {
                case .decode(let work):
                    let result: SMBTransferFinalResult
                    do {
                        let payload = try SMB2Read.decodeResponse(work.frame.bytes)
                        guard payload.count <= Int(work.ticket.requestedLength) else {
                            throw SMBCodecError.invalidValue("SMB read returned more data than requested")
                        }
                        result = .success(payload: payload)
                    } catch {
                        result = .failure(error: error, isSessionFatal: false)
                    }
                    if let decodeReturnGate = SMBDownloadTestSeams.beforeReadDecodeFinishForTesting?(work.ticket) {
                        await decodeReturnGate.value
                    }
                    finishing = .decodedRead(ticket: work.ticket, result: result)
                case .retirement(let retirement):
                    switch retirement.result {
                    case .pendingReadDecode:
                        throw SMBCodecError.invalidValue("READ payload reached retirement before decode")
                    case .failure:
                        finishing = .retirement(SMBReadTransferRetirementFinish(
                            ticket: retirement.ticket,
                            advanceFrontier: false,
                            callbackError: nil,
                            callerCancelled: false
                        ))
                    case .success(let data):
                        guard !data.isEmpty else {
                            finishing = .retirement(SMBReadTransferRetirementFinish(
                                ticket: retirement.ticket,
                                advanceFrontier: false,
                                callbackError: nil,
                                callerCancelled: false
                            ))
                            continue
                        }
                        guard !Task.isCancelled else {
                            finishing = .retirement(SMBReadTransferRetirementFinish(
                                ticket: retirement.ticket,
                                advanceFrontier: false,
                                callbackError: nil,
                                callerCancelled: true
                            ))
                            continue
                        }
                        progress.markYielding()
                        do {
                            if delivery.isCallerClosure {
                                try await session.invokeAsyncUserCallback(label: "read.onChunk") {
                                    try await onChunk(data)
                                }
                            } else {
                                try await onChunk(data)
                            }
                            guard !Task.isCancelled else {
                                finishing = .retirement(SMBReadTransferRetirementFinish(
                                    ticket: retirement.ticket,
                                    advanceFrontier: false,
                                    callbackError: nil,
                                    callerCancelled: true
                                ))
                                continue
                            }
                            progress.recordReceived(byteCount: data.count)
                            transferProgress.emit(bytesTransferred: progress.received)
                            SMBDownloadTestSeams.afterStreamProgressEmittedForTesting?(progress.received)
                            finishing = .retirement(SMBReadTransferRetirementFinish(
                                ticket: retirement.ticket,
                                advanceFrontier: true,
                                callbackError: nil,
                                callerCancelled: false
                            ))
                        } catch {
                            finishing = .retirement(SMBReadTransferRetirementFinish(
                                ticket: retirement.ticket,
                                advanceFrontier: false,
                                callbackError: Task.isCancelled ? nil : error,
                                callerCancelled: Task.isCancelled
                            ))
                        }
                    }
                case .complete:
                    return
                case .failed(let error):
                    throw error
                }
            }
        }

        var readError: Error?
        do {
            try await withTaskCancellationHandler {
                try await withTaskExecutorPreference(session.sessionExecutor) {
                    try await readBody()
                }
            } onCancel: {
                executionExecutor.recordExecutionContextForTesting(.readCancellationRequested)
                Task(executorPreference: executionExecutor) {
                    executionExecutor.recordExecutionContextForTesting(.readCancellationTask)
                    await session.stopReadTransferForCancellation(handle)
                    executionExecutor.recordExecutionContextForTesting(.readCancellationApplied)
                }
            }
        } catch {
            readError = error
        }
        let received = progress.received
        if let readError {
            if let shortRead = readError as? SMBReadTransferShortRead {
                if !allowsShortRead {
                    throw shortRead.codecError
                }
            } else {
                throw readError
            }
        }
        // The pipelined driver logs only this per-stream line. The old per-READ
        // "read req= got= credits=" line is gone; per-request timing is still in the
        // "[wire] pending/sent" lines (message_id + ts_ns). Re-add per-READ lengths in
        // the driver only if a regression needs them (issue 102 M2b review P3).
        if SMBPerfLog.isEnabled {
            let elapsed = ContinuousClock.now - perfStart
            let seconds = Double(elapsed.components.seconds)
                + Double(elapsed.components.attoseconds) / 1e18
            let throughput = seconds > 0 ? Double(received) / seconds / 1e6 : 0
            SMBPerfLog.line(
                "stream total=\(received) elapsed=\(SMBPerfLog.milliseconds(elapsed))ms throughput=\(String(format: "%.2f", throughput))MB/s chunks=\(progress.chunks)"
            )
        }
        if received != length && !allowsShortRead {
            throw SMBCodecError.invalidValue("short SMB read: expected \(length) bytes, got \(received)")
        }
    }
}

private final class SMBWriteTransferSourceBox: Sendable {
    let nextChunk: @Sendable (Int) async throws -> [UInt8]
    let usesCreditAwareHint: Bool
    let isUserSupplier: Bool
    let initialData: [UInt8]?

    init(
        usesCreditAwareHint: Bool = true,
        isUserSupplier: Bool = true,
        initialData: [UInt8]? = nil,
        nextChunk: @escaping @Sendable (Int) async throws -> [UInt8]
    ) {
        self.usesCreditAwareHint = usesCreditAwareHint
        self.isUserSupplier = isUserSupplier
        self.initialData = initialData
        self.nextChunk = nextChunk
    }
}

private func smbWriteTransfer(
    session: SMBSession,
    treeId: UInt32,
    fileId: [UInt8],
    offset: UInt64,
    source: SMBWriteTransferSourceBox,
    onSupplied: SMBWriteTransferProgressDelivery? = nil,
    onAcknowledged: SMBWriteTransferProgressDelivery? = nil
) async throws {
    let operationDeadline = SMBOperationDeadline.operationContext?.deadline
    let handle = try await session.beginWriteTransfer(
        treeId: treeId,
        fileId: fileId,
        offset: offset,
        operationDeadline: operationDeadline,
        retireSuccessfulWritesInline: onAcknowledged == nil
    )
    let executionExecutor = session.sessionExecutor
    let writeBody: @Sendable () async throws -> Void = {
        executionExecutor.recordExecutionContextForTesting(.writeDriver)
        var recordedWriteStep = false
        var buffer: [UInt8] = []
        var cursor = 0
        if let initialData = source.initialData {
            buffer = initialData
        }
        var suppliedOffset = offset
        var acknowledgedBytes: UInt64 = 0
        var finishing: SMBWriteTransferDriverFinish?
        while true {
            let action = await session.stepWriteTransfer(
                handle,
                sourceBuffer: cursor < buffer.count ? buffer : nil,
                sourceCursor: cursor,
                sourceNeedsCreditHint: source.usesCreditAwareHint,
                finishing: finishing
            )
            if !recordedWriteStep {
                executionExecutor.recordExecutionContextForTesting(.writeDriverAfterStep)
                recordedWriteStep = true
            }
            finishing = nil
            switch action {
            case .preparation(let preparation):
                if cursor < buffer.count {
                    let length = min(
                        buffer.count - cursor,
                        Int(preparation.candidateLength)
                    )
                    finishing = .suppliedChunk(
                        slotIndex: preparation.slotIndex,
                        offset: preparation.offset,
                        maximumLength: length
                    )
                    continue
                }
                guard let supplierLength = preparation.supplierLength else {
                    finishing = .sourceFailure(
                        slotIndex: preparation.slotIndex,
                        offset: preparation.offset,
                        error: SMBCodecError.invalidValue("WRITE supplier length was not prepared")
                    )
                    continue
                }
                do {
                    let supplied: [UInt8]
                    if source.isUserSupplier {
                        supplied = try await session.invokeAsyncUserCallback(label: "write.supplier") {
                            try await source.nextChunk(supplierLength)
                        }
                    } else {
                        supplied = try await source.nextChunk(supplierLength)
                    }
                    guard !supplied.isEmpty else {
                        finishing = .sourceEOF(slotIndex: preparation.slotIndex)
                        continue
                    }
                    let nextOffset = preparation.offset.addingReportingOverflow(UInt64(supplied.count))
                    guard !nextOffset.overflow else {
                        finishing = .sourceFailure(
                            slotIndex: preparation.slotIndex,
                            offset: preparation.offset,
                            error: SMBCodecError.invalidValue("SMB write offset overflow")
                        )
                        continue
                    }
                    suppliedOffset = nextOffset.partialValue
                    let callbackOffset = suppliedOffset
                    switch onSupplied {
                    case .callback(let callback):
                        await session.invokeSyncUserCallback(label: "write.onProgress") {
                            callback(callbackOffset)
                        }
                    case .transferEmitter(let emitter):
                        emitter.emit(bytesTransferred: callbackOffset)
                    case nil:
                        break
                    }
                    buffer = supplied
                    cursor = 0
                    let length = min(buffer.count, Int(preparation.candidateLength))
                    finishing = .suppliedChunk(
                        slotIndex: preparation.slotIndex,
                        offset: preparation.offset,
                        maximumLength: length
                    )
                } catch {
                    finishing = .sourceFailure(
                        slotIndex: preparation.slotIndex,
                        offset: preparation.offset,
                        error: error
                    )
                }
            case .committed(let length):
                cursor += Int(length)
            case .retirement(let retirement):
                switch retirement.result {
                case .success:
                    acknowledgedBytes += UInt64(retirement.ticket.requestedLength)
                    let callbackAcknowledgedBytes = acknowledgedBytes
                    switch onAcknowledged {
                    case .callback(let callback):
                        await session.invokeSyncUserCallback(label: "write.onProgress") {
                            callback(callbackAcknowledgedBytes)
                        }
                    case .transferEmitter(let emitter):
                        emitter.emit(bytesTransferred: callbackAcknowledgedBytes)
                    case nil:
                        break
                    }
                    finishing = .retired(ticket: retirement.ticket, advanceFrontier: true)
                case .failure:
                    finishing = .retired(ticket: retirement.ticket, advanceFrontier: false)
                case .pendingReadDecode:
                    finishing = .protocolFailure(
                        ticket: retirement.ticket,
                        error: SMBCodecError.invalidValue("WRITE response reached retirement before decode")
                    )
                }
            case .complete:
                return
            case .failed(let error):
                throw error
            }
        }
    }

    try await withTaskCancellationHandler {
        try await withTaskExecutorPreference(session.sessionExecutor) {
            try await writeBody()
        }
    } onCancel: {
        Task(executorPreference: executionExecutor) {
            executionExecutor.recordExecutionContextForTesting(.writeCancellationTask)
            await session.stopWriteTransferForCancellation(handle)
        }
    }
}
