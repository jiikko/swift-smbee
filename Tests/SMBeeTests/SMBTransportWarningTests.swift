import XCTest
@testable import SMBee

#if canImport(Glibc)
import Glibc
#endif

final class SMBTransportWarningTests: SMBeeTestCase {
    func testADescriptorClosedElsewhereWarnsOnceForItsShutdownAndClose() async {
        let lifecycle = POSIXLifecycleRecorder(shutdownErrno: EBADF, closeErrno: EBADF)
        let transport = openTransport(lifecycle)
        let recorder = WarningRecorder()
        transport.installWarningSink { recorder.record(SMBWarning(reason: $0.rawValue, message: $1)) }

        transport.close()
        await lifecycle.waitForClose()

        XCTAssertEqual(lifecycle.events.map(\.operation), [.shutdown, .close])
        XCTAssertEqual(recorder.warnings, [SMBWarning(reason: "socket_close_failed", message: "call=shutdown errno=\(EBADF)")])
    }

    /// A peer that has gone makes shutdown and close fail; the operation's own error already says so.
    func testShutdownAndCloseFailuresThatAPeerCausesWarnNothing() async {
        let cases: [(name: String, shutdownErrno: Int32, closeErrno: Int32)] = [
            ("ECONNRESET", ECONNRESET, ECONNRESET),
            ("ENOTCONN", ENOTCONN, 0),
            ("EINVAL", EINVAL, EINTR),
            ("ENOTSOCK from close", 0, ENOTSOCK)
        ]
        for testCase in cases {
            let lifecycle = POSIXLifecycleRecorder(shutdownErrno: testCase.shutdownErrno, closeErrno: testCase.closeErrno)
            let transport = openTransport(lifecycle)
            let recorder = WarningRecorder()
            transport.installWarningSink { recorder.record(SMBWarning(reason: $0.rawValue, message: $1)) }

            transport.close()
            await lifecycle.waitForClose()

            XCTAssertEqual(recorder.warnings, [], testCase.name)
        }
    }

    /// `ENOTSOCK` from `shutdown`: the descriptor now names something that is not a socket, reused after a close elsewhere.
    func testAShutdownOfADescriptorReusedForAnotherFileWarnsOnce() async {
        let lifecycle = POSIXLifecycleRecorder(shutdownErrno: ENOTSOCK)
        let transport = openTransport(lifecycle)
        let recorder = WarningRecorder()
        transport.installWarningSink { recorder.record(SMBWarning(reason: $0.rawValue, message: $1)) }

        transport.close()
        await lifecycle.waitForClose()

        XCTAssertEqual(recorder.warnings, [SMBWarning(reason: "socket_close_failed", message: "call=shutdown errno=\(ENOTSOCK)")])
    }

    func testTheLiveShutdownAndCloseReturnTheirErrno() {
        var descriptors: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&descriptors), 0)

        XCTAssertEqual(POSIXSocketTransport.liveShutdown(descriptors[0]), ENOTSOCK)
        XCTAssertEqual(POSIXSocketTransport.liveClose(descriptors[0]), 0)
        XCTAssertEqual(POSIXSocketTransport.liveClose(descriptors[1]), 0)
        XCTAssertEqual(POSIXSocketTransport.liveClose(-1), EBADF)
    }

    /// The handler may call back into the transport; it runs with no transport lock held.
    func testAHandlerThatCallsBackIntoTheTransportDoesNotDeadlock() {
        let lifecycle = POSIXLifecycleRecorder(shutdownErrno: EBADF)
        let transport = openTransport(lifecycle)
        let handlerReturned = DispatchSemaphore(value: 0)
        transport.installWarningSink { _, _ in
            transport.installWarningSink { _, _ in }
            transport.close()
            handlerReturned.signal()
        }

        DispatchQueue.global().async { transport.close() }

        XCTAssertEqual(handlerReturned.wait(timeout: .now() + 10), .success, "the handler ran while the transport held its lock")
    }

    func testACloseOfADescriptorClosedElsewhereWarnsWhenItsShutdownSucceeded() async {
        let lifecycle = POSIXLifecycleRecorder(closeErrno: EBADF)
        let transport = openTransport(lifecycle)
        let recorder = WarningRecorder()
        transport.installWarningSink { recorder.record(SMBWarning(reason: $0.rawValue, message: $1)) }

        transport.close()
        await lifecycle.waitForClose()

        XCTAssertEqual(recorder.warnings, [SMBWarning(reason: "socket_close_failed", message: "call=close errno=\(EBADF)")])
    }

    func testTheSessionReportsItsTransportsWarningsAndTheFirstSessionKeepsThem() async {
        let lifecycle = POSIXLifecycleRecorder(shutdownErrno: EBADF)
        let transport = openTransport(lifecycle)
        let first = WarningRecorder()
        let second = WarningRecorder()
        let firstSession = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: transport,
            warningHandler: first.record
        )
        let secondSession = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: transport,
            warningHandler: second.record
        )

        transport.close()
        await lifecycle.waitForClose()

        XCTAssertEqual(first.warnings.map(\.reason), ["socket_close_failed"])
        let message = first.warnings.first?.message ?? ""
        XCTAssertTrue(message.hasPrefix("socket_close_failed session="), message)
        XCTAssertTrue(message.hasSuffix(" call=shutdown errno=\(EBADF)"), message)
        XCTAssertEqual(second.warnings, [])
        withExtendedLifetime((firstSession, secondSession)) {}
    }

    /// A session that is let go without `close()` closes its transport in `deinit`; that close still reports.
    func testTheCloseOfASessionThatIsGoneStillReportsToItsHandler() async {
        let lifecycle = POSIXLifecycleRecorder(shutdownErrno: EBADF)
        let transport = openTransport(lifecycle)
        let recorder = WarningRecorder()
        var session: SMBSession? = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: transport,
            warningHandler: recorder.record
        )
        XCTAssertNotNil(session)

        session = nil
        // Bounded: a session whose deinit no longer closes the transport would otherwise hang the suite.
        let deadline = ContinuousClock.now + .seconds(10)
        while lifecycle.closeCount == 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(lifecycle.closeCount, 1, "the session's deinit closed its transport")
        XCTAssertEqual(recorder.warnings.map(\.reason), ["socket_close_failed"])
    }

    private func openTransport(_ lifecycle: POSIXLifecycleRecorder) -> POSIXSocketTransport {
        POSIXSocketTransport(
            writer: { _, bytes, offset in POSIXSocketCallResult(bytes.count - offset) },
            shutdown: lifecycle.shutdown,
            close: lifecycle.close
        )
    }
}
