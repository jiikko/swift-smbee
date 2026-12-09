import Foundation
@testable import SMBee
import XCTest

/// Readable descriptions of the public errors (issue 222).
final class SMBErrorDescriptionTests: SMBeeTestCase {
    func testStatusTextNamesAKnownStatusAndKeepsTheHexOfAnUnknownOne() {
        XCTAssertEqual(SMB2Status.text(0xc000_0034), "0xC0000034 STATUS_OBJECT_NAME_NOT_FOUND")
        XCTAssertEqual(SMB2Status.text(SMB2Status.success), "0x00000000 STATUS_SUCCESS")
        XCTAssertEqual(SMB2Status.text(0xc000_abcd), "0xC000ABCD")
    }

    /// Every case has a description that keeps its associated values. The switch has no `default`, so a new case
    /// stops this test from compiling until it is listed.
    func testEverySMBErrorDescriptionKeepsItsAssociatedValues() {
        let samples: [SMBError] = [
            .notFound(status: 0xc000_0034, operation: "CREATE"),
            .accessDenied(status: 0xc000_0022, operation: "WRITE"),
            .sharingViolation(status: 0xc000_0043, operation: "CREATE"),
            .nameCollision(status: 0xc000_0035, operation: "SET_INFO"),
            .directoryNotEmpty(status: 0xc000_0101, operation: "CLOSE"),
            .fileIsADirectory(status: 0xc000_00ba, operation: "CREATE"),
            .notADirectory(status: 0xc000_0103, operation: "QUERY_DIRECTORY"),
            .diskFull(status: 0xc000_007f, operation: "WRITE"),
            .networkNameDeleted(status: 0xc000_00c9, operation: "READ"),
            .logonFailure(status: 0xc000_006d, operation: "SESSION_SETUP"),
            .objectNameInvalid(status: 0xc000_0033, operation: "CREATE"),
            .endOfFile(status: 0xc000_0011, operation: "READ"),
            .lockConflict(status: 0xc000_0054, operation: "LOCK"),
            .cancelled(status: 0xc000_0120, operation: "READ"),
            .unsupported(status: 0xc000_abcd, operation: "IOCTL"),
            .connectionLost(operation: "READ"),
            .transport("reset by peer"),
            .protocolError("bad credit charge"),
            .invalidRecursion("loop at a/b"),
            .recursiveOperationIncomplete(failures: [SMBRecursiveFailure(path: "a", message: "m")]),
            .treeUnavailable(treeId: 7, operation: "WRITE"),
            .cleanupFailed(resource: .tree(treeId: 9), underlying: "disconnect failed"),
            .securityPolicyNotMet("signing required")
        ]
        for error in samples {
            let expectedParts: [String]
            switch error {
            case let .notFound(status, operation), let .accessDenied(status, operation),
                 let .sharingViolation(status, operation), let .nameCollision(status, operation),
                 let .directoryNotEmpty(status, operation), let .fileIsADirectory(status, operation),
                 let .notADirectory(status, operation), let .diskFull(status, operation),
                 let .networkNameDeleted(status, operation), let .logonFailure(status, operation),
                 let .objectNameInvalid(status, operation), let .endOfFile(status, operation),
                 let .lockConflict(status, operation), let .cancelled(status, operation),
                 let .unsupported(status, operation):
                expectedParts = [operation, SMB2Status.text(status)]
            case let .connectionLost(operation):
                expectedParts = [operation]
            case let .transport(detail), let .protocolError(detail), let .invalidRecursion(detail),
                 let .securityPolicyNotMet(detail):
                expectedParts = [detail]
            case let .recursiveOperationIncomplete(failures):
                expectedParts = ["\(failures.count)"]
            case let .treeUnavailable(treeId, operation):
                expectedParts = ["\(treeId)", operation]
            case let .cleanupFailed(resource, underlying):
                expectedParts = ["\(resource)", underlying]
            }
            let description = error.errorDescription ?? ""
            XCTAssertFalse(description.isEmpty, "\(error)")
            for part in expectedParts {
                XCTAssertTrue(description.contains(part), "\(error): \(description) lacks \(part)")
            }
        }
    }

    func testTheCaseDumpStaysWhatStringDescribingGives() {
        XCTAssertEqual(
            String(describing: SMBError.notFound(status: 3_221_225_524, operation: "CREATE")),
            "notFound(status: 3221225524, operation: \"CREATE\")"
        )
    }

    func testTransportAndCodecErrorsHaveDescriptions() {
        let transport: [SMBTransportError] = [
            .connectionClosed, .invalidAddress, .socketFailure("EPIPE"), .timedOut,
            .connectFailed(SMBConnectFailure(reason: .refused))
        ]
        for error in transport {
            XCTAssertFalse((error.errorDescription ?? "").isEmpty, "\(error)")
        }
        XCTAssertTrue(SMBTransportError.socketFailure("EPIPE").errorDescription?.contains("EPIPE") == true)
        XCTAssertEqual(SMBCodecError.invalidValue("expected smb://").errorDescription, "expected smb://")
        XCTAssertFalse((SMBCodecError.truncated.errorDescription ?? "").isEmpty)
    }

    /// Foundation's `localizedDescription` reads `errorDescription` (measured on the platform the test runs on).
    func testLocalizedDescriptionUsesTheDescription() {
        let error: Error = SMBError.notFound(status: 0xc000_0034, operation: "CREATE")
        XCTAssertEqual(error.localizedDescription, (error as? LocalizedError)?.errorDescription)
    }
}
