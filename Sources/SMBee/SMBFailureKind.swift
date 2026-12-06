/// What an error says about the connection (issue 139). The policies (`Error.isSMBConnectionLoss`,
/// `SMBClientSession.isReconnectable`, `Error.isExpectedDuringCleanup`, `SMBCLIExitCode.code(for:)`) each decide from
/// this one value with their own switch, so a new case makes every one of them choose.
package enum SMBFailureKind: Equatable, Sendable {
    /// `SMBTransportError.connectionClosed` / `.socketFailure`, raw from a session.
    case transportClosed
    /// `SMBTransportError.timedOut`: a request or `SMBOperationDeadline` ran out of time. A connect that ran out of time
    /// is `.connectFailed`.
    case transportTimedOut
    /// `SMBTransportError.invalidAddress`: the host name did not resolve.
    case invalidAddress
    /// `SMBTransportError.connectFailed`: the connection was never established (issue 191).
    case connectFailed
    /// `SMBError.connectionLost` / `.transport`: SMBee already reported the loss as its own error.
    case connectionLost
    /// `SMBError.networkNameDeleted`: the server dropped the share or the tree connect.
    case shareUnavailable
    case treeUnavailable
    case cleanupFailed
    /// `SMBError.cancelled`: STATUS_CANCELLED from the few calls that map the status themselves. Most calls turn
    /// STATUS_CANCELLED into `CancellationError` (`SMBErrorMapper.throwIfFailure`), which is `.cancellation`.
    case cancelledStatus
    case authentication
    case notFound
    /// The other `SMBError` cases: the server refused the operation itself.
    case operationFailed
    /// `CancellationError`: the caller cancelled, or the server answered STATUS_CANCELLED through
    /// `SMBErrorMapper.throwIfFailure`.
    case cancellation
    /// Any other error, from outside SMBee or SMBee's own `SMBCodecError` (a reply it could not parse).
    case unclassified

    package init(_ error: Error) {
        switch error {
        case let transportError as SMBTransportError:
            self.init(transportError)
        case let smbError as SMBError:
            self.init(smbError)
        case is CancellationError:
            self = .cancellation
        default:
            self = .unclassified
        }
    }

    init(_ error: SMBTransportError) {
        switch error {
        case .connectionClosed, .socketFailure:
            self = .transportClosed
        case .timedOut:
            self = .transportTimedOut
        case .invalidAddress:
            self = .invalidAddress
        case .connectFailed:
            self = .connectFailed
        }
    }

    init(_ error: SMBError) {
        switch error {
        case .connectionLost, .transport:
            self = .connectionLost
        case .networkNameDeleted:
            self = .shareUnavailable
        case .treeUnavailable:
            self = .treeUnavailable
        case .cleanupFailed:
            self = .cleanupFailed
        case .cancelled:
            self = .cancelledStatus
        case .logonFailure, .accessDenied:
            self = .authentication
        case .notFound:
            self = .notFound
        case .sharingViolation, .nameCollision, .directoryNotEmpty, .fileIsADirectory, .notADirectory, .diskFull,
             .objectNameInvalid, .endOfFile, .lockConflict, .unsupported, .protocolError, .invalidRecursion,
             .recursiveOperationIncomplete, .securityPolicyNotMet:
            self = .operationFailed
        }
    }
}
