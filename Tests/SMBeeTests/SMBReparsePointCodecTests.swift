import XCTest
@testable import SMBee

final class SMBReparsePointCodecTests: SMBeeTestCase {
    func testRelativeSymbolicLinkEncodingRoundTrips() throws {
        let encoded = try SMB2ReparsePoint.encodeSymbolicLink(
            substituteName: "../target.txt",
            printName: "../target.txt",
            relative: true
        )

        let decoded = try SMB2ReparsePoint.decode(encoded)
        XCTAssertEqual(decoded.tag, SMBReparseTags.symlink)
        XCTAssertEqual(decoded.kind, .symlink)
        XCTAssertEqual(decoded.substituteName, "../target.txt")
        XCTAssertEqual(decoded.printName, "../target.txt")
        XCTAssertEqual(decoded.flags, 1)
    }

    func testANameWithAnOddByteLengthIsRefusedInsteadOfLosingItsLastByte() throws {
        var encoded = try SMB2ReparsePoint.encodeSymbolicLink(
            substituteName: "../target.txt",
            printName: "../target.txt",
            relative: true
        )
        let substituteNameLength = readUInt16LE(encoded, at: 10)
        encoded[10] = UInt8(truncatingIfNeeded: substituteNameLength - 1)
        encoded[11] = UInt8(truncatingIfNeeded: (substituteNameLength - 1) >> 8)

        XCTAssertThrowsError(try SMB2ReparsePoint.decode(encoded)) { error in
            guard case SMBCodecError.invalidValue = error else {
                return XCTFail("expected invalidValue, got \(error)")
            }
        }
    }

    func testSetReparsePointCreateDoesNotFollowTheTarget() {
        let request = SMB2CreateRequest.setReparsePoint(path: "link")

        XCTAssertEqual(request.desiredAccess, 0x0000_0100)
        XCTAssertEqual(request.createDisposition, 0x0000_0001)
        XCTAssertEqual(request.createOptions, 0x0000_0040 | 0x0020_0000)
    }
}
