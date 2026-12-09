import Foundation
import SMBee
@testable import smbcli
import XCTest

/// `--verify` mismatches (issue 224 B).
final class SMBCLIVerificationFailureTests: SMBeeTestCase {
    func testAVerificationMismatchIsAFailedTransferNamingThePath() throws {
        let failure = SMBCLIVerificationFailure(path: "dir/a.bin", reason: "size verification failed: remote=1 local=2")
        let report = cliFailureReport(failure, jsonOutput: false, showsUsage: false)
        XCTAssertEqual(report.standardError, "Error: dir/a.bin: size verification failed: remote=1 local=2\n")
        XCTAssertEqual(report.code, SMBCLIExitCode.other)
        let json = cliFailureReport(failure, jsonOutput: true, showsUsage: false)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.standardError.utf8)) as? [String: Any])
        XCTAssertEqual(object["category"] as? String, "other")
        XCTAssertEqual(object["exitCode"] as? Int, Int(SMBCLIExitCode.other))
    }

    func testRecursiveVerificationStopsAtTheFirstMismatchWithoutContinueOnError() async {
        var checked: [String] = []
        do {
            try await verifyEach(["a", "b", "c"], continueOnError: false) { path in
                checked.append(path)
                if path != "c" { throw SMBCLIVerificationFailure(path: path, reason: "mismatch") }
            }
            XCTFail("expected the first mismatch")
        } catch let failure as SMBCLIVerificationFailure {
            XCTAssertEqual(failure.path, "a")
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertEqual(checked, ["a"])
    }

    func testRecursiveVerificationChecksEveryFileWithContinueOnError() async {
        var checked: [String] = []
        do {
            try await verifyEach(["a", "b", "c"], continueOnError: true) { path in
                checked.append(path)
                if path != "b" { throw SMBCLIVerificationFailure(path: path, reason: "mismatch") }
            }
            XCTFail("expected the mismatches")
        } catch {
            XCTAssertEqual(cliErrorText(error), "Error: recursive operation incomplete\na: mismatch\nc: mismatch\n")
            XCTAssertEqual(cliErrorOutcome(error).code, SMBCLIExitCode.other)
        }
        XCTAssertEqual(checked, ["a", "b", "c"])
    }

    func testRecursiveVerificationStopsOnAnErrorThatIsNotAMismatch() async {
        var checked: [String] = []
        do {
            try await verifyEach(["a", "b"], continueOnError: true) { path in
                checked.append(path)
                throw SMBError.connectionLost(operation: "READ")
            }
            XCTFail("expected the connection error")
        } catch {
            XCTAssertEqual(cliErrorOutcome(error).code, SMBCLIExitCode.connection)
        }
        XCTAssertEqual(checked, ["a"])
    }
}
