import Foundation

public struct SMBRecursiveFailure: Equatable, Sendable {
    public let path: String
    public let message: String
    /// The originating SMB failure, when available. Message-only and non-SMB failures retain nil.
    public let error: SMBError?
    /// The error the item failed with, of any type (`SMBTransportError.timedOut` for an item that ran out of its
    /// per-item time limit, for example). Nil for a failure made with `init(path:message:)`. `==` does not compare it.
    public let underlying: (any Error)?

    public init(path: String, message: String) {
        self.path = path
        self.message = message
        self.error = nil
        self.underlying = nil
    }

    public init(path: String, error: any Error) {
        self.path = path
        self.message = String(describing: error)
        self.error = error as? SMBError
        self.underlying = error
    }

    public static func == (lhs: SMBRecursiveFailure, rhs: SMBRecursiveFailure) -> Bool {
        lhs.path == rhs.path && lhs.message == rhs.message && lhs.error == rhs.error
    }
}

public struct SMBRecursiveAction: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case copy
        case upload
        case download
        case delete
        case mkdir
        case skip
    }

    public let kind: Kind
    /// Where the action happened. A download names the local file or directory (an absolute POSIX path); an upload,
    /// a copy or a delete names the remote one (an SMB path from the share root). `mkdir` and `skip` follow the operation.
    public let path: String
    /// The same entry as an SMB path relative to the operation's root (`dir\file.txt`; `""` for the root itself), for
    /// every kind and operation.
    public let relativePath: String

    public init(kind: Kind, path: String, relativePath: String) {
        self.kind = kind
        self.path = path
        self.relativePath = relativePath
    }

    /// Kept for source compatibility (issue 154). An action built here has an empty `relativePath`; the library's own
    /// actions always set it.
    public init(kind: Kind, path: String) {
        self.init(kind: kind, path: path, relativePath: "")
    }
}

final class SMBRecursiveFailureCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SMBRecursiveFailure] = []

    func record(path: String, error: Error) {
        lock.lock()
        storage.append(SMBRecursiveFailure(path: path, error: error))
        lock.unlock()
    }

    var failures: [SMBRecursiveFailure] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func throwIfNeeded() throws {
        let failures = failures
        if !failures.isEmpty {
            throw SMBError.recursiveOperationIncomplete(failures: failures)
        }
    }

    /// How the items of a recursive operation reach the server.
    enum ItemConnection {
        /// Every item runs on the operation's session (`copyDirectory`, `deleteRecursively`).
        case sharedSession
        /// Every file opens its own connection (the one-shot `downloadDirectory` / `uploadDirectory`, issue 126).
        case perItem
    }

    /// The one catch for an item of a recursive operation (issue 190). Under `continueOnError` it records what failed only
    /// that item and goes on; a cancellation, or on a shared session a failure after which the session or the share cannot
    /// serve the next item, ends the whole operation instead of being recorded once per remaining item.
    func recordItemFailure(_ error: Error, path: String, continueOnError: Bool, connection: ItemConnection) throws {
        if error is SMBRecursiveItemTimedOut {
            guard continueOnError else { throw SMBTransportError.timedOut }
            record(path: path, error: SMBTransportError.timedOut)
            return
        }
        guard continueOnError, !Self.endsTheOperation(error, connection: connection) else { throw error }
        record(path: path, error: error)
    }

    static func endsTheOperation(_ error: Error, connection: ItemConnection) -> Bool {
        let kind = SMBFailureKind(error)
        if kind == .cancellation {
            return true
        }
        switch connection {
        // The next file connects again, so a lost or refused connection is recorded against one file until issue 126
        // decides whether a per-file run stops or reconnects after a loss.
        case .perItem:
            return false
        case .sharedSession:
            switch kind {
            // A request that timed out closes the session, and `operationTimeout` covers the whole operation. Only the
            // per-item deadline is recorded, and it arrives as `SMBRecursiveItemTimedOut`.
            case .transportClosed, .transportTimedOut, .invalidAddress, .connectFailed, .connectionLost, .shareUnavailable,
                 .treeUnavailable, .cancellation:
                return true
            case .cleanupFailed, .cancelledStatus, .authentication, .notFound, .operationFailed, .unclassified:
                return false
            }
        }
    }
}

/// `perFileTimeout` ran out for one item. It does not leave SMBee: ``SMBRecursiveFailureCollector/recordItemFailure(_:path:continueOnError:connection:)``
/// records or throws it as `SMBTransportError.timedOut`, the error `docs/api-stability.md` promises for a timeout.
struct SMBRecursiveItemTimedOut: Error {}
