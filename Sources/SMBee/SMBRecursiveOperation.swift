import Foundation

public struct SMBRecursiveFailure: Equatable, Sendable {
    public let path: String
    public let message: String
    /// The originating SMB failure, when available. Message-only and non-SMB failures retain nil.
    public let error: SMBError?

    public init(path: String, message: String) {
        self.path = path
        self.message = message
        self.error = nil
    }

    public init(path: String, error: any Error) {
        self.path = path
        self.message = String(describing: error)
        self.error = error as? SMBError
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
}
