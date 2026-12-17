import Foundation
import XCTest
@testable import SMBee

/// Issue 124: the one-shot APIs build their session with `SMBClient.defaultRequestTimeout`, so a server
/// that stops answering after TREE_CONNECT ends the call with an error instead of an endless wait.
/// Issue 215: the named-pipe RPC of `listShares` / `lookupSIDs` is bounded too.
final class SMBOneShotRequestTimeoutTests: SMBeeTestCase, SMBeeTestHelpers {
    func testOneShotStatTimesOutAndRetriesOnceWhenServerGoesSilentAfterTreeConnect() async throws {
        // The retry's connection loss is reported as connectionLost of the operation (SMBClient.withSession).
        try await assertOneShotTimesOutWhenServerGoesSilent(expectedAttempts: 2, expected: .failure(Self.isStatConnectionLost)) { makeTransport in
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
        try await assertListSharesTimesOut(answeredAfterTreeConnect: [])
    }

    func testOneShotListSharesTimesOutWhenServerGoesSilentBeforeBindAck() async throws {
        try await assertListSharesTimesOut(answeredAfterTreeConnect: try pipeOpenAndBindResponses(bind: try srvsvcBind()))
    }

    func testOneShotListSharesTimesOutWhenServerGoesSilentBeforeRPCResponse() async throws {
        try await assertListSharesTimesOut(
            answeredAfterTreeConnect: try pipeOpenAndBindResponses(bind: try srvsvcBind()) + [try bindAckResponse()]
        )
    }

    func testOneShotLookupSIDsTimesOutWhenServerGoesSilentAfterTreeConnect() async throws {
        try await assertLookupSIDsTimesOut(answeredAfterTreeConnect: [])
    }

    func testOneShotLookupSIDsTimesOutWhenServerGoesSilentBeforeBindAck() async throws {
        try await assertLookupSIDsTimesOut(answeredAfterTreeConnect: try pipeOpenAndBindResponses(bind: try lsarpcBind()))
    }

    func testOneShotLookupSIDsTimesOutWhenServerGoesSilentBeforeRPCResponse() async throws {
        try await assertLookupSIDsTimesOut(
            answeredAfterTreeConnect: try pipeOpenAndBindResponses(bind: try lsarpcBind()) + [try bindAckResponse()]
        )
    }

    /// The names are decoded before LsarClose, so a timed-out LsarClose is logged and the names are returned.
    func testOneShotLookupSIDsReturnsNamesWhenServerGoesSilentBeforeLsarCloseResponse() async throws {
        let lines = SMBOneShotRecorded<String>()
        SMBOneShotSessionTestOverride.debugLogger = SMBSessionDebugLogger(
            configuration: SMBSessionDebugConfiguration(enabled: true, traceWire: false, traceWireFull: false),
            sink: { lines.append($0) }
        )
        defer { SMBOneShotSessionTestOverride.debugLogger = nil }
        let resolved = SMBOneShotRecorded<[SMBResolvedSIDName?]>()
        try await assertOneShotTimesOutWhenServerGoesSilent(
            answeredAfterTreeConnect: try pipeOpenAndBindResponses(bind: try lsarpcBind())
                + [try bindAckResponse(), try lsarOpenPolicyResponse(), try lsarLookupSidsResponse()],
            expectedAttempts: 1,
            expected: .success
        ) { makeTransport in
            let names = try await SMBClient.lookupSIDs(
                host: "server",
                sids: ["S-1-5-32-544"],
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: makeTransport
            )
            resolved.append(names)
        }
        XCTAssertEqual(resolved.values, [[SMBResolvedSIDName(use: 4, domain: "BUILTIN", name: "Administrators")]])
        XCTAssertTrue(
            lines.values.contains { $0.hasPrefix("[warn] lsar_close_failed ") },
            "LsarClose failure is not logged"
        )
    }

    private func assertListSharesTimesOut(answeredAfterTreeConnect: [[UInt8]]) async throws {
        try await assertOneShotTimesOutWhenServerGoesSilent(
            answeredAfterTreeConnect: answeredAfterTreeConnect,
            expectedAttempts: 1,
            expected: .failure(Self.isConnectionLost("LIST_SHARES"))
        ) { makeTransport in
            _ = try await SMBClient.listShares(
                host: "server",
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: makeTransport
            )
        }
    }

    private func assertLookupSIDsTimesOut(answeredAfterTreeConnect: [[UInt8]]) async throws {
        try await assertOneShotTimesOutWhenServerGoesSilent(
            answeredAfterTreeConnect: answeredAfterTreeConnect,
            expectedAttempts: 1,
            expected: .failure(Self.isConnectionLost("LOOKUP_SIDS"))
        ) { makeTransport in
            _ = try await SMBClient.lookupSIDs(
                host: "server",
                sids: ["S-1-5-32-544"],
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: makeTransport
            )
        }
    }

    private func srvsvcBind() throws -> [UInt8] {
        try DCERPC.encodeBind(callId: 1, abstractSyntax: SRVSVC.interfaceUUID, abstractVersion: SRVSVC.interfaceVersion)
    }

    private func lsarpcBind() throws -> [UInt8] {
        try DCERPC.encodeBind(callId: 1, abstractSyntax: LSARPC.interfaceUUID, abstractVersion: LSARPC.interfaceVersion)
    }

    /// The pipe CREATE and the WRITE of the bind, as the first requests after the handshake (their MessageIds
    /// follow `authenticatedTreeResponses`; the script transport shifts them past VALIDATE_NEGOTIATE).
    private func pipeOpenAndBindResponses(bind: [UInt8]) throws -> [[UInt8]] {
        [
            try smb2CreateResponse(fileId: hexBytes("00112233445566778899aabbccddeeff"), messageId: 4, treeId: 0x3344),
            try smb2WriteResponse(count: bind.count, messageId: 5, treeId: 0x3344)
        ]
    }

    /// The READ of the bind_ack that follows `pipeOpenAndBindResponses`.
    private func bindAckResponse() throws -> [UInt8] {
        try smb2ReadResponse(dcerpcBindAck(), messageId: 6, treeId: 0x3344)
    }

    /// The TRANSCEIVE of LsarOpenPolicy2 (call 2) that follows `bindAckResponse`.
    private func lsarOpenPolicyResponse() throws -> [UInt8] {
        let stub = Array(repeating: UInt8(0x22), count: 20) + [0, 0, 0, 0]
        return try lsarTransceiveResponse(stub: stub, callId: 2, messageId: 7)
    }

    /// The TRANSCEIVE of LsarLookupSids (call 3) that follows `lsarOpenPolicyResponse`: S-1-5-32-544 is
    /// BUILTIN\Administrators (an alias, use 4).
    private func lsarLookupSidsResponse() throws -> [UInt8] {
        var writer = NDRWriter()
        writer.writeUInt32(0x0002_0000) // ReferencedDomains pointer
        writer.writeUInt32(1) // Entries
        writer.writeUInt32(0x0002_0004) // Domains array pointer
        writer.writeUInt32(32) // MaxEntries
        writer.writeUInt32(1) // conformant count
        let domain = Array("BUILTIN".utf16)
        writer.writeUInt16(UInt16(domain.count * 2))
        writer.writeUInt16(UInt16(domain.count * 2))
        writer.writeUInt32(0x0002_0008) // Name.Buffer pointer
        writer.writeUInt32(0x0002_000c) // Sid pointer
        writer.writeUInt32(UInt32(domain.count))
        writer.writeUInt32(0)
        writer.writeUInt32(UInt32(domain.count))
        for unit in domain { writer.writeUInt16(unit) }
        if domain.count % 2 != 0 { writer.writeUInt16(0) }
        let domainSid = try SMB2SetInfo.encodeSID("S-1-5-32")
        writer.writeUInt32(UInt32(domainSid[1]))
        writer.writeBytes(domainSid)
        writer.writeUInt32(1) // TranslatedNames.Entries
        writer.writeUInt32(0x0002_0010) // Names pointer
        writer.writeUInt32(1) // conformant count
        let name = Array("Administrators".utf16)
        writer.writeUInt16(4) // Use = SidTypeAlias
        writer.writeUInt16(0)
        writer.writeUInt16(UInt16(name.count * 2))
        writer.writeUInt16(UInt16(name.count * 2))
        writer.writeUInt32(0x0002_0014)
        writer.writeUInt32(0) // DomainIndex
        writer.writeUInt32(UInt32(name.count))
        writer.writeUInt32(0)
        writer.writeUInt32(UInt32(name.count))
        for unit in name { writer.writeUInt16(unit) }
        if name.count % 2 != 0 { writer.writeUInt16(0) }
        writer.writeUInt32(1) // MappedCount
        writer.writeUInt32(0) // STATUS_SUCCESS
        return try lsarTransceiveResponse(stub: writer.bytes, callId: 3, messageId: 8)
    }

    private func lsarTransceiveResponse(stub: [UInt8], callId: UInt32, messageId: UInt64) throws -> [UInt8] {
        try smb2IoctlResponse(
            output: try dcerpcResponsePDU(stub: stub, flags: 0x03, callId: callId),
            status: 0,
            messageId: messageId,
            treeId: 0x3344,
            fileId: hexBytes("00112233445566778899aabbccddeeff")
        )
    }

    private static func isStatConnectionLost(_ error: Error) -> Bool {
        guard case SMBError.connectionLost(operation: "STAT") = error else { return false }
        return true
    }

    private static func isConnectionLost(_ operation: String) -> @Sendable (Error) -> Bool {
        { error in
            guard case SMBError.connectionLost(operation: let reported) = error else { return false }
            return reported == operation
        }
    }

    /// Runs `operation` against servers that answer the handshake and `answeredAfterTreeConnect`, then go
    /// silent. After each attempt sends its silent request, waits with the clock still for a timer of
    /// `defaultRequestTimeout`, then advances the one-shot session clock until the request timeout closes
    /// the transport.
    private func assertOneShotTimesOutWhenServerGoesSilent(
        answeredAfterTreeConnect: [[UInt8]] = [],
        expectedAttempts: Int,
        expected: SMBOneShotExpectedOutcome,
        operation: @escaping @Sendable (@escaping @Sendable () -> SMBTransport) async throws -> Void
    ) async throws {
        let clock = SMBActivationTestClock()
        let durations = SMBOneShotRecorded<Duration>()
        SMBOneShotSessionTestOverride.sessionTime = SMBSessionMonotonicTime(
            now: clock.source.now,
            sleep: { duration in
                durations.append(duration)
                try await clock.source.sleep(duration)
            }
        )
        defer { SMBOneShotSessionTestOverride.sessionTime = nil }
        let handshake = try authenticatedTreeResponses() + answeredAfterTreeConnect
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

        switch (expected, finished.error) {
        case (.failure(let isExpected), let error?):
            XCTAssertTrue(isExpected(error), "unexpected error: \(error)")
        case (.failure, nil):
            XCTFail("one-shot call against a silent server unexpectedly succeeded")
        case (.success, let error?):
            XCTFail("one-shot call failed after the request timeout: \(error)")
        case (.success, nil):
            break
        }
        XCTAssertEqual(transports.count, expectedAttempts)
    }
}

private enum SMBOneShotExpectedOutcome {
    case failure((Error) -> Bool)
    /// The silent request times out, and the operation still returns (it does not need that response).
    case success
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

/// What the call or the session reported from other tasks (timer durations, debug lines, results), in order.
private final class SMBOneShotRecorded<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Element] = []

    var values: [Element] { lock.withLock { storage } }

    func append(_ element: Element) {
        lock.withLock { storage.append(element) }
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
