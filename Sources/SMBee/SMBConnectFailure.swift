import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Why a connection was never established (``SMBTransportError/connectFailed(_:)``, issue 191): the name did not resolve
/// for a reason other than an unknown host, or no address accepted the connection.
public struct SMBConnectFailure: Error, Equatable, Sendable, CustomStringConvertible {
    /// What went wrong, for deciding what to do. New cases may be added; switch with a fallback branch.
    public enum Reason: Equatable, Sendable {
        /// An address refused the connection: the host is up, nothing listens on the port.
        case refused
        /// The connect timeout ran out.
        case timedOut
        /// No route to the host or its network.
        case unreachable
        /// The resolver could not answer: a temporary failure (`EAI_AGAIN`) or a failure of the resolver itself (`EAI_FAIL`).
        /// An unknown host is ``SMBTransportError/invalidAddress``.
        case nameResolution
        /// This machine ran out of something the connect needs: descriptors, buffers, memory, local ports.
        case localResources
        /// The system did not let this process connect, such as a sandbox or a firewall.
        case notPermitted
        case other
    }

    /// One system call that failed while connecting. For diagnostics: the values come from the platform and differ
    /// between platforms.
    public struct Attempt: Equatable, Sendable {
        /// The call, such as `getaddrinfo`, `socket` or `connect`.
        public let operation: String
        /// What the call returned: `errno`, or the `getaddrinfo` code for `getaddrinfo`. nil when there is none.
        public let code: Int32?

        public init(operation: String, code: Int32?) {
            self.operation = operation
            self.code = code
        }
    }

    public let reason: Reason
    /// The calls that failed, in order. Empty when the transport reported no call, as a custom transport may.
    public let attempts: [Attempt]
    /// What the transport said, when it said it as text. Not for parsing.
    public let detail: String?

    public init(reason: Reason, attempts: [Attempt] = [], detail: String? = nil) {
        self.reason = reason
        self.attempts = attempts
        self.detail = detail
    }

    public var description: String {
        var text = "connect failed (\(reason))"
        if !attempts.isEmpty {
            let calls = attempts.map { attempt in
                attempt.code.map { "\(attempt.operation): \($0)" } ?? attempt.operation
            }
            text += ": " + calls.joined(separator: ", ")
        }
        if let detail { text += ": " + detail }
        return text
    }
}

extension SMBConnectFailure.Reason {
    /// The reason one failed call gives, by its `errno`.
    init(errno code: Int32) {
        switch code {
        case ECONNREFUSED:
            self = .refused
        case ETIMEDOUT:
            self = .timedOut
        case EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ENETDOWN:
            self = .unreachable
        // EADDRNOTAVAIL and EAGAIN from connect(2) mean that no local port was left (Linux).
        case EMFILE, ENFILE, ENOBUFS, ENOMEM, EADDRNOTAVAIL, EAGAIN:
            self = .localResources
        case EPERM, EACCES:
            self = .notPermitted
        default:
            self = .other
        }
    }

    /// The reason for a connect that tried every address. A timeout stops the connect at that address and wins
    /// (`stoppedByTimeout`), so a caller that waited out its timeout is not told the first address refused.
    init(summarizing reasons: [SMBConnectFailure.Reason], stoppedByTimeout: Bool) {
        if stoppedByTimeout {
            self = .timedOut
            return
        }
        let order: [SMBConnectFailure.Reason] = [.refused, .unreachable, .notPermitted, .localResources]
        self = order.first(where: reasons.contains) ?? .other
    }
}

extension SMBTransportError {
    /// What a session or a probe throws for a failed `SMBTransport.connect` (issue 191), so that every transport's
    /// "never connected" reads the same, apart from losing an established connection and from an operation deadline.
    ///
    /// `connectionClosed` stays as it is: a transport throws it when it is closed during the connect, which this cannot
    /// tell from a failure (a factory may hand out one transport that the caller closes). Errors of other types, such as
    /// `NWError` (issue 148) or a custom transport's own, stay too.
    static func normalizingConnectError(_ error: Error) -> Error {
        if Task.isCancelled { return CancellationError() }
        switch error as? SMBTransportError {
        case .timedOut:
            return SMBTransportError.connectFailed(SMBConnectFailure(reason: .timedOut))
        case let .socketFailure(detail):
            return SMBTransportError.connectFailed(SMBConnectFailure(reason: .other, detail: detail))
        case .connectionClosed, .invalidAddress, .connectFailed, nil:
            return error
        }
    }
}
