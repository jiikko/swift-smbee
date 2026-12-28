import Foundation
import XCTest
@testable import SMBee

final class SMBClientSessionTests: SMBeeTestCase, SMBeeTestHelpers {
    func testClientSessionReusesConnectedTreeForMultipleOperations() async throws {
        let directoryFileId = hexBytes("00112233445566778899aabbccddeeff")
        let statFileId = hexBytes("ffeeddccbbaa99887766554433221100")
        let inbound = try framed([
            try smb2CreateResponse(fileId: directoryFileId, messageId: 0, treeId: 0x3344),
            try smb2QueryDirectoryResponse(
                entries: [
                    SMBTestWire.makeDirectoryEntry(name: "a.txt", isDirectory: false, fileSize: 7, nextOffset: 0)
                ],
                messageId: 1,
                treeId: 0x3344
            ),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 2, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 3, treeId: 0x3344),
            try smb2CreateResponse(fileId: statFileId, messageId: 4, treeId: 0x3344, size: 7),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 5, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)

        let entries = try await clientSession.list(path: "")
        let stat = try await clientSession.stat(path: "a.txt")

        XCTAssertEqual(entries, [SMBDirectoryEntry(name: "a.txt", fileSize: 7, isDirectory: false, attributes: 0x80)])
        XCTAssertEqual(stat.size, 7)
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.map { try? SMB2Header.decode($0).command }, [
            SMB2Commands.create,
            SMB2Commands.queryDirectory,
            SMB2Commands.queryDirectory,
            SMB2Commands.close,
            SMB2Commands.create,
            SMB2Commands.close
        ])
        XCTAssertTrue(requests.allSatisfy { (try? SMB2Header.decode($0).treeId) == 0x3344 })
    }

    func testClientSessionWithTreeUsesAdditionalTreeAndDisconnectsIt() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try SMBTestWire.smb2TreeConnectResponse(
                treeId: 0x7788,
                shareType: 1,
                shareFlags: 0,
                capabilities: 0,
                maximalAccess: 0x001f_01ff,
                messageId: 0
            ),
            try smb2CreateResponse(fileId: fileId, messageId: 1, treeId: 0x7788),
            try smb2QueryDirectoryResponse(
                entries: [
                    SMBTestWire.makeDirectoryEntry(name: "b.txt", isDirectory: false, fileSize: 9, nextOffset: 0)
                ],
                messageId: 2,
                treeId: 0x7788
            ),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 3, treeId: 0x7788),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 4, treeId: 0x7788),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 5, treeId: 0x7788)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)

        let entries = try await clientSession.withTree(share: "other") { tree in
            try await tree.list(path: "")
        }

        XCTAssertEqual(entries, [SMBDirectoryEntry(name: "b.txt", fileSize: 9, isDirectory: false, attributes: 0x80)])
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.map { try? SMB2Header.decode($0).command }, [
            SMB2Commands.treeConnect,
            SMB2Commands.create,
            SMB2Commands.queryDirectory,
            SMB2Commands.queryDirectory,
            SMB2Commands.close,
            SMB2Commands.treeDisconnect
        ])
        XCTAssertEqual(try SMB2Header.decode(requests[0]).treeId, 0)
        XCTAssertTrue(requests.dropFirst().allSatisfy { (try? SMB2Header.decode($0).treeId) == 0x7788 })
    }

    func testClientSessionReadProgressIsMonotonicAndFinishesAtTotal() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344, size: 5),
            try smb2ReadResponse(Array("hel".utf8), messageId: 1, treeId: 0x3344),
            try smb2ReadResponse(Array("lo".utf8), messageId: 2, treeId: 0x3344),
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
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let progress = TransferProgressCollector()

        let data = try await clientSession.read(path: "file.txt", onProgress: progress.append)

        XCTAssertEqual(data, Array("hello".utf8))
        let snapshots = progress.snapshots
        XCTAssertFalse(snapshots.isEmpty)
        XCTAssertEqual(snapshots.last?.bytesTransferred, 5)
        XCTAssertEqual(snapshots.last?.totalBytes, 5)
        XCTAssertTrue(zip(snapshots, snapshots.dropFirst()).allSatisfy {
            $0.bytesTransferred < $1.bytesTransferred
        })
        XCTAssertTrue(snapshots.allSatisfy { $0.bytesPerSecond >= 0 })
    }

    func testClientSessionReadPrefixUsesCreateReadCloseWithoutQueryInfo() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            try smb2ReadResponse(Array("hello".utf8), messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)

        let data = try await clientSession.readPrefix(path: "file.txt", maxLength: 5)
        await session.waitForBackgroundClosesForTesting()

        XCTAssertEqual(data, Array("hello".utf8))
        XCTAssertEqual(try unframed(transport.outbound).map { try SMB2Header.decode($0).command }, [
            SMB2Commands.create, SMB2Commands.read, SMB2Commands.close
        ])
    }

    func testClientSessionAsksForNoMoreThanTheNegotiatedMaxReadSizePerRead() async throws {
        let content = (0..<65_537).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(
            authenticatedTreeResponses(credential: .anonymous, maxReadSize: 65_536) + [
                // Credits for one READ of the whole file, so that only the negotiated size can split it.
                try smb2CreateResponse(fileId: hexBytes("00112233445566778899aabbccddeeff"), messageId: 4, treeId: 0x3344, credits: 3),
                try smb2ReadResponse(Array(content.prefix(65_536)), messageId: 5, treeId: 0x3344),
                try smb2ReadResponse(Array(content.suffix(1)), messageId: 6, treeId: 0x3344),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344)
            ]
        ), credential: .anonymous)
        let clientSession = try await SMBClient.connect(
            host: "server", share: "share", credential: .anonymous, makeTransport: { transport }
        )

        let data = try await clientSession.readPrefix(path: "file.bin", maxLength: 65_537)

        XCTAssertEqual(data, content)
        let reads = try unframed(transport.outbound).filter { try SMB2Header.decode($0).command == SMB2Commands.read }
        XCTAssertEqual(reads.map { readUInt32LE($0, at: 68) }, [65_536, 1])
        XCTAssertEqual(reads.map { readUInt64LE($0, at: 72) }, [0, 65_536])
    }

    func testClientSessionReadPrefixStopsAfterShortSuccessWhenMaxLengthExceedsFile() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            try smb2ReadResponse(Array("hello".utf8), messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)

        let data = try await clientSession.readPrefix(path: "short.bin", maxLength: 131_072)
        await session.waitForBackgroundClosesForTesting()

        XCTAssertEqual(data, Array("hello".utf8))
        XCTAssertEqual(try unframed(transport.outbound).map { try SMB2Header.decode($0).command }, [
            SMB2Commands.create, SMB2Commands.read, SMB2Commands.close
        ])
    }

    func testClientSessionReadPrefixZeroDoesNotOpenAHandle() async throws {
        let transport = InMemoryTransport()
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)

        let data = try await clientSession.readPrefix(path: "file.txt", maxLength: 0)
        XCTAssertEqual(data, [])
        XCTAssertTrue(transport.outbound.isEmpty)
    }

    func testClientSessionReadPrefixCancelledZeroLengthDoesNotOpenAHandle() async throws {
        let transport = InMemoryTransport()
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let task = Task {
            // Deterministic ordering: the API must only run once cancellation is already
            // delivered. Cancelling a freshly created Task races with its body on other
            // schedulers (observed on Linux CI: the body completed before cancel()).
            while !Task.isCancelled { await Task.yield() }
            return try await clientSession.readPrefix(path: "file.txt", maxLength: 0)
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("cancelled zero-length readPrefix unexpectedly completed")
        } catch is CancellationError {
        }
        XCTAssertTrue(transport.outbound.isEmpty)
    }

    func testClientSessionPrefixStreamCancelledZeroLengthDoesNotOpenAHandle() async throws {
        let transport = InMemoryTransport()
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let task = Task {
            // Same deterministic ordering as the readPrefix variant above.
            while !Task.isCancelled { await Task.yield() }
            try await clientSession.withPrefixReadStream(path: "file.txt", maxLength: 0) { _ in }
        }
        task.cancel()

        do {
            try await task.value
            XCTFail("cancelled zero-length prefix stream unexpectedly completed")
        } catch is CancellationError {
        }
        XCTAssertTrue(transport.outbound.isEmpty)
    }

    /// A zero-length file is indistinguishable from a truncated one without QUERY_INFO, so the
    /// first READ has to carry the whole answer: EOF on the initial request yields an empty
    /// prefix instead of an error.
    func testClientSessionReadPrefixOnEmptyFileReturnsNoBytes() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.endOfFile, command: SMB2Commands.read, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)

        let data = try await clientSession.readPrefix(path: "empty.bin", maxLength: 65_536)
        await session.waitForBackgroundClosesForTesting()

        XCTAssertEqual(data, [])
        // One READ only: the EOF status must not be probed a second time.
        XCTAssertEqual(try unframed(transport.outbound).map { try SMB2Header.decode($0).command }, [
            SMB2Commands.create, SMB2Commands.read, SMB2Commands.close
        ])
    }

    func testClientSessionReadPrefixRejectsInMemoryLimitBeforeCreate() async throws {
        let transport = InMemoryTransport()
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)

        do {
            _ = try await clientSession.readPrefix(
                path: "large.bin",
                maxLength: SMBClientSession.maxPrefixReadLength + 1
            )
            XCTFail("expected prefix accumulation limit to fail")
        } catch SMBCodecError.invalidValue {
        }
        XCTAssertTrue(transport.outbound.isEmpty)
    }

    func testClientSessionReadPrefixStopsAfterShortSuccessAndReturnsOnEOF() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            try smb2ReadResponse(Array("hel".utf8), messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344),
            try smb2CreateResponse(fileId: fileId, messageId: 3, treeId: 0x3344),
            try smb2ReadResponse(Array(repeating: UInt8(0x5a), count: 65_536), messageId: 4, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.endOfFile, command: SMB2Commands.read, messageId: 5, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)

        let shortData = try await clientSession.readPrefix(path: "short.bin", maxLength: 5)
        XCTAssertEqual(shortData, Array("hel".utf8))
        let eofData = try await clientSession.readPrefix(path: "eof.bin", maxLength: 131_072)
        await session.waitForBackgroundClosesForTesting()
        XCTAssertEqual(eofData, Array(repeating: UInt8(0x5a), count: 65_536))
        let requests = try unframed(transport.outbound)
        let readRequests = requests.filter { (try? SMB2Header.decode($0).command) == SMB2Commands.read }
        // SMB2 header (64) + StructureSize (2) + Padding (1) + Flags (1) = Length at 68;
        // the following UInt64LE field is Offset at 72.
        XCTAssertEqual(readRequests.map { readUInt32LE($0, at: 68) }, [5, 65_536, 65_536])
        XCTAssertEqual(readRequests.map { readUInt64LE($0, at: 72) }, [0, 0, 65_536])
        XCTAssertEqual(try requests.map { try SMB2Header.decode($0).command }, [
            SMB2Commands.create, SMB2Commands.read, SMB2Commands.close,
            SMB2Commands.create, SMB2Commands.read, SMB2Commands.read, SMB2Commands.close
        ])
    }

    func testClientSessionReadPrefixRejectsOversizeResponseAndCloses() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            try smb2ReadResponse(Array(repeating: UInt8(0x5a), count: 65_537), messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)

        do {
            // maxLength must exceed the 65,536-byte chunk request: with remaining == requestLength
            // an oversized response also trips advancedReadPosition (received > remaining), which
            // would mask a deleted oversize guard. remaining = 131,072 isolates the guard itself.
            _ = try await clientSession.readPrefix(path: "bad.bin", maxLength: 131_072)
            XCTFail("expected oversized READ response to fail")
        } catch SMBCodecError.invalidValue(let message) {
            // Pin the failure to the oversize guard, not some other invalidValue path.
            XCTAssertTrue(message.contains("more data than requested"), "unexpected failure: \(message)")
        }
        await session.waitForBackgroundClosesForTesting()
        XCTAssertEqual(try unframed(transport.outbound).map { try SMB2Header.decode($0).command }, [
            SMB2Commands.create, SMB2Commands.read, SMB2Commands.close
        ])
    }

    func testClientSessionReadPrefixRejectsDirectoryAtCreateWithoutRead() async throws {
        let transport = InMemoryTransport(inbound: try framed([
            try smb2StatusResponse(
                status: SMB2Status.fileIsADirectory,
                command: SMB2Commands.create,
                messageId: 0,
                treeId: 0x3344
            )
        ]))
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)

        do {
            _ = try await clientSession.readPrefix(path: "directory", maxLength: 1)
            XCTFail("readPrefix unexpectedly opened a directory")
        } catch SMBError.fileIsADirectory {
        }

        XCTAssertEqual(try unframed(transport.outbound).map { try SMB2Header.decode($0).command }, [
            SMB2Commands.create
        ])
    }

    func testClientSessionPrefixStreamStopsAfterShortSuccess() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            try smb2ReadResponse(Array("hello".utf8), messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ]))
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let chunks = PrefixChunkCollector()

        try await clientSession.withPrefixReadStream(path: "stream.bin", maxLength: 131_072) { chunk in
            chunks.append(chunk)
        }
        await session.waitForBackgroundClosesForTesting()

        XCTAssertEqual(chunks.chunks, [Array("hello".utf8)])
        XCTAssertEqual(try unframed(transport.outbound).map { try SMB2Header.decode($0).command }, [
            SMB2Commands.create, SMB2Commands.read, SMB2Commands.close
        ])
    }

    func testClientSessionPrefixStreamReturnsNormallyOnEOF() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.endOfFile, command: SMB2Commands.read, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ]))
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let chunks = PrefixChunkCollector()

        try await clientSession.withPrefixReadStream(path: "empty.bin", maxLength: 65_536) { chunk in
            chunks.append(chunk)
        }
        await session.waitForBackgroundClosesForTesting()

        XCTAssertTrue(chunks.chunks.isEmpty)
        XCTAssertEqual(try unframed(transport.outbound).map { try SMB2Header.decode($0).command }, [
            SMB2Commands.create, SMB2Commands.read, SMB2Commands.close
        ])
    }

    func testClientSessionPrefixStreamPropagatesChunkFailureAndCloses() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            try smb2ReadResponse(Array("data".utf8), messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ]))
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)

        do {
            try await clientSession.withPrefixReadStream(path: "stream.bin", maxLength: 4) { _ in
                throw SMBCodecError.invalidValue("sink failed")
            }
            XCTFail("expected chunk sink failure")
        } catch SMBCodecError.invalidValue {
            // Expected.
        }
        await session.waitForBackgroundClosesForTesting()
        XCTAssertEqual(try unframed(transport.outbound).map { try SMB2Header.decode($0).command }, [
            SMB2Commands.create, SMB2Commands.read, SMB2Commands.close
        ])
    }

    /// issues/070: the stream variant shares readPrefix's limit because the length bounds how
    /// long the handle stays open, and it is rejected before any request is sent.
    func testClientSessionPrefixStreamRejectsPrefixLimitBeforeCreate() async throws {
        let transport = InMemoryTransport()
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let chunks = LockedCounter()

        do {
            try await clientSession.withPrefixReadStream(
                path: "large.bin",
                maxLength: SMBClientSession.maxPrefixReadLength + 1
            ) { _ in chunks.increment() }
            XCTFail("expected the prefix read limit to reject the stream")
        } catch SMBCodecError.invalidValue {
            // Expected.
        }
        XCTAssertTrue(transport.outbound.isEmpty)
        XCTAssertEqual(chunks.value, 0)
    }

    /// The limit is inclusive: exactly `maxPrefixReadLength` still opens the file.
    func testClientSessionPrefixStreamAcceptsExactlyThePrefixLimit() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            try smb2ReadResponse(Array("data".utf8), messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ]))
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let received = PrefixChunkCollector()

        try await clientSession.withPrefixReadStream(
            path: "stream.bin",
            maxLength: SMBClientSession.maxPrefixReadLength
        ) { chunk in received.append(chunk) }
        await session.waitForBackgroundClosesForTesting()

        XCTAssertEqual(received.chunks, [Array("data".utf8)])
        XCTAssertEqual(try unframed(transport.outbound).map { try SMB2Header.decode($0).command }, [
            SMB2Commands.create, SMB2Commands.read, SMB2Commands.close
        ])
    }

    /// issues/070: there is no built-in operation timeout; the documented way to bound a stalled
    /// (cooperative) onChunk is to wrap the call in SMBOperationDeadline. That must end the call
    /// with `timedOut` and still close the handle.
    func testClientSessionPrefixStreamDeadlineCancelsStalledChunkAndClosesHandle() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            try smb2ReadResponse(Array("data".utf8), messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ]))
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let chunkEntered = LockedCounter()

        do {
            try await awaitWithTimeout("prefix stream bounded by SMBOperationDeadline") {
                try await SMBOperationDeadline.run(timeout: .milliseconds(100)) {
                    try await clientSession.withPrefixReadStream(path: "stream.bin", maxLength: 4) { _ in
                        chunkEntered.increment()
                        try await Task.sleep(for: .seconds(60))
                    }
                }
            }
            XCTFail("expected the deadline to end the stalled prefix stream")
        } catch SMBTransportError.timedOut {
            // Expected.
        }
        await session.waitForBackgroundClosesForTesting()
        XCTAssertEqual(chunkEntered.value, 1, "the stall must happen inside onChunk, not before the first chunk")
        XCTAssertEqual(try unframed(transport.outbound).map { try SMB2Header.decode($0).command }, [
            SMB2Commands.create, SMB2Commands.read, SMB2Commands.close
        ])
    }

    /// issues/070: the doc promises that cancellation is observed after each chunk. With one
    /// credit every READ is capped at 64 KiB, so a 128 KiB prefix needs two READs; cancelling
    /// inside the first onChunk must stop before the second READ and still close the handle.
    /// The uncancelled control proves the fixture really would issue that second READ.
    func testClientSessionPrefixStreamCancellationAfterChunkStopsBeforeNextRead() async throws {
        let chunk = [UInt8](repeating: 0x42, count: 64 * 1024)
        let fileId = hexBytes("00112233445566778899aabbccddeeff")

        func run(cancelInFirstChunk: Bool) async throws -> (outcome: Result<Void, Error>, commands: [UInt16], chunks: Int) {
            let transport = InMemoryTransport(inbound: try framed([
                try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
                try smb2ReadResponse(chunk, messageId: 1, treeId: 0x3344),
                cancelInFirstChunk
                    ? try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
                    : try smb2ReadResponse(chunk, messageId: 2, treeId: 0x3344),
                try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 3, treeId: 0x3344)
            ]))
            let session = SMBSession(
                host: "server", port: 445,
                credential: SMBCredential(username: "user", password: "pass"),
                transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
            )
            let clientSession = SMBClientSession(session: session, treeId: 0x3344)
            let chunks = LockedCounter()
            let task = Task {
                try await clientSession.withPrefixReadStream(path: "stream.bin", maxLength: 128 * 1024) { _ in
                    chunks.increment()
                    if cancelInFirstChunk {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                }
            }
            let outcome = await awaitResult { try await task.value }
            await session.waitForBackgroundClosesForTesting()
            let commands = try unframed(transport.outbound).map { try SMB2Header.decode($0).command }
            return (outcome, commands, chunks.value)
        }

        let control = try await run(cancelInFirstChunk: false)
        XCTAssertNoThrow(try control.outcome.get())
        XCTAssertEqual(control.chunks, 2)
        XCTAssertEqual(control.commands, [SMB2Commands.create, SMB2Commands.read, SMB2Commands.read, SMB2Commands.close])

        let cancelled = try await run(cancelInFirstChunk: true)
        XCTAssertThrowsError(try cancelled.outcome.get()) { error in
            XCTAssertTrue(error is CancellationError, "expected CancellationError, got \(error)")
        }
        XCTAssertEqual(cancelled.chunks, 1)
        XCTAssertEqual(cancelled.commands, [SMB2Commands.create, SMB2Commands.read, SMB2Commands.close])
    }

    func testClientSessionPrefixStreamNormalizesConnectionLossAfterYield() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let chunkDelivered = SMBContinuationCountBarrier()
        let chunkDeliveredClock = ManualSMBSleeper()
        let callbackRelease = SMBContinuationCountBarrier()
        let callbackReleaseClock = ManualSMBSleeper()
        let operation = Task {
            try await clientSession.withPrefixReadStream(path: "lost.bin", maxLength: 131_072) { _ in
                chunkDelivered.signal()
                try await callbackRelease.waitForCount(
                    1,
                    timeout: .seconds(1),
                    sleeper: { try await callbackReleaseClock.sleep(for: $0) }
                )
            }
        }

        try await awaitWithTimeout("prefix CREATE send completed") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let createHeader = try SMB2Header.decode(try XCTUnwrap(try unframed(transport.outbound).first))
        transport.enqueueInbound(try DirectTCPFraming.frame(
            smb2CreateResponse(fileId: fileId, messageId: createHeader.messageId, treeId: 0x3344)
        ))
        try await awaitWithTimeout("prefix READ send completed") {
            await session.waitForRequestSentCountForTesting(atLeast: 2)
        }
        let readRequest = try XCTUnwrap(try unframed(transport.outbound).last)
        let readHeader = try SMB2Header.decode(readRequest)
        let requestedLength = Int(readUInt32LE(readRequest, at: 68))
        XCTAssertGreaterThan(requestedLength, 0)
        transport.enqueueInbound(try DirectTCPFraming.frame(
            smb2ReadResponse(
                Array(repeating: UInt8(0x5a), count: requestedLength),
                messageId: readHeader.messageId,
                treeId: 0x3344
            )
        ))
        try await smbIssue102AwaitWithTimeout("prefix chunk yielded") {
            try await chunkDelivered.waitForCount(
                1,
                timeout: .seconds(1),
                sleeper: { try await chunkDeliveredClock.sleep(for: $0) }
            )
        }
        await session.closeTransport(cause: "test_connection_loss_after_prefix_chunk")
        callbackRelease.signal()

        do {
            try await awaitWithTimeout("prefix read reports connection loss after yield") { try await operation.value }
            XCTFail("expected connection loss")
        } catch SMBError.connectionLost(operation: "READ") {
            // Expected: yielded bytes must not become a successful partial result.
        }
    }

    func testClientSessionUploadEmitsTransferProgressPerChunk() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            try smb2WriteResponse(count: 65_537, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 3, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 4, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey,
            // 65 537 bytes must go out as ONE charge-2 WRITE (flush fixture is at messageId 3);
            // the credit-window chunk cap would split it if the server had only granted 1 credit.
            initialCredits: negotiatedServerCredits
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let progress = TransferProgressCollector()
        let data = Array(repeating: UInt8(0x41), count: 65_537)

        try await clientSession.upload(path: "file.txt", data: data, onProgress: progress.append)

        XCTAssertEqual(progress.snapshots.map(\.bytesTransferred), [65_537])
        XCTAssertEqual(progress.snapshots.map(\.totalBytes), [65_537])
        XCTAssertTrue(progress.snapshots.allSatisfy { $0.bytesPerSecond >= 0 })
    }

    func testClientSessionAsyncSupplierUploadUsesCreditAwareSizesAndWritesSupplierBytes() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let firstChunk = [UInt8(1), 2, 3]
        let secondChunk = [UInt8(4), 5]
        let inbound = try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            try smb2WriteResponse(count: firstChunk.count, messageId: 1, treeId: 0x3344, credits: 3),
            try smb2WriteResponse(count: secondChunk.count, messageId: 2, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 3, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 4, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            initialCredits: 1
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let supplier = AsyncChunkSupplierRecorder(chunks: [firstChunk, secondChunk])
        let progress = TransferProgressCollector()

        try await clientSession.upload(
            path: "file.bin",
            totalBytes: UInt64(firstChunk.count + secondChunk.count),
            nextChunk: { maxLength in
                supplier.nextChunk(maxLength: maxLength)
            },
            onProgress: progress.append
        )

        let requestedSizes = supplier.requestedSizes
        XCTAssertEqual(requestedSizes.count, 3)
        XCTAssertEqual(requestedSizes.first, 65_536, "the first hint uses the one initial credit")
        XCTAssertGreaterThanOrEqual(requestedSizes[1], secondChunk.count)
        XCTAssertLessThanOrEqual(requestedSizes[1], 1_048_576)
        XCTAssertGreaterThan(requestedSizes[2], 0, "the EOF probe receives a positive negotiated hint")
        XCTAssertLessThanOrEqual(requestedSizes[2], 1_048_576)
        let writes = try unframed(transport.outbound).filter {
            try SMB2Header.decode($0).command == SMB2Commands.write
        }
        XCTAssertEqual(try writes.flatMap { try writePayload(from: $0) }, firstChunk + secondChunk)
        XCTAssertEqual(progress.snapshots.last?.bytesTransferred, UInt64(firstChunk.count + secondChunk.count))
        XCTAssertEqual(progress.snapshots.last?.totalBytes, UInt64(firstChunk.count + secondChunk.count))
    }

    func testClientSessionAsyncSupplierUploadStopsOnEmptyChunkAndFlushesAndCloses() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ]))
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let supplier = AsyncChunkSupplierRecorder(chunks: [])

        try await clientSession.upload(
            path: "empty.bin",
            totalBytes: 0,
            nextChunk: { maxLength in
                supplier.nextChunk(maxLength: maxLength)
            }
        )

        XCTAssertEqual(supplier.requestedSizes, [65_536])
        XCTAssertEqual(try unframed(transport.outbound).map { try SMB2Header.decode($0).command }, [
            SMB2Commands.create,
            SMB2Commands.flush,
            SMB2Commands.close
        ])
    }

    func testClientSessionAsyncSupplierUploadPropagatesSupplierFailureAndCloses() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 1, treeId: 0x3344)
        ]))
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)

        do {
            try await clientSession.upload(
                path: "failed.bin",
                totalBytes: 1,
                nextChunk: { _ in
                    throw SMBCodecError.invalidValue("supplier failed")
                }
            )
            XCTFail("expected supplier failure")
        } catch let error as SMBCodecError {
            XCTAssertEqual(error, .invalidValue("supplier failed"))
        }

        XCTAssertEqual(try unframed(transport.outbound).map { try SMB2Header.decode($0).command }, [
            SMB2Commands.create,
            SMB2Commands.close
        ])
    }

    /// An upload that fails must not throw while a progress callback is still to run: the caller would see progress after the error
    /// (issue 174). Download already waits for its callbacks on the error path.
    func testClientSessionUploadFailureWaitsForThePendingProgressCallbackBeforeThrowing() async throws {
        try await assertUploadWaitsForPendingProgress(
            beforeItEndsWith: .failure,
            inbound: [try smb2WriteResponse(count: 1, messageId: 1, treeId: 0x3344)]
        ) { clientSession, onProgress in
            let supplier = AsyncChunkSupplierRecorder(chunks: [[0x41]])
            try await clientSession.upload(
                path: "failed.bin",
                totalBytes: 2,
                nextChunk: { maxLength in
                    let chunk = supplier.nextChunk(maxLength: maxLength)
                    if chunk.isEmpty { throw SMBCodecError.invalidValue("supplier failed") }
                    return chunk
                },
                onProgress: onProgress
            )
        }
    }

    func testClientSessionFileUploadFailureWaitsForThePendingProgressCallbackBeforeThrowing() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("upload-progress-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.bin")
        try Data([0x41]).write(to: source)
        try await assertUploadWaitsForPendingProgress(
            beforeItEndsWith: .failure,
            inbound: [try smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.write, messageId: 1, treeId: 0x3344)]
        ) { clientSession, onProgress in
            try await clientSession.upload(path: "failed.bin", fileURL: source, onProgress: onProgress)
        }
    }

    func testClientSessionDataUploadFailureWaitsForThePendingProgressCallbackBeforeThrowing() async throws {
        // With one credit, 65 537 bytes go out as two WRITEs: the first is acknowledged, the second refused.
        let data = Array(repeating: UInt8(0x41), count: 65_537)
        try await assertUploadWaitsForPendingProgress(
            beforeItEndsWith: .failure,
            inbound: [
                try smb2WriteResponse(count: 65_536, messageId: 1, treeId: 0x3344),
                try smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.write, messageId: 2, treeId: 0x3344)
            ]
        ) { clientSession, onProgress in
            try await clientSession.upload(path: "failed.bin", data: data, onProgress: onProgress)
        }
    }

    func testClientSessionUploadsReturnOnlyAfterTheirPendingProgressCallback() async throws {
        let source = try writeTemporaryFile(bytes: [0x41])
        defer { try? FileManager.default.removeItem(at: source) }
        let inbound = [
            try smb2WriteResponse(count: 1, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 2, treeId: 0x3344)
        ]
        try await assertUploadWaitsForPendingProgress(beforeItEndsWith: .success, inbound: inbound) { clientSession, onProgress in
            try await clientSession.upload(path: "done.bin", fileURL: source, onProgress: onProgress)
        }
        try await assertUploadWaitsForPendingProgress(beforeItEndsWith: .success, inbound: inbound) { clientSession, onProgress in
            let supplier = AsyncChunkSupplierRecorder(chunks: [[0x41]])
            try await clientSession.upload(
                path: "done.bin",
                totalBytes: 1,
                nextChunk: { supplier.nextChunk(maxLength: $0) },
                onProgress: onProgress
            )
        }
    }

    private func assertUploadWaitsForPendingProgress(
        beforeItEndsWith outcome: UploadProgressEvents.Event,
        inbound responsesAfterCreate: [[UInt8]],
        upload: @escaping @Sendable (SMBClientSession, @escaping @Sendable (SMBTransferProgress) -> Void) async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let closeMessageId = UInt64(responsesAfterCreate.count + 1)
        let inbound = try framed(
            [try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344)]
                + responsesAfterCreate
                + [try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: closeMessageId, treeId: 0x3344)]
        )
        @Sendable func runUpload(recordingTo events: UploadProgressEvents, inCallback: @escaping @Sendable () -> Void) async {
            let session = SMBSession(
                host: "server",
                port: 445,
                credential: SMBCredential(username: "user", password: "pass"),
                transport: InMemoryTransport(inbound: inbound),
                initialCredits: 1
            )
            do {
                try await upload(SMBClientSession(session: session, treeId: 0x3344)) { _ in
                    events.record(.progressEntered)
                    inCallback()
                }
                events.record(.success)
            } catch {
                events.record(.failure)
            }
        }
        let callbackGate = SMBBlockingCallbackGate()
        let events = UploadProgressEvents()

        let running = Task { await runUpload(recordingTo: events) { callbackGate.block() } }
        for _ in 0..<400 where !events.snapshot.contains(.progressEntered) {
            try await Task.sleep(for: .milliseconds(25))
        }
        // Nothing signals that the blocked upload did not end. The same upload, run from its start to its end meanwhile, gives
        // one that does not wait more time than it needs to end, however slow the machine is.
        for _ in 0..<5 {
            let unblocked = UploadProgressEvents()
            await runUpload(recordingTo: unblocked) {}
            XCTAssertEqual(unblocked.snapshot, [.progressEntered, outcome], file: file, line: line)
        }
        events.record(.callbackReleased)
        callbackGate.release()
        await running.value

        XCTAssertEqual(events.snapshot, [.progressEntered, .callbackReleased, outcome], file: file, line: line)
    }

    func testClientSessionAsyncSupplierUploadCancellationClosesAfterPartialWrite() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            try smb2WriteResponse(count: 1, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ]))
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let supplier = AsyncChunkSupplierRecorder(chunks: [])
        let uploadTask = Task {
            try await clientSession.upload(
                path: "cancelled.bin",
                totalBytes: 2,
                nextChunk: { maxLength in
                    let callNumber = supplier.recordRequest(maxLength: maxLength)
                    if callNumber == 1 { return [0x41] }
                    try await Task.sleep(for: .seconds(3_600))
                    return []
                }
            )
        }

        try await awaitWithTimeout("async supplier second request") {
            while supplier.requestedSizes.count < 2 {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        uploadTask.cancel()

        do {
            try await uploadTask.value
            XCTFail("expected upload cancellation")
        } catch is CancellationError {
            // Expected.
        }

        XCTAssertEqual(try unframed(transport.outbound).map { try SMB2Header.decode($0).command }, [
            SMB2Commands.create,
            SMB2Commands.write,
            SMB2Commands.close
        ])
    }

    func testClientSessionStreamingUploadWritesTempFileInChunks() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let firstChunkSize = 65_536 + 11
        let inbound = try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            try smb2WriteResponse(count: firstChunkSize, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 3, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 4, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey,
            // Same as the progress test above: keep the >64KiB payload a single charge-2 WRITE.
            initialCredits: negotiatedServerCredits
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let payload = (0..<firstChunkSize).map { UInt8($0 % 251) }
        let fileURL = try writeTemporaryFile(bytes: payload)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        try await clientSession.upload(path: "file.bin", fileURL: fileURL)

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.map { try? SMB2Header.decode($0).command }, [
            SMB2Commands.create,
            SMB2Commands.write,
            SMB2Commands.flush,
            SMB2Commands.close
        ])
        XCTAssertEqual(readUInt64LE(requests[1], at: 72), 0)
        XCTAssertEqual(try writePayload(from: requests[1]).count, firstChunkSize)
        XCTAssertEqual(try writePayload(from: requests[1]), payload)
    }

    func testClientSessionStreamingUploadResumeWritesFromRemoteSize() async throws {
        let uploadFileId = hexBytes("ffeeddccbbaa99887766554433221100")
        let inbound = try framed([
            try smb2CreateResponse(fileId: uploadFileId, messageId: 0, treeId: 0x3344, size: 6),
            try smb2ReadResponse(Array("hello ".utf8), messageId: 1, treeId: 0x3344),
            try smb2QueryInfoResponse(size: 6, messageId: 2, treeId: 0x3344),
            try smb2WriteResponse(count: 5, messageId: 3, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 4, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 5, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let fileURL = try writeTemporaryFile(bytes: Array("hello world".utf8))
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let progress = TransferProgressCollector()
        try await clientSession.upload(path: "file.bin", fileURL: fileURL, overwrite: false, resume: true, onProgress: progress.append)

        // A resumed upload counts this transfer, as a resumed download and a ranged read do (issue 308).
        XCTAssertEqual(progress.snapshots.map(\.bytesTransferred), [5])
        XCTAssertEqual(progress.snapshots.map(\.totalBytes), [5])
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.map { try? SMB2Header.decode($0).command }, [
            SMB2Commands.create,
            SMB2Commands.read,
            SMB2Commands.queryInfo,
            SMB2Commands.write,
            SMB2Commands.flush,
            SMB2Commands.close
        ])
        XCTAssertEqual(readUInt32LE(requests[0], at: 100), 0x0000_0001)
        XCTAssertEqual(readUInt32LE(requests[0], at: 88), 0x0000_0083)
        XCTAssertEqual(readUInt64LE(requests[3], at: 72), 6)
        XCTAssertEqual(try writePayload(from: requests[3]), Array("world".utf8))
    }

    func testClientSessionStreamingUploadRejectsMismatchedRemoteResumePrefix() async throws {
        let fileId = hexBytes("ffeeddccbbaa99887766554433221100")
        let inbound = try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344, size: 6),
            try smb2ReadResponse(Array("wrong!".utf8), messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let fileURL = try writeTemporaryFile(bytes: Array("hello world".utf8))
        defer { try? FileManager.default.removeItem(at: fileURL) }

        do {
            try await clientSession.upload(path: "file.bin", fileURL: fileURL, resume: true)
            XCTFail("expected resume prefix validation failure")
        } catch let error as SMBCodecError {
            XCTAssertEqual(error, .invalidValue("remote upload resume prefix does not match local source"))
        }
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.compactMap { try? SMB2Header.decode($0).command }, [
            SMB2Commands.create, SMB2Commands.read, SMB2Commands.close
        ])
    }

    /// A resume upload to a missing file creates it with FILE_CREATE and writes from offset 0, so a file another client
    /// creates between the two CREATEs is refused rather than truncated (issue 170).
    func testClientSessionUploadResumeCreatesAMissingFileWithoutOverwriting() async throws {
        let fileId = hexBytes("ffeeddccbbaa99887766554433221100")
        let inbound = try framed([
            try smb2StatusResponse(status: SMB2Status.objectNameNotFound, command: SMB2Commands.create, messageId: 0, treeId: 0x3344),
            try smb2CreateResponse(fileId: fileId, messageId: 1, treeId: 0x3344),
            try smb2WriteResponse(count: 11, messageId: 2, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 3, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 4, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let fileURL = try writeTemporaryFile(bytes: Array("hello world".utf8))
        defer { try? FileManager.default.removeItem(at: fileURL) }

        try await clientSession.upload(path: "file.bin", fileURL: fileURL, overwrite: true, resume: true)

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.map { try? SMB2Header.decode($0).command }, [
            SMB2Commands.create, SMB2Commands.create, SMB2Commands.write, SMB2Commands.flush, SMB2Commands.close
        ])
        XCTAssertEqual(readUInt32LE(requests[0], at: 100), 0x0000_0001, "the first CREATE opens the existing file")
        XCTAssertEqual(readUInt32LE(requests[1], at: 100), 0x0000_0002, "the missing file is created with FILE_CREATE")
        XCTAssertEqual(readUInt64LE(requests[2], at: 72), 0)
        XCTAssertEqual(try writePayload(from: requests[2]), Array("hello world".utf8))
    }

    func testClientSessionStreamingUploadRejectsLocalSourceMutation() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let payload = Array(repeating: UInt8(0x41), count: 65_537)
        let inbound = try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            try smb2WriteResponse(count: payload.count, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 3, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey,
            initialCredits: negotiatedServerCredits
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let fileURL = try writeTemporaryFile(bytes: payload)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        do {
            try await clientSession.upload(path: "file.bin", fileURL: fileURL) { _ in
                _ = truncate(fileURL.path, 1)
            }
            XCTFail("expected local mutation failure")
        } catch let error as SMBCodecError {
            XCTAssertEqual(error, .invalidValue("local source file changed during upload"))
        }
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.compactMap { try? SMB2Header.decode($0).command }, [
            SMB2Commands.create, SMB2Commands.write, SMB2Commands.close
        ])
    }

    func testClientSessionStreamingUploadEmptyTempFileSendsNoWrite() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 1, treeId: 0x3344),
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
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)
        let fileURL = try writeTemporaryFile(bytes: [])
        defer { try? FileManager.default.removeItem(at: fileURL) }

        try await clientSession.upload(path: "empty.bin", fileURL: fileURL)

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.map { try? SMB2Header.decode($0).command }, [
            SMB2Commands.create,
            SMB2Commands.flush,
            SMB2Commands.close
        ])
    }

    func testClientSessionCloseSendsTreeDisconnectAndLogoff() async throws {
        let inbound = try framed([
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 0, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 1, treeId: 0)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)

        await clientSession.close()
        await clientSession.close()

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 2)
        let treeDisconnect = try SMB2Header.decode(requests[0])
        XCTAssertEqual(treeDisconnect.command, SMB2Commands.treeDisconnect)
        XCTAssertEqual(treeDisconnect.treeId, 0x3344)
        XCTAssertEqual(readUInt16LE(requests[0], at: 64), 4)
        let logoff = try SMB2Header.decode(requests[1])
        XCTAssertEqual(logoff.command, SMB2Commands.logoff)
        XCTAssertEqual(logoff.treeId, 0)
        XCTAssertEqual(readUInt16LE(requests[1], at: 64), 4)
    }

    func testClientSessionKeepAliveSendsPeriodicEchoUntilClose() async throws {
        let transport = ControlledReceiveTransport()
        let clock = SMBActivationTestClock()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )
        let clientSession = SMBClientSession(
            session: session, treeId: 0x3344, keepAliveSleeper: { try await clock.source.sleep($0) }
        )
        func answerRequest(_ number: Int) async throws -> UInt16 {
            try await waitForOutboundFrameCount(number, transport: transport)
            let header = try SMB2Header.decode(try unframed(transport.outbound)[number - 1])
            let response = header.command == SMB2Commands.echo
                ? try smb2EchoResponse(messageId: header.messageId)
                : try smb2StatusResponse(
                    status: SMB2Status.success, command: header.command, messageId: header.messageId, treeId: header.treeId
                )
            transport.enqueueInbound(try framed([response]))
            return header.command
        }

        try await clientSession.startKeepAlive(interval: .seconds(60))
        for tick in 1...3 {
            try await awaitWithTimeout("the keepalive sleeps before ECHO \(tick)") { await clock.waitForSleepCount(atLeast: tick) }
            XCTAssertEqual(try unframed(transport.outbound).count, tick - 1, "no ECHO before the interval ends")
            clock.advance(by: .seconds(60), resumeDueSleeps: true)
            let command = try await answerRequest(tick)
            XCTAssertEqual(command, SMB2Commands.echo)
        }
        try await awaitWithTimeout("the keepalive sleeps after the last ECHO") { await clock.waitForSleepCount(atLeast: 4) }

        let closeTask = Task { await clientSession.close() }
        let closing = [try await answerRequest(4), try await answerRequest(5)]
        XCTAssertEqual(closing, [SMB2Commands.treeDisconnect, SMB2Commands.logoff])
        _ = await closeTask.value
        XCTAssertEqual(try unframed(transport.outbound).count, 5)
    }

    func testClientSessionReleasedWithoutCloseStopsHoldingItsConnection() async throws {
        let clock = SMBActivationTestClock()
        let released = SMBContinuationCountBarrier()
        var clientSession: SMBClientSession? = await makeKeepAliveClientSession(clock: clock, onWireRelease: { released.signal() })
        // The session was created outside this scope: it has no reason to retain this temporary handler.
        try await startKeepAliveInTransientWarningScope(try XCTUnwrap(clientSession))
        let startedKeepAlive = await clientSession?.keepAliveTaskForTesting()
        let keepAlive = try XCTUnwrap(startedKeepAlive)
        defer { keepAlive.cancel() }
        try await awaitWithTimeout("the keepalive sleeps") { await clock.waitForSleepCount(atLeast: 1) }

        clientSession = nil
        try await awaitWithTimeout("the wire session is released while the keepalive sleeps") {
            try await released.waitForCount(1)
        }
        clock.advance(by: .seconds(60), resumeDueSleeps: true)
        try await awaitWithTimeout("the keepalive ends at its next tick") { await keepAlive.value }
    }

    func testClientSessionKeepAliveMovesToTheReconnectedConnection() async throws {
        let clock = SMBActivationTestClock()
        let newServer = SMBValidateNegotiateScriptTransport(
            inbound: try framed(SMBIssue102WireFixtures.anonymousSessionResponses() + [try smb2EchoResponse(messageId: 4)]),
            credential: .anonymous
        )
        let client = SMBClientSession(
            session: SMBSession(host: "server", port: 445, credential: .anonymous, transport: InMemoryTransport()),
            treeId: 0x3344,
            reconnectInfo: SMBClientSession.ReconnectInfo(
                host: "server",
                port: 445,
                share: "share",
                credentialProvider: { .anonymous },
                makeTransport: { newServer },
                requestTimeout: nil,
                requestTimeoutSleeper: { try await Task.sleep(for: $0) },
                securityPolicy: SMBSecurityPolicy(),
                warningHandler: nil
            ),
            keepAliveSleeper: { try await clock.source.sleep($0) }
        )
        try await client.startKeepAlive(interval: .seconds(60))
        try await awaitWithTimeout("the keepalive sleeps") { await clock.waitForSleepCount(atLeast: 1) }
        try await client.reconnectForTesting(onRequest: {})

        clock.advance(by: .seconds(60), resumeDueSleeps: true)
        try await awaitWithTimeout("the tick after the reconnect is over") { await clock.waitForSleepCount(atLeast: 2) }
        let commands = try unframed(newServer.outbound).map { try SMB2Header.decode($0).command }
        XCTAssertEqual(commands.last, SMB2Commands.echo, "\(commands)")

        await client.wireSessionForTesting().closeTransport(cause: "test_cleanup")
        await client.close()
    }

    /// `stopKeepAlive()` cancels an ECHO that is on the wire; the cancellation ends the loop without closing the
    /// connection, which other operations still use (issue 186, record 2).
    func testStopKeepAliveDuringAnEchoLeavesTheConnectionOpen() async throws {
        let transport = ControlledReceiveTransport()
        let clock = SMBActivationTestClock()
        let wireClock = SMBActivationTestClock()
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey,
            wireDrainGrace: .seconds(5), sessionTime: wireClock.source
        )
        await session.setWireStateForTesting(sessionId: 1, nextMessageId: 0)
        let clientSession = SMBClientSession(session: session, treeId: 0x3344, keepAliveSleeper: { try await clock.source.sleep($0) })

        // A short setup operation returns before the first periodic ECHO. Only its caller has that deadline.
        try await SMBOperationDeadline.run(
            timeout: .seconds(30), time: wireClock.source,
            sleeper: { try await Task.sleep(for: $0) },
            operation: { try await clientSession.startKeepAlive(interval: .seconds(60)) }
        )
        wireClock.advance(by: .seconds(60), resumeDueSleeps: true)
        let startedKeepAlive = await clientSession.keepAliveTaskForTesting()
        let keepAlive = try XCTUnwrap(startedKeepAlive)
        try await awaitWithTimeout("the keepalive sleeps") { await clock.waitForSleepCount(atLeast: 1) }
        clock.advance(by: .seconds(60), resumeDueSleeps: true)
        try await awaitWithTimeout("keepalive ECHO full-send") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }

        await clientSession.stopKeepAlive()
        try await awaitWithTimeout("the stopped keepalive ends") { await keepAlive.value }

        let echoHeader = try SMB2Header.decode(try XCTUnwrap(try unframed(transport.outbound).first))
        let drainDeadline = await session.wireDrainDeadlineForTesting(messageId: echoHeader.messageId)
        let expectedDeadline = wireClock.source.now().advanced(by: .seconds(5))
        guard drainDeadline == expectedDeadline else {
            await session.closeTransportAndWait(cause: "test_cleanup")
            return XCTFail("the ECHO did not get the full wire drain grace: \(String(describing: drainDeadline))")
        }

        try await waitForOutboundFrameCount(2, transport: transport)
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: echoHeader.messageId)]))
        try await awaitWithTimeout("the cancelled ECHO final is accepted") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 1)
        }
        let probe = Task { try await clientSession.echo() }
        defer { probe.cancel() }
        try await waitForOutboundFrameCount(3, transport: transport)
        let probeHeader = try SMB2Header.decode(try XCTUnwrap(try unframed(transport.outbound).last))
        XCTAssertEqual(probeHeader.command, SMB2Commands.echo)
        XCTAssertNotEqual(probeHeader.messageId, echoHeader.messageId)
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: probeHeader.messageId)]))
        try await awaitWithTimeout("another operation uses the same connection") { try await probe.value }
        await session.closeTransportAndWait(cause: "test_cleanup")
    }

    private func startKeepAliveInTransientWarningScope(_ client: SMBClientSession) async throws {
        let handler: SMBWarningHandler = { [client] _ in withExtendedLifetime(client) {} }
        try await SMBClient.withWarningHandler(handler) { try await client.startKeepAlive(interval: .seconds(60)) }
    }

    private func makeKeepAliveClientSession(
        clock: SMBActivationTestClock,
        onWireRelease: @escaping @Sendable () -> Void
    ) async -> SMBClientSession {
        let session = SMBSession(host: "server", port: 445, credential: .anonymous, transport: InMemoryTransport())
        await session.setSessionDeinitHookForTesting(onWireRelease)
        return SMBClientSession(session: session, treeId: 0x3344, keepAliveSleeper: { try await clock.source.sleep($0) })
    }

    func testClientSessionCloseWaitsForInFlightKeepAliveEcho() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        await session.setWireStateForTesting(sessionId: 1, nextMessageId: 0)
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)

        try await clientSession.startKeepAlive(interval: .milliseconds(50))
        try await waitForOutboundFrameCount(1, transport: transport)
        try await awaitWithTimeout("keepalive ECHO full-send") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let echoRequest = try XCTUnwrap(try unframed(transport.outbound).first)
        let echoHeader = try SMB2Header.decode(echoRequest)
        let closeTask = Task { await clientSession.close() }

        try await awaitWithTimeout("close registers the cancelled request drain") {
            await session.waitForRequestDrainWaiterCountForTesting(atLeast: 1)
        }
        try await waitForOutboundFrameCount(2, transport: transport)
        let outboundBeforeEchoFinal = try unframed(transport.outbound)
        let commandsBeforeEchoFinal = try outboundBeforeEchoFinal.map { try SMB2Header.decode($0).command }
        XCTAssertEqual(commandsBeforeEchoFinal, [SMB2Commands.echo, SMB2Commands.cancel])

        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: echoHeader.messageId)]))
        try await awaitWithTimeout("keepalive ECHO final retires its wire record") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 1)
        }
        try await waitForOutboundFrameCount(3, transport: transport)
        let treeDisconnect = try SMB2Header.decode(try XCTUnwrap(try unframed(transport.outbound).last))
        XCTAssertEqual(treeDisconnect.command, SMB2Commands.treeDisconnect)
        transport.enqueueInbound(try framed([smb2StatusResponse(
            status: SMB2Status.success,
            command: treeDisconnect.command,
            messageId: treeDisconnect.messageId,
            treeId: 0x3344
        )]))

        try await waitForOutboundFrameCount(4, transport: transport)
        let logoff = try SMB2Header.decode(try XCTUnwrap(try unframed(transport.outbound).last))
        XCTAssertEqual(logoff.command, SMB2Commands.logoff)
        transport.enqueueInbound(try framed([smb2StatusResponse(
            status: SMB2Status.success,
            command: logoff.command,
            messageId: logoff.messageId,
            treeId: 0
        )]))
        try await awaitWithTimeout("close after in-flight keepalive final") { await closeTask.value }

        let commands = try unframed(transport.outbound).map { try SMB2Header.decode($0).command }
        XCTAssertEqual(commands.filter { $0 != SMB2Commands.cancel }, [
            SMB2Commands.echo, SMB2Commands.treeDisconnect, SMB2Commands.logoff
        ])
    }

    func testClientSessionCloseSkipsGracefulTeardownWhenKeepAliveEchoNeverDrains() async throws {
        let transport = ControlledReceiveTransport()
        let clock = SMBActivationTestClock()
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey,
            cleanupTimeout: .seconds(5),
            wireDrainGrace: .seconds(5),
            sessionTime: clock.source
        )
        await session.setWireStateForTesting(sessionId: 1, nextMessageId: 0)
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)

        try await clientSession.startKeepAlive(interval: .milliseconds(50))
        try await waitForOutboundFrameCount(1, transport: transport)
        try await awaitWithTimeout("keepalive ECHO full-send") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let closeTask = Task { await clientSession.close() }
        try await awaitWithTimeout("close registers the cancelled request drain") {
            await session.waitForRequestDrainWaiterCountForTesting(atLeast: 1)
        }
        try await awaitWithTimeout("ECHO drain deadline armed") {
            await clock.waitForSleepCount(atLeast: 1)
        }
        // The ECHO final never arrives: the deadline closes the wire instead of sending
        // TREE_DISCONNECT / LOGOFF across the unresolved request.
        clock.advance(by: .seconds(5), resumeDueSleeps: true)
        try await awaitWithTimeout("close after ECHO drain timeout") { await closeTask.value }

        let transportClosed = await session.isTransportClosedForTesting()
        XCTAssertTrue(transportClosed)
        let commands = try unframed(transport.outbound).map { try SMB2Header.decode($0).command }
        XCTAssertFalse(commands.contains(SMB2Commands.treeDisconnect), "\(commands)")
        XCTAssertFalse(commands.contains(SMB2Commands.logoff), "\(commands)")
    }
}

private final class UploadProgressEvents: @unchecked Sendable {
    enum Event: Equatable {
        case progressEntered
        case callbackReleased
        case failure
        case success
    }

    private let lock = NSLock()
    private var storage: [Event] = []

    var snapshot: [Event] { lock.withLock { storage } }

    func record(_ event: Event) {
        lock.withLock { storage.append(event) }
    }
}
