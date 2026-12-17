import ArgumentParser
import Foundation
@testable import SMBee
@testable import smbcli
import XCTest

/// The one classification and the four policies that read it (issue 139), against a table written out here. An
/// `SMBError` case added later stops the build in `SMBErrorCase.init(_:)` below, and the new `SMBErrorCase` then stops it
/// in `sample` and `expected`, so the table cannot silently miss it.
final class SMBFailureKindTests: SMBeeTestCase {
    private struct Expected: Equatable {
        let kind: SMBFailureKind
        let retriesOneShot: Bool
        let reconnectsWatch: Bool
        let quietInCleanup: Bool
        let outcome: SMBCLIErrorOutcome
    }

    func testEverySMBErrorCase() {
        for errorCase in SMBErrorCase.allCases {
            assertPolicies(errorCase.sample, expected(errorCase), "\(errorCase)")
        }
    }

    /// Written out from issue 223's measurements and the session statuses of MS-ERREF, not read from SMBFailureKind's set.
    func testUnsupportedStatusesAUserReadsAsNotFoundCannotLogOnOrSessionLost() {
        func smb(_ kind: SMBFailureKind, code: Int32) -> Expected {
            Expected(
                kind: kind, retriesOneShot: false, reconnectsWatch: false, quietInCleanup: false,
                outcome: SMBCLIErrorOutcome(code: code, category: "smb")
            )
        }
        assertPolicies(
            SMBError.unsupported(status: 0xc000_00cc, operation: "TREE_CONNECT"),
            smb(.notFound, code: SMBCLIExitCode.notFound),
            "BAD_NETWORK_NAME"
        )
        for status: UInt32 in [0xc000_006e, 0xc000_0071, 0xc000_0072, 0xc000_0193, 0xc000_0224, 0xc000_0234] {
            assertPolicies(
                SMBError.unsupported(status: status, operation: "SESSION_SETUP"),
                smb(.authentication, code: SMBCLIExitCode.authentication),
                "account status \(String(status, radix: 16))"
            )
        }
        for status: UInt32 in [0xc000_0203, 0xc000_035c] {
            assertPolicies(
                SMBError.unsupported(status: status, operation: "READ"),
                Expected(
                    kind: .connectionLost, retriesOneShot: false, reconnectsWatch: true, quietInCleanup: false,
                    outcome: SMBCLIErrorOutcome(code: SMBCLIExitCode.connection, category: "smb")
                ),
                "session status \(String(status, radix: 16))"
            )
        }
        for status: UInt32 in [0xc000_00bb, 0x103] {
            assertPolicies(
                SMBError.unsupported(status: status, operation: "IOCTL"),
                smb(.operationFailed, code: SMBCLIExitCode.other),
                "other status \(String(status, radix: 16))"
            )
        }
    }

    func testEveryTransportErrorCase() {
        let closed = Expected(kind: .transportClosed, retriesOneShot: true, reconnectsWatch: true, quietInCleanup: true, outcome: Self.connection)
        assertPolicies(SMBTransportError.connectionClosed, closed, "connectionClosed")
        assertPolicies(SMBTransportError.socketFailure("reset"), closed, "socketFailure")
        assertPolicies(
            SMBTransportError.timedOut,
            Expected(kind: .transportTimedOut, retriesOneShot: true, reconnectsWatch: true, quietInCleanup: false, outcome: Self.connection),
            "timedOut"
        )
        assertPolicies(
            SMBTransportError.invalidAddress,
            Expected(kind: .invalidAddress, retriesOneShot: false, reconnectsWatch: false, quietInCleanup: false, outcome: Self.connection),
            "invalidAddress"
        )
        assertPolicies(
            SMBTransportError.connectFailed(SMBConnectFailure(reason: .refused)),
            Expected(kind: .connectFailed, retriesOneShot: false, reconnectsWatch: true, quietInCleanup: false, outcome: Self.connection),
            "connectFailed"
        )
    }

    func testErrorsOutsideSMBee() {
        let other = SMBCLIErrorOutcome(code: SMBCLIExitCode.other, category: "other")
        assertPolicies(
            CancellationError(),
            Expected(kind: .cancellation, retriesOneShot: false, reconnectsWatch: false, quietInCleanup: true, outcome: other),
            "CancellationError"
        )
        assertPolicies(
            CocoaError(.fileNoSuchFile),
            Expected(kind: .unclassified, retriesOneShot: false, reconnectsWatch: false, quietInCleanup: false, outcome: other),
            "CocoaError"
        )
        XCTAssertEqual(cliErrorOutcome(ValidationError("bad")), SMBCLIErrorOutcome(code: SMBCLIExitCode.usage, category: "usage"))
        XCTAssertEqual(cliErrorOutcome(SMBCLIInterrupted()), SMBCLIErrorOutcome(code: SMBCLIExitCode.interrupted, category: "interrupted"))
    }

    private static let connection = SMBCLIErrorOutcome(code: SMBCLIExitCode.connection, category: "smb")

    private func expected(_ errorCase: SMBErrorCase) -> Expected {
        func smb(_ kind: SMBFailureKind, code: Int32, reconnects: Bool = false) -> Expected {
            Expected(
                kind: kind, retriesOneShot: false, reconnectsWatch: reconnects, quietInCleanup: false,
                outcome: SMBCLIErrorOutcome(code: code, category: "smb")
            )
        }
        switch errorCase {
        case .notFound:
            return smb(.notFound, code: SMBCLIExitCode.notFound)
        case .accessDenied, .logonFailure:
            return smb(.authentication, code: SMBCLIExitCode.authentication)
        case .connectionLost, .transport:
            return smb(.connectionLost, code: SMBCLIExitCode.connection, reconnects: true)
        case .networkNameDeleted:
            return smb(.shareUnavailable, code: SMBCLIExitCode.connection, reconnects: true)
        case .treeUnavailable:
            return smb(.treeUnavailable, code: SMBCLIExitCode.connection)
        case .cleanupFailed:
            return smb(.cleanupFailed, code: SMBCLIExitCode.connection)
        case .cancelled:
            return smb(.cancelledStatus, code: SMBCLIExitCode.connection)
        case .sharingViolation, .nameCollision, .directoryNotEmpty, .fileIsADirectory, .notADirectory, .diskFull,
             .objectNameInvalid, .endOfFile, .lockConflict, .unsupported, .protocolError, .invalidRecursion,
             .recursiveOperationIncomplete, .securityPolicyNotMet:
            return smb(.operationFailed, code: SMBCLIExitCode.other)
        }
    }

    private func assertPolicies(_ error: Error, _ expected: Expected, _ label: String) {
        let actual = Expected(
            kind: SMBFailureKind(error),
            retriesOneShot: error.isSMBConnectionLoss,
            reconnectsWatch: SMBWatchReconnectPolicy.isSubscriptionFailureReconnectable(error),
            quietInCleanup: error.isExpectedDuringCleanup,
            outcome: cliErrorOutcome(error)
        )
        XCTAssertEqual(actual, expected, label)
        if let smbError = error as? SMBError {
            XCTAssertEqual(SMBCLIExitCode.code(for: smbError), expected.outcome.code, "public code(for:) of \(label)")
        }
    }
}

/// One value per `SMBError` case, so the table above has to list each of them.
private enum SMBErrorCase: CaseIterable {
    case notFound, accessDenied, sharingViolation, nameCollision, directoryNotEmpty, fileIsADirectory, notADirectory
    case diskFull, networkNameDeleted, logonFailure, objectNameInvalid, endOfFile, lockConflict, cancelled, unsupported
    case connectionLost, transport, protocolError, invalidRecursion, recursiveOperationIncomplete, treeUnavailable
    case cleanupFailed, securityPolicyNotMet

    /// Not called: it exists so that a new `SMBError` case stops the build here.
    init(_ error: SMBError) {
        switch error {
        case .notFound: self = .notFound
        case .accessDenied: self = .accessDenied
        case .sharingViolation: self = .sharingViolation
        case .nameCollision: self = .nameCollision
        case .directoryNotEmpty: self = .directoryNotEmpty
        case .fileIsADirectory: self = .fileIsADirectory
        case .notADirectory: self = .notADirectory
        case .diskFull: self = .diskFull
        case .networkNameDeleted: self = .networkNameDeleted
        case .logonFailure: self = .logonFailure
        case .objectNameInvalid: self = .objectNameInvalid
        case .endOfFile: self = .endOfFile
        case .lockConflict: self = .lockConflict
        case .cancelled: self = .cancelled
        case .unsupported: self = .unsupported
        case .connectionLost: self = .connectionLost
        case .transport: self = .transport
        case .protocolError: self = .protocolError
        case .invalidRecursion: self = .invalidRecursion
        case .recursiveOperationIncomplete: self = .recursiveOperationIncomplete
        case .treeUnavailable: self = .treeUnavailable
        case .cleanupFailed: self = .cleanupFailed
        case .securityPolicyNotMet: self = .securityPolicyNotMet
        }
    }

    var sample: SMBError {
        switch self {
        case .notFound: .notFound(status: 0, operation: "CREATE")
        case .accessDenied: .accessDenied(status: 0, operation: "CREATE")
        case .sharingViolation: .sharingViolation(status: 0, operation: "CREATE")
        case .nameCollision: .nameCollision(status: 0, operation: "CREATE")
        case .directoryNotEmpty: .directoryNotEmpty(status: 0, operation: "SET_INFO")
        case .fileIsADirectory: .fileIsADirectory(status: 0, operation: "CREATE")
        case .notADirectory: .notADirectory(status: 0, operation: "CREATE")
        case .diskFull: .diskFull(status: 0, operation: "WRITE")
        case .networkNameDeleted: .networkNameDeleted(status: 0, operation: "READ")
        case .logonFailure: .logonFailure(status: 0, operation: "SESSION_SETUP")
        case .objectNameInvalid: .objectNameInvalid(status: 0, operation: "CREATE")
        case .endOfFile: .endOfFile(status: 0, operation: "READ")
        case .lockConflict: .lockConflict(status: 0, operation: "LOCK")
        case .cancelled: .cancelled(status: 0, operation: "IOCTL")
        case .unsupported: .unsupported(status: 0, operation: "IOCTL")
        case .connectionLost: .connectionLost(operation: "READ")
        case .transport: .transport("refused")
        case .protocolError: .protocolError("bad frame")
        case .invalidRecursion: .invalidRecursion("inside source")
        case .recursiveOperationIncomplete: .recursiveOperationIncomplete(failures: [])
        case .treeUnavailable: .treeUnavailable(treeId: 1, operation: "READ")
        case .cleanupFailed: .cleanupFailed(resource: .tree(treeId: 1), underlying: "status")
        case .securityPolicyNotMet: .securityPolicyNotMet("signing")
        }
    }
}
