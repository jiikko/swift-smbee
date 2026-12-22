import XCTest
@testable import SMBee

final class SMBSessionCopyTests: SMBeeTestCase, SMBeeTestHelpers {
    func testSessionCopyFileFallsBackToReadWriteWhenServerSideCopyIsUnsupported() async throws {
        let sourceFileId = hexBytes("00112233445566778899aabbccddeeff")
        let destinationFileId = hexBytes("ffeeddccbbaa99887766554433221100")
        let inbound = try framed([
            try smb2CreateResponse(fileId: sourceFileId, messageId: 0, treeId: 0x3344, size: 5),
            try smb2CreateResponse(fileId: destinationFileId, messageId: 1, treeId: 0x3344),
            try smb2IoctlResponse(output: [], status: SMB2Status.notSupported, messageId: 2, treeId: 0x3344, fileId: sourceFileId, ctlCode: SMB2Ioctl.fsctlSrvRequestResumeKey),
            try smb2ReadResponse(Array("hel".utf8), messageId: 3, treeId: 0x3344),
            try smb2WriteResponse(count: 3, messageId: 4, treeId: 0x3344),
            try smb2ReadResponse(Array("lo".utf8), messageId: 5, treeId: 0x3344),
            try smb2WriteResponse(count: 2, messageId: 6, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 7, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 8, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 9, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        try await session.copyFile(treeId: 0x3344, fromPath: "source.txt", toPath: "copy.txt", overwrite: false, atomicReplace: false)

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.map { try? SMB2Header.decode($0).command }, [
            SMB2Commands.create,
            SMB2Commands.create,
            SMB2Commands.ioctl,
            SMB2Commands.read,
            SMB2Commands.write,
            SMB2Commands.read,
            SMB2Commands.write,
            SMB2Commands.flush,
            SMB2Commands.close,
            SMB2Commands.close
        ])
        XCTAssertEqual(readUInt32LE(requests[1], at: 100), 0x0000_0002)
        XCTAssertEqual(readUInt32LE(requests[2], at: 68), SMB2Ioctl.fsctlSrvRequestResumeKey)
        XCTAssertEqual(Array(requests[2][72..<88]), sourceFileId)
        XCTAssertEqual(readUInt64LE(requests[3], at: 72), 0)
        XCTAssertEqual(readUInt32LE(requests[3], at: 68), 5)
        XCTAssertEqual(readUInt64LE(requests[4], at: 72), 0)
        XCTAssertEqual(Array(requests[4][112..<requests[4].count]), Array("hel".utf8))
        XCTAssertEqual(readUInt64LE(requests[5], at: 72), 3)
        XCTAssertEqual(readUInt32LE(requests[5], at: 68), 2)
        XCTAssertEqual(readUInt64LE(requests[6], at: 72), 3)
        XCTAssertEqual(Array(requests[6][112..<requests[6].count]), Array("lo".utf8))
        XCTAssertEqual(Array(requests[8][72..<88]), destinationFileId)
        XCTAssertEqual(Array(requests[9][72..<88]), sourceFileId)
    }

    /// One READ larger than the negotiated MaxWriteSize goes out as several WRITEs: full chunks, then the remainder, at
    /// consecutive offsets (issue 185: `writeChunk` cuts with `SMBChunkedTransfer.nextWriteRange`).
    func testClientSideCopySplitsAReadLargerThanTheNegotiatedWriteSize() async throws {
        let treeId: UInt32 = 0x3344
        let sourceFileId = hexBytes("00112233445566778899aabbccddeeff")
        let destinationFileId = hexBytes("ffeeddccbbaa99887766554433221100")
        let content = Array("abcdefghi".utf8)
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(
            authenticatedTreeResponses(treeId: treeId, credential: .anonymous, maxWriteSize: 4) + [
                try smb2CreateResponse(fileId: sourceFileId, messageId: 4, treeId: treeId, size: UInt64(content.count)),
                try smb2CreateResponse(fileId: destinationFileId, messageId: 5, treeId: treeId),
                try smb2IoctlResponse(
                    output: [], status: SMB2Status.notSupported, messageId: 6, treeId: treeId, fileId: sourceFileId,
                    ctlCode: SMB2Ioctl.fsctlSrvRequestResumeKey
                ),
                try smb2ReadResponse(content, messageId: 7, treeId: treeId),
                try smb2WriteResponse(count: 4, messageId: 8, treeId: treeId),
                try smb2WriteResponse(count: 4, messageId: 9, treeId: treeId),
                try smb2WriteResponse(count: 1, messageId: 10, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 11, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 12, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 13, treeId: treeId)
            ]
        ), credential: .anonymous)
        let session = try await SMBClient.connect(host: "server", share: "share", credential: .anonymous, makeTransport: { transport })

        try await awaitWithTimeout(seconds: 10, "client-side copy") {
            try await session.copy(fromPath: "source.txt", toPath: "copy.txt")
        }

        let writes = try unframed(transport.outbound).filter { try SMB2Header.decode($0).command == SMB2Commands.write }
        XCTAssertEqual(writes.map { readUInt64LE($0, at: 72) }, [0, 4, 8])
        XCTAssertEqual(writes.map { Array($0[112...]) }, [Array("abcd".utf8), Array("efgh".utf8), Array("i".utf8)])
    }

    /// A WRITE is cut again to what its credits carry (issue 259): with one credit left after the READ, each WRITE carries
    /// 64 KiB although MaxWriteSize allows 128 KiB.
    func testClientSideCopyCutsAWriteToTheCreditsItReserved() async throws {
        let treeId: UInt32 = 0x3344
        let sourceFileId = hexBytes("00112233445566778899aabbccddeeff")
        let destinationFileId = hexBytes("ffeeddccbbaa99887766554433221100")
        let content = (0..<131_073).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(
            authenticatedTreeResponses(treeId: treeId, credential: .anonymous, maxWriteSize: 131_072) + [
                try smb2CreateResponse(fileId: sourceFileId, messageId: 4, treeId: treeId, size: UInt64(content.count)),
                try smb2CreateResponse(fileId: destinationFileId, messageId: 5, treeId: treeId, credits: 3),
                try smb2IoctlResponse(
                    output: [], status: SMB2Status.notSupported, messageId: 6, treeId: treeId, fileId: sourceFileId,
                    ctlCode: SMB2Ioctl.fsctlSrvRequestResumeKey
                ),
                try smb2ReadResponse(content, messageId: 7, treeId: treeId, credits: 1),
                try smb2WriteResponse(count: 65_536, messageId: 10, treeId: treeId),
                try smb2WriteResponse(count: 65_536, messageId: 11, treeId: treeId),
                try smb2WriteResponse(count: 1, messageId: 12, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 13, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 14, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 15, treeId: treeId)
            ]
        ), credential: .anonymous)
        let session = try await SMBClient.connect(host: "server", share: "share", credential: .anonymous, makeTransport: { transport })

        try await awaitWithTimeout(seconds: 10, "client-side copy") {
            try await session.copy(fromPath: "source.txt", toPath: "copy.txt")
        }

        let writes = try unframed(transport.outbound).filter { try SMB2Header.decode($0).command == SMB2Commands.write }
        XCTAssertEqual(writes.map { readUInt64LE($0, at: 72) }, [0, 65_536, 131_072])
        XCTAssertEqual(writes.map { $0.count - 112 }, [65_536, 65_536, 1])
        XCTAssertEqual(writes.flatMap { Array($0[112...]) }, content)
    }

    func testSessionCopyFileFallsBackWhenCopyChunkReturnsErrorFormatResponse() async throws {
        // A server without server-side copy can answer FSCTL_SRV_COPYCHUNK_WRITE with a StructureSize-9 SMB2 ERROR
        // response, not an IOCTL response. The client must treat it as "unsupported" and fall back. INVALID_PARAMETER
        // normally carries the server's limits; without them there is nothing to retry with.
        for status in [SMB2Status.invalidDeviceRequest, SMB2Status.notSupported, SMB2Status.invalidParameter] {
            try await assertCopyFallsBackAfterErrorFormatResponse(status: status)
        }
    }

    private func assertCopyFallsBackAfterErrorFormatResponse(status: UInt32) async throws {
        // Only a refusal by a server that has the server-side copy leads to a check of the size at the end.
        let checksSize = status == SMB2Status.invalidParameter
        let afterSize: UInt64 = checksSize ? 9 : 8
        let sourceFileId = hexBytes("00112233445566778899aabbccddeeff")
        let destinationFileId = hexBytes("ffeeddccbbaa99887766554433221100")
        let resumeKey = Array(0x30...0x47).map(UInt8.init)
        let inbound = try framed([
            try smb2CreateResponse(fileId: sourceFileId, messageId: 0, treeId: 0x3344, size: 5),
            try smb2CreateResponse(fileId: destinationFileId, messageId: 1, treeId: 0x3344),
            try smb2IoctlResponse(output: resumeKey, status: SMB2Status.success, messageId: 2, treeId: 0x3344, fileId: sourceFileId, ctlCode: SMB2Ioctl.fsctlSrvRequestResumeKey),
            try smb2ErrorResponse(status: status, command: SMB2Commands.ioctl, messageId: 3, treeId: 0x3344),
            try smb2ReadResponse(Array("hel".utf8), messageId: 4, treeId: 0x3344),
            try smb2WriteResponse(count: 3, messageId: 5, treeId: 0x3344),
            try smb2ReadResponse(Array("lo".utf8), messageId: 6, treeId: 0x3344),
            try smb2WriteResponse(count: 2, messageId: 7, treeId: 0x3344)
        ] + (checksSize ? [try smb2QueryInfoResponse(size: 5, messageId: 8, treeId: 0x3344)] : []) + [
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: afterSize, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: afterSize + 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: afterSize + 2, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        try await session.copyFile(treeId: 0x3344, fromPath: "source.txt", toPath: "copy.txt", overwrite: false, atomicReplace: false)

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.map { try? SMB2Header.decode($0).command }, [
            SMB2Commands.create,
            SMB2Commands.create,
            SMB2Commands.ioctl,
            SMB2Commands.ioctl,
            SMB2Commands.read,
            SMB2Commands.write,
            SMB2Commands.read,
            SMB2Commands.write
        ] + (checksSize ? [SMB2Commands.queryInfo] : []) + [
            SMB2Commands.flush,
            SMB2Commands.close,
            SMB2Commands.close
        ])
        XCTAssertEqual(readUInt32LE(requests[2], at: 68), SMB2Ioctl.fsctlSrvRequestResumeKey)
        XCTAssertEqual(readUInt32LE(requests[3], at: 68), SMB2Ioctl.fsctlSrvCopychunkWrite)
        XCTAssertEqual(Array(requests[5][112..<requests[5].count]), Array("hel".utf8))
        XCTAssertEqual(Array(requests[7][112..<requests[7].count]), Array("lo".utf8))
    }

    func testSessionCopyFileUsesServerSideCopyChunkAndVerifiesSize() async throws {
        let sourceFileId = hexBytes("00112233445566778899aabbccddeeff")
        let destinationFileId = hexBytes("ffeeddccbbaa99887766554433221100")
        let resumeKey = Array(0x30...0x47).map(UInt8.init)
        var copyResponse: [UInt8] = []
        appendUInt32LE(1, to: &copyResponse)
        appendUInt32LE(5, to: &copyResponse)
        appendUInt32LE(5, to: &copyResponse)
        let inbound = try framed([
            try smb2CreateResponse(fileId: sourceFileId, messageId: 0, treeId: 0x3344, size: 5),
            try smb2CreateResponse(fileId: destinationFileId, messageId: 1, treeId: 0x3344),
            try smb2IoctlResponse(output: resumeKey, status: SMB2Status.success, messageId: 2, treeId: 0x3344, fileId: sourceFileId, ctlCode: SMB2Ioctl.fsctlSrvRequestResumeKey),
            try smb2IoctlResponse(output: copyResponse, status: SMB2Status.success, messageId: 3, treeId: 0x3344, fileId: destinationFileId, ctlCode: SMB2Ioctl.fsctlSrvCopychunkWrite),
            try smb2QueryInfoResponse(size: 5, messageId: 4, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 5, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        try await session.copyFile(treeId: 0x3344, fromPath: "source.txt", toPath: "copy.txt", overwrite: false, atomicReplace: false)

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.map { try? SMB2Header.decode($0).command }, [
            SMB2Commands.create,
            SMB2Commands.create,
            SMB2Commands.ioctl,
            SMB2Commands.ioctl,
            SMB2Commands.queryInfo,
            SMB2Commands.flush,
            SMB2Commands.close,
            SMB2Commands.close
        ])
        XCTAssertEqual(readUInt32LE(requests[2], at: 68), SMB2Ioctl.fsctlSrvRequestResumeKey)
        XCTAssertEqual(readUInt32LE(requests[3], at: 68), SMB2Ioctl.fsctlSrvCopychunkWrite)
        XCTAssertEqual(Array(requests[3][120..<144]), resumeKey)
        XCTAssertEqual(readUInt32LE(requests[3], at: 144), 1)
        XCTAssertEqual(readUInt64LE(requests[3], at: 152), 0)
        XCTAssertEqual(readUInt64LE(requests[3], at: 160), 0)
        XCTAssertEqual(readUInt32LE(requests[3], at: 168), 5)
    }

    func testSessionCopyFileRetriesCopyChunkWithServerLimits() async throws {
        let sourceFileId = hexBytes("00112233445566778899aabbccddeeff")
        let destinationFileId = hexBytes("ffeeddccbbaa99887766554433221100")
        let resumeKey = Array(0x30...0x47).map(UInt8.init)
        var limits: [UInt8] = []
        appendUInt32LE(2, to: &limits)
        appendUInt32LE(3, to: &limits)
        appendUInt32LE(5, to: &limits)
        var firstCopy: [UInt8] = []
        appendUInt32LE(2, to: &firstCopy)
        appendUInt32LE(3, to: &firstCopy)
        appendUInt32LE(5, to: &firstCopy)
        var secondCopy: [UInt8] = []
        appendUInt32LE(1, to: &secondCopy)
        appendUInt32LE(2, to: &secondCopy)
        appendUInt32LE(2, to: &secondCopy)
        let inbound = try framed([
            try smb2CreateResponse(fileId: sourceFileId, messageId: 0, treeId: 0x3344, size: 7),
            try smb2CreateResponse(fileId: destinationFileId, messageId: 1, treeId: 0x3344),
            try smb2IoctlResponse(output: resumeKey, status: SMB2Status.success, messageId: 2, treeId: 0x3344, fileId: sourceFileId, ctlCode: SMB2Ioctl.fsctlSrvRequestResumeKey),
            try smb2IoctlResponse(output: limits, status: SMB2Status.invalidParameter, messageId: 3, treeId: 0x3344, fileId: destinationFileId, ctlCode: SMB2Ioctl.fsctlSrvCopychunkWrite),
            try smb2IoctlResponse(output: firstCopy, status: SMB2Status.success, messageId: 4, treeId: 0x3344, fileId: destinationFileId, ctlCode: SMB2Ioctl.fsctlSrvCopychunkWrite),
            try smb2IoctlResponse(output: secondCopy, status: SMB2Status.success, messageId: 5, treeId: 0x3344, fileId: destinationFileId, ctlCode: SMB2Ioctl.fsctlSrvCopychunkWrite),
            try smb2QueryInfoResponse(size: 7, messageId: 6, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 7, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 8, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 9, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        try await session.copyFile(treeId: 0x3344, fromPath: "source.txt", toPath: "copy.txt", overwrite: false, atomicReplace: false)

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(readUInt32LE(requests[3], at: 144), 1)
        XCTAssertEqual(readUInt32LE(requests[3], at: 168), 7)
        XCTAssertEqual(readUInt32LE(requests[4], at: 144), 2)
        XCTAssertEqual(readUInt32LE(requests[4], at: 168), 3)
        XCTAssertEqual(readUInt32LE(requests[4], at: 192), 2)
        XCTAssertEqual(readUInt32LE(requests[5], at: 144), 1)
        XCTAssertEqual(readUInt64LE(requests[5], at: 152), 5)
        XCTAssertEqual(readUInt64LE(requests[5], at: 160), 5)
        XCTAssertEqual(readUInt32LE(requests[5], at: 168), 2)
    }

    /// The server's limits size the array of chunks, so they only lower the client's own (issue 320). A full disk then ends
    /// the copy, which READ and WRITE could not get past.
    func testSessionCopyFileCapsTheCopyChunkLimitsTheServerReturns() async throws {
        let cases: [(name: String, size: UInt64, limits: [UInt32], chunks: UInt32, length: UInt32)] = [
            ("chunk count", 1_000, [.max, 1, .max], 256, 1),
            ("chunk size", 5 * 1_048_576, [3, .max, .max], 3, 1_048_576),
            ("total size", 5 * 1_048_576, [.max, 524_288, .max], 8, 524_288)
        ]
        for testCase in cases {
            let copy = try await runCopy(size: testCase.size, copyChunkAnswers: [
                .ioctl(testCase.limits, SMB2Status.invalidParameter), .error(SMB2Status.diskFull)
            ])
            XCTAssertEqual(copy.error as? SMBError, .diskFull(status: SMB2Status.diskFull, operation: "IOCTL"), testCase.name)
            XCTAssertEqual(copy.copyChunks.count, 2, testCase.name)
            let retried = try XCTUnwrap(copy.copyChunks.last)
            XCTAssertEqual(readUInt32LE(retried, at: 144), testCase.chunks, "\(testCase.name): chunks in the retried request")
            XCTAssertEqual(readUInt32LE(retried, at: 168), testCase.length, "\(testCase.name): length of a chunk")
            XCTAssertTrue(copy.reads.isEmpty, testCase.name)
            XCTAssertEqual(copy.warnings, [], testCase.name)
        }
    }

    /// The server copies the first 4 of 10 bytes and then does not go on. READ and WRITE copy the file from its start, and the
    /// caller is warned (issue 320). Limits that do not shrink the request, or that keep shrinking without a successful
    /// COPYCHUNK, are not retried for ever (issue 178).
    func testSessionCopyFileStartsAgainWithReadAndWriteWhenTheServerStopsCopying() async throws {
        let refused = SMB2Status.invalidParameter
        let cases: [(name: String, answers: [CopyChunkAnswer])] = [
            ("resume key not found", [.error(SMB2Status.objectNameNotFound)]),
            ("access denied", [.error(SMB2Status.accessDenied)]),
            ("a status with no case of its own", [.error(0xC000_0001)]),
            ("no limits", [.error(refused)]),
            ("cut limits", [.ioctl([1, 4], refused)]),
            ("limits of zero", [.ioctl([0, 0, 0], refused)]),
            ("unchanged limits", [.ioctl([1, 4, 4], refused)]),
            ("limits lowered on every response", [.ioctl([1, 3, 3], refused), .ioctl([1, 2, 2], refused), .ioctl([1, 1, 1], refused)]),
            ("nothing written", [.ioctl([0, 0, 0], SMB2Status.success)]),
            ("more written than asked", [.ioctl([1, 0, 5], SMB2Status.success)]),
            ("cut success", [.ioctl([1, 0], SMB2Status.success)]),
            ("not supported after a part was copied", [.error(SMB2Status.notSupported)])
        ]
        let content = Array("0123456789".utf8)
        for testCase in cases {
            let progress: [CopyChunkAnswer] = [.ioctl([1, 4, 4], refused), .ioctl([1, 0, 4], SMB2Status.success)]
            let copy = try await runCopy(size: 10, copyChunkAnswers: progress + testCase.answers, fallbackContent: content)
            XCTAssertNil(copy.error, testCase.name)
            XCTAssertEqual(copy.copyChunks.count, progress.count + testCase.answers.count, testCase.name)
            XCTAssertEqual(copy.reads.map { readUInt64LE($0, at: 72) }, [0], "\(testCase.name): READ from the start")
            XCTAssertEqual(copy.writes.map { readUInt64LE($0, at: 72) }, [0], "\(testCase.name): WRITE from the start")
            XCTAssertEqual(copy.writes.map { Array($0[112...]) }, [content], testCase.name)
            XCTAssertEqual(copy.warnings, ["server_side_copy_refused"], testCase.name)
            XCTAssertEqual(Set(copy.closedFileIds), [Self.sourceFileId, Self.destinationFileId], testCase.name)
        }
    }

    /// The server says it wrote everything, but the destination has another size. READ and WRITE do not shorten a file, so a
    /// destination that is still too long after them fails the copy.
    func testSessionCopyFileChecksTheSizeOfTheDestination() async throws {
        let content = Array("0123456789".utf8)
        for (sizeAfterFallback, succeeds) in [(UInt64(10), true), (12, false)] {
            let copy = try await runCopy(
                size: 10, copyChunkAnswers: [.ioctl([1, 0, 10], SMB2Status.success), .destinationSize(12)],
                fallbackContent: content, sizeAfterFallback: sizeAfterFallback
            )
            XCTAssertEqual(copy.error == nil, succeeds, "\(sizeAfterFallback): \(String(describing: copy.error))")
            XCTAssertEqual(copy.writes.map { Array($0[112...]) }, [content])
            // The script has no answer for the removal of the destination, so the failed copy also loses its connection.
            XCTAssertEqual(copy.warnings.first, "server_side_copy_refused")
        }
    }

    func testSessionWarnsOnceWhenTheServerRefusesTheCopyOfEveryFile() async throws {
        let copy = try await runCopy(
            size: 4, copyChunkAnswers: [.error(SMB2Status.accessDenied)], fallbackContent: Array("abcd".utf8), copies: 2
        )
        XCTAssertNil(copy.error)
        XCTAssertEqual(copy.writes.count, 2)
        XCTAssertEqual(copy.warnings, ["server_side_copy_refused"])
    }

    /// READ and WRITE cannot get past these, so the copy ends with the server's status.
    func testSessionCopyFileDoesNotStartAgainWhenReadAndWriteWouldFailToo() async throws {
        for status in [
            SMB2Status.diskFull, SMB2Status.quotaExceeded, SMB2Status.networkNameDeleted, SMB2Status.userSessionDeleted,
            SMB2Status.networkSessionExpired
        ] {
            let copy = try await runCopy(size: 7, copyChunkAnswers: [.error(status)])
            XCTAssertEqual(copy.error as? SMBError, SMBErrorMapper.map(status: status, operation: "IOCTL"), SMB2Status.text(status))
            XCTAssertTrue(copy.reads.isEmpty, SMB2Status.text(status))
            XCTAssertEqual(copy.warnings, [], SMB2Status.text(status))
        }
    }

    private static let sourceFileId = Array(UInt8(0x10)..<0x20)
    private static let destinationFileId = Array(UInt8(0x20)..<0x30)

    private enum CopyChunkAnswer {
        case ioctl([UInt32], UInt32)
        case error(UInt32)
        case destinationSize(UInt64)
    }

    private struct CopyRun {
        var error: Error?
        var copyChunks: [[UInt8]]
        var reads: [[UInt8]]
        var writes: [[UInt8]]
        var closedFileIds: [[UInt8]]
        var warnings: [String]
    }

    /// Copies a file of `size` bytes against a server that gives a resume key and then `copyChunkAnswers`. The answers to a
    /// copy with READ and WRITE follow when `fallbackContent` is given.
    private func runCopy(
        size: UInt64, copyChunkAnswers: [CopyChunkAnswer], fallbackContent: [UInt8]? = nil,
        sizeAfterFallback: UInt64? = nil, copies: Int = 1
    ) async throws -> CopyRun {
        let treeId: UInt32 = 0x3344
        var responses: [[UInt8]] = []
        for _ in 0..<copies {
            let first = UInt64(responses.count)
            responses += [
                try smb2CreateResponse(fileId: Self.sourceFileId, messageId: first, treeId: treeId, size: size),
                try smb2CreateResponse(fileId: Self.destinationFileId, messageId: first + 1, treeId: treeId),
                try smb2IoctlResponse(
                    output: Array(0x30...0x47), status: SMB2Status.success, messageId: first + 2, treeId: treeId,
                    fileId: Self.sourceFileId, ctlCode: SMB2Ioctl.fsctlSrvRequestResumeKey
                )
            ]
            for answer in copyChunkAnswers {
                switch answer {
                case let .ioctl(values, status):
                    var output: [UInt8] = []
                    for value in values { appendUInt32LE(value, to: &output) }
                    responses.append(try smb2IoctlResponse(
                        output: output, status: status, messageId: UInt64(responses.count), treeId: treeId,
                        fileId: Self.destinationFileId, ctlCode: SMB2Ioctl.fsctlSrvCopychunkWrite
                    ))
                case let .error(status):
                    responses.append(try smb2ErrorResponse(
                        status: status, command: SMB2Commands.ioctl, messageId: UInt64(responses.count), treeId: treeId
                    ))
                case let .destinationSize(size):
                    responses.append(try smb2QueryInfoResponse(size: size, messageId: UInt64(responses.count), treeId: treeId))
                }
            }
            if let fallbackContent {
                responses.append(try smb2ReadResponse(fallbackContent, messageId: UInt64(responses.count), treeId: treeId))
                responses.append(try smb2WriteResponse(count: fallbackContent.count, messageId: UInt64(responses.count), treeId: treeId))
                responses.append(try smb2QueryInfoResponse(
                    size: sizeAfterFallback ?? size, messageId: UInt64(responses.count), treeId: treeId
                ))
                responses.append(try smb2StatusResponse(
                    status: SMB2Status.success, command: SMB2Commands.flush, messageId: UInt64(responses.count), treeId: treeId
                ))
            }
            for _ in 0..<2 {
                responses.append(try smb2StatusResponse(
                    status: SMB2Status.success, command: SMB2Commands.close, messageId: UInt64(responses.count), treeId: treeId
                ))
            }
        }
        let transport = InMemoryTransport(inbound: try framed(responses), mode: .eofWhenDrained)
        let warnings = WarningRecorder()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey,
            warningHandler: { warnings.record($0) }
        )
        var copyError: Error?
        do {
            for _ in 0..<copies {
                try await session.copyFile(treeId: treeId, fromPath: "source.txt", toPath: "copy.txt", overwrite: false, atomicReplace: false)
            }
        } catch {
            copyError = error
        }
        let requests = try unframed(transport.outbound)
        func sent(_ command: UInt16) throws -> [[UInt8]] {
            try requests.filter { try SMB2Header.decode($0).command == command }
        }
        return CopyRun(
            error: copyError,
            copyChunks: try sent(SMB2Commands.ioctl).filter { readUInt32LE($0, at: 68) == SMB2Ioctl.fsctlSrvCopychunkWrite },
            reads: try sent(SMB2Commands.read),
            writes: try sent(SMB2Commands.write),
            closedFileIds: try sent(SMB2Commands.close).map { Array($0[72..<88]) },
            warnings: warnings.warnings.map(\.reason)
        )
    }

    /// A server may lower or change its limits again later in a long copy. Each successful COPYCHUNK starts the count of limit
    /// responses again, so three limit responses with progress between them still complete the copy (issue 178). Each limit
    /// response here lowers the limits below the refused request, as a server following MS-SMB2 3.3.5.15.6 does.
    func testSessionCopyFileCountsCopyChunkLimitResponsesOnlySinceTheLastProgress() async throws {
        let sourceFileId = hexBytes("00112233445566778899aabbccddeeff")
        let destinationFileId = hexBytes("ffeeddccbbaa99887766554433221100")
        let resumeKey = Array(0x30...0x47).map(UInt8.init)
        func triple(_ first: UInt32, _ second: UInt32, _ third: UInt32) -> [UInt8] {
            var output: [UInt8] = []
            appendUInt32LE(first, to: &output)
            appendUInt32LE(second, to: &output)
            appendUInt32LE(third, to: &output)
            return output
        }
        // Each limit response refuses a request above the limits it returns; each success writes the whole request.
        let copyResponses: [(output: [UInt8], status: UInt32)] = [
            (triple(1, 4, 4), SMB2Status.invalidParameter), // 10 bytes asked, limited to one 4-byte chunk
            (triple(1, 4, 4), SMB2Status.success),          // [0, 4)
            (triple(1, 3, 3), SMB2Status.invalidParameter), // 4 bytes asked, limited to 3
            (triple(1, 3, 3), SMB2Status.success),          // [4, 7)
            (triple(1, 2, 2), SMB2Status.invalidParameter), // 3 bytes asked, limited to 2
            (triple(1, 2, 2), SMB2Status.success),          // [7, 9)
            (triple(1, 1, 1), SMB2Status.success)           // [9, 10)
        ]
        var responses = [
            try smb2CreateResponse(fileId: sourceFileId, messageId: 0, treeId: 0x3344, size: 10),
            try smb2CreateResponse(fileId: destinationFileId, messageId: 1, treeId: 0x3344),
            try smb2IoctlResponse(output: resumeKey, status: SMB2Status.success, messageId: 2, treeId: 0x3344, fileId: sourceFileId, ctlCode: SMB2Ioctl.fsctlSrvRequestResumeKey)
        ]
        for (index, response) in copyResponses.enumerated() {
            responses.append(try smb2IoctlResponse(
                output: response.output, status: response.status, messageId: UInt64(3 + index), treeId: 0x3344,
                fileId: destinationFileId, ctlCode: SMB2Ioctl.fsctlSrvCopychunkWrite
            ))
        }
        let nextId = UInt64(3 + copyResponses.count)
        responses += [
            try smb2QueryInfoResponse(size: 10, messageId: nextId, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: nextId + 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: nextId + 2, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: nextId + 3, treeId: 0x3344)
        ]
        let transport = InMemoryTransport(inbound: try framed(responses), mode: .eofWhenDrained)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        try await session.copyFile(treeId: 0x3344, fromPath: "source.txt", toPath: "copy.txt", overwrite: false, atomicReplace: false)

        let copyChunkRequests = try unframed(transport.outbound).filter {
            (try? SMB2Header.decode($0))?.command == SMB2Commands.ioctl && readUInt32LE($0, at: 68) == SMB2Ioctl.fsctlSrvCopychunkWrite
        }
        // Source offset and length of the single chunk in each request.
        XCTAssertEqual(copyChunkRequests.map { [readUInt64LE($0, at: 152), UInt64(readUInt32LE($0, at: 168))] }, [
            [0, 10], [0, 4], [4, 4], [4, 3], [7, 3], [7, 2], [9, 1]
        ])
    }

    func testSessionCopyFileUsesOverwriteDispositionWhenRequested() async throws {
        let sourceFileId = hexBytes("00112233445566778899aabbccddeeff")
        let destinationFileId = hexBytes("ffeeddccbbaa99887766554433221100")
        let inbound = try framed([
            try smb2CreateResponse(fileId: sourceFileId, messageId: 0, treeId: 0x3344, size: 0),
            try smb2CreateResponse(fileId: destinationFileId, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 2, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 3, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 4, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        try await session.copyFile(treeId: 0x3344, fromPath: "source.txt", toPath: "copy.txt", overwrite: true, atomicReplace: false)

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(readUInt32LE(requests[1], at: 100), 0x0000_0005)
    }

    func testSessionCopyFileClosesSourceWhenDestinationCreateFails() async throws {
        let sourceFileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2CreateResponse(fileId: sourceFileId, messageId: 0, treeId: 0x3344, size: 5),
            try smb2StatusResponse(status: SMB2Status.objectNameCollision, command: SMB2Commands.create, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        do {
            try await session.copyFile(treeId: 0x3344, fromPath: "source.txt", toPath: "copy.txt", overwrite: false, atomicReplace: false)
            XCTFail("expected nameCollision")
        } catch SMBError.nameCollision {
            let requests = try unframed(transport.outbound)
            XCTAssertEqual(requests.count, 3)
            XCTAssertEqual(try SMB2Header.decode(requests[2]).command, SMB2Commands.close)
            XCTAssertEqual(Array(requests[2][72..<88]), sourceFileId)
        } catch {
            XCTFail("expected nameCollision, got \(error)")
        }
    }

    func testSessionCopyFileWithOverwriteRefusesTheSourceAsDestinationBeforeAnyRequest() async throws {
        for (fromPath, toPath) in [("source.txt", "source.txt"), ("dir\\source.txt", "DIR/Source.TXT")] {
            let transport = InMemoryTransport(inbound: [])
            let session = SMBSession(
                host: "server",
                port: 445,
                credential: SMBCredential(username: "user", password: "pass"),
                transport: SMBResponseSigningTransport(transport),
                signingKey: testSessionSigningKey
            )

            do {
                try await session.copyFile(treeId: 0x3344, fromPath: fromPath, toPath: toPath, overwrite: true, atomicReplace: false)
                XCTFail("expected the copy of \(fromPath) onto \(toPath) to be refused")
            } catch SMBCodecError.invalidValue(let message) {
                XCTAssertEqual(message, "copy destination is the source file")
            } catch {
                XCTFail("expected invalidValue for \(fromPath) onto \(toPath), got \(error)")
            }
            XCTAssertTrue(transport.outbound.isEmpty, "\(fromPath) onto \(toPath)")
        }
    }

    /// The children of `cp -r --replace` have the same file name in another directory: only the whole path may decide.
    func testSessionCopyFileWithOverwriteCopiesTheSameNameIntoAnotherDirectory() async throws {
        let sourceFileId = hexBytes("00112233445566778899aabbccddeeff")
        let destinationFileId = hexBytes("ffeeddccbbaa99887766554433221100")
        let inbound = try framed([
            try smb2CreateResponse(fileId: sourceFileId, messageId: 0, treeId: 0x3344, size: 0),
            try smb2CreateResponse(fileId: destinationFileId, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 2, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 3, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 4, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        try await session.copyFile(treeId: 0x3344, fromPath: "a\\x.txt", toPath: "b\\x.txt", overwrite: true, atomicReplace: false)

        XCTAssertEqual(try unframed(transport.outbound).count, 5)
    }

    /// Without overwrite the destination CREATE fails with a name collision, which loses nothing, so the copy is not refused.
    func testSessionCopyFileWithoutOverwriteLeavesTheSourceAsDestinationToTheServer() async throws {
        let sourceFileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2CreateResponse(fileId: sourceFileId, messageId: 0, treeId: 0x3344, size: 5),
            try smb2StatusResponse(status: SMB2Status.objectNameCollision, command: SMB2Commands.create, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        do {
            try await session.copyFile(treeId: 0x3344, fromPath: "source.txt", toPath: "source.txt", overwrite: false, atomicReplace: false)
            XCTFail("expected nameCollision")
        } catch SMBError.nameCollision {
            XCTAssertEqual(try unframed(transport.outbound).count, 3)
        } catch {
            XCTFail("expected nameCollision, got \(error)")
        }
    }

    func testSessionCopyDirectoryRecursivelyCopiesEntries() async throws {
        let sourceRootId = hexBytes("00000000000000000000000000000001")
        let destinationRootId = hexBytes("00000000000000000000000000000002")
        let sourceFileId = hexBytes("00000000000000000000000000000003")
        let destinationFileId = hexBytes("00000000000000000000000000000004")
        let sourceChildDirectoryId = hexBytes("00000000000000000000000000000005")
        let destinationChildDirectoryId = hexBytes("00000000000000000000000000000006")
        let inbound = try framed([
            try smb2CreateResponse(fileId: sourceRootId, messageId: 0, treeId: 0x3344),
            try smb2CreateResponse(fileId: destinationRootId, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344),
            try smb2QueryDirectoryResponse(
                entries: [
                    SMBTestWire.makeDirectoryEntry(name: "a.txt", isDirectory: false, fileSize: 4, nextOffset: 0)
                ],
                messageId: 3,
                treeId: 0x3344
            ),
            try smb2CreateResponse(fileId: sourceFileId, messageId: 4, treeId: 0x3344, size: 4),
            try smb2CreateResponse(fileId: destinationFileId, messageId: 5, treeId: 0x3344),
            try smb2IoctlResponse(output: [], status: SMB2Status.notSupported, messageId: 6, treeId: 0x3344, fileId: sourceFileId, ctlCode: SMB2Ioctl.fsctlSrvRequestResumeKey),
            try smb2ReadResponse(Array("data".utf8), messageId: 7, treeId: 0x3344),
            try smb2WriteResponse(count: 4, messageId: 8, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 9, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 10, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 11, treeId: 0x3344),
            try smb2QueryDirectoryResponse(
                entries: [
                    SMBTestWire.makeDirectoryEntry(name: "child", isDirectory: true, nextOffset: 0)
                ],
                messageId: 12,
                treeId: 0x3344
            ),
            try smb2CreateResponse(fileId: sourceChildDirectoryId, messageId: 13, treeId: 0x3344),
            try smb2CreateResponse(fileId: destinationChildDirectoryId, messageId: 14, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 15, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 16, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 17, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 18, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 19, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        try await session.copyDirectory(treeId: 0x3344, fromPath: "src", toPath: "dst", overwrite: false)

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.map { try? SMB2Header.decode($0).command }, [
            SMB2Commands.create,
            SMB2Commands.create,
            SMB2Commands.close,
            SMB2Commands.queryDirectory,
            SMB2Commands.create,
            SMB2Commands.create,
            SMB2Commands.ioctl,
            SMB2Commands.read,
            SMB2Commands.write,
            SMB2Commands.flush,
            SMB2Commands.close,
            SMB2Commands.close,
            SMB2Commands.queryDirectory,
            SMB2Commands.create,
            SMB2Commands.create,
            SMB2Commands.close,
            SMB2Commands.queryDirectory,
            SMB2Commands.close,
            SMB2Commands.queryDirectory,
            SMB2Commands.close
        ])
        XCTAssertEqual(readUInt32LE(requests[1], at: 100), 0x0000_0002)
        let destinationRequest = try XCTUnwrap(requests.dropFirst(5).first)
        XCTAssertEqual(readUInt32LE(destinationRequest, at: 100), 0x0000_0002)
        XCTAssertEqual(readUInt32LE(requests[6], at: 68), SMB2Ioctl.fsctlSrvRequestResumeKey)
        XCTAssertEqual(Array(requests[8][112..<requests[8].count]), Array("data".utf8))
        XCTAssertEqual(readUInt32LE(requests[14], at: 100), 0x0000_0002)
    }

    func testSessionCopyDirectoryContinueOnErrorAggregatesAndContinues() async throws {
        let sourceRootId = hexBytes("00000000000000000000000000000011")
        let destinationRootId = hexBytes("00000000000000000000000000000012")
        let failedSourceId = hexBytes("00000000000000000000000000000013")
        let okSourceId = hexBytes("00000000000000000000000000000014")
        let okDestinationId = hexBytes("00000000000000000000000000000015")
        let inbound = try framed([
            try smb2CreateResponse(fileId: sourceRootId, messageId: 0, treeId: 0x3344),
            try smb2CreateResponse(fileId: destinationRootId, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344),
            try smb2QueryDirectoryResponse(
                entries: [SMBTestWire.makeDirectoryEntry(name: "bad.txt", isDirectory: false, fileSize: 0, nextOffset: 0)],
                messageId: 3,
                treeId: 0x3344
            ),
            try smb2CreateResponse(fileId: failedSourceId, messageId: 4, treeId: 0x3344, size: 0),
            try smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.create, messageId: 5, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            try smb2QueryDirectoryResponse(
                entries: [SMBTestWire.makeDirectoryEntry(name: "ok.txt", isDirectory: false, fileSize: 0, nextOffset: 0)],
                messageId: 7,
                treeId: 0x3344
            ),
            try smb2CreateResponse(fileId: okSourceId, messageId: 8, treeId: 0x3344, size: 0),
            try smb2CreateResponse(fileId: okDestinationId, messageId: 9, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 10, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 11, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 12, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 13, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 14, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        do {
            try await session.copyDirectory(
                treeId: 0x3344,
                fromPath: "src",
                toPath: "dst",
                overwrite: false,
                continueOnError: true
            )
            XCTFail("expected recursiveOperationIncomplete")
        } catch let SMBError.recursiveOperationIncomplete(failures) {
            XCTAssertEqual(failures.count, 1)
            XCTAssertEqual(failures[0].path, "src\\bad.txt")
            XCTAssertEqual(failures[0].error, .accessDenied(status: SMB2Status.accessDenied, operation: "CREATE"))
            let requests = try unframed(transport.outbound)
            XCTAssertEqual(requests.count, 15)
            XCTAssertEqual(try SMB2Header.decode(requests[8]).command, SMB2Commands.create)
        } catch {
            XCTFail("expected recursiveOperationIncomplete, got \(error)")
        }
    }

    func testSessionCopyDirectoryDefaultAbortsOnFirstEntryFailure() async throws {
        let sourceRootId = hexBytes("00000000000000000000000000000021")
        let destinationRootId = hexBytes("00000000000000000000000000000022")
        let failedSourceId = hexBytes("00000000000000000000000000000023")
        let inbound = try framed([
            try smb2CreateResponse(fileId: sourceRootId, messageId: 0, treeId: 0x3344),
            try smb2CreateResponse(fileId: destinationRootId, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344),
            try smb2QueryDirectoryResponse(
                entries: [SMBTestWire.makeDirectoryEntry(name: "bad.txt", isDirectory: false, fileSize: 0, nextOffset: 0)],
                messageId: 3,
                treeId: 0x3344
            ),
            try smb2CreateResponse(fileId: failedSourceId, messageId: 4, treeId: 0x3344, size: 0),
            try smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.create, messageId: 5, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        do {
            try await session.copyDirectory(treeId: 0x3344, fromPath: "src", toPath: "dst", overwrite: false)
            XCTFail("expected accessDenied")
        } catch SMBError.accessDenied {
            let requests = try unframed(transport.outbound)
            XCTAssertEqual(requests.count, 8)
        } catch {
            XCTFail("expected accessDenied, got \(error)")
        }
    }

    func testSessionCopyDirectorySkipExistingSkipsCollidingFile() async throws {
        let sourceRootId = hexBytes("00000000000000000000000000000031")
        let destinationRootId = hexBytes("00000000000000000000000000000032")
        let sourceFileId = hexBytes("00000000000000000000000000000033")
        let inbound = try framed([
            try smb2CreateResponse(fileId: sourceRootId, messageId: 0, treeId: 0x3344),
            try smb2CreateResponse(fileId: destinationRootId, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344),
            try smb2QueryDirectoryResponse(
                entries: [SMBTestWire.makeDirectoryEntry(name: "exists.txt", isDirectory: false, fileSize: 0, nextOffset: 0)],
                messageId: 3,
                treeId: 0x3344
            ),
            try smb2CreateResponse(fileId: sourceFileId, messageId: 4, treeId: 0x3344, size: 0),
            try smb2StatusResponse(status: SMB2Status.objectNameCollision, command: SMB2Commands.create, messageId: 5, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 7, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 8, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        let recorder = RecursiveActionRecorder()

        try await session.copyDirectory(
            treeId: 0x3344,
            fromPath: "src",
            toPath: "dst",
            overwrite: true,
            skipExisting: true
        ) { action in
            recorder.append(action)
        }

        let requests = try unframed(transport.outbound)
        let destinationRequest = try XCTUnwrap(requests.dropFirst(5).first)
        XCTAssertEqual(readUInt32LE(destinationRequest, at: 100), 0x0000_0002)
        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .mkdir, path: "dst", relativePath: ""),
            SMBRecursiveAction(kind: .skip, path: "dst\\exists.txt", relativePath: "exists.txt")
        ])
        XCTAssertEqual(try unframed(transport.outbound).map { try? SMB2Header.decode($0).command }, [
            SMB2Commands.create,
            SMB2Commands.create,
            SMB2Commands.close,
            SMB2Commands.queryDirectory,
            SMB2Commands.create,
            SMB2Commands.create,
            SMB2Commands.close,
            SMB2Commands.queryDirectory,
            SMB2Commands.close
        ])
    }

    func testSessionCopyDirectorySkipExistingSkipsCollidingDestinationRoot() async throws {
        let sourceRootId = hexBytes("00000000000000000000000000000034")
        let inbound = try framed([
            try smb2CreateResponse(fileId: sourceRootId, messageId: 0, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.objectNameCollision, command: SMB2Commands.create, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )
        let recorder = RecursiveActionRecorder()

        try await session.copyDirectory(
            treeId: 0x3344,
            fromPath: "src",
            toPath: "dst",
            overwrite: true,
            skipExisting: true
        ) { action in
            recorder.append(action)
        }

        XCTAssertEqual(recorder.actions, [SMBRecursiveAction(kind: .skip, path: "dst", relativePath: "")])
        XCTAssertEqual(try unframed(transport.outbound).map { try? SMB2Header.decode($0).command }, [
            SMB2Commands.create,
            SMB2Commands.create,
            SMB2Commands.close
        ])
    }

    func testSessionCopyDirectoryDryRunDoesNotSendDestinationMutations() async throws {
        let sourceRootId = hexBytes("00000000000000000000000000000041")
        let inbound = try framed([
            try smb2CreateResponse(fileId: sourceRootId, messageId: 0, treeId: 0x3344),
            try smb2QueryDirectoryResponse(
                entries: [SMBTestWire.makeDirectoryEntry(name: "a.txt", isDirectory: false, fileSize: 0, nextOffset: 0)],
                messageId: 1,
                treeId: 0x3344
            ),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 2, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 3, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )
        let recorder = RecursiveActionRecorder()

        try await session.copyDirectory(
            treeId: 0x3344,
            fromPath: "src",
            toPath: "dst",
            overwrite: false,
            dryRun: true
        ) { action in
            recorder.append(action)
        }

        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .mkdir, path: "dst", relativePath: ""),
            SMBRecursiveAction(kind: .copy, path: "dst\\a.txt", relativePath: "a.txt")
        ])
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.map { try? SMB2Header.decode($0).command }, [
            SMB2Commands.create,
            SMB2Commands.queryDirectory,
            SMB2Commands.queryDirectory,
            SMB2Commands.close
        ])
    }

    /// A source child whose name cannot be decoded is not copied, so the copy must not end as complete; the failure names
    /// the source directory (issue 195 記録 9).
    func testSessionCopyDirectoryRecordsAChildWhoseNameCannotBeDecoded() async throws {
        let inbound = try framed([
            try smb2CreateResponse(fileId: hexBytes("00000000000000000000000000000041"), messageId: 0, treeId: 0x3344),
            try smb2QueryDirectoryResponse(
                entries: [SMBTestWire.makeDirectoryEntry(name: "", isDirectory: false, nextOffset: 0, rawName: [0x00, 0xD8])],
                messageId: 1,
                treeId: 0x3344
            ),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 2, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 3, treeId: 0x3344)
        ])
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(InMemoryTransport(inbound: inbound)),
            signingKey: testSessionSigningKey
        )

        do {
            try await session.copyDirectory(
                treeId: 0x3344, fromPath: "src", toPath: "dst", overwrite: false, continueOnError: true, dryRun: true
            ) { _ in }
            XCTFail("expected the left-out child to be reported")
        } catch let SMBError.recursiveOperationIncomplete(failures) {
            XCTAssertEqual(failures.map(\.path), ["src"])
        }
    }

    func testSessionCopyDirectorySkipsReparsePointWithoutFollowingTarget() async throws {
        let sourceRootId = hexBytes("00000000000000000000000000000042")
        let inbound = try framed([
            try smb2CreateResponse(fileId: sourceRootId, messageId: 0, treeId: 0x3344),
            try smb2QueryDirectoryResponse(
                entries: [
                    SMBTestWire.makeDirectoryEntry(
                        name: "linked-directory",
                        isDirectory: true,
                        nextOffset: 0,
                        attributes: SMBFileAttributes.directory | SMBFileAttributes.reparsePoint
                    )
                ],
                messageId: 1,
                treeId: 0x3344
            ),
            try smb2StatusResponse(
                status: SMB2Status.noMoreFiles,
                command: SMB2Commands.queryDirectory,
                messageId: 2,
                treeId: 0x3344
            ),
            try smb2StatusResponse(
                status: SMB2Status.success,
                command: SMB2Commands.close,
                messageId: 3,
                treeId: 0x3344
            )
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )
        let recorder = RecursiveActionRecorder()

        try await session.copyDirectory(
            treeId: 0x3344,
            fromPath: "src",
            toPath: "dst",
            overwrite: false,
            dryRun: true
        ) { action in
            recorder.append(action)
        }

        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .mkdir, path: "dst", relativePath: ""),
            SMBRecursiveAction(kind: .skip, path: "dst\\linked-directory", relativePath: "linked-directory")
        ])
        XCTAssertEqual(try unframed(transport.outbound).map { try SMB2Header.decode($0).command }, [
            SMB2Commands.create,
            SMB2Commands.queryDirectory,
            SMB2Commands.queryDirectory,
            SMB2Commands.close
        ])
    }

    func testSessionCopyDirectoryRejectsUnsafeServerEntryBeforeChildOperation() async throws {
        let sourceRootId = hexBytes("00000000000000000000000000000047")
        let inbound = try framed([
            try smb2CreateResponse(fileId: sourceRootId, messageId: 0, treeId: 0x3344),
            try smb2QueryDirectoryResponse(
                entries: [SMBTestWire.makeDirectoryEntry(name: "bad\\name", isDirectory: true, nextOffset: 0)],
                messageId: 1,
                treeId: 0x3344
            ),
            try smb2StatusResponse(
                status: SMB2Status.success,
                command: SMB2Commands.close,
                messageId: 2,
                treeId: 0x3344
            )
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        do {
            try await session.copyDirectory(
                treeId: 0x3344,
                fromPath: "src",
                toPath: "dst",
                overwrite: false,
                dryRun: true
            )
            XCTFail("expected unsafe directory entry rejection")
        } catch SMBCodecError.invalidValue(#"invalid directory entry name "bad\\name": it holds a path separator"#) {
        }

        XCTAssertEqual(try unframed(transport.outbound).map { try SMB2Header.decode($0).command }, [
            SMB2Commands.create,
            SMB2Commands.queryDirectory,
            SMB2Commands.close
        ])
    }

    func testSessionCopyDirectoryDryRunFiltersRecursiveFiles() async throws {
        let sourceRootId = hexBytes("00000000000000000000000000000051")
        let sourceChildId = hexBytes("00000000000000000000000000000052")
        let inbound = try framed([
            try smb2CreateResponse(fileId: sourceRootId, messageId: 0, treeId: 0x3344),
            try smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "keep.log", isDirectory: false, fileSize: 0, nextOffset: 128),
                SMBTestWire.makeDirectoryEntry(name: "skip.tmp", isDirectory: false, fileSize: 0, nextOffset: 256),
                SMBTestWire.makeDirectoryEntry(name: "nested", isDirectory: true, nextOffset: 0)
            ], messageId: 1, treeId: 0x3344),
            try smb2CreateResponse(fileId: sourceChildId, messageId: 2, treeId: 0x3344),
            try smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "child.log", isDirectory: false, fileSize: 0, nextOffset: 128),
                SMBTestWire.makeDirectoryEntry(name: "skip.log", isDirectory: false, fileSize: 0, nextOffset: 0)
            ], messageId: 3, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 4, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 5, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )
        let recorder = RecursiveActionRecorder()

        try await session.copyDirectory(
            treeId: 0x3344,
            fromPath: "src",
            toPath: "dst",
            overwrite: false,
            dryRun: true,
            include: ["*.log"],
            exclude: ["nested/skip*"]
        ) { action in
            recorder.append(action)
        }

        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .mkdir, path: "dst", relativePath: ""),
            SMBRecursiveAction(kind: .copy, path: "dst\\keep.log", relativePath: "keep.log"),
            SMBRecursiveAction(kind: .mkdir, path: "dst\\nested", relativePath: "nested"),
            SMBRecursiveAction(kind: .copy, path: "dst\\nested\\child.log", relativePath: "nested\\child.log")
        ])
    }

    // SMB2 ERROR Response (MS-SMB2 §2.2.2): StructureSize=9, ErrorContextCount, Reserved,
    // ByteCount, ErrorData. Servers return this (not the IOCTL response) when an IOCTL fails,
    // e.g. copychunk unsupported → STATUS_INVALID_DEVICE_REQUEST.
    private func smb2ErrorResponse(status: UInt32, command: UInt16, messageId: UInt64, treeId: UInt32) throws -> [UInt8] {
        var response = try SMB2Header(status: status, command: command, messageId: messageId, treeId: treeId).encode()
        response.append(contentsOf: [9, 0, 0, 0, 0, 0, 0, 0, 0])
        return response
    }

    // MARK: - Copy into an ancestor (issue 250)

    func testSessionCopyDirectoryIntoAnAncestorIsRefusedBeforeWritingWhenTheSourceContainsItsOwnName() async throws {
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: hexBytes("00000000000000000000000000000051"), messageId: 0, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 1, treeId: 0x3344)
        ]), mode: .eofWhenDrained)
        let session = copyTestSession(transport)

        do {
            try await session.copyDirectory(treeId: 0x3344, fromPath: "a\\b", toPath: "a", overwrite: true)
            XCTFail("expected the copy into the ancestor to be refused")
        } catch SMBError.invalidRecursion(let message) {
            XCTAssertTrue(message.contains("a\\b\\b"), message)
        }
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 2, "only the existence check of a\\b\\b and its CLOSE, no write")
        XCTAssertEqual(try createRequestName(requests.first ?? []), "a\\b\\b")
    }

    func testSessionCopyDirectoryIntoAnAncestorProceedsWhenTheSourceLacksItsOwnName() async throws {
        let transport = InMemoryTransport(inbound: try framed([
            try smb2StatusResponse(status: SMB2Status.objectNameNotFound, command: SMB2Commands.create, messageId: 0, treeId: 0x3344),
            try smb2CreateResponse(fileId: hexBytes("00000000000000000000000000000061"), messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.objectNameCollision, command: SMB2Commands.create, messageId: 2, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 3, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 4, treeId: 0x3344)
        ]), mode: .eofWhenDrained)
        let session = copyTestSession(transport)

        try await session.copyDirectory(treeId: 0x3344, fromPath: "a\\b", toPath: "a", overwrite: true)

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(try requests.prefix(3).map(createRequestName), ["a\\b\\b", "a\\b", "a"])
    }

    /// Without `overwrite` the destination mkdir stops the copy before any file is written, so there is nothing to check.
    func testSessionCopyDirectoryIntoAnAncestorWithoutOverwriteSendsNoExistenceCheck() async throws {
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: hexBytes("00000000000000000000000000000071"), messageId: 0, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.objectNameCollision, command: SMB2Commands.create, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ]), mode: .eofWhenDrained)
        let session = copyTestSession(transport)

        do {
            try await session.copyDirectory(treeId: 0x3344, fromPath: "a\\b", toPath: "a", overwrite: false)
            XCTFail("expected the name collision of the destination")
        } catch SMBError.nameCollision {
        }
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(try createRequestName(requests.first ?? []), "a\\b")
    }

    private func copyTestSession(_ transport: InMemoryTransport) -> SMBSession {
        SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )
    }
}
