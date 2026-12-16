import Foundation

// The waits of the M1 / M2 characterization tests (`SMBeeWireCharacterizationTests`, `SMBeePendingResponseStateTests`),
// which were copied into both files under a prefix each (issue 220 記録 3). They poll with `Task.yield` up to a count
// rather than a clock: re-basing them on `SMBContinuationCountBarrier` was declined in issue 220 (外した候補 2).

let smbYieldPollLimit = 50_000

struct SMBYieldPollTimeout: Error, CustomStringConvertible {
    let label: String

    var description: String {
        "condition '\(label)' did not become true"
    }
}

/// The first result stored wins.
final class SMBTaskResultBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Result<Value, Error>?

    var result: Result<Value, Error>? {
        lock.withLock { storage }
    }

    func store(_ result: Result<Value, Error>) {
        lock.withLock {
            if storage == nil {
                storage = result
            }
        }
    }
}

func smbStartTask<Value: Sendable>(
    _ operation: @escaping @Sendable () async throws -> Value
) -> (Task<Void, Never>, SMBTaskResultBox<Value>) {
    let result = SMBTaskResultBox<Value>()
    let task = Task { @Sendable in
        do {
            result.store(.success(try await operation()))
        } catch {
            result.store(.failure(error))
        }
    }
    return (task, result)
}

func smbYieldUntil(
    _ label: String,
    _ condition: @escaping @Sendable () -> Bool
) async throws {
    for _ in 0..<smbYieldPollLimit {
        if condition() {
            return
        }
        try Task.checkCancellation()
        await Task.yield()
    }
    throw SMBYieldPollTimeout(label: label)
}

func smbYieldForResult<Value: Sendable>(
    _ label: String,
    _ result: SMBTaskResultBox<Value>
) async throws -> Result<Value, Error> {
    for _ in 0..<smbYieldPollLimit {
        if let value = result.result {
            return value
        }
        try Task.checkCancellation()
        await Task.yield()
    }
    throw SMBYieldPollTimeout(label: label)
}
