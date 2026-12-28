import XCTest
@testable import SMBee

final class SMBRequestCodecTests: SMBeeTestCase, SMBeeTestHelpers {
    func testSMB2HeaderRoundTrip() throws {
        let header = SMB2Header(
            creditCharge: 7,
            status: 0x1122_3344,
            command: 0,
            credits: 9,
            flags: 0x5566_7788,
            nextCommand: 0,
            messageId: 42,
            treeId: 0xaabb_ccdd,
            sessionId: 0x0102_0304_0506_0708,
            signature: Array(0..<16)
        )

        let encoded = try header.encode()
        XCTAssertEqual(encoded.count, 64)
        XCTAssertEqual(try SMB2Header.decode(encoded), header)
    }

    func testSMB2EchoRequestAndResponseShape() throws {
        let request = try SMB2Echo.encodeRequest(messageId: 21, sessionId: 0x1122_3344)

        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.command, SMB2Commands.echo)
        XCTAssertEqual(header.messageId, 21)
        XCTAssertEqual(header.sessionId, 0x1122_3344)
        XCTAssertEqual(readUInt16LE(request, at: 64), 4)
        XCTAssertEqual(readUInt16LE(request, at: 66), 0)

        var response = try SMB2Header(command: SMB2Commands.echo, messageId: 21, sessionId: 0x1122_3344).encode()
        response.append(contentsOf: [4, 0, 0, 0])
        XCTAssertNoThrow(try SMB2Echo.decodeResponse(response))
    }

    func testEncoderRejectsOversizedVariableLengthFieldsInsteadOfTrapping() throws {
        // Regression for issues/011: a >64KiB name/path used to hit the trapping
        // UInt16(Int) initializer and crash the process instead of throwing.
        let hugeName = String(repeating: "a", count: 40_000)
        XCTAssertThrowsError(
            try SMB2Create.encodeRequest(
                messageId: 1,
                sessionId: 1,
                treeId: 1,
                request: .read(path: hugeName, directory: false)
            )
        ) { error in
            guard case SMBCodecError.invalidValue = error else {
                return XCTFail("expected SMBCodecError.invalidValue, got \(error)")
            }
        }

        var writer = SMBByteWriter()
        XCTAssertThrowsError(try writer.writeUInt16LE(count: 65_536, of: "test"))
        XCTAssertThrowsError(try writer.writeUInt16LE(count: -1, of: "test"))
        XCTAssertNoThrow(try writer.writeUInt16LE(count: 65_535, of: "test"))
    }

    func testSMB2LockRequestShape() throws {
        let fileId: [UInt8] = Array(1...16)
        let request = try SMB2Lock.encodeRequest(
            messageId: 30,
            sessionId: 0x1122_3344,
            treeId: 0x5566_7788,
            fileId: fileId,
            elements: [
                .lock(offset: 0x10, length: 0x20, shared: false, failImmediately: true),
                .unlock(offset: 0x30, length: 0x40)
            ]
        )

        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.command, SMB2Commands.lock)
        XCTAssertEqual(header.messageId, 30)
        XCTAssertEqual(header.treeId, 0x5566_7788)
        XCTAssertEqual(header.sessionId, 0x1122_3344)
        // header(64) + fixed(24) + 2 lock elements(24 each)
        XCTAssertEqual(request.count, 64 + 24 + 48)
        XCTAssertEqual(readUInt16LE(request, at: 64), 48)
        XCTAssertEqual(readUInt16LE(request, at: 66), 2)
        XCTAssertEqual(readUInt32LE(request, at: 68), 0)
        XCTAssertEqual(Array(request[72..<88]), fileId)
        XCTAssertEqual(readUInt64LE(request, at: 88), 0x10)
        XCTAssertEqual(readUInt64LE(request, at: 96), 0x20)
        XCTAssertEqual(
            readUInt32LE(request, at: 104),
            SMB2LockElement.exclusiveLock | SMB2LockElement.failImmediately
        )
        XCTAssertEqual(readUInt32LE(request, at: 108), 0)
        XCTAssertEqual(readUInt64LE(request, at: 112), 0x30)
        XCTAssertEqual(readUInt64LE(request, at: 120), 0x40)
        XCTAssertEqual(readUInt32LE(request, at: 128), SMB2LockElement.unlock)
    }

    func testSMB2LockRequestRejectsEmptyElements() {
        XCTAssertThrowsError(
            try SMB2Lock.encodeRequest(
                messageId: 1, sessionId: 1, treeId: 1, fileId: Array(repeating: 0, count: 16), elements: []
            )
        )
    }

    func testSMB2LockResponseDecodeAndConflictMapping() throws {
        var response = try SMB2Header(command: SMB2Commands.lock, messageId: 30, sessionId: 1).encode()
        response.append(contentsOf: [4, 0, 0, 0])
        XCTAssertNoThrow(try SMB2Lock.decodeResponse(response))

        for status in [SMB2Status.fileLockConflict, SMB2Status.lockNotGranted, SMB2Status.rangeNotLocked] {
            let error = SMBErrorMapper.map(status: status, operation: "LOCK")
            XCTAssertEqual(error, .lockConflict(status: status, operation: "LOCK"))
        }
    }

    func testSMB2CancelRequestShape() throws {
        let request = try SMB2Cancel.encodeRequest(
            target: .sync(messageId: 22),
            sessionId: 0x1122_3344
        )

        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.command, SMB2Commands.cancel)
        XCTAssertEqual(header.messageId, 22)
        // MS-SMB2 §2.2.1.2: sync CANCEL TreeId SHOULD be 0 (servers correlate by MessageId).
        XCTAssertEqual(header.treeId, 0)
        XCTAssertNil(header.asyncId)
        XCTAssertEqual(header.sessionId, 0x1122_3344)
        // CreditRequest stays at the encoder default and is never patched for CANCEL
        // (credit-exempt, MS-SMB2 §3.2.4.1.2).
        XCTAssertEqual(readUInt16LE(request, at: 14), 1)
        XCTAssertEqual(request.count, 68)
        XCTAssertEqual(readUInt16LE(request, at: 64), 4)
        XCTAssertEqual(readUInt16LE(request, at: 66), 0)
    }

    func testSMB2AsyncCancelRequestShape() throws {
        let request = try SMB2Cancel.encodeRequest(
            target: .async(messageId: 22, asyncId: 0x8899_aabb_ccdd_eeff),
            sessionId: 0x1122_3344
        )

        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.command, SMB2Commands.cancel)
        // Original MessageId is reused (MS-SMB2 §3.2.4.24 SHOULD; with AES-GMAC signing, which SMBee no longer
        // offers (issue 311), it also kept the nonce unique per cancelled request, unlike a fixed MessageId of 0).
        XCTAssertEqual(header.messageId, 22)
        XCTAssertTrue(header.isAsync)
        XCTAssertEqual(header.asyncId, 0x8899_aabb_ccdd_eeff)
        XCTAssertEqual(header.treeId, 0)
        // Wire bytes 32-39 are the little-endian AsyncId.
        XCTAssertEqual(Array(request[32..<40]), [0xff, 0xee, 0xdd, 0xcc, 0xbb, 0xaa, 0x99, 0x88])
        XCTAssertEqual(request.count, 68)
        XCTAssertEqual(readUInt16LE(request, at: 64), 4)
        XCTAssertEqual(readUInt16LE(request, at: 66), 0)
    }

    func testSMB2AsyncCancelRejectsZeroAsyncId() {
        XCTAssertThrowsError(try SMB2Cancel.encodeRequest(
            target: .async(messageId: 22, asyncId: 0),
            sessionId: 1
        ))
    }

    func testSMB2HeaderAsyncEncodeDecodeRoundTrip() throws {
        let header = SMB2Header.asyncHeader(
            status: SMB2Status.pending,
            command: SMB2Commands.changeNotify,
            messageId: 41,
            asyncId: 0x8899_aabb_0000_0007,
            sessionId: 9
        )
        let decoded = try SMB2Header.decode(header.encode())
        XCTAssertTrue(decoded.isAsync)
        XCTAssertEqual(decoded.asyncId, 0x8899_aabb_0000_0007)
        XCTAssertEqual(decoded.treeId, 0)
        XCTAssertEqual(decoded.messageId, 41)
    }

    func testSMB2HeaderRejectsInconsistentAsyncEncodings() {
        // Async flag without an AsyncId (the shape the old fixtures produced).
        XCTAssertThrowsError(try SMB2Header(
            command: SMB2Commands.flush,
            flags: SMB2Flags.asyncCommand,
            messageId: 1,
            treeId: 0x5566_7788
        ).encode())
        // Sync header carrying an AsyncId.
        XCTAssertThrowsError(try SMB2Header(
            command: SMB2Commands.flush,
            messageId: 1,
            asyncId: 7
        ).encode())
        // Async header carrying a TreeId.
        var header = SMB2Header.asyncHeader(command: SMB2Commands.flush, messageId: 1, asyncId: 7)
        header.treeId = 3
        XCTAssertThrowsError(try header.encode())
    }

    func testSMB2CreditChargeAndBalanceHelpers() {
        XCTAssertEqual(SMB2Credit.charge(forPayloadLength: 0), 1)
        XCTAssertEqual(SMB2Credit.charge(forPayloadLength: 65_536), 1)
        XCTAssertEqual(SMB2Credit.charge(forPayloadLength: 65_537), 2)
        XCTAssertEqual(SMB2Credit.charge(forPayloadLength: 131_072), 2)
        XCTAssertEqual(SMB2Credit.balanceAfterReceiving(current: 1, granted: 4), 5)
    }

    func testSessionSetupRequestFixedFieldsAndSecurityBuffer() throws {
        let blob = SPNEGO.wrapNegTokenInit(try NTLM.makeType1())
        let request = try SMB2SessionSetup.encodeRequest(
            messageId: 7,
            sessionId: 0,
            securityBlob: blob,
            signed: false
        )

        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.command, SMB2Commands.sessionSetup)
        XCTAssertEqual(header.messageId, 7)
        XCTAssertEqual(header.sessionId, 0)
        XCTAssertEqual(readUInt16LE(request, at: 64), 25)
        XCTAssertEqual(request[66], 0)
        XCTAssertEqual(request[67], 1)
        XCTAssertEqual(readUInt32LE(request, at: 68), 0)
        XCTAssertEqual(readUInt32LE(request, at: 72), 0)
        XCTAssertEqual(readUInt16LE(request, at: 76), 88)
        XCTAssertEqual(readUInt16LE(request, at: 78), UInt16(blob.count))
        XCTAssertEqual(readUInt64LE(request, at: 80), 0)
        XCTAssertEqual(Array(request[88..<request.count]), blob)
    }

    func testCreateRootDirectoryRequestFixedFieldsAndEmptyNameBuffer() throws {
        let request = try SMB2Create.encodeRequest(
            messageId: 9,
            sessionId: 0x1122_3344_5566_7788,
            treeId: 0xaabb_ccdd,
            path: "",
            directory: true
        )

        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.command, SMB2Commands.create)
        XCTAssertEqual(header.messageId, 9)
        XCTAssertEqual(header.treeId, 0xaabb_ccdd)
        XCTAssertEqual(header.sessionId, 0x1122_3344_5566_7788)
        XCTAssertEqual(request.count, 121)
        XCTAssertEqual(readUInt16LE(request, at: 64), 57)
        XCTAssertEqual(request[66], 0)
        XCTAssertEqual(request[67], 0)
        XCTAssertEqual(readUInt32LE(request, at: 68), 2)
        XCTAssertEqual(readUInt64LE(request, at: 72), 0)
        XCTAssertEqual(readUInt64LE(request, at: 80), 0)
        XCTAssertEqual(readUInt32LE(request, at: 88), 0x0000_0089)
        XCTAssertEqual(readUInt32LE(request, at: 92), 0)
        XCTAssertEqual(readUInt32LE(request, at: 96), 0x0000_0007)
        XCTAssertEqual(readUInt32LE(request, at: 100), 0x0000_0001)
        XCTAssertEqual(readUInt32LE(request, at: 104), 0x0000_0001)
        XCTAssertEqual(readUInt16LE(request, at: 108), 120)
        XCTAssertEqual(readUInt16LE(request, at: 110), 0)
        XCTAssertEqual(readUInt32LE(request, at: 112), 0)
        XCTAssertEqual(readUInt32LE(request, at: 116), 0)
        XCTAssertEqual(request[120], 0)
    }

    func testCreateSubpathRequestUsesRelativeUtf16NameAfterFixedPart() throws {
        let request = try SMB2Create.encodeRequest(
            messageId: 10,
            sessionId: 0x1122,
            treeId: 0x3344,
            path: "\\dir\\child",
            directory: true
        )
        let expectedName = NTLM.utf16le("dir\\child")

        XCTAssertEqual(readUInt16LE(request, at: 108), 120)
        XCTAssertEqual(readUInt16LE(request, at: 110), UInt16(expectedName.count))
        XCTAssertEqual(request.count, 120 + expectedName.count)
        XCTAssertEqual(Array(request[120..<request.count]), expectedName)
    }

    func testCreateRequestRejectsUnsafeRelativePathComponents() {
        XCTAssertThrowsError(try SMB2Create.encodeRequest(
            messageId: 10,
            sessionId: 0x1122,
            treeId: 0x3344,
            request: .read(path: "dir\\..\\child", directory: false)
        ))
        XCTAssertThrowsError(try SMB2Create.encodeRequest(
            messageId: 10,
            sessionId: 0x1122,
            treeId: 0x3344,
            request: .read(path: "dir//child", directory: false)
        ))
    }

    func testCreateFileRequestUsesReadDataAndReadAttributesAccess() throws {
        let request = try SMB2Create.encodeRequest(
            messageId: 10,
            sessionId: 0x1122,
            treeId: 0x3344,
            path: "known.txt",
            directory: false
        )

        XCTAssertEqual(readUInt32LE(request, at: 88), 0x0000_0081)
        XCTAssertEqual(readUInt32LE(request, at: 104), 0x0000_0040)
    }

    func testCreateDirectoryRequestUsesFileCreateAndDirectoryOption() throws {
        let request = try SMB2Create.encodeRequest(
            messageId: 10,
            sessionId: 0x1122,
            treeId: 0x3344,
            request: .makeDirectory(path: "newdir")
        )

        XCTAssertEqual(readUInt32LE(request, at: 88), 0x0000_0085)
        XCTAssertEqual(readUInt32LE(request, at: 100), 0x0000_0002)
        XCTAssertEqual(readUInt32LE(request, at: 104), 0x0000_0001)
    }

    func testCreateUploadRequestUsesOverwriteDispositionWhenRequested() throws {
        let request = try SMB2Create.encodeRequest(
            messageId: 10,
            sessionId: 0x1122,
            treeId: 0x3344,
            request: .upload(path: "out.txt", overwrite: true)
        )

        XCTAssertEqual(readUInt32LE(request, at: 88), 0x0000_0082)
        XCTAssertEqual(readUInt32LE(request, at: 100), 0x0000_0005)
        XCTAssertEqual(readUInt32LE(request, at: 104), 0x0000_0040)
    }

    func testCreateDeleteRequestUsesDeleteAccessAndDeleteOnClose() throws {
        let request = try SMB2Create.encodeRequest(
            messageId: 10,
            sessionId: 0x1122,
            treeId: 0x3344,
            request: .delete(path: "out.txt", directory: false)
        )

        XCTAssertEqual(readUInt32LE(request, at: 88), 0x0001_0000)
        XCTAssertEqual(readUInt32LE(request, at: 100), 0x0000_0001)
        XCTAssertEqual(readUInt32LE(request, at: 104), 0x0000_1040)
    }

    func testCreateDeleteReparsePointRequestDoesNotFollowDirectoryTarget() throws {
        let request = try SMB2Create.encodeRequest(
            messageId: 10,
            sessionId: 0x1122,
            treeId: 0x3344,
            request: .deleteReparsePoint(path: "link", directory: true)
        )

        XCTAssertEqual(readUInt32LE(request, at: 88), 0x0001_0000)
        XCTAssertEqual(readUInt32LE(request, at: 100), 0x0000_0001)
        XCTAssertEqual(readUInt32LE(request, at: 104), 0x0020_1001)
    }

    func testCreateSetSecurityRequestUsesWriteDACAccess() throws {
        let request = try SMB2Create.encodeRequest(
            messageId: 10,
            sessionId: 0x1122,
            treeId: 0x3344,
            request: .setSecurity(path: "out.txt", additionalInformation: SMB2SecurityInformation.dacl)
        )

        XCTAssertEqual(readUInt32LE(request, at: 88), 0x0004_0000)
        XCTAssertEqual(readUInt32LE(request, at: 100), 0x0000_0001)
        XCTAssertEqual(readUInt32LE(request, at: 104), 0)
    }

    func testCreateResponseDecodesFileIdAtResponseStructureOffset64() throws {
        var response = try SMB2Header(
            command: SMB2Commands.create,
            messageId: 10,
            treeId: 0x3344,
            sessionId: 0x1122
        ).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 88))
        let expectedFileId = hexBytes("0123456789abcdeffedcba9876543210")

        writeUInt16LE(89, to: &response, at: 64)
        response.replaceSubrange(128..<144, with: expectedFileId)

        XCTAssertEqual(response.count, 152)
        XCTAssertEqual(try SMB2Create.decodeOpenedFile(response).fileId, expectedFileId)
    }

    /// The CREATE response carries the FILE_NETWORK_OPEN_INFORMATION fields from byte 8 of its body (issue 202).
    func testCreateResponseDecodesTheStatFieldsBeforeTheFileId() throws {
        var response = try SMB2Header(command: SMB2Commands.create, messageId: 10, treeId: 0x3344, sessionId: 0x1122).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 88))
        writeUInt16LE(89, to: &response, at: 64)
        writeUInt32LE(SMB2Create.createActionCreated, to: &response, at: 68)
        let creation: UInt64 = 133_000_000_000_000_000
        for (index, time) in [creation, creation + 10_000_000, creation + 20_000_000, creation + 30_000_000].enumerated() {
            writeUInt64LE(time, to: &response, at: 72 + index * 8)
        }
        writeUInt64LE(8192, to: &response, at: 104)
        writeUInt64LE(5000, to: &response, at: 112)
        writeUInt32LE(0x10 | 0x20, to: &response, at: 120)
        writeUInt32LE(0xdead_beef, to: &response, at: 124) // Reserved2: not the attributes.

        let opened = try SMB2Create.decodeOpenedFile(response)
        XCTAssertEqual(opened.createAction, SMB2Create.createActionCreated)
        XCTAssertEqual(opened.stat.size, 5000)
        XCTAssertEqual(opened.stat.allocationSize, 8192)
        XCTAssertEqual(opened.stat.attributes, 0x30)
        XCTAssertTrue(opened.stat.isDirectory)
        XCTAssertNil(opened.stat.reparseTag)
        let base = try XCTUnwrap(opened.stat.creationTime)
        XCTAssertEqual(opened.stat.lastAccessTime?.timeIntervalSince(base), 1)
        XCTAssertEqual(opened.stat.modifiedTime?.timeIntervalSince(base), 2)
        XCTAssertEqual(opened.stat.changeTime?.timeIntervalSince(base), 3)
    }

    func testReadRequestUsesOffsetLengthFileIdAndOneByteBuffer() throws {
        let fileId = (0..<16).map(UInt8.init)
        let request = try SMB2Read.encodeRequest(
            messageId: 13,
            sessionId: 0x1122_3344,
            treeId: 0x5566_7788,
            fileId: fileId,
            offset: 0x0102_0304_0506_0708,
            length: 4096
        )

        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.command, SMB2Commands.read)
        XCTAssertEqual(header.messageId, 13)
        XCTAssertEqual(header.treeId, 0x5566_7788)
        XCTAssertEqual(header.sessionId, 0x1122_3344)
        XCTAssertEqual(header.creditCharge, 1)
        XCTAssertEqual(header.credits, 1)
        XCTAssertEqual(request.count, 113)
        XCTAssertEqual(readUInt16LE(request, at: 64), 49)
        XCTAssertEqual(request[66], 0x50)
        XCTAssertEqual(request[67], 0)
        XCTAssertEqual(readUInt32LE(request, at: 68), 4096)
        XCTAssertEqual(readUInt64LE(request, at: 72), 0x0102_0304_0506_0708)
        XCTAssertEqual(Array(request[80..<96]), fileId)
        XCTAssertEqual(readUInt32LE(request, at: 96), 0)
        XCTAssertEqual(readUInt32LE(request, at: 100), 0)
        XCTAssertEqual(readUInt32LE(request, at: 104), 0)
        XCTAssertEqual(readUInt16LE(request, at: 108), 0)
        XCTAssertEqual(readUInt16LE(request, at: 110), 0)
        XCTAssertEqual(request[112], 0)
    }

    func testReadRequestUsesMultiCreditChargeForLargeLength() throws {
        let request = try SMB2Read.encodeRequest(
            messageId: 13,
            sessionId: 0x1122_3344,
            treeId: 0x5566_7788,
            fileId: (0..<16).map(UInt8.init),
            offset: 0,
            length: 65_537
        )

        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.creditCharge, 2)
        XCTAssertEqual(header.credits, 2)
    }

    func testReadResponseDecodesDataOffsetAndLength() throws {
        var response = try SMB2Header(command: SMB2Commands.read, messageId: 14).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 16))
        let payload = Array("hello".utf8)
        writeUInt16LE(17, to: &response, at: 64)
        response[66] = 80
        writeUInt32LE(UInt32(payload.count), to: &response, at: 68)
        response.append(contentsOf: payload)

        XCTAssertEqual(try SMB2Read.decodeResponse(response), payload)
    }

    func testWriteRequestUsesOffsetLengthFileIdAndDataBuffer() throws {
        let fileId = (0..<16).map(UInt8.init)
        let payload = Array("hello".utf8)
        let request = try SMB2Write.encodeRequest(
            messageId: 15,
            sessionId: 0x1122_3344,
            treeId: 0x5566_7788,
            fileId: fileId,
            offset: 0x0102_0304_0506_0708,
            data: payload
        )

        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.command, SMB2Commands.write)
        XCTAssertEqual(header.messageId, 15)
        XCTAssertEqual(header.treeId, 0x5566_7788)
        XCTAssertEqual(header.sessionId, 0x1122_3344)
        XCTAssertEqual(header.creditCharge, 1)
        XCTAssertEqual(header.credits, 1)
        XCTAssertEqual(readUInt16LE(request, at: 64), 49)
        XCTAssertEqual(readUInt16LE(request, at: 66), 112)
        XCTAssertEqual(readUInt32LE(request, at: 68), UInt32(payload.count))
        XCTAssertEqual(readUInt64LE(request, at: 72), 0x0102_0304_0506_0708)
        XCTAssertEqual(Array(request[80..<96]), fileId)
        XCTAssertEqual(readUInt32LE(request, at: 96), 0)
        XCTAssertEqual(readUInt32LE(request, at: 100), 0)
        XCTAssertEqual(readUInt16LE(request, at: 104), 0)
        XCTAssertEqual(readUInt16LE(request, at: 106), 0)
        XCTAssertEqual(readUInt32LE(request, at: 108), 0)
        XCTAssertEqual(Array(request[112..<request.count]), payload)
    }

    func testWriteRequestUsesMultiCreditChargeForLargePayload() throws {
        let request = try SMB2Write.encodeRequest(
            messageId: 15,
            sessionId: 0x1122_3344,
            treeId: 0x5566_7788,
            fileId: (0..<16).map(UInt8.init),
            offset: 0,
            data: Array(repeating: 0xab, count: 65_537)
        )

        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.creditCharge, 2)
        XCTAssertEqual(header.credits, 2)
    }

    func testWriteResponseDecodesCount() throws {
        var response = try SMB2Header(command: SMB2Commands.write, messageId: 16).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 16))
        writeUInt16LE(17, to: &response, at: 64)
        writeUInt32LE(5, to: &response, at: 68)

        XCTAssertEqual(try SMB2Write.decodeResponseCount(response), 5)
    }

    func testReadResponseAllowsZeroLengthData() throws {
        var response = try SMB2Header(command: SMB2Commands.read, messageId: 14).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 16))
        writeUInt16LE(17, to: &response, at: 64)
        response[66] = 80
        writeUInt32LE(0, to: &response, at: 68)

        XCTAssertEqual(try SMB2Read.decodeResponse(response), [])
    }

    func testReadResponseRejectsDataPastPacketEnd() throws {
        var response = try SMB2Header(command: SMB2Commands.read, messageId: 14).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 16))
        writeUInt16LE(17, to: &response, at: 64)
        response[66] = 80
        writeUInt32LE(1, to: &response, at: 68)

        XCTAssertThrowsError(try SMB2Read.decodeResponse(response)) { error in
            XCTAssertEqual(error as? SMBCodecError, .truncated)
        }
    }

    func testReadPositionRejectsOverReadAndOffsetOverflow() throws {
        let advanced = try SMBChunkedTransfer.advancedReadPosition(cursor: 10, remaining: 5, receivedCount: 5)
        XCTAssertEqual(advanced.cursor, 15)
        XCTAssertEqual(advanced.remaining, 0)

        XCTAssertThrowsError(try SMBChunkedTransfer.advancedReadPosition(cursor: 10, remaining: 5, receivedCount: 6)) { error in
            XCTAssertEqual(error as? SMBCodecError, .invalidValue("SMB read returned more data than requested"))
        }

        XCTAssertThrowsError(
            try SMBChunkedTransfer.advancedReadPosition(cursor: UInt64.max, remaining: 1, receivedCount: 1)
        ) { error in
            XCTAssertEqual(error as? SMBCodecError, .invalidValue("SMB read offset overflow"))
        }
    }

    func testFlushRequestUsesFileIdAndReservedFields() throws {
        let fileId = (0..<16).map(UInt8.init)
        let request = try SMB2Flush.encodeRequest(
            messageId: 17,
            sessionId: 0x1122_3344,
            treeId: 0x5566_7788,
            fileId: fileId
        )

        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.command, SMB2Commands.flush)
        XCTAssertEqual(header.messageId, 17)
        XCTAssertEqual(header.treeId, 0x5566_7788)
        XCTAssertEqual(header.sessionId, 0x1122_3344)
        XCTAssertEqual(request.count, 88)
        XCTAssertEqual(readUInt16LE(request, at: 64), 24)
        XCTAssertEqual(readUInt16LE(request, at: 66), 0)
        XCTAssertEqual(readUInt32LE(request, at: 68), 0)
        XCTAssertEqual(Array(request[72..<88]), fileId)
    }

    func testFieldOffsetsNameWhereEncodePutsEachField() throws {
        typealias Offset = SMB2Header.FieldOffset
        let signature = (0..<16).map { UInt8(0xA0 + $0) }
        let sync = try SMB2Header(
            creditCharge: 0x0102, status: 0x0304_0506, command: 0x0708, credits: 0x090A, flags: 0x0B0C_0D00, nextCommand: 0x0F10_1112,
            messageId: 0x1314_1516_1718_191A, treeId: 0x1B1C_1D1E, sessionId: 0x1F20_2122_2324_2526, signature: signature
        ).encode()
        XCTAssertEqual(readUInt16LE(sync, at: Offset.creditCharge), 0x0102)
        XCTAssertEqual(readUInt32LE(sync, at: Offset.status), 0x0304_0506)
        XCTAssertEqual(readUInt16LE(sync, at: Offset.command), 0x0708)
        XCTAssertEqual(readUInt16LE(sync, at: Offset.credits), 0x090A)
        XCTAssertEqual(readUInt32LE(sync, at: Offset.flags), 0x0B0C_0D00)
        XCTAssertEqual(readUInt32LE(sync, at: Offset.nextCommand), 0x0F10_1112)
        XCTAssertEqual(readUInt64LE(sync, at: Offset.messageId), 0x1314_1516_1718_191A)
        XCTAssertEqual(readUInt32LE(sync, at: Offset.treeId), 0x1B1C_1D1E)
        XCTAssertEqual(readUInt64LE(sync, at: Offset.sessionId), 0x1F20_2122_2324_2526)
        XCTAssertEqual(Array(sync[Offset.signature..<SMB2Header.encodedSize]), signature)

        let async = try SMB2Header.asyncHeader(command: SMB2Commands.cancel, messageId: 1, asyncId: 0x2728_292A_2B2C_2D2E).encode()
        XCTAssertEqual(readUInt64LE(async, at: Offset.asyncId), 0x2728_292A_2B2C_2D2E)
    }

    func testPatchMessageIdChangesNothingElse() throws {
        var packet = try SMB2Close.encodeRequest(
            messageId: UInt64.max, sessionId: 0x1122_3344, treeId: 0x5566_7788, fileId: Array(repeating: 0xFF, count: 16)
        )
        try SMB2Header.patchMessageId(0x0102_0304_0506_0708, into: &packet)
        XCTAssertEqual(packet, try SMB2Close.encodeRequest(
            messageId: 0x0102_0304_0506_0708, sessionId: 0x1122_3344, treeId: 0x5566_7788, fileId: Array(repeating: 0xFF, count: 16)
        ))
    }

    func testPatchMessageIdRefusesAPacketWithoutAWholeHeader() {
        var packet = [UInt8](repeating: 0xFE, count: SMB2Header.encodedSize - 1)
        let before = packet
        XCTAssertThrowsError(try SMB2Header.patchMessageId(1, into: &packet)) {
            XCTAssertEqual($0 as? SMBCodecError, .truncated)
        }
        XCTAssertEqual(packet, before)
    }

    func testRelatedRequestsNameTheFileOfTheCreateAndLinkTheirHeaders() throws {
        func packet(_ command: UInt16, count: Int) throws -> [UInt8] {
            try SMB2Header(command: command, messageId: UInt64.max, treeId: 9, sessionId: 7).encode()
                + [UInt8](repeating: 0xAB, count: count - SMB2Header.encodedSize)
        }
        let requests = [
            try packet(SMB2Commands.create, count: 123), try packet(SMB2Commands.read, count: 120), try packet(SMB2Commands.close, count: 89)
        ]

        let chain = try SMB2Compound.related(requests)

        XCTAssertEqual(chain.map(\.count), [128, 120, 89], "every request but the last ends on 8 bytes")
        XCTAssertEqual(Array(chain[0].suffix(5)), [0, 0, 0, 0, 0])
        let headers = try chain.map { try SMB2Header.decode($0) }
        XCTAssertEqual(headers.map(\.nextCommand), [128, 120, 0])
        XCTAssertEqual(headers.map(\.flags), [0, 4, 4], "MS-SMB2 3.2.4.1.4: the first request is not marked as related")
        for (request, linked) in zip(requests, chain) {
            var expected = try SMB2Header.decode(request)
            let header = try SMB2Header.decode(linked)
            expected.nextCommand = header.nextCommand
            expected.flags = header.flags
            XCTAssertEqual(header, expected, "the other fields stay")
            XCTAssertEqual(Array(linked[SMB2Header.encodedSize..<request.count]), Array(request[SMB2Header.encodedSize...]))
        }
        XCTAssertEqual(SMB2Compound.openedFileId, [UInt8](repeating: 0xFF, count: 16))
    }

    func testRelatedRequestsRefuseAPacketWithoutAWholeHeader() throws {
        let close = try SMB2Header(command: SMB2Commands.close, messageId: 0).encode()
        for requests in [[Array(close.dropLast()), close], [close, Array(close.dropLast())]] {
            XCTAssertThrowsError(try SMB2Compound.related(requests)) { XCTAssertEqual($0 as? SMBCodecError, .truncated) }
        }
    }

    func testPatchCreditRequestWritesFieldWithoutTouchingCharge() throws {
        // READ request header: command=8, creditCharge=1, credits(CreditRequest)=1.
        var packet = try SMB2Header(creditCharge: 1, command: SMB2Commands.read, credits: 1,
                                    messageId: 0, treeId: 0, sessionId: 0).encode()
        SMB2Credit.patchCreditRequest(into: &packet, balance: 1, target: 256)
        // CreditRequest (offset 14, LE) grown to deficit 255.
        XCTAssertEqual(UInt16(packet[14]) | (UInt16(packet[15]) << 8), 255)
        // CreditCharge (offset 6) and Command (offset 12) untouched.
        XCTAssertEqual(UInt16(packet[6]) | (UInt16(packet[7]) << 8), 1)
        XCTAssertEqual(UInt16(packet[12]) | (UInt16(packet[13]) << 8), SMB2Commands.read)
    }

    func testPatchCreditRequestPreservesLargeChargeAndHold() throws {
        // A 1 MiB read charges 16; below target it should still request the deficit.
        var big = try SMB2Header(creditCharge: 16, command: SMB2Commands.read, credits: 16,
                                 messageId: 0, treeId: 0, sessionId: 0).encode()
        SMB2Credit.patchCreditRequest(into: &big, balance: 1, target: 256)
        XCTAssertEqual(UInt16(big[14]) | (UInt16(big[15]) << 8), 255)
        XCTAssertEqual(UInt16(big[6]) | (UInt16(big[7]) << 8), 16)
        // At/above target it holds net-zero (request == charge).
        var held = try SMB2Header(creditCharge: 16, command: SMB2Commands.read, credits: 16,
                                  messageId: 0, treeId: 0, sessionId: 0).encode()
        SMB2Credit.patchCreditRequest(into: &held, balance: 256, target: 256)
        XCTAssertEqual(UInt16(held[14]) | (UInt16(held[15]) << 8), 16)
    }

    func testPatchCreditRequestSkipsCancel() throws {
        var cancel = try SMB2Header(creditCharge: 1, command: SMB2Commands.cancel, credits: 0,
                                    messageId: 0, treeId: 0, sessionId: 0).encode()
        SMB2Credit.patchCreditRequest(into: &cancel, balance: 1, target: 256)
        // CANCEL is credit-exempt: CreditRequest field must be left as encoded (0).
        XCTAssertEqual(UInt16(cancel[14]) | (UInt16(cancel[15]) << 8), 0)
    }

    func testPatchCreditRequestIgnoresShortPacket() {
        var shortPacket: [UInt8] = [0xfe, 0x53, 0x4d, 0x42, 0x40, 0x00]
        let before = shortPacket
        SMB2Credit.patchCreditRequest(into: &shortPacket, balance: 1, target: 256)
        XCTAssertEqual(shortPacket, before)
    }
}
