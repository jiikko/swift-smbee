import Foundation

// Readable descriptions (issue 222). Only `errorDescription` is added: `String(describing:)` keeps the case dump, which
// logs and tests match on. Each description keeps every associated value, so a search for a value still finds it, except
// `recursiveOperationIncomplete`, which gives the count: each failure has its own path and error to describe.

extension SMBError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .notFound(status, operation):
            Self.serverRefusal("The file or directory does not exist", status: status, operation: operation)
        case let .accessDenied(status, operation):
            Self.serverRefusal("Access was denied", status: status, operation: operation)
        case let .sharingViolation(status, operation):
            Self.serverRefusal("The file is open elsewhere in a way that blocks this", status: status, operation: operation)
        case let .nameCollision(status, operation):
            Self.serverRefusal("The name already exists", status: status, operation: operation)
        case let .directoryNotEmpty(status, operation):
            Self.serverRefusal("The directory is not empty", status: status, operation: operation)
        case let .fileIsADirectory(status, operation):
            Self.serverRefusal("The path is a directory", status: status, operation: operation)
        case let .notADirectory(status, operation):
            Self.serverRefusal("The path is not a directory", status: status, operation: operation)
        case let .diskFull(status, operation):
            Self.serverRefusal("The share has no space left", status: status, operation: operation)
        case let .networkNameDeleted(status, operation):
            Self.serverRefusal("The server no longer offers the share", status: status, operation: operation)
        case let .logonFailure(status, operation):
            Self.serverRefusal("The server rejected the user name or password", status: status, operation: operation)
        case let .objectNameInvalid(status, operation):
            Self.serverRefusal("The server does not accept the name", status: status, operation: operation)
        case let .endOfFile(status, operation):
            Self.serverRefusal("The server reported the end of the file", status: status, operation: operation)
        case let .lockConflict(status, operation):
            Self.serverRefusal("A byte-range lock conflicts", status: status, operation: operation)
        case let .cancelled(status, operation):
            Self.serverRefusal("The server cancelled the request", status: status, operation: operation)
        case let .unsupported(status, operation):
            Self.serverRefusal("The server returned a status SMBee does not map", status: status, operation: operation)
        case let .connectionLost(operation):
            "The connection was lost during \(operation)"
        case let .transport(detail):
            "Transport failure: \(detail)"
        case let .protocolError(detail):
            "The server's reply broke the protocol: \(detail)"
        case let .invalidRecursion(detail):
            "The recursive operation was refused: \(detail)"
        case let .recursiveOperationIncomplete(failures):
            "The recursive operation did not finish: \(failures.count) path(s) failed"
        case let .treeUnavailable(treeId, operation):
            "The share's tree connect (tree \(treeId)) is no longer usable for \(operation)"
        case let .cleanupFailed(resource, underlying):
            "Cleaning up \(resource) failed: \(underlying)"
        case let .securityPolicyNotMet(detail):
            "The connection does not meet the security policy: \(detail)"
        }
    }

    private static func serverRefusal(_ text: String, status: UInt32, operation: String) -> String {
        "\(text) (\(operation): \(SMB2Status.text(status)))"
    }
}

/// The sentence a person reads for an error: inside another error's text (`cleanupFailed`'s `underlying`) and in smbcli's
/// output. The readable description where there is one, the case dump otherwise. Warnings keep the dump (issue 302).
package func smbReadableDescription(of error: any Error) -> String {
    (error as? LocalizedError)?.errorDescription ?? String(describing: error)
}

extension SMBTransportError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .connectionClosed:
            "The connection was closed"
        case .invalidAddress:
            "The host name did not resolve to an address"
        case let .socketFailure(detail):
            "The connection failed: \(detail)"
        case .timedOut:
            "The operation timed out"
        case let .connectFailed(failure):
            "Could not connect: \(failure)"
        }
    }
}

extension SMBCodecError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .truncated:
            "A message ended before its fields did"
        case let .invalidValue(detail):
            detail
        case .localDestination(.alreadyExists):
            "local destination already exists"
        case .localDestination(.isDirectory):
            "local destination is a directory"
        case .localDestination(.resumeMismatch):
            "local resume prefix does not match remote file"
        }
    }
}
