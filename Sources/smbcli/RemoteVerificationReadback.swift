import SMBee

/// Reads the remote side of `--verify`, each call under the operation deadline. A recursive transfer verifies every file
/// on one session (`withRemoteVerifySession`, issue 203); a single file uses one-shot connections.
struct RemoteVerifyReader: Sendable {
    let stat: @Sendable (String) async throws -> SMBFileStat
    let sha256Hex: @Sendable (String) async throws -> String

    static func oneShot(endpoint: SMBURLParser.ReadURL, credential: SMBCredential, transport: TransportOptions) -> RemoteVerifyReader {
        RemoteVerifyReader(
            stat: { path in
                try await transport.withOperationDeadline {
                    try await SMBee.stat(
                        host: endpoint.host,
                        port: endpoint.port,
                        credential: credential,
                        share: endpoint.share,
                        path: path,
                        timeout: transport.duration
                    )
                }
            },
            sha256Hex: { path in
                try await transport.withOperationDeadline {
                    try await SMBTransferVerification.remoteSHA256Hex(
                        host: endpoint.host,
                        port: endpoint.port,
                        credential: credential,
                        share: endpoint.share,
                        path: path,
                        timeout: transport.duration
                    )
                }
            }
        )
    }
}

func withRemoteVerifySession<T: Sendable>(
    endpoint: SMBURLParser.ReadURL,
    credential: SMBCredential,
    transport: TransportOptions,
    _ body: (RemoteVerifyReader) async throws -> T
) async throws -> T {
    let connection = try await transport.withOperationDeadline {
        try await RemoteVerifyConnection(transport: transport) {
            try await SMBClient.connect(
                host: endpoint.host,
                port: endpoint.port,
                share: endpoint.share,
                credential: credential,
                timeout: transport.duration
            )
        }
    }
    return try await connection.withReader(body)
}

/// The connection owns the deadline and lifetime of the recursive reader, not the traversal or its verification policy.
private actor RemoteVerifyConnection {
    private let transport: TransportOptions
    private let connect: @Sendable () async throws -> SMBClientSession
    private var session: SMBClientSession

    init(transport: TransportOptions, connect: @escaping @Sendable () async throws -> SMBClientSession) async throws {
        self.transport = transport
        self.connect = connect
        session = try await connect()
    }

    // Start the deadline before actor admission. A reconnect and its retry share the same check's time budget.
    private nonisolated func read<T: Sendable>(_ operation: @escaping @Sendable (SMBClientSession) async throws -> T) async throws -> T {
        try await transport.withOperationDeadline { try await self.run(operation) }
    }

    nonisolated func withReader<T: Sendable>(_ body: (RemoteVerifyReader) async throws -> T) async throws -> T {
        let reader = RemoteVerifyReader(
            stat: { path in
                try await self.read { try await $0.stat(path: path) }
            },
            sha256Hex: { path in
                try await self.read { try await SMBTransferVerification.remoteSHA256Hex(session: $0, path: path) }
            }
        )
        do {
            let result = try await body(reader)
            await close()
            return result
        } catch {
            await close()
            throw error
        }
    }

    // As for one-shot reads, only lost transport or transport timeout is retried, and only once (issue 203).
    // For example, hashing a large local file can outlast the server's idle timeout between remote checks.
    private func run<T: Sendable>(_ body: @Sendable (SMBClientSession) async throws -> T) async throws -> T {
        do {
            return try await body(session)
        } catch where Self.isConnectionLoss(error) {
            await session.close()
            session = try await connect()
            return try await body(session)
        }
    }

    private func close() async {
        await session.close()
    }

    private static func isConnectionLoss(_ error: Error) -> Bool {
        switch SMBFailureKind(error) {
        case .transportClosed, .transportTimedOut:
            true
        case .invalidAddress, .connectFailed, .connectionLost, .shareUnavailable, .treeUnavailable, .cleanupFailed,
             .cancelledStatus, .authentication, .notFound, .operationFailed, .cancellation, .unclassified:
            false
        }
    }
}
