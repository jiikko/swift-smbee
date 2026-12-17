import Foundation
@testable import SMBee
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A connection that was never established is `SMBTransportError.connectFailed`, apart from a lost connection and an
/// operation deadline, and the one-shot calls neither retry it nor wrap it in `connectionLost` (issue 191).
final class SMBConnectFailureTests: SMBeeTestCase {
    private static let credential = SMBCredential(username: "user", password: "pass")

    func testResolverCodesThatMeanAnUnknownHostStayInvalidAddress() {
        XCTAssertEqual(POSIXSocketTransport.resolutionError(code: EAI_NONAME, errno: 0), .invalidAddress)
        XCTAssertEqual(POSIXSocketTransport.resolutionError(code: EAI_SERVICE, errno: 0), .invalidAddress)
    }

    func testResolverCodesThatDoNotMeanAnUnknownHostAreConnectFailures() {
        XCTAssertEqual(
            POSIXSocketTransport.resolutionError(code: EAI_AGAIN, errno: 0),
            .connectFailed(SMBConnectFailure(
                reason: .nameResolution, attempts: [SMBConnectFailure.Attempt(operation: "getaddrinfo", code: EAI_AGAIN)]
            ))
        )
        XCTAssertEqual(POSIXSocketTransport.resolutionError(code: EAI_FAIL, errno: 0).connectFailureReasonForTesting, .nameResolution)
        XCTAssertEqual(POSIXSocketTransport.resolutionError(code: EAI_MEMORY, errno: 0).connectFailureReasonForTesting, .localResources)
        XCTAssertEqual(
            POSIXSocketTransport.resolutionError(code: EAI_SYSTEM, errno: EMFILE),
            .connectFailed(SMBConnectFailure(
                reason: .localResources,
                attempts: [
                    SMBConnectFailure.Attempt(operation: "getaddrinfo", code: EAI_SYSTEM),
                    SMBConnectFailure.Attempt(operation: "getaddrinfo (errno)", code: EMFILE)
                ]
            ))
        )
    }

    /// Through the transport's own resolver call, not only the mapping.
    func testPOSIXConnectReportsATemporaryResolverFailure() async throws {
        let fake = POSIXConnectSyscallFake()
        var syscalls = fake.syscalls
        syscalls.getAddressInfo = { _, _, _, _ in POSIXSocketCallResult(EAI_AGAIN) }
        let transport = POSIXSocketTransport(timeout: nil, syscalls: syscalls, shutdown: fake.shutdown, close: fake.close)

        do {
            try await transport.connect(host: "server", port: 445)
            XCTFail("connect unexpectedly succeeded")
        } catch SMBTransportError.connectFailed(let failure) {
            XCTAssertEqual(failure.reason, .nameResolution)
        }
        XCTAssertEqual(fake.connectCount, 0)
    }

    /// A close() that arrives while the name resolves is the caller's close, not a failed resolution.
    func testPOSIXConnectClosedDuringNameResolutionIsAClose() async throws {
        let fake = POSIXConnectSyscallFake()
        let box = TransportBox()
        var syscalls = fake.syscalls
        syscalls.getAddressInfo = { _, _, _, _ in
            box.transport?.close()
            return POSIXSocketCallResult(EAI_AGAIN)
        }
        let transport = POSIXSocketTransport(timeout: nil, syscalls: syscalls, shutdown: fake.shutdown, close: fake.close)
        box.transport = transport

        do {
            try await transport.connect(host: "server", port: 445)
            XCTFail("connect unexpectedly succeeded")
        } catch let error as SMBTransportError {
            XCTAssertEqual(error, .connectionClosed)
        }
    }

    func testPOSIXConnectTriesEveryAddressAndReportsEachFailure() async throws {
        let fake = POSIXConnectSyscallFake(connectResults: [
            POSIXSocketCallResult(-1, errno: EHOSTUNREACH),
            POSIXSocketCallResult(-1, errno: ECONNREFUSED)
        ])
        let addresses = FakeAddressList(count: 2)
        var syscalls = fake.syscalls
        addresses.install(into: &syscalls)
        let transport = POSIXSocketTransport(timeout: nil, syscalls: syscalls, shutdown: fake.shutdown, close: fake.close)

        do {
            try await transport.connect(host: "server", port: 445)
            XCTFail("connect unexpectedly succeeded")
        } catch SMBTransportError.connectFailed(let failure) {
            XCTAssertEqual(failure.reason, .refused)
            XCTAssertEqual(failure.attempts, [
                SMBConnectFailure.Attempt(operation: "connect", code: EHOSTUNREACH),
                SMBConnectFailure.Attempt(operation: "connect", code: ECONNREFUSED)
            ])
        }
        XCTAssertEqual(fake.connectCount, 2)
        XCTAssertEqual(addresses.freedCount, 2)
    }

    /// The first address of two gets half of the connect timeout; when it does not answer, the second is tried in the
    /// time left (issue 242).
    func testPOSIXConnectTriesTheNextAddressWhenOneDoesNotAnswerInItsShare() async throws {
        let fake = POSIXConnectSyscallFake(
            connectResults: [POSIXSocketCallResult(-1, errno: EINPROGRESS), POSIXSocketCallResult(-1, errno: EINPROGRESS)],
            pollSteps: [
                POSIXConnectFakePollStep(result: 0, clockAdvance: .milliseconds(50)),
                POSIXConnectFakePollStep(result: 1, revents: Int16(POLLOUT))
            ]
        )
        let addresses = FakeAddressList(count: 2)
        var syscalls = fake.syscalls
        addresses.install(into: &syscalls)
        let transport = POSIXSocketTransport(
            timeout: .milliseconds(100), syscalls: syscalls, shutdown: fake.shutdown, close: fake.close
        )

        try await transport.connect(host: "server", port: 445)

        XCTAssertEqual(fake.connectCount, 2)
        XCTAssertEqual(fake.pollTimeouts, [50, 50])
        XCTAssertEqual(addresses.freedCount, 2)
        transport.close()
    }

    /// Without a timeout, an address the system gave up on (ETIMEDOUT) is a failed address like a refused one.
    func testPOSIXConnectTriesTheNextAddressAfterTheSystemTimesOutOnOne() async throws {
        let fake = POSIXConnectSyscallFake(
            connectResults: [POSIXSocketCallResult(-1, errno: EINPROGRESS), POSIXSocketCallResult(-1, errno: EINPROGRESS)],
            pollSteps: [
                POSIXConnectFakePollStep(result: 1, revents: Int16(POLLOUT)),
                POSIXConnectFakePollStep(result: 1, revents: Int16(POLLOUT))
            ],
            socketErrors: [POSIXSocketCallResult(ETIMEDOUT), POSIXSocketCallResult(0)]
        )
        let addresses = FakeAddressList(count: 2)
        var syscalls = fake.syscalls
        addresses.install(into: &syscalls)
        let transport = POSIXSocketTransport(timeout: nil, syscalls: syscalls, shutdown: fake.shutdown, close: fake.close)

        try await transport.connect(host: "server", port: 445)

        XCTAssertEqual(fake.connectCount, 2)
        transport.close()
    }

    func testPOSIXConnectWhoseEveryAddressTheSystemGaveUpOnHasTimedOut() async throws {
        let fake = POSIXConnectSyscallFake(
            connectResults: [POSIXSocketCallResult(-1, errno: EINPROGRESS), POSIXSocketCallResult(-1, errno: EINPROGRESS)],
            pollSteps: [
                POSIXConnectFakePollStep(result: 1, revents: Int16(POLLOUT)),
                POSIXConnectFakePollStep(result: 1, revents: Int16(POLLOUT))
            ],
            socketErrors: [POSIXSocketCallResult(ETIMEDOUT), POSIXSocketCallResult(ETIMEDOUT)]
        )
        let addresses = FakeAddressList(count: 2)
        var syscalls = fake.syscalls
        addresses.install(into: &syscalls)
        let transport = POSIXSocketTransport(timeout: nil, syscalls: syscalls, shutdown: fake.shutdown, close: fake.close)

        do {
            try await transport.connect(host: "server", port: 445)
            XCTFail("connect unexpectedly succeeded")
        } catch SMBTransportError.connectFailed(let failure) {
            XCTAssertEqual(failure.reason, .timedOut)
            XCTAssertEqual(failure.attempts, [
                SMBConnectFailure.Attempt(operation: "connect", code: ETIMEDOUT),
                SMBConnectFailure.Attempt(operation: "connect", code: ETIMEDOUT)
            ])
        }
        XCTAssertEqual(fake.connectCount, 2)
    }

    /// Once the whole connect timeout has run out, no further address is tried.
    func testPOSIXConnectStopsWhenTheWholeTimeoutRunsOut() async throws {
        let fake = POSIXConnectSyscallFake(pollSteps: [POSIXConnectFakePollStep(result: 0, clockAdvance: .milliseconds(100))])
        let addresses = FakeAddressList(count: 2)
        var syscalls = fake.syscalls
        addresses.install(into: &syscalls)
        let transport = POSIXSocketTransport(
            timeout: .milliseconds(100), syscalls: syscalls, shutdown: fake.shutdown, close: fake.close
        )

        do {
            try await transport.connect(host: "server", port: 445)
            XCTFail("connect unexpectedly succeeded")
        } catch SMBTransportError.connectFailed(let failure) {
            XCTAssertEqual(failure.reason, .timedOut)
            XCTAssertEqual(failure.attempts, [SMBConnectFailure.Attempt(operation: "connect (timeout)", code: nil)])
        }
        XCTAssertEqual(fake.connectCount, 1)
        XCTAssertEqual(addresses.freedCount, 2)
    }

    /// Each untried address gets an even share of the time left: after the first of three refused at once, the second
    /// gets half of the 100 ms, and the third the rest.
    func testPOSIXConnectSharesTheTimeLeftAmongTheUntriedAddresses() async throws {
        let fake = POSIXConnectSyscallFake(
            connectResults: [
                POSIXSocketCallResult(-1, errno: ECONNREFUSED),
                POSIXSocketCallResult(-1, errno: EINPROGRESS),
                POSIXSocketCallResult(-1, errno: EINPROGRESS)
            ],
            pollSteps: [
                POSIXConnectFakePollStep(result: 0, clockAdvance: .milliseconds(50)),
                POSIXConnectFakePollStep(result: 1, revents: Int16(POLLOUT))
            ]
        )
        let addresses = FakeAddressList(count: 3)
        var syscalls = fake.syscalls
        addresses.install(into: &syscalls)
        let transport = POSIXSocketTransport(
            timeout: .milliseconds(100), syscalls: syscalls, shutdown: fake.shutdown, close: fake.close
        )

        try await transport.connect(host: "server", port: 445)

        XCTAssertEqual(fake.connectCount, 3)
        XCTAssertEqual(fake.pollTimeouts, [50, 50])
        transport.close()
    }

    /// An address whose socket() failed is tried, so it no longer takes a share of the time.
    func testPOSIXConnectCountsAnAddressWhoseSocketFailedAsTried() async throws {
        let fake = POSIXConnectSyscallFake(
            connectResults: [POSIXSocketCallResult(-1, errno: EINPROGRESS), POSIXSocketCallResult(-1, errno: EINPROGRESS)],
            pollSteps: [
                POSIXConnectFakePollStep(result: 0, clockAdvance: .milliseconds(50)),
                POSIXConnectFakePollStep(result: 1, revents: Int16(POLLOUT))
            ]
        )
        let socketCalls = LockedCounter()
        let base = fake.syscalls
        var syscalls = POSIXSocketSyscalls(
            socket: { family, type, protocolValue in
                socketCalls.increment()
                guard socketCalls.value > 1 else { return POSIXSocketCallResult(-1, errno: EAFNOSUPPORT) }
                return base.socket(family, type, protocolValue)
            },
            connect: base.connect,
            fcntl: base.fcntl,
            poll: base.poll,
            getSocketError: base.getSocketError,
            setSocketOption: base.setSocketOption,
            now: base.now
        )
        let addresses = FakeAddressList(count: 3)
        addresses.install(into: &syscalls)
        let transport = POSIXSocketTransport(
            timeout: .milliseconds(100), syscalls: syscalls, shutdown: fake.shutdown, close: fake.close
        )

        try await transport.connect(host: "server", port: 445)

        XCTAssertEqual(fake.connectCount, 2)
        XCTAssertEqual(fake.pollTimeouts, [50, 50])
        transport.close()
    }

    /// The system gave up on the last address before the whole connect's deadline: the caller did not wait out its
    /// timeout, so the reason comes from every address.
    func testPOSIXConnectWhoseLastAddressTimedOutBeforeTheDeadlineSummarizesTheAddresses() async throws {
        let fake = POSIXConnectSyscallFake(
            connectResults: [POSIXSocketCallResult(-1, errno: ECONNREFUSED), POSIXSocketCallResult(-1, errno: EINPROGRESS)],
            pollSteps: [POSIXConnectFakePollStep(result: 1, revents: Int16(POLLOUT))],
            socketErrors: [POSIXSocketCallResult(ETIMEDOUT)]
        )
        let addresses = FakeAddressList(count: 2)
        var syscalls = fake.syscalls
        addresses.install(into: &syscalls)
        let transport = POSIXSocketTransport(
            timeout: .milliseconds(100), syscalls: syscalls, shutdown: fake.shutdown, close: fake.close
        )

        do {
            try await transport.connect(host: "server", port: 445)
            XCTFail("connect unexpectedly succeeded")
        } catch SMBTransportError.connectFailed(let failure) {
            XCTAssertEqual(failure.reason, .refused)
        }
        XCTAssertEqual(fake.connectCount, 2)
    }

    /// The last address runs into the whole connect's deadline after the first refused: the caller waited out its
    /// timeout, and is told so.
    func testPOSIXConnectThatRanOutOfTimeOnTheLastAddressHasTimedOut() async throws {
        let fake = POSIXConnectSyscallFake(
            connectResults: [POSIXSocketCallResult(-1, errno: ECONNREFUSED), POSIXSocketCallResult(-1, errno: EINPROGRESS)],
            pollSteps: [POSIXConnectFakePollStep(result: 0, clockAdvance: .milliseconds(100))]
        )
        let addresses = FakeAddressList(count: 2)
        var syscalls = fake.syscalls
        addresses.install(into: &syscalls)
        let transport = POSIXSocketTransport(
            timeout: .milliseconds(100), syscalls: syscalls, shutdown: fake.shutdown, close: fake.close
        )

        do {
            try await transport.connect(host: "server", port: 445)
            XCTFail("connect unexpectedly succeeded")
        } catch SMBTransportError.connectFailed(let failure) {
            XCTAssertEqual(failure.reason, .timedOut)
            XCTAssertEqual(failure.attempts, [
                SMBConnectFailure.Attempt(operation: "connect", code: ECONNREFUSED),
                SMBConnectFailure.Attempt(operation: "connect (timeout)", code: nil)
            ])
        }
        XCTAssertEqual(fake.connectCount, 2)
        XCTAssertEqual(fake.pollTimeouts, [100])
    }

    func testPOSIXConnectReportsTheSocketFailureOfEveryAddress() async throws {
        let fake = POSIXConnectSyscallFake()
        let base = fake.syscalls
        var syscalls = POSIXSocketSyscalls(
            socket: { _, _, _ in POSIXSocketCallResult(-1, errno: EMFILE) },
            connect: base.connect,
            fcntl: base.fcntl,
            poll: base.poll,
            getSocketError: base.getSocketError,
            setSocketOption: base.setSocketOption,
            now: base.now
        )
        let addresses = FakeAddressList(count: 2)
        addresses.install(into: &syscalls)
        let transport = POSIXSocketTransport(timeout: nil, syscalls: syscalls, shutdown: fake.shutdown, close: fake.close)

        do {
            try await transport.connect(host: "server", port: 445)
            XCTFail("connect unexpectedly succeeded")
        } catch SMBTransportError.connectFailed(let failure) {
            XCTAssertEqual(failure.reason, .localResources)
            XCTAssertEqual(failure.attempts, [
                SMBConnectFailure.Attempt(operation: "socket", code: EMFILE),
                SMBConnectFailure.Attempt(operation: "socket", code: EMFILE)
            ])
        }
        XCTAssertEqual(fake.connectCount, 0)
        XCTAssertEqual(addresses.freedCount, 2)
    }

    /// A close() after the name resolved, while every address fails before installing a descriptor, is still the
    /// caller's close.
    func testPOSIXConnectClosedWhileNoAddressWasConnectingIsAClose() async throws {
        let fake = POSIXConnectSyscallFake()
        let box = TransportBox()
        let base = fake.syscalls
        var syscalls = POSIXSocketSyscalls(
            socket: { _, _, _ in
                box.transport?.close()
                return POSIXSocketCallResult(-1, errno: EMFILE)
            },
            connect: base.connect,
            fcntl: base.fcntl,
            poll: base.poll,
            getSocketError: base.getSocketError,
            setSocketOption: base.setSocketOption,
            now: base.now
        )
        let addresses = FakeAddressList(count: 2)
        addresses.install(into: &syscalls)
        let transport = POSIXSocketTransport(timeout: nil, syscalls: syscalls, shutdown: fake.shutdown, close: fake.close)
        box.transport = transport

        do {
            try await transport.connect(host: "server", port: 445)
            XCTFail("connect unexpectedly succeeded")
        } catch let error as SMBTransportError {
            XCTAssertEqual(error, .connectionClosed)
        }
        XCTAssertEqual(addresses.freedCount, 2)
    }

    func testReasonOfAConnectThatTriedEveryAddress() {
        typealias Reason = SMBConnectFailure.Reason
        XCTAssertEqual(Reason(summarizing: [.unreachable, .refused], stoppedByTimeout: false), .refused)
        XCTAssertEqual(Reason(summarizing: [.other, .unreachable], stoppedByTimeout: false), .unreachable)
        XCTAssertEqual(Reason(summarizing: [.localResources, .notPermitted], stoppedByTimeout: false), .notPermitted)
        XCTAssertEqual(Reason(summarizing: [.notPermitted, .unreachable], stoppedByTimeout: false), .unreachable)
        XCTAssertEqual(Reason(summarizing: [.notPermitted, .refused], stoppedByTimeout: false), .refused)
        // An IPv6 address the system cannot use (EAFNOSUPPORT, `.other`) does not hide that IPv4 ran out of descriptors.
        XCTAssertEqual(Reason(summarizing: [.other, .localResources], stoppedByTimeout: false), .localResources)
        XCTAssertEqual(Reason(summarizing: [.other], stoppedByTimeout: false), .other)
        // An address that did not answer in time says more than one with no route (an IPv6 address on a network
        // without IPv6), and less than one that refused.
        XCTAssertEqual(Reason(summarizing: [.timedOut, .unreachable], stoppedByTimeout: false), .timedOut)
        XCTAssertEqual(Reason(summarizing: [.timedOut, .refused], stoppedByTimeout: false), .refused)
        XCTAssertEqual(Reason(summarizing: [.notPermitted, .timedOut], stoppedByTimeout: false), .timedOut)
        XCTAssertEqual(Reason(summarizing: [.timedOut, .other], stoppedByTimeout: false), .timedOut)
        XCTAssertEqual(Reason(summarizing: [], stoppedByTimeout: false), .other)
        // The caller waited out the timeout, so that is the reason even after an earlier address refused.
        XCTAssertEqual(Reason(summarizing: [.refused, .timedOut], stoppedByTimeout: true), .timedOut)
    }

    func testReasonOfOneFailedCall() {
        typealias Reason = SMBConnectFailure.Reason
        XCTAssertEqual(Reason(errno: ECONNREFUSED), .refused)
        XCTAssertEqual(Reason(errno: ETIMEDOUT), .timedOut)
        XCTAssertEqual(Reason(errno: EHOSTDOWN), .unreachable)
        XCTAssertEqual(Reason(errno: ENETDOWN), .unreachable)
        XCTAssertEqual(Reason(errno: EMFILE), .localResources)
        XCTAssertEqual(Reason(errno: ENFILE), .localResources)
        XCTAssertEqual(Reason(errno: ENOBUFS), .localResources)
        XCTAssertEqual(Reason(errno: ENOMEM), .localResources)
        XCTAssertEqual(Reason(errno: EAGAIN), .localResources)
        XCTAssertEqual(Reason(errno: EPERM), .notPermitted)
        XCTAssertEqual(Reason(errno: EAFNOSUPPORT), .other)
    }

    func testTransportConnectErrorsAreNormalizedOnlyWhenTheyCannotBeACloseOrACancellation() async {
        XCTAssertEqual(
            SMBTransportError.normalizingConnectError(SMBTransportError.timedOut) as? SMBTransportError,
            .connectFailed(SMBConnectFailure(reason: .timedOut))
        )
        XCTAssertEqual(
            SMBTransportError.normalizingConnectError(SMBTransportError.socketFailure("refused by policy")) as? SMBTransportError,
            .connectFailed(SMBConnectFailure(reason: .other, detail: "refused by policy"))
        )
        // A transport closed during its connect throws this too, so it cannot be read as a failure.
        XCTAssertEqual(
            SMBTransportError.normalizingConnectError(SMBTransportError.connectionClosed) as? SMBTransportError,
            .connectionClosed
        )
        XCTAssertEqual(
            SMBTransportError.normalizingConnectError(SMBTransportError.invalidAddress) as? SMBTransportError,
            .invalidAddress
        )
        XCTAssertTrue(SMBTransportError.normalizingConnectError(CocoaError(.fileNoSuchFile)) is CocoaError)

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return SMBTransportError.normalizingConnectError(SMBTransportError.timedOut)
        }
        let afterCancellation = await cancelled.value
        XCTAssertTrue(afterCancellation is CancellationError, "\(afterCancellation)")
    }

    /// A custom transport's `timedOut` from `connect` is a connect that ran out of time, not the operation's deadline.
    func testSessionReportsATransportConnectTimeoutAsAConnectFailure() async throws {
        let transports = LockedCounter()
        do {
            _ = try await SMBClient.stat(
                host: "server", share: "share", path: "a.log", credential: Self.credential,
                makeTransport: {
                    transports.increment()
                    return FailingConnectTransport(failure: SMBTransportError.timedOut)
                }
            )
            XCTFail("stat unexpectedly succeeded")
        } catch SMBTransportError.connectFailed(let failure) {
            XCTAssertEqual(failure.reason, .timedOut)
        }
        XCTAssertEqual(transports.value, 1, "a connect that never succeeded must not be retried")
    }

    func testOneShotCallThrowsARefusedConnectAsItIsWithoutRetrying() async throws {
        let refused = SMBTransportError.connectFailed(SMBConnectFailure(
            reason: .refused, attempts: [SMBConnectFailure.Attempt(operation: "connect", code: ECONNREFUSED)]
        ))
        let transports = LockedCounter()
        let recorder = ConnectWarningRecorder()
        do {
            _ = try await SMBClient.withWarningHandler(recorder.record) {
                try await SMBClient.list(
                    host: "server", share: "share", path: "dir", credential: Self.credential,
                    makeTransport: {
                        transports.increment()
                        return FailingConnectTransport(failure: refused)
                    }
                )
            }
            XCTFail("list unexpectedly succeeded")
        } catch let error as SMBTransportError {
            XCTAssertEqual(error, refused)
        }
        XCTAssertEqual(transports.value, 1)
        XCTAssertEqual(recorder.warnings.map(\.reason), [], "a connect that never succeeded is the caller's error, not a warning")
    }

    /// A one-shot copy of a directory names its call, so it is told apart from a copy of one file.
    func testOneShotCopyDirectoryNamesItsCallWhenTheConnectionIsLost() async throws {
        let recorder = ConnectWarningRecorder()
        do {
            try await SMBClient.withWarningHandler(recorder.record) {
                try await SMBClient.copyDirectory(
                    host: "server", share: "share", fromPath: "source", toPath: "destination", credential: Self.credential,
                    makeTransport: { InMemoryTransport(inbound: [], mode: .eofWhenDrained) }
                )
            }
            XCTFail("copyDirectory unexpectedly succeeded")
        } catch SMBError.connectionLost(let operation) {
            XCTAssertEqual(operation, "COPY_DIRECTORY")
        }
        XCTAssertTrue(recorder.warnings.allSatisfy { $0.message.contains("operation=COPY_DIRECTORY") }, "\(recorder.warnings)")
        XCTAssertFalse(recorder.warnings.isEmpty)
    }

    /// A connection lost after the connect is still retried once and then wrapped, and each loss is reported with its
    /// cause, which `connectionLost` drops.
    func testOneShotCallReportsTheCauseOfEachConnectionLoss() async throws {
        let transports = LockedCounter()
        let recorder = ConnectWarningRecorder()
        do {
            _ = try await SMBClient.withWarningHandler(recorder.record) {
                try await SMBClient.stat(
                    host: "server", share: "share", path: "a.log", credential: Self.credential,
                    makeTransport: {
                        transports.increment()
                        return InMemoryTransport(inbound: [], mode: .eofWhenDrained)
                    }
                )
            }
            XCTFail("stat unexpectedly succeeded")
        } catch SMBError.connectionLost(let operation) {
            XCTAssertEqual(operation, "STAT")
        }
        XCTAssertEqual(transports.value, 2)
        let warnings = recorder.warnings
        XCTAssertEqual(warnings.map(\.reason), ["one_shot_connection_lost", "one_shot_connection_lost"])
        XCTAssertTrue(warnings.first?.message.contains("operation=STAT retry=true") == true, "\(warnings)")
        XCTAssertTrue(warnings.last?.message.contains("operation=STAT retry=false") == true, "\(warnings)")
        XCTAssertTrue(warnings.allSatisfy { $0.message.contains("connectionClosed") }, "\(warnings)")
    }

    /// When the session already reported that it closed the wire on a fault, with the cause, the one-shot call does not
    /// report the same loss again.
    func testOneShotCallDoesNotRepeatALossTheSessionAlreadyReported() async throws {
        let transports = LockedCounter()
        let recorder = ConnectWarningRecorder()
        do {
            _ = try await SMBClient.withWarningHandler(recorder.record) {
                try await SMBClient.stat(
                    host: "server", share: "share", path: "a.log", credential: Self.credential,
                    makeTransport: {
                        transports.increment()
                        return SendFailingTransport()
                    }
                )
            }
            XCTFail("stat unexpectedly succeeded")
        } catch SMBError.connectionLost(let operation) {
            XCTAssertEqual(operation, "STAT")
        }
        XCTAssertEqual(transports.value, 2)
        XCTAssertEqual(recorder.warnings.map(\.reason), ["session_closed_on_fault", "session_closed_on_fault"])
    }

    /// The probe reads a failed connect the same way as a session (the same stopped server gives the same error).
    func testProbeReportsATransportConnectTimeoutAsAConnectFailureWithoutRetrying() async throws {
        let transports = LockedCounter()
        do {
            _ = try await SMBProbe.probe(host: "server", makeTransport: {
                transports.increment()
                return FailingConnectTransport(failure: SMBTransportError.timedOut)
            })
            XCTFail("probe unexpectedly succeeded")
        } catch SMBTransportError.connectFailed(let failure) {
            XCTAssertEqual(failure.reason, .timedOut)
        }
        XCTAssertEqual(transports.value, 1)
    }

    func testProbeWithoutMakeTransportUsesTheSameDefaultTransportAsTheClient() async throws {
        let transports = LockedCounter()
        SMBTransportTestOverride.factory = {
            transports.increment()
            return FailingConnectTransport(failure: SMBTransportError.timedOut)
        }
        defer { SMBTransportTestOverride.factory = nil }
        do {
            _ = try await SMBProbe.probe(host: "server")
            XCTFail("probe unexpectedly succeeded")
        } catch SMBTransportError.connectFailed(let failure) {
            XCTAssertEqual(failure.reason, .timedOut)
        }
        XCTAssertEqual(transports.value, 1)
    }

    func testDescriptionNamesTheReasonAndTheFailedCalls() {
        let failure = SMBConnectFailure(
            reason: .refused,
            attempts: [
                SMBConnectFailure.Attempt(operation: "connect", code: 61),
                SMBConnectFailure.Attempt(operation: "poll (POLLNVAL)", code: nil)
            ],
            detail: "from the transport"
        )
        XCTAssertEqual(failure.description, "connect failed (refused): connect: 61, poll (POLLNVAL): from the transport")
        XCTAssertTrue(String(describing: SMBTransportError.connectFailed(failure)).contains("connect failed (refused)"))
    }
}

extension SMBTransportError {
    /// The reason of a `connectFailed`, nil for the other cases.
    var connectFailureReasonForTesting: SMBConnectFailure.Reason? {
        guard case let .connectFailed(failure) = self else { return nil }
        return failure.reason
    }
}

private final class TransportBox: @unchecked Sendable {
    weak var transport: POSIXSocketTransport?
}

/// Candidate addresses for `POSIXSocketSyscalls.getAddressInfo`, released through `freeAddressInfo`.
private final class FakeAddressList: @unchecked Sendable {
    private let count: Int
    private let lock = NSLock()
    private var freed = 0

    init(count: Int) {
        self.count = count
    }

    var freedCount: Int {
        lock.withLock { freed }
    }

    func install(into syscalls: inout POSIXSocketSyscalls) {
        let count = count
        syscalls.getAddressInfo = { _, _, _, result in
            var next: UnsafeMutablePointer<addrinfo>?
            for _ in 0..<count {
                let address = UnsafeMutablePointer<sockaddr_in>.allocate(capacity: 1)
                address.initialize(to: sockaddr_in())
                let node = UnsafeMutablePointer<addrinfo>.allocate(capacity: 1)
                node.initialize(to: addrinfo())
                node.pointee.ai_family = AF_INET
                node.pointee.ai_addrlen = socklen_t(MemoryLayout<sockaddr_in>.size)
                node.pointee.ai_addr = UnsafeMutableRawPointer(address).assumingMemoryBound(to: sockaddr.self)
                node.pointee.ai_next = next
                next = node
            }
            result.pointee = next
            return POSIXSocketCallResult(0)
        }
        syscalls.freeAddressInfo = { [self] list in
            var current = list
            while let node = current {
                current = node.pointee.ai_next
                node.pointee.ai_addr.map { UnsafeMutableRawPointer($0).deallocate() }
                node.deinitialize(count: 1)
                node.deallocate()
                lock.withLock { freed += 1 }
            }
        }
    }
}

/// Connects, then fails every send, so the session closes the wire on the send failure and reports it.
private final class SendFailingTransport: SMBTransport, @unchecked Sendable {
    private let base = ControlledReceiveTransport()

    func connect(host: String, port: UInt16) async throws {
        try await base.connect(host: host, port: port)
    }

    func send(_ bytes: [UInt8]) async throws {
        _ = bytes
        throw SMBTransportError.timedOut
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        try await base.receive(maxLength: maxLength)
    }

    func close() {
        base.close()
    }
}

private final class ConnectWarningRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SMBWarning] = []

    var warnings: [SMBWarning] {
        lock.withLock { storage }
    }

    func record(_ warning: SMBWarning) {
        lock.withLock { storage.append(warning) }
    }
}
