import Foundation
import XCTest
@testable import SMBee

final class SMBCLIOutputTests: SMBeeTestCase {
    func testProbeJSONUsesStableCamelCaseKeysAndHexStrings() throws {
        let probe = SMBProbeResult(
            dialect: 0x0311,
            signingRequired: true,
            signingAlgorithm: 0x0002,
            cipher: 0x0004,
            preauthHashAlgorithm: 0x0001,
            serverGuid: UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!,
            maxTransactSize: 1_048_576,
            maxReadSize: 2_097_152,
            maxWriteSize: 4_194_304
        )

        let object = try jsonObject(SMBCLIOutput.jsonData(for: probe))

        XCTAssertEqual(object["dialect"] as? String, "0x0311")
        XCTAssertEqual(object["signingRequired"] as? Bool, true)
        XCTAssertEqual(object["signingAlgorithm"] as? String, "0x0002")
        XCTAssertEqual(object["cipher"] as? String, "0x0004")
        XCTAssertEqual(object["preauthHashAlgorithm"] as? String, "0x0001")
        XCTAssertEqual(object["serverGuid"] as? String, "00112233-4455-6677-8899-AABBCCDDEEFF")
        XCTAssertEqual(object["maxTransactSize"] as? Int, 1_048_576)
        XCTAssertEqual(object["maxReadSize"] as? Int, 2_097_152)
        XCTAssertEqual(object["maxWriteSize"] as? Int, 4_194_304)
    }

    func testHexPadsToWidthAndKeepsTheFullWidthOfA64BitValue() {
        XCTAssertEqual(SMBCLIOutput.hex(UInt32(0x22), width: 8), "0x00000022")
        XCTAssertEqual(SMBCLIOutput.hex(UInt64.max, width: 16), "0xffffffffffffffff")
        XCTAssertEqual(SMBCLIOutput.hex(UInt64(0x1_0000_0001), width: 8), "0x100000001")
    }

    func testDirectoryEntriesJSONShape() throws {
        let entries = [
            SMBDirectoryEntry(name: "docs", fileSize: 0, isDirectory: true, attributes: 0x0000_0010),
            SMBDirectoryEntry(name: "readme.txt", fileSize: 42, isDirectory: false, attributes: 0x0000_0020)
        ]

        let array = try jsonArray(SMBCLIOutput.jsonData(for: entries))

        XCTAssertEqual(array.count, 2)
        XCTAssertEqual(array[0]["name"] as? String, "docs")
        XCTAssertEqual(array[0]["size"] as? Int, 0)
        XCTAssertEqual(array[0]["isDirectory"] as? Bool, true)
        XCTAssertEqual(array[0]["attributes"] as? String, "0x00000010")
        XCTAssertEqual(array[1]["name"] as? String, "readme.txt")
        XCTAssertEqual(array[1]["size"] as? Int, 42)
        XCTAssertEqual(array[1]["isDirectory"] as? Bool, false)
        XCTAssertEqual(array[1]["attributes"] as? String, "0x00000020")
    }

    func testStatJSONUsesISO8601Dates() throws {
        let date = Date(timeIntervalSince1970: 1_704_067_200.125)
        let stat = SMBFileStat(
            size: 123,
            modifiedTime: date,
            isDirectory: false,
            attributes: 0x0000_0080,
            allocationSize: 4096,
            creationTime: date,
            lastAccessTime: date,
            changeTime: date
        )

        let object = try jsonObject(SMBCLIOutput.jsonData(for: stat))

        XCTAssertEqual(object["size"] as? Int, 123)
        XCTAssertEqual(object["allocationSize"] as? Int, 4096)
        XCTAssertEqual(object["isDirectory"] as? Bool, false)
        XCTAssertEqual(object["attributes"] as? String, "0x00000080")
        XCTAssertEqual(object["creationTime"] as? String, "2024-01-01T00:00:00.125Z")
        XCTAssertEqual(object["lastAccessTime"] as? String, "2024-01-01T00:00:00.125Z")
        XCTAssertEqual(object["modifiedTime"] as? String, "2024-01-01T00:00:00.125Z")
        XCTAssertEqual(object["changeTime"] as? String, "2024-01-01T00:00:00.125Z")
    }

    func testStatJSONIncludesReparseTagWhenPresent() throws {
        let stat = SMBFileStat(
            size: 0,
            modifiedTime: nil,
            isDirectory: false,
            attributes: SMBFileAttributes.reparsePoint,
            reparseTag: SMBReparseTags.symlink
        )

        let object = try jsonObject(SMBCLIOutput.jsonData(for: stat))

        XCTAssertEqual(object["reparseTag"] as? String, "0xa000000c")
        XCTAssertEqual(object["reparseKind"] as? String, "symlink")
    }

    func testStatJSONOmitsReparseFieldsWhenAbsent() throws {
        let stat = SMBFileStat(
            size: 0,
            modifiedTime: nil,
            isDirectory: false,
            attributes: SMBFileAttributes.normal
        )

        let object = try jsonObject(SMBCLIOutput.jsonData(for: stat))

        XCTAssertNil(object["reparseTag"])
        XCTAssertNil(object["reparseKind"])
    }

    func testReparsePointJSONShape() throws {
        let reparsePoint = SMBReparsePoint(
            tag: SMBReparseTags.symlink,
            substituteName: "\\??\\C:\\target.txt",
            printName: "target.txt",
            flags: 1,
            rawData: [0xde, 0xad]
        )

        let object = try jsonObject(SMBCLIOutput.jsonData(for: reparsePoint))

        XCTAssertEqual(object["tag"] as? String, "0xa000000c")
        XCTAssertEqual(object["kind"] as? String, "symlink")
        XCTAssertEqual(object["substituteName"] as? String, "\\??\\C:\\target.txt")
        XCTAssertEqual(object["printName"] as? String, "target.txt")
        XCTAssertEqual(object["flags"] as? String, "0x00000001")
    }

    func testSharesJSONShape() throws {
        let shares = [
            SMBShareInfo(name: "public", type: 0x0000_0000, comment: "Public files"),
            SMBShareInfo(name: "ipc$", type: nil, comment: nil)
        ]

        let array = try jsonArray(SMBCLIOutput.jsonData(for: shares))

        XCTAssertEqual(array.count, 2)
        XCTAssertEqual(array[0]["name"] as? String, "public")
        XCTAssertEqual(array[0]["type"] as? String, "0x00000000")
        XCTAssertEqual(array[0]["comment"] as? String, "Public files")
        XCTAssertEqual(array[1]["name"] as? String, "ipc$")
        XCTAssertNil(array[1]["type"])
        XCTAssertNil(array[1]["comment"])
    }

    func testVolumeInfoJSONShape() throws {
        let info = SMBVolumeInfo(
            totalBytes: 409_600,
            availableBytes: 102_400,
            filesystemName: "NTFS",
            volumeLabel: "DATA",
            maxComponentLength: 255,
            filesystemAttributes: 0x0000_0003,
            volumeSerialNumber: 0x1234_abcd
        )

        let object = try jsonObject(SMBCLIOutput.jsonData(for: info))

        XCTAssertEqual(object["totalBytes"] as? Int, 409_600)
        XCTAssertEqual(object["usedBytes"] as? Int, 307_200)
        XCTAssertEqual(object["availableBytes"] as? Int, 102_400)
        XCTAssertEqual(object["filesystemName"] as? String, "NTFS")
        XCTAssertEqual(object["volumeLabel"] as? String, "DATA")
        XCTAssertEqual(object["maxComponentLength"] as? Int, 255)
        XCTAssertEqual(object["filesystemAttributes"] as? String, "0x00000003")
        XCTAssertEqual(object["volumeSerialNumber"] as? Int, 0x1234_abcd)
    }

    func testSecurityInfoJSONShape() throws {
        let info = SMBSecurityInfo(
            ownerSID: "S-1-5-32-544",
            groupSID: "S-1-5-32-545",
            dacl: [
                SMBAccessControlEntry(type: 0, flags: 0x10, accessMask: 0x001f_01ff, trusteeSID: "S-1-1-0")
            ],
            controlFlags: 0x8004
        )

        let object = try jsonObject(SMBCLIOutput.jsonData(for: info))

        XCTAssertEqual(object["ownerSID"] as? String, "S-1-5-32-544")
        XCTAssertEqual(object["groupSID"] as? String, "S-1-5-32-545")
        XCTAssertEqual(object["controlFlags"] as? String, "0x8004")
        let dacl = try XCTUnwrap(object["dacl"] as? [[String: Any]])
        XCTAssertEqual(dacl.count, 1)
        XCTAssertEqual(dacl[0]["type"] as? Int, 0)
        XCTAssertEqual(dacl[0]["flags"] as? String, "0x10")
        XCTAssertEqual(dacl[0]["accessMask"] as? String, "0x001f01ff")
        XCTAssertEqual(dacl[0]["trusteeSID"] as? String, "S-1-1-0")
    }

    func testSecurityInfoJSONCanResolveWellKnownSIDs() throws {
        let info = SMBSecurityInfo(
            ownerSID: "S-1-5-32-544",
            groupSID: "S-1-5-21-1000",
            dacl: [
                SMBAccessControlEntry(type: 0, flags: 0, accessMask: 0x001f_01ff, trusteeSID: "S-1-1-0")
            ],
            controlFlags: 0x8004
        )

        let object = try jsonObject(SMBCLIOutput.jsonData(for: info, resolveSIDs: true))

        XCTAssertEqual(object["ownerName"] as? String, "BUILTIN\\Administrators")
        XCTAssertNil(object["groupName"] as? String)
        let dacl = try XCTUnwrap(object["dacl"] as? [[String: Any]])
        XCTAssertEqual(dacl[0]["trusteeName"] as? String, "Everyone")
    }

    func testSecurityInfoJSONPrefersLSARPCResolvedNames() throws {
        let info = SMBSecurityInfo(
            ownerSID: "S-1-5-21-1-2-3-1000",
            groupSID: "S-1-5-21-1-2-3-513",
            dacl: [
                SMBAccessControlEntry(type: 0, flags: 0, accessMask: 0x001f_01ff, trusteeSID: "S-1-1-0")
            ],
            controlFlags: 0x8004
        )
        let resolved = [
            "S-1-5-21-1-2-3-1000": "WORKGROUP\\alice",
            // Resolved map wins over the well-known table when both could match.
            "S-1-1-0": "EVERYONE\\override"
        ]

        let object = try jsonObject(SMBCLIOutput.jsonData(for: info, resolveSIDs: true, resolvedNames: resolved))

        XCTAssertEqual(object["ownerName"] as? String, "WORKGROUP\\alice")
        XCTAssertNil(object["groupName"] as? String)
        let dacl = try XCTUnwrap(object["dacl"] as? [[String: Any]])
        XCTAssertEqual(dacl[0]["trusteeName"] as? String, "EVERYONE\\override")
    }

    func testChangeNotifyJSONShapes() throws {
        let event = SMBChangeNotifyEvent.changes([
            SMBFileChange(action: .added, name: "new.txt"),
            SMBFileChange(action: .renamedNewName, name: "renamed.txt")
        ])

        let object = try jsonObject(SMBCLIOutput.jsonData(for: event))

        XCTAssertEqual(object["type"] as? String, "changes")
        let changes = try XCTUnwrap(object["changes"] as? [[String: Any]])
        XCTAssertEqual(changes[0]["action"] as? String, "added")
        XCTAssertEqual(changes[0]["name"] as? String, "new.txt")
        XCTAssertEqual(changes[1]["action"] as? String, "renamedNewName")
        XCTAssertEqual(changes[1]["name"] as? String, "renamed.txt")

        let overflow = try jsonObject(SMBCLIOutput.jsonData(for: SMBChangeNotifyEvent.overflow))
        XCTAssertEqual(overflow["type"] as? String, "overflow")
        XCTAssertEqual(overflow["rescanRequired"] as? Bool, true)
    }

    func testSMBErrorExitCodeMapping() {
        XCTAssertEqual(SMBCLIExitCode.code(for: .logonFailure(status: 0, operation: "SESSION_SETUP")), 3)
        XCTAssertEqual(SMBCLIExitCode.code(for: .accessDenied(status: 0, operation: "CREATE")), 3)
        XCTAssertEqual(SMBCLIExitCode.code(for: .notFound(status: 0, operation: "CREATE")), 4)
        XCTAssertEqual(SMBCLIExitCode.code(for: .connectionLost(operation: "READ")), 5)
        XCTAssertEqual(SMBCLIExitCode.code(for: .transport("connection refused")), 5)
        XCTAssertEqual(SMBCLIExitCode.code(for: .networkNameDeleted(status: 0, operation: "TREE_CONNECT")), 5)
        XCTAssertEqual(SMBCLIExitCode.code(for: .unsupported(status: 0, operation: "NEGOTIATE")), 1)
        XCTAssertEqual(SMBCLIExitCode.code(for: .protocolError("bad packet")), 1)
        XCTAssertEqual(SMBCLIExitCode.code(for: .invalidRecursion("destination is inside source directory")), 1)
    }

    private func jsonObject(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func jsonArray(_ data: Data) throws -> [[String: Any]] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }
}
