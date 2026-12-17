/// A second share connected on an ``SMBClientSession``, from ``SMBClientSession/withTree(share:operation:)``.
public actor SMBClientTreeSession {
    private let session: SMBSession
    private let treeId: UInt32
    private let treeIdentity: SMBTreeIdentity
    let facadeOwner: SMBFacadeOwner
    private var isClosed = false
    private var cleanupIntent: SMBTreeCleanupIntent?
    private var closeOutcome: SMBOperationCloseOutcome?

    /// Registers the tree's facade once (issue 152): a retired facade must not come back, so nothing here registers it
    /// again.
    static func make(
        session: SMBSession,
        treeId: UInt32,
        treeIdentity: SMBTreeIdentity,
        parent: SMBFacadeOwner? = nil
    ) async -> SMBClientTreeSession {
        let owner = SMBFacadeOwnerAllocator.make()
        await session.registerFacade(owner: owner, parent: parent)
        return SMBClientTreeSession(session: session, treeId: treeId, treeIdentity: treeIdentity, facadeOwner: owner)
    }

    private init(session: SMBSession, treeId: UInt32, treeIdentity: SMBTreeIdentity, facadeOwner: SMBFacadeOwner) {
        self.session = session
        self.treeId = treeId
        self.treeIdentity = treeIdentity
        self.facadeOwner = facadeOwner
    }

    /// The outcome is dropped here and in `closeForParentClose`: every SMBClientTreeSession comes from `withTree`, which joins
    /// the same cleanup on each of its exits and reports a failure (`warnTreeCleanupFailure`). Reporting here too would
    /// report it twice.
    public func close() async {
        _ = await closeReporting()
    }

    func closeForTesting(onEvent: @escaping @Sendable (SMBClientCloseEvent) -> Void) async {
        _ = await closeReporting(onEvent: onEvent)
    }

    func closeForParentClose() async {
        _ = await closeReporting()
    }

    func prepareCloseIntentForParentClose() async {
        isClosed = true
        if cleanupIntent != nil { return }
        cleanupIntent = await session.prepareTreeCleanupIntent(
            treeIdentity,
            facadeOwner: facadeOwner
        )
    }

    func closeReporting() async -> SMBOperationCloseOutcome {
        await closeReporting(onEvent: nil, joinEvenInsideLease: false)
    }

    func closeReporting(joinEvenInsideLease: Bool) async -> SMBOperationCloseOutcome {
        await closeReporting(onEvent: nil, joinEvenInsideLease: joinEvenInsideLease)
    }

    private func closeReporting(
        onEvent: (@Sendable (SMBClientCloseEvent) -> Void)?,
        joinEvenInsideLease: Bool = false
    ) async -> SMBOperationCloseOutcome {
        if let closeOutcome {
            onEvent?(.joinedExistingCleanup)
            return closeOutcome
        }
        let wasClosed = isClosed
        isClosed = true
        let intent: SMBTreeCleanupIntent
        if let cleanupIntent {
            intent = cleanupIntent
        } else if let prepared = await session.prepareTreeCleanupIntent(
            treeIdentity,
            facadeOwner: facadeOwner
        ) {
            intent = prepared
        } else {
            onEvent?(.returnedWithoutJoining)
            await session.retireFacade(owner: facadeOwner)
            return .notAttempted("TREE_DISCONNECT was not sent: the connection is gone or the share is already being disconnected")
        }
        cleanupIntent = intent
        let wireSession = session
        let identity = treeIdentity
        let willJoinExistingCleanup = joinEvenInsideLease || !SMBOperationTaskContext.hasActiveLease()
        if wasClosed && willJoinExistingCleanup {
            onEvent?(.joinedExistingCleanup)
        }
        let disposition = await session.closeFacade(
            owner: facadeOwner,
            joinEvenInsideLease: joinEvenInsideLease
        ) {
            await wireSession.performTreeCleanup(intent, identity: identity)
        }
        switch disposition {
        case .startedOnly:
            if !(wasClosed && willJoinExistingCleanup) { onEvent?(.returnedWithoutJoining) }
            return .startedOnly
        case .joined(let outcome):
            closeOutcome = outcome
            await session.retireFacade(owner: facadeOwner)
            return outcome
        }
    }

    public func list(path: String = "") async throws -> [SMBDirectoryEntry] {
        try await withOperationLease(operation: "LIST") {
            let collector = SMBDirectoryEntryCollector()
            try await withDirectoryStream(path: path) { entry in
                collector.append(entry)
            }
            return collector.entries
        }
    }

    /// - Parameter onEntry: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public func withDirectoryStream(
        path: String = "",
        onEntry: @escaping @Sendable (SMBDirectoryEntry) async throws -> Void
    ) async throws {
        try await withOperationLease(operation: "QUERY_DIRECTORY") {
            try await session.enumerateDirectory(treeId: treeId, path: path, onUndecodableNames: SMBUndecodableNames.leaveOut, onEntry: .callerUnclassified(onEntry))
        }
    }

    public func stat(path: String) async throws -> SMBFileStat {
        try await withOperationLease(operation: "QUERY_INFO") {
            try await session.stat(treeId: treeId, path: path)
        }
    }

    public func readlink(path: String) async throws -> SMBReparsePoint {
        try await withOperationLease(operation: "READLINK") {
            try await session.readlink(treeId: treeId, path: path)
        }
    }

    /// Enumerate server shares through the SRVSVC named pipe on this tree.
    /// This is intended for an IPC$ tree returned by `SMBClientSession.withTree`.
    public func listShares() async throws -> [SMBShareInfo] {
        try await withOperationLease(operation: "LIST_SHARES") {
            try await session.listShares(treeId: treeId)
        }
    }

    /// Resolve SIDs to account names through the `lsarpc` named pipe on this tree (MS-LSAT). Positional result; unmapped
    /// SIDs are nil. This is intended for an IPC$ tree returned by `SMBClientSession.withTree`.
    public func lookupSIDs(sids: [String]) async throws -> [SMBResolvedSIDName?] {
        try await withOperationLease(operation: "LOOKUP_SIDS") {
            try await session.lookupSIDs(treeId: treeId, sids: sids)
        }
    }

    public func dfsReferral(path: String) async throws -> SMBDfsReferralResult {
        try await withOperationLease(operation: "DFS_REFERRAL") {
            try await session.dfsReferral(treeId: treeId, path: path)
        }
    }

    private func withOperationLease<T: Sendable>(
        operation: String,
        body: @Sendable () async throws -> T
    ) async throws -> T {
        if isClosed { throw SMBError.treeUnavailable(treeId: treeId, operation: operation) }
        guard let lease = await session.acquireOperationLease(owner: facadeOwner, tree: treeIdentity) else {
            throw SMBError.treeUnavailable(treeId: treeId, operation: operation)
        }
        do {
            let value = try await SMBOperationTaskContext.withLease(lease, operation: body)
            await session.releaseOperationLease(lease)
            return value
        } catch {
            await session.releaseOperationLease(lease)
            throw error
        }
    }
}

/// A READ transfer stopped at EOF / a short read before `expected` bytes. Internal: streamRead
/// converts it to the public `SMBCodecError` unless its caller (readAll) reports short reads itself.
struct SMBReadTransferShortRead: Error {
    let expected: UInt64
    let received: UInt64

    var codecError: SMBCodecError {
        .invalidValue("short SMB read: expected \(expected) bytes, got \(received)")
    }
}
