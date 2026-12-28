import Foundation
@testable import SMBee

final class SMBCallbackExecutionRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var observationStorage: SMBSessionExecutorObservation?

    func record(on executor: SMBSessionExecutor) {
        let observation = executor.executionContextForTesting(.userCallback)
        lock.lock()
        observationStorage = observation
        lock.unlock()
    }

    var observation: SMBSessionExecutorObservation? {
        lock.lock()
        defer { lock.unlock() }
        return observationStorage
    }
}

final class SMBSessionExecutorObservationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var observationsStorage: [SMBSessionExecutorProbePoint: SMBSessionExecutorObservation] = [:]
    private var allObservationsStorage: [SMBSessionExecutorObservation] = []

    func append(_ observation: SMBSessionExecutorObservation) {
        lock.lock()
        observationsStorage[observation.point] = observation
        allObservationsStorage.append(observation)
        lock.unlock()
    }

    var allObservations: [SMBSessionExecutorObservation] {
        lock.lock()
        defer { lock.unlock() }
        return allObservationsStorage
    }

    func contains(_ point: SMBSessionExecutorProbePoint) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return observationsStorage[point] != nil
    }
}

final class SMBBlockingCallbackGate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)

    func block() {
        semaphore.wait()
    }

    func release() {
        semaphore.signal()
    }
}

final class SMBAsyncCallbackSuspensionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func suspend() async {
        await withCheckedContinuation { continuation in
            let shouldWait = lock.withLock { () -> Bool in
                guard !released else { return false }
                waiters.append(continuation)
                return true
            }
            if !shouldWait { continuation.resume() }
        }
    }

    func release() {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard !released else { return [] }
            released = true
            let ready = waiters
            waiters.removeAll()
            return ready
        }
        ready.forEach { $0.resume() }
    }
}

enum SMBIssue102WireFixtures {
    static func anonymousSessionResponses() throws -> [[UInt8]] {
        [
            try negotiateResponse(),
            try SMBTestWire.sessionSetupChallengeResponse(messageId: 1, sessionId: 0x1122_3344_5566_7788),
            try SMBTestWire.sessionSetupSuccessResponse(messageId: 2, sessionId: 0x1122_3344_5566_7788),
            try SMBTestWire.smb2TreeConnectResponse(
                treeId: 0x3344, shareType: 1, shareFlags: 0, capabilities: 0, maximalAccess: 0x001f_01ff,
                sessionId: 0x1122_3344_5566_7788
            )
        ]
    }

    static func anonymousReconnectResponsesWithCleanup() throws -> [[UInt8]] {
        try anonymousSessionResponses() + [
            SMB2Header(
                command: SMB2Commands.treeDisconnect,
                messageId: 4,
                treeId: 0x3344,
                sessionId: 0x1122_3344_5566_7788
            ).encode(),
            SMB2Header(
                command: SMB2Commands.logoff,
                messageId: 5,
                sessionId: 0x1122_3344_5566_7788
            ).encode()
        ]
    }

    static func anonymousReconnectCancelledAtSessionSetupResponses() throws -> [[UInt8]] {
        [
            try negotiateResponse(),
            try SMB2Header(
                status: SMB2Status.cancelled,
                command: SMB2Commands.sessionSetup,
                messageId: 1
            ).encode()
        ]
    }

    /// Writes no SecurityBufferOffset (0 at 120), unlike `SMBTestWire.negotiateResponse`.
    private static func negotiateResponse() throws -> [UInt8] {
        var response = try SMB2Header(command: SMBNegotiateConstants.commandNegotiate, messageId: 0).encode()
        response.append(contentsOf: Array(repeating: 0, count: 65))
        writeUInt16LE(65, to: &response, at: 64)
        writeUInt16LE(SMBNegotiateConstants.signingEnabled, to: &response, at: 66)
        writeUInt16LE(SMBNegotiateConstants.dialect302, to: &response, at: 68)
        response.replaceSubrange(72..<88, with: Array(repeating: 0x42, count: 16))
        writeUInt32LE(0, to: &response, at: 88)
        writeUInt32LE(1_048_576, to: &response, at: 92)
        writeUInt32LE(1_048_576, to: &response, at: 96)
        writeUInt32LE(1_048_576, to: &response, at: 100)
        return response
    }
}

private func smbPacketInDirectTCPStream(_ bytes: [UInt8]) throws -> [UInt8]? {
    guard bytes.count >= 68,
          Array(bytes[4..<8]) == [0xfe, 0x53, 0x4d, 0x42]
    else {
        return nil
    }
    let payloadLength = try DirectTCPFraming.length(from: Array(bytes.prefix(4)))
    guard payloadLength == bytes.count - 4 else { return nil }
    return Array(bytes.dropFirst(4))
}

final class SMBContinuationCountBarrier: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let target: Int
        let continuation: CheckedContinuation<Void, Error>
        var timeoutTask: Task<Void, Never>?
    }

    private let lock = NSLock()
    private var count = 0
    private var waiters: [Waiter] = []

    var waiterCount: Int {
        lock.withLock { waiters.count }
    }

    var currentCount: Int {
        lock.withLock { count }
    }

    func signal() {
        let ready = lock.withLock { () -> [Waiter] in
            count += 1
            let ready = waiters.filter { count >= $0.target }
            waiters.removeAll { count >= $0.target }
            return ready
        }
        ready.forEach {
            $0.timeoutTask?.cancel()
            $0.continuation.resume()
        }
    }

    /// The 60-second wall-clock timeout is the hang guard for unwrapped callers. Inside
    /// `smbIssue102AwaitWithTimeout` or `awaitWithTimeout` the shorter wrapper deadline fires first.
    func waitForCount(_ target: Int) async throws {
        try await waitForCount(target, timeout: .seconds(60), sleeper: { try await Task.sleep(for: $0) })
    }

    func waitForCount(
        _ target: Int,
        timeout: Duration,
        sleeper: @escaping @Sendable (Duration) async throws -> Void
    ) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = lock.withLock { () -> Int in
                    if Task.isCancelled { return -1 }
                    guard count < target else { return 1 }
                    waiters.append(Waiter(id: waiterID, target: target, continuation: continuation))
                    return 0
                }
                if result < 0 { continuation.resume(throwing: CancellationError()) }
                if result > 0 { continuation.resume() }
                if result == 0 {
                    let timeoutTask = Task { [weak self] in
                        do {
                            try await sleeper(timeout)
                        } catch {
                            return
                        }
                        self?.timeoutWaiter(waiterID)
                    }
                    let shouldCancel = lock.withLock { () -> Bool in
                        guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else { return true }
                        waiters[index].timeoutTask = timeoutTask
                        return false
                    }
                    if shouldCancel { timeoutTask.cancel() }
                }
            }
        } onCancel: {
            cancelWaiter(waiterID)
        }
    }

    func reset() {
        let drained = lock.withLock { () -> [Waiter] in
            count = 0
            defer { waiters.removeAll() }
            return waiters
        }
        drained.forEach {
            $0.timeoutTask?.cancel()
            $0.continuation.resume(throwing: CancellationError())
        }
    }

    private func timeoutWaiter(_ waiterID: UUID) {
        let waiter = lock.withLock { () -> Waiter? in
            guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
            return waiters.remove(at: index)
        }
        waiter?.continuation.resume(throwing: SMBContinuationWaitTimedOut())
    }

    private func cancelWaiter(_ waiterID: UUID) {
        let waiter = lock.withLock { () -> Waiter? in
            guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
            return waiters.remove(at: index)
        }
        waiter?.timeoutTask?.cancel()
        waiter?.continuation.resume(throwing: CancellationError())
    }
}

struct SMBContinuationWaitTimedOut: Error {}

/// A manual sleeper keyed by requested duration, so tests can release a particular deadline
/// without depending on which concurrent timer registered first.
final class SMBKeyedManualSleeper: @unchecked Sendable {
    private struct Sleep {
        let id: UUID
        let duration: Duration
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var sleeps: [Sleep] = []
    private var registrationWaiters: [Duration: [CheckedContinuation<Void, Never>]] = [:]

    func sleep(for duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                let result = lock.withLock { () -> (Bool, [CheckedContinuation<Void, Never>]) in
                    guard !Task.isCancelled else { return (true, []) }
                    sleeps.append(Sleep(id: id, duration: duration, continuation: continuation))
                    let waiters = registrationWaiters.removeValue(forKey: duration) ?? []
                    return (false, waiters)
                }
                result.1.forEach { $0.resume() }
                if result.0 { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            self.cancel(id)
        }
    }

    func waitUntilSleeping(for duration: Duration) async {
        await withCheckedContinuation { continuation in
            let alreadySleeping = lock.withLock { () -> Bool in
                guard !sleeps.contains(where: { $0.duration == duration }) else { return true }
                registrationWaiters[duration, default: []].append(continuation)
                return false
            }
            if alreadySleeping { continuation.resume() }
        }
    }

    func isSleeping(for duration: Duration) -> Bool {
        lock.withLock { sleeps.contains(where: { $0.duration == duration }) }
    }

    func activeSleepCount(for duration: Duration) -> Int {
        lock.withLock { sleeps.filter { $0.duration == duration }.count }
    }

    var activeSleepCount: Int {
        lock.withLock { sleeps.count }
    }

    func fire(for duration: Duration) {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            let ready = sleeps.filter { $0.duration == duration }.map(\.continuation)
            sleeps.removeAll { $0.duration == duration }
            return ready
        }
        ready.forEach { $0.resume() }
    }

    private func cancel(_ id: UUID) {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            guard let index = sleeps.firstIndex(where: { $0.id == id }) else { return nil }
            return sleeps.remove(at: index).continuation
        }
        continuation?.resume(throwing: CancellationError())
    }
}

/// Holds reader tasks after their receive loop exits so lifecycle overlap and shutdown joins
/// can be tested at an exact event boundary. Cancellation intentionally does not release a
/// held task; the test must release it explicitly after proving the join behavior.
final class SMBReaderTaskExitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var enteredHandles: [UUID] = []
    private var continuations: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var releasedHandles = Set<UUID>()
    private var releaseAllRequested = false
    private let enteredBarrier = SMBContinuationCountBarrier()

    func hold(_ handle: UUID) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let shouldResume = lock.withLock { () -> Bool in
                enteredHandles.append(handle)
                guard !releaseAllRequested, !releasedHandles.contains(handle) else { return true }
                continuations[handle] = continuation
                return false
            }
            enteredBarrier.signal()
            if shouldResume { continuation.resume() }
        }
    }

    func waitForCount(
        _ count: Int,
        timeout: Duration,
        sleeper: @escaping @Sendable (Duration) async throws -> Void
    ) async throws {
        try await enteredBarrier.waitForCount(count, timeout: timeout, sleeper: sleeper)
    }

    func waitForCount(_ count: Int) async throws {
        try await enteredBarrier.waitForCount(count)
    }

    func release(_ handle: UUID) {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            releasedHandles.insert(handle)
            return continuations.removeValue(forKey: handle)
        }
        continuation?.resume()
    }

    func releaseAll() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            releaseAllRequested = true
            defer { continuations.removeAll() }
            return Array(continuations.values)
        }
        pending.forEach { $0.resume() }
    }
}

final class SMBContinuationCredentialGate: @unchecked Sendable {
    private let lock = NSLock()
    private let credential: SMBCredential
    private var released = false
    private var continuations: [(id: UUID, continuation: CheckedContinuation<SMBCredential, Error>)] = []
    private var callCountStorage = 0
    private var callWaiters: [(id: UUID, target: Int, continuation: CheckedContinuation<Void, Error>)] = []

    init(credential: SMBCredential) {
        self.credential = credential
    }

    var callCount: Int {
        lock.withLock { callCountStorage }
    }

    var isReleased: Bool {
        lock.withLock { released }
    }

    func getCredential() async throws -> SMBCredential {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let state = lock.withLock { () -> (released: Bool, cancelled: Bool, ready: [CheckedContinuation<Void, Error>]) in
                    callCountStorage += 1
                    let ready = callWaiters.filter { callCountStorage >= $0.target }.map(\.continuation)
                    callWaiters.removeAll { callCountStorage >= $0.target }
                    if Task.isCancelled { return (false, true, ready) }
                    if !released {
                        continuations.append((waiterID, continuation))
                    }
                    return (released, false, ready)
                }
                state.ready.forEach { $0.resume() }
                if state.cancelled {
                    continuation.resume(throwing: CancellationError())
                } else if state.released {
                    continuation.resume(returning: credential)
                }
            }
        } onCancel: {
            cancelCredentialWaiter(waiterID)
        }
    }

    func getCredentialIgnoringCancellation() async throws -> SMBCredential {
        try await withCheckedThrowingContinuation { continuation in
            let state = lock.withLock { () -> (
                released: Bool,
                ready: [CheckedContinuation<Void, Error>]
            ) in
                callCountStorage += 1
                let ready = callWaiters
                    .filter { callCountStorage >= $0.target }
                    .map(\.continuation)
                callWaiters.removeAll { callCountStorage >= $0.target }
                if !released {
                    continuations.append((UUID(), continuation))
                }
                return (released, ready)
            }
            state.ready.forEach { $0.resume() }
            if state.released {
                continuation.resume(returning: credential)
            }
        }
    }

    func waitForCallCount(_ target: Int) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = lock.withLock { () -> Int in
                    if Task.isCancelled { return -1 }
                    guard callCountStorage < target else { return 1 }
                    callWaiters.append((waiterID, target, continuation))
                    return 0
                }
                if result < 0 { continuation.resume(throwing: CancellationError()) }
                if result > 0 { continuation.resume() }
            }
        } onCancel: {
            cancelCallWaiter(waiterID)
        }
    }

    func release() {
        let pending = lock.withLock { () -> [CheckedContinuation<SMBCredential, Error>] in
            released = true
            let pending = continuations.map(\.continuation)
            continuations.removeAll()
            return pending
        }
        pending.forEach { $0.resume(returning: credential) }
    }

    private func cancelCredentialWaiter(_ waiterID: UUID) {
        let continuation = lock.withLock { () -> CheckedContinuation<SMBCredential, Error>? in
            guard let index = continuations.firstIndex(where: { $0.id == waiterID }) else { return nil }
            return continuations.remove(at: index).continuation
        }
        continuation?.resume(throwing: CancellationError())
    }

    private func cancelCallWaiter(_ waiterID: UUID) {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            guard let index = callWaiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
            return callWaiters.remove(at: index).continuation
        }
        continuation?.resume(throwing: CancellationError())
    }
}

final class SMBContinuationTransportFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var transports: [SMBTransport]
    private var makeCountStorage = 0

    init(transports: [SMBTransport]) {
        self.transports = transports
    }

    var makeCount: Int {
        lock.withLock { makeCountStorage }
    }

    func makeTransport() -> SMBTransport {
        lock.withLock {
            makeCountStorage += 1
            return transports.removeFirst()
        }
    }
}

final class SMBStaticReadRetryScriptTransport: SMBContinuationScriptTransport, @unchecked Sendable {
    struct ReadRequest: Sendable {
        let header: SMB2Header
        let offset: UInt64
        let length: UInt32
    }

    private let fileSize: UInt64
    private let completesReadsAutomatically: Bool
    private let readLock = NSLock()
    private var readsByOffset: [UInt64: ReadRequest] = [:]
    private var readWaiters: [UInt64: [CheckedContinuation<ReadRequest, Never>]] = [:]

    init(fileSize: UInt64, completesReadsAutomatically: Bool) throws {
        self.fileSize = fileSize
        self.completesReadsAutomatically = completesReadsAutomatically
        try super.init(inbound: SMBTestWire.framed(SMBIssue102WireFixtures.anonymousSessionResponses()))
    }

    override func send(_ bytes: [UInt8]) async throws {
        guard let packet = try smbPacketInDirectTCPStream(bytes) else {
            try await super.send(bytes)
            return
        }
        let header = try SMB2Header.decode(packet)
        var readRequest: ReadRequest?
        if header.command == SMB2Commands.read {
            var lengthReader = SMBByteReader(bytes: Array(packet[68..<72]))
            var offsetReader = SMBByteReader(bytes: Array(packet[72..<80]))
            readRequest = ReadRequest(
                header: header,
                offset: try offsetReader.readUInt64LE(),
                length: try lengthReader.readUInt32LE()
            )
        }

        try await super.send(bytes)

        switch header.command {
        case SMB2Commands.create:
            try enqueue(Self.createResponse(for: header, fileSize: fileSize))
        case SMB2Commands.queryInfo:
            try enqueue(Self.queryInfoResponse(for: header, fileSize: fileSize))
        case SMB2Commands.read:
            guard let readRequest else { return }
            publish(readRequest)
            if completesReadsAutomatically {
                let available = fileSize > readRequest.offset ? fileSize - readRequest.offset : 0
                let count = min(UInt64(readRequest.length), available)
                try respond(to: readRequest, payload: Array(repeating: 0x5a, count: Int(count)))
            }
        case SMB2Commands.close, SMB2Commands.treeDisconnect, SMB2Commands.logoff:
            try enqueue(Self.statusResponse(for: header))
        default:
            break
        }
    }

    func waitForRead(offset: UInt64) async -> ReadRequest {
        await withCheckedContinuation { continuation in
            let readRequest = readLock.withLock { () -> ReadRequest? in
                if let readRequest = readsByOffset[offset] { return readRequest }
                readWaiters[offset, default: []].append(continuation)
                return nil
            }
            if let readRequest { continuation.resume(returning: readRequest) }
        }
    }

    func respond(to request: ReadRequest, payload: [UInt8]) throws {
        var response = try SMB2Header(
            command: SMB2Commands.read,
            credits: 16,
            messageId: request.header.messageId,
            treeId: request.header.treeId,
            sessionId: request.header.sessionId
        ).encode()
        response.append(contentsOf: Array(repeating: 0, count: 16))
        writeUInt16LE(17, to: &response, at: 64)
        response[66] = 80
        writeUInt32LE(UInt32(payload.count), to: &response, at: 68)
        response.append(contentsOf: payload)
        try enqueue(response)
    }

    private func publish(_ request: ReadRequest) {
        let waiters = readLock.withLock { () -> [CheckedContinuation<ReadRequest, Never>] in
            readsByOffset[request.offset] = request
            let waiters = readWaiters.removeValue(forKey: request.offset) ?? []
            return waiters
        }
        waiters.forEach { $0.resume(returning: request) }
    }

    fileprivate static func createResponse(for request: SMB2Header, fileSize: UInt64 = 0) throws -> [UInt8] {
        var response = try SMB2Header(
            command: SMB2Commands.create,
            credits: 16,
            messageId: request.messageId,
            treeId: request.treeId,
            sessionId: request.sessionId
        ).encode()
        response.append(contentsOf: Array(repeating: 0, count: 88))
        writeUInt16LE(89, to: &response, at: 64)
        writeUInt64LE(fileSize, to: &response, at: 112)
        response.replaceSubrange(128..<144, with: Array(repeating: 0x55, count: 16))
        return response
    }

    private static func queryInfoResponse(for request: SMB2Header, fileSize: UInt64) throws -> [UInt8] {
        var response = try SMB2Header(
            command: SMB2Commands.queryInfo,
            credits: 16,
            messageId: request.messageId,
            treeId: request.treeId,
            sessionId: request.sessionId
        ).encode()
        response.append(contentsOf: [9, 0, 72, 0, 56, 0, 0, 0])
        var info = Array(repeating: UInt8(0), count: 56)
        writeUInt64LE(fileSize, to: &info, at: 40)
        response.append(contentsOf: info)
        return response
    }

    fileprivate static func statusResponse(for request: SMB2Header, status: UInt32 = SMB2Status.success) throws -> [UInt8] {
        try SMB2Header(
            status: status,
            command: request.command,
            credits: 16,
            messageId: request.messageId,
            treeId: request.treeId,
            sessionId: request.sessionId
        ).encode()
    }
}

/// Plays one scripted step for each QUERY_DIRECTORY request of a one-shot LIST.
final class SMBStaticListRetryScriptTransport: SMBContinuationScriptTransport, @unchecked Sendable {
    enum Step {
        /// One response whose output buffer is the given FileIdBothDirectoryInformation entries.
        case page([UInt8])
        case noMoreFiles
        case dropConnection
    }

    private let stepLock = NSLock()
    private var steps: [Step]

    /// A QUERY_DIRECTORY request past the end of `steps` drops the connection.
    init(steps: [Step]) throws {
        self.steps = steps
        try super.init(inbound: SMBTestWire.framed(SMBIssue102WireFixtures.anonymousSessionResponses()))
    }

    override func send(_ bytes: [UInt8]) async throws {
        guard let packet = try smbPacketInDirectTCPStream(bytes) else {
            try await super.send(bytes)
            return
        }
        let header = try SMB2Header.decode(packet)
        try await super.send(bytes)

        switch header.command {
        case SMB2Commands.create:
            try enqueue(SMBStaticReadRetryScriptTransport.createResponse(for: header))
        case SMB2Commands.queryDirectory:
            let step = stepLock.withLock { steps.isEmpty ? Step.dropConnection : steps.removeFirst() }
            switch step {
            case let .page(entries):
                try enqueue(Self.queryDirectoryResponse(for: header, entries: entries))
            case .noMoreFiles:
                try enqueue(SMBStaticReadRetryScriptTransport.statusResponse(for: header, status: SMB2Status.noMoreFiles))
            case .dropConnection:
                failConnection()
            }
        case SMB2Commands.close, SMB2Commands.treeDisconnect, SMB2Commands.logoff:
            try enqueue(SMBStaticReadRetryScriptTransport.statusResponse(for: header))
        default:
            break
        }
    }

    private static func queryDirectoryResponse(for request: SMB2Header, entries: [UInt8]) throws -> [UInt8] {
        var response = try SMB2Header(
            command: SMB2Commands.queryDirectory,
            credits: 16,
            messageId: request.messageId,
            treeId: request.treeId,
            sessionId: request.sessionId
        ).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 8))
        writeUInt16LE(9, to: &response, at: 64)
        writeUInt16LE(72, to: &response, at: 66)
        writeUInt32LE(UInt32(entries.count), to: &response, at: 68)
        response.append(contentsOf: entries)
        return response
    }
}

private struct SMBContinuationPendingReceive {
    let maxLength: Int
    let continuation: CheckedContinuation<[UInt8], Error>
}

class SMBContinuationScriptTransport: SMBTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var inbound: [UInt8]
    private var preloadedResponses: [[UInt8]]
    private var pendingReceive: SMBContinuationPendingReceive?
    private var closed = false
    private var terminalReceiveError: Error = SMBTransportError.connectionClosed
    private var closeCountStorage = 0
    private let closeCountBarrier = SMBContinuationCountBarrier()
    private var commandCounts: [UInt16: Int] = [:]
    private var commandWaiters: [(id: UUID, command: UInt16, target: Int, continuation: CheckedContinuation<Void, Error>)] = []

    init(inbound: [UInt8]) {
        self.inbound = []
        self.preloadedResponses = Self.directTCPFrames(inbound)
    }

    var closeCount: Int {
        lock.withLock { closeCountStorage }
    }

    func connect(host: String, port: UInt16) async throws {
        try Task.checkCancellation()
        _ = host
        _ = port
    }

    func send(_ bytes: [UInt8]) async throws {
        try Task.checkCancellation()
        guard let packet = try smbPacketInDirectTCPStream(bytes) else { return }
        let header = try SMB2Header.decode(packet)
        let result = lock.withLock { () -> ([CheckedContinuation<Void, Error>], (SMBContinuationPendingReceive, [UInt8])?) in
            commandCounts[header.command, default: 0] += 1
            let ready = commandWaiters
                .filter { $0.command == header.command && commandCounts[header.command, default: 0] >= $0.target }
                .map(\.continuation)
            commandWaiters.removeAll {
                $0.command == header.command && commandCounts[header.command, default: 0] >= $0.target
            }
            if header.command != SMB2Commands.cancel, !preloadedResponses.isEmpty {
                inbound.append(contentsOf: preloadedResponses.removeFirst())
            }
            return (ready, takePendingReceiveLocked())
        }
        result.0.forEach { $0.resume() }
        result.1?.0.continuation.resume(returning: result.1?.1 ?? [])
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            let decision = lock.withLock { () -> (bytes: [UInt8]?, error: Error?) in
                if !inbound.isEmpty { return (inbound.takeFirst(maxLength), nil) }
                if closed { return (nil, terminalReceiveError) }
                pendingReceive = SMBContinuationPendingReceive(maxLength: maxLength, continuation: continuation)
                return (nil, nil)
            }
            if let error = decision.error {
                continuation.resume(throwing: error)
            } else if let bytes = decision.bytes {
                continuation.resume(returning: bytes)
            }
        }
    }

    func waitForCommand(_ command: UInt16, occurrence: Int = 1) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let resumeNow = lock.withLock { () -> Int in
                    if Task.isCancelled { return -1 }
                    guard commandCounts[command, default: 0] < occurrence else { return 1 }
                    commandWaiters.append((waiterID, command, occurrence, continuation))
                    return 0
                }
                if resumeNow < 0 { continuation.resume(throwing: CancellationError()) }
                if resumeNow > 0 { continuation.resume() }
            }
        } onCancel: {
            cancelCommandWaiter(waiterID)
        }
    }

    private func cancelCommandWaiter(_ waiterID: UUID) {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            guard let index = commandWaiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
            return commandWaiters.remove(at: index).continuation
        }
        continuation?.resume(throwing: CancellationError())
    }

    func close() {
        close(failingWith: SMBTransportError.connectionClosed)
    }

    func failConnection(with error: Error) {
        close(failingWith: error)
    }

    private func close(failingWith error: Error) {
        let result = lock.withLock { () -> (SMBContinuationPendingReceive?, [CheckedContinuation<Void, Error>]) in
            closed = true
            terminalReceiveError = error
            closeCountStorage += 1
            let pending = pendingReceive
            pendingReceive = nil
            preloadedResponses.removeAll()
            let waiters = commandWaiters.map(\.continuation)
            commandWaiters.removeAll()
            return (pending, waiters)
        }
        result.0?.continuation.resume(throwing: error)
        result.1.forEach { $0.resume(throwing: SMBTransportError.connectionClosed) }
        closeCountBarrier.signal()
    }

    func failConnection() {
        close()
    }

    func waitForCloseCount(_ target: Int) async throws {
        try await closeCountBarrier.waitForCount(target)
    }

    fileprivate func enqueue(_ packet: [UInt8]) throws {
        let bytes = try DirectTCPFraming.frame(packet)
        let delivery = lock.withLock { () -> (SMBContinuationPendingReceive, [UInt8])? in
            inbound.append(contentsOf: bytes)
            return takePendingReceiveLocked()
        }
        if let delivery {
            delivery.0.continuation.resume(returning: delivery.1)
        }
    }

    private func takePendingReceiveLocked() -> (SMBContinuationPendingReceive, [UInt8])? {
        guard let pendingReceive, !inbound.isEmpty else { return nil }
        self.pendingReceive = nil
        return (pendingReceive, inbound.takeFirst(pendingReceive.maxLength))
    }

    private static func directTCPFrames(_ bytes: [UInt8]) -> [[UInt8]] {
        var frames: [[UInt8]] = []
        var offset = 0
        while offset + 4 <= bytes.count {
            guard let payloadLength = try? DirectTCPFraming.length(from: Array(bytes[offset..<(offset + 4)])) else {
                return []
            }
            let end = offset + 4 + payloadLength
            guard bytes[offset] == 0, end <= bytes.count else { return [] }
            frames.append(Array(bytes[offset..<end]))
            offset = end
        }
        return offset == bytes.count ? frames : []
    }
}

class SMBContinuationWatchTransport: SMBContinuationScriptTransport, @unchecked Sendable {
    /// The EndOfFile of a CREATE response that names no size: the size the client reads for a stat or a read (issue 202).
    var createFileSize: UInt64 = 0
    private let watchLock = NSLock()
    private let autoRespondChangeNotify: Bool
    private let holdCloseResponses: Bool
    private var createRequests: [SMB2Header] = []
    private var completedCreateCount = 0
    private var treeConnectRequest: SMB2Header?
    private var treeDisconnectRequest: SMB2Header?
    private var closeRequest: SMB2Header?
    private var heldCloseRequests: [SMB2Header] = []
    private var changeNotifyRequest: SMB2Header?
    private var watchedCommands: [UInt16] = []
    private var treeDisconnectTreeIDs: [UInt32] = []
    private var afterCommandSignalHook: (@Sendable (UInt16) async -> Void)?

    init(autoRespondChangeNotify: Bool = false, holdCloseResponses: Bool = false) {
        self.autoRespondChangeNotify = autoRespondChangeNotify
        self.holdCloseResponses = holdCloseResponses
        super.init(inbound: [])
    }

    override func send(_ bytes: [UInt8]) async throws {
        guard let packet = try smbPacketInDirectTCPStream(bytes) else {
            try await super.send(bytes)
            return
        }
        let header = try SMB2Header.decode(packet)
        watchLock.withLock {
            watchedCommands.append(header.command)
            switch header.command {
            case SMB2Commands.create: createRequests.append(header)
            case SMB2Commands.close:
                closeRequest = header
                if holdCloseResponses { heldCloseRequests.append(header) }
            case SMB2Commands.treeConnect: treeConnectRequest = header
            case SMB2Commands.treeDisconnect:
                treeDisconnectRequest = header
                treeDisconnectTreeIDs.append(header.treeId)
            case SMB2Commands.changeNotify: changeNotifyRequest = header
            default: break
            }
        }
        try await super.send(bytes)
        let hook = watchLock.withLock { afterCommandSignalHook }
        await hook?(header.command)
        switch header.command {
        case SMB2Commands.close where !holdCloseResponses:
            try respond(status: SMB2Status.success, to: header)
        case SMB2Commands.logoff:
            try respond(status: SMB2Status.success, to: header)
        case SMB2Commands.changeNotify where autoRespondChangeNotify:
            try respond(status: SMB2Status.accessDenied, to: header)
        default: break
        }
    }

    var sentCommands: [UInt16] {
        watchLock.withLock { watchedCommands }
    }

    var sentTreeDisconnectTreeIDs: [UInt32] {
        watchLock.withLock { treeDisconnectTreeIDs }
    }

    func installAfterCommandSignalHook(_ hook: (@Sendable (UInt16) async -> Void)?) {
        watchLock.withLock { afterCommandSignalHook = hook }
    }

    func completeCreate(credits: UInt16 = 1, fileSize: UInt64? = nil) throws {
        guard let request = watchLock.withLock({ () -> SMB2Header? in
            guard createRequests.indices.contains(completedCreateCount) else { return nil }
            defer { completedCreateCount += 1 }
            return createRequests[completedCreateCount]
        }) else {
            throw SMBCodecError.invalidValue("test transport has no CREATE request")
        }
        try respondToCreate(request, credits: credits, fileSize: fileSize)
    }

    func respondToCreate(_ request: SMB2Header, credits: UInt16, fileSize: UInt64? = nil) throws {
        var response = try SMB2Header(
            command: SMB2Commands.create,
            credits: credits,
            messageId: request.messageId,
            treeId: request.treeId,
            sessionId: request.sessionId
        ).encode()
        response.append(contentsOf: Array(repeating: 0, count: 88))
        writeUInt16LE(89, to: &response, at: 64)
        writeUInt64LE(fileSize ?? createFileSize, to: &response, at: 112)
        // A server never hands two concurrently open handles the same FileId. Derive it from
        // the CREATE's MessageId so reentrant opens (an async supplier's nested `stat`) get
        // distinct handles, as File-scoped cleanup refusal keys on the full FileId.
        var fileId = [UInt8](repeating: 0x55, count: 16)
        for index in 0..<8 {
            fileId[8 + index] = UInt8(truncatingIfNeeded: request.messageId >> (8 * UInt64(index)))
        }
        response.replaceSubrange(128..<144, with: fileId)
        try enqueue(response)
    }

    func completeTreeConnect(
        status: UInt32 = SMB2Status.success,
        treeId: UInt32 = 0x5566,
        credits: UInt16 = 1,
        shareFlags: UInt32 = 0
    ) throws {
        guard let request = watchLock.withLock({ treeConnectRequest }) else {
            throw SMBCodecError.invalidValue("test transport has no TREE_CONNECT request")
        }
        var response = try SMB2Header(
            status: status,
            command: SMB2Commands.treeConnect,
            credits: credits,
            messageId: request.messageId,
            treeId: treeId,
            sessionId: request.sessionId
        ).encode()
        if status == SMB2Status.success {
            response.append(contentsOf: Array(repeating: 0, count: 16))
            writeUInt16LE(16, to: &response, at: 64)
            response[66] = 1
            writeUInt32LE(shareFlags, to: &response, at: 68)
        }
        try enqueue(response)
    }

    func completeTreeDisconnect(status: UInt32 = SMB2Status.success, credits: UInt16 = 1) throws {
        guard let request = watchLock.withLock({ treeDisconnectRequest }) else {
            throw SMBCodecError.invalidValue("test transport has no TREE_DISCONNECT request")
        }
        let response = try SMB2Header(
            status: status,
            command: request.command,
            credits: credits,
            messageId: request.messageId,
            treeId: request.treeId,
            sessionId: request.sessionId
        ).encode()
        try enqueue(response)
    }

    func completeClose(status: UInt32 = SMB2Status.success) throws {
        guard let request = watchLock.withLock({ closeRequest }) else {
            throw SMBCodecError.invalidValue("test transport has no CLOSE request")
        }
        try respond(status: status, to: request)
    }

    func completeHeldCloses() throws {
        let requests = watchLock.withLock { () -> [SMB2Header] in
            defer { heldCloseRequests.removeAll() }
            return heldCloseRequests
        }
        for request in requests { try respond(status: SMB2Status.success, to: request) }
    }

    func completeChangeNotify(status: UInt32 = SMB2Status.notifyEnumDir) throws {
        guard let request = watchLock.withLock({ changeNotifyRequest }) else {
            throw SMBCodecError.invalidValue("test transport has no CHANGE_NOTIFY request")
        }
        try respond(status: status, to: request)
    }

    private func respond(status: UInt32, to request: SMB2Header) throws {
        let response = try SMB2Header(
            status: status,
            command: request.command,
            messageId: request.messageId,
            treeId: request.treeId,
            sessionId: request.sessionId
        ).encode()
        try enqueue(response)
    }
}

/// Drives the repeated watch reconnect path with a scripted reconnectable receive failure.
/// The loopback test covers the actual POSIX `SO_RCVTIMEO` behavior.
final class SMBIssue108WatchFaultTransport: SMBContinuationScriptTransport, SMBeeTestHelpers, @unchecked Sendable {
    enum Interruption {
        case duringCreate, shareLostDuringCreate, beforeNotifyAcceptance, afterPending, afterDirectFinal
        /// An interim response, then a change, then the connection is lost on the next CHANGE_NOTIFY.
        case afterPendingAndChange
    }

    private let interruption: Interruption
    private let stateLock = NSLock()
    private var returnedDirectFinal = false

    init(inbound: [UInt8], interruption: Interruption = .beforeNotifyAcceptance) {
        self.interruption = interruption
        super.init(inbound: inbound)
    }

    override func send(_ bytes: [UInt8]) async throws {
        guard let packet = try smbPacketInDirectTCPStream(bytes) else {
            try await super.send(bytes)
            return
        }
        let header = try SMB2Header.decode(packet)
        try await super.send(bytes)

        switch header.command {
        case SMB2Commands.create:
            if interruption == .duringCreate {
                failConnection(with: SMBTransportError.timedOut)
                return
            }
            if interruption == .shareLostDuringCreate {
                try enqueue(smb2StatusResponse(status: SMB2Status.networkNameDeleted, command: header.command, messageId: header.messageId, treeId: header.treeId))
                return
            }
            var response = try SMB2Header(
                command: SMB2Commands.create,
                credits: 1,
                messageId: header.messageId,
                treeId: header.treeId,
                sessionId: header.sessionId
            ).encode()
            response.append(contentsOf: Array(repeating: 0, count: 88))
            writeUInt16LE(89, to: &response, at: 64)
            response.replaceSubrange(128..<144, with: Array(repeating: 0x55, count: 16))
            try enqueue(response)
        case SMB2Commands.changeNotify:
            // Inject `.timedOut` so this repeated overflow path is deterministic and does
            // not wait on the kernel clock. The loopback test covers SO_RCVTIMEO itself.
            if interruption == .afterPending {
                // Quiet watch: no final event was delivered before this subscription was lost.
                try enqueue(smb2AsyncPendingResponse(command: header.command, messageId: header.messageId, asyncId: 7, sessionId: header.sessionId))
                var final = try SMB2Header.asyncHeader(status: SMB2Status.networkNameDeleted, command: header.command, messageId: header.messageId, asyncId: 7, sessionId: header.sessionId).encode()
                final.append(contentsOf: [9, 0, 0, 0, 0, 0, 0, 0])
                try enqueue(final)
            } else if interruption == .afterPendingAndChange, stateLock.withLock({ () -> Bool in
                defer { returnedDirectFinal = true }
                return !returnedDirectFinal
            }) {
                try enqueue(smb2AsyncPendingResponse(command: header.command, messageId: header.messageId, asyncId: 7, sessionId: header.sessionId))
                let entry = makeFileNotifyEntry(action: 1, name: "a.txt", nextOffset: 0)
                var final = try SMB2Header.asyncHeader(command: header.command, messageId: header.messageId, asyncId: 7, sessionId: header.sessionId).encode()
                final.append(contentsOf: Array(repeating: UInt8(0), count: 8))
                writeUInt16LE(9, to: &final, at: 64)
                writeUInt16LE(72, to: &final, at: 66)
                writeUInt32LE(UInt32(entry.count), to: &final, at: 68)
                final.append(contentsOf: entry)
                try enqueue(final)
            } else if interruption == .afterDirectFinal, stateLock.withLock({ () -> Bool in
                defer { returnedDirectFinal = true }
                return !returnedDirectFinal
            }) {
                try enqueue(smb2StatusResponse(status: SMB2Status.notifyEnumDir, command: header.command, messageId: header.messageId, treeId: header.treeId))
            } else {
                failConnection(with: SMBTransportError.timedOut)
            }
        case SMB2Commands.close, SMB2Commands.treeDisconnect, SMB2Commands.logoff:
            var response = try SMB2Header(
                command: header.command,
                credits: 1,
                messageId: header.messageId,
                treeId: header.treeId,
                sessionId: header.sessionId
            ).encode()
            response.append(contentsOf: [4, 0, 0, 0])
            try enqueue(response)
        default:
            break
        }
    }
}

/// Lets tests release CREATE finals (a stat's only round trip before its CLOSE, issue 202) by the request
/// header that was actually sent. Requests are matched by TreeId rather than by a global
/// command ordinal, so unrelated traffic cannot shift which response a test releases.
final class SMBTreeCleanupDrainTransport: SMBContinuationWatchTransport, @unchecked Sendable {
    private struct CreateWaiter {
        let id: UUID
        let continuation: CheckedContinuation<SMB2Header, Error>
    }

    private enum CreateWaitRegistration {
        case cancelled
        case request(SMB2Header)
        case waiting
    }

    private let createLock = NSLock()
    private var createRequestsByTree: [UInt32: [SMB2Header]] = [:]
    private var createWaiters: [UInt32: [CreateWaiter]] = [:]

    override func send(_ bytes: [UInt8]) async throws {
        guard let packet = try smbPacketInDirectTCPStream(bytes) else {
            try await super.send(bytes)
            return
        }
        let header = try SMB2Header.decode(packet)
        try await super.send(bytes)

        switch header.command {
        case SMB2Commands.create:
            let waiter = createLock.withLock { () -> CreateWaiter? in
                if var waiters = createWaiters[header.treeId], !waiters.isEmpty {
                    let waiter = waiters.removeFirst()
                    createWaiters[header.treeId] = waiters.isEmpty ? nil : waiters
                    return waiter
                }
                createRequestsByTree[header.treeId, default: []].append(header)
                return nil
            }
            waiter?.continuation.resume(returning: header)
        default:
            break
        }
    }

    func waitForCreate(treeId: UInt32) async throws -> SMB2Header {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let registration = createLock.withLock { () -> CreateWaitRegistration in
                    if Task.isCancelled { return .cancelled }
                    if var requests = createRequestsByTree[treeId], !requests.isEmpty {
                        let request = requests.removeFirst()
                        createRequestsByTree[treeId] = requests.isEmpty ? nil : requests
                        return .request(request)
                    }
                    createWaiters[treeId, default: []].append(CreateWaiter(
                        id: waiterID,
                        continuation: continuation
                    ))
                    return .waiting
                }
                switch registration {
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                case .request(let request):
                    continuation.resume(returning: request)
                case .waiting:
                    break
                }
            }
        } onCancel: {
            cancelCreateWaiter(waiterID)
        }
    }

    func completeCreate(_ request: SMB2Header, fileSize: UInt64) throws {
        try respondToCreate(request, credits: 4, fileSize: fileSize)
    }

    private func cancelCreateWaiter(_ waiterID: UUID) {
        let continuation = createLock.withLock { () -> CheckedContinuation<SMB2Header, Error>? in
            for treeId in createWaiters.keys {
                guard var waiters = createWaiters[treeId],
                      let index = waiters.firstIndex(where: { $0.id == waiterID })
                else {
                    continue
                }
                let waiter = waiters.remove(at: index)
                createWaiters[treeId] = waiters.isEmpty ? nil : waiters
                return waiter.continuation
            }
            return nil
        }
        continuation?.resume(throwing: CancellationError())
    }
}

class SMBReadPipelineScriptTransport: SMBContinuationWatchTransport, @unchecked Sendable {
    struct ReadRequest: Equatable, Sendable {
        let header: SMB2Header
        let offset: UInt64
        let length: UInt32
    }

    private let readLock = NSLock()
    private var readRequestsStorage: [ReadRequest] = []
    private var errorResponseBodiesStorage: [[UInt8]] = []
    private var afterReadSendHook: (@Sendable (ReadRequest) async -> Void)?
    private let readRequestBarrier = SMBContinuationCountBarrier()

    override func send(_ bytes: [UInt8]) async throws {
        var readRequestForHook: ReadRequest?
        if let packet = try smbPacketInDirectTCPStream(bytes) {
            let header = try SMB2Header.decode(packet)
            if header.command == SMB2Commands.read {
                var lengthReader = SMBByteReader(bytes: Array(packet[68..<72]))
                var offsetReader = SMBByteReader(bytes: Array(packet[72..<80]))
                let request = ReadRequest(
                    header: header,
                    offset: try offsetReader.readUInt64LE(),
                    length: try lengthReader.readUInt32LE()
                )
                readLock.withLock { readRequestsStorage.append(request) }
                readRequestForHook = request
                readRequestBarrier.signal()
            }
        }
        try await super.send(bytes)
        if let readRequestForHook {
            let hook = readLock.withLock { afterReadSendHook }
            await hook?(readRequestForHook)
        }
    }

    /// Ordered by MessageId, i.e. commit order. Concurrent full sends reach the transport in an
    /// unspecified order (`SMBTransport.send` contract), so arrival order is not deterministic.
    var readRequests: [ReadRequest] {
        readLock.withLock { readRequestsStorage }.sorted { $0.header.messageId < $1.header.messageId }
    }

    var errorResponseBodies: [[UInt8]] {
        readLock.withLock { errorResponseBodiesStorage }
    }

    func waitForReadCount(_ count: Int) async throws {
        try await readRequestBarrier.waitForCount(count)
    }

    func installAfterReadSendHook(_ hook: (@Sendable (ReadRequest) async -> Void)?) {
        readLock.withLock { afterReadSendHook = hook }
    }

    func respond(
        to request: ReadRequest,
        payload: [UInt8] = [],
        status: UInt32 = SMB2Status.success,
        credits: UInt16 = 1
    ) throws {
        var response = try SMB2Header(
            status: status,
            command: SMB2Commands.read,
            credits: credits,
            messageId: request.header.messageId,
            treeId: request.header.treeId,
            sessionId: request.header.sessionId
        ).encode()
        if status == SMB2Status.success {
            response.append(contentsOf: [17, 0, 80, 0])
            response.append(contentsOf: Self.littleEndian(UInt32(payload.count)))
            response.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0])
            response.append(contentsOf: payload)
        } else {
            let errorBody: [UInt8] = [9, 0, 0, 0, 0, 0, 0, 0]
            readLock.withLock { errorResponseBodiesStorage.append(errorBody) }
            response.append(contentsOf: errorBody)
        }
        try enqueue(response)
    }

    /// The finals of these READs in one compound.
    func respondTogether(_ responses: ArraySlice<(request: ReadRequest, payload: [UInt8])>) throws {
        var packet: [UInt8] = []
        for (index, item) in responses.enumerated() {
            let start = packet.count
            var response = try SMB2Header(
                command: SMB2Commands.read,
                credits: 1,
                messageId: item.request.header.messageId,
                treeId: item.request.header.treeId,
                sessionId: item.request.header.sessionId
            ).encode()
            response.append(contentsOf: [17, 0, 80, 0])
            response.append(contentsOf: Self.littleEndian(UInt32(item.payload.count)))
            response.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0])
            response.append(contentsOf: item.payload)

            if index < responses.count - 1 {
                let nextStart = (start + response.count + 7) & ~7
                writeUInt32LE(UInt32(nextStart - start), to: &response, at: 20)
                packet.append(contentsOf: response)
                packet.append(contentsOf: Array(repeating: 0, count: nextStart - start - response.count))
            } else {
                packet.append(contentsOf: response)
            }
        }
        try enqueue(packet)
    }

    private static func littleEndian(_ value: UInt32) -> [UInt8] {
        [
            UInt8(truncatingIfNeeded: value),
            UInt8(truncatingIfNeeded: value >> 8),
            UInt8(truncatingIfNeeded: value >> 16),
            UInt8(truncatingIfNeeded: value >> 24)
        ]
    }
}

class SMBWritePipelineScriptTransport: SMBReadPipelineScriptTransport, @unchecked Sendable {
    struct WriteRequest: Equatable, Sendable {
        let header: SMB2Header
        let offset: UInt64
        let length: UInt32
        let data: [UInt8]
    }

    private let writeLock = NSLock()
    private var writeRequestsStorage: [WriteRequest] = []
    private let writeRequestBarrier = SMBContinuationCountBarrier()
    private let remoteFileSize: UInt64
    private let retainsWriteData: Bool

    /// - Parameter retainsWriteData: `false` keeps `WriteRequest.data` empty, for a test that measures what the client holds.
    init(remoteFileSize: UInt64 = 1_234, retainsWriteData: Bool = true) {
        self.remoteFileSize = remoteFileSize
        self.retainsWriteData = retainsWriteData
        super.init()
        createFileSize = remoteFileSize
    }

    override func send(_ bytes: [UInt8]) async throws {
        let command = try smbPacketInDirectTCPStream(bytes).flatMap { try? SMB2Header.decode($0).command }
        if let packet = try smbPacketInDirectTCPStream(bytes) {
            let header = try SMB2Header.decode(packet)
            if header.command == SMB2Commands.write {
                var lengthReader = SMBByteReader(bytes: Array(packet[68..<72]))
                var offsetReader = SMBByteReader(bytes: Array(packet[72..<80]))
                var dataOffsetReader = SMBByteReader(bytes: Array(packet[66..<68]))
                let length = try lengthReader.readUInt32LE()
                let offset = try offsetReader.readUInt64LE()
                let dataOffset = Int(try dataOffsetReader.readUInt16LE())
                guard dataOffset >= SMB2Header.encodedSize + 48,
                      dataOffset <= packet.count,
                      UInt64(dataOffset) + UInt64(length) <= UInt64(packet.count) else {
                    throw SMBCodecError.invalidValue("test transport received malformed WRITE data range")
                }
                let request = WriteRequest(
                    header: header,
                    offset: offset,
                    length: length,
                    data: retainsWriteData ? Array(packet[dataOffset..<(dataOffset + Int(length))]) : []
                )
                writeLock.withLock { writeRequestsStorage.append(request) }
                writeRequestBarrier.signal()
            }
        }
        try await super.send(bytes)
        if command == SMB2Commands.queryInfo,
           let packet = try smbPacketInDirectTCPStream(bytes),
           let header = try? SMB2Header.decode(packet) {
            try respondToQueryInfo(header)
        }
        if command == SMB2Commands.flush,
           let packet = try smbPacketInDirectTCPStream(bytes),
           let header = try? SMB2Header.decode(packet) {
            try respondToStatus(header, command: SMB2Commands.flush)
        }
    }

    /// Sorted by MessageId (commit order), independent of concurrent transport send arrival.
    var writeRequests: [WriteRequest] {
        writeLock.withLock { writeRequestsStorage }.sorted { $0.header.messageId < $1.header.messageId }
    }

    func waitForWrite(atOffset offset: UInt64) async throws -> WriteRequest {
        while true {
            // Snapshot before checking the predicate so a request signaled between the two
            // operations either satisfies the predicate or this waiter's target count.
            let nextSignal = writeRequestBarrier.currentCount + 1
            if let request = writeLock.withLock({ writeRequestsStorage.first { $0.offset == offset } }) {
                return request
            }
            try await writeRequestBarrier.waitForCount(nextSignal)
        }
    }

    func respond(
        to request: WriteRequest,
        count: UInt32? = nil,
        status: UInt32 = SMB2Status.success,
        credits: UInt16 = 1
    ) throws {
        var response = try SMB2Header(
            status: status,
            command: SMB2Commands.write,
            credits: credits,
            messageId: request.header.messageId,
            treeId: request.header.treeId,
            sessionId: request.header.sessionId
        ).encode()
        if status == SMB2Status.success {
            response.append(contentsOf: [17, 0, 0, 0])
            response.append(contentsOf: Self.littleEndian(count ?? request.length))
            response.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0])
            guard response.count == SMB2Header.encodedSize + 16 else {
                throw SMBCodecError.invalidValue("test fake generated a truncated successful WRITE response")
            }
        } else {
            response.append(contentsOf: [9, 0, 0, 0, 0, 0, 0, 0])
        }
        try enqueue(response)
    }

    private func respondToQueryInfo(_ request: SMB2Header) throws {
        var response = try SMB2Header(
            command: SMB2Commands.queryInfo,
            credits: 1,
            messageId: request.messageId,
            treeId: request.treeId,
            sessionId: request.sessionId
        ).encode()
        response.append(contentsOf: [9, 0, 72, 0, 56, 0, 0, 0])
        var info = Array(repeating: UInt8(0), count: 56)
        writeUInt64LE(remoteFileSize, to: &info, at: 40)
        writeUInt64LE(4_096, to: &info, at: 32)
        response.append(contentsOf: info)
        try enqueue(response)
    }

    private func respondToStatus(_ request: SMB2Header, command: UInt16) throws {
        let response = try SMB2Header(
            command: command,
            credits: 1,
            messageId: request.messageId,
            treeId: request.treeId,
            sessionId: request.sessionId
        ).encode()
        try enqueue(response)
    }

    private static func littleEndian(_ value: UInt32) -> [UInt8] {
        [
            UInt8(truncatingIfNeeded: value),
            UInt8(truncatingIfNeeded: value >> 8),
            UInt8(truncatingIfNeeded: value >> 16),
            UInt8(truncatingIfNeeded: value >> 24)
        ]
    }
}

/// A READ or a WRITE of 1 MiB chunks through `SMBClientSession`, for the rules both directions share. The test answers
/// every request by its position, so it decides the order, the status and the credits.
struct SMBScriptedTransfer: Sendable {
    static let treeId: UInt32 = 1
    /// What `SMBReadPipelineScriptTransport` answers to the first CREATE of a session.
    static let fileId = [UInt8](repeating: 0x55, count: 8) + [UInt8](repeating: 0, count: 8)
    private static let chunkSize = 1_048_576

    let direction: SMBTransferDirection
    let session: SMBSession
    private let transport: SMBWritePipelineScriptTransport
    private let delivered = SMBDeliveredByteCount()
    private let operation: Task<Void, Error>

    init(_ direction: SMBTransferDirection, chunks: Int, session: SMBSession, transport: SMBWritePipelineScriptTransport) {
        self.direction = direction
        self.session = session
        self.transport = transport
        let client = SMBClientSession(session: session, treeId: Self.treeId)
        let size = chunks * Self.chunkSize
        operation = Task { [delivered] in
            switch direction {
            case .read:
                try await client.withReadStream(path: "file.bin", knownSize: UInt64(size)) { chunk in
                    delivered.update { $0 += chunk.count }
                }
            case .write:
                try await client.upload(path: "file.bin", data: [UInt8](repeating: 0, count: size), onProgress: { progress in
                    delivered.update { $0 = Int(progress.bytesTransferred) }
                })
            }
        }
    }

    /// Chunks the caller got from a READ, or was told the server took from a WRITE.
    var deliveredChunkCount: Int { delivered.value / Self.chunkSize }

    var requestCount: Int { requestHeaders.count }

    var requestHeaders: [SMB2Header] {
        switch direction {
        case .read: transport.readRequests.map(\.header)
        case .write: transport.writeRequests.map(\.header)
        }
    }

    func completeCreate(credits: UInt16 = 1) async throws {
        try await smbIssue102AwaitWithTimeout("CREATE of the \(direction)") {
            try await transport.waitForCommand(SMB2Commands.create)
        }
        try transport.completeCreate(credits: credits)
    }

    func waitForRequests(_ count: Int) async throws {
        try await smbIssue102AwaitWithTimeout("\(count) requests of the \(direction)") {
            try await transport.waitForCommand(direction.command, occurrence: count)
            await session.waitForSenderLoopForTesting()
        }
    }

    func respond(to index: Int, status: UInt32 = SMB2Status.success, credits: UInt16 = 1) throws {
        switch direction {
        case .read:
            let request = transport.readRequests[index]
            let payload = [UInt8](repeating: 0, count: Int(request.length))
            try transport.respond(to: request, payload: payload, status: status, credits: credits)
        case .write:
            try transport.respond(to: transport.writeRequests[index], status: status, credits: credits)
        }
    }

    func waitForDeliveredChunks(_ count: Int) async throws {
        try await smbIssue102AwaitWithTimeout("\(count) delivered chunks of the \(direction)") {
            try await delivered.waitForValue(atLeast: count * Self.chunkSize)
        }
    }

    func cancel() {
        operation.cancel()
    }

    func waitUntilStopped() async throws {
        try await smbIssue102AwaitWithTimeout("the \(direction) stops") {
            switch direction {
            case .read: await session.waitForReadTransfersStoppedForTesting()
            case .write: await session.waitForWriteTransfersStoppedForTesting()
            }
        }
    }

    func waitForEnd() async throws {
        try await smbIssue102AwaitWithTimeout("the \(direction) ends") { try await operation.value }
    }

    /// The error of a transfer can reach the caller while the CLOSE still holds a credit.
    func waitForCreditBalance(_ expected: UInt32, _ label: String) async throws {
        try await smbIssue102AwaitWithTimeout("\(label): the session has \(expected) credits again") {
            while await session.creditBalanceForTesting() != expected {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
    }
}

private final class SMBDeliveredByteCount: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = 0
    private let changes = SMBContinuationCountBarrier()

    var value: Int { lock.withLock { bytes } }

    func update(_ change: (inout Int) -> Void) {
        lock.withLock { change(&bytes) }
        changes.signal()
    }

    func waitForValue(atLeast target: Int) async throws {
        while true {
            let nextChange = changes.currentCount + 1
            if value >= target { return }
            try await changes.waitForCount(nextChange)
        }
    }
}

final class SMBWritePipelineGatedSendTransport: SMBWritePipelineScriptTransport, @unchecked Sendable {
    private let gatedOffset: UInt64
    private let sendGate = SMBContinuationAsyncGate()

    init(gatedOffset: UInt64) {
        self.gatedOffset = gatedOffset
    }

    override func send(_ bytes: [UInt8]) async throws {
        guard let packet = try smbPacketInDirectTCPStream(bytes),
              let header = try? SMB2Header.decode(packet),
              header.command == SMB2Commands.write else {
            try await super.send(bytes)
            return
        }
        var offsetReader = SMBByteReader(bytes: Array(packet[72..<80]))
        let offset = try offsetReader.readUInt64LE()
        try await super.send(bytes)
        if offset == gatedOffset {
            try await sendGate.suspend(
                timeout: .seconds(60),
                sleeper: { try await Task.sleep(for: $0) }
            )
        }
    }

    func waitUntilGatedSend() async throws {
        try await sendGate.waitUntilSuspended(
            timeout: .seconds(60),
            sleeper: { try await Task.sleep(for: $0) }
        )
    }

    func releaseGatedSend() {
        sendGate.release()
    }
}

final class SMBReadPipelineCancellationSendTransport: SMBReadPipelineScriptTransport, @unchecked Sendable {
    private let failureLock = NSLock()
    private var didFailReadSend = false

    override func send(_ bytes: [UInt8]) async throws {
        let header = try smbPacketInDirectTCPStream(bytes).flatMap { try? SMB2Header.decode($0) }
        try await super.send(bytes)
        let shouldFail = failureLock.withLock { () -> Bool in
            guard header?.command == SMB2Commands.read, !didFailReadSend else { return false }
            didFailReadSend = true
            return true
        }
        if shouldFail { throw CancellationError() }
    }
}

final class SMBContinuationAsyncGate: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
        var timeoutTask: Task<Void, Never>?
    }

    private let lock = NSLock()
    private var released = false
    private var waiters: [UUID: Waiter] = [:]
    private let suspended = SMBContinuationCountBarrier()
    private var suspensionSignalCount = 0

    var waiterCount: Int {
        lock.withLock { waiters.count }
    }

    func suspend(
        timeout: Duration,
        sleeper: @escaping @Sendable (Duration) async throws -> Void
    ) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                let shouldWait = lock.withLock { () -> Bool in
                    guard !released, !Task.isCancelled else { return false }
                    waiters[id] = Waiter(id: id, continuation: continuation)
                    suspensionSignalCount += 1
                    suspended.signal()
                    return true
                }
                guard shouldWait else {
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume()
                    }
                    return
                }
                let timeoutTask = Task { [weak self] in
                    do {
                        try await sleeper(timeout)
                    } catch {
                        return
                    }
                    self?.timeout(id: id)
                }
                let shouldCancel = lock.withLock { () -> Bool in
                    guard var waiter = waiters[id] else { return true }
                    waiter.timeoutTask = timeoutTask
                    waiters[id] = waiter
                    return false
                }
                if shouldCancel { timeoutTask.cancel() }
            }
        } onCancel: {
            self.cancel(id: id)
        }
    }

    func waitUntilSuspended(
        timeout: Duration,
        sleeper: @escaping @Sendable (Duration) async throws -> Void
    ) async throws {
        let nextSignal = lock.withLock { () -> Int? in
            guard waiters.isEmpty else { return nil }
            return suspensionSignalCount + 1
        }
        if let nextSignal {
            try await suspended.waitForCount(nextSignal, timeout: timeout, sleeper: sleeper)
        }
    }

    func release() {
        let pending = lock.withLock { () -> [Waiter] in
            released = true
            let pending = Array(waiters.values)
            waiters.removeAll()
            return pending
        }
        pending.forEach {
            $0.timeoutTask?.cancel()
            $0.continuation.resume()
        }
    }

    func reset() {
        let pending = lock.withLock { () -> [Waiter] in
            released = false
            suspensionSignalCount = 0
            let pending = Array(waiters.values)
            waiters.removeAll()
            suspended.reset()
            return pending
        }
        pending.forEach {
            $0.timeoutTask?.cancel()
            $0.continuation.resume(throwing: CancellationError())
        }
    }

    private func timeout(id: UUID) {
        let waiter = lock.withLock { waiters.removeValue(forKey: id) }
        waiter?.continuation.resume(throwing: SMBContinuationWaitTimedOut())
    }

    private func cancel(id: UUID) {
        let waiter = lock.withLock { waiters.removeValue(forKey: id) }
        waiter?.timeoutTask?.cancel()
        waiter?.continuation.resume(throwing: CancellationError())
    }
}

final class SMBContinuationBooleanLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Bool?
    private var continuation: CheckedContinuation<Bool, Never>?

    func signal(_ value: Bool) {
        let waiter = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            guard result == nil else { return nil }
            result = value
            defer { continuation = nil }
            return continuation
        }
        waiter?.resume(returning: value)
    }

    func wait() async -> Bool {
        await withCheckedContinuation { waiter in
            let ready = lock.withLock { () -> Bool? in
                if let result { return result }
                continuation = waiter
                return nil
            }
            if let ready { waiter.resume(returning: ready) }
        }
    }
}

final class SMBContinuationCloseEventLatch: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<SMBClientCloseEvent, Error>
    }

    private let lock = NSLock()
    private var eventStorage: SMBClientCloseEvent?
    private var waiters: [Waiter] = []

    var event: SMBClientCloseEvent? {
        lock.withLock { eventStorage }
    }

    var pendingWaiterCount: Int {
        lock.withLock { waiters.count }
    }

    func signal(_ event: SMBClientCloseEvent) {
        let continuations = lock.withLock { () -> [CheckedContinuation<SMBClientCloseEvent, Error>] in
            guard eventStorage == nil else { return [] }
            eventStorage = event
            let continuations = waiters.map(\.continuation)
            waiters.removeAll()
            return continuations
        }
        continuations.forEach { $0.resume(returning: event) }
    }

    func wait() async throws -> SMBClientCloseEvent {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let state = lock.withLock { () -> (event: SMBClientCloseEvent?, cancelled: Bool) in
                    if Task.isCancelled { return (nil, true) }
                    if let eventStorage { return (eventStorage, false) }
                    waiters.append(Waiter(id: waiterID, continuation: continuation))
                    return (nil, false)
                }
                if state.cancelled {
                    continuation.resume(throwing: CancellationError())
                } else if let event = state.event {
                    continuation.resume(returning: event)
                }
            }
        } onCancel: {
            self.cancelWaiter(waiterID)
        }
    }

    func reset() {
        let continuations = lock.withLock { () -> [CheckedContinuation<SMBClientCloseEvent, Error>] in
            eventStorage = nil
            let continuations = waiters.map(\.continuation)
            waiters.removeAll()
            return continuations
        }
        continuations.forEach { $0.resume(throwing: CancellationError()) }
    }

    private func cancelWaiter(_ waiterID: UUID) {
        let continuation = lock.withLock { () -> CheckedContinuation<SMBClientCloseEvent, Error>? in
            guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
            return waiters.remove(at: index).continuation
        }
        continuation?.resume(throwing: CancellationError())
    }
}

final class SMBContinuationSleeperGate: @unchecked Sendable {
    private struct SleepWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct CallWaiter {
        let id: UUID
        let target: Int
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var callCountStorage = 0
    private var sleepWaiters: [SleepWaiter] = []
    private var callWaiters: [CallWaiter] = []

    var callCount: Int {
        lock.withLock { callCountStorage }
    }

    var pendingSleepCount: Int {
        lock.withLock { sleepWaiters.count }
    }

    var pendingCallWaiterCount: Int {
        lock.withLock { callWaiters.count }
    }

    func sleep(for duration: Duration) async throws {
        _ = duration
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                let state = lock.withLock { () -> (readyCallWaiters: [CheckedContinuation<Void, Error>], cancelled: Bool) in
                    callCountStorage += 1
                    let ready = callWaiters
                        .filter { callCountStorage >= $0.target }
                        .map(\.continuation)
                    callWaiters.removeAll { callCountStorage >= $0.target }
                    if Task.isCancelled {
                        return (ready, true)
                    }
                    sleepWaiters.append(SleepWaiter(id: waiterID, continuation: continuation))
                    return (ready, false)
                }
                state.readyCallWaiters.forEach { $0.resume() }
                if state.cancelled {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            self.cancelSleepWaiter(waiterID)
        }
    }

    func waitForCallCount(_ target: Int) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let state = lock.withLock { () -> (ready: Bool, cancelled: Bool) in
                    if Task.isCancelled { return (false, true) }
                    guard callCountStorage < target else { return (true, false) }
                    callWaiters.append(CallWaiter(id: waiterID, target: target, continuation: continuation))
                    return (false, false)
                }
                if state.cancelled {
                    continuation.resume(throwing: CancellationError())
                } else if state.ready {
                    continuation.resume()
                }
            }
        } onCancel: {
            self.cancelCallWaiter(waiterID)
        }
    }

    func fireNext() {
        let continuation = lock.withLock { sleepWaiters.isEmpty ? nil : sleepWaiters.removeFirst().continuation }
        continuation?.resume()
    }

    func fireAll() {
        let continuations = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            let continuations = sleepWaiters.map(\.continuation)
            sleepWaiters.removeAll()
            return continuations
        }
        continuations.forEach { $0.resume() }
    }

    func reset() {
        let pending = lock.withLock { () -> (
            sleeps: [CheckedContinuation<Void, Error>],
            calls: [CheckedContinuation<Void, Error>]
        ) in
            let sleeps = sleepWaiters.map(\.continuation)
            let calls = callWaiters.map(\.continuation)
            sleepWaiters.removeAll()
            callWaiters.removeAll()
            callCountStorage = 0
            return (sleeps, calls)
        }
        pending.sleeps.forEach { $0.resume(throwing: CancellationError()) }
        pending.calls.forEach { $0.resume(throwing: CancellationError()) }
    }

    private func cancelSleepWaiter(_ waiterID: UUID) {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            guard let index = sleepWaiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
            return sleepWaiters.remove(at: index).continuation
        }
        continuation?.resume(throwing: CancellationError())
    }

    private func cancelCallWaiter(_ waiterID: UUID) {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            guard let index = callWaiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
            return callWaiters.remove(at: index).continuation
        }
        continuation?.resume(throwing: CancellationError())
    }
}

struct SMBIssue102WaitTimeout: Error, CustomStringConvertible {
    let label: String

    var description: String { "Timed out waiting for \(label)" }
}

private final class SMBIssue102WaitResult<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var continuation: CheckedContinuation<T, Error>?
    private var pendingResult: Result<T, Error>?

    func install(_ continuation: CheckedContinuation<T, Error>) {
        let result = lock.withLock { () -> Result<T, Error>? in
            if completed {
                let result = pendingResult
                pendingResult = nil
                return result
            }
            self.continuation = continuation
            return nil
        }
        if let result { continuation.resume(with: result) }
    }

    func finish(_ result: Result<T, Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<T, Error>? in
            guard !completed else { return nil }
            completed = true
            guard let continuation = self.continuation else {
                pendingResult = result
                return nil
            }
            self.continuation = nil
            return continuation
        }
        continuation?.resume(with: result)
    }
}

func smbIssue102AwaitWithTimeout<T: Sendable>(
    _ label: String,
    timeout: Duration = .seconds(3),
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let result = SMBIssue102WaitResult<T>()
    let operationTask = Task {
        do {
            result.finish(.success(try await operation()))
        } catch {
            result.finish(.failure(error))
        }
    }
    let timeoutTask = Task {
        do {
            try await Task.sleep(for: timeout)
        } catch {
            return
        }
        result.finish(.failure(SMBIssue102WaitTimeout(label: label)))
        operationTask.cancel()
    }
    defer { timeoutTask.cancel() }
    return try await withCheckedThrowingContinuation { continuation in
        result.install(continuation)
    }
}
