import XCTest
@testable import SMBee

#if os(Linux)
import Glibc
#else
import Darwin
#endif

final class POSIXSocketTransportConnectAndSendTests: SMBeeTestCase, SMBeeTestHelpers {
    func testPOSIXSocketTransportLoopbackRoundTrip() async throws {
        let server = try POSIXLoopbackServer(mode: .echoOnce)
        server.start()
        defer { server.close() }

        let transport = POSIXSocketTransport(timeout: .seconds(1))
        defer { transport.close() }

        try await awaitWithTimeout("connect POSIXSocketTransport") {
            try await transport.connect(host: "127.0.0.1", port: server.port)
        }
        try await awaitWithTimeout("send POSIXSocketTransport payload") {
            try await transport.send([0xde, 0xad, 0xbe, 0xef])
        }
        let received = try await awaitWithTimeout("receive POSIXSocketTransport payload") {
            try await transport.receive(maxLength: 4)
        }

        XCTAssertEqual(received, [0xde, 0xad, 0xbe, 0xef])
    }

    func testPOSIXConnectNilTimeoutCloseInterruptsLiveBlackholeConnect() async throws {
        let transport = POSIXSocketTransport()
        let connectTask = Task {
            try await transport.connect(host: "10.255.255.1", port: 445)
        }
        defer {
            connectTask.cancel()
            transport.close()
        }

        var earlyCompletion: Result<Void, Error>?
        do {
            try await awaitWithTimeout(seconds: 0.4, "live blackhole connect remains pending") {
                try await connectTask.value
            }
            earlyCompletion = .success(())
        } catch is SMBIssue102WaitTimeout {
            // Expected: the live connect is still parked in the OS after several heartbeats.
        } catch {
            earlyCompletion = .failure(error)
        }

        if let earlyCompletion {
            transport.close()
            switch earlyCompletion {
            case .success:
                throw XCTSkip("10.255.255.1:445 accepted the connection before close; no blackhole path")
            case .failure(let error):
                throw XCTSkip("10.255.255.1:445 failed before close (\(error)); no blackhole path")
            }
        }

        transport.close()
        do {
            try await awaitWithTimeout(seconds: 5, "live nil-timeout connect completion after close") {
                try await connectTask.value
            }
            XCTFail("live blackhole connect unexpectedly succeeded after close")
        } catch SMBTransportError.connectionClosed {
        }

        // A second operation must observe the terminal state; the connecting descriptor must
        // not have been promoted or left usable after its lease drained and was closed.
        do {
            try await transport.send([0])
            XCTFail("closed live transport remained usable after connect retirement")
        } catch SMBTransportError.connectionClosed {
        }
    }

    func testPOSIXConnectNilTimeoutCloseDrainsCandidateLeaseAfterPollReturns() async throws {
        let fake = POSIXConnectSyscallFake(
            pollSteps: [POSIXConnectFakePollStep(result: 0)],
            blockPoll: true
        )
        let transport = POSIXSocketTransport(
            timeout: nil,
            syscalls: fake.syscalls,
            shutdown: fake.shutdown,
            close: fake.close
        )
        let connectTask = Task { try await transport.connect(host: "127.0.0.1", port: 445) }
        defer {
            fake.unblockPoll()
            connectTask.cancel()
            transport.close()
        }

        try await awaitWithTimeout("fake poll start before close") {
            await fake.waitForPollStart()
        }
        transport.close()
        XCTAssertEqual(fake.events.events, [.pollStarted, .shutdown])
        XCTAssertEqual(fake.restoreCount, 0)
        XCTAssertEqual(fake.getSocketErrorCount, 0)

        fake.unblockPoll()
        do {
            try await awaitWithTimeout("connect completion after close") {
                try await connectTask.value
            }
            XCTFail("connect unexpectedly succeeded after close")
        } catch SMBTransportError.connectionClosed {
        }
        XCTAssertEqual(fake.events.events, [.pollStarted, .shutdown, .pollReturned, .close])
    }

    func testPOSIXConnectNilTimeoutCancellationDrainsCandidateLeaseAfterPollReturns() async throws {
        let fake = POSIXConnectSyscallFake(
            pollSteps: [POSIXConnectFakePollStep(result: 0)],
            blockPoll: true
        )
        let transport = POSIXSocketTransport(
            timeout: nil,
            syscalls: fake.syscalls,
            shutdown: fake.shutdown,
            close: fake.close
        )
        let connectTask = Task { try await transport.connect(host: "127.0.0.1", port: 445) }
        defer {
            fake.unblockPoll()
            connectTask.cancel()
            transport.close()
        }

        try await awaitWithTimeout("fake poll start before cancellation") {
            await fake.waitForPollStart()
        }
        connectTask.cancel()
        XCTAssertEqual(fake.events.events, [.pollStarted, .shutdown])
        fake.unblockPoll()

        do {
            try await awaitWithTimeout("connect completion after cancellation") {
                try await connectTask.value
            }
            XCTFail("connect unexpectedly succeeded after cancellation")
        } catch is CancellationError {
        }
        XCTAssertEqual(fake.events.events, [.pollStarted, .shutdown, .pollReturned, .close])
        XCTAssertEqual(fake.restoreCount, 0)
        XCTAssertEqual(fake.getSocketErrorCount, 0)
    }

    func testPOSIXConnectCloseDuringFlagRestorationDoesNotPromoteCandidate() async throws {
        let fake = POSIXConnectSyscallFake(blockRestore: true)
        let transport = POSIXSocketTransport(
            timeout: nil,
            syscalls: fake.syscalls,
            shutdown: fake.shutdown,
            close: fake.close
        )
        let connectTask = Task { try await transport.connect(host: "127.0.0.1", port: 445) }
        defer {
            fake.unblockRestore()
            connectTask.cancel()
            transport.close()
        }

        try await awaitWithTimeout("fake flag restoration start before close") {
            await fake.waitForRestoreStart()
        }
        transport.close()
        XCTAssertEqual(
            fake.events.events,
            [.pollStarted, .pollReturned, .restoreStarted, .shutdown]
        )
        fake.unblockRestore()

        do {
            try await awaitWithTimeout("connect completion after close during restoration") {
                try await connectTask.value
            }
            XCTFail("connect unexpectedly promoted a retired candidate")
        } catch SMBTransportError.connectionClosed {
        }
        XCTAssertEqual(
            fake.events.events,
            [.pollStarted, .pollReturned, .restoreStarted, .shutdown, .restoreReturned, .close]
        )
        do {
            try await awaitWithTimeout("send after retired connect candidate") {
                try await transport.send([1])
            }
            XCTFail("retired candidate remained usable")
        } catch SMBTransportError.connectionClosed {
        }
    }

    func testPOSIXConnectErrnoTransitionsUsePollWithoutReissuingConnect() async throws {
        let cases: [(name: String, result: POSIXSocketCallResult<Int32>, expectedPolls: Int)] = [
            ("success", POSIXSocketCallResult(0), 0),
            ("EINTR", POSIXSocketCallResult(-1, errno: EINTR), 1),
            ("EINPROGRESS", POSIXSocketCallResult(-1, errno: EINPROGRESS), 1),
            ("EALREADY", POSIXSocketCallResult(-1, errno: EALREADY), 1),
            ("EISCONN", POSIXSocketCallResult(-1, errno: EISCONN), 0)
        ]

        for testCase in cases {
            let fake = POSIXConnectSyscallFake(connectResults: [testCase.result])
            let transport = POSIXSocketTransport(
                timeout: nil,
                syscalls: fake.syscalls,
                shutdown: fake.shutdown,
                close: fake.close
            )
            try await transport.connect(host: "127.0.0.1", port: 445)
            XCTAssertEqual(fake.pollTimeouts.count, testCase.expectedPolls, testCase.name)
            XCTAssertEqual(fake.connectCount, 1, testCase.name)
            XCTAssertEqual(fake.restoreCount, 1, testCase.name)
            XCTAssertEqual(
                fake.socketOptionCalls.filter {
                    $0.level == Int32(IPPROTO_TCP) && $0.option == Int32(TCP_NODELAY)
                },
                [POSIXConnectFakeSocketOption(
                    level: Int32(IPPROTO_TCP),
                    option: Int32(TCP_NODELAY),
                    value: 1,
                    length: socklen_t(4)
                )],
                testCase.name
            )
            transport.close()
        }
    }

    // This test does not pin promotion order: observing it would require a test-only production seam for issue 099.
    func testPOSIXConnectSetsTCPNoDelayAfterConnectReady() async throws {
        let fake = POSIXConnectSyscallFake()
        let transport = POSIXSocketTransport(
            timeout: .seconds(1),
            syscalls: fake.syscalls,
            shutdown: fake.shutdown,
            close: fake.close
        )

        try await transport.connect(host: "127.0.0.1", port: 445)
        fake.syscallEvents.append(.connectReturned)

        let tcpNoDelay = POSIXConnectFakeSocketOption(
            level: Int32(IPPROTO_TCP),
            option: Int32(TCP_NODELAY),
            value: 1,
            length: socklen_t(4)
        )
        XCTAssertEqual(
            fake.socketOptionCalls.filter {
                $0.level == Int32(IPPROTO_TCP) && $0.option == Int32(TCP_NODELAY)
            },
            [tcpNoDelay]
        )

        let events = fake.syscallEvents.events
        let connectIndex = try XCTUnwrap(events.firstIndex { event in
            if case .connect = event { return true }
            return false
        })
        let connectReadyIndex = try XCTUnwrap(events.firstIndex(of: .connectReady))
        let tcpNoDelayIndex = try XCTUnwrap(events.firstIndex(of: .setSocketOption(tcpNoDelay)))
        let receiveTimeoutIndex = try XCTUnwrap(events.firstIndex { event in
            guard case .setSocketOption(let call) = event else { return false }
            return call.level == Int32(SOL_SOCKET) && call.option == Int32(SO_RCVTIMEO)
        })
        let sendTimeoutIndex = try XCTUnwrap(events.firstIndex { event in
            guard case .setSocketOption(let call) = event else { return false }
            return call.level == Int32(SOL_SOCKET) && call.option == Int32(SO_SNDTIMEO)
        })
        let connectReturnedIndex = try XCTUnwrap(events.firstIndex(of: .connectReturned))

        XCTAssertLessThan(connectIndex, tcpNoDelayIndex)
        XCTAssertLessThan(connectReadyIndex, tcpNoDelayIndex)
        XCTAssertLessThan(tcpNoDelayIndex, receiveTimeoutIndex)
        XCTAssertLessThan(receiveTimeoutIndex, sendTimeoutIndex)
        XCTAssertLessThan(sendTimeoutIndex, connectReturnedIndex)
        transport.close()
    }

    func testPOSIXConnectContinuesWhenTCPNoDelayFails() async throws {
        // EINVAL is what Darwin returns for a socket that is shut down or that the peer reset: not reported.
        let cases: [(name: String, errno: Int32, warns: Bool)] = [
            ("EINVAL", EINVAL, false),
            ("EAGAIN", EAGAIN, true),
            ("ENOPROTOOPT", ENOPROTOOPT, true)
        ]

        for testCase in cases {
            let fake = POSIXConnectSyscallFake(
                failingSocketOption: Int32(TCP_NODELAY),
                socketOptionFailureErrno: testCase.errno
            )
            let transport = POSIXSocketTransport(
                timeout: nil,
                syscalls: fake.syscalls,
                shutdown: fake.shutdown,
                close: fake.close
            )
            let recorder = WarningRecorder()
            transport.installWarningSink { recorder.record(SMBWarning(reason: $0.rawValue, message: $1)) }

            do {
                try await transport.connect(host: "127.0.0.1", port: 445)
            } catch {
                XCTFail("TCP_NODELAY failure with \(testCase.name) failed the connection: \(error)")
                continue
            }
            XCTAssertEqual(
                recorder.warnings,
                testCase.warns
                    ? [SMBWarning(reason: "socket_option_failed", message: "option=TCP_NODELAY errno=\(testCase.errno)")]
                    : [],
                testCase.name
            )
            XCTAssertEqual(fake.failedSocketOptionCount, 1, testCase.name)
            XCTAssertEqual(fake.connectCount, 1, testCase.name)
            XCTAssertEqual(fake.restoreCount, 1, testCase.name)
            XCTAssertEqual(
                fake.socketOptionCalls.filter {
                    $0.level == Int32(IPPROTO_TCP) && $0.option == Int32(TCP_NODELAY)
                },
                [POSIXConnectFakeSocketOption(
                    level: Int32(IPPROTO_TCP),
                    option: Int32(TCP_NODELAY),
                    value: 1,
                    length: socklen_t(4)
                )],
                testCase.name
            )
            transport.close()
        }
    }

    func testPOSIXConnectPollHeartbeatAndEINTRRetryUntilReady() async throws {
        let fake = POSIXConnectSyscallFake(
            pollSteps: [
                POSIXConnectFakePollStep(result: 0),
                POSIXConnectFakePollStep(result: -1, errno: EINTR),
                POSIXConnectFakePollStep(result: 1, revents: Int16(POLLERR | POLLHUP))
            ]
        )
        let transport = POSIXSocketTransport(
            timeout: nil,
            syscalls: fake.syscalls,
            shutdown: fake.shutdown,
            close: fake.close
        )

        try await transport.connect(host: "127.0.0.1", port: 445)

        XCTAssertEqual(fake.pollTimeouts, [100, 100, 100])
        XCTAssertEqual(fake.getSocketErrorCount, 1, "SO_ERROR must only follow positive poll readiness")
        XCTAssertEqual(fake.restoreCount, 1)
        transport.close()
    }

    func testPOSIXConnectAbsoluteDeadlineIsNotExtendedByPollEINTR() async throws {
        let fake = POSIXConnectSyscallFake(
            pollSteps: [
                POSIXConnectFakePollStep(
                    result: -1,
                    errno: EINTR,
                    clockAdvance: .milliseconds(60)
                ),
                POSIXConnectFakePollStep(result: 0, clockAdvance: .milliseconds(90))
            ]
        )
        let transport = POSIXSocketTransport(
            timeout: .milliseconds(150),
            syscalls: fake.syscalls,
            shutdown: fake.shutdown,
            close: fake.close
        )

        do {
            try await transport.connect(host: "127.0.0.1", port: 445)
            XCTFail("connect unexpectedly outlived its absolute deadline")
        } catch SMBTransportError.connectFailed(let failure) {
            // A connect timeout, not an operation deadline's `timedOut` (issue 191).
            XCTAssertEqual(failure.reason, .timedOut)
            XCTAssertEqual(failure.attempts, [SMBConnectFailure.Attempt(operation: "connect (timeout)", code: nil)])
        }
        XCTAssertEqual(fake.pollTimeouts, [100, 90])
        XCTAssertEqual(fake.getSocketErrorCount, 0)
        XCTAssertEqual(fake.restoreCount, 0)
    }

    func testPOSIXConnectRoundsPositivePollRemainderUpToOneMillisecond() async throws {
        let fake = POSIXConnectSyscallFake()
        let transport = POSIXSocketTransport(
            timeout: .nanoseconds(1),
            syscalls: fake.syscalls,
            shutdown: fake.shutdown,
            close: fake.close
        )

        try await transport.connect(host: "127.0.0.1", port: 445)

        XCTAssertEqual(fake.pollTimeouts, [1])
        transport.close()
    }

    /// SO_RCVTIMEO and SO_SNDTIMEO of (0, 0) mean "no limit", so a timeout below 1µs (zero and negative too) has to become
    /// the smallest limit the socket can hold instead of none (issue 142). A connect that completes at once reaches the
    /// socket options with any of these.
    func testPOSIXSocketTimeoutBelowOneMicrosecondBecomesTheSmallestLimitInsteadOfNone() async throws {
        let cases: [(timeout: Duration, expected: POSIXConnectFakeTimeval)] = [
            (.zero, POSIXConnectFakeTimeval(seconds: 0, microseconds: 1)),
            (.nanoseconds(1), POSIXConnectFakeTimeval(seconds: 0, microseconds: 1)),
            (.nanoseconds(999), POSIXConnectFakeTimeval(seconds: 0, microseconds: 1)),
            (.nanoseconds(-500), POSIXConnectFakeTimeval(seconds: 0, microseconds: 1)),
            (.seconds(-1), POSIXConnectFakeTimeval(seconds: 0, microseconds: 1)),
            (.microseconds(1), POSIXConnectFakeTimeval(seconds: 0, microseconds: 1)),
            (.nanoseconds(1_500), POSIXConnectFakeTimeval(seconds: 0, microseconds: 2)),
            (.milliseconds(1_500), POSIXConnectFakeTimeval(seconds: 1, microseconds: 500_000)),
            (.seconds(2) - .nanoseconds(1), POSIXConnectFakeTimeval(seconds: 2, microseconds: 0)),
            (.seconds(7 * 24 * 60 * 60 + 1), POSIXConnectFakeTimeval(seconds: 7 * 24 * 60 * 60 + 1, microseconds: 0))
        ]
        for testCase in cases {
            let fake = POSIXConnectSyscallFake(connectResults: [POSIXSocketCallResult(0)])
            let transport = POSIXSocketTransport(
                timeout: testCase.timeout,
                syscalls: fake.syscalls,
                shutdown: fake.shutdown,
                close: fake.close
            )
            try await transport.connect(host: "127.0.0.1", port: 445)
            let timeouts = fake.socketOptionCalls.filter {
                $0.level == Int32(SOL_SOCKET) && ($0.option == Int32(SO_RCVTIMEO) || $0.option == Int32(SO_SNDTIMEO))
            }
            XCTAssertEqual(timeouts.map(\.timeval), [testCase.expected, testCase.expected], "\(testCase.timeout)")
            transport.close()
        }
    }

    func testPOSIXConnectSocketErrorTable() async throws {
        let cases: [(name: String, socketError: Int32, reason: SMBConnectFailure.Reason?)] = [
            ("success", 0, nil),
            ("ECONNREFUSED", ECONNREFUSED, .refused),
            ("ETIMEDOUT", ETIMEDOUT, .timedOut),
            ("EHOSTUNREACH", EHOSTUNREACH, .unreachable),
            ("ENETUNREACH", ENETUNREACH, .unreachable),
            ("EACCES", EACCES, .notPermitted),
            ("EADDRNOTAVAIL", EADDRNOTAVAIL, .localResources),
            ("EIO", EIO, .other)
        ]

        for testCase in cases {
            let fake = POSIXConnectSyscallFake(
                socketErrors: [POSIXSocketCallResult(testCase.socketError)]
            )
            let transport = POSIXSocketTransport(
                timeout: nil,
                syscalls: fake.syscalls,
                shutdown: fake.shutdown,
                close: fake.close
            )
            do {
                try await transport.connect(host: "127.0.0.1", port: 445)
                XCTAssertNil(testCase.reason, testCase.name)
                transport.close()
            } catch SMBTransportError.connectFailed(let failure) {
                XCTAssertEqual(failure.reason, testCase.reason, testCase.name)
                XCTAssertEqual(
                    failure.attempts,
                    [SMBConnectFailure.Attempt(operation: "connect", code: testCase.socketError)],
                    testCase.name
                )
            }
            XCTAssertEqual(fake.getSocketErrorCount, 1, testCase.name)
            XCTAssertEqual(fake.events.events.filter { $0 == .close }.count, 1, testCase.name)
        }
    }

    func testPOSIXConnectPollNVALIsNeverTreatedAsSuccess() async throws {
        let fake = POSIXConnectSyscallFake(
            pollSteps: [
                POSIXConnectFakePollStep(result: 1, revents: Int16(POLLOUT | POLLNVAL))
            ]
        )
        let transport = POSIXSocketTransport(
            timeout: nil,
            syscalls: fake.syscalls,
            shutdown: fake.shutdown,
            close: fake.close
        )

        do {
            try await transport.connect(host: "127.0.0.1", port: 445)
            XCTFail("POLLNVAL unexpectedly completed connect")
        } catch SMBTransportError.connectFailed(let failure) {
            XCTAssertEqual(failure.reason, .other)
            XCTAssertEqual(failure.attempts, [SMBConnectFailure.Attempt(operation: "poll (POLLNVAL)", code: nil)])
        }
        XCTAssertEqual(fake.getSocketErrorCount, 0)
        XCTAssertEqual(fake.restoreCount, 0)
    }

    func testPOSIXConnectPollEAGAINIsLocalResourcesNotTimeout() async throws {
        let fake = POSIXConnectSyscallFake(
            pollSteps: [POSIXConnectFakePollStep(result: -1, errno: EAGAIN)]
        )
        let transport = POSIXSocketTransport(
            timeout: .seconds(1),
            syscalls: fake.syscalls,
            shutdown: fake.shutdown,
            close: fake.close
        )

        do {
            try await transport.connect(host: "127.0.0.1", port: 445)
            XCTFail("poll EAGAIN unexpectedly completed connect")
        } catch SMBTransportError.connectFailed(let failure) {
            // Darwin's poll(2) EAGAIN is a resource shortage; read as a timeout it would stop the connect early.
            XCTAssertEqual(failure.reason, .localResources)
            XCTAssertEqual(failure.attempts, [SMBConnectFailure.Attempt(operation: "poll", code: EAGAIN)])
        }
    }

    func testPOSIXConnectFlagRestorationFailureRetiresCandidate() async throws {
        let fake = POSIXConnectSyscallFake(
            restoreResult: POSIXSocketCallResult(-1, errno: EIO)
        )
        let transport = POSIXSocketTransport(
            timeout: nil,
            syscalls: fake.syscalls,
            shutdown: fake.shutdown,
            close: fake.close
        )

        do {
            try await transport.connect(host: "127.0.0.1", port: 445)
            XCTFail("connect unexpectedly promoted after restoration failure")
        } catch SMBTransportError.connectFailed(let failure) {
            XCTAssertEqual(failure.reason, .other)
            XCTAssertEqual(failure.attempts, [SMBConnectFailure.Attempt(operation: "fcntl(F_SETFL restore)", code: EIO)])
        }
        XCTAssertEqual(fake.restoreCount, 1)
        XCTAssertEqual(fake.events.events.suffix(3), [.restoreStarted, .restoreReturned, .close])
    }

    func testPOSIXSocketTransportSendBeforeConnectDoesNotPoisonTransport() async throws {
        let server = try POSIXLoopbackServer(mode: .echoOnce)
        server.start()
        defer { server.close() }

        let transport = POSIXSocketTransport(timeout: .seconds(1))
        defer { transport.close() }

        do {
            try await transport.send([0x01])
            XCTFail("send before connect unexpectedly succeeded")
        } catch SMBTransportError.connectionClosed {
        }

        try await awaitWithTimeout("connect after pre-connect send") {
            try await transport.connect(host: "127.0.0.1", port: server.port)
        }
        try await awaitWithTimeout("send after pre-connect failure") {
            try await transport.send([0x01])
        }
        let received = try await awaitWithTimeout("receive after pre-connect failure") {
            try await transport.receive(maxLength: 1)
        }
        XCTAssertEqual(received, [0x01])
    }

    func testPOSIXSocketTransportRetriesInterruptedWriter() async throws {
        let writer = EINTRPOSIXWriter()
        let lifecycle = POSIXLifecycleRecorder()
        let transport = POSIXSocketTransport(
            writer: writer.write,
            shutdown: lifecycle.shutdown,
            close: lifecycle.close
        )

        try await awaitWithTimeout("retry interrupted POSIX send") {
            try await transport.send([1, 2, 3])
        }

        XCTAssertEqual(writer.callCount, 2)
        XCTAssertEqual(lifecycle.shutdownCount, 0)
        XCTAssertEqual(lifecycle.closeCount, 0)
    }

    func testPOSIXSocketTransportSendInterruptedUntilItsTimeoutHasPassedReportsTimedOut() async throws {
        let clock = POSIXInterruptionClock()
        let writes = LockedCounter()
        let transport = POSIXSocketTransport(
            timeout: .seconds(1),
            syscalls: clock.syscalls,
            writer: { _, _, _ in
                writes.increment()
                clock.advance(by: .milliseconds(500))
                return POSIXSocketCallResult(-1, errno: EINTR)
            }
        )

        do {
            try await awaitWithTimeout("send interrupted past its timeout") {
                try await transport.send([1, 2, 3])
            }
            XCTFail("a send interrupted past its timeout succeeded")
        } catch SMBTransportError.timedOut {
        } catch {
            XCTFail("a send interrupted past its timeout failed with \(error)")
        }
        XCTAssertEqual(writes.value, 2, "writes again at 0.5s, stops at 1s")
        do {
            try await transport.send([4])
            XCTFail("a send after a timed-out send was accepted")
        } catch SMBTransportError.connectionClosed {
        }
    }

    func testPOSIXSocketTransportConcurrentSendsDoNotInterleave() async throws {
        let writer = InterleavingPOSIXWriter()
        let transport = POSIXSocketTransport(writer: writer.write, sendEnqueued: writer.markEnqueued)

        let first = Task { try await transport.send([[1, 2, 3], [4, 5, 6]]) }
        try await awaitWithTimeout("first POSIX writer rest") { await writer.waitForARest() }
        XCTAssertTrue(writer.isARestBlocked)

        let second = Task { try await transport.send([9, 9]) }
        try await awaitWithTimeout("both POSIX sends enqueued") { await writer.waitForEnqueues(2) }
        XCTAssertTrue(writer.didEnqueueBothSends)
        writer.releaseA()

        try await awaitWithTimeout("first POSIX concurrent send") { try await first.value }
        try await awaitWithTimeout("second POSIX concurrent send") { try await second.value }

        let firstThenSecond: [UInt8] = [1, 2, 3, 4, 5, 6, 9, 9]
        let secondThenFirst: [UInt8] = [9, 9, 1, 2, 3, 4, 5, 6]
        XCTAssertTrue(
            writer.outbound == firstThenSecond || writer.outbound == secondThenFirst,
            "concurrent sends interleaved: \(writer.outbound)"
        )
    }

    func testPOSIXSocketTransportQueuedSendCancellationIsIsolated() async throws {
        let writer = BlockingPOSIXWriter()
        let enqueueRecorder = POSIXSendEnqueueRecorder()
        let lifecycle = POSIXLifecycleRecorder()
        let transport = POSIXSocketTransport(
            writer: writer.write,
            shutdown: lifecycle.shutdown,
            close: lifecycle.close,
            sendEnqueued: enqueueRecorder.mark
        )

        let first = Task { try await transport.send([1, 2, 3]) }
        try await awaitWithTimeout("first POSIX writer start") { await writer.waitForStart() }
        XCTAssertTrue(writer.isStarted)

        let second = Task { try await transport.send([4, 5, 6]) }
        try await awaitWithTimeout("both POSIX sends enqueued") { await enqueueRecorder.waitForCount(2) }
        XCTAssertEqual(enqueueRecorder.count, 2)
        second.cancel()

        do {
            try await awaitWithTimeout("queued POSIX send cancellation") { try await second.value }
            XCTFail("queued send unexpectedly succeeded after cancellation")
        } catch is CancellationError {
        }
        XCTAssertEqual(writer.callCount, 1, "queued cancellation must not reach the writer")
        XCTAssertEqual(lifecycle.shutdownCount, 0)
        XCTAssertEqual(lifecycle.closeCount, 0)

        writer.release()
        try await awaitWithTimeout("active POSIX send after queued cancellation") { try await first.value }
        try await awaitWithTimeout("send after isolated queued cancellation") {
            try await transport.send([7, 8])
        }
        XCTAssertEqual(lifecycle.shutdownCount, 0)
        XCTAssertEqual(lifecycle.closeCount, 0)
    }

    func testPOSIXSocketTransportActiveSendCancellationPoisonsConnection() async throws {
        let writer = BlockingPOSIXWriter()
        let lifecycle = POSIXLifecycleRecorder()
        let transport = POSIXSocketTransport(
            writer: writer.write,
            shutdown: lifecycle.shutdown,
            close: lifecycle.close
        )

        let sendTask = Task { try await transport.send([1, 2, 3]) }
        try await awaitWithTimeout("active POSIX writer start") { await writer.waitForStart() }
        XCTAssertTrue(writer.isStarted)
        XCTAssertEqual(writer.outbound, [1], "the cancellation must exercise a partial write")
        let writerDescriptor = try XCTUnwrap(writer.descriptors.first)
        XCTAssertEqual(writer.descriptors, [writerDescriptor])

        sendTask.cancel()
        try await awaitWithTimeout("active POSIX send shutdown") { await lifecycle.waitForShutdown() }
        XCTAssertEqual(lifecycle.shutdownCount, 1)
        XCTAssertEqual(lifecycle.closeCount, 0, "physical close must wait for the writer lease")
        XCTAssertEqual(
            lifecycle.events,
            [POSIXLifecycleEvent(operation: .shutdown, descriptor: writerDescriptor)]
        )
        writer.release()

        do {
            try await awaitWithTimeout("active POSIX send cancellation") { try await sendTask.value }
            XCTFail("active send unexpectedly succeeded after cancellation")
        } catch is CancellationError {
        }
        try await awaitWithTimeout("active POSIX send lease drain") { await lifecycle.waitForClose() }
        XCTAssertEqual(lifecycle.shutdownCount, 1)
        XCTAssertEqual(lifecycle.closeCount, 1)
        XCTAssertEqual(
            lifecycle.events,
            [
                POSIXLifecycleEvent(operation: .shutdown, descriptor: writerDescriptor),
                POSIXLifecycleEvent(operation: .close, descriptor: writerDescriptor)
            ]
        )
        do {
            try await transport.send([9])
            XCTFail("send after poison unexpectedly succeeded")
        } catch SMBTransportError.connectionClosed {
        }
        do {
            _ = try await transport.receive(maxLength: 1)
            XCTFail("receive after poison unexpectedly succeeded")
        } catch SMBTransportError.connectionClosed {
        }
        transport.close()
        transport.close()
        XCTAssertEqual(lifecycle.shutdownCount, 1)
        XCTAssertEqual(lifecycle.closeCount, 1)
    }

    func testPOSIXSocketTransportCloseDuringActiveSendDefersCloseAndStopsNextWrite() async throws {
        let writer = BlockingPOSIXWriter()
        let lifecycle = POSIXLifecycleRecorder()
        let transport = POSIXSocketTransport(
            writer: writer.write,
            shutdown: lifecycle.shutdown,
            close: lifecycle.close
        )

        let sendTask = Task { try await transport.send([1, 2, 3]) }
        try await awaitWithTimeout("active POSIX writer before close") { await writer.waitForStart() }
        XCTAssertEqual(writer.outbound, [1])
        let writerDescriptor = try XCTUnwrap(writer.descriptors.first)
        XCTAssertEqual(writer.descriptors, [writerDescriptor])

        transport.close()
        XCTAssertEqual(lifecycle.shutdownCount, 1)
        XCTAssertEqual(lifecycle.closeCount, 0, "physical close must wait for the writer lease")
        XCTAssertEqual(
            lifecycle.events,
            [POSIXLifecycleEvent(operation: .shutdown, descriptor: writerDescriptor)]
        )
        writer.release()

        do {
            try await awaitWithTimeout("active POSIX send after close") { try await sendTask.value }
            XCTFail("active send unexpectedly succeeded after close")
        } catch SMBTransportError.connectionClosed {
        }
        try await awaitWithTimeout("active POSIX close lease drain") { await lifecycle.waitForClose() }
        XCTAssertEqual(writer.callCount, 1, "retired descriptors must be rechecked before the next write")
        XCTAssertEqual(lifecycle.shutdownCount, 1)
        XCTAssertEqual(lifecycle.closeCount, 1)
        XCTAssertEqual(
            lifecycle.events,
            [
                POSIXLifecycleEvent(operation: .shutdown, descriptor: writerDescriptor),
                POSIXLifecycleEvent(operation: .close, descriptor: writerDescriptor)
            ]
        )

        transport.close()
        XCTAssertEqual(lifecycle.shutdownCount, 1)
        XCTAssertEqual(lifecycle.closeCount, 1)
    }

    func testPOSIXSocketTransportPartialWriteErrorPoisonsConnection() async throws {
        let writer = FailingPOSIXWriter()
        let lifecycle = POSIXLifecycleRecorder()
        let transport = POSIXSocketTransport(
            writer: writer.write,
            shutdown: lifecycle.shutdown,
            close: lifecycle.close
        )

        do {
            try await transport.send([1, 2, 3])
            XCTFail("send unexpectedly succeeded after injected writer error")
        } catch SMBTransportError.socketFailure("injected send failure") {
        }
        XCTAssertEqual(writer.callCount, 2)
        XCTAssertEqual(lifecycle.shutdownCount, 1)
        XCTAssertEqual(lifecycle.closeCount, 1)

        do {
            try await transport.send([4])
            XCTFail("send after writer error unexpectedly succeeded")
        } catch SMBTransportError.connectionClosed {
        }
    }

    func testPOSIXSocketTransportSegmentedSendsDoNotInterleave() async throws {
        let writer = InterleavingPOSIXWriter()
        let transport = POSIXSocketTransport(writer: writer.write, sendEnqueued: writer.markEnqueued)

        let first = Task { try await transport.send([[1, 2, 3]]) }
        try await awaitWithTimeout("segmented POSIX writer rest") { await writer.waitForARest() }
        XCTAssertTrue(writer.isARestBlocked)
        let second = Task { try await transport.send([[9, 9]]) }
        try await awaitWithTimeout("both segmented POSIX sends enqueued") { await writer.waitForEnqueues(2) }
        XCTAssertTrue(writer.didEnqueueBothSends)
        writer.releaseA()

        try await awaitWithTimeout("first segmented POSIX send") { try await first.value }
        try await awaitWithTimeout("second segmented POSIX send") { try await second.value }
        let firstThenSecond: [UInt8] = [1, 2, 3, 9, 9]
        let secondThenFirst: [UInt8] = [9, 9, 1, 2, 3]
        XCTAssertTrue(writer.outbound == firstThenSecond || writer.outbound == secondThenFirst)
    }

    func testPOSIXSocketTransportReceiveCancellationClosesSocket() async throws {
        let server = try POSIXLoopbackServer(mode: .acceptAndHold)
        server.start()
        defer { server.close() }

        let probe = LivePOSIXSyscallProbe()
        let transport = POSIXSocketTransport(
            timeout: nil,
            syscalls: .live,
            writer: probe.write,
            reader: probe.read,
            shutdown: probe.shutdown,
            close: probe.close
        )
        defer { transport.close() }
        try await awaitWithTimeout("connect POSIXSocketTransport to silent server") {
            try await transport.connect(host: "127.0.0.1", port: server.port)
        }

        let receiveTask = Task {
            try await transport.receive(maxLength: 1)
        }
        try await waitUntilBlockedInLiveSyscall(probe, "live recv blocked on a silent peer")
        receiveTask.cancel()

        do {
            _ = try await awaitWithTimeout(seconds: 2, "cancel POSIXSocketTransport receive") {
                try await receiveTask.value
            }
            XCTFail("receive unexpectedly succeeded after cancellation")
        } catch is CancellationError {
        }
        XCTAssertEqual(probe.insideAtShutdown, [true], "the cancellation shuts the socket down to wake the recv")
        XCTAssertEqual(probe.insideAtClose, [false], "the socket is closed once the recv has returned")
    }

    func testPOSIXSocketTransportActiveReceiveCancellationDefersCloseUntilReaderReturns() async throws {
        let reader = BlockingPOSIXReader()
        let lifecycle = POSIXLifecycleRecorder()
        let transport = POSIXSocketTransport(
            writer: { _, bytes, offset in POSIXSocketCallResult(bytes.count - offset) },
            reader: reader.read,
            shutdown: lifecycle.shutdown,
            close: lifecycle.close
        )

        let receiveTask = Task { try await transport.receive(maxLength: 1) }
        try await awaitWithTimeout("active POSIX reader start") { await reader.waitForStart() }
        XCTAssertEqual(reader.callCount, 1)
        let readerDescriptor = try XCTUnwrap(reader.descriptors.first)
        XCTAssertEqual(reader.descriptors, [readerDescriptor])

        receiveTask.cancel()
        try await awaitWithTimeout("active POSIX receive shutdown") { await lifecycle.waitForShutdown() }
        XCTAssertEqual(lifecycle.shutdownCount, 1)
        XCTAssertEqual(lifecycle.closeCount, 0, "physical close must wait for the reader lease")
        XCTAssertEqual(
            lifecycle.events,
            [POSIXLifecycleEvent(operation: .shutdown, descriptor: readerDescriptor)]
        )
        reader.release()

        do {
            _ = try await awaitWithTimeout("active POSIX receive cancellation") {
                try await receiveTask.value
            }
            XCTFail("active receive unexpectedly succeeded after cancellation")
        } catch is CancellationError {
        }
        try await awaitWithTimeout("active POSIX receive lease drain") { await lifecycle.waitForClose() }
        XCTAssertEqual(lifecycle.shutdownCount, 1)
        XCTAssertEqual(lifecycle.closeCount, 1)
        XCTAssertEqual(
            lifecycle.events,
            [
                POSIXLifecycleEvent(operation: .shutdown, descriptor: readerDescriptor),
                POSIXLifecycleEvent(operation: .close, descriptor: readerDescriptor)
            ]
        )

        transport.close()
        transport.close()
        XCTAssertEqual(lifecycle.shutdownCount, 1)
        XCTAssertEqual(lifecycle.closeCount, 1)
    }

    /// A send that is really blocked in the kernel (the peer never reads and the payload is far
    /// larger than the loopback socket buffers) must be woken by `close()`'s shutdown, and the
    /// physical close must wait until it has returned. Unlike the fake-writer tests above, this
    /// measures the OS contract the lease design relies on (issues/073: "shutdown wakes blocked
    /// send/recv"), on whichever platform runs it.
    func testPOSIXSocketTransportCloseWakesLiveKernelBlockedSend() async throws {
        let server = try POSIXLoopbackServer(mode: .acceptAndHold)
        server.start()
        defer { server.close() }
        let probe = LivePOSIXSyscallProbe()
        let transport = POSIXSocketTransport(
            timeout: nil,
            syscalls: .live,
            writer: probe.write,
            reader: probe.read,
            shutdown: probe.shutdown,
            close: probe.close
        )
        defer { transport.close() }
        try await awaitWithTimeout("connect POSIXSocketTransport to non-reading server") {
            try await transport.connect(host: "127.0.0.1", port: server.port)
        }

        let payload = [UInt8](repeating: 0x5A, count: 32 * 1024 * 1024)
        let sendTask = Task { try await transport.send(payload) }
        try await waitUntilBlockedInLiveSyscall(probe, "live send blocked on a full socket buffer")
        transport.close()

        do {
            try await awaitWithTimeout(seconds: 5, "kernel-blocked live send woken by close") {
                try await sendTask.value
            }
            XCTFail("send of a payload the peer never reads unexpectedly succeeded")
        } catch SMBTransportError.connectionClosed {
        }
        XCTAssertEqual(probe.insideAtShutdown, [true], "shutdown must reach the send blocked in the kernel")
        XCTAssertEqual(probe.insideAtClose, [false], "physical close must wait for the blocked send to return")
    }

    /// The receive counterpart: a recv blocked on a silent peer is woken by `close()`'s shutdown
    /// and only then physically closed (issues/073).
    func testPOSIXSocketTransportCloseWakesLiveKernelBlockedReceive() async throws {
        let server = try POSIXLoopbackServer(mode: .acceptAndHold)
        server.start()
        defer { server.close() }
        let probe = LivePOSIXSyscallProbe()
        let transport = POSIXSocketTransport(
            timeout: nil,
            syscalls: .live,
            writer: probe.write,
            reader: probe.read,
            shutdown: probe.shutdown,
            close: probe.close
        )
        defer { transport.close() }
        try await awaitWithTimeout("connect POSIXSocketTransport to silent server") {
            try await transport.connect(host: "127.0.0.1", port: server.port)
        }

        let receiveTask = Task { try await transport.receive(maxLength: 1) }
        try await waitUntilBlockedInLiveSyscall(probe, "live recv blocked on a silent peer")
        transport.close()

        do {
            _ = try await awaitWithTimeout(seconds: 5, "kernel-blocked live recv woken by close") {
                try await receiveTask.value
            }
            XCTFail("receive from a silent peer unexpectedly succeeded")
        } catch SMBTransportError.connectionClosed {
        }
        XCTAssertEqual(probe.insideAtShutdown, [true], "shutdown must reach the recv blocked in the kernel")
        XCTAssertEqual(probe.insideAtClose, [false], "physical close must wait for the blocked recv to return")
    }

    /// Waits until the probe has been inside the same syscall for 10 consecutive 20 ms polls.
    /// A send that is still filling the socket buffer returns quickly and re-enters, which
    /// resets the count; only a call that stays in the kernel gets through.
    private func waitUntilBlockedInLiveSyscall(
        _ probe: LivePOSIXSyscallProbe,
        _ label: String
    ) async throws {
        var lastEntered = -1
        var stablePolls = 0
        for _ in 0..<500 {
            let snapshot = probe.snapshot
            if snapshot.inside, snapshot.entered == lastEntered {
                stablePolls += 1
                if stablePolls >= 10 { return }
            } else {
                stablePolls = 0
            }
            lastEntered = snapshot.entered
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw SMBIssue102WaitTimeout(label: label)
    }

    func testPOSIXSocketTransportReceiveTimeout() async throws {
        let server = try POSIXLoopbackServer(mode: .acceptAndHold)
        server.start()
        defer { server.close() }

        let transport = POSIXSocketTransport(timeout: .milliseconds(100))
        defer { transport.close() }
        try await awaitWithTimeout("connect POSIXSocketTransport to timeout server") {
            try await transport.connect(host: "127.0.0.1", port: server.port)
        }

        do {
            _ = try await awaitWithTimeout(seconds: 2, "timeout POSIXSocketTransport receive") {
                try await transport.receive(maxLength: 1)
            }
            XCTFail("receive unexpectedly succeeded without server response")
        } catch SMBTransportError.timedOut {
        }
    }
}
