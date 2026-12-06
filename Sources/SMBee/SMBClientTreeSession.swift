public actor SMBClientTreeSession {
    private let session: SMBSession
    private let treeId: UInt32
    private let treeIdentity: SMBTreeIdentity?
    private let facadeOwner: SMBFacadeOwner
    private var isClosed = false
    private var cleanupIntent: SMBTreeCleanupIntent?
    private var closeOutcome: SMBOperationCloseOutcome?

    init(
        session: SMBSession,
        treeId: UInt32,
        treeIdentity: SMBTreeIdentity? = nil,
        facadeOwner: SMBFacadeOwner = SMBFacadeOwnerAllocator.make()
    ) {
        self.session = session
        self.treeId = treeId
        self.treeIdentity = treeIdentity
        self.facadeOwner = facadeOwner
    }

    /// The outcome is dropped here and in `closeIfMatching`: every SMBClientTreeSession comes from `withTree`, which joins
    /// the same cleanup on each of its exits and reports a failure (`warnTreeCleanupFailure`). Reporting here too would
    /// report it twice.
    public func close() async {
        _ = await closeReporting()
    }

    func closeForTesting(onEvent: @escaping @Sendable (SMBClientCloseEvent) -> Void) async {
        _ = await closeReporting(onEvent: onEvent)
    }

    func closeIfMatching(session expectedSession: SMBSession, treeId expectedTreeId: UInt32) async {
        guard session === expectedSession, treeId == expectedTreeId else { return }
        _ = await closeReporting()
    }

    func prepareCloseIntentIfMatching(session expectedSession: SMBSession, treeId expectedTreeId: UInt32) async {
        guard session === expectedSession, treeId == expectedTreeId else { return }
        isClosed = true
        if cleanupIntent != nil { return }
        let resolvedIdentity: SMBTreeIdentity?
        if let treeIdentity { resolvedIdentity = treeIdentity } else { resolvedIdentity = await session.ensureTreeIdentity(treeId: treeId) }
        guard let resolvedIdentity else { return }
        await session.registerFacade(owner: facadeOwner)
        cleanupIntent = await session.prepareTreeCleanupIntent(
            resolvedIdentity,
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
        let resolvedIdentity: SMBTreeIdentity?
        if let treeIdentity { resolvedIdentity = treeIdentity } else { resolvedIdentity = await session.ensureTreeIdentity(treeId: treeId) }
        guard let resolvedIdentity else {
            onEvent?(.returnedWithoutJoining)
            return .notAttempted("TREE_DISCONNECT could not register cleanup intent")
        }
        await session.registerFacade(owner: facadeOwner)
        let intent: SMBTreeCleanupIntent
        if let cleanupIntent {
            intent = cleanupIntent
        } else if let prepared = await session.prepareTreeCleanupIntent(
            resolvedIdentity,
            facadeOwner: facadeOwner
        ) {
            intent = prepared
        } else {
            onEvent?(.returnedWithoutJoining)
            await session.retireFacade(owner: facadeOwner)
            return .notAttempted("TREE_DISCONNECT could not register cleanup intent")
        }
        cleanupIntent = intent
        let wireSession = session
        let willJoinExistingCleanup = joinEvenInsideLease || !SMBOperationTaskContext.hasActiveLease()
        if wasClosed && willJoinExistingCleanup {
            onEvent?(.joinedExistingCleanup)
        }
        let disposition = await session.closeFacade(
            owner: facadeOwner,
            joinEvenInsideLease: joinEvenInsideLease
        ) {
            await wireSession.performTreeCleanup(intent, identity: resolvedIdentity)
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
            let fileId = try await session.create(treeId: treeId, path: path, directory: true)
            do {
                try await session.queryDirectory(treeId: treeId, fileId: fileId, onEntry: onEntry)
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
            } catch {
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                throw error
            }
        }
    }

    public func stat(path: String) async throws -> SMBFileStat {
        try await withOperationLease(operation: "QUERY_INFO") {
            let fileId = try await session.createForMetadata(treeId: treeId, path: path)
            do {
                let stat = try await session.queryInfo(treeId: treeId, fileId: fileId)
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                return stat
            } catch {
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                throw error
            }
        }
    }

    public func readlink(path: String) async throws -> SMBReparsePoint {
        try await withOperationLease(operation: "READLINK") {
            let fileId = try await session.create(treeId: treeId, request: .reparsePoint(path: path))
            do {
                let reparsePoint = try await session.reparsePoint(treeId: treeId, fileId: fileId)
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                return reparsePoint
            } catch {
                await session.bestEffortClose(treeId: treeId, fileId: fileId)
                throw error
            }
        }
    }

    /// Enumerate server shares through the SRVSVC named pipe on this tree.
    /// This is intended for an IPC$ tree returned by `SMBClientSession.withTree`.
    public func listShares() async throws -> [SMBShareInfo] {
        try await withOperationLease(operation: "LIST_SHARES") {
            try await session.listShares(treeId: treeId)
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
        let identity: SMBTreeIdentity?
        if let treeIdentity { identity = treeIdentity } else { identity = await session.ensureTreeIdentity(treeId: treeId) }
        await session.registerFacade(owner: facadeOwner)
        guard let lease = await session.acquireOperationLease(owner: facadeOwner, tree: identity) else {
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
