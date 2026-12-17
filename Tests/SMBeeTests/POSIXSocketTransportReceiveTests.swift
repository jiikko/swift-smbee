import Foundation
import XCTest
@testable import SMBee

final class POSIXSocketTransportReceiveTests: SMBeeTestCase {
    func testReceiveReturnsOnlyBytesWrittenBySmallRead() async throws {
        let payload: [UInt8] = [0x12, 0x34]
        let reader = POSIXReceiveReaderScript(bytes: payload, returnedCount: payload.count)
        let lifecycle = POSIXReceiveLifecycleRecorder()
        let transport = makeTransport(reader: reader, lifecycle: lifecycle)

        let received = try await transport.receive(maxLength: 8)

        XCTAssertEqual(received, payload)
        XCTAssertEqual(received.count, payload.count)
        XCTAssertEqual(reader.maxLengths, [8])
        assertCloseRunsOnce(transport, lifecycle: lifecycle)
    }

    func testReceiveReturnsFullLengthRead() async throws {
        let payload: [UInt8] = [0x10, 0x20, 0x30, 0x40]
        let reader = POSIXReceiveReaderScript(bytes: payload, returnedCount: payload.count)
        let lifecycle = POSIXReceiveLifecycleRecorder()
        let transport = makeTransport(reader: reader, lifecycle: lifecycle)

        let received = try await transport.receive(maxLength: payload.count)

        XCTAssertEqual(received, payload)
        XCTAssertEqual(received.count, payload.count)
        XCTAssertEqual(reader.maxLengths, [payload.count])
        assertCloseRunsOnce(transport, lifecycle: lifecycle)
    }

    func testReceiveMapsEOFToConnectionClosed() async throws {
        let reader = POSIXReceiveReaderScript(bytes: [], returnedCount: 0)
        let lifecycle = POSIXReceiveLifecycleRecorder()
        let transport = makeTransport(reader: reader, lifecycle: lifecycle)

        do {
            _ = try await transport.receive(maxLength: 8)
            XCTFail("EOF unexpectedly returned a byte array")
        } catch SMBTransportError.connectionClosed {
        } catch {
            XCTFail("EOF returned unexpected error: \(error)")
        }

        XCTAssertEqual(reader.callCount, 1)
        assertCloseRunsOnce(transport, lifecycle: lifecycle)
    }

    func testReceiveMapsNegativeReadUsingErrnoFromReader() async throws {
        let reader = POSIXReceiveReaderScript(bytes: [], returnedCount: -1, errnoValue: EIO)
        let lifecycle = POSIXReceiveLifecycleRecorder()
        let transport = makeTransport(reader: reader, lifecycle: lifecycle)

        do {
            _ = try await transport.receive(maxLength: 8)
            XCTFail("negative recv unexpectedly returned a byte array")
        } catch SMBTransportError.socketFailure("receive failed: errno 5") {
        } catch {
            XCTFail("negative recv returned unexpected error: \(error)")
        }

        XCTAssertEqual(reader.callCount, 1)
        assertCloseRunsOnce(transport, lifecycle: lifecycle)
    }

    /// The receive timeout ends a recv with EAGAIN; ETIMEDOUT is the kernel giving up on the connection, a lost connection
    /// as on NWConnectionTransport (issue 295 H).
    func testReceiveTellsItsTimeoutFromAConnectionTheKernelGaveUpOn() async throws {
        let cases: [(errno: Int32, expected: SMBTransportError)] = [
            (EAGAIN, .timedOut),
            (ETIMEDOUT, .socketFailure("receive failed: errno \(ETIMEDOUT)"))
        ]
        for testCase in cases {
            let reader = POSIXReceiveReaderScript(bytes: [], returnedCount: -1, errnoValue: testCase.errno)
            let lifecycle = POSIXReceiveLifecycleRecorder()
            let transport = makeTransport(reader: reader, lifecycle: lifecycle)
            do {
                _ = try await transport.receive(maxLength: 8)
                XCTFail("errno \(testCase.errno): recv unexpectedly returned bytes")
            } catch let error as SMBTransportError {
                XCTAssertEqual(error, testCase.expected, "errno \(testCase.errno)")
            }
            assertCloseRunsOnce(transport, lifecycle: lifecycle)
        }
    }

    func testReceiveRejectsReaderCountGreaterThanMaxLength() async throws {
        let reader = POSIXReceiveReaderScript(bytes: [1, 2, 3, 4], returnedCount: 5)
        let lifecycle = POSIXReceiveLifecycleRecorder()
        let transport = makeTransport(reader: reader, lifecycle: lifecycle)

        do {
            _ = try await transport.receive(maxLength: 4)
            XCTFail("reader count above maxLength unexpectedly succeeded")
        } catch SMBTransportError.socketFailure("receive returned an invalid byte count") {
        } catch {
            XCTFail("oversized reader count returned unexpected error: \(error)")
        }

        XCTAssertEqual(reader.maxLengths, [4])
        assertCloseRunsOnce(transport, lifecycle: lifecycle)
    }

    func testCloseImmediatelyBeforeReaderWorkWaitsForLeaseToDrain() async throws {
        let lifecycle = POSIXReceiveLifecycleRecorder()
        let transportReference = POSIXReceiveTransportReference()
        let closeCountDuringRead = POSIXReceiveInteger()
        let reader = POSIXReceiveReaderScript(
            bytes: [0xA5],
            returnedCount: 1,
            beforeRead: {
                transportReference.closeTransport()
                closeCountDuringRead.store(lifecycle.closeCount)
            }
        )
        let transport = makeTransport(reader: reader, lifecycle: lifecycle)
        transportReference.set(transport)

        let received = try await transport.receive(maxLength: 8)

        XCTAssertEqual(received, [0xA5])
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(closeCountDuringRead.value, 0, "physical close must wait for the receive lease")
        XCTAssertEqual(lifecycle.events, [.shutdown(1), .close(1)])
        XCTAssertEqual(lifecycle.closeCount, 1)
        XCTAssertEqual(reader.maxLengths, [8])
    }

    /// A receive waiting on a silent peer must not hold a thread that other work needs: with more such receives than Swift's
    /// cooperative pool (one per CPU) or GCD's threads for non-overcommit queues (70 on a 14-core Mac) have, no other task would
    /// run (issue 174).
    func testBlockedReceivesLeaveTheCooperativePoolFree() async throws {
        let count = max(ProcessInfo.processInfo.activeProcessorCount + 2, 96)
        let gate = POSIXBlockedReaderGate()
        let transports = (0..<count).map { index in
            POSIXSocketTransport(
                socketFileDescriptor: Int32(100 + index),
                writer: { _, bytes, offset in POSIXSocketCallResult(bytes.count - offset) },
                reader: gate.read
            )
        }
        let receives = transports.map { transport in
            Task { try await transport.receive(maxLength: 1) }
        }
        let outcome = await withCheckedContinuation { (continuation: CheckedContinuation<(entered: Int, probeRan: Bool), Never>) in
            // Waits on a GCD thread: if the pool is held, a check on the pool could not run either.
            DispatchQueue.global().async {
                gate.waitForEntered(count, timeout: .now() + 10)
                let probe = DispatchSemaphore(value: 0)
                Task.detached { probe.signal() }
                let probeRan = probe.wait(timeout: .now() + 10) == .success
                let entered = gate.entered
                gate.releaseAll(count)
                continuation.resume(returning: (entered, probeRan))
            }
        }
        for receive in receives {
            _ = try await receive.value
        }
        XCTAssertEqual(outcome.entered, count)
        XCTAssertTrue(outcome.probeRan, "a task did not run while \(count) receives were blocked")
    }

    func testReceiveReadsAgainWhenASignalInterruptsRecv() async throws {
        let clock = POSIXInterruptionClock()
        let reader = POSIXInterruptedReader(interruptions: 1, clock: clock, step: .zero, bytes: [0x7e])
        let transport = POSIXSocketTransport(
            timeout: .seconds(1),
            syscalls: clock.syscalls,
            writer: { _, bytes, offset in POSIXSocketCallResult(bytes.count - offset) },
            reader: reader.read
        )

        let received = try await transport.receive(maxLength: 4)

        XCTAssertEqual(received, [0x7e])
        XCTAssertEqual(reader.callCount, 2)
    }

    func testReceiveInterruptedOnAClosedTransportReportsConnectionClosed() async throws {
        let transportReference = POSIXReceiveTransportReference()
        let reader = POSIXInterruptedReader(
            interruptions: .max,
            clock: POSIXInterruptionClock(),
            step: .zero,
            bytes: [],
            beforeRead: { transportReference.closeTransport() }
        )
        let transport = POSIXSocketTransport(writer: { _, bytes, offset in POSIXSocketCallResult(bytes.count - offset) }, reader: reader.read)
        transportReference.set(transport)

        do {
            _ = try await smbIssue102AwaitWithTimeout("recv interrupted on a closed transport") {
                try await transport.receive(maxLength: 4)
            }
            XCTFail("an interrupted recv on a closed transport returned bytes")
        } catch SMBTransportError.connectionClosed {
        } catch {
            XCTFail("an interrupted recv on a closed transport failed with \(error)")
        }
        XCTAssertEqual(reader.callCount, 1)
    }

    func testReceiveWithoutATimeoutReadsAgainHoweverLongTheSignalsGoOn() async throws {
        let clock = POSIXInterruptionClock()
        let reader = POSIXInterruptedReader(interruptions: 3, clock: clock, step: .seconds(3600), bytes: [0x7e])
        let transport = POSIXSocketTransport(
            syscalls: clock.syscalls,
            writer: { _, bytes, offset in POSIXSocketCallResult(bytes.count - offset) },
            reader: reader.read
        )

        let received = try await smbIssue102AwaitWithTimeout("recv without a timeout interrupted 3 times") {
            try await transport.receive(maxLength: 4)
        }

        XCTAssertEqual(received, [0x7e])
        XCTAssertEqual(reader.callCount, 4)
    }

    func testReceiveInterruptedUntilItsTimeoutHasPassedReportsTimedOut() async throws {
        let clock = POSIXInterruptionClock()
        let reader = POSIXInterruptedReader(interruptions: .max, clock: clock, step: .milliseconds(500), bytes: [])
        let transport = POSIXSocketTransport(
            timeout: .seconds(1),
            syscalls: clock.syscalls,
            writer: { _, bytes, offset in POSIXSocketCallResult(bytes.count - offset) },
            reader: reader.read
        )

        do {
            _ = try await smbIssue102AwaitWithTimeout("recv interrupted past its timeout") {
                try await transport.receive(maxLength: 4)
            }
            XCTFail("a recv interrupted past its timeout returned bytes")
        } catch SMBTransportError.timedOut {
        } catch {
            XCTFail("a recv interrupted past its timeout failed with \(error)")
        }
        XCTAssertEqual(reader.callCount, 2, "reads again at 0.5s, stops at 1s")
        try await transport.send([1])
    }

    private func makeTransport(
        reader: POSIXReceiveReaderScript,
        lifecycle: POSIXReceiveLifecycleRecorder
    ) -> POSIXSocketTransport {
        POSIXSocketTransport(
            writer: { _, bytes, offset in POSIXSocketCallResult(bytes.count - offset) },
            reader: reader.read,
            shutdown: lifecycle.shutdown,
            close: lifecycle.close
        )
    }

    private func assertCloseRunsOnce(
        _ transport: POSIXSocketTransport,
        lifecycle: POSIXReceiveLifecycleRecorder,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        transport.close()
        transport.close()
        XCTAssertEqual(lifecycle.shutdownCount, 1, file: file, line: line)
        XCTAssertEqual(lifecycle.closeCount, 1, file: file, line: line)
    }
}

private final class POSIXReceiveReaderScript: @unchecked Sendable {
    private let lock = NSLock()
    private let bytes: [UInt8]
    private let returnedCount: Int
    private let errnoValue: Int32
    private let beforeRead: (@Sendable () -> Void)?
    private var callCountStorage = 0
    private var maxLengthsStorage: [Int] = []

    init(
        bytes: [UInt8],
        returnedCount: Int,
        errnoValue: Int32 = 0,
        beforeRead: (@Sendable () -> Void)? = nil
    ) {
        self.bytes = bytes
        self.returnedCount = returnedCount
        self.errnoValue = errnoValue
        self.beforeRead = beforeRead
    }

    var callCount: Int { lock.withLock { callCountStorage } }
    var maxLengths: [Int] { lock.withLock { maxLengthsStorage } }

    func read(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ maxLength: Int) -> POSIXSocketCallResult<Int> {
        _ = descriptor
        lock.withLock {
            callCountStorage += 1
            maxLengthsStorage.append(maxLength)
        }
        if let beforeRead {
            beforeRead()
        }
        let copyCount = min(bytes.count, maxLength)
        if copyCount > 0 {
            if let buffer {
                bytes.withUnsafeBytes { source in
                    if let baseAddress = source.baseAddress {
                        buffer.copyMemory(from: baseAddress, byteCount: copyCount)
                    }
                }
            }
        }
        return POSIXSocketCallResult(returnedCount, errno: errnoValue)
    }
}

private final class POSIXReceiveLifecycleRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var eventsStorage: [POSIXReceiveLifecycleEvent] = []

    var events: [POSIXReceiveLifecycleEvent] { lock.withLock { eventsStorage } }
    var shutdownCount: Int { events.filter { if case .shutdown = $0 { true } else { false } }.count }
    var closeCount: Int { events.filter { if case .close = $0 { true } else { false } }.count }

    func shutdown(_ descriptor: Int32) -> Int32 {
        lock.withLock { eventsStorage.append(.shutdown(descriptor)) }
        return 0
    }

    func close(_ descriptor: Int32) -> Int32 {
        lock.withLock { eventsStorage.append(.close(descriptor)) }
        return 0
    }
}

private enum POSIXReceiveLifecycleEvent: Equatable {
    case shutdown(Int32)
    case close(Int32)
}

private final class POSIXReceiveTransportReference: @unchecked Sendable {
    private let lock = NSLock()
    private weak var transport: POSIXSocketTransport?

    func set(_ transport: POSIXSocketTransport) {
        lock.withLock { self.transport = transport }
    }

    func closeTransport() {
        let current = lock.withLock { transport }
        if let current {
            current.close()
        }
    }
}

private final class POSIXReceiveInteger: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int { lock.withLock { storage } }

    func store(_ value: Int) {
        lock.withLock { storage = value }
    }
}

/// A reader that blocks like `recv` on a silent peer until `releaseAll`, then returns one byte.
private final class POSIXBlockedReaderGate: @unchecked Sendable {
    private let lock = NSLock()
    private let enteredSignal = DispatchSemaphore(value: 0)
    private let releaseSignal = DispatchSemaphore(value: 0)
    private var enteredStorage = 0

    var entered: Int { lock.withLock { enteredStorage } }

    func read(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ maxLength: Int) -> POSIXSocketCallResult<Int> {
        _ = descriptor
        lock.withLock { enteredStorage += 1 }
        enteredSignal.signal()
        releaseSignal.wait()
        buffer?.storeBytes(of: 0x5a, as: UInt8.self)
        return POSIXSocketCallResult(min(1, maxLength))
    }

    func waitForEntered(_ count: Int, timeout: DispatchTime) {
        for _ in 0..<count where enteredSignal.wait(timeout: timeout) == .timedOut {
            return
        }
    }

    func releaseAll(_ count: Int) {
        for _ in 0..<count {
            releaseSignal.signal()
        }
    }
}

/// A recv that a caught signal interrupts `interruptions` times (EINTR), moving `clock` on by `step` each call, then returns `bytes`.
private final class POSIXInterruptedReader: @unchecked Sendable {
    private let lock = NSLock()
    private let interruptions: Int
    private let clock: POSIXInterruptionClock
    private let step: Duration
    private let bytes: [UInt8]
    private let beforeRead: (@Sendable () -> Void)?
    private var callCountStorage = 0

    init(
        interruptions: Int,
        clock: POSIXInterruptionClock,
        step: Duration,
        bytes: [UInt8],
        beforeRead: (@Sendable () -> Void)? = nil
    ) {
        self.interruptions = interruptions
        self.clock = clock
        self.step = step
        self.bytes = bytes
        self.beforeRead = beforeRead
    }

    var callCount: Int { lock.withLock { callCountStorage } }

    func read(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ maxLength: Int) -> POSIXSocketCallResult<Int> {
        _ = descriptor
        let call = lock.withLock { () -> Int in
            callCountStorage += 1
            return callCountStorage
        }
        beforeRead?()
        clock.advance(by: step)
        if call <= interruptions {
            return POSIXSocketCallResult(-1, errno: EINTR)
        }
        let count = min(bytes.count, maxLength)
        bytes.withUnsafeBytes { source in
            if let buffer, let base = source.baseAddress, count > 0 {
                buffer.copyMemory(from: base, byteCount: count)
            }
        }
        return POSIXSocketCallResult(count, errno: 0)
    }
}
