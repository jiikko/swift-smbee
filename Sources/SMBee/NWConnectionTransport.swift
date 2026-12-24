import Foundation

#if canImport(Network)
import Network

protocol NWConnectionTransportConnection: AnyObject, Sendable {
    var stateUpdateHandler: (@Sendable (NWConnection.State) -> Void)? { get set }

    func start(queue: DispatchQueue)
    func batch(_ body: () -> Void)
    func sendData(
        _ data: Data,
        contentContext: NWConnection.ContentContext,
        isComplete: Bool,
        completion: @escaping @Sendable (NWError?) -> Void
    )
    func receive(
        minimumIncompleteLength: Int,
        maximumLength: Int,
        completion: @escaping @Sendable (Data?, Bool, NWError?) -> Void
    )
    func cancel()
}

typealias NWConnectionTransportFactory = @Sendable (
    NWEndpoint.Host,
    NWEndpoint.Port,
    NWParameters
) -> any NWConnectionTransportConnection

/// An ``SMBTransport`` over Network.framework, on Apple platforms. ``POSIXSocketTransport`` is the one with a timeout.
public final class NWConnectionTransport: SMBTransport, @unchecked Sendable {
    // One connection per transport: close is terminal and a later connect is rejected
    // (issue 010 M3), so a frame queued for the old connection can never reach a new one.
    private let connectionSlot = SMBTransportConnectionSlot<any NWConnectionTransportConnection>()
    private let connectionFactory: NWConnectionTransportFactory
    private let queue = DispatchQueue(label: "dev.smbee.nwconnection")
    private let sendGate: NWConnectionSendGate

    public convenience init() {
        self.init(
            connectionFactory: { host, port, parameters in
                NWConnectionTransportConnectionAdapter(
                    NWConnection(host: host, port: port, using: parameters)
                )
            },
            queuedSendCountChanged: nil
        )
    }

    init(
        connectionFactory: @escaping NWConnectionTransportFactory,
        queuedSendCountChanged: (@Sendable (Int) -> Void)? = nil
    ) {
        self.connectionFactory = connectionFactory
        sendGate = NWConnectionSendGate(queuedSendCountChanged: queuedSendCountChanged)
    }

    public func connect(host: String, port: UInt16) async throws {
        try Task.checkCancellation()

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        let endpointPort = NWEndpoint.Port(rawValue: port)!
        let connection = connectionFactory(NWEndpoint.Host(host), endpointPort, parameters)
        guard connectionSlot.install(connection) else {
            connection.cancel()
            throw SMBTransportError.connectionClosed
        }

        let startGate = NWConnectStartGate()
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let resumer = NWContinuationResumer<Void>()
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            if resumer.resume(continuation, with: .success(())) {
                                connection.stateUpdateHandler = nil
                            }
                        case .failed(let error):
                            Self.failConnect(connection, with: error, continuation: continuation, resumer: resumer)
                        // Network.framework waits in `.waiting` for a refused port or an unknown name and retries until
                        // cancelled, so the connect never returns (measured on macOS 27, issue 148). For the other reasons
                        // (no route yet, a Local Network permission prompt) it connects once the reason goes away, so
                        // those keep waiting; nothing bounds that wait (not measured whether a denied permission ends it).
                        case .waiting(let error) where Self.failsWhileWaiting(error):
                            Self.failConnect(connection, with: error, continuation: continuation, resumer: resumer)
                        case .cancelled:
                            if resumer.resume(continuation, with: .failure(NWConnectionCancelled())) {
                                connection.stateUpdateHandler = nil
                            }
                        default:
                            break
                        }
                    }
                    if !startGate.start(connection, queue: queue),
                       resumer.resume(continuation, with: .failure(NWConnectionCancelled())) {
                        connection.stateUpdateHandler = nil
                    }
                }
            } onCancel: {
                startGate.cancel(connection)
            }
        } catch {
            // The handler runs on Network.framework's queue, outside the Task, so whether the caller cancelled is read here.
            try Task.checkCancellation()
            if let error = error as? NWError { throw Self.connectError(error) }
            throw SMBTransportError.connectionClosed
        }

        try Task.checkCancellation()
    }

    private static func failConnect(
        _ connection: any NWConnectionTransportConnection,
        with error: NWError,
        continuation: CheckedContinuation<Void, Error>,
        resumer: NWContinuationResumer<Void>
    ) {
        if resumer.resume(continuation, with: .failure(error)) {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
    }

    public func send(_ bytes: [UInt8]) async throws {
        try await send([bytes])
    }

    public func send(_ segments: [[UInt8]]) async throws {
        try Task.checkCancellation()
        guard let capturedConnection = connectionSlot.value else { throw SMBTransportError.connectionClosed }

        // DataProtocol also accepts DispatchData, but per-segment Data keeps each
        // Swift-owned buffer's lifetime explicit while retaining segment-level enqueue.
        let buffers = segments.compactMap { segment in
            segment.isEmpty ? nil : Data(segment)
        }
        guard !buffers.isEmpty else { return }

        try await sendGate.acquire()
        do {
            try Task.checkCancellation()
            guard let currentConnection = connectionSlot.value, currentConnection === capturedConnection else {
                throw SMBTransportError.connectionClosed
            }
            do {
                try await sendFrame(buffers, on: currentConnection)
            } catch let error as NWError {
                if connectionSlot.value !== currentConnection { throw SMBTransportError.connectionClosed }
                throw Self.ioError(error, operation: "send")
            }
            try Task.checkCancellation()
            await sendGate.release()
        } catch {
            await sendGate.release()
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    private func sendFrame(
        _ buffers: [Data],
        on connection: any NWConnectionTransportConnection
    ) async throws {
        // Reuse the non-final message context so a TCP stream can accept later SMB frames.
        let context = NWConnection.ContentContext.defaultMessage

        try await withTaskCancellationHandler {
            // The batch started below answers it.
            // swiftlint:disable:next continuation_closure_without_resume
            try await withCheckedThrowingContinuation { continuation in
                let completion = NWBatchSendCompletion(
                    expectedCount: buffers.count,
                    continuation: continuation
                )
                connection.batch {
                    for index in buffers.indices {
                        connection.sendData(
                            buffers[index],
                            contentContext: context,
                            isComplete: index == buffers.index(before: buffers.endIndex)
                        ) { error in
                            completion.record(error)
                        }
                    }
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    public func receive(maxLength: Int) async throws -> [UInt8] {
        try Task.checkCancellation()
        guard let connection = connectionSlot.value else { throw SMBTransportError.connectionClosed }

        let bytes: [UInt8]
        do {
            bytes = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let resumer = NWContinuationResumer<[UInt8]>()
                    connection.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { data, isComplete, error in
                        if let error {
                            resumer.resume(continuation, with: .failure(error))
                        } else if let data, !data.isEmpty {
                            resumer.resume(continuation, with: .success(Array(data)))
                        } else if isComplete {
                            resumer.resume(continuation, with: .failure(SMBTransportError.connectionClosed))
                        } else {
                            resumer.resume(continuation, with: .success([]))
                        }
                    }
                }
            } onCancel: {
                connection.cancel()
            }
        } catch {
            // As in connect, the completion runs outside the Task.
            try Task.checkCancellation()
            // After close(), whatever errno the completion carries is the close.
            if connectionSlot.value !== connection { throw SMBTransportError.connectionClosed }
            if let error = error as? NWError { throw Self.ioError(error, operation: "receive") }
            throw error
        }

        try Task.checkCancellation()
        return bytes
    }

    public func close() {
        connectionSlot.close()?.cancel()
    }
}

/// How `NWError` becomes the errors of the ``SMBTransport`` contract (issue 148), so that the connection-loss policies
/// (`SMBFailureKind`) read Network.framework's failures as they read `POSIXSocketTransport`'s.
extension NWConnectionTransport {
    /// A connection that never became ready: an unknown name is ``SMBTransportError/invalidAddress``, as for POSIX.
    static func connectError(_ error: NWError) -> SMBTransportError {
        switch error {
        case .posix(let code):
            return .connectFailed(SMBConnectFailure(
                reason: SMBConnectFailure.Reason(errno: code.rawValue),
                attempts: [SMBConnectFailure.Attempt(operation: "NWConnection", code: code.rawValue)],
                detail: "\(error)"
            ))
        case .dns(let code) where isUnknownName(code):
            return .invalidAddress
        case .dns(let code):
            return .connectFailed(SMBConnectFailure(
                reason: .nameResolution,
                attempts: [SMBConnectFailure.Attempt(operation: "DNSService", code: code)],
                detail: "\(error)"
            ))
        default:
            return .connectFailed(SMBConnectFailure(reason: .other, detail: "\(error)"))
        }
    }

    /// Whether a connect in `.waiting` fails: Network.framework retries these until cancelled.
    static func failsWhileWaiting(_ error: NWError) -> Bool {
        switch error {
        case .posix(.ECONNREFUSED):
            return true
        case .dns(let code):
            return isUnknownName(code)
        default:
            return false
        }
    }

    private static func isUnknownName(_ code: DNSServiceErrorType) -> Bool {
        code == DNSServiceErrorType(kDNSServiceErr_NoSuchRecord) || code == DNSServiceErrorType(kDNSServiceErr_NoSuchName)
    }

    /// A send or receive that failed on a connection the transport still holds, for a caller whose Task was not cancelled.
    /// ECANCELED there means another call's cancellation ended the connection.
    static func ioError(_ error: NWError, operation: String) -> SMBTransportError {
        switch error {
        case .posix(.ECANCELED):
            return .connectionClosed
        case .posix(let code):
            return .socketFailure("\(operation) failed: errno \(code.rawValue)")
        default:
            return .socketFailure("\(operation) failed: \(error)")
        }
    }
}

/// The connection reported `.cancelled` before it was ready.
private struct NWConnectionCancelled: Error {}

private final class NWConnectionTransportConnectionAdapter: NWConnectionTransportConnection, @unchecked Sendable {
    private let connection: NWConnection

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    var stateUpdateHandler: (@Sendable (NWConnection.State) -> Void)? {
        get { connection.stateUpdateHandler }
        set { connection.stateUpdateHandler = newValue }
    }

    func start(queue: DispatchQueue) {
        connection.start(queue: queue)
    }

    func batch(_ body: () -> Void) {
        connection.batch(body)
    }

    func sendData(
        _ data: Data,
        contentContext: NWConnection.ContentContext,
        isComplete: Bool,
        completion: @escaping @Sendable (NWError?) -> Void
    ) {
        connection.send(
            content: data,
            contentContext: contentContext,
            isComplete: isComplete,
            completion: .contentProcessed(completion)
        )
    }

    func receive(
        minimumIncompleteLength: Int,
        maximumLength: Int,
        completion: @escaping @Sendable (Data?, Bool, NWError?) -> Void
    ) {
        connection.receive(
            minimumIncompleteLength: minimumIncompleteLength,
            maximumLength: maximumLength
        ) { data, _, isComplete, error in
            completion(data, isComplete, error)
        }
    }

    func cancel() {
        connection.cancel()
    }
}

private actor NWConnectionSendGate {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private var held = false
    private var waiters: [Waiter] = []
    private let queuedSendCountChanged: (@Sendable (Int) -> Void)?

    init(queuedSendCountChanged: (@Sendable (Int) -> Void)?) {
        self.queuedSendCountChanged = queuedSendCountChanged
    }

    func acquire() async throws {
        try Task.checkCancellation()
        guard held else {
            held = true
            return
        }

        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // Asked again: `release` and `cancelWaiter` wake only a send that waits already.
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if !held {
                    held = true
                    continuation.resume()
                } else {
                    waiters.append(Waiter(id: id, continuation: continuation))
                    queuedSendCountChanged?(waiters.count)
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    func release() {
        guard !waiters.isEmpty else {
            held = false
            return
        }

        let next = waiters.removeFirst()
        queuedSendCountChanged?(waiters.count)
        next.continuation.resume()
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        queuedSendCountChanged?(waiters.count)
        waiter.continuation.resume(throwing: CancellationError())
    }
}

private final class NWBatchSendCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int
    private var firstError: NWError?
    private var continuation: CheckedContinuation<Void, Error>?

    init(expectedCount: Int, continuation: CheckedContinuation<Void, Error>) {
        remaining = expectedCount
        self.continuation = continuation
    }

    func record(_ error: NWError?) {
        let completion: (CheckedContinuation<Void, Error>, Result<Void, Error>)? = lock.withLock {
            guard remaining > 0 else { return nil }
            if firstError == nil { firstError = error }
            remaining -= 1
            guard remaining == 0, let continuation else { return nil }
            self.continuation = nil
            if let firstError {
                return (continuation, .failure(firstError))
            }
            return (continuation, .success(()))
        }

        guard let completion else { return }
        completion.0.resume(with: completion.1)
    }
}

/// Orders a connect's `start` against its cancellation (issue 256). `onCancel` runs before the body when the task was
/// cancelled after the check at the top of `connect`, so its `cancel()` can come before `start`; whether Network.framework
/// then reports `.cancelled` was measured only on macOS 27 (issue 013). Under one lock, either the cancel comes after the
/// start (and `.cancelled` is reported as for any started connection), or the connection is never started.
/// `close()` cancels through `connectionSlot`, not this gate: a close between `install` and the start still starts a
/// cancelled connection. Route it here too once a run shows that order leaving a connect waiting.
private final class NWConnectStartGate: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    /// Returns false, without starting, once `cancel` has run.
    func start(_ connection: any NWConnectionTransportConnection, queue: DispatchQueue) -> Bool {
        lock.withLock {
            guard !cancelled else { return false }
            connection.start(queue: queue)
            return true
        }
    }

    func cancel(_ connection: any NWConnectionTransportConnection) {
        lock.withLock {
            cancelled = true
            connection.cancel()
        }
    }
}

private final class NWContinuationResumer<Success: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var didResume = false

    @discardableResult
    func resume(_ continuation: CheckedContinuation<Success, Error>, with result: Result<Success, Error>) -> Bool {
        lock.lock()
        if didResume {
            lock.unlock()
            return false
        }
        didResume = true
        lock.unlock()

        switch result {
        case .success(let value):
            continuation.resume(returning: value)
        case .failure(let error):
            continuation.resume(throwing: error)
        }
        return true
    }
}
#endif
