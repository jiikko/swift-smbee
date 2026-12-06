import Foundation
@testable import SMBee
@testable import smbcli
import XCTest

final class SMBCLIStandardErrorTests: SMBeeTestCase {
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

    func testAStandardOutputLineClosesTheProgressLineOnlyWhenBothStreamsAreOneFile() {
        let shared = RecordedStreams()
        let sharedOutput = shared.writer(standardOutputSharesStandardError: true)
        sharedOutput.writeProgress("P")
        sharedOutput.writeStandardOutput("downloaded a\n")
        sharedOutput.writeProgress("Q")
        XCTAssertEqual(shared.standardError, "\rP\n\rQ")
        XCTAssertEqual(shared.standardOutput, "downloaded a\n")

        let separate = RecordedStreams()
        let separateOutput = separate.writer(standardOutputSharesStandardError: false)
        separateOutput.writeProgress("P")
        separateOutput.writeStandardOutput("downloaded a\n")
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

private final class RecordedStreams: @unchecked Sendable {
    private let lock = NSLock()
    private var errorCalls: [String] = []
    private var outputCalls: [String] = []

    var standardErrorCalls: [String] { lock.withLock { errorCalls } }
    var standardError: String { standardErrorCalls.joined() }
    var standardOutput: String { lock.withLock { outputCalls.joined() } }

    func writer(standardOutputSharesStandardError: Bool) -> SMBCLIStandardError {
        SMBCLIStandardError(
            standardError: { [self] text in lock.withLock { errorCalls.append(text) } },
            standardOutput: { [self] text in lock.withLock { outputCalls.append(text) } },
            standardOutputSharesStandardError: standardOutputSharesStandardError
        )
    }
}
