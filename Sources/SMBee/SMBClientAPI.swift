import Foundation

/// When the destination already exists, download and upload write over it unless `overwrite: false` is passed, while copy
/// and rename fail unless asked to replace it: see ``SMBee`` ("Existing destinations").
public enum SMBClient {
    private static let dfsReferralCache = SMBDfsReferralCache()

    static func dfsShare(from path: String) throws -> String {
        let unc = try SMBDfsUNCPath(path, form: "DFS referral path must be in \\\\server\\share[\\path] form")
        return try SMBShareName(unc.share).rawValue
    }

    static func dfsPathSuffix(_ path: String, consumedUTF16Bytes: Int) throws -> String {
        guard consumedUTF16Bytes >= 0, consumedUTF16Bytes.isMultiple(of: 2) else {
            throw SMBCodecError.invalidValue("DFS PathConsumed must be an even UTF-16 byte count")
        }
        let units = Array(path.utf16)
        // Samba reports PathConsumed from the first server-name character and
        // excludes one of the two UNC leading separators. Restore that UTF-16
        // code unit before slicing the caller's canonical UNC string.
        let uncAdjustment = SMBPathSeparator.hasLeadingSeparators(path, kind: .smb, count: 2) ? 1 : 0
        let consumedUnits = consumedUTF16Bytes / 2 + uncAdjustment
        guard consumedUnits <= units.count else {
            throw SMBCodecError.invalidValue("DFS PathConsumed exceeds referral path length")
        }
        return String(decoding: units.dropFirst(consumedUnits), as: UTF16.self)
    }

    private static func resolveDFSPath(
        host: String,
        port: UInt16,
        credential: SMBCredential,
        path: String,
        timeout: Duration?,
        requestTimeout: Duration?,
        securityPolicy: SMBSecurityPolicy,
        makeTransport: (@Sendable () -> SMBTransport)?,
        maxHops: Int,
        warningHandler: SMBWarningHandler?
    ) async throws -> SMBDfsResolvedPath {
        let resolver = SMBDfsResolver(
            cache: dfsReferralCache,
            cacheKey: { hop in
                SMBDfsReferralCache.Key(
                    host: hop.server, port: port, path: hop.path, credential: credential, securityPolicy: securityPolicy
                )
            },
            fetchReferral: { hop in
                try await dfsReferral(
                    host: hop.server, port: port, credential: credential, path: hop.path,
                    timeout: timeout, requestTimeout: requestTimeout,
                    securityPolicy: securityPolicy, makeTransport: makeTransport,
                    warningHandler: warningHandler
                )
            },
            warningHandler: warningHandler
        )
        return try await resolver.resolve(host: host, path: path, maxHops: maxHops)
    }

    static func resolvedTransportFactory(
        _ makeTransport: (@Sendable () -> SMBTransport)?,
        timeout: Duration?
    ) -> @Sendable () -> SMBTransport {
        makeTransport ?? { makeDefaultTransport(timeout: timeout) }
    }

    /// The transport used when the caller passes no `makeTransport`. Every default makes its transport here, so a change
    /// of transport (or of how tests replace it) is made once.
    @usableFromInline
    static func makeDefaultTransport(timeout: Duration? = nil) -> SMBTransport {
        SMBTransportTestOverride.factory?() ?? POSIXSocketTransport(timeout: timeout)
    }

    private static func withSession<T>(
        host: String,
        port: UInt16,
        share: String,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        retry: SMBOneShotRetry,
        operationName: String,
        operation: (SMBSession, UInt32) async throws -> T
    ) async throws -> T {
        let makeTransport = resolvedTransportFactory(makeTransport, timeout: timeout)
        var retryConnectionLoss = retry.reconnectsAfterConnectionLoss
        while true {
            let transport = makeTransport()
            let session = makeOneShotSession(host: host, port: port, credential: credential, transport: transport)
            do {
                try await session.connect()
                let treeId = try await session.treeConnect(share: share)
                let result = try await operation(session, treeId)
                // Graceful teardown on success (best-effort TREE_DISCONNECT → LOGOFF → TCP close),
                // matching the persistent SMBClientSession.close() path. Error paths
                // below close the already-suspect session and retain the failure as a diagnostic.
                await session.disconnect(treeId: treeId)
                return result
            } catch {
                await session.closeTransportAndWait(cause: "with_session_failure", diagnosticError: error)
                if let callerError = SMBCallerCallbackError.callerError(in: error) {
                    throw callerError
                }
                guard error.isSMBConnectionLoss else {
                    throw error
                }
                let retrying = retryConnectionLoss && !retry.hasDeliveredData
                // The cause, which the retry absorbs or `connectionLost` drops (issue 191).
                await session.warnUnlessWireEndReported(
                    .oneShotConnectionLost, "operation=\(operationName) retry=\(retrying)", error: error
                )
                guard retrying else {
                    throw SMBError.connectionLost(operation: operationName)
                }
                retryConnectionLoss = false
            }
        }
    }

    // A server that stops answering, or a half-dead TCP connection without RST (typical after the client wakes from
    // sleep), is a production failure mode: with no limit the caller hangs without an error, so no retry above it fires
    // either (a consumer saw a first READ wait forever after about 12.5 hours of sleep). The limit is on unless the
    // caller opts out, because an opt-in limit is missed by every caller that forgets it (issue 010). On expiry the
    // session closes its transport, so the command sequence window is not left with a hole.
    /// The response limit for each request when `requestTimeout` is not passed: 60 seconds, long enough for one READ or
    /// WRITE response of several MiB on a slow link.
    ///
    /// When a request exceeds it, the session closes its connection and the call fails with a timeout. Pass
    /// `requestTimeout: nil` to turn it off. Long-polling requests (change notifications and blocking locks) are not
    /// limited by it. The named-pipe RPCs of `listShares` and `lookupSIDs` are. One-shot calls that take no limit of
    /// their own (`stat`, `list`, `listShares` and others) use this value.
    public static let defaultRequestTimeout: Duration = .seconds(60)

    /// - Parameters:
    ///   - timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall
    ///     operation deadline. On the default POSIX transport, it also applies to long-poll
    ///     CHANGE_NOTIFY receives on the returned session. See <doc:SessionsAndTrees>.
    ///   - requestTimeout: Per-request response timeout that starts only after the complete SMB
    ///     request is sent. This is independent of the socket-level `timeout`. Defaults to
    ///     `defaultRequestTimeout`; pass `nil` explicitly to keep response waits unbounded.
    ///   - securityPolicy: Requirements the connection must meet, such as encryption. Reconnects of the
    ///     returned session are held to it. The default accepts what the server negotiates.
    ///   - warningHandler: Receives the failures that the session absorbs (``SMBWarning``). When omitted, the session takes
    ///     the handler of an enclosing ``SMBClient/withWarningHandler(_:isolation:operation:)`` and, without one, reports
    ///     nothing. The session keeps it for its lifetime, reconnects included.
    public static func connect(
        host: String,
        port: UInt16 = 445,
        share: String,
        credential: SMBCredential,
        timeout: Duration? = nil,
        requestTimeout: Duration? = SMBClient.defaultRequestTimeout,
        securityPolicy: SMBSecurityPolicy = SMBSecurityPolicy(),
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        warningHandler: SMBWarningHandler? = nil
    ) async throws -> SMBClientSession {
        try await connect(
            host: host,
            port: port,
            share: share,
            credentialProvider: { credential },
            timeout: timeout,
            requestTimeout: requestTimeout,
            securityPolicy: securityPolicy,
            makeTransport: makeTransport,
            warningHandler: warningHandler
        )
    }

    /// - Parameters:
    ///   - timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall
    ///     operation deadline. On the default POSIX transport, it also applies to long-poll
    ///     CHANGE_NOTIFY receives on the returned session. See <doc:SessionsAndTrees>.
    ///   - requestTimeout: Per-request response timeout that starts only after the complete SMB
    ///     request is sent. This is independent of the socket-level `timeout`. Defaults to
    ///     `defaultRequestTimeout`; pass `nil` explicitly to keep response waits unbounded.
    ///   - securityPolicy: Requirements the connection must meet, such as encryption. Reconnects of the
    ///     returned session are held to it. The default accepts what the server negotiates.
    ///   - warningHandler: Receives the failures that the session absorbs (``SMBWarning``). When omitted, the session takes
    ///     the handler of an enclosing ``SMBClient/withWarningHandler(_:isolation:operation:)`` and, without one, reports
    ///     nothing. The session keeps it for its lifetime, reconnects included.
    public static func connect(
        host: String,
        port: UInt16 = 445,
        share: String,
        credentialProvider: @escaping SMBCredentialProvider,
        timeout: Duration? = nil,
        requestTimeout: Duration? = SMBClient.defaultRequestTimeout,
        securityPolicy: SMBSecurityPolicy = SMBSecurityPolicy(),
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        warningHandler: SMBWarningHandler? = nil
    ) async throws -> SMBClientSession {
        try await connectSession(
            host: host,
            port: port,
            share: share,
            credentialProvider: credentialProvider,
            timeout: timeout,
            requestTimeout: requestTimeout,
            securityPolicy: securityPolicy,
            makeTransport: makeTransport,
            requestTimeoutSleeper: { try await Task.sleep(for: $0) },
            warningHandler: resolvedWarningHandler(warningHandler)
        )
    }

    private static func connectSession(
        host: String,
        port: UInt16,
        share: String,
        credentialProvider: @escaping SMBCredentialProvider,
        timeout: Duration?,
        requestTimeout: Duration?,
        securityPolicy: SMBSecurityPolicy,
        makeTransport: (@Sendable () -> SMBTransport)?,
        requestTimeoutSleeper: @escaping @Sendable (Duration) async throws -> Void,
        warningHandler: SMBWarningHandler?
    ) async throws -> SMBClientSession {
        let makeTransport = resolvedTransportFactory(makeTransport, timeout: timeout)
        let credential = try await credentialProvider()
        let session = makeSession(
            host: host,
            port: port,
            credential: credential,
            transport: makeTransport(),
            securityPolicy: securityPolicy,
            requestTimeout: requestTimeout,
            sessionTime: .production(),
            requestTimeoutSleeper: requestTimeoutSleeper,
            debugLogger: .environment,
            warningHandler: warningHandler
        )
        do {
            try await session.connect()
            let treeId = try await session.treeConnect(share: share)
            let reconnectInfo = SMBClientSession.ReconnectInfo(
                host: host,
                port: port,
                share: share,
                credentialProvider: credentialProvider,
                makeTransport: makeTransport,
                requestTimeout: requestTimeout,
                requestTimeoutSleeper: requestTimeoutSleeper,
                securityPolicy: securityPolicy,
                warningHandler: warningHandler
            )
            return SMBClientSession(session: session, treeId: treeId, reconnectInfo: reconnectInfo)
        } catch {
            await session.closeTransportAndWait(cause: "connect_failure", diagnosticError: error)
            throw error
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func listShares(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> [SMBShareInfo] {
        try await withSession(
            host: host,
            port: port,
            share: "IPC$",
            credential: credential,
            timeout: timeout,
            makeTransport: makeTransport,
            retry: .never,
            operationName: "LIST_SHARES"
        ) { session, treeId in
            try await session.listShares(treeId: treeId)
        }
    }

    public static func listShares(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws -> [SMBShareInfo] {
        try await listShares(
            host: host,
            port: port,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// Resolve SIDs to account names over `IPC$` + `lsarpc` (MS-LSAT). Positional result;
    /// unmapped SIDs are nil.
    public static func lookupSIDs(
        host: String,
        port: UInt16 = 445,
        sids: [String],
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> [SMBResolvedSIDName?] {
        guard !sids.isEmpty else { return [] }
        return try await withSession(
            host: host,
            port: port,
            share: "IPC$",
            credential: credential,
            timeout: timeout,
            makeTransport: makeTransport,
            retry: .never,
            operationName: "LOOKUP_SIDS"
        ) { session, treeId in
            try await session.lookupSIDs(treeId: treeId, sids: sids)
        }
    }

    /// Empty `sids` return without asking the provider, as the `credential:` form returns without connecting.
    public static func lookupSIDs(
        host: String,
        port: UInt16 = 445,
        sids: [String],
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws -> [SMBResolvedSIDName?] {
        guard !sids.isEmpty else { return [] }
        return try await lookupSIDs(
            host: host,
            port: port,
            sids: sids,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// Send an authenticated SMB2 ECHO on a connected tree and return when the server replies.
    ///
    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func echo(
        host: String,
        port: UInt16 = 445,
        share: String,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws {
        try await withSession(
            host: host,
            port: port,
            share: share,
            credential: credential,
            timeout: timeout,
            makeTransport: makeTransport,
            retry: .onConnectionLoss,
            operationName: "ECHO"
        ) { session, _ in
            try await session.echo()
        }
    }

    public static func echo(
        host: String,
        port: UInt16 = 445,
        share: String,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws {
        try await echo(
            host: host,
            port: port,
            share: share,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func dfsReferral(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        path: String,
        timeout: Duration? = nil,
        requestTimeout: Duration? = SMBClient.defaultRequestTimeout,
        securityPolicy: SMBSecurityPolicy = SMBSecurityPolicy(),
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> SMBDfsReferralResult {
        try await dfsReferral(
            host: host, port: port, credential: credential, path: path,
            timeout: timeout, requestTimeout: requestTimeout,
            securityPolicy: securityPolicy, makeTransport: makeTransport,
            warningHandler: resolvedWarningHandler(nil)
        )
    }

    /// `connectFollowingDFS` passes the handler it was given down to each referral hop.
    static func dfsReferral(
        host: String,
        port: UInt16,
        credential: SMBCredential,
        path: String,
        timeout: Duration?,
        requestTimeout: Duration?,
        securityPolicy: SMBSecurityPolicy,
        makeTransport: (@Sendable () -> SMBTransport)?,
        warningHandler: SMBWarningHandler?
    ) async throws -> SMBDfsReferralResult {
        let share = try dfsShare(from: path)
        let session = try await connect(
            host: host, port: port, share: share, credential: credential,
            timeout: timeout, requestTimeout: requestTimeout,
            securityPolicy: securityPolicy, makeTransport: makeTransport,
            warningHandler: warningHandler
        )
        // Not `withSession`: it does not carry the caller's requestTimeout and securityPolicy (issue 171).
        // A failed IOCTL is the usual case here (a non-DFS hop answers unsupported), so close on both paths.
        do {
            let result = try await session.dfsReferral(share: share, path: path)
            await session.close()
            return result
        } catch {
            await session.close()
            throw error
        }
    }

    /// Resolve `path` through DFS referrals and connect using the same credential.
    /// The returned relative path must be used with the returned session for the
    /// original DFS suffix (for example, `link\\file`).
    /// Each referral after the first is asked of the server the previous referral names, and the final connection goes to
    /// the server the last one names, all with `credential`: a server you do not trust can name a host of its choosing
    /// and receive your authentication there. Use ``resolveDFS(host:port:credential:path:timeout:maxHops:makeTransport:)``
    /// to see the target before connecting. Referrals are cached in the process for their `TimeToLive`, at most 30 minutes.
    /// The first referral is asked of `host`, and so is the connection when `path` is not in a DFS namespace; later
    /// referrals and the final connection go to the server each referral names.
    /// Samba answers `STATUS_NOT_FOUND`, which reads as not DFS, when the server named in `path` is not one it takes
    /// for itself: with `host` an address, name the server in `path` as the server knows itself.
    /// - Parameters:
    ///   - timeout: Socket-level timeout for connect and each recv/send I/O.
    ///   - requestTimeout: Per-request response timeout propagated to every referral-hop
    ///     connection and the returned target session. Defaults to
    ///     `SMBClient.defaultRequestTimeout`; pass `nil` explicitly to keep response waits unbounded.
    ///   - warningHandler: Receives the failures that each session absorbs (``SMBWarning``). When omitted, each session takes
    ///     the handler of an enclosing ``SMBClient/withWarningHandler(_:isolation:operation:)`` and, without one, reports
    ///     nothing. Each session keeps it for its lifetime, reconnects included.
    public static func connectFollowingDFS(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        path: String,
        timeout: Duration? = nil,
        requestTimeout: Duration? = SMBClient.defaultRequestTimeout,
        securityPolicy: SMBSecurityPolicy = SMBSecurityPolicy(),
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        warningHandler: SMBWarningHandler? = nil
    ) async throws -> SMBDfsConnection {
        let warningHandler = resolvedWarningHandler(warningHandler)
        let target = try await resolveDFSPath(
            host: host, port: port, credential: credential, path: path,
            timeout: timeout, requestTimeout: requestTimeout,
            securityPolicy: securityPolicy, makeTransport: makeTransport, maxHops: 8,
            warningHandler: warningHandler
        )
        let session = try await connect(
            host: target.host, port: port, share: target.share, credential: credential,
            timeout: timeout, requestTimeout: requestTimeout,
            securityPolicy: securityPolicy, makeTransport: makeTransport,
            warningHandler: warningHandler
        )
        return SMBDfsConnection(session: session, path: target.path, hops: target.hops)
    }

    /// Resolves `path` as ``connectFollowingDFS(host:port:credential:path:timeout:requestTimeout:securityPolicy:makeTransport:warningHandler:)``
    /// does and returns the server, share and path, without connecting to them.
    public static func resolveDFS(
        host: String, port: UInt16 = 445, credential: SMBCredential, path: String,
        timeout: Duration? = nil, maxHops: Int = 8,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> SMBDfsResolvedPath {
        // One-shot APIs take no SMBSecurityPolicy (issue 118): adding the parameter to every one-shot
        // overload disturbs overload resolution (docs/api-stability.md), and callers that need encryption
        // use connectFollowingDFS. Revisit if a one-shot caller needs a policy.
        try await resolveDFSPath(
            host: host, port: port, credential: credential, path: path,
            timeout: timeout, requestTimeout: SMBClient.defaultRequestTimeout,
            securityPolicy: SMBSecurityPolicy(), makeTransport: makeTransport, maxHops: maxHops,
            warningHandler: resolvedWarningHandler(nil)
        )
    }

    /// Resolves `path` (`\\server\share[\path]`) as ``resolveDFS(host:port:credential:path:timeout:maxHops:makeTransport:)``
    /// does, then lists the resolved directory with the same credential.
    public static func listFollowingDFS(
        host: String, port: UInt16 = 445, credential: SMBCredential, path: String,
        timeout: Duration? = nil, maxHops: Int = 8
    ) async throws -> [SMBDirectoryEntry] {
        let resolved = try await resolveDFS(host: host, port: port, credential: credential, path: path, timeout: timeout, maxHops: maxHops)
        return try await list(host: resolved.host, port: port, share: resolved.share, path: resolved.path, credential: credential, timeout: timeout)
    }

    /// Resolves `path` (`\\server\share[\path]`) as ``resolveDFS(host:port:credential:path:timeout:maxHops:makeTransport:)``
    /// does, then reads the resolved file with the same credential.
    public static func readFollowingDFS(
        host: String, port: UInt16 = 445, credential: SMBCredential, path: String,
        range: SMBReadRange? = nil, timeout: Duration? = nil, maxHops: Int = 8
    ) async throws -> [UInt8] {
        let resolved = try await resolveDFS(host: host, port: port, credential: credential, path: path, timeout: timeout, maxHops: maxHops)
        return try await read(host: resolved.host, port: port, share: resolved.share, path: resolved.path, range: range, credential: credential, timeout: timeout)
    }

    public static func dfsReferral(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        path: String,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws -> SMBDfsReferralResult {
        try await dfsReferral(
            host: host,
            port: port,
            credential: try await credentialProvider(),
            path: path,
            makeTransport: makeTransport
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func list(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String = "",
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> [SMBDirectoryEntry] {
        // The entries reach the caller only through the return value, so a second attempt starts with an
        // empty collector and cannot hand an entry over twice (unlike `withDirectoryStream`).
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .onConnectionLoss, operationName: "LIST") { session, treeId in
            let collector = SMBDirectoryEntryCollector()
            try await session.enumerateDirectory(treeId: treeId, path: path, onUndecodableNames: SMBUndecodableNames.leaveOut, onEntry: .library { entry in
                collector.append(entry)
            })
            return collector.entries
        }
    }

    public static func list(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String = "",
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws -> [SMBDirectoryEntry] {
        try await list(
            host: host,
            port: port,
            share: share,
            path: path,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// A connection lost before the first entry is listed again once on a new connection. After `onEntry` has
    /// run, a lost connection throws `SMBError.connectionLost(operation: "LIST")` and no entry is delivered twice.
    ///
    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onEntry: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func withDirectoryStream(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String = "",
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onEntry: @escaping @Sendable (SMBDirectoryEntry) async throws -> Void
    ) async throws {
        let delivery = SMBOneShotDelivery()
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .onConnectionLossBeforeDelivery(hasDelivered: { delivery.hasStarted }), operationName: "LIST") { session, treeId in
            try await session.enumerateDirectory(treeId: treeId, path: path, onUndecodableNames: SMBUndecodableNames.leaveOut, onEntry: .caller { entry in
                delivery.markStarted()
                try await onEntry(entry)
            })
        }
    }

    /// - Parameter onEntry: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func withDirectoryStream(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String = "",
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() },
        onEntry: @escaping @Sendable (SMBDirectoryEntry) async throws -> Void
    ) async throws {
        try await withDirectoryStream(
            host: host,
            port: port,
            share: share,
            path: path,
            credential: try await credentialProvider(),
            makeTransport: makeTransport,
            onEntry: onEntry
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an
    ///   overall watch deadline. On the default POSIX transport it also applies while waiting for
    ///   a long-poll CHANGE_NOTIFY response; a quiet receive can close the session and fail its
    ///   other operations. Use a dedicated watch session with `timeout: nil`, and keep ordinary
    ///   requests on a separate session with `requestTimeout`. See <doc:SessionsAndTrees>.
    /// - Parameter onChange: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func withChangeNotifications(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String = "",
        filter: SMBChangeNotifyFilter = .default,
        watchTree: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onChange: @escaping @Sendable (SMBChangeNotifyEvent) async throws -> Void
    ) async throws {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .never, operationName: "CHANGE_NOTIFY") { session, treeId in
            try await session.watchChanges(treeId: treeId, path: path, filter: filter, watchTree: watchTree, onChange: .caller(onChange))
        }
    }

    /// - Parameter onChange: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func withChangeNotifications(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String = "",
        filter: SMBChangeNotifyFilter = .default,
        watchTree: Bool = false,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() },
        onChange: @escaping @Sendable (SMBChangeNotifyEvent) async throws -> Void
    ) async throws {
        try await withChangeNotifications(
            host: host,
            port: port,
            share: share,
            path: path,
            filter: filter,
            watchTree: watchTree,
            credential: try await credentialProvider(),
            makeTransport: makeTransport,
            onChange: onChange
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func stat(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> SMBFileStat {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .onConnectionLoss, operationName: "STAT") { session, treeId in
            try await session.stat(treeId: treeId, path: path)
        }
    }

    /// Read reparse point target data using FSCTL_GET_REPARSE_POINT.
    ///
    /// This opens the path with FILE_OPEN_REPARSE_POINT so the target itself is not followed.
    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func readlink(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> SMBReparsePoint {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .onConnectionLoss, operationName: "READLINK") { session, treeId in
            try await session.readlink(treeId: treeId, path: path)
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func securityInfo(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> SMBSecurityInfo {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .onConnectionLoss, operationName: "QUERY_SECURITY") { session, treeId in
            try await session.securityInfo(treeId: treeId, path: path)
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func setSecurityInfo(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        dacl: [SMBAccessControlEntry],
        force: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws {
        try await setSecurityInfo(
            host: host,
            port: port,
            share: share,
            path: path,
            ownerSID: nil,
            groupSID: nil,
            dacl: dacl,
            force: force,
            credential: credential,
            timeout: timeout,
            makeTransport: makeTransport
        )
    }

    /// Write the provided security descriptor components (see `SMBClientSession.setSecurityInfo`).
    public static func setSecurityInfo(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        ownerSID: String?,
        groupSID: String?,
        dacl: [SMBAccessControlEntry]?,
        force: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .never, operationName: "SET_SECURITY") { session, treeId in
            try await session.setSecurityInfo(
                treeId: treeId, path: path, ownerSID: ownerSID, groupSID: groupSID, dacl: dacl, force: force
            )
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func volumeInfo(
        host: String,
        port: UInt16 = 445,
        share: String,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws -> SMBVolumeInfo {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .onConnectionLoss, operationName: "QUERY_INFO") { session, treeId in
            try await session.volumeInfo(treeId: treeId)
        }
    }

    public static func volumeInfo(
        host: String,
        port: UInt16 = 445,
        share: String,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws -> SMBVolumeInfo {
        try await volumeInfo(
            host: host,
            port: port,
            share: share,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    public static func stat(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws -> SMBFileStat {
        try await stat(
            host: host,
            port: port,
            share: share,
            path: path,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    public static func readlink(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws -> SMBReparsePoint {
        try await readlink(
            host: host,
            port: port,
            share: share,
            path: path,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    public static func securityInfo(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        credentialProvider: SMBCredentialProvider,
        timeout: Duration? = nil,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws -> SMBSecurityInfo {
        try await securityInfo(
            host: host,
            port: port,
            share: share,
            path: path,
            credential: try await credentialProvider(),
            timeout: timeout,
            makeTransport: makeTransport
        )
    }

    public static func setSecurityInfo(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        dacl: [SMBAccessControlEntry],
        force: Bool = false,
        credentialProvider: SMBCredentialProvider,
        timeout: Duration? = nil,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws {
        try await setSecurityInfo(
            host: host,
            port: port,
            share: share,
            path: path,
            dacl: dacl,
            force: force,
            credential: try await credentialProvider(),
            timeout: timeout,
            makeTransport: makeTransport
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func read(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        range: SMBReadRange? = nil,
        credential: SMBCredential,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws -> [UInt8] {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
                try await withSession(
                    host: host,
                    port: port,
                    share: share,
                    credential: credential,
                    timeout: timeout,
                    makeTransport: makeTransport,
                    // The bytes reach the caller only as the return value, so a second attempt replays
                    // nothing; `onProgress` restarts from zero (SMBStaticReadProgressRetryTests).
                    retry: .onConnectionLoss,
                    operationName: "READ"
                ) { session, treeId in
                    // One progress per attempt: a reconnect retry must not carry the previous
                    // attempt's received bytes or its pending notifications into this one.
                    let progress = SMBReadStreamProgress()
                    let data: [UInt8]
                    do {
                        data = try await session.readFile(
                            treeId: treeId, path: path, range: range, progress: progress, onProgress: onProgress
                        )
                    } catch {
                        await progress.finishProgressNotifications()
                        throw error
                    }
                    await progress.finishProgressNotifications()
                    return data
                }
        }
    }

    public static func read(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        range: SMBReadRange? = nil,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws -> [UInt8] {
        try await read(
            host: host,
            port: port,
            share: share,
            path: path,
            range: range,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// - Parameter operationTimeout: Deadline for credential resolution, connection, and the complete read. See ``SMBOperationDeadline``.
    /// - Parameter onProgress: After `makeTransport`, as in the `credential:` form, so a trailing closure stays the transport (issue 306).
    public static func read(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        range: SMBReadRange? = nil,
        credentialProvider: @escaping SMBCredentialProvider,
        operationTimeout: Duration?,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() },
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws -> [UInt8] {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await read(
                host: host,
                port: port,
                share: share,
                path: path,
                range: range,
                credential: try await credentialProvider(),
                makeTransport: makeTransport,
                onProgress: onProgress
            )
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter operationTimeout: Deadline for connection setup, the complete stream, CLOSE, and session teardown.
    /// - Parameter onChunk: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func withReadStream(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        range: SMBReadRange? = nil,
        credential: SMBCredential,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil,
        onChunk: @escaping @Sendable ([UInt8]) async throws -> Void
    ) async throws {
        let progress = SMBReadStreamProgress()
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            do {
                try await withReadStreamCore(
                    host: host,
                    port: port,
                    share: share,
                    path: path,
                    range: range,
                    credential: credential,
                    timeout: timeout,
                    makeTransport: makeTransport,
                    onProgress: onProgress,
                    progress: progress,
                    onChunk: .caller(onChunk)
                )
            } catch {
                await progress.finishProgressNotifications()
                throw error
            }
            await progress.finishProgressNotifications()
        }
    }

    private static func withReadStreamCore(
        host: String,
        port: UInt16,
        share: String,
        path: String,
        range: SMBReadRange?,
        credential: SMBCredential,
        timeout: Duration?,
        makeTransport: (@Sendable () -> SMBTransport)?,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)?,
        progress: SMBReadStreamProgress,
        onChunk: SMBDelivery<[UInt8]>
    ) async throws {
        try Task.checkCancellation()
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .onConnectionLossBeforeDelivery(hasDelivered: { progress.startedYielding }), operationName: "READ") { session, treeId in
            try await session.streamFile(
                treeId: treeId, path: path, range: range, progress: progress, onProgress: onProgress, onChunk: onChunk
            )
        }
    }

    /// - Parameter onChunk: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func withReadStream(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        range: SMBReadRange? = nil,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() },
        onChunk: @escaping @Sendable ([UInt8]) async throws -> Void
    ) async throws {
        try await withReadStream(
            host: host,
            port: port,
            share: share,
            path: path,
            range: range,
            credential: try await credentialProvider(),
            makeTransport: makeTransport,
            onChunk: onChunk
        )
    }

    /// - Parameter operationTimeout: Deadline for connection setup, the complete stream, CLOSE, and session teardown.
    /// - Parameter onChunk: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func withReadStream(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        range: SMBReadRange? = nil,
        credentialProvider: @escaping SMBCredentialProvider,
        operationTimeout: Duration?,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() },
        onChunk: @escaping @Sendable ([UInt8]) async throws -> Void
    ) async throws {
        let progress = SMBReadStreamProgress()
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            do {
                let credential = try await credentialProvider()
                try await withReadStreamCore(
                    host: host,
                    port: port,
                    share: share,
                    path: path,
                    range: range,
                    credential: credential,
                    timeout: nil,
                    makeTransport: makeTransport,
                    onProgress: nil,
                    progress: progress,
                    onChunk: .caller(onChunk)
                )
            } catch {
                await progress.finishProgressNotifications()
                throw error
            }
            await progress.finishProgressNotifications()
        }
    }

    /// Creates the directory that holds `localFile` when it is missing (``SMBClientSession`` does not).
    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter operationTimeout: Deadline for connection, resume-prefix validation, transfer, local file work, and install.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func download(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await downloadCore(
                host: host,
                port: port,
                share: share,
                path: path,
                localFile: localFile,
                overwrite: overwrite,
                resume: resume,
                credential: credential,
                timeout: timeout,
                makeTransport: makeTransport,
                onProgress: onProgress
            )
        }
    }

    private static func downloadCore(
        host: String,
        port: UInt16,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool,
        resume: Bool,
        credential: SMBCredential,
        timeout: Duration?,
        makeTransport: (@Sendable () -> SMBTransport)?,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)?
    ) async throws {
        try Task.checkCancellation()
        let cleanup = SMBLocalCleanup.withoutSession()
        let fileManager = FileManager.default
        let destination = localFile.standardizedFileURL
        let directory = destination.deletingLastPathComponent()
        guard overwrite || resume || !fileManager.fileExists(atPath: destination.path) else {
            throw SMBCodecError.localDestination(.alreadyExists)
        }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        if resume, fileManager.fileExists(atPath: destination.path) {
            let existingSize = try localFileSize(at: destination, fileManager: fileManager)
            // Closed below, not by defer: the download succeeds only if the close after the last write does.
            // swiftlint:disable:next file_handle_closed_by_defer
            let handle = try FileHandle(forWritingTo: destination)
            let progress = SMBReadStreamProgress()
            do {
                try handle.seekToEnd()
                let sink = SMBDownloadSink(handle: handle)
                // One connection for the prefix check and the append (issue 125): the check and the stream read the same
                // file. A connection lost before the append delivers anything runs both again.
                let prefixMatches = try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .onConnectionLossBeforeDelivery(hasDelivered: { progress.startedYielding }), operationName: "READ") { session, treeId in
                    // A mismatch returns rather than throws, so the session still ends with TREE_DISCONNECT and LOGOFF.
                    if existingSize > 0, try await !resumePrefixMatches(session: session, treeId: treeId, path: path, destination: destination, existingSize: existingSize) {
                        return false
                    }
                    try await SMBDownloadTestSeams.beforeResumeAppend?()
                    do {
                        try await session.streamFile(
                            treeId: treeId,
                            path: path,
                            range: SMBReadRange(offset: existingSize, length: UInt64.max),
                            progress: progress,
                            onProgress: onProgress,
                            onChunk: .library { chunk in
                                try await sink.write(chunk)
                            }
                        )
                    } catch where SMBReadRange.startsPastEndOfFile(error) {
                        // The local file is longer than the remote one, and its first 64 KiB matched (issue 303).
                        return false
                    }
                    return true
                }
                guard prefixMatches else {
                    throw SMBCodecError.localDestination(.resumeMismatch)
                }
                try Task.checkCancellation()
                try handle.close()
            } catch {
                smbCloseIgnoringFailure(handle)
                await progress.finishProgressNotifications()
                throw error
            }
            await progress.finishProgressNotifications()
            return
        }
        let temporaryFile = try makeSMBDownloadTemporaryFile(in: directory, besideDestinationNamed: destination.lastPathComponent)
        let progress = SMBReadStreamProgress()
        try await smbDownloadThroughTemporaryFile(
            to: destination,
            temporaryFile: temporaryFile,
            overwrite: overwrite,
            cleanup: cleanup,
            progress: progress
        ) { handle in
            // Writes on the local file queue, as the session download does (issue 125): the read's task does not block
            // in the write.
            let sink = SMBDownloadSink(handle: handle)
            try await withReadStreamCore(
                host: host,
                port: port,
                share: share,
                path: path,
                range: nil,
                credential: credential,
                timeout: timeout,
                makeTransport: makeTransport,
                onProgress: onProgress,
                progress: progress,
                onChunk: .library { chunk in
                    try await sink.write(chunk)
                }
            )
        }
    }

    public static func download(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws {
        try await download(
            host: host,
            port: port,
            share: share,
            path: path,
            localFile: localFile,
            overwrite: overwrite,
            resume: resume,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// - Parameter operationTimeout: Deadline for credential resolution, connection, resume validation,
    ///   transfer, local file work, temporary cleanup, and destination installation.
    public static func download(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        credentialProvider: @escaping SMBCredentialProvider,
        operationTimeout: Duration?,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await downloadCore(
                host: host,
                port: port,
                share: share,
                path: path,
                localFile: localFile,
                overwrite: overwrite,
                resume: resume,
                credential: try await credentialProvider(),
                timeout: nil,
                makeTransport: makeTransport,
                onProgress: nil
            )
        }
    }

    /// - Parameter atomic: When true, downloads into a hidden sibling staging directory and moves/replaces the
    ///   final destination after the full tree succeeds. This is best-effort local atomicity only: the final
    ///   move/replace is not transactional across filesystems or crashes. `dryRun` creates no staging directory,
    ///   and `skipExisting` and `resume` are ignored because atomic downloads always build a fresh staged tree.
    /// - Parameter resume: When true and `atomic` is false, skips files whose local destination size already
    ///   matches the source size and downloads the missing ones. A file of another size is replaced when
    ///   `overwrite` is true, even with `skipExisting` (`resume` takes precedence). With `overwrite: false` it is
    ///   skipped with `skipExisting` or fails with ``SMBCodecError/localDestination(_:)``; pass `continueOnError` to
    ///   collect those failures. Existing directories are entered either way. This is size-based skip only, not
    ///   byte-level partial-file resume.
    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onAction: Runs on this transfer's serial callback executor, separate from the wire session.
    ///   Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    /// - Parameter operationTimeout: Deadline for connection, and the complete operation. See ``SMBOperationDeadline``.
    public static func downloadDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localDirectory: URL,
        overwrite: Bool = true,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        resume: Bool = false,
        dryRun: Bool = false,
        atomic: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        credential: SMBCredential,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            // One connection for the whole tree (issue 126): a lost connection ends the operation instead of being
            // recorded once per remaining file.
            let deferredError: Error? = try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .never, operationName: "DOWNLOAD_DIRECTORY") { session, treeId in
                do {
                    try await SMBClientSession(session: session, treeId: treeId).downloadDirectory(
                        path: path,
                        localDirectory: localDirectory,
                        overwrite: overwrite,
                        continueOnError: continueOnError,
                        skipExisting: skipExisting,
                        resume: resume,
                        dryRun: dryRun,
                        atomic: atomic,
                        include: include,
                        exclude: exclude,
                        perFileTimeout: perFileTimeout,
                        onAction: onAction,
                        onProgress: onProgress
                    )
                    return nil
                } catch where !SMBRecursiveFailureCollector.endsTheOperation(error) {
                    // The session is still usable (a file failed, a local error): end it with TREE_DISCONNECT and LOGOFF
                    // before throwing, as a one-shot that succeeds does.
                    return error
                }
            }
            if let deferredError {
                throw deferredError
            }
        }
    }

    /// Compares the first 64 KiB of `destination` with the remote file, so a resume does not append to a different file.
    private static func resumePrefixMatches(
        session: SMBSession, treeId: UInt32, path: String, destination: URL, existingSize: UInt64
    ) async throws -> Bool {
        let overlap = min(existingSize, UInt64(64 * 1024))
        let prefixProgress = SMBReadStreamProgress()
        let remotePrefix: [UInt8]
        do {
            remotePrefix = try await session.readFile(
                treeId: treeId, path: path, range: SMBReadRange(offset: 0, length: overlap), progress: prefixProgress, onProgress: nil
            )
        } catch {
            await prefixProgress.finishProgressNotifications()
            throw error
        }
        await prefixProgress.finishProgressNotifications()
        let localPrefix = try readLocalPrefix(of: destination, length: Int(overlap))
        try await SMBDownloadTestSeams.beforeResumePrefixComparison?()
        try Task.checkCancellation()
        let prefixMatches = Data(remotePrefix) == localPrefix
        try await SMBDownloadTestSeams.afterResumePrefixComparison?()
        try Task.checkCancellation()
        return prefixMatches
    }

    private static func readLocalPrefix(of url: URL, length: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { smbCloseIgnoringFailure(handle) }
        return try handle.read(upToCount: length) ?? Data()
    }

    private static func localFileSize(at url: URL, fileManager: FileManager) throws -> UInt64 {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        guard let size = smbFileSizeValue(from: attributes) else {
            throw SMBCodecError.invalidValue("local file size unavailable")
        }
        return size
    }

    private static func existingLocalFileSize(at url: URL, fileManager: FileManager) -> UInt64? {
        return try? localFileSize(at: url, fileManager: fileManager)
    }

    private enum RemoteResumeTarget {
        case missing
        case sameSize
        case differs
    }

    private static func remoteResumeTarget(client: SMBClientSession, path: String, size: UInt64) async throws -> RemoteResumeTarget {
        do {
            let stat = try await client.stat(path: path)
            return !stat.isDirectory && stat.size == size ? .sameSize : .differs
        } catch SMBError.notFound {
            return .missing
        }
    }

    static func downloadDirectoryRecursive(
        client: SMBClientSession,
        path: String,
        localDirectory: URL,
        actionDirectory: URL?,
        overwrite: Bool,
        continueOnError: Bool,
        skipExisting: Bool,
        resume: Bool,
        dryRun: Bool,
        include: [String],
        exclude: [String],
        perFileTimeout: Duration?,
        failures: SMBRecursiveFailureCollector,
        actionReporter: SMBRecursiveActionReporter?,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)?,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)?,
        relativePath: String = "",
        depth: Int
    ) async throws {
        try SMBPath.validateRecursionDepth(depth)
        let fileManager = FileManager.default
        let reportedDirectory = actionDirectory ?? localDirectory
        if dryRun {
            if let actionReporter {
                await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .mkdir, path: reportedDirectory.path, relativePath: relativePath))
            }
        } else {
            try fileManager.createDirectory(at: localDirectory, withIntermediateDirectories: true)
            if let actionReporter {
                await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .mkdir, path: reportedDirectory.path, relativePath: relativePath))
            }
        }
        let entries = try await client.list(
            path: path,
            onUndecodableNames: SMBUndecodableNames.recordFailure(in: failures, directory: path, continueOnError: continueOnError)
        )
        for entry in entries {
            try Task.checkCancellation()
            try SMBPath.validateDirectoryEntryName(entry.name)
            let remoteChild = SMBPathSeparator.joiningSMBChild(entry.name, to: path)
            let relativeChild = SMBPathSeparator.joiningSMBChild(entry.name, to: relativePath)
            let localChild = localDirectory.appendingPathComponent(entry.name)
            let actionChild = reportedDirectory.appendingPathComponent(entry.name)
            if entry.isReparsePoint {
                if let actionReporter {
                    await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .skip, path: actionChild.path, relativePath: relativeChild))
                }
                continue
            }
            if recursiveEntryIsExcluded(name: entry.name, relativePath: relativeChild, exclude: exclude) {
                continue
            }
            if resume && !entry.isDirectory && existingLocalFileSize(at: localChild, fileManager: fileManager) == entry.fileSize {
                if let actionReporter {
                    await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .skip, path: actionChild.path, relativePath: relativeChild))
                }
                continue
            }
            // With `resume`, a directory is entered to resume its files, and a file reaching here differs in size:
            // `skipExisting` keeps it unless `overwrite` asks to replace it (issue 225).
            let skipExistingFile = skipExisting && !(resume && overwrite)
            let skipLocalChild = entry.isDirectory ? skipExisting && !resume : skipExistingFile
            if skipLocalChild && fileManager.fileExists(atPath: localChild.path) {
                if let actionReporter {
                    await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .skip, path: actionChild.path, relativePath: relativeChild))
                }
                continue
            }
            if entry.isDirectory {
                do {
                    try await downloadDirectoryRecursive(
                        client: client,
                        path: remoteChild,
                        localDirectory: localChild,
                        actionDirectory: actionChild,
                        overwrite: overwrite,
                        continueOnError: continueOnError,
                        skipExisting: skipExisting,
                        resume: resume,
                        dryRun: dryRun,
                        include: include,
                        exclude: exclude,
                        perFileTimeout: perFileTimeout,
                        failures: failures,
                        actionReporter: actionReporter,
                        onAction: onAction,
                        onProgress: onProgress,
                        relativePath: relativeChild,
                        depth: depth + 1
                    )
                } catch {
                    try failures.recordItemFailure(error, path: remoteChild, continueOnError: continueOnError)
                }
            } else {
                guard recursiveEntryIsIncluded(name: entry.name, relativePath: relativeChild, include: include) else {
                    continue
                }
                do {
                    if dryRun {
                        if let actionReporter {
                            await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .download, path: actionChild.path, relativePath: relativeChild))
                        }
                    } else {
                        let downloaded = try await SMBOperationDeadline.runRecursiveItem(timeout: perFileTimeout) {
                            if skipExistingFile {
                                return try await client.downloadSkippingExisting(path: remoteChild, localFile: localChild, onProgress: onProgress)
                            }
                            try await client.download(path: remoteChild, localFile: localChild, overwrite: overwrite, onProgress: onProgress)
                            return true
                        }
                        if let actionReporter {
                            let kind: SMBRecursiveAction.Kind = downloaded ? .download : .skip
                            await actionReporter.report(onAction, action: SMBRecursiveAction(kind: kind, path: actionChild.path, relativePath: relativeChild))
                        }
                    }
                } catch {
                    try failures.recordItemFailure(error, path: remoteChild, continueOnError: continueOnError)
                }
            }
        }
    }

    /// - Parameter atomic: When true, downloads into a hidden sibling staging directory and moves/replaces the
    ///   final destination after the full tree succeeds. This is best-effort local atomicity only: the final
    ///   move/replace is not transactional across filesystems or crashes. `dryRun` creates no staging directory,
    ///   and `skipExisting` and `resume` are ignored because atomic downloads always build a fresh staged tree.
    /// - Parameter resume: When true and `atomic` is false, skips files whose local destination size already
    ///   matches the source size and downloads the missing ones. A file of another size is replaced when
    ///   `overwrite` is true, even with `skipExisting` (`resume` takes precedence). With `overwrite: false` it is
    ///   skipped with `skipExisting` or fails with ``SMBCodecError/localDestination(_:)``; pass `continueOnError` to
    ///   collect those failures. Existing directories are entered either way. This is size-based skip only, not
    ///   byte-level partial-file resume.
    /// - Parameter onAction: Runs on this transfer's serial callback executor, separate from the wire session.
    ///   Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func downloadDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localDirectory: URL,
        overwrite: Bool = true,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        resume: Bool = false,
        dryRun: Bool = false,
        atomic: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() },
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await downloadDirectory(
            host: host,
            port: port,
            share: share,
            path: path,
            localDirectory: localDirectory,
            overwrite: overwrite,
            continueOnError: continueOnError,
            skipExisting: skipExisting,
            resume: resume,
            dryRun: dryRun,
            atomic: atomic,
            include: include,
            exclude: exclude,
            perFileTimeout: perFileTimeout,
            credential: try await credentialProvider(),
            makeTransport: makeTransport,
            onAction: onAction,
            onProgress: onProgress
        )
    }

    /// - Parameter atomic: When true, downloads into a hidden sibling staging directory and moves/replaces the
    ///   final destination after the full tree succeeds. This is best-effort local atomicity only: the final
    ///   move/replace is not transactional across filesystems or crashes. `dryRun` creates no staging directory,
    ///   and `skipExisting` and `resume` are ignored because atomic downloads always build a fresh staged tree.
    /// - Parameter resume: When true and `atomic` is false, skips files whose local destination size already
    ///   matches the source size and downloads the missing ones. A file of another size is replaced when
    ///   `overwrite` is true, even with `skipExisting` (`resume` takes precedence). With `overwrite: false` it is
    ///   skipped with `skipExisting` or fails with ``SMBCodecError/localDestination(_:)``; pass `continueOnError` to
    ///   collect those failures. Existing directories are entered either way. This is size-based skip only, not
    ///   byte-level partial-file resume.
    /// - Parameter onAction: Runs on this transfer's serial callback executor, separate from the wire session.
    ///   Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    /// - Parameter operationTimeout: Deadline for credential resolution, connection, and the complete operation. See ``SMBOperationDeadline``.
    public static func downloadDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localDirectory: URL,
        overwrite: Bool = true,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        resume: Bool = false,
        dryRun: Bool = false,
        atomic: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        credentialProvider: @escaping SMBCredentialProvider,
        operationTimeout: Duration?,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() },
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await downloadDirectory(
                host: host,
                port: port,
                share: share,
                path: path,
                localDirectory: localDirectory,
                overwrite: overwrite,
                continueOnError: continueOnError,
                skipExisting: skipExisting,
                resume: resume,
                dryRun: dryRun,
                atomic: atomic,
                include: include,
                exclude: exclude,
                perFileTimeout: perFileTimeout,
                credential: try await credentialProvider(),
                makeTransport: makeTransport,
                onAction: onAction,
                onProgress: onProgress
            )
        }
    }

    static func readAll(
        session: SMBSession,
        treeId: UInt32,
        fileId: [UInt8],
        offset: UInt64,
        length: UInt64,
        progress: SMBReadStreamProgress,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws -> [UInt8] {
        let result = SMBReadAccumulator(expectedLength: length)
        // Keep the caller responsible for finishing progress after the remote handle cleanup.
        try await streamRead(
            session: session,
            treeId: treeId,
            fileId: fileId,
            offset: offset,
            length: length,
            progress: progress,
            onProgress: onProgress,
            allowsShortRead: true,
            onChunk: .library { chunk in
                result.append(chunk)
            }
        )
        return result.bytes
    }

    static func prefixRead(
        session: SMBSession,
        treeId: UInt32,
        fileId: [UInt8],
        maxLength: UInt64,
        sink: SMBPrefixReadSink
    ) async throws -> [UInt8] {
        var result: [UInt8] = []
        if case .accumulate = sink {
            // Prefix reads are capped at 64 MiB, but most prefixes are tiny. Reserve only
            // one local maximum chunk up front to avoid allocating the whole cap for them.
            result.reserveCapacity(Int(min(maxLength, UInt64(SMBSession.localReadChunkLimit))))
        }
        var cursor: UInt64 = 0
        var remaining = maxLength
        while remaining > 0 {
            try Task.checkCancellation()
            // The request length must come from the same calculation that encoded READ.
            // Recomputing it here would race with other operations consuming/replenishing credits.
            let read = try await session.readChunkReportingRequestedLength(
                treeId: treeId,
                fileId: fileId,
                offset: cursor,
                length: remaining
            )
            let chunk = read.data
            if chunk.isEmpty { break }
            let advanced = try SMBChunkedTransfer.advancedReadPosition(
                cursor: cursor,
                remaining: remaining,
                receivedCount: chunk.count
            )
            try Task.checkCancellation()
            switch sink {
            case let .stream(progress, onCallerChunk):
                let onChunk = SMBCallerCallbackError.marking(onCallerChunk)
                progress.markYielding()
                try await session.invokeAsyncUserCallback(label: "read.onChunk") {
                    try await onChunk(chunk)
                }
                try Task.checkCancellation()
                progress.recordReceived(byteCount: chunk.count)
            case .accumulate:
                result.append(contentsOf: chunk)
            }
            cursor = advanced.cursor
            remaining = advanced.remaining
            // A short success is best-effort only; do not probe with another READ.
            if UInt64(chunk.count) < UInt64(read.requestedLength) { break }
        }
        return result
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func makeDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .never, operationName: "MKDIR") { session, treeId in
            try await session.makeDirectory(treeId: treeId, path: path)
        }
    }

    public static func makeDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws {
        try await makeDirectory(
            host: host,
            port: port,
            share: share,
            path: path,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    /// - Parameter operationTimeout: Deadline for connection, and the complete operation. See ``SMBOperationDeadline``.
    public static func upload(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        data: [UInt8],
        overwrite: Bool = true,
        atomicReplace: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .never, operationName: "UPLOAD") { session, treeId in
                let clientSession = SMBClientSession(session: session, treeId: treeId)
                try await clientSession.upload(path: path, data: data, overwrite: overwrite, atomicReplace: atomicReplace, onProgress: onProgress)
            }
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    /// - Parameter operationTimeout: Deadline for connection, and the complete operation. See ``SMBOperationDeadline``.
    public static func upload(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        fileURL: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        atomicReplace: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .never, operationName: "UPLOAD") { session, treeId in
                let clientSession = SMBClientSession(session: session, treeId: treeId)
                try await clientSession.upload(
                    path: path,
                    fileURL: fileURL,
                    overwrite: overwrite,
                    resume: resume,
                    atomicReplace: atomicReplace,
                    onProgress: onProgress
                )
            }
        }
    }

    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func upload(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        fileURL: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        atomicReplace: Bool = false,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() },
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await upload(
            host: host,
            port: port,
            share: share,
            path: path,
            fileURL: fileURL,
            overwrite: overwrite,
            resume: resume,
            atomicReplace: atomicReplace,
            credential: try await credentialProvider(),
            makeTransport: makeTransport,
            onProgress: onProgress
        )
    }

    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    /// - Parameter operationTimeout: Deadline for credential resolution, connection, and the complete operation. See ``SMBOperationDeadline``.
    public static func upload(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        fileURL: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        atomicReplace: Bool = false,
        credentialProvider: @escaping SMBCredentialProvider,
        operationTimeout: Duration?,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() },
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await upload(
                host: host,
                port: port,
                share: share,
                path: path,
                fileURL: fileURL,
                overwrite: overwrite,
                resume: resume,
                atomicReplace: atomicReplace,
                credential: try await credentialProvider(),
                makeTransport: makeTransport,
                onProgress: onProgress
            )
        }
    }

    public static func upload(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        data: [UInt8],
        overwrite: Bool = true,
        atomicReplace: Bool = false,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws {
        try await upload(
            host: host,
            port: port,
            share: share,
            path: path,
            data: data,
            overwrite: overwrite,
            atomicReplace: atomicReplace,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// - Parameter operationTimeout: Deadline for credential resolution, connection, and the complete operation. See ``SMBOperationDeadline``.
    public static func upload(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        data: [UInt8],
        overwrite: Bool = true,
        atomicReplace: Bool = false,
        credentialProvider: @escaping SMBCredentialProvider,
        operationTimeout: Duration?,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await upload(
                host: host,
                port: port,
                share: share,
                path: path,
                data: data,
                overwrite: overwrite,
                atomicReplace: atomicReplace,
                credential: try await credentialProvider(),
                makeTransport: makeTransport
            )
        }
    }

    /// - Parameter skipExisting: In a non-resume upload, skip collisions even when overwrite is enabled, including a
    ///   remote directory with the file's name.
    /// - Parameter resume: When true, skips files whose remote destination size already matches the local source
    ///   size and uploads the missing ones. A file of another size is replaced when `overwrite` is true, even with
    ///   `skipExisting` (`resume` takes precedence). With `overwrite: false` it is skipped with `skipExisting` or
    ///   fails with ``SMBError/nameCollision(status:operation:)``: before any data is sent when the size check finds
    ///   it, or at the final rename when it appears during the upload. Pass `continueOnError` to collect those
    ///   failures. Each file is written to a temporary file and renamed over its destination (`atomicReplace`), so
    ///   a failed upload does not leave a destination whose size matches. This is size-based skip only, not
    ///   byte-level partial-file resume.
    ///   An interrupted run can leave `.smbee-<UUID>.tmp` files behind. See ``SMBee`` ("Existing destinations") for the
    ///   permissions this needs.
    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onAction: Runs on this transfer's serial callback executor, separate from the wire session.
    ///   Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    /// - Parameter operationTimeout: Deadline for connection, and the complete operation. See ``SMBOperationDeadline``.
    public static func uploadDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localDirectory: URL,
        overwrite: Bool = true,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        resume: Bool = false,
        dryRun: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        credential: SMBCredential,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            // One connection for the whole tree (issue 126): a lost connection ends the operation instead of being recorded
            // once per remaining file.
            let deferredError: Error? = try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .never, operationName: "UPLOAD_DIRECTORY") { session, treeId in
                do {
                    try await SMBClientSession(session: session, treeId: treeId).uploadDirectory(
                        path: path,
                        localDirectory: localDirectory,
                        overwrite: overwrite,
                        continueOnError: continueOnError,
                        skipExisting: skipExisting,
                        resume: resume,
                        dryRun: dryRun,
                        include: include,
                        exclude: exclude,
                        perFileTimeout: perFileTimeout,
                        onAction: onAction,
                        onProgress: onProgress
                    )
                    return nil
                } catch where !SMBRecursiveFailureCollector.endsTheOperation(error) {
                    // The session is still usable (a file failed, a local error): end it with TREE_DISCONNECT and LOGOFF
                    // before throwing, as a one-shot that succeeds does.
                    return error
                }
            }
            if let deferredError {
                throw deferredError
            }
        }
    }

    static func uploadDirectoryRecursive(
        client: SMBClientSession,
        path: String,
        localDirectory: URL,
        overwrite: Bool,
        continueOnError: Bool,
        skipExisting: Bool,
        resume: Bool,
        dryRun: Bool,
        include: [String],
        exclude: [String],
        perFileTimeout: Duration?,
        failures: SMBRecursiveFailureCollector,
        actionReporter: SMBRecursiveActionReporter?,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)?,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)?,
        relativePath: String = "",
        depth: Int
    ) async throws {
        try SMBPath.validateRecursionDepth(depth)
        if !SMBPathSeparator.trimmingBoundarySeparators(path, kind: .smb).isEmpty {
            if dryRun {
                if let actionReporter {
                    await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .mkdir, path: path, relativePath: relativePath))
                }
            } else {
                do {
                    let created = try await createDirectoryIfNeeded(client: client, path: path)
                    if skipExisting && !resume && !created {
                        if let actionReporter {
                            await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .skip, path: path, relativePath: relativePath))
                        }
                        return
                    }
                    if let actionReporter {
                        await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .mkdir, path: path, relativePath: relativePath))
                    }
                }
            }
        }
        let fileManager = FileManager.default
        for child in try smbLocalDirectoryChildren(of: localDirectory) {
            try Task.checkCancellation()
            let localChild = child.url
            let remoteChild = SMBPathSeparator.joiningSMBChild(child.name, to: path)
            let relativeChild = SMBPathSeparator.joiningSMBChild(child.name, to: relativePath)
            if recursiveEntryIsExcluded(name: child.name, relativePath: relativeChild, exclude: exclude) {
                continue
            }
            if child.isDirectory {
                do {
                    try await uploadDirectoryRecursive(
                        client: client,
                        path: remoteChild,
                        localDirectory: localChild,
                        overwrite: overwrite,
                        continueOnError: continueOnError,
                        skipExisting: skipExisting,
                        resume: resume,
                        dryRun: dryRun,
                        include: include,
                        exclude: exclude,
                        perFileTimeout: perFileTimeout,
                        failures: failures,
                        actionReporter: actionReporter,
                        onAction: onAction,
                        onProgress: onProgress,
                        relativePath: relativeChild,
                        depth: depth + 1
                    )
                } catch {
                    try failures.recordItemFailure(error, path: remoteChild, continueOnError: continueOnError)
                }
            } else {
                guard recursiveEntryIsIncluded(name: child.name, relativePath: relativeChild, include: include) else {
                    continue
                }
                do {
                    if resume {
                        let localSize = try localFileSize(at: localChild, fileManager: fileManager)
                        switch try await remoteResumeTarget(client: client, path: remoteChild, size: localSize) {
                        case .sameSize:
                            if let actionReporter {
                                await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .skip, path: remoteChild, relativePath: relativeChild))
                            }
                            continue
                        case .differs where !overwrite && (skipExisting || !dryRun):
                            // Refused before the transfer: the atomic upload would write the whole file to a temporary
                            // file and only then fail its rename (issue 225). A dry run without `skipExisting` plans the
                            // upload, as it does for an existing destination without `resume`.
                            throw SMBError.nameCollision(status: SMB2Status.objectNameCollision, operation: "UPLOAD")
                        case .missing, .differs:
                            break
                        }
                    }
                    if dryRun {
                        if let actionReporter {
                            await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .upload, path: remoteChild, relativePath: relativeChild))
                        }
                    } else {
                        try await SMBOperationDeadline.runRecursiveItem(timeout: perFileTimeout) {
                            try await client.upload(
                                path: remoteChild,
                                fileURL: localChild,
                                // Non-resume skips collisions rather than opening them for replacement.
                                overwrite: overwrite && (resume || !skipExisting),
                                atomicReplace: resume,
                                onProgress: onProgress
                            )
                        }
                        if let actionReporter {
                            await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .upload, path: remoteChild, relativePath: relativeChild))
                        }
                    }
                } catch let error as SMBError where error.isTakenNameOnFileCreate && skipExisting && !(resume && overwrite) {
                    if let actionReporter {
                        await actionReporter.report(onAction, action: SMBRecursiveAction(kind: .skip, path: remoteChild, relativePath: relativeChild))
                    }
                } catch {
                    try failures.recordItemFailure(error, path: remoteChild, continueOnError: continueOnError)
                }
            }
        }
    }

    /// - Parameter skipExisting: In a non-resume upload, skip collisions even when overwrite is enabled, including a
    ///   remote directory with the file's name.
    /// - Parameter resume: When true, skips files whose remote destination size already matches the local source
    ///   size and uploads the missing ones. A file of another size is replaced when `overwrite` is true, even with
    ///   `skipExisting` (`resume` takes precedence). With `overwrite: false` it is skipped with `skipExisting` or
    ///   fails with ``SMBError/nameCollision(status:operation:)``: before any data is sent when the size check finds
    ///   it, or at the final rename when it appears during the upload. Pass `continueOnError` to collect those
    ///   failures. Each file is written to a temporary file and renamed over its destination (`atomicReplace`), so
    ///   a failed upload does not leave a destination whose size matches. This is size-based skip only, not
    ///   byte-level partial-file resume.
    ///   An interrupted run can leave `.smbee-<UUID>.tmp` files behind. See ``SMBee`` ("Existing destinations") for the
    ///   permissions this needs.
    /// - Parameter onAction: Runs on this transfer's serial callback executor, separate from the wire session.
    ///   Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func uploadDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localDirectory: URL,
        overwrite: Bool = true,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        resume: Bool = false,
        dryRun: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() },
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await uploadDirectory(
            host: host,
            port: port,
            share: share,
            path: path,
            localDirectory: localDirectory,
            overwrite: overwrite,
            continueOnError: continueOnError,
            skipExisting: skipExisting,
            resume: resume,
            dryRun: dryRun,
            include: include,
            exclude: exclude,
            perFileTimeout: perFileTimeout,
            credential: try await credentialProvider(),
            makeTransport: makeTransport,
            onAction: onAction,
            onProgress: onProgress
        )
    }

    /// - Parameter skipExisting: In a non-resume upload, skip collisions even when overwrite is enabled, including a
    ///   remote directory with the file's name.
    /// - Parameter resume: When true, skips files whose remote destination size already matches the local source
    ///   size and uploads the missing ones. A file of another size is replaced when `overwrite` is true, even with
    ///   `skipExisting` (`resume` takes precedence). With `overwrite: false` it is skipped with `skipExisting` or
    ///   fails with ``SMBError/nameCollision(status:operation:)``: before any data is sent when the size check finds
    ///   it, or at the final rename when it appears during the upload. Pass `continueOnError` to collect those
    ///   failures. Each file is written to a temporary file and renamed over its destination (`atomicReplace`), so
    ///   a failed upload does not leave a destination whose size matches. This is size-based skip only, not
    ///   byte-level partial-file resume.
    ///   An interrupted run can leave `.smbee-<UUID>.tmp` files behind. See ``SMBee`` ("Existing destinations") for the
    ///   permissions this needs.
    /// - Parameter onAction: Runs on this transfer's serial callback executor, separate from the wire session.
    ///   Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    /// - Parameter operationTimeout: Deadline for credential resolution, connection, and the complete operation. See ``SMBOperationDeadline``.
    public static func uploadDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localDirectory: URL,
        overwrite: Bool = true,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        resume: Bool = false,
        dryRun: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        credentialProvider: @escaping SMBCredentialProvider,
        operationTimeout: Duration?,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() },
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await uploadDirectory(
                host: host,
                port: port,
                share: share,
                path: path,
                localDirectory: localDirectory,
                overwrite: overwrite,
                continueOnError: continueOnError,
                skipExisting: skipExisting,
                resume: resume,
                dryRun: dryRun,
                include: include,
                exclude: exclude,
                perFileTimeout: perFileTimeout,
                credential: try await credentialProvider(),
                makeTransport: makeTransport,
                onAction: onAction,
                onProgress: onProgress
            )
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    /// - Parameter operationTimeout: Deadline for connection, and the complete operation. See ``SMBOperationDeadline``.
    public static func upload(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        atomicReplace: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await upload(
                host: host,
                port: port,
                share: share,
                path: path,
                fileURL: localFile,
                overwrite: overwrite,
                resume: resume,
                atomicReplace: atomicReplace,
                credential: credential,
                timeout: timeout,
                makeTransport: makeTransport,
                onProgress: onProgress
            )
        }
    }

    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func upload(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        atomicReplace: Bool = false,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() },
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await upload(
            host: host,
            port: port,
            share: share,
            path: path,
            localFile: localFile,
            overwrite: overwrite,
            resume: resume,
            atomicReplace: atomicReplace,
            credential: try await credentialProvider(),
            makeTransport: makeTransport,
            onProgress: onProgress
        )
    }

    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    /// - Parameter operationTimeout: Deadline for credential resolution, connection, and the complete operation. See ``SMBOperationDeadline``.
    public static func upload(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        atomicReplace: Bool = false,
        credentialProvider: @escaping SMBCredentialProvider,
        operationTimeout: Duration?,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() },
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await upload(
                host: host,
                port: port,
                share: share,
                path: path,
                localFile: localFile,
                overwrite: overwrite,
                resume: resume,
                atomicReplace: atomicReplace,
                credential: try await credentialProvider(),
                makeTransport: makeTransport,
                onProgress: onProgress
            )
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Throws: ``SMBCodecError/invalidValue(_:)`` when `overwrite` is true and `toPath` names `fromPath` (compared ignoring case and Unicode normalization),
    ///   before the source is opened: the overwriting open would truncate the source before it is read.
    /// - Parameter operationTimeout: Deadline for connection, and the complete operation. See ``SMBOperationDeadline``.
    public static func copy(
        host: String,
        port: UInt16 = 445,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        atomicReplace: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .never, operationName: "COPY") { session, treeId in
                try await session.copyFile(treeId: treeId, fromPath: fromPath, toPath: toPath, overwrite: overwrite, atomicReplace: atomicReplace)
            }
        }
    }

    /// - Throws: ``SMBCodecError/invalidValue(_:)`` when `overwrite` is true and `toPath` names `fromPath` (compared ignoring case and Unicode normalization),
    ///   before the source is opened: the overwriting open would truncate the source before it is read.
    public static func copy(
        host: String,
        port: UInt16 = 445,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        atomicReplace: Bool = false,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws {
        try await copy(
            host: host,
            port: port,
            share: share,
            fromPath: fromPath,
            toPath: toPath,
            overwrite: overwrite,
            atomicReplace: atomicReplace,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// - Throws: ``SMBCodecError/invalidValue(_:)`` when `overwrite` is true and `toPath` names `fromPath` (compared ignoring case and Unicode normalization),
    ///   before the source is opened: the overwriting open would truncate the source before it is read.
    /// - Parameter operationTimeout: Deadline for credential resolution, connection, and the complete operation. See ``SMBOperationDeadline``.
    public static func copy(
        host: String,
        port: UInt16 = 445,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        atomicReplace: Bool = false,
        credentialProvider: @escaping SMBCredentialProvider,
        operationTimeout: Duration?,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await copy(
                host: host,
                port: port,
                share: share,
                fromPath: fromPath,
                toPath: toPath,
                overwrite: overwrite,
                atomicReplace: atomicReplace,
                credential: try await credentialProvider(),
                makeTransport: makeTransport
            )
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Parameter skipExisting: Skip colliding files and directories even when overwrite is enabled.
    /// - Throws: ``SMBError/invalidRecursion(_:)`` when `toPath` is `fromPath` or inside it, and, when `overwrite` is true and `skipExisting` is false, if it is an
    ///   ancestor of `fromPath` that `fromPath` contains again (copying `a\b` into `a` while `a\b\b` exists), before anything is
    ///   written: that copy would overwrite source files before reading them (issue 250).
    /// - Parameter operationTimeout: Deadline for connection, and the complete operation. See ``SMBOperationDeadline``.
    public static func copyDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        dryRun: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        credential: SMBCredential,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .never, operationName: "COPY_DIRECTORY") { session, treeId in
                try await session.copyDirectory(
                    treeId: treeId,
                    fromPath: fromPath,
                    toPath: toPath,
                    overwrite: overwrite,
                    continueOnError: continueOnError,
                    skipExisting: skipExisting,
                    dryRun: dryRun,
                    include: include,
                    exclude: exclude,
                    perFileTimeout: perFileTimeout,
                    onAction: onAction
                )
            }
        }
    }

    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Parameter skipExisting: Skip colliding files and directories even when overwrite is enabled.
    /// - Throws: ``SMBError/invalidRecursion(_:)`` when `toPath` is `fromPath` or inside it, and, when `overwrite` is true and `skipExisting` is false, if it is an
    ///   ancestor of `fromPath` that `fromPath` contains again (copying `a\b` into `a` while `a\b\b` exists), before anything is
    ///   written: that copy would overwrite source files before reading them (issue 250).
    public static func copyDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        dryRun: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() },
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try await copyDirectory(
            host: host,
            port: port,
            share: share,
            fromPath: fromPath,
            toPath: toPath,
            overwrite: overwrite,
            continueOnError: continueOnError,
            skipExisting: skipExisting,
            dryRun: dryRun,
            include: include,
            exclude: exclude,
            perFileTimeout: perFileTimeout,
            credential: try await credentialProvider(),
            makeTransport: makeTransport,
            onAction: onAction
        )
    }

    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Parameter skipExisting: Skip colliding files and directories even when overwrite is enabled.
    /// - Throws: ``SMBError/invalidRecursion(_:)`` when `toPath` is `fromPath` or inside it, and, when `overwrite` is true and `skipExisting` is false, if it is an
    ///   ancestor of `fromPath` that `fromPath` contains again (copying `a\b` into `a` while `a\b\b` exists), before anything is
    ///   written: that copy would overwrite source files before reading them (issue 250).
    /// - Parameter operationTimeout: Deadline for credential resolution, connection, and the complete operation. See ``SMBOperationDeadline``.
    public static func copyDirectory(
        host: String,
        port: UInt16 = 445,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        dryRun: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        credentialProvider: @escaping SMBCredentialProvider,
        operationTimeout: Duration?,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() },
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await copyDirectory(
                host: host,
                port: port,
                share: share,
                fromPath: fromPath,
                toPath: toPath,
                overwrite: overwrite,
                continueOnError: continueOnError,
                skipExisting: skipExisting,
                dryRun: dryRun,
                include: include,
                exclude: exclude,
                perFileTimeout: perFileTimeout,
                credential: try await credentialProvider(),
                makeTransport: makeTransport,
                onAction: onAction
            )
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func updateMetadata(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        update: SMBFileMetadataUpdate,
        directory: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .never, operationName: "SET_METADATA") { session, treeId in
            try await session.updateMetadata(treeId: treeId, path: path, directory: directory, update: update)
        }
    }

    public static func updateMetadata(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        update: SMBFileMetadataUpdate,
        directory: Bool = false,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws {
        try await updateMetadata(
            host: host,
            port: port,
            share: share,
            path: path,
            update: update,
            directory: directory,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter overwrite: Replace an existing file at `toPath`. When false, an existing `toPath` fails the call. A
    ///   `toPath` that names the file being renamed (a change of letter case) is left to the server. See ``SMBee``
    ///   ("Existing destinations").
    public static func rename(
        host: String,
        port: UInt16 = 445,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws {
        try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .never, operationName: "RENAME") { session, treeId in
            try await session.renamePath(treeId: treeId, fromPath: fromPath, toPath: toPath, overwrite: overwrite)
        }
    }

    /// - Parameter overwrite: Replace an existing file at `toPath`. When false, an existing `toPath` fails the call. A
    ///   `toPath` that names the file being renamed (a change of letter case) is left to the server. See ``SMBee``
    ///   ("Existing destinations").
    public static func rename(
        host: String,
        port: UInt16 = 445,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws {
        try await rename(
            host: host,
            port: port,
            share: share,
            fromPath: fromPath,
            toPath: toPath,
            overwrite: overwrite,
            credential: try await credentialProvider(),
            makeTransport: makeTransport
        )
    }

    @available(
        *, deprecated,
        renamed: "rename(host:port:share:fromPath:toPath:overwrite:credential:timeout:makeTransport:)",
        message: "Use overwrite: (same meaning)."
    )
    public static func rename(
        host: String,
        port: UInt16 = 445,
        share: String,
        fromPath: String,
        toPath: String,
        replaceIfExists: Bool,
        credential: SMBCredential,
        timeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil
    ) async throws {
        try await rename(
            host: host,
            port: port,
            share: share,
            fromPath: fromPath,
            toPath: toPath,
            overwrite: replaceIfExists,
            credential: credential,
            timeout: timeout,
            makeTransport: makeTransport
        )
    }

    @available(
        *, deprecated,
        renamed: "rename(host:port:share:fromPath:toPath:overwrite:credentialProvider:makeTransport:)",
        message: "Use overwrite: (same meaning)."
    )
    public static func rename(
        host: String,
        port: UInt16 = 445,
        share: String,
        fromPath: String,
        toPath: String,
        replaceIfExists: Bool,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws {
        try await rename(
            host: host,
            port: port,
            share: share,
            fromPath: fromPath,
            toPath: toPath,
            overwrite: replaceIfExists,
            credentialProvider: credentialProvider,
            makeTransport: makeTransport
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Throws: ``SMBError/invalidRecursion(_:)`` when `recursive` is true and `path` names the share root (`""`, `/` or `\`), dry runs included.
    ///   With `recursive` true, the server decides whether `path` is a file or a directory; `directory` only saves a round trip.
    ///   A dry run opens `path` read-only to plan its contents, so it throws ``SMBError/notFound(status:operation:)`` for a missing
    ///   path, and it can throw an open error such as ``SMBError/accessDenied(status:operation:)``. A symbolic link at `path`
    ///   that the server follows is deleted as what it points to.
    ///   Without `recursive`, a directory that is not empty throws ``SMBError/directoryNotEmpty(status:operation:)`` and stays
    ///   as it was. A dry run without `recursive` sends nothing, so it reports such a directory as deleted.
    /// - Parameter operationTimeout: Deadline for connection, and the complete operation. See ``SMBOperationDeadline``.
    public static func delete(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        directory: Bool = false,
        recursive: Bool = false,
        continueOnError: Bool = false,
        dryRun: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        makeTransport: (@Sendable () -> SMBTransport)? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await withSession(host: host, port: port, share: share, credential: credential, timeout: timeout, makeTransport: makeTransport, retry: .never, operationName: "DELETE") { session, treeId in
                try await session.delete(
                    treeId: treeId,
                    path: path,
                    directory: directory,
                    recursive: recursive,
                    continueOnError: continueOnError,
                    dryRun: dryRun,
                    onAction: onAction
                )
            }
        }
    }

    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Throws: ``SMBError/invalidRecursion(_:)`` when `recursive` is true and `path` names the share root (`""`, `/` or `\`), dry runs included.
    ///   With `recursive` true, the server decides whether `path` is a file or a directory; `directory` only saves a round trip.
    ///   A dry run opens `path` read-only to plan its contents, so it throws ``SMBError/notFound(status:operation:)`` for a missing
    ///   path, and it can throw an open error such as ``SMBError/accessDenied(status:operation:)``. A symbolic link at `path`
    ///   that the server follows is deleted as what it points to.
    ///   Without `recursive`, a directory that is not empty throws ``SMBError/directoryNotEmpty(status:operation:)`` and stays
    ///   as it was. A dry run without `recursive` sends nothing, so it reports such a directory as deleted.
    public static func delete(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        directory: Bool = false,
        recursive: Bool = false,
        continueOnError: Bool = false,
        dryRun: Bool = false,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() },
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try await delete(
            host: host,
            port: port,
            share: share,
            path: path,
            directory: directory,
            recursive: recursive,
            continueOnError: continueOnError,
            dryRun: dryRun,
            credential: try await credentialProvider(),
            makeTransport: makeTransport,
            onAction: onAction
        )
    }

    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Throws: ``SMBError/invalidRecursion(_:)`` when `recursive` is true and `path` names the share root (`""`, `/` or `\`), dry runs included.
    ///   With `recursive` true, the server decides whether `path` is a file or a directory; `directory` only saves a round trip.
    ///   A dry run opens `path` read-only to plan its contents, so it throws ``SMBError/notFound(status:operation:)`` for a missing
    ///   path, and it can throw an open error such as ``SMBError/accessDenied(status:operation:)``. A symbolic link at `path`
    ///   that the server follows is deleted as what it points to.
    ///   Without `recursive`, a directory that is not empty throws ``SMBError/directoryNotEmpty(status:operation:)`` and stays
    ///   as it was. A dry run without `recursive` sends nothing, so it reports such a directory as deleted.
    /// - Parameter operationTimeout: Deadline for credential resolution, connection, and the complete operation. See ``SMBOperationDeadline``.
    public static func delete(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        directory: Bool = false,
        recursive: Bool = false,
        continueOnError: Bool = false,
        dryRun: Bool = false,
        credentialProvider: @escaping SMBCredentialProvider,
        operationTimeout: Duration?,
        makeTransport: @Sendable @escaping () -> SMBTransport = { SMBClient.makeDefaultTransport() },
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await delete(
                host: host,
                port: port,
                share: share,
                path: path,
                directory: directory,
                recursive: recursive,
                continueOnError: continueOnError,
                dryRun: dryRun,
                credential: try await credentialProvider(),
                makeTransport: makeTransport,
                onAction: onAction
            )
        }
    }

    // Reads any `nameCollision` as "already there", while `copyDirectory` (`SMBSession+Operations.swift`) reuses the directory
    // only with `overwrite` and skips it with `skipExisting`, and the CLI's `RemoteParentDirectoryMaker` stats the name and stops if it is a file.
    // Make them one operation when the session layer gets a shared directory-creation step (issue 146).
    @discardableResult
    private static func createDirectoryIfNeeded(client: SMBClientSession, path: String) async throws -> Bool {
        do {
            try await client.makeDirectory(path: path)
            return true
        } catch SMBError.nameCollision {
            return false
        }
    }

}

/// Whether `SMBClient.withSession` runs the operation again on a new connection after a connection loss. A connect
/// that never succeeded is not a loss (`connectFailed`, issue 191) and is never run again.
///
/// An operation that hands data to a caller callback (`onEntry`, `onChunk`) has to pick
/// `.onConnectionLossBeforeDelivery`: a second attempt starts from the beginning, so it would hand the
/// caller the same data twice and still return normally (issue 123). `onProgress` is not data.
enum SMBOneShotRetry {
    case never
    case onConnectionLoss
    case onConnectionLossBeforeDelivery(hasDelivered: @Sendable () -> Bool)

    var reconnectsAfterConnectionLoss: Bool {
        switch self {
        case .never:
            false
        case .onConnectionLoss, .onConnectionLossBeforeDelivery:
            true
        }
    }

    var hasDeliveredData: Bool {
        switch self {
        case .never, .onConnectionLoss:
            false
        case let .onConnectionLossBeforeDelivery(hasDelivered):
            hasDelivered()
        }
    }
}

/// An error a caller's callback threw, on its way through SMBee to the catch that classifies the failure of the operation.
/// It is the caller's and says nothing about the connection, even when its type is a connection loss, so that catch returns
/// `underlying` as it is, without a reconnect, a retry or a `oneShotConnectionLost` warning (issues 262, 265; the credential
/// provider a watch calls to reconnect is marked the same way, 267). It is the
/// error that is marked, not the call: a real loss that ends the operation after the callback threw (the READ window ranks a
/// session failure above a callback's error) arrives without the mark and is still reported as a loss.
struct SMBCallerCallbackError: Error {
    let underlying: any Error

    static func marking<Value>(
        _ callback: @escaping @Sendable (Value) async throws -> Void
    ) -> @Sendable (Value) async throws -> Void {
        { value in
            do {
                try await callback(value)
            } catch {
                throw SMBCallerCallbackError(underlying: error)
            }
        }
    }

    /// The caller's error that `error` carries, or nil when `error` is not marked.
    static func callerError(in error: any Error) -> (any Error)? {
        (error as? SMBCallerCallbackError)?.underlying
    }
}

/// A closure an operation hands its values to, with whose it is. The internal operations that take a closure from a public
/// entry take it as this type, so an entry names the owner instead of remembering to mark the closure (issue 271).
enum SMBDelivery<Value>: Sendable {
    /// The caller's closure: its errors carry `SMBCallerCallbackError`.
    case caller(@Sendable (Value) async throws -> Void)
    /// The caller's closure on a path with no catch that classifies the failure, so its errors are not marked: the session
    /// and tree `withDirectoryStream` (issue 265 left them so).
    case callerUnclassified(@Sendable (Value) async throws -> Void)
    /// SMBee's own closure (a collector, a download sink, a resume comparison): not marked, and READ calls it inline.
    case library(@Sendable (Value) async throws -> Void)

    /// The closure to call. On these paths the mark is added here and nowhere else (the prefix read's sink, which only
    /// ever holds a caller's closure, marks in `prefixRead`); a second `marking` would wrap the error twice and hand the
    /// caller an `SMBCallerCallbackError`.
    var callable: @Sendable (Value) async throws -> Void {
        switch self {
        case let .caller(closure):
            SMBCallerCallbackError.marking(closure)
        case let .callerUnclassified(closure), let .library(closure):
            closure
        }
    }

    /// Whether READ runs the closure on the session's executor (see `Callbacks`); SMBee's own closures run inline.
    var isCallerClosure: Bool {
        if case .library = self { false } else { true }
    }
}

final class SMBOneShotDelivery: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false

    var hasStarted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return started
    }

    func markStarted() {
        lock.lock()
        started = true
        lock.unlock()
    }
}

extension Error {
    /// A raw transport loss that a one-shot call retries on a fresh connection and a stream reports as
    /// `SMBError.connectionLost` once it has yielded. A loss SMBee already wrapped (`.connectionLost`) is not raw.
    var isSMBConnectionLoss: Bool {
        switch SMBFailureKind(self) {
        case .transportClosed, .transportTimedOut:
            return true
        // A connect that never succeeded is not a loss: it is neither retried nor wrapped (issue 191). Trying again at
        // once rarely helps an address that refused or could not be reached, and doubles the wait of a timeout.
        case .invalidAddress, .connectFailed, .connectionLost, .shareUnavailable, .treeUnavailable, .cleanupFailed,
             .cancelledStatus, .authentication, .notFound, .operationFailed, .cancellation, .unclassified:
            return false
        }
    }
}

actor SMBDfsReferralCache {
    struct Key: Hashable {
        let host: String
        let port: UInt16
        let path: String
        let credentialIdentity: String
        // A referral fetched over a connection that did not meet a stricter policy must not
        // answer a lookup made under that policy.
        let securityPolicy: SMBSecurityPolicy

        init(host: String, port: UInt16, path: String, credential: SMBCredential, securityPolicy: SMBSecurityPolicy) {
            self.host = host.lowercased()
            self.port = port
            self.path = path.lowercased()
            self.securityPolicy = securityPolicy
            if credential.isAnonymous {
                credentialIdentity = "anonymous"
            } else {
                let mechanism = credential.ntHash == nil ? "password" : "nt-hash"
                credentialIdentity = "\(mechanism):\(credential.domain.lowercased()):\(credential.username.lowercased())"
            }
        }
    }

    private struct Entry {
        let referral: SMBDfsReferralResult
        let expiresAt: Date
    }

    /// The server chooses the TTL (MS-DFSC 2.2.5.x `TimeToLive`, up to 2^32-1 seconds), and the cache is shared by the whole
    /// process. A server that answers with a huge TTL would otherwise keep its referral, and the target it names, for every
    /// later lookup with the same key until the process exits (issue 131 L8, issue 169). Half an hour is the TTL Windows
    /// gives a link by default; lower the cap if a referral must be re-read sooner.
    static let defaultMaximumTTL: TimeInterval = 30 * 60

    private let maximumEntries: Int
    private let maximumTTL: TimeInterval
    private let now: @Sendable () -> Date
    private var entries: [Key: Entry] = [:]

    init(
        maximumEntries: Int = 256,
        maximumTTL: TimeInterval = SMBDfsReferralCache.defaultMaximumTTL,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        precondition(maximumEntries > 0)
        precondition(maximumTTL > 0)
        self.maximumEntries = maximumEntries
        self.maximumTTL = maximumTTL
        self.now = now
    }

    func get(_ key: Key) -> SMBDfsReferralResult? {
        guard let entry = entries[key] else { return nil }
        guard entry.expiresAt > now() else {
            entries.removeValue(forKey: key)
            return nil
        }
        return entry.referral
    }

    func put(_ referral: SMBDfsReferralResult, for key: Key, ttl: UInt32) {
        let now = now()
        entries = entries.filter { $0.value.expiresAt > now }
        if entries[key] == nil, entries.count >= maximumEntries,
           let evictionKey = entries.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key {
            entries.removeValue(forKey: evictionKey)
        }
        entries[key] = Entry(referral: referral, expiresAt: now.addingTimeInterval(min(TimeInterval(ttl), maximumTTL)))
    }

    var countForTesting: Int { entries.count }
}
