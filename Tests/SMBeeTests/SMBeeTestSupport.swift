import Foundation
import XCTest
@testable import SMBee

#if os(Linux)
import Glibc
#else
import Darwin
#endif

#if canImport(Network)
import Network
#endif

final class SMBTraceLogCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var messages: [String] {
        lock.withLock { storage }
    }

    func append(_ message: String) {
        lock.withLock { storage.append(message) }
    }
}

struct SMBTestTimeoutError: Error, CustomStringConvertible {
    let label: String
    let seconds: Double
    var description: String { "test await '\(label)' timed out after \(seconds)s (likely wire-transaction ordering deadlock)" }
}

struct SMBTestEventWaitTimedOut: Error {}

final class TransferProgressCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SMBTransferProgress] = []

    var snapshots: [SMBTransferProgress] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ progress: SMBTransferProgress) {
        lock.lock()
        storage.append(progress)
        lock.unlock()
    }
}

final class AsyncChunkSupplierRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let chunks: [[UInt8]]
    private var nextChunkIndex = 0
    private var requestedSizesStorage: [Int] = []

    init(chunks: [[UInt8]]) {
        self.chunks = chunks
    }

    var requestedSizes: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return requestedSizesStorage
    }

    @discardableResult
    func recordRequest(maxLength: Int) -> Int {
        lock.lock()
        requestedSizesStorage.append(maxLength)
        let callNumber = requestedSizesStorage.count
        lock.unlock()
        return callNumber
    }

    func nextChunk(maxLength: Int) -> [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        requestedSizesStorage.append(maxLength)
        guard nextChunkIndex < chunks.count else { return [] }
        defer { nextChunkIndex += 1 }
        return chunks[nextChunkIndex]
    }
}

final class PrefixChunkCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [[UInt8]] = []

    func append(_ chunk: [UInt8]) {
        lock.lock()
        storage.append(chunk)
        lock.unlock()
    }

    var chunks: [[UInt8]] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

final class SMBReceiveRegistrationGate: @unchecked Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)

    func blockBeforeRegistration() {
        entered.signal()
        released.wait()
    }

    func waitUntilEntered() {
        _ = entered.wait(timeout: .now() + 5)
    }

    func release() {
        released.signal()
    }
}

final class POSIXAsyncCounter: @unchecked Sendable {
    private struct Waiter {
        let target: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private let lock = NSLock()
    private var value = 0
    private var waiters: [Waiter] = []

    func increment() {
        lock.lock()
        value += 1
        var ready: [CheckedContinuation<Void, Never>] = []
        var pending: [Waiter] = []
        for waiter in waiters {
            if waiter.target <= value {
                ready.append(waiter.continuation)
            } else {
                pending.append(waiter)
            }
        }
        waiters = pending
        lock.unlock()

        for continuation in ready {
            continuation.resume()
        }
    }

    func wait(until target: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if value >= target {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(Waiter(target: target, continuation: continuation))
                lock.unlock()
            }
        }
    }
}

final class BlockingReceiveTransport: SMBTransport, @unchecked Sendable {
    private let receiveState = ReceiveState()

    func connect(host: String, port: UInt16) async throws {
        try Task.checkCancellation()
        _ = host
        _ = port
    }

    func send(_ bytes: [UInt8]) async throws {
        try Task.checkCancellation()
        _ = bytes
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        try Task.checkCancellation()
        _ = maxLength

        return try await withTaskCancellationHandler {
            try await receiveState.waitForCancellation()
        } onCancel: {
            receiveState.cancel()
        }
    }

    func close() {
        receiveState.cancel()
    }
}

final class ScriptedBlockingReceiveTransport: SMBTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let receiveState = ReceiveState()
    private var inbound: [UInt8]
    private var outboundStorage: [UInt8] = []
    private var blocked = false
    private var blockedWaiters: [CheckedContinuation<Void, Never>] = []
    private var closeCountStorage = 0

    init(inbound: [UInt8]) {
        self.inbound = inbound
    }

    var didBlockAfterScript: Bool {
        lock.withLock { blocked }
    }

    var outbound: [UInt8] {
        lock.withLock { outboundStorage }
    }

    var closeCount: Int {
        lock.withLock { closeCountStorage }
    }

    func waitUntilBlockedAfterScript() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if blocked {
                lock.unlock()
                continuation.resume()
            } else {
                blockedWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func connect(host: String, port: UInt16) async throws {
        try Task.checkCancellation()
        _ = host
        _ = port
    }

    func send(_ bytes: [UInt8]) async throws {
        try Task.checkCancellation()
        lock.withLock {
            outboundStorage.append(contentsOf: bytes)
        }
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        try Task.checkCancellation()
        let state = lock.withLock { () -> ([UInt8]?, [CheckedContinuation<Void, Never>]) in
            guard !inbound.isEmpty else {
                blocked = true
                let waiters = blockedWaiters
                blockedWaiters.removeAll()
                return (nil, waiters)
            }
            let count = min(maxLength, inbound.count)
            let chunk = Array(inbound.prefix(count))
            inbound.removeFirst(count)
            return (chunk, [])
        }
        for waiter in state.1 { waiter.resume() }
        if let chunk = state.0 {
            return chunk
        }
        return try await withTaskCancellationHandler {
            try await receiveState.waitForCancellation()
        } onCancel: {
            receiveState.cancel()
        }
    }

    func close() {
        lock.withLock { closeCountStorage += 1 }
        receiveState.cancel()
    }
}

final class BlockingSendTransport: SMBTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var inbound: [UInt8]
    private var sendContinuation: CheckedContinuation<Void, Error>?
    private var firstSend = true
    private var sendStarted = false
    private var sendCancellationObserved = false
    private var outboundStorage: [UInt8] = []
    private var receiveContinuation: CheckedContinuation<[UInt8], Error>?
    private var receiveLimit = 0

    init(inbound: [UInt8]) {
        self.inbound = inbound
    }

    var isSendStarted: Bool { lock.withLock { sendStarted } }
    var didObserveSendCancellation: Bool { lock.withLock { sendCancellationObserved } }
    var outbound: [UInt8] { lock.withLock { outboundStorage } }

    func connect(host: String, port: UInt16) async throws {
        _ = host
        _ = port
    }

    func send(_ bytes: [UInt8]) async throws {
        let shouldBlock = lock.withLock { () -> Bool in
            sendStarted = true
            if firstSend {
                firstSend = false
                return true
            }
            return false
        }
        if shouldBlock {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock { sendContinuation = continuation }
            }
            if Task.isCancelled {
                lock.withLock { sendCancellationObserved = true }
                throw CancellationError()
            }
        }
        lock.withLock { outboundStorage.append(contentsOf: bytes) }
    }

    func releaseBlockedSend() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            let continuation = sendContinuation
            sendContinuation = nil
            return continuation
        }
        continuation?.resume()
    }

    func appendInbound(_ bytes: [UInt8]) {
        let result = lock.withLock { () -> (CheckedContinuation<[UInt8], Error>?, [UInt8]?) in
            inbound.append(contentsOf: bytes)
            let continuation = receiveContinuation
            receiveContinuation = nil
            guard let continuation else { return (nil, nil) }
            let count = min(receiveLimit, inbound.count)
            let chunk = Array(inbound.prefix(count))
            inbound.removeFirst(count)
            receiveLimit = 0
            return (continuation, chunk)
        }
        if let continuation = result.0, let chunk = result.1 {
            continuation.resume(returning: chunk)
        }
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            let chunk = lock.withLock { () -> [UInt8]? in
                guard !inbound.isEmpty else {
                    receiveContinuation = continuation
                    receiveLimit = maxLength
                    return nil
                }
                let count = min(maxLength, inbound.count)
                let chunk = Array(inbound.prefix(count))
                inbound.removeFirst(count)
                return chunk
            }
            if let chunk {
                continuation.resume(returning: chunk)
            }
        }
    }

    func close() {}
}

final class InterleavingPOSIXWriter: @unchecked Sendable {
    private let lock = NSLock()
    private let aRestGate = DispatchSemaphore(value: 0)
    private let aRestCounter = POSIXAsyncCounter()
    private let enqueueCounter = POSIXAsyncCounter()
    private var didEnterARest = false
    private var enqueueCount = 0
    private var outboundStorage: [UInt8] = []

    var outbound: [UInt8] { lock.withLock { outboundStorage } }
    var isARestBlocked: Bool { lock.withLock { didEnterARest } }
    var didEnqueueBothSends: Bool { lock.withLock { enqueueCount >= 2 } }

    func markEnqueued() {
        lock.withLock { enqueueCount += 1 }
        enqueueCounter.increment()
    }

    func write(_ descriptor: Int32, _ bytes: [UInt8], _ offset: Int) -> Int {
        _ = descriptor
        if bytes == [1, 2, 3], offset == 0 {
            lock.withLock { outboundStorage.append(1) }
            return 1
        }
        if bytes == [1, 2, 3], offset == 1 {
            lock.withLock { didEnterARest = true }
            aRestCounter.increment()
            aRestGate.wait()
            lock.withLock { outboundStorage.append(contentsOf: [2, 3]) }
            return 2
        }
        if bytes == [9, 9] {
            lock.withLock {
                outboundStorage.append(contentsOf: bytes[offset...])
            }
            return bytes.count - offset
        }
        lock.withLock { outboundStorage.append(contentsOf: bytes[offset...]) }
        return bytes.count - offset
    }

    func releaseA() {
        aRestGate.signal()
    }

    func waitForARest() async {
        await aRestCounter.wait(until: 1)
    }

    func waitForEnqueues(_ count: Int) async {
        await enqueueCounter.wait(until: count)
    }
}

final class BlockingPOSIXWriter: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private let startedCounter = POSIXAsyncCounter()
    private var started = false
    private var callCountStorage = 0
    private var outboundStorage: [UInt8] = []
    private var descriptorsStorage: [Int32] = []
    private var didBlockStorage = false

    var isStarted: Bool { lock.withLock { started } }
    var callCount: Int { lock.withLock { callCountStorage } }
    var outbound: [UInt8] { lock.withLock { outboundStorage } }
    var descriptors: [Int32] { lock.withLock { descriptorsStorage } }

    func write(_ descriptor: Int32, _ bytes: [UInt8], _ offset: Int) -> Int {
        lock.withLock {
            started = true
            callCountStorage += 1
            descriptorsStorage.append(descriptor)
        }
        let shouldBlock = lock.withLock { () -> Bool in
            guard offset == 0, !didBlockStorage else { return false }
            didBlockStorage = true
            return true
        }
        if shouldBlock {
            lock.withLock { outboundStorage.append(bytes[0]) }
            // Signal only after the partial byte is visible: waitForStart() callers assert
            // on `outbound`, and incrementing earlier lets a slow runner observe an empty
            // buffer between the signal and the append (observed on Linux CI).
            startedCounter.increment()
            gate.wait()
            return 1
        }
        lock.withLock { outboundStorage.append(contentsOf: bytes[offset...]) }
        startedCounter.increment()
        return bytes.count - offset
    }

    func release() {
        gate.signal()
    }

    func waitForStart() async {
        await startedCounter.wait(until: 1)
    }
}

final class BlockingPOSIXReader: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private let startedCounter = POSIXAsyncCounter()
    private var callCountStorage = 0
    private var descriptorsStorage: [Int32] = []

    var callCount: Int { lock.withLock { callCountStorage } }
    var descriptors: [Int32] { lock.withLock { descriptorsStorage } }

    func read(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ maxLength: Int) -> Int {
        lock.withLock {
            callCountStorage += 1
            descriptorsStorage.append(descriptor)
        }
        startedCounter.increment()
        gate.wait()
        guard maxLength > 0 else { return 0 }
        buffer?.storeBytes(of: UInt8(1), as: UInt8.self)
        return 1
    }

    func release() {
        gate.signal()
    }

    func waitForStart() async {
        await startedCounter.wait(until: 1)
    }
}

/// Wraps the live send / recv / shutdown / close so a test can put a real syscall into a
/// kernel-blocked state and see what the transport did around it (issues/073): whether the
/// shutdown reached a syscall that was still inside the kernel, and whether the physical close
/// waited until that syscall had returned.
final class LivePOSIXSyscallProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var enteredStorage = 0
    private var returnedStorage = 0
    private var insideAtShutdownStorage: [Bool] = []
    private var insideAtCloseStorage: [Bool] = []

    /// (calls entered, whether one is still inside the syscall)
    var snapshot: (entered: Int, inside: Bool) {
        lock.withLock { (enteredStorage, enteredStorage > returnedStorage) }
    }
    var insideAtShutdown: [Bool] { lock.withLock { insideAtShutdownStorage } }
    var insideAtClose: [Bool] { lock.withLock { insideAtCloseStorage } }

    func write(_ descriptor: Int32, _ bytes: [UInt8], _ offset: Int) throws -> Int {
        lock.withLock { enteredStorage += 1 }
        defer { lock.withLock { returnedStorage += 1 } }
        return try POSIXSocketTransport.liveWriter(descriptor, bytes, offset)
    }

    func read(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ maxLength: Int) -> Int {
        lock.withLock { enteredStorage += 1 }
        defer { lock.withLock { returnedStorage += 1 } }
        return POSIXSocketTransport.liveReader(descriptor, buffer, maxLength)
    }

    func shutdown(_ descriptor: Int32) {
        lock.withLock { insideAtShutdownStorage.append(enteredStorage > returnedStorage) }
        POSIXSocketTransport.liveShutdown(descriptor)
    }

    func close(_ descriptor: Int32) {
        lock.withLock { insideAtCloseStorage.append(enteredStorage > returnedStorage) }
        POSIXSocketTransport.liveClose(descriptor)
    }
}

final class POSIXSendEnqueueRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let counter = POSIXAsyncCounter()
    private var countStorage = 0

    var count: Int { lock.withLock { countStorage } }

    func mark() {
        lock.withLock { countStorage += 1 }
        counter.increment()
    }

    func waitForCount(_ count: Int) async {
        await counter.wait(until: count)
    }
}

final class FailingPOSIXWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var callCountStorage = 0

    var callCount: Int { lock.withLock { callCountStorage } }

    func write(_ descriptor: Int32, _ bytes: [UInt8], _ offset: Int) throws -> Int {
        _ = descriptor
        _ = bytes
        _ = offset
        let callCount = lock.withLock { () -> Int in
            callCountStorage += 1
            return callCountStorage
        }
        if callCount == 1 {
            return 1
        }
        throw SMBTransportError.socketFailure("injected send failure")
    }
}

final class EINTRPOSIXWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var callCountStorage = 0

    var callCount: Int { lock.withLock { callCountStorage } }

    func write(_ descriptor: Int32, _ bytes: [UInt8], _ offset: Int) -> Int {
        _ = descriptor
        let callCount = lock.withLock { () -> Int in
            callCountStorage += 1
            return callCountStorage
        }
        if callCount == 1 {
            setPOSIXErrno(EINTR)
            return -1
        }
        return bytes.count - offset
    }
}

func setPOSIXErrno(_ value: Int32) {
#if os(Linux)
    Glibc.errno = value
#else
    Darwin.errno = value
#endif
}

enum POSIXLifecycleOperation: Equatable {
    case shutdown
    case close
}

struct POSIXLifecycleEvent: Equatable {
    let operation: POSIXLifecycleOperation
    let descriptor: Int32
}

final class POSIXLifecycleRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let shutdownCounter = POSIXAsyncCounter()
    private let closeCounter = POSIXAsyncCounter()
    private var shutdownCountStorage = 0
    private var closeCountStorage = 0
    private var eventsStorage: [POSIXLifecycleEvent] = []

    var shutdownCount: Int { lock.withLock { shutdownCountStorage } }
    var closeCount: Int { lock.withLock { closeCountStorage } }
    var events: [POSIXLifecycleEvent] { lock.withLock { eventsStorage } }

    func shutdown(_ descriptor: Int32) {
        lock.withLock {
            shutdownCountStorage += 1
            eventsStorage.append(POSIXLifecycleEvent(operation: .shutdown, descriptor: descriptor))
        }
        shutdownCounter.increment()
    }

    func close(_ descriptor: Int32) {
        lock.withLock {
            closeCountStorage += 1
            eventsStorage.append(POSIXLifecycleEvent(operation: .close, descriptor: descriptor))
        }
        closeCounter.increment()
    }

    func waitForClose() async {
        await closeCounter.wait(until: 1)
    }

    func waitForShutdown() async {
        await shutdownCounter.wait(until: 1)
    }
}

struct POSIXConnectFakeSocketOption: Equatable {
    let level: Int32
    let option: Int32
    let value: Int32?
    let length: socklen_t
}

enum POSIXConnectFakeEvent: Equatable {
    case connect(result: Int32, errno: Int32)
    case connectReady
    case setSocketOption(POSIXConnectFakeSocketOption)
    case connectReturned
    case pollStarted
    case shutdown
    case pollReturned
    case restoreStarted
    case restoreReturned
    case close
}

final class POSIXConnectFakeEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [POSIXConnectFakeEvent] = []

    var events: [POSIXConnectFakeEvent] { lock.withLock { storage } }

    func append(_ event: POSIXConnectFakeEvent) {
        lock.withLock { storage.append(event) }
    }
}

struct POSIXConnectFakePollStep {
    let result: Int32
    let errno: Int32
    let revents: Int16
    let clockAdvance: Duration

    init(
        result: Int32,
        errno: Int32 = 0,
        revents: Int16 = 0,
        clockAdvance: Duration = .zero
    ) {
        self.result = result
        self.errno = errno
        self.revents = revents
        self.clockAdvance = clockAdvance
    }
}

final class POSIXConnectSyscallFake: @unchecked Sendable {
    let descriptor: Int32 = 73
    let originalFlags: Int32 = 0
    let events = POSIXConnectFakeEventRecorder()
    let syscallEvents = POSIXConnectFakeEventRecorder()

    private let lock = NSLock()
    private let pollCondition = NSCondition()
    private let restoreCondition = NSCondition()
    private let pollStartCounter = POSIXAsyncCounter()
    private let restoreStartCounter = POSIXAsyncCounter()
    private var nowStorage = ContinuousClock().now
    private var connectResults: [POSIXSocketCallResult<Int32>]
    private var pollSteps: [POSIXConnectFakePollStep]
    private var socketErrors: [POSIXSocketCallResult<Int32>]
    private var restoreResult: POSIXSocketCallResult<Int32>
    private var shouldBlockPoll = false
    private var shouldBlockRestore = false
    private var releasePoll = false
    private var releaseRestore = false
    private var pollTimeoutStorage: [Int32] = []
    private var connectCountStorage = 0
    private var getSocketErrorCountStorage = 0
    private var restoreCountStorage = 0
    private var socketOptionCallsStorage: [POSIXConnectFakeSocketOption] = []
    private var failedSocketOptionCountStorage = 0
    private let failingSocketOption: Int32?
    private let socketOptionFailureErrno: Int32

    init(
        connectResults: [POSIXSocketCallResult<Int32>] = [POSIXSocketCallResult(-1, errno: EINPROGRESS)],
        pollSteps: [POSIXConnectFakePollStep] = [
            POSIXConnectFakePollStep(result: 1, revents: Int16(POLLOUT))
        ],
        socketErrors: [POSIXSocketCallResult<Int32>] = [POSIXSocketCallResult(0)],
        restoreResult: POSIXSocketCallResult<Int32> = POSIXSocketCallResult(0),
        failingSocketOption: Int32? = nil,
        socketOptionFailureErrno: Int32 = EINVAL,
        blockPoll: Bool = false,
        blockRestore: Bool = false
    ) {
        self.connectResults = connectResults
        self.pollSteps = pollSteps
        self.socketErrors = socketErrors
        self.restoreResult = restoreResult
        self.failingSocketOption = failingSocketOption
        self.socketOptionFailureErrno = socketOptionFailureErrno
        self.shouldBlockPoll = blockPoll
        self.shouldBlockRestore = blockRestore
    }

    var pollTimeouts: [Int32] { lock.withLock { pollTimeoutStorage } }
    var connectCount: Int { lock.withLock { connectCountStorage } }
    var getSocketErrorCount: Int { lock.withLock { getSocketErrorCountStorage } }
    var restoreCount: Int { lock.withLock { restoreCountStorage } }
    var socketOptionCalls: [POSIXConnectFakeSocketOption] { lock.withLock { socketOptionCallsStorage } }
    var failedSocketOptionCount: Int { lock.withLock { failedSocketOptionCountStorage } }

    private func validateDescriptor(_ actual: Int32, operation: String) -> Bool {
        guard actual == descriptor else {
            XCTFail("\(operation) used descriptor \(actual), expected \(descriptor)")
            return false
        }
        return true
    }

    var syscalls: POSIXSocketSyscalls {
        POSIXSocketSyscalls(
            socket: { [self] _, _, _ in POSIXSocketCallResult(descriptor) },
            connect: { [self] actualDescriptor, _, _ in
                guard validateDescriptor(actualDescriptor, operation: "connect") else {
                    return POSIXSocketCallResult<Int32>(-1, errno: EIO)
                }
                let result = lock.withLock {
                    connectCountStorage += 1
                    guard !connectResults.isEmpty else {
                        XCTFail("connectResults script exhausted")
                        return POSIXSocketCallResult<Int32>(-1, errno: EIO)
                    }
                    return connectResults.removeFirst()
                }
                syscallEvents.append(.connect(result: result.value, errno: result.errno))
                return result
            },
            fcntl: { [self] actualDescriptor, command, value in
                guard validateDescriptor(actualDescriptor, operation: "fcntl") else {
                    return POSIXSocketCallResult<Int32>(-1, errno: EIO)
                }
                if command == F_GETFL { return POSIXSocketCallResult(originalFlags) }
                guard command == F_SETFL else {
                    XCTFail("fcntl used command \(command), expected F_GETFL or F_SETFL")
                    return POSIXSocketCallResult<Int32>(-1, errno: EIO)
                }
                if value != originalFlags { return POSIXSocketCallResult(0) }

                lock.withLock { restoreCountStorage += 1 }
                events.append(.restoreStarted)
                restoreStartCounter.increment()
                restoreCondition.lock()
                while shouldBlockRestore && !releaseRestore {
                    restoreCondition.wait()
                }
                restoreCondition.unlock()
                events.append(.restoreReturned)
                if restoreResult.value >= 0 {
                    syscallEvents.append(.connectReady)
                }
                return restoreResult
            },
            poll: { [self] actualDescriptor, requestedEvents, timeout in
                guard validateDescriptor(actualDescriptor, operation: "poll") else {
                    return POSIXSocketCallResult(
                        POSIXSocketPollValue(result: -1, revents: 0),
                        errno: EIO
                    )
                }
                guard requestedEvents == Int16(POLLOUT) else {
                    XCTFail("poll requested events \(requestedEvents), expected POLLOUT")
                    return POSIXSocketCallResult(
                        POSIXSocketPollValue(result: -1, revents: 0),
                        errno: EIO
                    )
                }
                let step = lock.withLock { () -> POSIXConnectFakePollStep in
                    pollTimeoutStorage.append(timeout)
                    guard !pollSteps.isEmpty else {
                        XCTFail("pollSteps script exhausted")
                        return POSIXConnectFakePollStep(result: -1, errno: EIO)
                    }
                    return pollSteps.removeFirst()
                }
                events.append(.pollStarted)
                pollStartCounter.increment()
                pollCondition.lock()
                while shouldBlockPoll && !releasePoll {
                    pollCondition.wait()
                }
                pollCondition.unlock()
                lock.withLock { nowStorage = nowStorage.advanced(by: step.clockAdvance) }
                events.append(.pollReturned)
                return POSIXSocketCallResult(
                    POSIXSocketPollValue(result: step.result, revents: step.revents),
                    errno: step.errno
                )
            },
            getSocketError: { [self] actualDescriptor in
                guard validateDescriptor(actualDescriptor, operation: "getsockopt(SO_ERROR)") else {
                    return POSIXSocketCallResult(
                        POSIXSocketErrorValue(result: -1, socketError: 0),
                        errno: EIO
                    )
                }
                return lock.withLock {
                    getSocketErrorCountStorage += 1
                    guard !socketErrors.isEmpty else {
                        XCTFail("socketErrors script exhausted")
                        return POSIXSocketCallResult(
                            POSIXSocketErrorValue(result: -1, socketError: 0),
                            errno: EIO
                        )
                    }
                    let entry = socketErrors.removeFirst()
                    return POSIXSocketCallResult(
                        POSIXSocketErrorValue(
                            result: entry.errno == 0 ? 0 : -1,
                            socketError: entry.value
                        ),
                        errno: entry.errno
                    )
                }
            },
            setSocketOption: { [self] actualDescriptor, level, option, value, length in
                guard validateDescriptor(actualDescriptor, operation: "setsockopt") else {
                    return POSIXSocketCallResult<Int32>(-1, errno: EIO)
                }
                let call = POSIXConnectFakeSocketOption(
                    level: level,
                    option: option,
                    value: value?.load(as: Int32.self),
                    length: length
                )
                lock.withLock { socketOptionCallsStorage.append(call) }
                syscallEvents.append(.setSocketOption(call))
                if let failingSocketOption, option == failingSocketOption {
                    lock.withLock { failedSocketOptionCountStorage += 1 }
                    return POSIXSocketCallResult<Int32>(-1, errno: socketOptionFailureErrno)
                }
                return POSIXSocketCallResult(0)
            },
            now: { [self] in lock.withLock { nowStorage } }
        )
    }

    func shutdown(_ descriptor: Int32) {
        XCTAssertEqual(descriptor, self.descriptor)
        events.append(.shutdown)
    }

    func close(_ descriptor: Int32) {
        XCTAssertEqual(descriptor, self.descriptor)
        events.append(.close)
    }

    func waitForPollStart() async {
        await pollStartCounter.wait(until: 1)
    }

    func waitForRestoreStart() async {
        await restoreStartCounter.wait(until: 1)
    }

    func unblockPoll() {
        pollCondition.lock()
        releasePoll = true
        pollCondition.broadcast()
        pollCondition.unlock()
    }

    func unblockRestore() {
        restoreCondition.lock()
        releaseRestore = true
        restoreCondition.broadcast()
        restoreCondition.unlock()
    }
}

final class FailingReceiveTransport: SMBTransport, @unchecked Sendable {
    let failure: Error

    init(failure: Error) {
        self.failure = failure
    }

    func connect(host: String, port: UInt16) async throws {
        try Task.checkCancellation()
        _ = host
        _ = port
    }

    func send(_ bytes: [UInt8]) async throws {
        try Task.checkCancellation()
        _ = bytes
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        try Task.checkCancellation()
        _ = maxLength
        throw failure
    }

    func close() {}
}

final class FailingSendTransport: SMBTransport, @unchecked Sendable {
    let failure: Error
    // Recorded so tests can prove the session actually closed the transport (not just
    // failed the pending requests) after a non-cancellation send failure.
    private let lock = NSLock()
    private var closeCallCount = 0

    var closeCount: Int { lock.withLock { closeCallCount } }

    init(failure: Error) {
        self.failure = failure
    }

    func connect(host: String, port: UInt16) async throws {
        try Task.checkCancellation()
        _ = host
        _ = port
    }

    func send(_ bytes: [UInt8]) async throws {
        try Task.checkCancellation()
        _ = bytes
        throw failure
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        try Task.checkCancellation()
        _ = maxLength
        return []
    }

    func close() {
        lock.withLock { closeCallCount += 1 }
    }
}

final class FailingConnectTransport: SMBTransport, @unchecked Sendable {
    let failure: Error

    init(failure: Error) {
        self.failure = failure
    }

    func connect(host: String, port: UInt16) async throws {
        try Task.checkCancellation()
        _ = host
        _ = port
        throw failure
    }

    func send(_ bytes: [UInt8]) async throws {
        try Task.checkCancellation()
        _ = bytes
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        try Task.checkCancellation()
        _ = maxLength
        return []
    }

    func close() {}
}

actor ChangeNotifyEventAccumulator {
    private(set) var sawOverflow = false
    private var changeNames: [String] = []

    func record(_ event: SMBChangeNotifyEvent) {
        switch event {
        case .overflow:
            sawOverflow = true
        case .changes(let changes):
            changeNames.append(contentsOf: changes.map(\.name))
        }
    }

    func containsChange(named name: String) -> Bool {
        changeNames.contains(name)
    }
}

final class TransportFactorySequence: @unchecked Sendable {
    private let lock = NSLock()
    private var transports: [SMBTransport]
    private(set) var makeCount = 0

    init(_ transports: [SMBTransport]) {
        self.transports = transports
    }

    func make() -> SMBTransport {
        lock.lock()
        defer { lock.unlock() }
        makeCount += 1
        return transports.removeFirst()
    }
}

final class ControlledReceiveTransport: SMBTransport, @unchecked Sendable {
    private struct PendingReceive {
        let id: UUID
        var maxLength: Int
        var continuation: CheckedContinuation<[UInt8], Error>
    }

    private struct ReceiveCountWaiter {
        let target: Int
        let continuation: CheckedContinuation<Void, Error>
        var timeoutTask: Task<Void, Never>?
    }

    private struct PendingSend {
        let id: UUID
        let bytes: [UInt8]
        let continuation: CheckedContinuation<Void, Error>
    }

    private enum WaitEvent {
        case sendAttempt(Int)
        case outboundFrames(Int)
        case blockedSendCount(Int)
        case receiveBlocked
    }

    private let lock = NSLock()
    private var inbound: [UInt8] = []
    private var pending: PendingReceive?
    private var outboundStorage: [UInt8] = []
    private var closeCountStorage = 0
    private var receiveCountStorage = 0
    private var sendAttemptCountStorage = 0
    private var outboundFrameCountStorage = 0
    private var activeReceiveCountStorage = 0
    private var maxConcurrentReceiveCountStorage = 0
    private var receiveCountWaiters: [UUID: ReceiveCountWaiter] = [:]
    private var receiveBlockedWaiters: [UUID: ReceiveCountWaiter] = [:]
    private var sendAttemptWaiters: [UUID: ReceiveCountWaiter] = [:]
    private var outboundFrameWaiters: [UUID: ReceiveCountWaiter] = [:]
    private var blockedSendCountWaiters: [UUID: ReceiveCountWaiter] = [:]
    private var blockedSends: [PendingSend] = []
    private var blockNextSendCount = 0
    private var isInputFinished = false
    private var isClosed = false

    var outbound: [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        return outboundStorage
    }

    var closeCount: Int {
        lock.withLock { closeCountStorage }
    }

    var receiveCount: Int {
        lock.withLock { receiveCountStorage }
    }

    var maxConcurrentReceiveCount: Int {
        lock.withLock { maxConcurrentReceiveCountStorage }
    }

    var activeReceiveCount: Int {
        lock.withLock { activeReceiveCountStorage }
    }

    var sendAttemptCount: Int {
        lock.withLock { sendAttemptCountStorage }
    }

    var blockedSendCount: Int {
        lock.withLock { blockedSends.count }
    }

    var hasPendingReceive: Bool {
        lock.withLock { pending != nil }
    }

    var firstBlockedSendBytes: [UInt8]? {
        lock.withLock { blockedSends.first?.bytes }
    }

    func connect(host: String, port: UInt16) async throws {
        try Task.checkCancellation()
        _ = host
        _ = port
        try lock.withLock {
            guard !isClosed else { throw SMBTransportError.connectionClosed }
        }
    }

    func send(_ bytes: [UInt8]) async throws {
        try Task.checkCancellation()
        let sendID = UUID()
        let shouldBlock = try lock.withLock { () throws -> Bool in
            guard !isClosed else { throw SMBTransportError.connectionClosed }
            sendAttemptCountStorage += 1
            if blockNextSendCount > 0 {
                blockNextSendCount -= 1
                return true
            }
            return false
        }
        signalSatisfiedSendAttemptWaiters()
        if shouldBlock {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let failure: Error? = lock.withLock {
                        if Task.isCancelled { return CancellationError() }
                        if isClosed { return SMBTransportError.connectionClosed }
                        blockedSends.append(PendingSend(id: sendID, bytes: bytes, continuation: continuation))
                        return nil
                    }
                    if let failure {
                        continuation.resume(throwing: failure)
                    } else {
                        signalSatisfiedBlockedSendCountWaiters()
                    }
                }
            } onCancel: {
                self.cancelBlockedSend(id: sendID)
            }
            try Task.checkCancellation()
        }
        try lock.withLock {
            guard !isClosed else { throw SMBTransportError.connectionClosed }
            outboundStorage.append(contentsOf: bytes)
            outboundFrameCountStorage += 1
        }
        signalSatisfiedOutboundFrameWaiters()
    }

    func blockNextSend() {
        lock.withLock { blockNextSendCount += 1 }
    }

    func releaseBlockedSend() {
        let send = lock.withLock { blockedSends.isEmpty ? nil : blockedSends.removeFirst() }
        send?.continuation.resume()
    }

    func waitForSendAttemptCount(
        atLeast target: Int,
        timeout: Duration,
        sleeper: @escaping @Sendable (Duration) async throws -> Void
    ) async throws {
        try await waitForEvent(
            event: .sendAttempt(target),
            timeout: timeout,
            sleeper: sleeper,
            timeoutHandler: { self.timeoutSendAttemptWaiter(id: $0) },
            cancelHandler: { self.cancelSendAttemptWaiter(id: $0) }
        )
    }

    func waitForOutboundFrameCount(
        atLeast target: Int,
        timeout: Duration,
        sleeper: @escaping @Sendable (Duration) async throws -> Void
    ) async throws {
        try await waitForEvent(
            event: .outboundFrames(target),
            timeout: timeout,
            sleeper: sleeper,
            timeoutHandler: { self.timeoutOutboundFrameWaiter(id: $0) },
            cancelHandler: { self.cancelOutboundFrameWaiter(id: $0) }
        )
    }

    /// Unlike the attempt counter, this event fires only after `blockedSends` owns the send continuation.
    func waitForBlockedSendCount(
        atLeast target: Int,
        timeout: Duration,
        sleeper: @escaping @Sendable (Duration) async throws -> Void
    ) async throws {
        try await waitForEvent(
            event: .blockedSendCount(target),
            timeout: timeout,
            sleeper: sleeper,
            timeoutHandler: { self.timeoutBlockedSendCountWaiter(id: $0) },
            cancelHandler: { self.cancelBlockedSendCountWaiter(id: $0) }
        )
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        try Task.checkCancellation()
        let receiveID = UUID()
        lock.withLock {
            receiveCountStorage += 1
            activeReceiveCountStorage += 1
            maxConcurrentReceiveCountStorage = max(maxConcurrentReceiveCountStorage, activeReceiveCountStorage)
        }
        signalSatisfiedReceiveCountWaiters()
        defer { lock.withLock { activeReceiveCountStorage -= 1 } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let chunk: [UInt8]?
                let closed: Bool
                let alreadyPending: Bool
                let cancelled: Bool
                let didBlock: Bool

                lock.lock()
                if Task.isCancelled {
                    closed = false
                    chunk = nil
                    alreadyPending = false
                    cancelled = true
                    didBlock = false
                } else if isClosed {
                    closed = true
                    chunk = nil
                    alreadyPending = false
                    cancelled = false
                    didBlock = false
                } else if let pending {
                    closed = false
                    chunk = nil
                    alreadyPending = pending.id != receiveID
                    cancelled = false
                    didBlock = false
                } else if inbound.isEmpty {
                    closed = false
                    chunk = isInputFinished ? [] : nil
                    alreadyPending = false
                    cancelled = false
                    if chunk == nil {
                        pending = PendingReceive(id: receiveID, maxLength: maxLength, continuation: continuation)
                        didBlock = true
                    } else {
                        didBlock = false
                    }
                } else {
                    closed = false
                    alreadyPending = false
                    cancelled = false
                    didBlock = false
                    let count = min(maxLength, inbound.count)
                    chunk = Array(inbound.prefix(count))
                    inbound.removeFirst(count)
                }
                lock.unlock()

                if didBlock { signalReceiveBlockedWaiters() }

                if cancelled {
                    continuation.resume(throwing: CancellationError())
                } else if closed {
                    continuation.resume(throwing: SMBTransportError.connectionClosed)
                } else if alreadyPending {
                    continuation.resume(throwing: SMBCodecError.invalidValue("concurrent receive on one-reader test transport"))
                } else if let chunk {
                    continuation.resume(returning: chunk)
                }
            }
        } onCancel: {
            self.cancelPendingReceive(id: receiveID)
        }
    }

    func enqueueInbound(_ bytes: [UInt8]) {
        let pendingReceive: PendingReceive?
        let chunk: [UInt8]?

        lock.lock()
        inbound.append(contentsOf: bytes)
        if let pending {
            let count = min(pending.maxLength, inbound.count)
            chunk = Array(inbound.prefix(count))
            inbound.removeFirst(count)
            pendingReceive = pending
            self.pending = nil
        } else {
            chunk = nil
            pendingReceive = nil
        }
        lock.unlock()

        if let pendingReceive, let chunk {
            pendingReceive.continuation.resume(returning: chunk)
        }
    }

    func close() {
        let teardown = lock.withLock { () -> (PendingReceive?, [PendingSend]) in
            closeCountStorage += 1
            isClosed = true
            let receive = pending
            pending = nil
            let sends = blockedSends
            blockedSends.removeAll()
            return (receive, sends)
        }
        teardown.0?.continuation.resume(throwing: SMBTransportError.connectionClosed)
        teardown.1.forEach { $0.continuation.resume(throwing: SMBTransportError.connectionClosed) }
        drainReceiveCountWaiters(error: SMBTransportError.connectionClosed)
        drainSendAttemptWaiters(error: SMBTransportError.connectionClosed)
        drainOutboundFrameWaiters(error: SMBTransportError.connectionClosed)
        drainBlockedSendCountWaiters(error: SMBTransportError.connectionClosed)
        drainReceiveBlockedWaiters(error: SMBTransportError.connectionClosed)
    }

    func reset() {
        let pendingReceive = lock.withLock { () -> (PendingReceive?, [PendingSend]) in
            let result = pending
            pending = nil
            inbound.removeAll()
            outboundStorage.removeAll()
            closeCountStorage = 0
            receiveCountStorage = 0
            maxConcurrentReceiveCountStorage = 0
            sendAttemptCountStorage = 0
            outboundFrameCountStorage = 0
            blockNextSendCount = 0
            isInputFinished = false
            isClosed = false
            let sends = blockedSends
            blockedSends.removeAll()
            return (result, sends)
        }
        pendingReceive.0?.continuation.resume(throwing: CancellationError())
        pendingReceive.1.forEach { $0.continuation.resume(throwing: CancellationError()) }
        drainReceiveCountWaiters(error: CancellationError())
        drainSendAttemptWaiters(error: CancellationError())
        drainOutboundFrameWaiters(error: CancellationError())
        drainBlockedSendCountWaiters(error: CancellationError())
        drainReceiveBlockedWaiters(error: CancellationError())
    }

    func finishInput() {
        let receive = lock.withLock { () -> PendingReceive? in
            isInputFinished = true
            guard inbound.isEmpty else { return nil }
            defer { pending = nil }
            return pending
        }
        receive?.continuation.resume(returning: [])
    }

    func waitForReceiveCount(
        atLeast target: Int,
        timeout: Duration,
        sleeper: @escaping @Sendable (Duration) async throws -> Void
    ) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if receiveCountStorage >= target {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                if isClosed {
                    lock.unlock()
                    continuation.resume(throwing: SMBTransportError.connectionClosed)
                    return
                }
                receiveCountWaiters[waiterID] = ReceiveCountWaiter(target: target, continuation: continuation)
                lock.unlock()

                let timeoutTask = Task { [weak self] in
                    do {
                        try await sleeper(timeout)
                    } catch {
                        return
                    }
                    self?.timeoutReceiveCountWaiter(id: waiterID)
                }
                lock.lock()
                if var waiter = receiveCountWaiters[waiterID] {
                    waiter.timeoutTask = timeoutTask
                    receiveCountWaiters[waiterID] = waiter
                    lock.unlock()
                } else {
                    lock.unlock()
                    timeoutTask.cancel()
                }
            }
        }, onCancel: {
            self.cancelReceiveCountWaiter(id: waiterID)
        })
    }

    func waitUntilReceiveIsBlocked(
        timeout: Duration,
        sleeper: @escaping @Sendable (Duration) async throws -> Void
    ) async throws {
        try await waitForEvent(
            event: .receiveBlocked,
            timeout: timeout,
            sleeper: sleeper,
            timeoutHandler: { self.timeoutReceiveBlockedWaiter(id: $0) },
            cancelHandler: { self.cancelReceiveBlockedWaiter(id: $0) }
        )
    }

    private func cancelPendingReceive(id: UUID) {
        let pendingReceive = lock.withLock { () -> PendingReceive? in
            guard pending?.id == id else { return nil }
            defer { pending = nil }
            return pending
        }
        pendingReceive?.continuation.resume(throwing: CancellationError())
    }

    private func signalSatisfiedReceiveCountWaiters() {
        let satisfied = lock.withLock { () -> [ReceiveCountWaiter] in
            let ids = receiveCountWaiters.filter { receiveCountStorage >= $0.value.target }.map(\.key)
            return ids.compactMap { receiveCountWaiters.removeValue(forKey: $0) }
        }
        for waiter in satisfied {
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume()
        }
    }

    private func timeoutReceiveCountWaiter(id: UUID) {
        let waiter = lock.withLock { receiveCountWaiters.removeValue(forKey: id) }
        waiter?.continuation.resume(throwing: SMBTestEventWaitTimedOut())
    }

    private func cancelReceiveCountWaiter(id: UUID) {
        let waiter = lock.withLock { receiveCountWaiters.removeValue(forKey: id) }
        waiter?.timeoutTask?.cancel()
        waiter?.continuation.resume(throwing: CancellationError())
    }

    private func drainReceiveCountWaiters(error: Error) {
        let waiters = lock.withLock { () -> [ReceiveCountWaiter] in
            let values = Array(receiveCountWaiters.values)
            receiveCountWaiters.removeAll()
            return values
        }
        for waiter in waiters {
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume(throwing: error)
        }
    }

    private func cancelBlockedSend(id: UUID) {
        let send = lock.withLock { () -> PendingSend? in
            guard let index = blockedSends.firstIndex(where: { $0.id == id }) else { return nil }
            return blockedSends.remove(at: index)
        }
        send?.continuation.resume(throwing: CancellationError())
    }

    private func signalSatisfiedSendAttemptWaiters() {
        let satisfied = lock.withLock { () -> [ReceiveCountWaiter] in
            let ids = sendAttemptWaiters.filter { sendAttemptCountStorage >= $0.value.target }.map(\.key)
            return ids.compactMap { sendAttemptWaiters.removeValue(forKey: $0) }
        }
        for waiter in satisfied {
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume()
        }
    }

    private func signalSatisfiedOutboundFrameWaiters() {
        let satisfied = lock.withLock { () -> [ReceiveCountWaiter] in
            let ids = outboundFrameWaiters.filter { outboundFrameCountStorage >= $0.value.target }.map(\.key)
            return ids.compactMap { outboundFrameWaiters.removeValue(forKey: $0) }
        }
        for waiter in satisfied {
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume()
        }
    }

    private func signalSatisfiedBlockedSendCountWaiters() {
        let satisfied = lock.withLock { () -> [ReceiveCountWaiter] in
            let ids = blockedSendCountWaiters.filter { blockedSends.count >= $0.value.target }.map(\.key)
            return ids.compactMap { blockedSendCountWaiters.removeValue(forKey: $0) }
        }
        for waiter in satisfied {
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume()
        }
    }

    private func timeoutBlockedSendCountWaiter(id: UUID) {
        let waiter = lock.withLock { blockedSendCountWaiters.removeValue(forKey: id) }
        waiter?.continuation.resume(throwing: SMBTestEventWaitTimedOut())
    }

    private func cancelBlockedSendCountWaiter(id: UUID) {
        let waiter = lock.withLock { blockedSendCountWaiters.removeValue(forKey: id) }
        waiter?.timeoutTask?.cancel()
        waiter?.continuation.resume(throwing: CancellationError())
    }

    private func drainBlockedSendCountWaiters(error: Error) {
        let waiters = lock.withLock { () -> [ReceiveCountWaiter] in
            let values = Array(blockedSendCountWaiters.values)
            blockedSendCountWaiters.removeAll()
            return values
        }
        for waiter in waiters {
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume(throwing: error)
        }
    }

    private func timeoutOutboundFrameWaiter(id: UUID) {
        let waiter = lock.withLock { outboundFrameWaiters.removeValue(forKey: id) }
        waiter?.continuation.resume(throwing: SMBTestEventWaitTimedOut())
    }

    private func cancelOutboundFrameWaiter(id: UUID) {
        let waiter = lock.withLock { outboundFrameWaiters.removeValue(forKey: id) }
        waiter?.timeoutTask?.cancel()
        waiter?.continuation.resume(throwing: CancellationError())
    }

    private func drainOutboundFrameWaiters(error: Error) {
        let waiters = lock.withLock { () -> [ReceiveCountWaiter] in
            let values = Array(outboundFrameWaiters.values)
            outboundFrameWaiters.removeAll()
            return values
        }
        for waiter in waiters {
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume(throwing: error)
        }
    }

    private func drainSendAttemptWaiters(error: Error) {
        let waiters = lock.withLock { () -> [ReceiveCountWaiter] in
            let values = Array(sendAttemptWaiters.values)
            sendAttemptWaiters.removeAll()
            return values
        }
        for waiter in waiters {
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume(throwing: error)
        }
    }

    private func timeoutSendAttemptWaiter(id: UUID) {
        let waiter = lock.withLock { sendAttemptWaiters.removeValue(forKey: id) }
        waiter?.continuation.resume(throwing: SMBTestEventWaitTimedOut())
    }

    private func cancelSendAttemptWaiter(id: UUID) {
        let waiter = lock.withLock { sendAttemptWaiters.removeValue(forKey: id) }
        waiter?.timeoutTask?.cancel()
        waiter?.continuation.resume(throwing: CancellationError())
    }

    private func waitForEvent(
        event: WaitEvent,
        timeout: Duration,
        sleeper: @escaping @Sendable (Duration) async throws -> Void,
        timeoutHandler: @escaping @Sendable (UUID) -> Void,
        cancelHandler: @escaping @Sendable (UUID) -> Void
    ) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let ready: Bool
                switch event {
                case .sendAttempt(let target):
                    ready = sendAttemptCountStorage >= target
                case .outboundFrames(let target):
                    ready = outboundFrameCountStorage >= target
                case .blockedSendCount(let target):
                    ready = blockedSends.count >= target
                case .receiveBlocked:
                    ready = pending != nil
                }
                if ready {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                if isClosed {
                    lock.unlock()
                    continuation.resume(throwing: SMBTransportError.connectionClosed)
                    return
                }
                switch event {
                case .sendAttempt(let target):
                    sendAttemptWaiters[waiterID] = ReceiveCountWaiter(target: target, continuation: continuation)
                case .outboundFrames(let target):
                    outboundFrameWaiters[waiterID] = ReceiveCountWaiter(target: target, continuation: continuation)
                case .blockedSendCount(let target):
                    blockedSendCountWaiters[waiterID] = ReceiveCountWaiter(target: target, continuation: continuation)
                case .receiveBlocked:
                    receiveBlockedWaiters[waiterID] = ReceiveCountWaiter(target: 0, continuation: continuation)
                }
                lock.unlock()

                let timeoutTask = Task {
                    do {
                        try await sleeper(timeout)
                    } catch {
                        return
                    }
                    timeoutHandler(waiterID)
                }
                lock.lock()
                let shouldCancelTimeout: Bool
                switch event {
                case .sendAttempt:
                    if var waiter = sendAttemptWaiters[waiterID] {
                        waiter.timeoutTask = timeoutTask
                        sendAttemptWaiters[waiterID] = waiter
                        shouldCancelTimeout = false
                    } else {
                        shouldCancelTimeout = true
                    }
                case .outboundFrames:
                    if var waiter = outboundFrameWaiters[waiterID] {
                        waiter.timeoutTask = timeoutTask
                        outboundFrameWaiters[waiterID] = waiter
                        shouldCancelTimeout = false
                    } else {
                        shouldCancelTimeout = true
                    }
                case .blockedSendCount:
                    if var waiter = blockedSendCountWaiters[waiterID] {
                        waiter.timeoutTask = timeoutTask
                        blockedSendCountWaiters[waiterID] = waiter
                        shouldCancelTimeout = false
                    } else {
                        shouldCancelTimeout = true
                    }
                case .receiveBlocked:
                    if var waiter = receiveBlockedWaiters[waiterID] {
                        waiter.timeoutTask = timeoutTask
                        receiveBlockedWaiters[waiterID] = waiter
                        shouldCancelTimeout = false
                    } else {
                        shouldCancelTimeout = true
                    }
                }
                lock.unlock()
                if shouldCancelTimeout {
                    timeoutTask.cancel()
                }
            }
        } onCancel: {
            cancelHandler(waiterID)
        }
    }

    private func signalReceiveBlockedWaiters() {
        let waiters = lock.withLock { () -> [ReceiveCountWaiter] in
            let values = Array(receiveBlockedWaiters.values)
            receiveBlockedWaiters.removeAll()
            return values
        }
        for waiter in waiters {
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume()
        }
    }

    private func timeoutReceiveBlockedWaiter(id: UUID) {
        let waiter = lock.withLock { receiveBlockedWaiters.removeValue(forKey: id) }
        waiter?.continuation.resume(throwing: SMBTestEventWaitTimedOut())
    }

    private func cancelReceiveBlockedWaiter(id: UUID) {
        let waiter = lock.withLock { receiveBlockedWaiters.removeValue(forKey: id) }
        waiter?.timeoutTask?.cancel()
        waiter?.continuation.resume(throwing: CancellationError())
    }

    private func drainReceiveBlockedWaiters(error: Error) {
        let waiters = lock.withLock { () -> [ReceiveCountWaiter] in
            let values = Array(receiveBlockedWaiters.values)
            receiveBlockedWaiters.removeAll()
            return values
        }
        for waiter in waiters {
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume(throwing: error)
        }
    }

}

final class WeakSMBSessionReference {
    weak var value: SMBSession?

    init(_ value: SMBSession) {
        self.value = value
    }
}

final class LateConnectPublicationTransport: SMBTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let connectGate = SMBContinuationAsyncGate()
    private let connectGateClock = ManualSMBSleeper()
    let connectEntered = SMBContinuationCountBarrier()
    let closeObserved = SMBContinuationCountBarrier()
    private var closed = false
    private var publishedAfterCloseStorage = false
    private var resourceOpenStorage = false
    private var closeCountStorage = 0

    var publishedAfterClose: Bool { lock.withLock { publishedAfterCloseStorage } }
    var resourceIsOpen: Bool { lock.withLock { resourceOpenStorage } }
    var closeCount: Int { lock.withLock { closeCountStorage } }

    func connect(host: String, port: UInt16) async throws {
        _ = host
        _ = port
        connectEntered.signal()
        try await connectGate.suspend(
            timeout: .seconds(3),
            sleeper: { [connectGateClock] in try await connectGateClock.sleep(for: $0) }
        )
        lock.withLock {
            publishedAfterCloseStorage = closed
            resourceOpenStorage = true
        }
    }

    func releaseConnect() {
        connectGate.release()
    }

    func resetConnectGate() {
        connectGate.reset()
    }

    func send(_ bytes: [UInt8]) async throws {
        _ = bytes
        throw SMBTransportError.connectionClosed
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        _ = maxLength
        throw SMBTransportError.connectionClosed
    }

    func close() {
        lock.withLock {
            closed = true
            closeCountStorage += 1
            if resourceOpenStorage { resourceOpenStorage = false }
        }
        closeObserved.signal()
    }
}

final class TestTransportResource {}

final class RequestTimeoutSleeperGate: @unchecked Sendable {
    private let lock = NSLock()
    private var callCountStorage = 0
    private var order: [UUID] = []
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private let callCountBarrier = SMBContinuationCountBarrier()

    var callCount: Int {
        lock.withLock { callCountStorage }
    }

    var pendingCount: Int {
        lock.withLock { waiters.count }
    }

    func waitUntilCallCount(
        atLeast target: Int,
        timeout: Duration,
        sleeper: @escaping @Sendable (Duration) async throws -> Void
    ) async throws {
        try await callCountBarrier.waitForCount(target, timeout: timeout, sleeper: sleeper)
    }

    func sleep(for duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                let cancelled: Bool = lock.withLock {
                    callCountStorage += 1
                    callCountBarrier.signal()
                    guard !Task.isCancelled else { return true }
                    order.append(id)
                    waiters[id] = continuation
                    return false
                }
                if cancelled {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            self.cancel(id: id)
        }
    }

    func fireNext() {
        let continuation: CheckedContinuation<Void, Error>? = lock.withLock {
            while let id = order.first {
                order.removeFirst()
                if let continuation = waiters.removeValue(forKey: id) {
                    return continuation
                }
            }
            return nil
        }
        continuation?.resume()
    }

    func reset() {
        let pending: [CheckedContinuation<Void, Error>] = lock.withLock {
            let continuations = Array(waiters.values)
            callCountStorage = 0
            order.removeAll()
            waiters.removeAll()
            callCountBarrier.reset()
            return continuations
        }
        pending.forEach { $0.resume(throwing: CancellationError()) }
    }

    private func cancel(id: UUID) {
        let continuation = lock.withLock { waiters.removeValue(forKey: id) }
        continuation?.resume(throwing: CancellationError())
    }
}

final class ReceiveState: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[UInt8], Error>?
    private var isCancelled = false

    func waitForCancellation() async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { continuation in
            let continuationToResume: CheckedContinuation<[UInt8], Error>?

            lock.lock()
            if isCancelled {
                continuationToResume = continuation
            } else {
                self.continuation = continuation
                continuationToResume = nil
            }
            lock.unlock()

            continuationToResume?.resume(throwing: CancellationError())
        }
    }

    func cancel() {
        let continuationToResume: CheckedContinuation<[UInt8], Error>?

        lock.lock()
        isCancelled = true
        continuationToResume = continuation
        continuation = nil
        lock.unlock()

        continuationToResume?.resume(throwing: CancellationError())
    }
}

final class TestDirectoryEntryCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SMBDirectoryEntry] = []

    var entries: [SMBDirectoryEntry] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ entry: SMBDirectoryEntry) {
        lock.lock()
        storage.append(entry)
        lock.unlock()
    }
}

final class ChangeNotifyCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SMBChangeNotifyEvent] = []

    var events: [SMBChangeNotifyEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ event: SMBChangeNotifyEvent) {
        lock.lock()
        storage.append(event)
        lock.unlock()
    }
}

func awaitResult(_ operation: @Sendable () async throws -> Void) async -> Result<Void, Error> {
    do {
        try await operation()
        return .success(())
    } catch {
        return .failure(error)
    }
}

final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func increment() {
        lock.lock()
        storage += 1
        lock.unlock()
    }
}

#if canImport(Network)
final class LoopbackNWServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "dev.smbee.tests.nwserver")
    private let state = LoopbackNWServerState()
    private let echo: Bool

    var port: UInt16 {
        guard let port = listener.port?.rawValue else {
            fatalError("listener port is only available after the listener is ready")
        }
        return port
    }

    init(echo: Bool) throws {
        self.echo = echo
        listener = try NWListener(using: .tcp, on: .any)
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { continuation in
            let resumer = TestContinuationResumer<Void>()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    resumer.resume(continuation, with: .success(()))
                case .failed(let error):
                    resumer.resume(continuation, with: .failure(error))
                case .cancelled:
                    resumer.resume(continuation, with: .failure(CancellationError()))
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
        }
    }

    func waitForConnection() async -> NWConnection {
        await state.waitForConnection()
    }

    func waitForReceivedBytes(atLeast count: Int) async -> [UInt8] {
        await state.waitForReceivedBytes(atLeast: count)
    }

    func receivedBytes() async -> [UInt8] {
        await state.receivedBytes()
    }

    func didPeerCloseSendDirection() async -> Bool {
        await state.didPeerCloseSendDirection()
    }

    func stop() {
        listener.cancel()
        Task { await state.cancelConnections() }
    }

    private func accept(_ connection: NWConnection) {
        Task { await state.accept(connection) }
        connection.start(queue: queue)
        receiveAndEcho(connection)
    }

    private func receiveAndEcho(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, context, isComplete, error in
            guard let self else { return }
            guard error == nil else {
                Task { await self.state.markPeerClosed() }
                return
            }
            let peerSendDirectionClosed = isComplete && (context?.isFinal ?? false)
            if let data, !data.isEmpty {
                Task {
                    await self.state.recordReceived(data)
                    if self.echo {
                        connection.send(content: data, completion: .contentProcessed { sendError in
                            if sendError != nil || peerSendDirectionClosed {
                                Task { await self.state.markPeerClosed() }
                            } else {
                                self.receiveAndEcho(connection)
                            }
                        })
                    } else if peerSendDirectionClosed {
                        await self.state.markPeerClosed()
                    } else {
                        self.receiveAndEcho(connection)
                    }
                }
            } else if peerSendDirectionClosed {
                Task { await self.state.markPeerClosed() }
            } else {
                self.receiveAndEcho(connection)
            }
        }
    }
}

actor LoopbackNWServerState {
    private struct ByteWaiter {
        let target: Int
        let continuation: CheckedContinuation<[UInt8], Never>
    }

    private var connections: [NWConnection] = []
    private var pendingConnectionWaiter: CheckedContinuation<NWConnection, Never>?
    private var received = Data()
    private var byteWaiters: [ByteWaiter] = []
    private var peerClosedSendDirection = false

    func accept(_ connection: NWConnection) {
        connections.append(connection)
        let waiter = pendingConnectionWaiter
        pendingConnectionWaiter = nil
        waiter?.resume(returning: connection)
    }

    func waitForConnection() async -> NWConnection {
        if let connection = connections.first {
            return connection
        }
        return await withCheckedContinuation { continuation in
            pendingConnectionWaiter = continuation
        }
    }

    func recordReceived(_ data: Data) {
        received.append(data)
        let ready = byteWaiters.filter { received.count >= $0.target }
        byteWaiters.removeAll { received.count >= $0.target }
        for waiter in ready {
            waiter.continuation.resume(returning: Array(received.prefix(waiter.target)))
        }
    }

    func waitForReceivedBytes(atLeast count: Int) async -> [UInt8] {
        if received.count >= count || peerClosedSendDirection { return Array(received.prefix(count)) }
        return await withCheckedContinuation { continuation in
            byteWaiters.append(ByteWaiter(target: count, continuation: continuation))
        }
    }

    func receivedBytes() -> [UInt8] { Array(received) }

    func markPeerClosed() {
        peerClosedSendDirection = true
        let waiters = byteWaiters
        byteWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(returning: Array(received.prefix(waiter.target)))
        }
    }

    func didPeerCloseSendDirection() -> Bool { peerClosedSendDirection }

    func cancelConnections() {
        let currentConnections = connections
        connections.removeAll()
        pendingConnectionWaiter = nil
        currentConnections.forEach { $0.cancel() }
    }
}

final class TestContinuationResumer<Success: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var didResume = false

    func resume(_ continuation: CheckedContinuation<Success, Error>, with result: Result<Success, Error>) {
        lock.lock()
        if didResume {
            lock.unlock()
            return
        }
        didResume = true
        lock.unlock()

        switch result {
        case .success(let value):
            continuation.resume(returning: value)
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }
}
#endif

/// SMBeeTests と、そこから切り出したテストクラスが共有する helper (issue 119 Phase 3)。
/// 他のテストファイルに同じ名前の private な関数 (awaitWithTimeout / hex / hexBytes / negotiateResponse 等) があり、
/// 引数や中身が違うので、トップレベルには置かず、採用したクラスにだけ見える protocol の extension に置く。
protocol SMBeeTestHelpers {}

extension SMBeeTestHelpers {
    // 無制限に await するテスト内 Task (例: session.readChunk の Task.value) を、
    // 明示タイムアウトで包む安全網。順序前提の破れ等で continuation が resume されない
    // と CI job 全体が 10 分 hang する (issue 007) ので、テスト側で bound して即 fail させる。
    // hang は continuation 待ち (協調プールは空き) なので sleep タスクは確実に発火する。
    func awaitWithTimeout<T: Sendable>(
        seconds: Double = 5,
        _ label: String,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        // NOT a task group: withThrowingTaskGroup awaits all children before returning, so an
        // operation stuck on an uncancellable await (e.g. `Task.value` of a task whose
        // continuation is never resumed) hangs the group even after the watchdog fires — the
        // exact CI-killing hole from issues/010 (and issues/done/007). Resume-once racing
        // lets the timeout win; a truly stuck operation task is leaked, which is acceptable
        // in tests and strictly better than hanging the whole job.
        let box = ResumeOnceBox<T>()
        let operationTask = Task { @Sendable in
            do {
                box.resume(.success(try await operation()))
            } catch {
                box.resume(.failure(error))
            }
        }
        let watchdogTask = Task { @Sendable in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            operationTask.cancel()
            box.resume(.failure(SMBTestTimeoutError(label: label, seconds: seconds)))
        }
        defer { watchdogTask.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            box.install(continuation)
        }
    }

    func makeNTLMChallengeMessage(targetInfo: [UInt8]) -> [UInt8] {
        let targetName = NTLM.utf16le("Server")
        let targetNameOffset = UInt32(48)
        let targetInfoOffset = targetNameOffset + UInt32(targetName.count)
        var writer = SMBByteWriter()
        writer.writeBytes(Array("NTLMSSP\0".utf8))
        writer.writeUInt32LE(2)
        writer.writeUInt16LE(UInt16(targetName.count))
        writer.writeUInt16LE(UInt16(targetName.count))
        writer.writeUInt32LE(targetNameOffset)
        writer.writeUInt32LE(NTLM.negotiateFlags)
        writer.writeBytes(hexBytes("0123456789abcdef"))
        writer.writeBytes(Array(repeating: 0, count: 8))
        writer.writeUInt16LE(UInt16(targetInfo.count))
        writer.writeUInt16LE(UInt16(targetInfo.count))
        writer.writeUInt32LE(targetInfoOffset)
        writer.writeBytes(targetName)
        writer.writeBytes(targetInfo)
        return writer.bytes
    }

    func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    func hexBytes(_ value: String) -> [UInt8] {
        stride(from: 0, to: value.count, by: 2).map {
            let start = value.index(value.startIndex, offsetBy: $0)
            let end = value.index(start, offsetBy: 2)
            return UInt8(value[start..<end], radix: 16)!
        }
    }

    func negotiateResponse(
        messageId: UInt64, dialect: UInt16 = SMBNegotiateConstants.dialect302, capabilities: UInt32 = 0
    ) throws -> [UInt8] {
        var response = try SMB2Header(command: SMBNegotiateConstants.commandNegotiate, messageId: messageId).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 65))
        writeUInt16LE(65, to: &response, at: 64)
        writeUInt16LE(SMBNegotiateConstants.signingEnabled, to: &response, at: 66)
        writeUInt16LE(dialect, to: &response, at: 68)
        if dialect == SMBNegotiateConstants.dialect311 {
            writeUInt16LE(2, to: &response, at: 70)
        }
        response.replaceSubrange(72..<88, with: Array(repeating: UInt8(0x42), count: 16))
        writeUInt32LE(capabilities, to: &response, at: 88)
        writeUInt32LE(1_048_576, to: &response, at: 92)
        writeUInt32LE(1_048_576, to: &response, at: 96)
        writeUInt32LE(1_048_576, to: &response, at: 100)
        writeUInt16LE(UInt16(response.count), to: &response, at: 116)
        writeUInt16LE(0, to: &response, at: 118)
        if dialect == SMBNegotiateConstants.dialect311 {
            writeUInt32LE(136, to: &response, at: 124)
            response.append(contentsOf: Array(repeating: 0, count: 7))
            appendContext(type: SMBNegotiateConstants.preauthContext, data: [1, 0, 0, 0, 1, 0], to: &response)
            appendContext(type: SMBNegotiateConstants.signingContext, data: [1, 0, 2, 0], padTo8: false, to: &response)
        }
        return response
    }

    func appendContext(type: UInt16, data: [UInt8], padTo8: Bool = true, to bytes: inout [UInt8]) {
        var writer = SMBByteWriter()
        writer.writeUInt16LE(type)
        writer.writeUInt16LE(UInt16(data.count))
        writer.writeUInt32LE(0)
        writer.writeBytes(data)
        if padTo8 {
            writer.padTo8()
        }
        bytes.append(contentsOf: writer.bytes)
    }

    func makeDirectoryEntry(
        name: String,
        isDirectory: Bool,
        fileSize: UInt64 = 0,
        nextOffset: UInt32,
        attributes: UInt32? = nil,
        fileId: UInt64 = 0,
        creationTime: UInt64 = 0,
        lastWriteTime: UInt64 = 0
    ) -> [UInt8] {
        let nameBytes = NTLM.utf16le(name)
        var bytes = Array(repeating: UInt8(0), count: 104 + nameBytes.count)
        writeUInt32LE(nextOffset, to: &bytes, at: 0)
        writeUInt64LE(creationTime, to: &bytes, at: 8)
        writeUInt64LE(lastWriteTime, to: &bytes, at: 24)
        writeUInt64LE(fileSize, to: &bytes, at: 40)
        writeUInt32LE(attributes ?? (isDirectory ? 0x10 : 0x80), to: &bytes, at: 56)
        writeUInt32LE(UInt32(nameBytes.count), to: &bytes, at: 60)
        writeUInt64LE(fileId, to: &bytes, at: 96)
        bytes.replaceSubrange(104..<104 + nameBytes.count, with: nameBytes)
        if Int(nextOffset) > bytes.count {
            bytes.append(contentsOf: Array(repeating: 0, count: Int(nextOffset) - bytes.count))
        }
        return bytes
    }

    func readUInt64LE(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        UInt64(readUInt32LE(bytes, at: offset)) | (UInt64(readUInt32LE(bytes, at: offset + 4)) << 32)
    }

    func smb2QueryInfoResponse(
        size: UInt64,
        messageId: UInt64,
        treeId: UInt32,
        creationTime: UInt64 = 0,
        lastAccessTime: UInt64 = 0,
        lastWriteTime: UInt64 = 0,
        changeTime: UInt64 = 0,
        attributes: UInt32 = 0
    ) throws -> [UInt8] {
        // FILE_NETWORK_OPEN_INFORMATION (MS-FSCC 2.4.65) の正しい layout で組む:
        // CreationTime 0 / LastAccessTime 8 / LastWriteTime 16 / ChangeTime 24 /
        // AllocationSize 32 / EndOfFile 40 / FileAttributes 48 / Reserved 52.
        var payload = Array(repeating: UInt8(0), count: 56)
        writeUInt64LE(creationTime, to: &payload, at: 0)
        writeUInt64LE(lastAccessTime, to: &payload, at: 8)
        writeUInt64LE(lastWriteTime, to: &payload, at: 16)
        writeUInt64LE(changeTime, to: &payload, at: 24)
        writeUInt64LE(size, to: &payload, at: 40)
        writeUInt32LE(attributes, to: &payload, at: 48)
        var response = try SMB2Header(command: SMB2Commands.queryInfo, messageId: messageId, treeId: treeId).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 8))
        writeUInt16LE(9, to: &response, at: 64)
        writeUInt16LE(72, to: &response, at: 66)
        writeUInt32LE(UInt32(payload.count), to: &response, at: 68)
        response.append(contentsOf: payload)
        return response
    }

    func smb2QueryInfoResponse(payload: [UInt8], messageId: UInt64 = 12) throws -> [UInt8] {
        var response = try SMB2Header(command: SMB2Commands.queryInfo, messageId: messageId, treeId: 0x3344).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 8))
        writeUInt16LE(9, to: &response, at: 64)
        writeUInt16LE(72, to: &response, at: 66)
        writeUInt32LE(UInt32(payload.count), to: &response, at: 68)
        response.append(contentsOf: payload)
        return response
    }

    func sidBytes(authority: UInt64, subAuthorities: [UInt32]) -> [UInt8] {
        var bytes: [UInt8] = [1, UInt8(subAuthorities.count)]
        for shift in stride(from: 40, through: 0, by: -8) {
            bytes.append(UInt8((authority >> UInt64(shift)) & 0xff))
        }
        for subAuthority in subAuthorities {
            bytes.append(UInt8(subAuthority & 0xff))
            bytes.append(UInt8((subAuthority >> 8) & 0xff))
            bytes.append(UInt8((subAuthority >> 16) & 0xff))
            bytes.append(UInt8((subAuthority >> 24) & 0xff))
        }
        return bytes
    }

    func aceBytes(type: UInt8, flags: UInt8, accessMask: UInt32, sid: [UInt8]) -> [UInt8] {
        var bytes: [UInt8] = [type, flags]
        let size = UInt16(8 + sid.count)
        bytes.append(UInt8(size & 0xff))
        bytes.append(UInt8((size >> 8) & 0xff))
        bytes.append(UInt8(accessMask & 0xff))
        bytes.append(UInt8((accessMask >> 8) & 0xff))
        bytes.append(UInt8((accessMask >> 16) & 0xff))
        bytes.append(UInt8((accessMask >> 24) & 0xff))
        bytes.append(contentsOf: sid)
        return bytes
    }

    func smb2TreeConnectResponse(
        treeId: UInt32,
        shareType: UInt8,
        shareFlags: UInt32,
        capabilities: UInt32,
        maximalAccess: UInt32,
        messageId: UInt64 = 3
    ) throws -> [UInt8] {
        var response = try SMB2Header(command: SMB2Commands.treeConnect, messageId: messageId, treeId: treeId).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 16))
        writeUInt16LE(16, to: &response, at: 64)
        response[66] = shareType
        writeUInt32LE(shareFlags, to: &response, at: 68)
        writeUInt32LE(capabilities, to: &response, at: 72)
        writeUInt32LE(maximalAccess, to: &response, at: 76)
        return response
    }

    // These tests model a server with enough negotiated credits for one large request.
    var negotiatedServerCredits: UInt32 { 64 }

    func writeTemporaryFile(bytes: [UInt8]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("smbee-stream-upload-\(UUID().uuidString)")
        try Data(bytes).write(to: url)
        return url
    }

    func writePayload(from request: [UInt8]) throws -> [UInt8] {
        let dataOffset = Int(readUInt16LE(request, at: 66))
        let length = Int(readUInt32LE(request, at: 68))
        guard dataOffset >= 0, dataOffset + length <= request.count else {
            throw SMBCodecError.invalidValue("invalid WRITE payload bounds")
        }
        return Array(request[dataOffset..<(dataOffset + length)])
    }

    func smb2StatusResponse(status: UInt32, command: UInt16, messageId: UInt64, treeId: UInt32, credits: UInt16 = 1) throws -> [UInt8] {
        try SMB2Header(status: status, command: command, credits: credits, messageId: messageId, treeId: treeId).encode()
    }

    func smb2EchoResponse(messageId: UInt64, credits: UInt16 = 1) throws -> [UInt8] {
        var response = try SMB2Header(command: SMB2Commands.echo, credits: credits, messageId: messageId).encode()
        response.append(contentsOf: [4, 0, 0, 0])
        return response
    }

    func waitForOutboundFrameCount(_ expectedCount: Int, transport: ControlledReceiveTransport) async throws {
        let eventClock = ManualSMBSleeper()
        try await awaitWithTimeout("outbound frame count (expectedCount)") {
            try await transport.waitForOutboundFrameCount(
                atLeast: expectedCount,
                timeout: .seconds(1),
                sleeper: { try await eventClock.sleep(for: $0) }
            )
        }
    }

    func smb2CreateResponse(fileId: [UInt8], messageId: UInt64, treeId: UInt32, credits: UInt16 = 1) throws -> [UInt8] {
        var response = try SMB2Header(command: SMB2Commands.create, credits: credits, messageId: messageId, treeId: treeId).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 88))
        writeUInt16LE(89, to: &response, at: 64)
        response.replaceSubrange(128..<144, with: fileId)
        return response
    }

    func smb2ReadResponse(
        _ payload: [UInt8],
        messageId: UInt64,
        treeId: UInt32,
        credits: UInt16 = 1,
        sessionId: UInt64 = 0
    ) throws -> [UInt8] {
        var response = try SMB2Header(
            command: SMB2Commands.read,
            credits: credits,
            messageId: messageId,
            treeId: treeId,
            sessionId: sessionId
        ).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 16))
        writeUInt16LE(17, to: &response, at: 64)
        response[66] = 80
        writeUInt32LE(UInt32(payload.count), to: &response, at: 68)
        response.append(contentsOf: payload)
        return response
    }

    func smb2WriteResponse(
        count: Int,
        messageId: UInt64,
        treeId: UInt32,
        credits: UInt16 = 1,
        sessionId: UInt64 = 0
    ) throws -> [UInt8] {
        var response = try SMB2Header(
            command: SMB2Commands.write,
            credits: credits,
            messageId: messageId,
            treeId: treeId,
            sessionId: sessionId
        ).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 16))
        writeUInt16LE(17, to: &response, at: 64)
        writeUInt32LE(UInt32(count), to: &response, at: 68)
        return response
    }

    func smb2QueryDirectoryResponse(entries: [[UInt8]], messageId: UInt64, treeId: UInt32) throws -> [UInt8] {
        let payload = entries.flatMap { $0 }
        var response = try SMB2Header(command: SMB2Commands.queryDirectory, messageId: messageId, treeId: treeId).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 8))
        writeUInt16LE(9, to: &response, at: 64)
        writeUInt16LE(72, to: &response, at: 66)
        writeUInt32LE(UInt32(payload.count), to: &response, at: 68)
        response.append(contentsOf: payload)
        return response
    }

    func framed(_ messages: [[UInt8]]) throws -> [UInt8] {
        try messages.reduce(into: []) { result, message in
            result.append(contentsOf: try DirectTCPFraming.frame(message))
        }
    }

    func unframed(_ bytes: [UInt8]) throws -> [[UInt8]] {
        var frames: [[UInt8]] = []
        var cursor = 0
        while cursor < bytes.count {
            let length = try DirectTCPFraming.length(from: Array(bytes[cursor..<cursor + 4]))
            let start = cursor + 4
            let end = start + length
            frames.append(Array(bytes[start..<end]))
            cursor = end
        }
        return frames
    }
// swiftlint:disable:next file_length

    func atomicStagingDirectories(in directory: URL, destinationName: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter {
            $0.hasPrefix(".\(destinationName).smbee-") && $0.hasSuffix(".tmp")
        }
    }

    func outboundFrames(_ transport: SMBValidateNegotiateScriptTransport, containCommand command: UInt16) throws -> Bool {
        try outboundFrames(transport.outbound, containCommand: command)
    }

    func outboundFrames(_ bytes: [UInt8], containCommand command: UInt16) throws -> Bool {
        try unframed(bytes).contains { frame in
            guard frame.count >= 4, Array(frame.prefix(4)) == [0xfe, 0x53, 0x4d, 0x42] else {
                return false
            }
            return try SMB2Header.decode(frame).command == command
        }
    }

    // SMB2 ERROR Response (MS-SMB2 §2.2.2): StructureSize=9, ErrorContextCount, Reserved,
    // ByteCount, ErrorData. Servers return this (not the IOCTL response) when an IOCTL fails,
    // e.g. copychunk unsupported → STATUS_INVALID_DEVICE_REQUEST.
    func smb2ErrorResponse(status: UInt32, command: UInt16, messageId: UInt64, treeId: UInt32) throws -> [UInt8] {
        var response = try SMB2Header(status: status, command: command, messageId: messageId, treeId: treeId).encode()
        response.append(contentsOf: [9, 0, 0, 0, 0, 0, 0, 0, 0])
        return response
    }

    func smb2IoctlResponse(
        output: [UInt8],
        status: UInt32,
        messageId: UInt64,
        treeId: UInt32,
        fileId: [UInt8],
        ctlCode: UInt32 = SMB2Ioctl.fsctlPipeTransceive
    ) throws -> [UInt8] {
        var response = try SMB2Header(
            status: status,
            command: SMB2Commands.ioctl,
            messageId: messageId,
            treeId: treeId
        ).encode()
        response.append(contentsOf: Array(repeating: 0, count: 56))
        writeUInt16LE(49, to: &response, at: 64)
        writeUInt32LE(ctlCode, to: &response, at: 68)
        response.replaceSubrange(72..<88, with: fileId)
        writeUInt32LE(120, to: &response, at: 96)
        writeUInt32LE(UInt32(output.count), to: &response, at: 100)
        response.append(contentsOf: output)
        return response
    }

    func authenticatedTreeResponses(
        treeId: UInt32 = 0x3344,
        credential: SMBCredential = SMBCredential(username: "user", password: "pass")
    ) throws -> [[UInt8]] {
        var responses = [
            try negotiateResponse(messageId: 0, dialect: SMBNegotiateConstants.dialect302),
            try sessionSetupChallengeResponse(messageId: 1, sessionId: 0x1122_3344_5566_7788),
            try sessionSetupSuccessResponse(messageId: 2),
            try smb2TreeConnectResponse(treeId: treeId, shareType: 1, shareFlags: 0, capabilities: 0, maximalAccess: 0x001f_01ff)
        ]
        if !credential.isAnonymous {
            responses.append(try SMBValidateNegotiateScript.responseTemplate(treeId: treeId))
        }
        return responses
    }

    // SESSION_SETUP success response body (MS-SMB2 §2.2.6): StructureSize=9, SessionFlags,
    // SecurityBufferOffset, SecurityBufferLength. The client decodes SessionFlags from the final response.
    func sessionSetupSuccessResponse(
        messageId: UInt64,
        sessionFlags: UInt16 = 0,
        sessionId: UInt64 = 0
    ) throws -> [UInt8] {
        var response = try SMB2Header(
            command: SMB2Commands.sessionSetup,
            messageId: messageId,
            sessionId: sessionId
        ).encode()
        response.append(contentsOf: [9, 0, UInt8(sessionFlags & 0xff), UInt8(sessionFlags >> 8), 72, 0, 0, 0])
        return response
    }

    func sessionSetupChallengeResponse(messageId: UInt64, sessionId: UInt64) throws -> [UInt8] {
        let targetInfo = hexBytes("070008000090d336b734c30100000000")
        let blob = SPNEGO.wrapNegTokenResp(makeNTLMChallengeMessage(targetInfo: targetInfo))
        var response = try SMB2Header(
            status: SMB2Status.moreProcessingRequired,
            command: SMB2Commands.sessionSetup,
            messageId: messageId,
            sessionId: sessionId
        ).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 8))
        writeUInt16LE(9, to: &response, at: 64)
        writeUInt16LE(72, to: &response, at: 68)
    writeUInt16LE(UInt16(blob.count), to: &response, at: 70)
        response.append(contentsOf: blob)
        return response
    }

    func appendNDRString(_ value: String, to bytes: inout [UInt8]) {
        let units = Array(value.utf16) + [0]
        appendUInt32LE(UInt32(units.count), to: &bytes)
        appendUInt32LE(0, to: &bytes)
        appendUInt32LE(UInt32(units.count), to: &bytes)
        for unit in units {
            bytes.append(UInt8(unit & 0xff))
            bytes.append(UInt8((unit >> 8) & 0xff))
        }
        while bytes.count % 4 != 0 {
            bytes.append(0)
        }
    }

    func makeDfsReferralResponse(entries: [[UInt8]]) -> [UInt8] {
        var bytes: [UInt8] = []
        appendUInt16LE(44, to: &bytes)
        appendUInt16LE(UInt16(entries.count), to: &bytes)
        appendUInt32LE(0x0000_0002, to: &bytes)
        for entry in entries {
            bytes.append(contentsOf: entry)
        }
        return bytes
    }

    func makeDfsReferralV3Entry(
        serverType: UInt16,
        flags: UInt16,
        ttl: UInt32,
        dfsPath: String?,
        alternatePath: String?,
        networkAddress: String?
    ) -> [UInt8] {
        var entry = Array(repeating: UInt8(0), count: 34)
        writeUInt16LE(3, to: &entry, at: 0)
        writeUInt16LE(serverType, to: &entry, at: 4)
        writeUInt16LE(flags, to: &entry, at: 6)
        writeUInt32LE(ttl, to: &entry, at: 8)
        writeUInt16LE(0, to: &entry, at: 18)
        writeUInt16LE(0, to: &entry, at: 20)
        writeUInt16LE(0, to: &entry, at: 22)
        writeUInt16LE(0, to: &entry, at: 24)
        writeUInt16LE(0, to: &entry, at: 26)
        writeUInt16LE(0, to: &entry, at: 28)
        writeUInt16LE(0, to: &entry, at: 30)
        writeUInt16LE(0, to: &entry, at: 32)

        if let dfsPath {
    writeUInt16LE(UInt16(entry.count), to: &entry, at: 12)
            appendNullTerminatedUTF16LE(dfsPath, to: &entry)
        }
        if let alternatePath {
    writeUInt16LE(UInt16(entry.count), to: &entry, at: 14)
            appendNullTerminatedUTF16LE(alternatePath, to: &entry)
        }
        if let networkAddress {
    writeUInt16LE(UInt16(entry.count), to: &entry, at: 16)
            appendNullTerminatedUTF16LE(networkAddress, to: &entry)
        }
    writeUInt16LE(UInt16(entry.count), to: &entry, at: 2)
        return entry
    }

    func reparseSymlinkBuffer(substituteName: String, printName: String, flags: UInt32 = 0) -> [UInt8] {
        let substitute = NTLM.utf16le(substituteName)
        let print = NTLM.utf16le(printName)
        let dataLength = 12 + substitute.count + print.count
        var bytes: [UInt8] = []
        bytes.append(contentsOf: [0x0c, 0x00, 0x00, 0xa0])
        bytes.append(contentsOf: [UInt8(dataLength & 0xff), UInt8((dataLength >> 8) & 0xff), 0, 0])
        bytes.append(contentsOf: [0, 0, UInt8(substitute.count & 0xff), UInt8((substitute.count >> 8) & 0xff)])
        bytes.append(contentsOf: [UInt8(substitute.count & 0xff), UInt8((substitute.count >> 8) & 0xff), UInt8(print.count & 0xff), UInt8((print.count >> 8) & 0xff)])
        bytes.append(contentsOf: [
            UInt8(flags & 0xff),
            UInt8((flags >> 8) & 0xff),
            UInt8((flags >> 16) & 0xff),
            UInt8((flags >> 24) & 0xff)
        ])
        bytes.append(contentsOf: substitute)
        bytes.append(contentsOf: print)
        return bytes
    }

    func reparseMountPointBuffer(substituteName: String, printName: String) -> [UInt8] {
        let substitute = NTLM.utf16le(substituteName)
        let print = NTLM.utf16le(printName)
        let dataLength = 8 + substitute.count + print.count
        var bytes: [UInt8] = []
        bytes.append(contentsOf: [0x03, 0x00, 0x00, 0xa0])
        bytes.append(contentsOf: [UInt8(dataLength & 0xff), UInt8((dataLength >> 8) & 0xff), 0, 0])
        bytes.append(contentsOf: [0, 0, UInt8(substitute.count & 0xff), UInt8((substitute.count >> 8) & 0xff)])
        bytes.append(contentsOf: [UInt8(substitute.count & 0xff), UInt8((substitute.count >> 8) & 0xff), UInt8(print.count & 0xff), UInt8((print.count >> 8) & 0xff)])
        bytes.append(contentsOf: substitute)
        bytes.append(contentsOf: print)
        return bytes
    }

    func dcerpcResponsePDU(stub: [UInt8], flags: UInt8, callId: UInt32 = 2) throws -> [UInt8] {
        var response: [UInt8] = [
            0x05, 0x00, DCERPC.pduTypeResponse, flags,
            0x10, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            UInt8(callId & 0xff), UInt8((callId >> 8) & 0xff), UInt8((callId >> 16) & 0xff), UInt8((callId >> 24) & 0xff)
        ]
        appendUInt32LE(UInt32(stub.count), to: &response)
        appendUInt16LE(0, to: &response)
        appendUInt16LE(0, to: &response)
        response.append(contentsOf: stub)
    writeUInt16LE(UInt16(response.count), to: &response, at: 8)
        return response
    }

    func makeShareEnumStub(_ entries: [(name: String, type: UInt32, comment: String)]) -> [UInt8] {
        var stub: [UInt8] = []
        appendUInt32LE(1, to: &stub)
        appendUInt32LE(1, to: &stub)
        appendUInt32LE(0x0002_0000, to: &stub)
        appendUInt32LE(UInt32(entries.count), to: &stub)
        appendUInt32LE(0x0002_0001, to: &stub)
        appendUInt32LE(UInt32(entries.count), to: &stub)
        for (index, entry) in entries.enumerated() {
            appendUInt32LE(0x0002_0010 + UInt32(index * 2), to: &stub)
            appendUInt32LE(entry.type, to: &stub)
            appendUInt32LE(0x0002_0011 + UInt32(index * 2), to: &stub)
        }
        for entry in entries {
            appendNDRString(entry.name, to: &stub)
            appendNDRString(entry.comment, to: &stub)
        }
        appendUInt32LE(UInt32(entries.count), to: &stub)
        appendUInt32LE(0, to: &stub)
        appendUInt32LE(0, to: &stub)
        return stub
    }

    func appendNullTerminatedUTF16LE(_ value: String, to bytes: inout [UInt8]) {
        bytes.append(contentsOf: NTLM.utf16le(value))
        bytes.append(0)
        bytes.append(0)
    }

    /// STATUS_PENDING interim: async-form header + SMB2 ERROR response body
    /// (StructureSize=9, MS-SMB2 §2.2.2 — servers attach it to interim responses too).
    func smb2AsyncPendingResponse(
        command: UInt16,
        messageId: UInt64,
        asyncId: UInt64,
        sessionId: UInt64 = 0,
        credits: UInt16 = 1
    ) throws -> [UInt8] {
        var response = try SMB2Header.asyncHeader(
            status: SMB2Status.pending,
            command: command,
            credits: credits,
            messageId: messageId,
            asyncId: asyncId,
            sessionId: sessionId
        ).encode()
        response.append(contentsOf: [9, 0, 0, 0, 0, 0, 0, 0])
        return response
    }

    func smb2AsyncReadResponse(
        _ payload: [UInt8],
        messageId: UInt64,
        asyncId: UInt64,
        credits: UInt16 = 1
    ) throws -> [UInt8] {
        var response = try SMB2Header.asyncHeader(
            command: SMB2Commands.read,
            credits: credits,
            messageId: messageId,
            asyncId: asyncId
        ).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 16))
        writeUInt16LE(17, to: &response, at: 64)
        response[66] = 80
        writeUInt32LE(UInt32(payload.count), to: &response, at: 68)
        response.append(contentsOf: payload)
        return response
    }

    func makeAsyncCorrelationSession(_ transport: ControlledReceiveTransport) -> SMBSession {
        SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: Array(repeating: UInt8(0x11), count: 16)
        )
    }

    func waitForDispatchCount(_ expected: Int, session: SMBSession) async throws {
        try await awaitWithTimeout("dispatch count \(expected)") {
            while await session.receivedPacketDispatchCountForTesting() < expected {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
    }

    func makeFileNotifyEntry(action: UInt32, name: String, nextOffset: UInt32) -> [UInt8] {
        let nameBytes = NTLM.utf16le(name)
        var bytes = Array(repeating: UInt8(0), count: 12 + nameBytes.count)
        writeUInt32LE(nextOffset, to: &bytes, at: 0)
        writeUInt32LE(action, to: &bytes, at: 4)
        writeUInt32LE(UInt32(nameBytes.count), to: &bytes, at: 8)
        bytes.replaceSubrange(12..<12 + nameBytes.count, with: nameBytes)
        if Int(nextOffset) > bytes.count {
            bytes.append(contentsOf: Array(repeating: 0, count: Int(nextOffset) - bytes.count))
        }
        return bytes
    }

    func assertOutboundContainsCreateRequest(
        _ transport: ScriptedBlockingReceiveTransport,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let containsCreate = try outboundFrames(transport.outbound, containCommand: SMB2Commands.create)
        let summary = try outboundFrameSummary(transport.outbound)
        XCTAssertTrue(
            containsCreate,
            summary,
            file: file,
            line: line
        )
    }

    func smb2ChangeNotifyResponse(entries: [[UInt8]], messageId: UInt64, treeId: UInt32) throws -> [UInt8] {
        let payload = entries.flatMap { $0 }
        var response = try SMB2Header(command: SMB2Commands.changeNotify, messageId: messageId, treeId: treeId).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 8))
        writeUInt16LE(9, to: &response, at: 64)
        writeUInt16LE(72, to: &response, at: 66)
        writeUInt32LE(UInt32(payload.count), to: &response, at: 68)
        response.append(contentsOf: payload)
        return response
    }

    func outboundFrameSummary(_ bytes: [UInt8]) throws -> String {
        try unframed(bytes).map { frame in
            let prefix = frame.prefix(4).map { String(format: "%02x", $0) }.joined()
            let command = (try? SMB2Header.decode(frame).command).map(String.init) ?? "n/a"
            return "\(prefix):\(frame.count):\(command)"
        }.joined(separator: ",")
    }

    func completeIdleRequestAndReleaseSession(
        transport: ControlledReceiveTransport
    ) async throws -> WeakSMBSessionReference {
        var session: SMBSession? = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 1
        )
        let weakSession = WeakSMBSessionReference(session!)
        let activeSession = session!
        let echo = Task { try await activeSession.echo() }
        let receiveClock = ManualSMBSleeper()
        try await awaitWithTimeout("reader starts after the complete send") {
            try await transport.waitForReceiveCount(
                atLeast: 1,
                timeout: .seconds(1),
                sleeper: { try await receiveClock.sleep(for: $0) }
            )
        }
        let optionalHandle = await activeSession.readerHandleForTesting()
        let handle = try XCTUnwrap(optionalHandle)
        let optionalReader = await activeSession.readerTaskForTesting(handle: handle)
        let reader = try XCTUnwrap(optionalReader)
        let request = try XCTUnwrap(try unframed(transport.outbound).first)
        let messageId = try SMB2Header.decode(request).messageId
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: messageId)]))
        try await awaitWithTimeout("ECHO completes") { try await echo.value }
        try await awaitWithTimeout("response completion makes the reader dormant") { await reader.value }
        let readerTaskCount = await activeSession.readerTaskCountForTesting()
        XCTAssertEqual(readerTaskCount, 0)
        XCTAssertEqual(transport.receiveCount, 2)
        XCTAssertFalse(transport.hasPendingReceive)
        XCTAssertEqual(transport.activeReceiveCount, 0)

        await activeSession.waitForActiveSendTasksForTesting()
        session = nil
        return weakSession
    }

    func smb3CCMTransform(
        _ plaintext: [UInt8],
        key: [UInt8],
        nonce: [UInt8],
        sessionId: UInt64
    ) throws -> [UInt8] {
        var header = SMB3TransformHeader(
            signature: Array(repeating: 0, count: 16),
            nonce: nonce + Array(repeating: 0, count: 5),
            originalMessageSize: UInt32(plaintext.count),
            flags: SMB3TransformHeader.encryptedFlag,
            sessionId: sessionId
        )
        let sealed = try AESCCM.seal(
            key: key,
            nonce: nonce,
            plaintext: plaintext,
            authenticatedData: header.authenticatedData(),
            tagLength: 16
        )
        header.signature = sealed.tag
        return try header.encode() + sealed.ciphertext
    }
}

/// Resumes an installed continuation with the first result; later results are dropped.
final class ResumeOnceBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var pendingResult: Result<T, Error>?

    func install(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if let result = pendingResult {
            lock.unlock()
            continuation.resume(with: result)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func resume(_ result: Result<T, Error>) {
        lock.lock()
        guard pendingResult == nil else {
            lock.unlock()
            return
        }
        pendingResult = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

final class RecursiveActionRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SMBRecursiveAction] = []

    func append(_ action: SMBRecursiveAction) {
        lock.lock()
        storage.append(action)
        lock.unlock()
    }

    var actions: [SMBRecursiveAction] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
