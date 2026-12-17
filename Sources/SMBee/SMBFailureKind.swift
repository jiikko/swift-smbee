/// What an error says about the connection (issue 139). The policies (`Error.isSMBConnectionLoss`,
/// `SMBWatchReconnectPolicy.isSubscriptionFailureReconnectable` and `.isReconnectFailureRetryable`,
/// `Error.isExpectedDuringCleanup`, `SMBCLIExitCode.code(for:)`) each decide from this one value with their own switch,
/// so a new case makes every one of them choose.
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
    /// `SMBError.cancelled`, which SMBee does not produce. A server's STATUS_CANCELLED becomes `CancellationError`,
    /// which is `.cancellation`.
    case cancelledStatus
    case authentication
    case notFound
    /// The other `SMBError` cases: the server refused the operation itself.
    case operationFailed
    /// `CancellationError`: the caller cancelled, or the server answered STATUS_CANCELLED through
    /// `SMBErrorMapper.throwIfFailure`.
    case cancellation
    /// Any other error, from outside SMBee or SMBee's own `SMBCodecError` (invalid input, a malformed reply, or a failed consistency check).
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

    private static let accountStatuses: Set<UInt32> = [
        SMB2Status.accountRestriction, SMB2Status.passwordExpired, SMB2Status.accountDisabled, SMB2Status.accountExpired,
        SMB2Status.passwordMustChange, SMB2Status.accountLockedOut
    ]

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
        // Statuses SMBee has no case of their own for, which a user still reads as "not found" and "cannot log on"
        // (issue 223, measured against Samba). They are decided here and not by smbcli alone, so the public
        // `SMBCLIExitCode.code(for:)` and smbcli's exit agree (issue 139); the other policies give these the same answer
        // as `.operationFailed`. `SMBDfsResolver.isReadAsNotDFS` also reads this mapping: a status taken out of
        // `.operationFailed` here is no longer read as "not DFS" unless it is in `SMBDfsResolver.nonDFSStatuses` (issue 150).
        case .unsupported(status: SMB2Status.badNetworkName, operation: _):
            self = .notFound
        case let .unsupported(status, _) where Self.accountStatuses.contains(status):
            self = .authentication
        // The server no longer knows the session: only a new session goes on, so a watch reconnects and smbcli exits
        // as for a lost connection (issue 181).
        case .unsupported(status: SMB2Status.userSessionDeleted, operation: _),
             .unsupported(status: SMB2Status.networkSessionExpired, operation: _):
            self = .connectionLost
        case .sharingViolation, .nameCollision, .directoryNotEmpty, .fileIsADirectory, .notADirectory, .diskFull,
             .objectNameInvalid, .endOfFile, .lockConflict, .unsupported, .protocolError, .invalidRecursion,
             .recursiveOperationIncomplete, .securityPolicyNotMet:
            self = .operationFailed
        }
    }
}
