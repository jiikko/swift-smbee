import Foundation
import XCTest
@testable import SMBee

final class SMBFileInfoCodecTests: SMBeeTestCase, SMBeeTestHelpers {
    func testSetSecurityDescriptorOwnerGroupOnlyRequest() throws {
        // Owner/group-only write: AdditionalInformation = OWNER|GROUP (no DACL bit) and
        // the descriptor control flags must not claim DACLPresent.
        let fileId: [UInt8] = Array(repeating: 0xab, count: 16)
        let request = try SMB2SetInfo.encodeSecurityDescriptorRequest(
            messageId: 9,
            sessionId: 1,
            treeId: 2,
            fileId: fileId,
            ownerSID: "S-1-5-21-1-2-3-1000",
            groupSID: "S-1-5-21-1-2-3-513",
            dacl: nil
        )
        // AdditionalInformation offset: header(64) + StructureSize(2)+InfoType(1)+Class(1)+
        // BufferLength(4)+BufferOffset(2)+Reserved(2) = 76.
        XCTAssertEqual(
            readUInt32LE(request, at: 64 + 12),
            SMB2SecurityInformation.owner | SMB2SecurityInformation.group
        )

        let descriptor = try SMB2SetInfo.encodeSecurityDescriptor(
            ownerSID: "S-1-5-21-1-2-3-1000",
            groupSID: nil,
            dacl: nil
        )
        XCTAssertEqual(readUInt16LE(descriptor, at: 2) & 0x0004, 0, "DACLPresent must not be set for owner-only descriptor")
        XCTAssertNotEqual(readUInt32LE(descriptor, at: 4), 0, "owner offset must be set")
        XCTAssertEqual(readUInt32LE(descriptor, at: 8), 0, "group offset must be zero")
        XCTAssertEqual(readUInt32LE(descriptor, at: 16), 0, "DACL offset must be zero")

        XCTAssertThrowsError(
            try SMB2SetInfo.encodeSecurityDescriptorRequest(
                messageId: 9, sessionId: 1, treeId: 2, fileId: fileId,
                ownerSID: nil, groupSID: nil, dacl: nil
            )
        )
    }

    func testCanonicallyOrderedPutsExplicitDenyFirstAndKeepsInheritedOrder() {
        func ace(_ type: UInt8, inherited: Bool = false, _ sid: String) -> SMBAccessControlEntry {
            SMBAccessControlEntry(type: type, flags: inherited ? 0x10 | 0x01 : 0x01, accessMask: 1, trusteeSID: sid)
        }
        let given = [
            ace(0x00, inherited: true, "inherited-allow"),
            ace(0x00, "allow-1"),
            ace(0x01, inherited: true, "inherited-deny"),
            ace(0x01, "deny-1"),
            ace(0x05, "allow-object"),
            ace(0x06, "deny-object"),
            ace(0x0A, "deny-callback"),
            ace(0x0C, "deny-callback-object"),
            ace(0x00, "allow-2")
        ]
        XCTAssertEqual(SMBAccessControlEntry.canonicallyOrdered(given).map(\.trusteeSID), [
            "deny-1", "deny-object", "deny-callback", "deny-callback-object",
            "allow-1", "allow-object", "allow-2",
            "inherited-allow", "inherited-deny"
        ])
        XCTAssertEqual(SMBAccessControlEntry.canonicallyOrdered([]), [])
    }

    /// `setacl --owner` must work with WRITE_OWNER alone, as its help says (issue 181).
    func testSetSecurityCreateRequestAsksOnlyForTheAccessOfWhatIsWritten() throws {
        func access(owner: String? = nil, group: String? = nil, dacl: [SMBAccessControlEntry]? = nil) throws -> UInt32 {
            let information = try SMB2SetInfo.securityAdditionalInformation(ownerSID: owner, groupSID: group, dacl: dacl)
            return SMB2CreateRequest.setSecurity(path: "f", additionalInformation: information).desiredAccess
        }
        let writeDAC: UInt32 = 0x0004_0000
        let writeOwner: UInt32 = 0x0008_0000
        XCTAssertEqual(try access(dacl: []), writeDAC)
        XCTAssertEqual(try access(owner: "S-1-5-32-544"), writeOwner)
        XCTAssertEqual(try access(group: "S-1-5-32-545"), writeOwner)
        XCTAssertEqual(try access(owner: "S-1-5-32-544", dacl: []), writeDAC | writeOwner)
        XCTAssertThrowsError(try access())
    }

    func testQueryDirectoryRequestUsesWildcardSearchPattern() throws {
        let fileId = (0..<16).map(UInt8.init)
        let request = try SMB2QueryDirectory.encodeRequest(
            messageId: 11,
            sessionId: 0x1122_3344,
            treeId: 0x5566_7788,
            fileId: fileId
        )

        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.command, SMB2Commands.queryDirectory)
        XCTAssertEqual(readUInt32LE(request, at: 92), SMB2QueryDirectory.outputBufferSize)
        XCTAssertEqual(header.messageId, 11)
        XCTAssertEqual(header.treeId, 0x5566_7788)
        XCTAssertEqual(header.sessionId, 0x1122_3344)
        XCTAssertEqual(request.count, 98)
        XCTAssertEqual(readUInt16LE(request, at: 64), 33)
        XCTAssertEqual(request[66], 37)
        XCTAssertEqual(request[67], 0x01)
        XCTAssertEqual(readUInt32LE(request, at: 68), 0)
        XCTAssertEqual(Array(request[72..<88]), fileId)
        XCTAssertEqual(readUInt16LE(request, at: 88), 96)
        XCTAssertEqual(readUInt16LE(request, at: 90), 2)
        XCTAssertEqual(readUInt32LE(request, at: 92), SMB2QueryDirectory.outputBufferSize)
        XCTAssertEqual(Array(request[96..<98]), [0x2a, 0x00])
    }

    // MARK: - directoryEntry(matching:) — canonical name 解決 (obaket issue 505)

    func testQueryDirectoryRequestEncodesCustomSearchPattern() throws {
        let fileId = (0..<16).map(UInt8.init)
        let request = try SMB2QueryDirectory.encodeRequest(
            messageId: 11,
            sessionId: 0x1122_3344,
            treeId: 0x5566_7788,
            fileId: fileId,
            searchPattern: "Report.txt"
        )

        // UTF-16LE で pattern を encode し、FileNameLength がバイト数と一致すること
        let expected = "Report.txt".utf16.flatMap { [UInt8($0 & 0xff), UInt8($0 >> 8)] }
        XCTAssertEqual(readUInt16LE(request, at: 90), UInt16(expected.count))
        XCTAssertEqual(Array(request[96..<(96 + expected.count)]), expected)
        XCTAssertEqual(request.count, 96 + expected.count)
    }

    func testQueryDirectoryRequestRejectsEmptySearchPattern() {
        let fileId = (0..<16).map(UInt8.init)
        XCTAssertThrowsError(
            try SMB2QueryDirectory.encodeRequest(
                messageId: 11,
                sessionId: 0x1122_3344,
                treeId: 0x5566_7788,
                fileId: fileId,
                searchPattern: ""
            )
        )
    }

    func testDirectoryEntrySelectionPrefersExactThenCaseInsensitive() {
        func entry(_ name: String) -> SMBDirectoryEntry {
            SMBDirectoryEntry(name: name, fileSize: 0, isDirectory: false, attributes: 0)
        }

        // exact 一致が case-insensitive 一致より優先される
        XCTAssertEqual(
            SMBDirectoryEntrySelection.entry(
                matching: "report.txt",
                from: [entry("Report.txt"), entry("report.txt")]
            )?.name,
            "report.txt"
        )
        // exact が無ければ case-insensitive 一致 (= server の canonical 表記) を返す
        XCTAssertEqual(
            SMBDirectoryEntrySelection.entry(matching: "report.txt", from: [entry("Report.txt")])?.name,
            "Report.txt"
        )
        // wildcard の over-match (別名ファイル) は弾く
        XCTAssertNil(
            SMBDirectoryEntrySelection.entry(matching: "repor?.txt", from: [entry("report.txt")])
        )
        XCTAssertNil(SMBDirectoryEntrySelection.entry(matching: "report.txt", from: []))
    }

    func testDirectoryEntrySelectionDistinguishesNormalizationFormSiblings() {
        func entry(_ name: String) -> SMBDirectoryEntry {
            SMBDirectoryEntry(name: name, fileSize: 0, isDirectory: false, attributes: 0)
        }
        let nfc = "\u{E9}.txt"
        let nfd = "e\u{301}.txt"
        func utf8(_ name: String?) -> [UInt8]? { name.map { Array($0.utf8) } }

        // NFC と NFD の兄弟が並ぶとき (Samba は名前をバイトのまま保存する)、列挙の順に関わらず書いた綴りを返す
        for order in [[nfc, nfd], [nfd, nfc]] {
            let entries = order.map(entry)
            XCTAssertEqual(utf8(SMBDirectoryEntrySelection.entry(matching: nfc, from: entries)?.name), utf8(nfc))
            XCTAssertEqual(utf8(SMBDirectoryEntrySelection.entry(matching: nfd, from: entries)?.name), utf8(nfd))
        }
        // 大文字小文字の違う兄弟しか無いときも、正規化の形が同じ方を先に返す
        let upperNFC = "\u{C9}.txt"
        let upperNFD = "E\u{301}.txt"
        for order in [[upperNFC, upperNFD], [upperNFD, upperNFC]] {
            let entries = order.map(entry)
            XCTAssertEqual(utf8(SMBDirectoryEntrySelection.entry(matching: nfc, from: entries)?.name), utf8(upperNFC))
            XCTAssertEqual(utf8(SMBDirectoryEntrySelection.entry(matching: nfd, from: entries)?.name), utf8(upperNFD))
        }
        // 正規化を同一視し大文字小文字を区別する共有: 小文字の NFD と大文字の NFC が並ぶとき、小文字の NFC で書いた先は小文字の NFD
        for order in [["e\u{301}.txt", upperNFC], [upperNFC, "e\u{301}.txt"]] {
            let entries = order.map(entry)
            XCTAssertEqual(utf8(SMBDirectoryEntrySelection.entry(matching: nfc, from: entries)?.name), utf8(nfd))
        }
        // 名前を正規化して保存する server: 別の形の 1 件しか無ければ、それを保存形として返す
        XCTAssertEqual(utf8(SMBDirectoryEntrySelection.entry(matching: nfd, from: [entry(nfc)])?.name), utf8(nfc))
        XCTAssertEqual(utf8(SMBDirectoryEntrySelection.entry(matching: nfd, from: [entry(upperNFC)])?.name), utf8(upperNFC))
    }

    func testQueryDirectoryResponseDropsDotEntriesForRecursiveDeleteWalks() throws {
        var response = try SMB2Header(command: SMB2Commands.queryDirectory, messageId: 11).encode()
        let payload = SMBTestWire.makeDirectoryEntry(name: ".", isDirectory: true, nextOffset: 112)
            + SMBTestWire.makeDirectoryEntry(name: "..", isDirectory: true, nextOffset: 112)
            + SMBTestWire.makeDirectoryEntry(name: "child.txt", isDirectory: false, fileSize: 7, nextOffset: 0)
        response.append(contentsOf: Array(repeating: UInt8(0), count: 8))
        writeUInt16LE(9, to: &response, at: 64)
        writeUInt16LE(72, to: &response, at: 66)
        writeUInt32LE(UInt32(payload.count), to: &response, at: 68)
        response.append(contentsOf: payload)

        XCTAssertEqual(
            try SMB2QueryDirectory.decodeResponse(response).entries,
            [SMBDirectoryEntry(name: "child.txt", fileSize: 7, isDirectory: false, attributes: 0x80)]
        )
    }

    func testQueryDirectoryResponsePreservesFileAttributes() throws {
        var response = try SMB2Header(command: SMB2Commands.queryDirectory, messageId: 11).encode()
        let payload = SMBTestWire.makeDirectoryEntry(name: "hidden.txt", isDirectory: false, fileSize: 7, nextOffset: 0, attributes: 0x82)
        response.append(contentsOf: Array(repeating: UInt8(0), count: 8))
        writeUInt16LE(9, to: &response, at: 64)
        writeUInt16LE(72, to: &response, at: 66)
        writeUInt32LE(UInt32(payload.count), to: &response, at: 68)
        response.append(contentsOf: payload)

        let entries = try SMB2QueryDirectory.decodeResponse(response).entries
        XCTAssertEqual(entries.first?.attributes, 0x82)
        XCTAssertEqual(entries.first?.isDirectory, false)
    }

    func testQueryDirectoryResponsePreservesFileIdAndReparsePoint() throws {
        var response = try SMB2Header(command: SMB2Commands.queryDirectory, messageId: 11).encode()
        let payload = SMBTestWire.makeDirectoryEntry(
            name: "link",
            isDirectory: true,
            fileSize: 0,
            nextOffset: 0,
            attributes: SMBFileAttributes.directory | SMBFileAttributes.reparsePoint,
            fileId: 0x0102_0304_0506_0708
        )
        response.append(contentsOf: Array(repeating: UInt8(0), count: 8))
        writeUInt16LE(9, to: &response, at: 64)
        writeUInt16LE(72, to: &response, at: 66)
        writeUInt32LE(UInt32(payload.count), to: &response, at: 68)
        response.append(contentsOf: payload)

        let entry = try XCTUnwrap(SMB2QueryDirectory.decodeResponse(response).entries.first)

        XCTAssertEqual(entry.fileId, 0x0102_0304_0506_0708)
        XCTAssertTrue(entry.isReparsePoint)
    }

    func testQueryDirectoryResponseDecodesTimestamps() throws {
        var response = try SMB2Header(command: SMB2Commands.queryDirectory, messageId: 11).encode()
        let payload = SMBTestWire.makeDirectoryEntry(
            name: "dated.txt",
            isDirectory: false,
            fileSize: 7,
            nextOffset: 0,
            creationTime: 116_444_736_010_000_000,
            lastWriteTime: 116_444_736_020_000_000
        )
        response.append(contentsOf: Array(repeating: UInt8(0), count: 8))
        writeUInt16LE(9, to: &response, at: 64)
        writeUInt16LE(72, to: &response, at: 66)
        writeUInt32LE(UInt32(payload.count), to: &response, at: 68)
        response.append(contentsOf: payload)

        let entry = try XCTUnwrap(SMB2QueryDirectory.decodeResponse(response).entries.first)

        XCTAssertEqual(entry.creationTime, Date(timeIntervalSince1970: 1))
        XCTAssertEqual(entry.modifiedTime, Date(timeIntervalSince1970: 2))
    }

    func testQueryDirectoryResponseTreatsZeroTimestampsAsNil() throws {
        var response = try SMB2Header(command: SMB2Commands.queryDirectory, messageId: 11).encode()
        let payload = SMBTestWire.makeDirectoryEntry(name: "undated.txt", isDirectory: false, fileSize: 7, nextOffset: 0)
        response.append(contentsOf: Array(repeating: UInt8(0), count: 8))
        writeUInt16LE(9, to: &response, at: 64)
        writeUInt16LE(72, to: &response, at: 66)
        writeUInt32LE(UInt32(payload.count), to: &response, at: 68)
        response.append(contentsOf: payload)

        let entry = try XCTUnwrap(SMB2QueryDirectory.decodeResponse(response).entries.first)

        XCTAssertNil(entry.creationTime)
        XCTAssertNil(entry.modifiedTime)
    }

    func testQueryDirectoryResponseRejectsInvalidNextEntryOffset() throws {
        var response = try SMB2Header(command: SMB2Commands.queryDirectory, messageId: 11).encode()
        let payload = SMBTestWire.makeDirectoryEntry(name: "child", isDirectory: true, nextOffset: 1)
        response.append(contentsOf: Array(repeating: UInt8(0), count: 8))
        writeUInt16LE(9, to: &response, at: 64)
        writeUInt16LE(72, to: &response, at: 66)
        writeUInt32LE(UInt32(payload.count), to: &response, at: 68)
        response.append(contentsOf: payload)

        XCTAssertThrowsError(try SMB2QueryDirectory.decodeResponse(response)) { error in
            XCTAssertEqual(error as? SMBCodecError, .truncated)
        }
    }

    func testQueryInfoRequestUsesFileNetworkOpenInformationAndOneByteBuffer() throws {
        let fileId = (0..<16).map(UInt8.init)
        let request = try SMB2QueryInfo.encodeRequest(
            messageId: 12,
            sessionId: 0x1122_3344,
            treeId: 0x5566_7788,
            fileId: fileId
        )

        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.command, SMB2Commands.queryInfo)
        XCTAssertEqual(header.messageId, 12)
        XCTAssertEqual(header.treeId, 0x5566_7788)
        XCTAssertEqual(header.sessionId, 0x1122_3344)
        XCTAssertEqual(request.count, 105)
        XCTAssertEqual(readUInt16LE(request, at: 64), 41)
        XCTAssertEqual(request[66], 0x01)
        XCTAssertEqual(request[67], 34)
        XCTAssertEqual(readUInt32LE(request, at: 68), 65_536)
        XCTAssertEqual(readUInt16LE(request, at: 72), 104)
        XCTAssertEqual(readUInt16LE(request, at: 74), 0)
        XCTAssertEqual(readUInt32LE(request, at: 76), 0)
        XCTAssertEqual(readUInt32LE(request, at: 80), 0)
        XCTAssertEqual(readUInt32LE(request, at: 84), 0)
        XCTAssertEqual(Array(request[88..<104]), fileId)
        XCTAssertEqual(request[104], 0)
    }

    func testQueryInfoRequestCanUseFilesystemInfoClass() throws {
        let fileId = (0..<16).map(UInt8.init)
        let request = try SMB2QueryInfo.encodeRequest(
            messageId: 12,
            sessionId: 0x1122_3344,
            treeId: 0x5566_7788,
            fileId: fileId,
            infoType: SMB2QueryInfo.infoTypeFilesystem,
            fileInfoClass: SMB2QueryInfo.fileFsFullSizeInformation
        )

        XCTAssertEqual(request[66], 0x02)
        XCTAssertEqual(request[67], 7)
        XCTAssertEqual(readUInt32LE(request, at: 68), 65_536)
        XCTAssertEqual(readUInt16LE(request, at: 72), 104)
        XCTAssertEqual(readUInt16LE(request, at: 74), 0)
        XCTAssertEqual(Array(request[88..<104]), fileId)
        XCTAssertEqual(request[104], 0)
    }

    func testQueryInfoRequestCanSetAdditionalInformation() throws {
        let fileId = (0..<16).map(UInt8.init)
        let request = try SMB2QueryInfo.encodeRequest(
            messageId: 12,
            sessionId: 0x1122_3344,
            treeId: 0x5566_7788,
            fileId: fileId,
            infoType: SMB2SecurityInformation.infoType,
            fileInfoClass: 0,
            additionalInformation: SMB2SecurityInformation.owner | SMB2SecurityInformation.group | SMB2SecurityInformation.dacl
        )

        XCTAssertEqual(request[66], 0x03)
        XCTAssertEqual(request[67], 0)
        XCTAssertEqual(readUInt32LE(request, at: 80), 0x0000_0007)
        XCTAssertEqual(readUInt32LE(request, at: 84), 0)
        XCTAssertEqual(Array(request[88..<104]), fileId)
    }

    func testQueryInfoRequestCanUseFileAttributeTagInformation() throws {
        let fileId = (0..<16).map(UInt8.init)
        let request = try SMB2QueryInfo.encodeRequest(
            messageId: 12,
            sessionId: 0x1122_3344,
            treeId: 0x5566_7788,
            fileId: fileId,
            fileInfoClass: SMB2QueryInfo.fileAttributeTagInformation,
            outputBufferLength: 8
        )

        XCTAssertEqual(request[66], SMB2QueryInfo.infoTypeFile)
        XCTAssertEqual(request[67], 35)
        XCTAssertEqual(readUInt32LE(request, at: 68), 8)
        XCTAssertEqual(Array(request[88..<104]), fileId)
    }

    func testQueryInfoResponsePreservesFileAttributes() throws {
        let response = try smb2QueryInfoResponse(size: 7, messageId: 12, treeId: 0x3344, attributes: 0x82)

        let stat = try SMB2QueryInfo.decodeNetworkOpenInformation(response)

        XCTAssertEqual(stat.size, 7)
        XCTAssertEqual(stat.attributes, 0x82)
        XCTAssertFalse(stat.isDirectory)
    }

    func testQueryInfoResponseDecodesAllBasicTimes() throws {
        let response = try smb2QueryInfoResponse(
            size: 7,
            messageId: 12,
            treeId: 0x3344,
            creationTime: 116_444_736_010_000_000,
            lastAccessTime: 116_444_736_020_000_000,
            lastWriteTime: 116_444_736_030_000_000,
            changeTime: 116_444_736_040_000_000,
            attributes: SMBFileAttributes.reparsePoint
        )

        let stat = try SMB2QueryInfo.decodeNetworkOpenInformation(response)

        XCTAssertEqual(stat.creationTime?.timeIntervalSince1970, 1)
        XCTAssertEqual(stat.lastAccessTime?.timeIntervalSince1970, 2)
        XCTAssertEqual(stat.modifiedTime?.timeIntervalSince1970, 3)
        XCTAssertEqual(stat.changeTime?.timeIntervalSince1970, 4)
        XCTAssertTrue(stat.isReparsePoint)
    }

    func testFileAttributeTagInformationDecodesReparseTagFixture() throws {
        var payload = Array(repeating: UInt8(0), count: 8)
        writeUInt32LE(SMBFileAttributes.reparsePoint, to: &payload, at: 0)
        writeUInt32LE(SMBReparseTags.symlink, to: &payload, at: 4)

        let info = try SMB2QueryInfo.decodeAttributeTagInformation(smb2QueryInfoResponse(payload: payload))

        XCTAssertEqual(info.attributes, SMBFileAttributes.reparsePoint)
        XCTAssertEqual(info.reparseTag, 0xa000_000c)
        XCTAssertEqual(SMBReparseKind(tag: info.reparseTag), .symlink)
    }

    func testFileAttributeTagInformationRejectsTruncatedPayload() throws {
        let payload = Array(repeating: UInt8(0), count: 7)

        XCTAssertThrowsError(try SMB2QueryInfo.decodeAttributeTagInformation(smb2QueryInfoResponse(payload: payload))) { error in
            XCTAssertEqual(error as? SMBCodecError, .truncated)
        }
    }

    func testReparseKindMapsKnownAndUnknownTags() {
        XCTAssertEqual(SMBReparseKind(tag: SMBReparseTags.symlink), .symlink)
        XCTAssertEqual(SMBReparseKind(tag: SMBReparseTags.mountPoint), .mountPoint)
        XCTAssertEqual(SMBReparseKind(tag: SMBReparseTags.dfs), .dfs)
        XCTAssertEqual(SMBReparseKind(tag: SMBReparseTags.nfs), .nfs)
        XCTAssertEqual(SMBReparseKind(tag: 0x1234_5678), .other(0x1234_5678))
        XCTAssertNil(SMBFileStat(size: 0, modifiedTime: nil, isDirectory: false).reparseKind)
    }

    func testWellKnownSIDResolverMapsCommonSIDs() {
        XCTAssertEqual(SMBWellKnownSID.name(for: "S-1-1-0"), "Everyone")
        XCTAssertEqual(SMBWellKnownSID.name(for: "S-1-5-32-544"), "BUILTIN\\Administrators")
        XCTAssertNil(SMBWellKnownSID.name(for: "S-1-5-21-1000-1001-1002"))
    }

    func testFileFsFullSizeInformationDecodesByteCountsFromFixture() throws {
        var payload = Array(repeating: UInt8(0), count: 32)
        writeUInt64LE(100, to: &payload, at: 0)
        writeUInt64LE(25, to: &payload, at: 8)
        writeUInt64LE(20, to: &payload, at: 16)
        writeUInt32LE(8, to: &payload, at: 24)
        writeUInt32LE(512, to: &payload, at: 28)

        let info = try SMB2QueryInfo.decodeFullSizeInformation(smb2QueryInfoResponse(payload: payload))

        XCTAssertEqual(info.totalBytes, 409_600)
        XCTAssertEqual(info.availableBytes, 102_400)
    }

    func testFileFsFullSizeInformationRefusesNegativeOrOverflowingCounts() throws {
        func payload(total: UInt64, available: UInt64, sectorsPerUnit: UInt32 = 8, bytesPerSector: UInt32 = 512) -> [UInt8] {
            var bytes = Array(repeating: UInt8(0), count: 32)
            writeUInt64LE(total, to: &bytes, at: 0)
            writeUInt64LE(available, to: &bytes, at: 8)
            writeUInt32LE(sectorsPerUnit, to: &bytes, at: 24)
            writeUInt32LE(bytesPerSector, to: &bytes, at: 28)
            return bytes
        }
        // 4096 bytes per allocation unit: 2^52 units are exactly 2^64 bytes, one unit fewer still fits.
        let fits: UInt64 = (1 << 52) - 1
        let info = try SMB2QueryInfo.decodeFullSizeInformation(smb2QueryInfoResponse(payload: payload(total: fits, available: fits)))
        XCTAssertEqual(info.totalBytes, fits * 4096)
        XCTAssertEqual(info.availableBytes, fits * 4096)

        for (total, available, field) in [(UInt64(1) << 52, fits, "TotalAllocationUnits"), (fits, UInt64(1) << 52, "CallerAvailableAllocationUnits")] {
            XCTAssertThrowsError(
                try SMB2QueryInfo.decodeFullSizeInformation(smb2QueryInfoResponse(payload: payload(total: total, available: available)))
            ) { error in
                XCTAssertEqual(
                    error as? SMBCodecError,
                    .invalidValue("FILE_FS_FULL_SIZE_INFORMATION \(field) x bytes per allocation unit exceeds UInt64")
                )
            }
        }

        // One byte per unit: a count with the top bit set fits UInt64 but is negative as the signed field the spec declares.
        let negative = UInt64(Int64.max) + 1
        for (total, available, field) in [(negative, 0, "TotalAllocationUnits"), (0, negative, "CallerAvailableAllocationUnits")] {
            XCTAssertThrowsError(try SMB2QueryInfo.decodeFullSizeInformation(smb2QueryInfoResponse(
                payload: payload(total: total, available: available, sectorsPerUnit: 1, bytesPerSector: 1)
            ))) { error in
                XCTAssertEqual(error as? SMBCodecError, .invalidValue("FILE_FS_FULL_SIZE_INFORMATION \(field) is negative"))
            }
        }
        let largest = try SMB2QueryInfo.decodeFullSizeInformation(smb2QueryInfoResponse(
            payload: payload(total: UInt64(Int64.max), available: 0, sectorsPerUnit: 1, bytesPerSector: 1)
        ))
        XCTAssertEqual(largest.totalBytes, UInt64(Int64.max))
    }

    func testFileFsAttributeInformationDecodesUTF16NameFromFixture() throws {
        var payload = Array(repeating: UInt8(0), count: 12)
        let name = NTLM.utf16le("NTFS")
        writeUInt32LE(0x0000_0003, to: &payload, at: 0)
        writeUInt32LE(255, to: &payload, at: 4)
        writeUInt32LE(UInt32(name.count), to: &payload, at: 8)
        payload.append(contentsOf: name)

        let info = try SMB2QueryInfo.decodeAttributeInformation(smb2QueryInfoResponse(payload: payload))

        XCTAssertEqual(info.filesystemAttributes, 0x0000_0003)
        XCTAssertEqual(info.maxComponentLength, 255)
        XCTAssertEqual(info.filesystemName, "NTFS")
    }

    func testFileFsVolumeInformationDecodesUTF16LabelFromFixture() throws {
        var payload = Array(repeating: UInt8(0), count: 18)
        let label = NTLM.utf16le("DATA")
        writeUInt64LE(116_444_736_010_000_000, to: &payload, at: 0)
        writeUInt32LE(0x1234_abcd, to: &payload, at: 8)
        writeUInt32LE(UInt32(label.count), to: &payload, at: 12)
        payload[16] = 1
        payload[17] = 0
        payload.append(contentsOf: label)

        let info = try SMB2QueryInfo.decodeVolumeInformation(smb2QueryInfoResponse(payload: payload))

        XCTAssertEqual(info.volumeSerialNumber, 0x1234_abcd)
        XCTAssertEqual(info.volumeLabel, "DATA")
    }

    func testFileFsVolumeInformationRefusesALabelWithAnOddByteLength() {
        var payload = Array(repeating: UInt8(0), count: 18)
        let label = Array(NTLM.utf16le("DATA").dropLast())
        writeUInt32LE(UInt32(label.count), to: &payload, at: 12)
        payload.append(contentsOf: label)

        XCTAssertThrowsError(try SMB2QueryInfo.decodeVolumeInformation(smb2QueryInfoResponse(payload: payload))) { error in
            guard case SMBCodecError.invalidValue = error else {
                return XCTFail("expected invalidValue, got \(error)")
            }
        }
    }

    func testSecurityDescriptorDecodesOwnerGroupAndDACLFromFixture() throws {
        var payload = Array(repeating: UInt8(0), count: 20)
        let ownerSIDOffset = payload.count
        payload.append(contentsOf: sidBytes(authority: 5, subAuthorities: [32, 544]))
        let groupSIDOffset = payload.count
        payload.append(contentsOf: sidBytes(authority: 5, subAuthorities: [32, 545]))
        let daclOffset = payload.count
        let everyoneSID = sidBytes(authority: 1, subAuthorities: [0])
        let userSID = sidBytes(authority: 5, subAuthorities: [21, 1000, 1001, 1002])
        var acl = Array(repeating: UInt8(0), count: 8)
        acl[0] = 2
    writeUInt16LE(UInt16(8 + 8 + everyoneSID.count + 8 + userSID.count), to: &acl, at: 2)
        writeUInt16LE(2, to: &acl, at: 4)
        acl.append(contentsOf: aceBytes(type: 0, flags: 0, accessMask: 0x001f_01ff, sid: everyoneSID))
        acl.append(contentsOf: aceBytes(type: 1, flags: 0x10, accessMask: 0x0001_0000, sid: userSID))
        payload.append(contentsOf: acl)

        payload[0] = 1
        writeUInt16LE(0x8004, to: &payload, at: 2)
        writeUInt32LE(UInt32(ownerSIDOffset), to: &payload, at: 4)
        writeUInt32LE(UInt32(groupSIDOffset), to: &payload, at: 8)
        writeUInt32LE(UInt32(daclOffset), to: &payload, at: 16)

        let info = try SMB2QueryInfo.decodeSecurityInfo(smb2QueryInfoResponse(payload: payload))

        XCTAssertEqual(info.ownerSID, "S-1-5-32-544")
        XCTAssertEqual(info.groupSID, "S-1-5-32-545")
        XCTAssertEqual(info.controlFlags, 0x8004)
        XCTAssertEqual(info.dacl?.count, 2)
        XCTAssertEqual(info.dacl?[0], SMBAccessControlEntry(type: 0, flags: 0, accessMask: 0x001f_01ff, trusteeSID: "S-1-1-0"))
        XCTAssertEqual(info.dacl?[1], SMBAccessControlEntry(type: 1, flags: 0x10, accessMask: 0x0001_0000, trusteeSID: "S-1-5-21-1000-1001-1002"))
    }

    func testSecurityDescriptorRejectsTruncatedSIDOffset() throws {
        var payload = Array(repeating: UInt8(0), count: 20)
        payload[0] = 1
        writeUInt32LE(128, to: &payload, at: 4)

        XCTAssertThrowsError(try SMB2QueryInfo.decodeSecurityInfo(smb2QueryInfoResponse(payload: payload))) { error in
            XCTAssertEqual(error as? SMBCodecError, .truncated)
        }
    }

    func testSecurityDescriptorSkipsUnknownAceBySize() throws {
        var payload = Array(repeating: UInt8(0), count: 20)
        let daclOffset = payload.count
        var acl = Array(repeating: UInt8(0), count: 8)
        acl[0] = 2
        writeUInt16LE(16, to: &acl, at: 2)
        writeUInt16LE(1, to: &acl, at: 4)
        acl.append(0x05)
        acl.append(0x11)
        acl.append(8)
        acl.append(0)
        acl.append(contentsOf: Array(repeating: UInt8(0), count: 4))
        writeUInt32LE(0x0002_0000, to: &acl, at: 12)
        payload.append(contentsOf: acl)
        payload[0] = 1
        writeUInt32LE(UInt32(daclOffset), to: &payload, at: 16)

        let info = try SMB2QueryInfo.decodeSecurityInfo(smb2QueryInfoResponse(payload: payload))

        XCTAssertEqual(info.dacl, [SMBAccessControlEntry(type: 0x05, flags: 0x11, accessMask: 0x0002_0000, trusteeSID: nil)])
    }

    func testSecuritySIDEncoderMatchesMSDTYPBytes() throws {
        XCTAssertEqual(
            try SMB2SetInfo.encodeSID("S-1-5-32-544"),
            [0x01, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05, 0x20, 0x00, 0x00, 0x00, 0x20, 0x02, 0x00, 0x00]
        )
    }

    func testSecurityDescriptorEncodeRoundTripsThroughDecoder() throws {
        let dacl = [
            SMBAccessControlEntry(type: 0, flags: 0, accessMask: 0x001f_01ff, trusteeSID: "S-1-1-0"),
            SMBAccessControlEntry(type: 1, flags: 0x10, accessMask: 0x0001_0000, trusteeSID: "S-1-5-21-1000-1001-1002")
        ]

        let descriptor = try SMB2SetInfo.encodeSecurityDescriptor(
            ownerSID: "S-1-5-32-544",
            groupSID: "S-1-5-32-545",
            dacl: dacl
        )
        let info = try SMB2QueryInfo.decodeSecurityDescriptor(descriptor)

        XCTAssertEqual(info.ownerSID, "S-1-5-32-544")
        XCTAssertEqual(info.groupSID, "S-1-5-32-545")
        XCTAssertEqual(info.controlFlags, 0x8004)
        XCTAssertEqual(info.dacl, dacl)
    }

    func testSetInfoSecurityRequestUsesSecurityInfoTypeAndDACLAdditionalInformation() throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let request = try SMB2SetInfo.encodeSecurityDescriptorRequest(
            messageId: 7,
            sessionId: 0x1122,
            treeId: 0x3344,
            fileId: fileId,
            ownerSID: nil,
            groupSID: nil,
            dacl: [SMBAccessControlEntry(type: 0, flags: 0, accessMask: 0x001f_01ff, trusteeSID: "S-1-1-0")]
        )

        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.command, SMB2Commands.setInfo)
        XCTAssertEqual(request[66], 0x03)
        XCTAssertEqual(request[67], 0)
        XCTAssertEqual(readUInt16LE(request, at: 72), 96)
        XCTAssertEqual(readUInt32LE(request, at: 76), 0x0000_0004)
        XCTAssertEqual(Array(request[80..<96]), fileId)
        XCTAssertEqual(request[96], 1)
        XCTAssertEqual(readUInt16LE(request, at: 98), 0x8004)
    }

    func testSetSecurityLockoutGuardRejectsEmptyOrDenyOnlyDACLUnlessForced() throws {
        XCTAssertThrowsError(try SMB2SetInfo.validateWritableDACL([], force: false)) { error in
            XCTAssertEqual(error as? SMBCodecError, .invalidValue("refusing to write empty DACL without force"))
        }
        let denyOnly = [SMBAccessControlEntry(type: 1, flags: 0, accessMask: 0x001f_01ff, trusteeSID: "S-1-1-0")]
        XCTAssertThrowsError(try SMB2SetInfo.validateWritableDACL(denyOnly, force: false)) { error in
            XCTAssertEqual(error as? SMBCodecError, .invalidValue("refusing to write DACL without ACCESS_ALLOWED ACE without force"))
        }
        XCTAssertNoThrow(try SMB2SetInfo.validateWritableDACL([], force: true))
        XCTAssertNoThrow(try SMB2SetInfo.validateWritableDACL(denyOnly, force: true))
    }

    func testSetSecurityRejectsACEWithoutTrusteeSID() throws {
        XCTAssertThrowsError(
            try SMB2SetInfo.encodeSecurityDescriptor(
                ownerSID: nil,
                groupSID: nil,
                dacl: [SMBAccessControlEntry(type: 0, flags: 0, accessMask: 1, trusteeSID: nil)],
                force: true
            )
        ) { error in
            XCTAssertEqual(error as? SMBCodecError, .invalidValue("DACL ACE trustee SID is required for SET_SECURITY"))
        }
    }

    func testTreeConnectResponseDecodesSharePolicy() throws {
        let response = try SMBTestWire.smb2TreeConnectResponse(
            treeId: 0x3344,
            shareType: 1,
            shareFlags: SMBTreeConnectConstants.shareFlagEncryptData,
            capabilities: SMBTreeConnectConstants.shareCapDFS,
            maximalAccess: 0x001f_01ff
        )

        let parsed = try SMB2TreeConnect.decodeResponse(response)

        XCTAssertEqual(parsed.treeId, 0x3344)
        XCTAssertEqual(parsed.shareType, 1)
        XCTAssertEqual(parsed.shareFlags, SMBTreeConnectConstants.shareFlagEncryptData)
        XCTAssertEqual(parsed.capabilities, SMBTreeConnectConstants.shareCapDFS)
        XCTAssertTrue(parsed.encryptionRequired)
        XCTAssertEqual(parsed.maximalAccess, 0x001f_01ff)
    }

    func testTreeConnectDFSShareCapabilityDoesNotRequireEncryption() throws {
        let response = try SMBTestWire.smb2TreeConnectResponse(
            treeId: 0x3344,
            shareType: 1,
            shareFlags: 0,
            capabilities: SMBTreeConnectConstants.shareCapDFS,
            maximalAccess: 0x001f_01ff
        )

        let parsed = try SMB2TreeConnect.decodeResponse(response)

        XCTAssertEqual(parsed.capabilities, SMBTreeConnectConstants.shareCapDFS)
        XCTAssertFalse(parsed.encryptionRequired)
    }

    func testSetInfoBasicRequestUsesFileBasicInformation() throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let request = try SMB2SetInfo.encodeBasicInfoRequest(
            messageId: 7,
            sessionId: 0x1122,
            treeId: 0x3344,
            fileId: fileId,
            update: SMBFileMetadataUpdate(
                creationTime: Date(timeIntervalSince1970: 1),
                lastAccessTime: Date(timeIntervalSince1970: 2),
                modifiedTime: Date(timeIntervalSince1970: 3),
                changeTime: Date(timeIntervalSince1970: 4),
                attributes: SMBFileAttributes.hidden | SMBFileAttributes.archive
            )
        )

        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.command, SMB2Commands.setInfo)
        XCTAssertEqual(request[66], 0x01)
        XCTAssertEqual(request[67], 4)
        XCTAssertEqual(readUInt32LE(request, at: 68), 40)
        XCTAssertEqual(readUInt16LE(request, at: 72), 96)
        XCTAssertEqual(Array(request[80..<96]), fileId)
        XCTAssertEqual(readUInt64LE(request, at: 96), 116_444_736_010_000_000)
        XCTAssertEqual(readUInt64LE(request, at: 104), 116_444_736_020_000_000)
        XCTAssertEqual(readUInt64LE(request, at: 112), 116_444_736_030_000_000)
        XCTAssertEqual(readUInt64LE(request, at: 120), 116_444_736_040_000_000)
        XCTAssertEqual(readUInt32LE(request, at: 128), SMBFileAttributes.hidden | SMBFileAttributes.archive)
    }

    func testSetInfoBasicRequestRejectsDatesOutsideFILETIME() throws {
        XCTAssertThrowsError(try SMB2SetInfo.encodeBasicInfoRequest(
            messageId: 1, sessionId: 2, treeId: 3, fileId: Array(repeating: 0, count: 16),
            update: SMBFileMetadataUpdate(creationTime: Date(timeIntervalSince1970: -20_000_000_000), lastAccessTime: nil, modifiedTime: nil, changeTime: nil)
        ))
    }

    func testSetInfoRejectsOutOfRangeFiletimeWithoutTrapping() {
        let fileId = Array(repeating: UInt8(0), count: 16)
        XCTAssertThrowsError(try SMB2SetInfo.encodeBasicInfoRequest(
            messageId: 1, sessionId: 2, treeId: 3, fileId: fileId,
            update: SMBFileMetadataUpdate(creationTime: Date(timeIntervalSince1970: -11_644_473_601))
        ))
        XCTAssertThrowsError(try SMB2SetInfo.encodeBasicInfoRequest(
            messageId: 1, sessionId: 2, treeId: 3, fileId: fileId,
            update: SMBFileMetadataUpdate(creationTime: Date(timeIntervalSince1970: 1e20))
        ))
    }

    func testSetInfoRejectsADateExactlyAtTwoToTheSixtyFourTicks() throws {
        let offsetFrom1601: TimeInterval = 11_644_473_600
        let atLimit = 18_446_744_073_709_551_616.0 / 10_000_000 - offsetFrom1601
        XCTAssertEqual((atLimit + offsetFrom1601) * 10_000_000, 18_446_744_073_709_551_616.0)
        XCTAssertThrowsError(try SMB2SetInfo.encodeBasicInfoRequest(
            messageId: 1, sessionId: 2, treeId: 3, fileId: Array(repeating: 0, count: 16),
            update: SMBFileMetadataUpdate(creationTime: Date(timeIntervalSince1970: atLimit))
        ))
        let belowLimit = atLimit.nextDown
        let request = try SMB2SetInfo.encodeBasicInfoRequest(
            messageId: 1, sessionId: 2, treeId: 3, fileId: Array(repeating: 0, count: 16),
            update: SMBFileMetadataUpdate(creationTime: Date(timeIntervalSince1970: belowLimit))
        )
        XCTAssertEqual(readUInt64LE(request, at: 96), UInt64((belowLimit + offsetFrom1601) * 10_000_000))
    }

    func testQueryDirectoryRequestChargesCreditsForOutputBuffer() throws {
        let request = try SMB2QueryDirectory.encodeRequest(
            messageId: 21,
            sessionId: 0x1122_3344,
            treeId: 0x5566_7788,
            fileId: (0..<16).map(UInt8.init)
        )

        let header = try SMB2Header.decode(request)
        let expected = SMB2Credit.charge(forPayloadLength: UInt64(SMB2QueryDirectory.outputBufferSize))
        XCTAssertGreaterThan(expected, 1)
        XCTAssertEqual(header.creditCharge, expected)
        XCTAssertEqual(header.credits, expected)

        let capped = try SMB2QueryDirectory.encodeRequest(
            messageId: 21,
            sessionId: 0x1122_3344,
            treeId: 0x5566_7788,
            fileId: (0..<16).map(UInt8.init),
            outputBufferLength: 65_536
        )
        let cappedHeader = try SMB2Header.decode(capped)
        XCTAssertEqual(cappedHeader.creditCharge, 1)
        XCTAssertEqual(readUInt32LE(capped, at: 92), 65_536)
    }

    func testSetInfoRenameRequestUsesFileRenameInformationBuffer() throws {
        let fileId = (0..<16).map(UInt8.init)
        let request = try SMB2SetInfo.encodeRenameRequest(
            messageId: 17,
            sessionId: 0x1122_3344,
            treeId: 0x5566_7788,
            fileId: fileId,
            newPath: "\\renamed.txt",
            replaceIfExists: true
        )
        let expectedName = NTLM.utf16le("renamed.txt")

        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.command, SMB2Commands.setInfo)
        XCTAssertEqual(readUInt16LE(request, at: 64), 33)
        XCTAssertEqual(request[66], 0x01)
        XCTAssertEqual(request[67], 10)
        XCTAssertEqual(readUInt32LE(request, at: 68), UInt32(20 + expectedName.count))
        XCTAssertEqual(readUInt16LE(request, at: 72), 96)
        XCTAssertEqual(Array(request[80..<96]), fileId)
        XCTAssertEqual(request[96], 1)
        XCTAssertEqual(Array(request[97..<104]), Array(repeating: 0, count: 7))
        XCTAssertEqual(readUInt64LE(request, at: 104), 0)
        XCTAssertEqual(readUInt32LE(request, at: 112), UInt32(expectedName.count))
        XCTAssertEqual(Array(request[116..<request.count]), expectedName)
    }
}
