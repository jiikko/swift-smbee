import Foundation
@testable import SMBee
import XCTest

/// Readable descriptions of the public errors (issue 222).
final class SMBErrorDescriptionTests: SMBeeTestCase {
    /// The names are written out here from MS-ERREF 2.3.1, not read from the table, so a typo in the table turns this red.
    func testStatusTextNamesEveryFailureStatusAndKeepsTheHexOfOthers() {
        let expected: [(UInt32, String)] = [
            (0x8000_0005, "STATUS_BUFFER_OVERFLOW"), (0x8000_0006, "STATUS_NO_MORE_FILES"),
            (0xc000_000f, "STATUS_NO_SUCH_FILE"), (0xc000_000d, "STATUS_INVALID_PARAMETER"),
            (0xc000_0023, "STATUS_BUFFER_TOO_SMALL"), (0xc000_0010, "STATUS_INVALID_DEVICE_REQUEST"),
            (0xc000_0011, "STATUS_END_OF_FILE"), (0xc000_0120, "STATUS_CANCELLED"),
            (0xc000_0016, "STATUS_MORE_PROCESSING_REQUIRED"), (0xc000_0022, "STATUS_ACCESS_DENIED"),
            (0xc000_0033, "STATUS_OBJECT_NAME_INVALID"), (0xc000_0034, "STATUS_OBJECT_NAME_NOT_FOUND"),
            (0xc000_0035, "STATUS_OBJECT_NAME_COLLISION"), (0xc000_003a, "STATUS_OBJECT_PATH_NOT_FOUND"),
            (0xc000_0043, "STATUS_SHARING_VIOLATION"), (0xc000_0054, "STATUS_FILE_LOCK_CONFLICT"),
            (0xc000_0055, "STATUS_LOCK_NOT_GRANTED"), (0xc000_007e, "STATUS_RANGE_NOT_LOCKED"),
            (0xc000_006d, "STATUS_LOGON_FAILURE"), (0xc000_007f, "STATUS_DISK_FULL"),
            (0xc000_00ba, "STATUS_FILE_IS_A_DIRECTORY"), (0xc000_00bb, "STATUS_NOT_SUPPORTED"),
            (0xc000_00c9, "STATUS_NETWORK_NAME_DELETED"), (0xc000_0101, "STATUS_DIRECTORY_NOT_EMPTY"),
            (0xc000_0103, "STATUS_NOT_A_DIRECTORY"),
            (0xc000_00cc, "STATUS_BAD_NETWORK_NAME"), (0xc000_006e, "STATUS_ACCOUNT_RESTRICTION"),
            (0xc000_0071, "STATUS_PASSWORD_EXPIRED"), (0xc000_0072, "STATUS_ACCOUNT_DISABLED"),
            (0xc000_0193, "STATUS_ACCOUNT_EXPIRED"), (0xc000_0224, "STATUS_PASSWORD_MUST_CHANGE"),
            (0xc000_0234, "STATUS_ACCOUNT_LOCKED_OUT")
        ]
        for (status, name) in expected {
            let digits = String(status, radix: 16, uppercase: true)
            XCTAssertEqual(SMB2Status.text(status), "0x\(digits) \(name)")
        }
        XCTAssertEqual(SMB2Status.text(0xc000_abcd), "0xC000ABCD")
        // A WERROR from NetrShareEnum (ERROR_NO_MORE_ITEMS) shares its value with STATUS_PENDING: no name.
        XCTAssertEqual(SMB2Status.text(0x0000_0103), "0x00000103")
        XCTAssertEqual(SMB2Status.text(SMB2Status.success), "0x00000000")
    }

    /// Each server refusal has its own sentence.
    func testServerRefusalSentences() {
        let expected: [(SMBError, String)] = [
            (.notFound(status: 0xc000_0034, operation: "CREATE"),
             "The file or directory does not exist (CREATE: 0xC0000034 STATUS_OBJECT_NAME_NOT_FOUND)"),
            (.accessDenied(status: 0xc000_0022, operation: "WRITE"),
             "Access was denied (WRITE: 0xC0000022 STATUS_ACCESS_DENIED)"),
            (.sharingViolation(status: 0xc000_0043, operation: "CREATE"),
             "The file is open elsewhere in a way that blocks this (CREATE: 0xC0000043 STATUS_SHARING_VIOLATION)"),
            (.nameCollision(status: 0xc000_0035, operation: "SET_INFO"),
             "The name already exists (SET_INFO: 0xC0000035 STATUS_OBJECT_NAME_COLLISION)"),
            (.directoryNotEmpty(status: 0xc000_0101, operation: "CLOSE"),
             "The directory is not empty (CLOSE: 0xC0000101 STATUS_DIRECTORY_NOT_EMPTY)"),
            (.fileIsADirectory(status: 0xc000_00ba, operation: "CREATE"),
             "The path is a directory (CREATE: 0xC00000BA STATUS_FILE_IS_A_DIRECTORY)"),
            (.notADirectory(status: 0xc000_0103, operation: "QUERY_DIRECTORY"),
             "The path is not a directory (QUERY_DIRECTORY: 0xC0000103 STATUS_NOT_A_DIRECTORY)"),
            (.diskFull(status: 0xc000_007f, operation: "WRITE"),
             "The share has no space left (WRITE: 0xC000007F STATUS_DISK_FULL)"),
            (.networkNameDeleted(status: 0xc000_00c9, operation: "READ"),
             "The server no longer offers the share (READ: 0xC00000C9 STATUS_NETWORK_NAME_DELETED)"),
            (.logonFailure(status: 0xc000_006d, operation: "SESSION_SETUP"),
             "The server rejected the user name or password (SESSION_SETUP: 0xC000006D STATUS_LOGON_FAILURE)"),
            (.objectNameInvalid(status: 0xc000_0033, operation: "CREATE"),
             "The server does not accept the name (CREATE: 0xC0000033 STATUS_OBJECT_NAME_INVALID)"),
            (.endOfFile(status: 0xc000_0011, operation: "READ"),
             "The server reported the end of the file (READ: 0xC0000011 STATUS_END_OF_FILE)"),
            (.lockConflict(status: 0xc000_0054, operation: "LOCK"),
             "A byte-range lock conflicts (LOCK: 0xC0000054 STATUS_FILE_LOCK_CONFLICT)"),
            (.unsupported(status: 0xc000_abcd, operation: "IOCTL"),
             "The server returned a status SMBee does not map (IOCTL: 0xC000ABCD)")
        ]
        for (error, sentence) in expected {
            XCTAssertEqual(error.errorDescription, sentence)
        }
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
