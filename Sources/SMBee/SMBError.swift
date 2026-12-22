/// The resource whose cleanup attempt failed. File IDs are scoped to their Tree.
public enum SMBCleanupFailureResource: Equatable, Sendable {
    case file(treeId: UInt32, fileId: [UInt8])
    case tree(treeId: UInt32)
    // Kept for source compatibility until 1.0 (issue 193): a consumer's exhaustive switch may list it.
    @available(*, deprecated, message: "SMBee never reports a session cleanup failure; only .file and .tree are thrown.")
    case session
}

/// `operation` names what failed, for messages and logs; do not parse it. A case that carries a server `status` names the
/// wire request (`CREATE`, `SET_INFO rename`, the RPC `LsarLookupSids`). `connectionLost` names the public call in
/// upper snake case (`UPLOAD`, `COPY_DIRECTORY`), or `SESSION` when the session itself is gone; the
/// `one_shot_connection_lost` warning carries the same name. `treeUnavailable` names the wire request that was refused
/// (`CREATE`, `READ`, `QUERY_INFO`) or the call that the tree handle refused (`WITH_TREE`, `LIST`).
public enum SMBError: Error, Equatable, Sendable {
    /// A FILE_CREATE of a file found its name taken: by a file (`nameCollision`) or, on Samba, by a directory
    /// (`fileIsADirectory`, measured on 4.19, 2026-12-09). Only for a CREATE whose source is not read through the same
    /// path, so that `fileIsADirectory` can only be about the destination.
    package var isTakenNameOnFileCreate: Bool {
        switch self {
        case .nameCollision, .fileIsADirectory: true
        default: false
        }
    }

    case notFound(status: UInt32, operation: String)
    case accessDenied(status: UInt32, operation: String)
    case sharingViolation(status: UInt32, operation: String)
    case nameCollision(status: UInt32, operation: String)
    case directoryNotEmpty(status: UInt32, operation: String)
    case fileIsADirectory(status: UInt32, operation: String)
    case notADirectory(status: UInt32, operation: String)
    case diskFull(status: UInt32, operation: String)
    case networkNameDeleted(status: UInt32, operation: String)
    case logonFailure(status: UInt32, operation: String)
    case objectNameInvalid(status: UInt32, operation: String)
    case endOfFile(status: UInt32, operation: String)
    case lockConflict(status: UInt32, operation: String)
    /// SMBee does not produce this case: a server `STATUS_CANCELLED`, in an SMB2 reply or in the result of an RPC call,
    /// becomes `CancellationError`. The case stays so that code matching on it keeps compiling.
    case cancelled(status: UInt32, operation: String)
    /// Any failure status that no other case maps, not only a feature the server lacks: a share name that does not exist
    /// (`STATUS_BAD_NETWORK_NAME`) and a disabled or locked account land here too. Read `status` to tell them apart.
    /// NetrShareEnum also puts its Win32 result (WERROR) in `status`.
    case unsupported(status: UInt32, operation: String)
    case connectionLost(operation: String)
    case transport(String)
    case protocolError(String)
    case invalidRecursion(String)
    case recursiveOperationIncomplete(failures: [SMBRecursiveFailure])
    /// A scoped Tree is closing or has been retired, so the operation was refused locally.
    /// This does not mean the shared SMB session or another Tree has failed.
    case treeUnavailable(treeId: UInt32, operation: String)
    /// A scoped cleanup request failed. `resource` identifies the File or Tree;
    /// `underlying` preserves the originating status or failure description.
    case cleanupFailed(resource: SMBCleanupFailureResource, underlying: String)
    /// The connection did not meet the `SMBSecurityPolicy` passed to `connect`, so it was closed.
    case securityPolicyNotMet(String)
}

enum SMBErrorMapper {
    /// For a status from a server, call `throwIfFailure(status:operation:)` first: a server STATUS_CANCELLED must
    /// become `CancellationError` (docs/api-stability.md, Error contract), and this function turns it into
    /// `SMBError.cancelled`, which SMBee does not produce.
    static func map(status: UInt32, operation: String) -> SMBError {
        switch status {
        case SMB2Status.objectNameNotFound, SMB2Status.objectPathNotFound:
            .notFound(status: status, operation: operation)
        case SMB2Status.accessDenied:
            .accessDenied(status: status, operation: operation)
        case SMB2Status.sharingViolation:
            .sharingViolation(status: status, operation: operation)
        case SMB2Status.objectNameCollision:
            .nameCollision(status: status, operation: operation)
        case SMB2Status.directoryNotEmpty:
            .directoryNotEmpty(status: status, operation: operation)
        case SMB2Status.fileIsADirectory:
            .fileIsADirectory(status: status, operation: operation)
        case SMB2Status.notADirectory:
            .notADirectory(status: status, operation: operation)
        case SMB2Status.diskFull:
            .diskFull(status: status, operation: operation)
        case SMB2Status.networkNameDeleted:
            .networkNameDeleted(status: status, operation: operation)
        case SMB2Status.logonFailure:
            .logonFailure(status: status, operation: operation)
        case SMB2Status.objectNameInvalid:
            .objectNameInvalid(status: status, operation: operation)
        case SMB2Status.endOfFile:
            .endOfFile(status: status, operation: operation)
        case SMB2Status.cancelled:
            .cancelled(status: status, operation: operation)
        case SMB2Status.fileLockConflict, SMB2Status.lockNotGranted, SMB2Status.rangeNotLocked:
            .lockConflict(status: status, operation: operation)
        default:
            .unsupported(status: status, operation: operation)
        }
    }

    static func throwIfFailure(status: UInt32, operation: String) throws {
        guard status == SMB2Status.success else {
            throw failure(status: status, operation: operation)
        }
    }

    /// The error `throwIfFailure` throws for a status other than success.
    static func failure(status: UInt32, operation: String) -> Error {
        status == SMB2Status.cancelled ? CancellationError() : map(status: status, operation: operation)
    }
}
