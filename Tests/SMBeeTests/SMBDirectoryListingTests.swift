import XCTest
@testable import SMBee

final class SMBDirectoryListingTests: SMBeeTestCase, SMBeeTestHelpers {
    func testDirectoryEntryMatchingUsesLeafPatternAndReturnsCanonicalName() async throws {
        let directoryFileId = Array(UInt8(32)..<UInt8(48))
        let treeId: UInt32 = 0x3344
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(
            authenticatedTreeResponses(treeId: treeId) + [
                try smb2CreateResponse(fileId: directoryFileId, messageId: 4, treeId: treeId),
                try smb2QueryDirectoryResponse(
                    entries: [SMBTestWire.makeDirectoryEntry(name: "Report.txt", isDirectory: false, fileSize: 3, nextOffset: 0)],
                    messageId: 5,
                    treeId: treeId
                ),
                try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: treeId)
            ]
        ))
        let session = try await SMBClient.connect(
            host: "server",
            share: "share",
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: { transport }
        )

        // case 違いの要求 leaf に対し、server 応答の canonical (case-preserved) name が返る
        let entry = try await session.directoryEntry(matching: "docs/report.txt")
        XCTAssertEqual(entry?.name, "Report.txt")
        XCTAssertEqual(entry?.fileSize, 3)

        // outbound の QUERY_DIRECTORY request が leaf を search pattern として運んでいる
        // ("*" の全列挙ではない)
        // 注: 本ファイルの wire fixture は SMB 3.x 暗号化を有効にするため outbound が
        // 平文にならない。「pattern が実際に wire へ出る」ことの検証は平文 transport
        // fixture を持つ SMBeePerformanceRegressionTests 側に置いている
        // (testQueryDirectoryRequestCarriesLeafPatternOnTheWire)。
    }

    func testListReturnsEmptyWhenServerReportsNoSuchFile() async throws {
        // noSuchFile の写像は queryDirectoryPage (共有 low-level) に入れたので、
        // 既定の "*" を使う list(path:) にも効く。空 directory に NO_SUCH_FILE を
        // 返す server 実装で throw せず空配列になることを固定する。
        let directoryFileId = Array(UInt8(32)..<UInt8(48))
        let treeId: UInt32 = 0x3344
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(
            authenticatedTreeResponses(treeId: treeId) + [
                try smb2CreateResponse(fileId: directoryFileId, messageId: 4, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.noSuchFile, command: SMB2Commands.queryDirectory, messageId: 5, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: treeId)
            ]
        ))
        let session = try await SMBClient.connect(
            host: "server",
            share: "share",
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: { transport }
        )

        let entries = try await session.list(path: "empty")
        XCTAssertEqual(entries, [])
    }

    func testDirectoryEntryMatchingRecoversCanonicalNameFromEnumeration() async throws {
        // 親を全列挙し、client 側で case-insensitive に照合して canonical name を返す
        // (obaket issue 505)。server の pattern マッチには頼らない — macOS 共有は
        // pattern に要求表記をそのまま返し、canonical を隠してしまう (2026-08-19 実測)。
        let directoryFileId = Array(UInt8(32)..<UInt8(48))
        let treeId: UInt32 = 0x3344
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(
            authenticatedTreeResponses(treeId: treeId) + [
                try smb2CreateResponse(fileId: directoryFileId, messageId: 4, treeId: treeId),
                try smb2QueryDirectoryResponse(
                    entries: [
                        SMBTestWire.makeDirectoryEntry(name: "other.bin", isDirectory: false, fileSize: 1, nextOffset: 122),
                        SMBTestWire.makeDirectoryEntry(name: "Report.TXT", isDirectory: false, fileSize: 3, nextOffset: 0)
                    ],
                    messageId: 5,
                    treeId: treeId
                ),
                try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: treeId)
            ]
        ))
        let session = try await SMBClient.connect(
            host: "server",
            share: "share",
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: { transport }
        )

        let entry = try await session.directoryEntry(matching: "docs/report.txt")
        XCTAssertEqual(entry?.name, "Report.TXT", "enumeration should recover the canonical name")
        XCTAssertEqual(entry?.fileSize, 3)
    }

    func testDirectoryEntryMatchingReadsNormalizationSiblingOnLaterPage() async throws {
        // NFC と NFD の兄弟が別のページに分かれても、2 ページ目を「進まなかった」と読まずに最後まで列挙し、
        // 書いた綴り (NFD) の方を返す (issue 115)。ページの指紋が正規等価で比べると、2 ページ目で列挙が落ちる
        let directoryFileId = Array(UInt8(32)..<UInt8(48))
        let treeId: UInt32 = 0x3344
        let nfc = "\u{E9}.txt"
        let nfd = "e\u{301}.txt"
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(
            authenticatedTreeResponses(treeId: treeId) + [
                try smb2CreateResponse(fileId: directoryFileId, messageId: 4, treeId: treeId),
                try smb2QueryDirectoryResponse(
                    entries: [SMBTestWire.makeDirectoryEntry(name: nfc, isDirectory: false, fileSize: 1, nextOffset: 0)],
                    messageId: 5,
                    treeId: treeId
                ),
                try smb2QueryDirectoryResponse(
                    entries: [SMBTestWire.makeDirectoryEntry(name: nfd, isDirectory: false, fileSize: 1, nextOffset: 0)],
                    messageId: 6,
                    treeId: treeId
                ),
                try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 7, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 8, treeId: treeId)
            ]
        ))
        let session = try await SMBClient.connect(
            host: "server",
            share: "share",
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: { transport }
        )

        let entry = try await session.directoryEntry(matching: "docs/\(nfd)")

        XCTAssertEqual(entry.map { Array($0.name.utf8) }, Array(nfd.utf8))
    }

    func testDirectoryEntryMatchingSplitsBackslashBeforeCombiningMark() async throws {
        let directoryFileId = Array(UInt8(32)..<UInt8(48))
        let treeId: UInt32 = 0x3344
        let markedLeaf = "\u{0301}report.txt"
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(
            authenticatedTreeResponses(treeId: treeId) + [
                try smb2CreateResponse(fileId: directoryFileId, messageId: 4, treeId: treeId),
                try smb2QueryDirectoryResponse(
                    entries: [SMBTestWire.makeDirectoryEntry(name: markedLeaf, isDirectory: false, fileSize: 3, nextOffset: 0)],
                    messageId: 5,
                    treeId: treeId
                ),
                try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: treeId)
            ]
        ))
        let session = try await SMBClient.connect(
            host: "server",
            share: "share",
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: { transport }
        )

        let entry = try await session.directoryEntry(matching: "docs\\\(markedLeaf)")

        XCTAssertEqual(entry?.name, markedLeaf)
        XCTAssertEqual(entry?.fileSize, 3)
    }

    func testDirectoryEntryMatchingReturnsNilWhenAbsentFromEnumeration() async throws {
        // 列挙に無い leaf は nil (照合が false positive を作らないこと)。
        let directoryFileId = Array(UInt8(32)..<UInt8(48))
        let treeId: UInt32 = 0x3344
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(
            authenticatedTreeResponses(treeId: treeId) + [
                try smb2CreateResponse(fileId: directoryFileId, messageId: 4, treeId: treeId),
                try smb2QueryDirectoryResponse(
                    entries: [SMBTestWire.makeDirectoryEntry(name: "unrelated.bin", isDirectory: false, fileSize: 1, nextOffset: 0)],
                    messageId: 5,
                    treeId: treeId
                ),
                try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: treeId)
            ]
        ))
        let session = try await SMBClient.connect(
            host: "server",
            share: "share",
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: { transport }
        )

        let entry = try await session.directoryEntry(matching: "docs/missing.txt")
        XCTAssertNil(entry)
    }

    func testDirectoryEntryMatchingRefusesAnEmptyComponentLikeTheOtherPathEntries() async throws {
        let treeId: UInt32 = 0x3344
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(treeId: treeId)))
        let session = try await SMBClient.connect(
            host: "server",
            share: "share",
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: { transport }
        )
        let sentBeforeLookup = transport.outbound.count

        for path in ["docs//report.txt", "docs/../report.txt", "docs/a\u{0}b"] {
            do {
                _ = try await session.directoryEntry(matching: path)
                XCTFail("\(path) was accepted")
            } catch SMBCodecError.invalidValue {
            }
        }
        XCTAssertEqual(transport.outbound.count, sentBeforeLookup, "a refused path sends nothing")
    }

    func testListPropagatesQueryDirectoryFailureStatus() async throws {
        // noSuchFile / noMoreFiles を「空の列挙」に写像したことで、他の失敗ステータス
        // まで空リストに倒れていないことを固定する (accessDenied が silent に空になると
        // 「権限が無いディレクトリが空に見える」最悪の退行になる)。
        let directoryFileId = Array(UInt8(32)..<UInt8(48))
        let treeId: UInt32 = 0x3344
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(
            authenticatedTreeResponses(treeId: treeId) + [
                try smb2CreateResponse(fileId: directoryFileId, messageId: 4, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.queryDirectory, messageId: 5, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: treeId)
            ]
        ))
        let session = try await SMBClient.connect(
            host: "server",
            share: "share",
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: { transport }
        )

        do {
            _ = try await session.list(path: "restricted")
            XCTFail("expected QUERY_DIRECTORY accessDenied to propagate")
        } catch let error as SMBError {
            guard case .accessDenied = error else {
                XCTFail("expected accessDenied, got \(error)")
                return
            }
        }
    }

    func testDirectoryEntryMatchingRejectsDotSegments() async throws {
        // public API 単体でも安全であること: ".." を含む path の親を CREATE に
        // 渡さない (wire に出る前に reject する)。
        let treeId: UInt32 = 0x3344
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(treeId: treeId)))
        let session = try await SMBClient.connect(
            host: "server",
            share: "share",
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: { transport }
        )
        let outboundBeforeReject = transport.outbound.count

        // leaf 自体が "." / ".." のケースを必ず含める: これらは親 path から dot が
        // 消えるため、directoryEntry 側の guard が無いと CREATE(parent) が成功して
        // pattern="." で wire に出てしまう (親に dot がある形は CREATE 時の SMBPath
        // 検証でも弾かれるので、guard の有無を区別できない)。
        for path in ["a/..", ".", "a/../b.txt", "./b.txt", "a/./b.txt"] {
            do {
                _ = try await session.directoryEntry(matching: path)
                XCTFail("expected dot-segment rejection for \(path)")
            } catch let error as SMBCodecError {
                XCTAssertTrue(
                    "\(error)".contains("must not contain . or .."),
                    "unexpected codec error for \(path): \(error)"
                )
            }
        }

        // reject は wire に出る前なので追加のリクエストは 1 byte も送られていない
        XCTAssertEqual(transport.outbound.count, outboundBeforeReject)
    }

    func testDirectoryPageFingerprintDistinguishesNormalizationForms() {
        func entry(_ name: String) -> SMBDirectoryEntry {
            SMBDirectoryEntry(name: name, fileSize: 0, isDirectory: false, attributes: 0)
        }
        // NFC と NFD の兄弟が別のページに分かれても、2 ページ目を「進まなかった」と読まない
        XCTAssertNotEqual(
            SMBDirectoryPageFingerprint.make(SMB2DirectoryPage(entries: [entry("\u{E9}.txt")], undecodableNames: [])),
            SMBDirectoryPageFingerprint.make(SMB2DirectoryPage(entries: [entry("e\u{301}.txt")], undecodableNames: []))
        )
        XCTAssertEqual(
            SMBDirectoryPageFingerprint.make(SMB2DirectoryPage(entries: [entry("a.txt")], undecodableNames: [])),
            SMBDirectoryPageFingerprint.make(SMB2DirectoryPage(entries: [entry("a.txt")], undecodableNames: []))
        )
    }

    func testQueryDirectoryContinuationRequestClearsRestartScanFlag() throws {
        let fileId = (0..<16).map(UInt8.init)
        let request = try SMB2QueryDirectory.encodeRequest(
            messageId: 11,
            sessionId: 0x1122_3344,
            treeId: 0x5566_7788,
            fileId: fileId,
            restartScan: false
        )

        XCTAssertEqual(request[67], 0x00)
    }

    func testSessionQueryDirectoryStreamsPagesUntilNoMoreFiles() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2QueryDirectoryResponse(
                entries: [
                    SMBTestWire.makeDirectoryEntry(name: "a.txt", isDirectory: false, fileSize: 1, nextOffset: 0)
                ],
                messageId: 0,
                treeId: 0x3344
            ),
            try smb2QueryDirectoryResponse(
                entries: [
                    SMBTestWire.makeDirectoryEntry(name: "b", isDirectory: true, nextOffset: 0)
                ],
                messageId: 1,
                treeId: 0x3344
            ),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 2, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        let streamed = TestDirectoryEntryCollector()
        let directoryCallbackExecution = SMBCallbackExecutionRecorder()
        try await session.queryDirectory(treeId: 0x3344, fileId: fileId, onUndecodableNames: SMBUndecodableNames.leaveOut) { entry in
            directoryCallbackExecution.record(on: session.sessionExecutor)
            streamed.append(entry)
        }

        XCTAssertEqual(streamed.entries, [
            SMBDirectoryEntry(name: "a.txt", fileSize: 1, isDirectory: false, attributes: 0x80),
            SMBDirectoryEntry(name: "b", fileSize: 0, isDirectory: true, attributes: 0x10)
        ])
        let directoryCallbackContext = try XCTUnwrap(directoryCallbackExecution.observation)
        XCTAssertTrue(directoryCallbackContext.isOnExecutorQueue)
        XCTAssertTrue(directoryCallbackContext.taskExecutorMatches)
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.map { try? SMB2Header.decode($0).command }, [
            SMB2Commands.queryDirectory,
            SMB2Commands.queryDirectory,
            SMB2Commands.queryDirectory
        ])
        XCTAssertEqual(requests[0][67], 0x01)
        XCTAssertEqual(requests[1][67], 0x00)
        XCTAssertEqual(requests[2][67], 0x00)
    }

    /// NTFS names may hold an unpaired surrogate. Such an entry is left out with a warning instead of being
    /// listed as U+FFFD, and a page that held only such entries does not end the listing (issue 195 記録 9).
    func testListingLeavesOutAnEntryWhoseNameHoldsAnUnpairedSurrogateAndWarns() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let loneHighSurrogate: [UInt8] = [0x61, 0x00, 0x00, 0xD8]
        let inbound = try framed([
            try smb2QueryDirectoryResponse(
                entries: [SMBTestWire.makeDirectoryEntry(
                    name: "", isDirectory: false, fileSize: 1, nextOffset: 0, rawName: loneHighSurrogate
                )],
                messageId: 0,
                treeId: 0x3344
            ),
            try smb2QueryDirectoryResponse(
                entries: [SMBTestWire.makeDirectoryEntry(name: "\u{1F600}.txt", isDirectory: false, fileSize: 2, nextOffset: 0)],
                messageId: 1,
                treeId: 0x3344
            ),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 2, treeId: 0x3344)
        ])
        let warnings = WarningRecorder()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(InMemoryTransport(inbound: inbound)),
            signingKey: testSessionSigningKey,
            warningHandler: warnings.record
        )

        let streamed = TestDirectoryEntryCollector()
        let refusedCounts = LockedCounter()
        try await session.queryDirectory(
            treeId: 0x3344,
            fileId: fileId,
            onUndecodableNames: { count in (0..<count).forEach { _ in refusedCounts.increment() } },
            onEntry: { streamed.append($0) }
        )

        XCTAssertEqual(streamed.entries.map(\.name), ["\u{1F600}.txt"])
        XCTAssertEqual(refusedCounts.value, 1, "the caller learns how many entries were left out")
        XCTAssertEqual(warnings.warnings.map(\.reason), ["entry_name_undecodable"])
        XCTAssertTrue(warnings.warnings.first?.message.contains("QUERY_DIRECTORY: entries left out because their names cannot be decoded as UTF-16: 1") == true)
    }

    /// Two pages that hold only refused names, with different names, are progress: the page fingerprint includes them.
    func testConsecutivePagesOfOnlyRefusedNamesAreNotReadAsNoProgress() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2QueryDirectoryResponse(
                entries: [SMBTestWire.makeDirectoryEntry(name: "", isDirectory: false, nextOffset: 0, rawName: [0x00, 0xD8])],
                messageId: 0,
                treeId: 0x3344
            ),
            try smb2QueryDirectoryResponse(
                entries: [SMBTestWire.makeDirectoryEntry(name: "", isDirectory: false, nextOffset: 0, rawName: [0x00, 0xDC])],
                messageId: 1,
                treeId: 0x3344
            ),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 2, treeId: 0x3344)
        ])
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(InMemoryTransport(inbound: inbound)),
            signingKey: testSessionSigningKey
        )
        let refused = LockedCounter()

        try await session.queryDirectory(
            treeId: 0x3344,
            fileId: fileId,
            onUndecodableNames: { count in (0..<count).forEach { _ in refused.increment() } },
            onEntry: { _ in XCTFail("no entry can be decoded") }
        )

        XCTAssertEqual(refused.value, 2)
    }

    func testFileNamesWithAnUnpairedSurrogateAreRefused() {
        func utf16le(_ units: [UInt16]) -> [UInt8] { units.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] } }
        XCTAssertNil(decodeUTF16LEName(utf16le([0x61, 0xD800])), "high surrogate at the end")
        XCTAssertNil(decodeUTF16LEName(utf16le([0xDC00, 0x61])), "low surrogate without a high one")
        XCTAssertNil(decodeUTF16LEName(utf16le([0xD800, 0x61])), "high surrogate followed by a non-surrogate")
        XCTAssertNil(decodeUTF16LEName(utf16le([0xD800, 0xD800, 0xDC00])), "two high surrogates")
        XCTAssertNil(decodeUTF16LEName([0x61, 0x00, 0x62]), "an odd length would drop the last byte")
        XCTAssertEqual(decodeUTF16LEName(utf16le([0xD83D, 0xDE00])), "\u{1F600}")
        XCTAssertEqual(decodeUTF16LEName(utf16le([0xFFFD])), "\u{FFFD}", "a real U+FFFD in a name is kept")
    }

    func testSessionQueryDirectoryStopsOnEmptySuccessPage() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2QueryDirectoryResponse(entries: [], messageId: 0, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(host: "server", port: 445,
                                 credential: SMBCredential(username: "user", password: "pass"),
                                 transport: transport)
        let collector = TestDirectoryEntryCollector()
        try await session.queryDirectory(treeId: 0x3344, fileId: fileId, onUndecodableNames: SMBUndecodableNames.leaveOut) { collector.append($0) }
        XCTAssertEqual(collector.entries.count, 0)
        XCTAssertEqual(try unframed(transport.outbound).count, 1)
    }

    /// Samba refuses QUERY_DIRECTORY, QUERY_INFO and CHANGE_NOTIFY output buffers larger than the negotiated
    /// MaxTransactSize with INVALID_PARAMETER (issue 179). Drives list, stat, securityInfo and a change watch through
    /// a server that negotiates 32 KiB and checks every such request on the wire.
    func testOutputBuffersStayWithinNegotiatedMaxTransactSize() async throws {
        let maxTransactSize: UInt32 = 32 * 1024
        let fileId = Array(UInt8(32)..<UInt8(48))
        let treeId: UInt32 = 0x3344
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(
            authenticatedTreeResponses(treeId: treeId, maxTransactSize: maxTransactSize) + [
                try smb2CreateResponse(fileId: fileId, messageId: 4, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 5, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: treeId),
                try smb2CreateResponse(fileId: fileId, messageId: 7, treeId: treeId, size: 5),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 8, treeId: treeId),
                try smb2CreateResponse(fileId: fileId, messageId: 9, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.queryInfo, messageId: 10, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 11, treeId: treeId),
                try smb2CreateResponse(fileId: fileId, messageId: 12, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.changeNotify, messageId: 13, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 14, treeId: treeId),
                try smb2CreateResponse(fileId: fileId, messageId: 15, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.queryInfo, messageId: 16, treeId: treeId),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 17, treeId: treeId)
            ]
        ))
        let session = try await SMBClient.connect(
            host: "server",
            share: "share",
            credential: SMBCredential(username: "user", password: "pass"),
            makeTransport: { transport }
        )

        _ = try await session.list(path: "dir")
        _ = try await session.stat(path: "file.txt")
        do {
            _ = try await session.securityInfo(path: "file.txt")
            XCTFail("expected the scripted ACCESS_DENIED for QUERY_INFO security")
        } catch SMBError.accessDenied {}
        do {
            try await session.withChangeNotifications(path: "dir") { _ in }
            XCTFail("expected the scripted ACCESS_DENIED for CHANGE_NOTIFY")
        } catch SMBError.accessDenied {}
        do {
            _ = try await session.volumeInfo()
            XCTFail("expected the scripted ACCESS_DENIED for QUERY_INFO filesystem")
        } catch SMBError.accessDenied {}

        let lengths = try outputBufferLengths(in: transport.outbound)
        XCTAssertEqual(lengths.map(\.command), [
            SMB2Commands.queryDirectory, SMB2Commands.queryInfo, SMB2Commands.changeNotify, SMB2Commands.queryInfo
        ])
        for (command, length) in lengths {
            XCTAssertLessThanOrEqual(length, maxTransactSize, "command 0x\(String(command, radix: 16))")
        }
    }

    /// The OutputBufferLength of each QUERY_DIRECTORY, QUERY_INFO and CHANGE_NOTIFY request (MS-SMB2 2.2.33, 2.2.37, 2.2.35).
    private func outputBufferLengths(in outbound: [UInt8]) throws -> [(command: UInt16, length: UInt32)] {
        let offsets: [UInt16: Int] = [
            SMB2Commands.queryDirectory: SMB2Header.encodedSize + 28,
            SMB2Commands.queryInfo: SMB2Header.encodedSize + 4,
            SMB2Commands.changeNotify: SMB2Header.encodedSize + 4
        ]
        return try unframed(outbound).compactMap { frame in
            let command = try SMB2Header.decode(frame).command
            guard let offset = offsets[command] else { return nil }
            let length = frame[offset..<offset + 4].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            return (command, length)
        }
    }
}
