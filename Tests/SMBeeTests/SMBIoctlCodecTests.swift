import XCTest
@testable import SMBee

final class SMBIoctlCodecTests: SMBeeTestCase, SMBeeTestHelpers {
    /// The values of MS-FSCC 2.3 and MS-SMB2 2.2.31. A wrong one is refused by the server and can look like a server
    /// without the feature: COPYCHUNK_WRITE was wrong and every copy fell back to READ and WRITE (issue 320).
    func testFsctlCodesMatchTheSpecification() {
        XCTAssertEqual(SMB2Ioctl.fsctlPipeTransceive, 0x0011_C017)
        XCTAssertEqual(SMB2Ioctl.fsctlDfsGetReferrals, 0x0006_0194)
        XCTAssertEqual(SMB2Ioctl.fsctlGetReparsePoint, 0x0009_00A8)
        XCTAssertEqual(SMB2Ioctl.fsctlSetReparsePoint, 0x0009_00A4)
        XCTAssertEqual(SMB2Ioctl.fsctlSrvRequestResumeKey, 0x0014_0078)
        XCTAssertEqual(SMB2Ioctl.fsctlSrvCopychunkWrite, 0x0014_80F2)
        XCTAssertEqual(SMB2Ioctl.fsctlSetSparse, 0x0009_00C4)
        XCTAssertEqual(SMB2Ioctl.fsctlSetZeroData, 0x0009_80C8)
        XCTAssertEqual(SMB2Ioctl.fsctlQueryAllocatedRanges, 0x0009_40CF)
        XCTAssertEqual(SMB2ValidateNegotiateInfo.ctlCode, 0x0014_0204)
    }

    /// The other wire values that the tests otherwise compare only with the constant itself. The sources are MS-SMB2
    /// 2.2.10, 2.2.14 and 2.2.26.1, MS-FSCC 2.1.2.1 and 2.6, MS-ERREF 2.3.1, MS-LSAD 2.2.1.1.2 and C706 12.6.4.
    func testWireConstantsMatchTheSpecification() {
        XCTAssertEqual(SMBTreeConnectConstants.shareFlagEncryptData, 0x0000_8000)
        XCTAssertEqual(SMBTreeConnectConstants.shareCapDFS, 0x0000_0008)
        XCTAssertEqual(SMB2Create.createActionCreated, 2)
        XCTAssertEqual(SMB2LockElement.sharedLock, 0x0000_0001)
        XCTAssertEqual(SMB2LockElement.exclusiveLock, 0x0000_0002)
        XCTAssertEqual(SMB2LockElement.unlock, 0x0000_0004)
        XCTAssertEqual(SMB2LockElement.failImmediately, 0x0000_0010)
        XCTAssertEqual(SMBFileAttributes.reparsePoint, 0x0000_0400)
        XCTAssertEqual(SMBReparseTags.dfs, 0x8000_000A)
        XCTAssertEqual(SMBReparseTags.lxSymlink, 0xA000_001D)
        XCTAssertEqual(SMB2Status.notifyEnumDir, 0x0000_010C)
        XCTAssertEqual(LSARPC.policyLookupNames, 0x0000_0800)
        XCTAssertEqual(LSARPC.statusSomeNotMapped, 0x0000_0107)
        XCTAssertEqual(LSARPC.statusNoneMapped, 0xC000_0073)
        XCTAssertEqual(DCERPC.pduTypeBind, 11)
    }

    func testSparseFileFsctlCodecs() throws {
        XCTAssertEqual(SMB2SparseFile.encodeSetSparseInput(true), [1])
        XCTAssertEqual(SMB2SparseFile.encodeSetSparseInput(false), [0])

        let zero = try SMB2SparseFile.encodeSetZeroDataInput(offset: 0x10, length: 0x20)
        XCTAssertEqual(readUInt64LE(zero, at: 0), 0x10) // FileOffset
        XCTAssertEqual(readUInt64LE(zero, at: 8), 0x30) // BeyondFinalZero = offset + length
        XCTAssertThrowsError(try SMB2SparseFile.encodeSetZeroDataInput(offset: .max, length: 1))

        let query = SMB2SparseFile.encodeQueryAllocatedRangesInput(offset: 0, length: 0x1000)
        XCTAssertEqual(readUInt64LE(query, at: 0), 0)
        XCTAssertEqual(readUInt64LE(query, at: 8), 0x1000)
    }

    func testSparseFileAllocatedRangesDecode() throws {
        XCTAssertEqual(try SMB2SparseFile.decodeAllocatedRanges([]), [])

        var writer = SMBByteWriter()
        writer.writeUInt64LE(0)
        writer.writeUInt64LE(4096)
        writer.writeUInt64LE(8192)
        writer.writeUInt64LE(4096)
        XCTAssertEqual(try SMB2SparseFile.decodeAllocatedRanges(writer.bytes), [
            SMBAllocatedRange(offset: 0, length: 4096),
            SMBAllocatedRange(offset: 8192, length: 4096)
        ])

        XCTAssertThrowsError(try SMB2SparseFile.decodeAllocatedRanges([0, 1, 2]))
    }

    func testSMB2IoctlPipeTransceiveRequestEncodesInputBuffer() throws {
        let fileId = (0x10...0x1f).map(UInt8.init)
        let input: [UInt8] = [0xaa, 0xbb, 0xcc]
        let request = try SMB2Ioctl.encodeRequest(
            messageId: 9,
            sessionId: 0x1122,
            treeId: 0x3344,
            fileId: fileId,
            ctlCode: SMB2Ioctl.fsctlPipeTransceive,
            input: input,
            maxOutputResponse: 65_536
        )

        XCTAssertEqual(readUInt16LE(request, at: 64), 57)
        XCTAssertEqual(readUInt32LE(request, at: 68), SMB2Ioctl.fsctlPipeTransceive)
        XCTAssertEqual(Array(request[72..<88]), fileId)
        XCTAssertEqual(readUInt32LE(request, at: 88), 120)
        XCTAssertEqual(readUInt32LE(request, at: 92), UInt32(input.count))
        XCTAssertEqual(readUInt32LE(request, at: 96), 0, "MaxInputResponse")
        // Only VALIDATE_NEGOTIATE points OutputOffset at its input (issue 295 F).
        XCTAssertEqual(readUInt32LE(request, at: 100), 0, "OutputOffset")
        XCTAssertEqual(readUInt32LE(request, at: 104), 0, "OutputCount")
        XCTAssertEqual(readUInt32LE(request, at: 108), 65_536)
        XCTAssertEqual(readUInt32LE(request, at: 112), 1)
        XCTAssertEqual(readUInt32LE(request, at: 116), 0, "Reserved2")
        XCTAssertEqual(Array(request[120..<123]), input)
    }

    func testSMB2IoctlResponseDecodesOutputBuffer() throws {
        let fileId = (0x20...0x2f).map(UInt8.init)
        let output: [UInt8] = [0xde, 0xad, 0xbe, 0xef]
        var response = try SMB2Header(command: SMB2Commands.ioctl, messageId: 9, treeId: 0x3344, sessionId: 0x1122).encode()
        response.append(contentsOf: Array(repeating: 0, count: 56))
        writeUInt16LE(49, to: &response, at: 64)
        writeUInt32LE(SMB2Ioctl.fsctlPipeTransceive, to: &response, at: 68)
        response.replaceSubrange(72..<88, with: fileId)
        writeUInt32LE(120, to: &response, at: 96)
        writeUInt32LE(UInt32(output.count), to: &response, at: 100)
        response.append(contentsOf: output)

        XCTAssertEqual(try SMB2Ioctl.decodeResponse(response), output)
    }

    func testSMB2ReparsePointDecodesSymbolicLinkBuffer() throws {
        let reparsePoint = try SMB2ReparsePoint.decode(
            reparseSymlinkBuffer(substituteName: "\\??\\C:\\target.txt", printName: "target.txt", flags: 1)
        )

        XCTAssertEqual(reparsePoint.tag, SMBReparseTags.symlink)
        XCTAssertEqual(reparsePoint.kind, .symlink)
        XCTAssertEqual(reparsePoint.substituteName, "\\??\\C:\\target.txt")
        XCTAssertEqual(reparsePoint.printName, "target.txt")
        XCTAssertEqual(reparsePoint.flags, 1)
    }

    func testSMB2ReparsePointDecodesMountPointBuffer() throws {
        let reparsePoint = try SMB2ReparsePoint.decode(
            reparseMountPointBuffer(substituteName: "\\??\\C:\\target", printName: "target")
        )

        XCTAssertEqual(reparsePoint.tag, SMBReparseTags.mountPoint)
        XCTAssertEqual(reparsePoint.kind, .mountPoint)
        XCTAssertEqual(reparsePoint.substituteName, "\\??\\C:\\target")
        XCTAssertEqual(reparsePoint.printName, "target")
        XCTAssertNil(reparsePoint.flags)
    }

    func testSMB2ReparsePointDecodesLxSymlinkBuffer() throws {
        // REPARSE_DATA_BUFFER: tag + dataLength + reserved, then Version(=2) + UTF-8 target.
        let target = Array("../relative/target".utf8)
        var writer = SMBByteWriter()
        writer.writeUInt32LE(SMBReparseTags.lxSymlink)
        writer.writeUInt16LE(UInt16(4 + target.count))
        writer.writeUInt16LE(0)
        writer.writeUInt32LE(2)
        writer.writeBytes(target)

        let reparsePoint = try SMB2ReparsePoint.decode(writer.bytes)
        XCTAssertEqual(reparsePoint.kind, .lxSymlink)
        XCTAssertEqual(reparsePoint.substituteName, "../relative/target")
        XCTAssertNil(reparsePoint.printName)
    }

    func testSMB2ReparsePointKeepsDfsAndNfsDataOpaque() throws {
        // MS-FSCC: DFS/NFS reparse data is server-side only; clients treat it as opaque.
        for tag in [SMBReparseTags.dfs, SMBReparseTags.nfs] {
            var writer = SMBByteWriter()
            writer.writeUInt32LE(tag)
            writer.writeUInt16LE(4)
            writer.writeUInt16LE(0)
            writer.writeBytes([0xde, 0xad, 0xbe, 0xef])

            let reparsePoint = try SMB2ReparsePoint.decode(writer.bytes)
            XCTAssertEqual(reparsePoint.tag, tag)
            XCTAssertNil(reparsePoint.substituteName)
            XCTAssertEqual(reparsePoint.rawData, [0xde, 0xad, 0xbe, 0xef])
        }
        XCTAssertEqual(SMBReparseTags.nfs, 0x8000_0014)
        XCTAssertEqual(SMBReparseKind(tag: 0x8000_0014), .nfs)
    }

    func testSMB2DfsReferralRequestInputEncodesMaxLevelAndNullTerminatedPath() throws {
        let input = SMB2DfsReferral.encodeRequestInput(path: "\\\\server\\dfsroot\\link", maxLevel: 4)

        XCTAssertEqual(readUInt16LE(input, at: 0), 4)
        XCTAssertEqual(Array(input[2..<input.count - 2]), NTLM.utf16le("\\\\server\\dfsroot\\link"))
        XCTAssertEqual(Array(input[(input.count - 2)..<input.count]), [0, 0])
    }

    func testDfsTargetParsesUncShareAddress() throws {
        let target = try SMBDfsReferralTarget.parse(networkAddress: "\\\\target.example\\public")
        XCTAssertEqual(target.host, "target.example")
        XCTAssertEqual(target.share, "public")
        XCTAssertThrowsError(try SMBDfsReferralTarget.parse(networkAddress: "not-a-unc-target"))
    }

    func testDfsReferralCacheHonorsTTL() async throws {
        let cache = SMBDfsReferralCache()
        let credential = SMBCredential(username: "user", password: "pass", domain: "DOMAIN")
        let key = SMBDfsReferralCache.Key(host: "SERVER", port: 445, path: "\\\\server\\dfsroot\\link", credential: credential, securityPolicy: SMBSecurityPolicy())
        let referral = SMBDfsReferralResult(pathConsumed: 0, headerFlags: 0, referrals: [])

        await cache.put(referral, for: key, ttl: 1)
        let cached = await cache.get(key)
        XCTAssertEqual(cached?.pathConsumed, 0)

        await cache.put(referral, for: key, ttl: 0)
        let expired = await cache.get(key)
        XCTAssertNil(expired)
    }

    /// A server's TTL is capped: the process-wide cache must not keep a referral, and the host it names, for days (issue 131 L8).
    func testDfsReferralCacheCapsTheServersTTL() async throws {
        let clock = ReferralCacheClock()
        let cache = SMBDfsReferralCache(maximumTTL: 1800, now: { clock.now })
        let key = SMBDfsReferralCache.Key(
            host: "server", port: 445, path: "\\\\server\\dfsroot\\link",
            credential: SMBCredential(username: "user", password: "pass"), securityPolicy: SMBSecurityPolicy()
        )
        let referral = SMBDfsReferralResult(pathConsumed: 0, headerFlags: 0, referrals: [])

        await cache.put(referral, for: key, ttl: UInt32.max)
        clock.advance(1799)
        let beforeCap = await cache.get(key)
        XCTAssertNotNil(beforeCap)
        clock.advance(2)
        let afterCap = await cache.get(key)
        XCTAssertNil(afterCap)

        // A TTL under the cap is kept as the server gave it.
        await cache.put(referral, for: key, ttl: 10)
        clock.advance(11)
        let afterShortTTL = await cache.get(key)
        XCTAssertNil(afterShortTTL)
    }

    func testDfsReferralCacheKeySeparatesCredentialIdentities() throws {
        let path = "\\\\server\\dfsroot\\link"
        let passwordCredential = SMBCredential(username: "user", password: "pass", domain: "DOMAIN")
        let otherUser = SMBCredential(username: "other", password: "pass", domain: "DOMAIN")
        let ntHashCredential = try SMBCredential(username: "user", ntHash: Array(repeating: 0x11, count: 16), domain: "DOMAIN")

        let passwordKey = SMBDfsReferralCache.Key(host: "server", port: 445, path: path, credential: passwordCredential, securityPolicy: SMBSecurityPolicy())
        XCTAssertNotEqual(passwordKey, SMBDfsReferralCache.Key(host: "server", port: 445, path: path, credential: otherUser, securityPolicy: SMBSecurityPolicy()))
        XCTAssertNotEqual(passwordKey, SMBDfsReferralCache.Key(host: "server", port: 445, path: path, credential: ntHashCredential, securityPolicy: SMBSecurityPolicy()))
        // An anonymous session must not share referrals with a password credential whose user and domain are empty (issue 147).
        let emptyPassword = SMBCredential(username: "", password: "")
        XCTAssertFalse(emptyPassword.isAnonymous)
        XCTAssertNotEqual(
            SMBDfsReferralCache.Key(host: "server", port: 445, path: path, credential: .anonymous, securityPolicy: SMBSecurityPolicy()),
            SMBDfsReferralCache.Key(host: "server", port: 445, path: path, credential: emptyPassword, securityPolicy: SMBSecurityPolicy())
        )
        // Issue 118: a referral fetched under a weaker policy must not answer a stricter lookup.
        XCTAssertNotEqual(passwordKey, SMBDfsReferralCache.Key(
            host: "server", port: 445, path: path, credential: passwordCredential,
            securityPolicy: SMBSecurityPolicy(requireEncryption: true)
        ))
    }

    func testDfsReferralCacheBoundsEntryCount() async throws {
        let cache = SMBDfsReferralCache(maximumEntries: 1)
        let credential = SMBCredential(username: "user", password: "pass")
        let first = SMBDfsReferralCache.Key(host: "server", port: 445, path: "\\\\server\\dfsroot\\one", credential: credential, securityPolicy: SMBSecurityPolicy())
        let second = SMBDfsReferralCache.Key(host: "server", port: 445, path: "\\\\server\\dfsroot\\two", credential: credential, securityPolicy: SMBSecurityPolicy())
        let referral = SMBDfsReferralResult(pathConsumed: 0, headerFlags: 0, referrals: [])

        await cache.put(referral, for: first, ttl: 1)
        await cache.put(referral, for: second, ttl: 60)
        let count = await cache.countForTesting
        let firstEntry = await cache.get(first)
        let secondEntry = await cache.get(second)
        XCTAssertEqual(count, 1)
        XCTAssertNil(firstEntry)
        XCTAssertNotNil(secondEntry)
    }

    func testDfsPathSuffixAccountsForUncPathConsumedConvention() throws {
        let path = "\\\\127.0.0.1\\dfsroot\\chain-link\\known.txt"
        // Samba reports 58 bytes for the 30 UTF-16 code units through chain-link,
        // excluding one leading UNC separator.
        XCTAssertEqual(try SMBClient.dfsPathSuffix(path, consumedUTF16Bytes: 58), "\\known.txt")
    }

    func testSMB2DfsReferralResponseDecodesV3Entries() throws {
        let response = makeDfsReferralResponse(entries: [
            makeDfsReferralV3Entry(
                serverType: 0,
                flags: 0,
                ttl: 300,
                dfsPath: "\\\\server\\dfsroot\\link",
                alternatePath: "\\\\server\\dfsroot\\link",
                networkAddress: "\\\\target-a\\share"
            ),
            makeDfsReferralV3Entry(
                serverType: 1,
                flags: 0,
                ttl: 120,
                dfsPath: "\\\\server\\dfsroot",
                alternatePath: nil,
                networkAddress: "\\\\target-b\\share"
            )
        ])

        let decoded = try SMB2DfsReferral.decodeResponse(response)

        XCTAssertEqual(decoded.pathConsumed, 44)
        XCTAssertEqual(decoded.headerFlags, 0x0000_0002)
        XCTAssertEqual(decoded.referrals.count, 2)
        XCTAssertEqual(decoded.referrals[0].serverType, 0)
        XCTAssertEqual(decoded.referrals[0].timeToLive, 300)
        XCTAssertEqual(decoded.referrals[0].dfsPath, "\\\\server\\dfsroot\\link")
        XCTAssertEqual(decoded.referrals[0].networkAddress, "\\\\target-a\\share")
        XCTAssertEqual(decoded.referrals[1].serverType, 1)
        XCTAssertEqual(decoded.referrals[1].alternatePath, nil)
        XCTAssertEqual(decoded.referrals[1].networkAddress, "\\\\target-b\\share")
        XCTAssertEqual(decoded.targets, [
            try SMBDfsReferralTarget(host: "target-a", share: "share"),
            try SMBDfsReferralTarget(host: "target-b", share: "share")
        ])
    }

    func testSMB2DfsReferralResponseSkipsUnknownVersionBySize() throws {
        var unknown = [UInt8]()
        appendUInt16LE(99, to: &unknown)
        appendUInt16LE(12, to: &unknown)
        unknown.append(contentsOf: Array(repeating: 0xaa, count: 8))
        let response = makeDfsReferralResponse(entries: [
            unknown,
            makeDfsReferralV3Entry(
                serverType: 0,
                flags: 0,
                ttl: 60,
                dfsPath: "\\\\server\\dfsroot\\link",
                alternatePath: nil,
                networkAddress: "\\\\target\\share"
            )
        ])

        let decoded = try SMB2DfsReferral.decodeResponse(response)

        XCTAssertEqual(decoded.referrals.count, 1)
        XCTAssertEqual(decoded.referrals[0].versionNumber, 3)
        XCTAssertEqual(decoded.referrals[0].networkAddress, "\\\\target\\share")
        XCTAssertEqual(decoded.unreadReferralVersions, [99])
    }

    func testSMB2DfsReferralResponseSurvivesEveryPrefixAndOneByteChange() throws {
        let response = makeDfsReferralResponse(entries: [
            makeDfsReferralV3Entry(
                serverType: 1, flags: 0, ttl: 120, dfsPath: "\\\\server\\dfsroot", alternatePath: "\\\\server\\alt",
                networkAddress: "\\\\target-a\\share"
            )
        ])
        try assertDecoderSurvivesPrefixesAndOneByteChanges("DFS referral", response) { _ = try SMB2DfsReferral.decodeResponse($0) }
    }

    func testSMB2DfsReferralResponseRejectsOutOfBoundsStringOffset() throws {
        var entry = makeDfsReferralV3Entry(
            serverType: 0,
            flags: 0,
            ttl: 60,
            dfsPath: "\\\\server\\dfsroot\\link",
            alternatePath: nil,
            networkAddress: "\\\\target\\share"
        )
    writeUInt16LE(UInt16(entry.count + 2), to: &entry, at: 16)

        XCTAssertThrowsError(try SMB2DfsReferral.decodeResponse(makeDfsReferralResponse(entries: [entry]))) { error in
            XCTAssertEqual(error as? SMBCodecError, .truncated)
        }
    }

    func testSMB2CopyChunkDecodesResumeKeyFromResponseOutput() throws {
        let resumeKey = Array(0x30...0x47).map(UInt8.init)
        let decoded = try SMB2CopyChunk.decodeResumeKeyResponse(resumeKey + [0xaa, 0xbb])

        XCTAssertEqual(decoded, resumeKey)
    }

    func testSMB2CopyChunkRequestEncodesResumeKeyAndChunks() throws {
        let resumeKey = Array(0x30...0x47).map(UInt8.init)
        let request = try SMB2CopyChunk.encodeCopyChunkRequest(
            resumeKey: resumeKey,
            chunks: [
                SMB2CopyChunkRange(sourceOffset: 1, targetOffset: 2, length: 3),
                SMB2CopyChunkRange(sourceOffset: 4, targetOffset: 5, length: 6)
            ]
        )

        XCTAssertEqual(Array(request[0..<24]), resumeKey)
        XCTAssertEqual(readUInt32LE(request, at: 24), 2)
        XCTAssertEqual(readUInt32LE(request, at: 28), 0)
        XCTAssertEqual(readUInt64LE(request, at: 32), 1)
        XCTAssertEqual(readUInt64LE(request, at: 40), 2)
        XCTAssertEqual(readUInt32LE(request, at: 48), 3)
        XCTAssertEqual(readUInt32LE(request, at: 52), 0)
        XCTAssertEqual(readUInt64LE(request, at: 56), 4)
        XCTAssertEqual(readUInt64LE(request, at: 64), 5)
        XCTAssertEqual(readUInt32LE(request, at: 72), 6)
        XCTAssertEqual(readUInt32LE(request, at: 76), 0)
    }

    func testSMB2CopyChunkResponseDecodesCounters() throws {
        var output: [UInt8] = []
        appendUInt32LE(4, to: &output)
        appendUInt32LE(1024, to: &output)
        appendUInt32LE(4096, to: &output)

        XCTAssertEqual(
            try SMB2CopyChunk.decodeCopyChunkResponse(output),
            SMB2CopyChunkResponse(chunksWritten: 4, chunkBytesWritten: 1024, totalBytesWritten: 4096)
        )
    }

    private func makeDfsReferralResponse(entries: [[UInt8]]) -> [UInt8] {
        var bytes: [UInt8] = []
        appendUInt16LE(44, to: &bytes)
        appendUInt16LE(UInt16(entries.count), to: &bytes)
        appendUInt32LE(0x0000_0002, to: &bytes)
        for entry in entries {
            bytes.append(contentsOf: entry)
        }
        return bytes
    }

    private func makeDfsReferralV3Entry(
        serverType: UInt16,
        flags: UInt16,
        ttl: UInt32,
        dfsPath: String?,
        alternatePath: String?,
        networkAddress: String?
    ) -> [UInt8] {
        var entry = Array(repeating: UInt8(0), count: 34)
        writeUInt16LE(3, to: &entry, at: 0)
        writeUInt16LE(serverType, to: &entry, at: 4)
        writeUInt16LE(flags, to: &entry, at: 6)
        writeUInt32LE(ttl, to: &entry, at: 8)
        writeUInt16LE(0, to: &entry, at: 18)
        writeUInt16LE(0, to: &entry, at: 20)
        writeUInt16LE(0, to: &entry, at: 22)
        writeUInt16LE(0, to: &entry, at: 24)
        writeUInt16LE(0, to: &entry, at: 26)
        writeUInt16LE(0, to: &entry, at: 28)
        writeUInt16LE(0, to: &entry, at: 30)
        writeUInt16LE(0, to: &entry, at: 32)

        if let dfsPath {
    writeUInt16LE(UInt16(entry.count), to: &entry, at: 12)
            appendNullTerminatedUTF16LE(dfsPath, to: &entry)
        }
        if let alternatePath {
    writeUInt16LE(UInt16(entry.count), to: &entry, at: 14)
            appendNullTerminatedUTF16LE(alternatePath, to: &entry)
        }
        if let networkAddress {
    writeUInt16LE(UInt16(entry.count), to: &entry, at: 16)
            appendNullTerminatedUTF16LE(networkAddress, to: &entry)
        }
    writeUInt16LE(UInt16(entry.count), to: &entry, at: 2)
        return entry
    }

    private func reparseMountPointBuffer(substituteName: String, printName: String) -> [UInt8] {
        let substitute = NTLM.utf16le(substituteName)
        let print = NTLM.utf16le(printName)
        let dataLength = 8 + substitute.count + print.count
        var bytes: [UInt8] = []
        bytes.append(contentsOf: [0x03, 0x00, 0x00, 0xa0])
        bytes.append(contentsOf: [UInt8(dataLength & 0xff), UInt8((dataLength >> 8) & 0xff), 0, 0])
        bytes.append(contentsOf: [0, 0, UInt8(substitute.count & 0xff), UInt8((substitute.count >> 8) & 0xff)])
        bytes.append(contentsOf: [UInt8(substitute.count & 0xff), UInt8((substitute.count >> 8) & 0xff), UInt8(print.count & 0xff), UInt8((print.count >> 8) & 0xff)])
        bytes.append(contentsOf: substitute)
        bytes.append(contentsOf: print)
        return bytes
    }

    private func appendNullTerminatedUTF16LE(_ value: String, to bytes: inout [UInt8]) {
        bytes.append(contentsOf: NTLM.utf16le(value))
        bytes.append(0)
        bytes.append(0)
    }
}

private final class ReferralCacheClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_000_000)

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}
