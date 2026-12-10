import XCTest
@testable import SMBee

/// Issue 219: a port that is not a number fails the tests of the profile that runs, in every class. A test for another
/// profile skips when its class asks `requireE2EProfile`, and fails when it checks the profile after `requireE2E`.
final class SMBE2ETargetTests: SMBeeTestCase {
    func testWithoutTheLauncherBothEntriesSkip() {
        XCTAssertThrowsError(try requireE2E(environment: [:])) { XCTAssertTrue($0 is XCTSkip, "\($0)") }
        XCTAssertThrowsError(try requireE2EProfile(["guest"], environment: [:])) { XCTAssertTrue($0 is XCTSkip, "\($0)") }
    }

    func testAPortThatIsNotANumberFailsInsteadOfSkipping() {
        let environment = ["SMBEE_E2E": "1", "SMBEE_E2E_PORT": "4a5", "SMBEE_E2E_PROFILE": "guest"]
        XCTAssertThrowsError(try requireE2E(environment: environment)) {
            XCTAssertTrue($0 is SMBE2EConfigurationError, "\($0)")
        }
        XCTAssertThrowsError(try requireE2EProfile(["guest"], environment: environment)) {
            XCTAssertTrue($0 is SMBE2EConfigurationError, "\($0)")
        }
    }

    func testAnotherProfileSkipsBeforeThePortIsRead() {
        let environment = ["SMBEE_E2E": "1", "SMBEE_E2E_PORT": "4a5", "SMBEE_E2E_PROFILE": "msdfs"]
        XCTAssertThrowsError(try requireE2EProfile(["guest"], environment: environment)) {
            XCTAssertTrue($0 is XCTSkip, "\($0)")
        }
    }

    func testTheLauncherSettingsReachTheTarget() throws {
        let target = try requireE2EProfile(["smb422-reparse"], environment: [
            "SMBEE_E2E": "1", "SMBEE_E2E_PROFILE": "smb422-reparse", "SMBEE_E2E_HOST": "10.0.0.2",
            "SMBEE_E2E_PORT": "1446", "SMBEE_E2E_SHARE": "data", "SMBEE_E2E_USERNAME": "alice", "SMBEE_E2E_PASSWORD": "pw"
        ])
        XCTAssertEqual(target.host, "10.0.0.2")
        XCTAssertEqual(target.port, 1446)
        XCTAssertEqual(target.share, "data")
        XCTAssertEqual(target.username, "alice")
        XCTAssertEqual(target.password, "pw")
        XCTAssertEqual(target.profile, "smb422-reparse")

        let unset = try requireE2E(environment: ["SMBEE_E2E": "1"])
        XCTAssertEqual(unset.host, "127.0.0.1")
        XCTAssertEqual(unset.port, 445)
        XCTAssertEqual(unset.share, "public")
        XCTAssertEqual(unset.username, "smbee")
        XCTAssertEqual(unset.password, "smbee")
        XCTAssertNil(unset.profile)
    }
}
