import Foundation
import XCTest
@testable import SMBee

/// Issue 124: the one-shot APIs build their session with `SMBClient.defaultRequestTimeout`, so a server
/// that stops answering after TREE_CONNECT ends the call with an error instead of an endless wait.
final class SMBOneShotRequestTimeoutTests: SMBeeTestCase, SMBeeTestHelpers {
    func testOneShotStatTimesOutAndRetriesOnceWhenServerGoesSilentAfterTreeConnect() async throws {
        // The retry's connection loss is reported as connectionLost of the operation (SMBClient.withSession).
        try await assertOneShotTimesOutAfterTreeConnect(expectedAttempts: 2, expectedError: Self.isStatConnectionLost) { makeTransport in
            _ = try await SMBClient.stat(
                host: "server",
                share: "share",
                path: "a.txt",
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: makeTransport
            )
        }
    }

    func testOneShotListSharesTimesOutWhenServerGoesSilentAfterTreeConnect() async throws {
        try await assertOneShotTimesOutAfterTreeConnect(expectedAttempts: 1, expectedError: Self.isRequestTimeout) { makeTransport in
            _ = try await SMBClient.listShares(
                host: "server",
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: makeTransport
            )
        }
    }

    func testOneShotLookupSIDsTimesOutWhenServerGoesSilentAfterTreeConnect() async throws {
        try await assertOneShotTimesOutAfterTreeConnect(expectedAttempts: 1, expectedError: Self.isRequestTimeout) { makeTransport in
            _ = try await SMBClient.lookupSIDs(
                host: "server",
                sids: ["S-1-5-32-544"],
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: makeTransport
            )
        }
    }

    private static func isStatConnectionLost(_ error: Error) -> Bool {
        guard case SMBError.connectionLost(operation: "STAT") = error else { return false }
        return true
    }

    private static func isRequestTimeout(_ error: Error) -> Bool {
        guard case SMBTransportError.timedOut = error else { return false }
        return true
    }

    /// Runs `operation` against servers that answer the handshake and then go silent. After each attempt
    /// sends its silent request, waits with the clock still for a timer of `defaultRequestTimeout`, then
    /// advances the one-shot session clock until the request timeout closes the transport.
    private func assertOneShotTimesOutAfterTreeConnect(
        expectedAttempts: Int,
        expectedError: @escaping (Error) -> Bool,
        operation: @escaping @Sendable (@escaping @Sendable () -> SMBTransport) async throws -> Void
    ) async throws {
        let clock = SMBActivationTestClock()
        let durations = SMBOneShotTimerDurations()
        SMBOneShotSessionTestOverride.sessionTime = SMBSessionMonotonicTime(
            now: clock.source.now,
            sleep: { duration in
                durations.append(duration)
                try await clock.source.sleep(duration)
            }
        )
        defer { SMBOneShotSessionTestOverride.sessionTime = nil }
        let handshake = try authenticatedTreeResponses()
        let inbound = try framed(handshake)
        let transports = SMBSilentAfterHandshakeTransports()
        let finished = SMBOneShotCallOutcome()
        let call = Task {
            do {
                try await operation {
                    transports.make(
                        inner: SMBValidateNegotiateScriptTransport(inbound: inbound),
                        handshakeSendCount: handshake.count,
                        timerCount: { durations.values.count }
                    )
                }
                finished.record(nil)
            } catch {
                finished.record(error)
            }
        }
        defer { call.cancel() }

        for attempt in 1...expectedAttempts {
            // The clock stays still during the handshake, so no handshake request can time out.
            try await awaitWithTimeout("attempt \(attempt) sends a request after TREE_CONNECT") {
                while transports.silentSendCount(attempt: attempt) < 1 {
                    try Task.checkCancellation()
                    await Task.yield()
                }
            }
            // Handshake requests also arm timers before their responses cancel them, so only a timer started
            // after the silent send shows that the unanswered request itself is bounded. The clock is still
            // here, so that timer records the full defaultRequestTimeout, and the next attempt's handshake
            // timers do not exist yet.
            try await awaitWithTimeout("attempt \(attempt) arms a timer of defaultRequestTimeout after the silent send") {
                while !transports.armedAfterSilentSend(attempt: attempt, timers: durations.values, of: SMBClient.defaultRequestTimeout) {
                    try Task.checkCancellation()
                    await Task.yield()
                }
            }
            try await awaitWithTimeout("attempt \(attempt) request timeout closes the transport") {
                while transports.closeCount(attempt: attempt) < 1 {
                    try Task.checkCancellation()
                    clock.advance(by: .seconds(10), resumeDueSleeps: true)
                    await Task.yield()
                }
            }
        }
        // Cleanup after the last attempt may still race a timer on the clock, so keep it moving.
        try await awaitWithTimeout("one-shot call ends after the request timeout") {
            while !finished.isRecorded {
                try Task.checkCancellation()
                clock.advance(by: .seconds(10), resumeDueSleeps: true)
                await Task.yield()
            }
        }

        if let error = finished.error {
            XCTAssertTrue(expectedError(error), "unexpected error: \(error)")
        } else {
            XCTFail("one-shot call against a silent server unexpectedly succeeded")
        }
        XCTAssertEqual(transports.count, expectedAttempts)
    }
}

private final class SMBOneShotCallOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded = false
    private var storedError: Error?

    var isRecorded: Bool { lock.withLock { recorded } }
    var error: Error? { lock.withLock { storedError } }

    func record(_ error: Error?) {
        lock.withLock {
            recorded = true
            storedError = error
        }
    }
}

private final class SMBOneShotTimerDurations: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Duration] = []

    var values: [Duration] { lock.withLock { storage } }

    func append(_ duration: Duration) {
        lock.withLock { storage.append(duration) }
    }
}

/// The transports one one-shot call created, in order (one per attempt).
private final class SMBSilentAfterHandshakeTransports: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SMBSilentAfterHandshakeTransport] = []

    var count: Int { lock.withLock { storage.count } }

    func make(
        inner: SMBValidateNegotiateScriptTransport,
        handshakeSendCount: Int,
        timerCount: @escaping @Sendable () -> Int
    ) -> SMBTransport {
        let transport = SMBSilentAfterHandshakeTransport(
            inner: inner,
            handshakeSendCount: handshakeSendCount,
            timerCount: timerCount
        )
        lock.withLock { storage.append(transport) }
        return transport
    }

    func silentSendCount(attempt: Int) -> Int {
        transport(attempt: attempt)?.silentSendCount ?? 0
    }

    func closeCount(attempt: Int) -> Int {
        transport(attempt: attempt)?.closeCount ?? 0
    }

    func armedAfterSilentSend(attempt: Int, timers: [Duration], of duration: Duration) -> Bool {
        guard let start = transport(attempt: attempt)?.timersAtSilentSend, start <= timers.count else { return false }
        return timers[start...].contains(duration)
    }

    private func transport(attempt: Int) -> SMBSilentAfterHandshakeTransport? {
        lock.withLock { attempt <= storage.count ? storage[attempt - 1] : nil }
    }
}

/// Answers the scripted handshake, then accepts every later request without answering it: a server that
/// stops responding without sending a RST.
private final class SMBSilentAfterHandshakeTransport: SMBTransport, @unchecked Sendable {
    private let inner: SMBValidateNegotiateScriptTransport
    private let handshakeSendCount: Int
    private let timerCount: @Sendable () -> Int
    private let lock = NSLock()
    private var sendCount = 0
    private var timersAtSilentSendStorage: Int?

    init(
        inner: SMBValidateNegotiateScriptTransport,
        handshakeSendCount: Int,
        timerCount: @escaping @Sendable () -> Int
    ) {
        self.inner = inner
        self.handshakeSendCount = handshakeSendCount
        self.timerCount = timerCount
    }

    /// How many timers the session had started when the first unanswered request reached the transport.
    var timersAtSilentSend: Int? {
        lock.withLock { timersAtSilentSendStorage }
    }

    var silentSendCount: Int {
        lock.withLock { max(0, sendCount - handshakeSendCount) }
    }

    var closeCount: Int { inner.closeCount }

    func connect(host: String, port: UInt16) async throws {
        try await inner.connect(host: host, port: port)
    }

    func send(_ bytes: [UInt8]) async throws {
        let sent = lock.withLock { () -> Int in
            sendCount += 1
            if sendCount == handshakeSendCount + 1 {
                timersAtSilentSendStorage = timerCount()
            }
            return sendCount
        }
        if sent <= handshakeSendCount {
            try await inner.send(bytes)
        } else if inner.closeCount > 0 {
            throw SMBTransportError.connectionClosed
        }
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        try await inner.receive(maxLength: maxLength)
    }

    func close() {
        inner.close()
    }
}
