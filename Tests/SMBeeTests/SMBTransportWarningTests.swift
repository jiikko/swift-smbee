import XCTest
@testable import SMBee

#if os(Linux)
import Glibc
#else
import Darwin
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
        XCTAssertTrue(
            first.warnings.first?.message.hasPrefix("socket_close_failed session=") == true,
            "\(first.warnings)"
        )
        XCTAssertEqual(second.warnings, [])
        withExtendedLifetime((firstSession, secondSession)) {}
    }

    private func openTransport(_ lifecycle: POSIXLifecycleRecorder) -> POSIXSocketTransport {
        POSIXSocketTransport(
            writer: { _, bytes, offset in bytes.count - offset },
            shutdown: lifecycle.shutdown,
            close: lifecycle.close
        )
    }
}
