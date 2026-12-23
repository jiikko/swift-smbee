import Foundation
import XCTest
@testable import SMBee

final class SMBSessionDiagnosticsTests: SMBeeTestCase {
    func testAWarningGoesToTheHandlerAndToBothLogs() {
        let reports = Reports(perfLog: capturePerfLog())

        reports.diagnostics.warn(.keepaliveFailed, "attempt=2", error: SMBTransportError.timedOut)

        let message = "keepalive_failed session=\(reports.diagnostics.sessionId) attempt=2 error=SMBee.SMBTransportError: timedOut"
        XCTAssertEqual(reports.recorder.warnings, [SMBWarning(reason: "keepalive_failed", message: message)])
        XCTAssertEqual(reports.debugLog.messages, ["[warn] \(message)"])
        XCTAssertEqual(reports.perfLines, ["[warn] \(message)"])
    }

    func testAWarningWithoutADetailOrAnErrorNamesOnlyItsSession() {
        let reports = Reports(perfLog: capturePerfLog())

        reports.diagnostics.warn(.closeBarrierTimeout)

        XCTAssertEqual(reports.recorder.warnings.map(\.message), ["close_barrier_timeout session=\(reports.diagnostics.sessionId)"])
    }

    func testAnUploadCleanupIsTheSameLineInTheWarningAndInBothLogs() {
        let cases: [(leftBehind: Bool, reason: String, outcome: String)] = [
            (true, "upload_cleanup_incomplete", "cleanup_incomplete"),
            (false, "upload_cleanup_unexpected", "cleanup_unexpected")
        ]
        for expected in cases {
            let reports = Reports(perfLog: capturePerfLog())

            reports.diagnostics.warnUploadCleanup(
                step: "deadline",
                fileId: [0x00, 0x11, 0x22, 0x33, 0x44],
                temporaryPath: "private\\.smbee-1.tmp",
                error: nil,
                leftBehind: expected.leftBehind
            )

            let line = "[upload] \(expected.outcome) session=\(reports.diagnostics.sessionId)"
                + " step=deadline file=00112233 temporary=.smbee-1.tmp error=none"
            XCTAssertEqual(reports.recorder.warnings, [SMBWarning(reason: expected.reason, message: line)])
            XCTAssertEqual(reports.debugLog.messages, [line])
            XCTAssertEqual(reports.perfLines, [line])
        }
    }

    func testAnErrorOfSeveralLinesIsReportedOnOne() {
        XCTAssertEqual(
            SMBSessionDiagnostics.describe(ErrorOfTwoLines()),
            "\(String(reflecting: ErrorOfTwoLines.self)): first second"
        )
    }

    func testSessionsBuiltAtTheSameTimeGetDifferentIds() {
        let ids = SMBTraceLogCapture()

        DispatchQueue.concurrentPerform(iterations: 2_000) { _ in
            ids.append(SMBSessionDiagnostics(debugLogger: .environment, warningHandler: nil).sessionId)
        }

        XCTAssertEqual(Set(ids.messages).count, 2_000)
    }

    func testAWireLineNamesItsSession() {
        let reports = Reports(perfLog: capturePerfLog())

        reports.diagnostics.wire("close_status", "file=00112233 status=0x00000000")

        XCTAssertEqual(
            reports.perfLines,
            ["[wire] close_status session=\(reports.diagnostics.sessionId) file=00112233 status=0x00000000"]
        )
        XCTAssertEqual(reports.debugLog.messages, [])
        XCTAssertEqual(reports.recorder.warnings, [])
    }

    func testAWireLineIsNotBuiltWhileThePerfLogIsOff() {
        let reports = Reports(perfLog: capturePerfLog())
        SMBPerfLog.enabledOverride = false
        var built = 0

        reports.diagnostics.wire("close_status", { built += 1; return "file=00112233" }())

        XCTAssertEqual(built, 0)
        XCTAssertEqual(reports.perfLines, [])
    }
}

private struct Reports {
    let recorder = WarningRecorder()
    let debugLog = SMBTraceLogCapture()
    let perfLog: SMBTraceLogCapture
    let diagnostics: SMBSessionDiagnostics

    /// Without the lines of other sessions: one that an earlier test let go of can still be writing its last.
    var perfLines: [String] {
        perfLog.messages.filter { $0.split(separator: " ").contains("session=\(diagnostics.sessionId)") }
    }

    init(perfLog: SMBTraceLogCapture) {
        self.perfLog = perfLog
        diagnostics = SMBSessionDiagnostics(
            debugLogger: SMBSessionDebugLogger(
                configuration: SMBSessionDebugConfiguration(enabled: true, traceWire: false, traceWireFull: false),
                sink: debugLog.append
            ),
            warningHandler: recorder.record
        )
    }
}

private struct ErrorOfTwoLines: Error, CustomStringConvertible {
    let description = "first\nsecond"
}
