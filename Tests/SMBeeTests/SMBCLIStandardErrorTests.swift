import Foundation
@testable import SMBee
@testable import smbcli
import XCTest

final class SMBCLIStandardErrorTests: SMBeeTestCase {
    func testAWaitingNoticeReachesATerminalOnlyAndClosesAnOpenProgressLine() {
        let piped = RecordedStreams()
        piped.writer(standardOutputSharesStandardError: true).writeWaitingNotice("Waiting")
        XCTAssertEqual(piped.standardErrorCalls, [])

        let terminal = RecordedStreams()
        let output = terminal.writer(standardOutputSharesStandardError: true, standardErrorIsTerminal: true)
        output.writeProgress("P")
        output.writeWaitingNotice("Waiting")
        XCTAssertEqual(terminal.standardErrorCalls, ["\rP", "\nWaiting\n"])
    }

    func testALineWrittenWhileTheProgressLineIsOpenStartsOnItsOwnLineInOneWrite() {
        let streams = RecordedStreams()
        let output = streams.writer(standardOutputSharesStandardError: true)

        output.writeProgress("P")
        output.write("Warning: x\n")

        XCTAssertEqual(streams.standardErrorCalls, ["\rP", "\nWarning: x\n"])
    }

    func testALineWrittenWithNoProgressLineOpenGetsNoExtraNewline() {
        let streams = RecordedStreams()
        let output = streams.writer(standardOutputSharesStandardError: true)

        output.write("Warning: x\n")
        output.writeProgress("P")
        output.endProgressLine()
        output.write("Error: y\n")

        XCTAssertEqual(streams.standardError, "Warning: x\n\rP\nError: y\n")
    }

    func testEndingTheProgressLineTwiceOrAfterAWriteAddsNoNewline() {
        let streams = RecordedStreams()
        let output = streams.writer(standardOutputSharesStandardError: true)

        output.writeProgress("P")
        output.endProgressLine()
        output.endProgressLine()
        output.writeProgress("Q")
        output.write("Warning: x\n")
        output.endProgressLine()

        XCTAssertEqual(streams.standardError, "\rP\n\rQ\nWarning: x\n")
    }

    /// A name a server chose reaches stdout and stderr with every terminal control escaped; only a file's bytes pass as
    /// they are (issue 167).
    func testServerChosenTextReachesBothStreamsWithControlsEscaped() throws {
        let streams = RecordedStreams()
        let output = streams.writer(standardOutputSharesStandardError: false)
        let name = "a\u{1B}]0;title\u{07}b\nc\r\u{7F}\u{9B}\u{2028}\u{202E}d"

        output.writeLine("file \(name)")
        output.writeJSON(#"{"name":"a\u001b\u009b\u2028\u202e"}"# + "\n" + #"{"k":"\#u{9B}\#u{2029}"}"#)
        output.writeData(Data([0x1B, 0x0A, 0x9B]))
        output.writeProgress("get \(name)")
        output.writeErrorLine("Warning: \(name)")

        let line = #"file a\u001b]0;title\u0007b\u000ac\u000d\u007f\u009b\u2028\u202ed"#
        let json = #"{"name":"a\u001b\u009b\u2028\u202e"}"# + "\n" + #"{"k":"\u009b\u2029"}"#
        XCTAssertEqual(streams.standardOutputData, Data((line + "\n" + json + "\n").utf8) + Data([0x1B, 0x0A, 0x9B]))
        let escapedName = #"a\u001b]0;title\u0007b\u000ac\u000d\u007f\u009b\u2028\u202ed"#
        XCTAssertEqual(streams.standardErrorCalls, [
            "\rget " + escapedName,
            "\nWarning: " + escapedName + "\n"
        ])
        let lines = streams.standardOutputData.split(separator: 0x0A)
        let decoded = try JSONSerialization.jsonObject(with: Data(lines[2])) as? [String: String]
        XCTAssertEqual(decoded, ["k": "\u{9B}\u{2029}"])
    }

    /// JSONSerialization leaves C1 and the bidi controls raw; the JSON error reaches stderr with them escaped.
    func testTheJSONErrorReachesStandardErrorWithControlsEscaped() throws {
        let streams = RecordedStreams()
        let output = streams.writer(standardOutputSharesStandardError: false)
        let path = "a\u{9B}2J\u{202E}b"
        let error = SMBError.recursiveOperationIncomplete(failures: [SMBRecursiveFailure(path: path, message: "m")])
        let report = cliFailureReport(error, jsonOutput: true, showsUsage: false)
        XCTAssertTrue(report.standardError.contains("\u{9B}"))

        output.write(report.standardError)

        let written = streams.standardError
        XCTAssertFalse(written.unicodeScalars.contains { $0.value == 0x9B || $0.value == 0x202E })
        XCTAssertTrue(written.contains(#"a\u009b2J\u202eb"#))
        let object = try JSONSerialization.jsonObject(with: Data(written.utf8)) as? [String: Any]
        XCTAssertEqual(object?["error"] as? String, "recursive operation incomplete\n\(path): m")
    }

    func testAStandardOutputLineClosesTheProgressLineOnlyWhenBothStreamsAreOneFile() {
        let shared = RecordedStreams()
        let sharedOutput = shared.writer(standardOutputSharesStandardError: true)
        sharedOutput.writeProgress("P")
        sharedOutput.writeLine("downloaded a")
        sharedOutput.writeProgress("Q")
        XCTAssertEqual(shared.standardError, "\rP\n\rQ")
        XCTAssertEqual(shared.standardOutput, "downloaded a\n")

        let separate = RecordedStreams()
        let separateOutput = separate.writer(standardOutputSharesStandardError: false)
        separateOutput.writeProgress("P")
        separateOutput.writeLine("downloaded a")
        separateOutput.writeProgress("Q")
        XCTAssertEqual(separate.standardError, "\rP\rQ")
        XCTAssertEqual(separate.standardOutput, "downloaded a\n")
    }

    func testTheProgressWriterEndsItsLineOnceAndDropsProgressAfterFinish() {
        let streams = RecordedStreams()
        let output = streams.writer(standardOutputSharesStandardError: true)
        let writer = TransferProgressWriter(output: output)
        let progress = SMBTransferProgress(bytesTransferred: 512, totalBytes: 1024, bytesPerSecond: 256)
        let line = "\r\(formatTransferProgress(progress))    "

        writer.emit(progress)
        output.write("Warning: x\n")
        writer.emit(progress)
        writer.finish()
        writer.emit(progress)
        writer.finish()
        output.write("Error: y\n")

        XCTAssertEqual(streams.standardError, "\(line)\nWarning: x\n\(line)\nError: y\n")
    }

    func testWritesFromManyThreadsNeverPutALineAfterTheProgressText() {
        for _ in 0..<3 {
            let streams = RecordedStreams()
            let output = streams.writer(standardOutputSharesStandardError: true)

            DispatchQueue.concurrentPerform(iterations: 1_000) { index in
                if index.isMultiple(of: 2) {
                    output.writeProgress("progress \(index)")
                } else {
                    output.write("Warning: \(index)\n")
                }
            }

            let text = streams.standardError
            var warnings = 0
            var searchStart = text.startIndex
            while let range = text.range(of: "Warning:", range: searchStart..<text.endIndex) {
                warnings += 1
                if range.lowerBound != text.startIndex {
                    XCTAssertEqual(text[text.index(before: range.lowerBound)], "\n")
                }
                searchStart = range.upperBound
            }
            XCTAssertEqual(warnings, 500)
        }
    }
}

final class RecordedStreams: @unchecked Sendable {
    private let lock = NSLock()
    private var errorCalls: [String] = []
    private var outputCalls: [Data] = []

    var standardErrorCalls: [String] { lock.withLock { errorCalls } }
    var standardError: String { standardErrorCalls.joined() }
    var standardOutputData: Data { lock.withLock { outputCalls.reduce(Data(), +) } }
    var standardOutput: String? { String(bytes: standardOutputData, encoding: .utf8) }

    func writer(
        standardOutputSharesStandardError: Bool, standardErrorIsTerminal: Bool = false, arguments: [String] = []
    ) -> SMBCLIStandardError {
        SMBCLIStandardError(
            standardError: { [self] text in lock.withLock { errorCalls.append(text) } },
            standardOutput: { [self] text in lock.withLock { outputCalls.append(text) } },
            standardOutputSharesStandardError: standardOutputSharesStandardError,
            standardErrorIsTerminal: standardErrorIsTerminal,
            typedPasswords: SMBCLITypedPasswords(in: arguments)
        )
    }
}
