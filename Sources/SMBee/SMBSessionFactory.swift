extension SMBClient {
    /// Builds every production `SMBSession`. The parameters have no defaults on purpose: a session built
    /// without a request timeout waits for a response forever when the server goes silent without a RST
    /// (issue 124: the one-shot APIs were left out of `defaultRequestTimeout` this way). The SwiftLint rule
    /// `no_direct_smb_session_init` keeps `SMBSession(` out of the other files in Sources.
    static func makeSession(
        host: String,
        port: UInt16,
        credential: SMBCredential,
        transport: SMBTransport,
        securityPolicy: SMBSecurityPolicy,
        requestTimeout: Duration?,
        sessionTime: SMBSessionMonotonicTime,
        requestTimeoutSleeper: (@Sendable (Duration) async throws -> Void)?
    ) -> SMBSession {
        SMBSession(
            host: host,
            port: port,
            credential: credential,
            transport: transport,
            securityPolicy: securityPolicy,
            requestTimeout: requestTimeout,
            sessionTime: sessionTime,
            requestTimeoutSleeper: requestTimeoutSleeper
        )
    }

    /// The session of a one-shot API (`withSession`, `listShares`, `lookupSIDs`). Their public signatures
    /// take no request timeout or security policy (docs/api-stability.md; the policy scope is issue 118),
    /// so they use `defaultRequestTimeout` and the policy that accepts what the server negotiates.
    static func makeOneShotSession(
        host: String,
        port: UInt16,
        credential: SMBCredential,
        transport: SMBTransport
    ) -> SMBSession {
        makeSession(
            host: host,
            port: port,
            credential: credential,
            transport: transport,
            securityPolicy: SMBSecurityPolicy(),
            requestTimeout: defaultRequestTimeout,
            sessionTime: SMBOneShotSessionTestOverride.sessionTime ?? .production(),
            requestTimeoutSleeper: nil
        )
    }
}

/// Lets a test advance the clock of a one-shot session past `defaultRequestTimeout` without waiting for it.
/// The request timer compares the response deadline with this clock, so replacing only the sleeper would
/// re-arm the timer. The one-shot APIs take no clock parameter, the same reason `SMBTransportTestOverride`
/// exists. A test that sets it resets it to nil with `defer`.
enum SMBOneShotSessionTestOverride {
    nonisolated(unsafe) static var sessionTime: SMBSessionMonotonicTime?
}
