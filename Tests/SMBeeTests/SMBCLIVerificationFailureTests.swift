import Foundation
import SMBee
@testable import smbcli
import XCTest

/// Recursive verification (issue 272) and `--verify` mismatches (issue 224 B).
final class SMBCLIVerificationFailureTests: SMBeeTestCase {
    func testRecursiveCommandsNeedNoActionBufferWithoutVerification() throws {
        let from = "smb://host/share/from"
        let to = "smb://host/share/to"
        for options in [["-r"], ["-r", "--verify", "none"], ["-r", "--dry-run"]] {
            let get = try Get.parse([from, "local"] + options)
            let put = try Put.parse(["local", to] + options)
            let copy = try Copy.parse([from, to] + options)
            XCTAssertNil(RecursiveTransferVerifier(mode: get.verify))
            XCTAssertNil(RecursiveTransferVerifier(mode: put.verify))
            XCTAssertNil(RecursiveTransferVerifier(mode: copy.verify))
        }
    }

    func testRecursiveVerificationRetainsOnlyFileTransfersInTraversalOrder() throws {
        let download = SMBRecursiveAction(kind: .download, path: "local/b", relativePath: "b")
        let upload = SMBRecursiveAction(kind: .upload, path: "remote/a", relativePath: "a")
        let copy = SMBRecursiveAction(kind: .copy, path: "remote/c", relativePath: "c")
        for mode in [TransferVerifyMode.size, .hash] {
            let verifier = try XCTUnwrap(RecursiveTransferVerifier(mode: mode))
            verifier.record(SMBRecursiveAction(kind: .mkdir, path: "root"))
            verifier.record(download)
            verifier.record(SMBRecursiveAction(kind: .skip, path: "skipped"))
            verifier.record(upload)
            verifier.record(SMBRecursiveAction(kind: .delete, path: "deleted"))
            verifier.record(copy)
            XCTAssertEqual(verifier.actions, [download, upload, copy])
        }
    }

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
