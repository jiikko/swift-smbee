import XCTest
@testable import SMBee

final class SMBeeTests: SMBeeTestCase {
    func testVersionIsNotEmpty() {
        XCTAssertFalse(SMBee.version.isEmpty)
    }
}
