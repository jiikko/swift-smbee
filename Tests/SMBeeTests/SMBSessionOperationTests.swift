import XCTest
@testable import SMBee

final class SMBSessionOperationTests: SMBeeTestCase, SMBeeTestHelpers {
    /// A stat takes the size and attributes from its CREATE response: one round trip before the CLOSE (issue 202).
    func testStatOfAFileSendsOnlyCreateAndClose() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344, size: 7, attributes: 0x20),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 1, treeId: 0x3344)
        ]))
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        let stat = try await session.stat(treeId: 0x3344, path: "file.txt")

        XCTAssertEqual(stat.size, 7)
        XCTAssertEqual(stat.attributes, 0x20)
        XCTAssertEqual(try unframed(transport.outbound).compactMap { try? SMB2Header.decode($0).command }, [
            SMB2Commands.create, SMB2Commands.close
        ])
    }

    /// The CREATE response carries no reparse tag, so a reparse point alone asks for it with one QUERY_INFO (issue 202).
    func testStatOfAReparsePointQueriesOnlyItsTag() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        var tag = Array(repeating: UInt8(0), count: 8)
        writeUInt32LE(SMBFileAttributes.reparsePoint, to: &tag, at: 0)
        writeUInt32LE(SMBReparseTags.symlink, to: &tag, at: 4)
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(
                fileId: fileId, messageId: 0, treeId: 0x3344, size: 3, attributes: SMBFileAttributes.reparsePoint
            ),
            try smb2QueryInfoResponse(payload: tag, messageId: 1),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ]))
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        let stat = try await session.stat(treeId: 0x3344, path: "link")

        XCTAssertEqual(stat.size, 3)
        XCTAssertEqual(stat.reparseTag, SMBReparseTags.symlink)
        XCTAssertEqual(try unframed(transport.outbound).compactMap { try? SMB2Header.decode($0).command }, [
            SMB2Commands.create, SMB2Commands.queryInfo, SMB2Commands.close
        ])
    }

    /// A TreeId that no TREE_CONNECT of this session registered is refused before anything reaches the wire, and is
    /// not registered by the attempt (issue 153).
    func testProductionSessionRefusesARequestOnATreeIdThatTreeConnectDidNotRegister() async throws {
        let transport = InMemoryTransport(inbound: [])
        let session = makeProductionSession(transport: transport)

        for _ in 0..<2 {
            do {
                _ = try await session.stat(treeId: 0x3344, path: "file.txt")
                XCTFail("a TreeId that TREE_CONNECT did not register must be refused")
            } catch SMBError.treeUnavailable(treeId: 0x3344, operation: "CREATE") {
            }
        }

        XCTAssertTrue(transport.outbound.isEmpty)
        let identity = await session.treeIdentity(treeId: 0x3344)
        XCTAssertNil(identity)
    }

    /// The refusal is a tree error, not a lost connection: a lost connection would drive a reconnect or a retry.
    func testProductionSessionRefusesATransferOnAnUnregisteredTreeIdAsTreeUnavailable() async throws {
        let transport = InMemoryTransport(inbound: [])
        let session = makeProductionSession(transport: transport)

        do {
            _ = try await SMBClient.readAll(
                session: session,
                treeId: 0x3344,
                fileId: [UInt8](repeating: 0x11, count: 16),
                offset: 0,
                length: 1024,
                progress: SMBReadStreamProgress()
            )
            XCTFail("a READ on a TreeId that TREE_CONNECT did not register must be refused")
        } catch SMBError.treeUnavailable(treeId: 0x3344, operation: "READ") {
        }

        XCTAssertTrue(transport.outbound.isEmpty)
    }

    /// A read begun on one tree is not continued after its TreeId names a later tree (issue 153): the server can hand a
    /// TreeId to a new TREE_CONNECT once the old tree is gone.
    func testAReadTransferStopsWhenItsTreeIdNamesALaterTree() async throws {
        let transport = SMBContinuationWatchTransport()
        let session = SMBSession(host: "server", port: 445, credential: .anonymous, transport: transport, initialCredits: 1)
        await session.installSenderLoopStateForTesting(sessionId: 0x1122_3344_5566_7788, firstMessageId: 100)
        let treeId: UInt32 = 0x00a
        let registered = await session.ensureTreeIdentity(treeId: treeId)
        let admittedIdentity = try XCTUnwrap(registered)
        let client = SMBClientSession(session: session, treeId: treeId)
        await session.setTransferCreditSnapshotHookForTesting { tree, _ in
            guard tree == admittedIdentity else { return }
            await session.reassignTreeIdForTesting(treeId)
        }

        let transfer = Task { try await client.read(path: "a", knownSize: 1) }
        try await smbIssue102AwaitWithTimeout("CREATE reaches the transport") {
            try await transport.waitForCommand(SMB2Commands.create)
        }
        try transport.completeCreate(credits: 3)
        try await smbIssue102AwaitWithTimeout("the read closes the file it opened") {
            try await transport.waitForCommand(SMB2Commands.close)
        }
        try transport.completeClose()
        do {
            _ = try await smbIssue102AwaitWithTimeout("the read returns") { try await transfer.value }
            XCTFail("a read continued on a TreeId that names a later tree")
        } catch SMBError.treeUnavailable(treeId: treeId, operation: "READ") {
        }
        XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.read))
    }

    func testAnUploadStopsWhenItsTreeIdNamesALaterTree() async throws {
        let transport = SMBContinuationWatchTransport()
        let session = SMBSession(host: "server", port: 445, credential: .anonymous, transport: transport, initialCredits: 1)
        await session.installSenderLoopStateForTesting(sessionId: 0x1122_3344_5566_7788, firstMessageId: 100)
        let treeId: UInt32 = 0x00a
        let registered = await session.ensureTreeIdentity(treeId: treeId)
        let admittedIdentity = try XCTUnwrap(registered)
        let client = SMBClientSession(session: session, treeId: treeId)
        await session.setTransferCreditSnapshotHookForTesting { tree, _ in
            guard tree == admittedIdentity else { return }
            await session.reassignTreeIdForTesting(treeId)
        }

        let upload = Task { try await client.upload(path: "a", data: [0x41]) }
        try await smbIssue102AwaitWithTimeout("CREATE reaches the transport") {
            try await transport.waitForCommand(SMB2Commands.create)
        }
        try transport.completeCreate(credits: 3)
        try await smbIssue102AwaitWithTimeout("the upload closes the file it opened") {
            try await transport.waitForCommand(SMB2Commands.close)
        }
        try transport.completeClose()
        do {
            _ = try await smbIssue102AwaitWithTimeout("the upload returns") { try await upload.value }
            XCTFail("an upload continued on a TreeId that names a later tree")
        } catch SMBError.treeUnavailable(treeId: treeId, operation: "WRITE") {
        }
        XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.write))
    }

    func testAQueuedReadTransferStopsWhenItsTreeIdNamesALaterTreeBeforeItIsSent() async throws {
        let transport = SMBContinuationWatchTransport()
        let session = SMBSession(host: "server", port: 445, credential: .anonymous, transport: transport, initialCredits: 1)
        await session.installSenderLoopStateForTesting(sessionId: 0x1122_3344_5566_7788, firstMessageId: 100)
        let treeId: UInt32 = 0x00a
        _ = await session.ensureTreeIdentity(treeId: treeId)
        let client = SMBClientSession(session: session, treeId: treeId)
        let reassignments = LockedCounter()
        await session.setSenderPrecommitAdmissionHookForTesting { command in
            guard command == SMB2Commands.read else { return }
            reassignments.increment()
            if reassignments.value == 1 { _ = await session.reassignTreeIdForTesting(treeId) }
        }

        let transfer = Task { try await client.read(path: "a", knownSize: 1) }
        try await smbIssue102AwaitWithTimeout("CREATE reaches the transport") {
            try await transport.waitForCommand(SMB2Commands.create)
        }
        try transport.completeCreate(credits: 3)
        do {
            _ = try await smbIssue102AwaitWithTimeout("the read returns") { try await transfer.value }
            XCTFail("a queued READ went out after its TreeId named a later tree")
        } catch SMBError.treeUnavailable(treeId: treeId, operation: "READ") {
        }
        XCTAssertEqual(reassignments.value, 1)
        XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.read))
    }

    func testAOneShotReadThatWaitedForCreditStopsWhenItsTreeIdNamesALaterTree() async throws {
        let transport = SMBContinuationWatchTransport()
        let session = SMBSession(host: "server", port: 445, credential: .anonymous, transport: transport, initialCredits: 0)
        await session.installSenderLoopStateForTesting(sessionId: 0x1122_3344_5566_7788, firstMessageId: 100)
        let treeId: UInt32 = 0x00a
        _ = await session.ensureTreeIdentity(treeId: treeId)
        let reassignments = LockedCounter()
        await session.setCreditReservationAcquiredHookForTesting { _ in
            reassignments.increment()
            if reassignments.value == 1 { _ = await session.reassignTreeIdForTesting(treeId) }
        }

        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let read = Task {
            try await session.readChunkReportingRequestedLength(treeId: treeId, fileId: fileId, offset: 0, length: 1)
        }
        try await smbIssue102AwaitWithTimeout("the READ waits for credit") {
            while await session.creditWaiterCountForTesting() == 0 { await Task.yield() }
        }
        await session.refundCreditsForTesting(1)
        do {
            _ = try await smbIssue102AwaitWithTimeout("the read returns") { try await read.value }
            XCTFail("a READ accepted for one tree went out after its TreeId named a later tree")
        } catch SMBError.treeUnavailable(treeId: treeId, operation: "READ") {
        }
        XCTAssertEqual(reassignments.value, 1)
        XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.read))
    }

    func testACreateThatWaitedForCreditStopsWhenItsTreeIdNamesALaterTree() async throws {
        let transport = SMBContinuationWatchTransport()
        let session = SMBSession(host: "server", port: 445, credential: .anonymous, transport: transport, initialCredits: 0)
        await session.installSenderLoopStateForTesting(sessionId: 0x1122_3344_5566_7788, firstMessageId: 100)
        let treeId: UInt32 = 0x00a
        _ = await session.ensureTreeIdentity(treeId: treeId)
        let reassignments = LockedCounter()
        await session.setCreditReservationAcquiredHookForTesting { _ in
            reassignments.increment()
            if reassignments.value == 1 { _ = await session.reassignTreeIdForTesting(treeId) }
        }

        let stat = Task { try await session.stat(treeId: treeId, path: "a") }
        try await smbIssue102AwaitWithTimeout("the CREATE waits for credit") {
            while await session.creditWaiterCountForTesting() == 0 { await Task.yield() }
        }
        await session.refundCreditsForTesting(1)
        do {
            _ = try await smbIssue102AwaitWithTimeout("the stat returns") { try await stat.value }
            XCTFail("a CREATE accepted for one tree went out after its TreeId named a later tree")
        } catch SMBError.treeUnavailable(treeId: treeId, operation: "CREATE response") {
        }
        XCTAssertEqual(reassignments.value, 1)
        XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.create))
    }

    func testProductionSessionAdmitsRequestsOnTheTreeThatTreeConnectReturned() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = InMemoryTransport(inbound: try framed([
            try SMBTestWire.smb2TreeConnectResponse(
                treeId: 0x3344, shareType: 1, shareFlags: 0, capabilities: 0, maximalAccess: 0x001F_01FF, messageId: 0
            ),
            try smb2CreateResponse(fileId: fileId, messageId: 1, treeId: 0x3344, size: 7, attributes: 0x20),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ]))
        let session = makeProductionSession(transport: transport)

        let treeId = try await session.treeConnect(share: "share")
        let stat = try await session.stat(treeId: treeId, path: "file.txt")

        XCTAssertEqual(stat.size, 7)
        XCTAssertEqual(try unframed(transport.outbound).compactMap { try? SMB2Header.decode($0).command }, [
            SMB2Commands.treeConnect, SMB2Commands.create, SMB2Commands.close
        ])
    }

    private func makeProductionSession(transport: SMBTransport) -> SMBSession {
        SMBClient.makeSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            securityPolicy: SMBSecurityPolicy(),
            requestTimeout: .seconds(30),
            sessionTime: .production(),
            requestTimeoutSleeper: nil,
            debugLogger: .environment,
            warningHandler: nil
        )
    }

    func testRecursiveFailureCollectorPreservesTypedSMBError() throws {
        let error = SMBError.accessDenied(status: SMB2Status.accessDenied, operation: "CREATE")
        let collector = SMBRecursiveFailureCollector()
        collector.record(path: "root", error: error)
        XCTAssertThrowsError(try collector.throwIfNeeded()) { thrown in
            guard case let SMBError.recursiveOperationIncomplete(failures) = thrown else {
                return XCTFail("expected recursiveOperationIncomplete, got \(thrown)")
            }
            XCTAssertEqual(failures.count, 1)
            XCTAssertEqual(failures.first?.error, error)
            XCTAssertEqual(failures.first?.message, String(describing: error))
            XCTAssertEqual(failures.first?.path, "root")
        }
    }

    func testRecursiveFailureRetainsUnknownAndLegacyMessages() {
        let collector = SMBRecursiveFailureCollector()
        collector.record(path: "child", error: CancellationError())
        XCTAssertNil(collector.failures.first?.error)
        XCTAssertEqual(collector.failures.first?.message, String(describing: CancellationError()))
        let legacy = SMBRecursiveFailure(path: "root", message: "accessDenied")
        XCTAssertNil(legacy.error)
        XCTAssertEqual(legacy.message, "accessDenied")
        let typed = SMBRecursiveFailure(path: "root", error: SMBError.transport("failed"))
        XCTAssertEqual(typed, SMBRecursiveFailure(path: "root", error: SMBError.transport("failed")))
        XCTAssertNotEqual(typed, SMBRecursiveFailure(path: "root", message: typed.message))
    }

    /// `underlying` keeps the error of any type; `==` compares path, message and the SMB error only (issue 190).
    func testRecursiveFailureKeepsTheUnderlyingErrorOutsideEquality() throws {
        let timedOut = SMBRecursiveFailure(path: "a", error: SMBTransportError.timedOut)
        XCTAssertNil(timedOut.error)
        XCTAssertEqual(timedOut.underlying as? SMBTransportError, .timedOut)
        XCTAssertNil(SMBRecursiveFailure(path: "a", message: "timedOut").underlying)
        XCTAssertEqual(timedOut, SMBRecursiveFailure(path: "a", message: "timedOut"))
        XCTAssertNotEqual(timedOut, SMBRecursiveFailure(path: "b", error: SMBTransportError.timedOut))
        XCTAssertNotEqual(timedOut, SMBRecursiveFailure(path: "a", message: "other"))
        XCTAssertNotEqual(
            SMBRecursiveFailure(path: "a", error: SMBError.accessDenied(status: 0, operation: "WRITE")),
            SMBRecursiveFailure(path: "a", error: SMBError.notFound(status: 0, operation: "WRITE"))
        )
    }

    func testProbeRetriesConnectionLossOnceAndSucceedsWithNewTransport() async throws {
        let first = FailingReceiveTransport(failure: SMBTransportError.connectionClosed)
        let second = InMemoryTransport(inbound: try framed([SMBTestWire.negotiateResponse(messageId: 0)]))
        let factory = TransportFactorySequence([first, second])

        let result = try await SMBProbe.probe(host: "server", makeTransport: factory.make)

        XCTAssertEqual(result.dialect, SMBNegotiateConstants.dialect302)
        XCTAssertEqual(factory.makeCount, 2)
    }

    func testDeleteDoesNotRetryConnectionLossAndThrowsConnectionLost() async {
        let factory = TransportFactorySequence([
            FailingConnectTransport(failure: SMBTransportError.connectionClosed)
        ])

        do {
            try await SMBClient.delete(
                host: "server",
                share: "share",
                path: "dead.txt",
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: factory.make
            )
            XCTFail("expected connectionLost")
        } catch SMBError.connectionLost(operation: "DELETE") {
            XCTAssertEqual(factory.makeCount, 1)
        } catch {
            XCTFail("expected connectionLost, got \(error)")
        }
    }

    func testRecursiveDeleteOfShareRootIsRefusedBeforeAnyCreate() async throws {
        let rootRefusal = SMBError.invalidRecursion("refusing to recursively delete the share root")
        let cases = [("", true), ("/", true), ("\\", true), ("", false)].flatMap { path, directory in
            [false, true].map { dryRun in (path: path, directory: directory, dryRun: dryRun) }
        }
        for (path, directory, dryRun) in cases {
            let oneShot = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 4, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 5, treeId: 0)
            ]))
            do {
                try await SMBClient.delete(
                    host: "server",
                    share: "share",
                    path: path,
                    directory: directory,
                    recursive: true,
                    dryRun: dryRun,
                    credential: SMBCredential(username: "user", password: "pass"),
                    makeTransport: { oneShot }
                )
                XCTFail("one-shot delete of \(path.debugDescription) directory=\(directory) dryRun=\(dryRun) was not refused")
            } catch {
                XCTAssertEqual(error as? SMBError, rootRefusal, "one-shot path=\(path.debugDescription) directory=\(directory) dryRun=\(dryRun)")
            }
            XCTAssertFalse(try sentCommands(oneShot).contains(SMB2Commands.create), "one-shot path=\(path.debugDescription)")

            let connected = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous)))
            SMBTransportTestOverride.factory = { connected }
            defer { SMBTransportTestOverride.factory = nil }
            let session = try await SMBee.connect(host: "server", credential: .anonymous, share: "share")
            do {
                try await session.delete(path: path, directory: directory, recursive: true, dryRun: dryRun)
                XCTFail("session delete of \(path.debugDescription) directory=\(directory) dryRun=\(dryRun) was not refused")
            } catch {
                XCTAssertEqual(error as? SMBError, rootRefusal, "session path=\(path.debugDescription) directory=\(directory) dryRun=\(dryRun)")
            }
            XCTAssertFalse(try sentCommands(connected).contains(SMB2Commands.create), "session path=\(path.debugDescription)")
        }
        XCTAssertNoThrow(try SMBPath.validateRecursiveDeleteTarget("dir"))
        XCTAssertNoThrow(try SMBPath.validateRecursiveDeleteTarget("/dir/sub"))
    }

    private func sentCommands(_ transport: SMBValidateNegotiateScriptTransport) throws -> [UInt16] {
        try unframed(transport.outbound).map { try SMB2Header.decode($0).command }
    }

    func testSparseSessionOperationsDriveFsctlsOverTransport() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        var allocated = SMBByteWriter()
        allocated.writeUInt64LE(0)
        allocated.writeUInt64LE(64 * 1024)
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            // setSparse: create, ioctl(SET_SPARSE), close
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
            smb2IoctlResponse(output: [], status: SMB2Status.success, messageId: 5, treeId: 0x3344, fileId: fileId, ctlCode: SMB2Ioctl.fsctlSetSparse),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            // zeroRange: create, ioctl(SET_ZERO_DATA), close
            smb2CreateResponse(fileId: fileId, messageId: 7, treeId: 0x3344),
            smb2IoctlResponse(output: [], status: SMB2Status.success, messageId: 8, treeId: 0x3344, fileId: fileId, ctlCode: SMB2Ioctl.fsctlSetZeroData),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 9, treeId: 0x3344),
            // allocatedRanges: create, ioctl(QUERY_ALLOCATED_RANGES), close
            smb2CreateResponse(fileId: fileId, messageId: 10, treeId: 0x3344),
            smb2IoctlResponse(output: allocated.bytes, status: SMB2Status.success, messageId: 11, treeId: 0x3344, fileId: fileId, ctlCode: SMB2Ioctl.fsctlQueryAllocatedRanges),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 12, treeId: 0x3344)
        ]))
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }

        let session = try await SMBee.connect(host: "server", credential: .anonymous, share: "share")
        try await session.setSparse(path: "vm.img")
        try await session.zeroRange(path: "vm.img", offset: 64 * 1024, length: 64 * 1024)
        let ranges = try await session.allocatedRanges(path: "vm.img", length: 256 * 1024)
        XCTAssertEqual(ranges, [SMBAllocatedRange(offset: 0, length: 64 * 1024)])

        let requests = try unframed(transport.outbound)
        let ioctlCodes = requests.compactMap { request -> UInt32? in
            guard (try? SMB2Header.decode(request))?.command == SMB2Commands.ioctl else { return nil }
            return readUInt32LE(request, at: 68)
        }
        XCTAssertEqual(ioctlCodes, [
            SMB2Ioctl.fsctlSetSparse,
            SMB2Ioctl.fsctlSetZeroData,
            SMB2Ioctl.fsctlQueryAllocatedRanges
        ])
        // The writing FSCTLs open with FILE_WRITE_DATA; the query opens read-only so that a read-only share or user can run it (issue 177).
        let createAccess = requests.compactMap { request -> UInt32? in
            guard (try? SMB2Header.decode(request))?.command == SMB2Commands.create else { return nil }
            return readUInt32LE(request, at: 88)
        }
        XCTAssertEqual(createAccess.map { $0 & 0x0000_0002 != 0 }, [true, true, false])
        XCTAssertEqual(createAccess.last.map { $0 & 0x0000_0001 != 0 }, true)
    }

    func testAllocatedRangesContinueAfterTheLastRangeOfABufferOverflowPrefix() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let (session, transport) = try allocatedRangeSession([
            smb2IoctlResponse(output: allocatedRangeBytes([(0, 10), (20, 10)]), status: SMB2Status.bufferOverflow, messageId: 0, treeId: 0x3344, fileId: fileId, ctlCode: SMB2Ioctl.fsctlQueryAllocatedRanges),
            smb2IoctlResponse(output: allocatedRangeBytes([(40, 10)]), status: SMB2Status.success, messageId: 1, treeId: 0x3344, fileId: fileId, ctlCode: SMB2Ioctl.fsctlQueryAllocatedRanges)
        ])

        let ranges = try await session.queryAllocatedRanges(treeId: 0x3344, fileId: fileId, offset: 0, length: 100)

        XCTAssertEqual(ranges, [SMBAllocatedRange(offset: 0, length: 10), SMBAllocatedRange(offset: 20, length: 10), SMBAllocatedRange(offset: 40, length: 10)])
        XCTAssertEqual(try queriedAllocatedRangeWindows(transport.outbound), [[0, 100], [30, 70]])
    }

    /// Samba answers a list that does not fit with STATUS_BUFFER_TOO_SMALL and no prefix (measured 2026-12-06, issue 176).
    func testAllocatedRangesQueryBothHalvesWhenTheServerReportsBufferTooSmall() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let (session, transport) = try allocatedRangeSession([
            smb2IoctlResponse(output: [], status: SMB2Status.bufferTooSmall, messageId: 0, treeId: 0x3344, fileId: fileId, ctlCode: SMB2Ioctl.fsctlQueryAllocatedRanges),
            smb2IoctlResponse(output: allocatedRangeBytes([(0, 10), (40, 10)]), status: SMB2Status.success, messageId: 1, treeId: 0x3344, fileId: fileId, ctlCode: SMB2Ioctl.fsctlQueryAllocatedRanges),
            smb2IoctlResponse(output: allocatedRangeBytes([(50, 10), (80, 10)]), status: SMB2Status.success, messageId: 2, treeId: 0x3344, fileId: fileId, ctlCode: SMB2Ioctl.fsctlQueryAllocatedRanges)
        ])

        let ranges = try await session.queryAllocatedRanges(treeId: 0x3344, fileId: fileId, offset: 0, length: 100)

        // [40, 50) and [50, 60) are one allocated run cut by the window boundary at 50.
        XCTAssertEqual(ranges, [SMBAllocatedRange(offset: 0, length: 10), SMBAllocatedRange(offset: 40, length: 20), SMBAllocatedRange(offset: 80, length: 10)])
        XCTAssertEqual(try queriedAllocatedRangeWindows(transport.outbound), [[0, 100], [0, 50], [50, 50]])
    }

    func testAllocatedRangesFailInsteadOfLoopingWhenTheServerMakesNoProgress() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let stuck: [(String, [[UInt8]])] = [
            ("overflow without a range", [
                try smb2IoctlResponse(output: [], status: SMB2Status.bufferOverflow, messageId: 0, treeId: 0x3344, fileId: fileId, ctlCode: SMB2Ioctl.fsctlQueryAllocatedRanges)
            ]),
            ("overflow ending before the window", [
                try smb2IoctlResponse(output: allocatedRangeBytes([(0, 10)]), status: SMB2Status.bufferOverflow, messageId: 0, treeId: 0x3344, fileId: fileId, ctlCode: SMB2Ioctl.fsctlQueryAllocatedRanges),
                try smb2IoctlResponse(output: allocatedRangeBytes([(0, 10)]), status: SMB2Status.bufferOverflow, messageId: 1, treeId: 0x3344, fileId: fileId, ctlCode: SMB2Ioctl.fsctlQueryAllocatedRanges)
            ])
        ]
        for (label, responses) in stuck {
            let (session, transport) = try allocatedRangeSession(responses)
            do {
                _ = try await session.queryAllocatedRanges(treeId: 0x3344, fileId: fileId, offset: 0, length: 100)
                XCTFail("\(label): expected a protocol error")
            } catch SMBError.protocolError {
                XCTAssertEqual(try unframed(transport.outbound).count, responses.count, label)
            } catch {
                XCTFail("\(label): expected a protocol error, got \(error)")
            }
        }
    }

    /// A server that advances one byte per answer never stalls, so only the request cap ends the query.
    func testAllocatedRangesStopAtTheRequestCapWhenTheServerAdvancesOneByteAtATime() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let responses = try (0..<3).map { index in
            try smb2IoctlResponse(
                output: allocatedRangeBytes([(UInt64(index), 1)]), status: SMB2Status.bufferOverflow,
                messageId: UInt64(index), treeId: 0x3344, fileId: fileId, ctlCode: SMB2Ioctl.fsctlQueryAllocatedRanges
            )
        }
        let (session, transport) = try allocatedRangeSession(responses)
        do {
            _ = try await session.queryAllocatedRanges(treeId: 0x3344, fileId: fileId, offset: 0, length: 100, maxQueries: 3)
            XCTFail("expected a protocol error at the request cap")
        } catch SMBError.protocolError(let message) {
            XCTAssertTrue(message.contains("within 3 requests"), message)
        }
        XCTAssertEqual(try queriedAllocatedRangeWindows(transport.outbound), [[0, 100], [1, 99], [2, 98]])
    }

    /// Before issue 176 the single query threw the mapped status; a server that refuses even one byte keeps that error.
    func testAllocatedRangesReportUnsupportedWhenTheServerIsTooSmallForOneByte() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let responses = try (0..<2).map { index in
            try smb2IoctlResponse(
                output: [], status: SMB2Status.bufferTooSmall,
                messageId: UInt64(index), treeId: 0x3344, fileId: fileId, ctlCode: SMB2Ioctl.fsctlQueryAllocatedRanges
            )
        }
        let (session, transport) = try allocatedRangeSession(responses)
        do {
            _ = try await session.queryAllocatedRanges(treeId: 0x3344, fileId: fileId, offset: 0, length: 2)
            XCTFail("expected unsupported")
        } catch SMBError.unsupported(let status, _) {
            XCTAssertEqual(status, SMB2Status.bufferTooSmall)
        }
        XCTAssertEqual(try queriedAllocatedRangeWindows(transport.outbound), [[0, 2], [0, 1]])
    }

    /// Runs out of script with EOF so an unexpected extra request fails at once instead of waiting for the watchdog.
    private func allocatedRangeSession(_ responses: [[UInt8]]) throws -> (SMBSession, InMemoryTransport) {
        let transport = InMemoryTransport(inbound: try framed(responses), mode: .eofWhenDrained)
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        return (session, transport)
    }

    private func allocatedRangeBytes(_ ranges: [(UInt64, UInt64)]) -> [UInt8] {
        var writer = SMBByteWriter()
        for (offset, length) in ranges {
            writer.writeUInt64LE(offset)
            writer.writeUInt64LE(length)
        }
        return writer.bytes
    }

    /// The (offset, length) input of each QUERY_ALLOCATED_RANGES request. InputOffset sits 24 bytes into the IOCTL body.
    private func queriedAllocatedRangeWindows(_ outbound: [UInt8]) throws -> [[UInt64]] {
        try unframed(outbound).filter { try SMB2Header.decode($0).command == SMB2Commands.ioctl }.map { request in
            let inputOffset = Int(readUInt32LE(request, at: 64 + 24))
            var reader = SMBByteReader(bytes: Array(request[inputOffset..<(inputOffset + 16)]))
            return [try reader.readUInt64LE(), try reader.readUInt64LE()]
        }
    }

    func testDeleteNonRecursiveRetriesAsDirectoryWhenCreateReportsFileIsADirectory() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2StatusResponse(status: SMB2Status.fileIsADirectory, command: SMB2Commands.create, messageId: 0, treeId: 0x3344),
            try smb2CreateResponse(fileId: fileId, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.setInfo, messageId: 2, treeId: 0x3344),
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

        try await session.deleteNonRecursive(treeId: 0x3344, path: "dir", directory: false)

        let requests = try unframed(transport.outbound)
        guard requests.count == 4 else {
            return XCTFail("expected CREATE, CREATE, SET_INFO and CLOSE, sent \(try requests.map { try SMB2Header.decode($0).command })")
        }
        XCTAssertEqual(try SMB2Header.decode(requests[0]).command, SMB2Commands.create)
        XCTAssertEqual(readUInt32LE(requests[0], at: 104), 0x0000_1040)
        XCTAssertEqual(try SMB2Header.decode(requests[1]).command, SMB2Commands.create)
        XCTAssertEqual(readUInt32LE(requests[1], at: 104), 0x0000_1001)
        assertDeletePending(requests[2], fileId: fileId)
        XCTAssertEqual(try SMB2Header.decode(requests[3]).command, SMB2Commands.close)
        XCTAssertEqual(Array(requests[3][72..<88]), fileId)
    }

    func testCreateForMetadataRetriesAsDirectoryWhenFileIsADirectory() async throws {
        // stat 用の handle open。file 想定 (directory:false) の CREATE が
        // STATUS_FILE_IS_A_DIRECTORY を返したら directory:true で 1 回 retry して
        // handle を返す (S0c。deleteNonRecursive の自動判定と同型)。
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2StatusResponse(status: SMB2Status.fileIsADirectory, command: SMB2Commands.create, messageId: 0, treeId: 0x3344),
            smb2CreateResponse(fileId: fileId, messageId: 1, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        let returned = try await session.openForMetadata(treeId: 0x3344, path: "folder").fileId

        XCTAssertEqual(returned, fileId)
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(try SMB2Header.decode(requests[0]).command, SMB2Commands.create)
        XCTAssertEqual(try SMB2Header.decode(requests[1]).command, SMB2Commands.create)
        // 1 回目は non-directory bit (FILE_NON_DIRECTORY_FILE 0x40)、2 回目は
        // directory bit (FILE_DIRECTORY_FILE 0x1) を CreateOptions (offset 104) に持つ。
        XCTAssertEqual(readUInt32LE(requests[0], at: 104) & 0x40, 0x40)
        XCTAssertEqual(readUInt32LE(requests[1], at: 104) & 0x1, 0x1)
        XCTAssertEqual(readUInt32LE(requests[0], at: 104) & 0x0020_0000, 0x0020_0000)
        XCTAssertEqual(readUInt32LE(requests[1], at: 104) & 0x0020_0000, 0x0020_0000)
    }

    func testRecursiveDeleteEmptyDirectoryPreservesAccessDeniedWithoutActions() async throws {
        let rootFileId = hexBytes("00000000000000000000000000000043")
        let inbound = try framed([
            try smb2CreateResponse(fileId: rootFileId, messageId: 0, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.create, messageId: 3, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        let recorder = RecursiveActionRecorder()
        do {
            try await session.deleteRecursively(
                treeId: 0x3344, path: "root", directory: true, continueOnError: true
            ) { recorder.append($0) }
            XCTFail("expected recursiveOperationIncomplete")
        } catch let SMBError.recursiveOperationIncomplete(failures) {
            XCTAssertEqual(failures.count, 1)
            XCTAssertEqual(failures.first?.path, "root")
            XCTAssertEqual(failures.first?.error, .accessDenied(status: SMB2Status.accessDenied, operation: "CREATE"))
        }
        XCTAssertTrue(recorder.actions.isEmpty)
        XCTAssertEqual(try unframed(transport.outbound).count, 4)
    }

    func testSessionRecursiveDeleteRemovesReparsePointWithoutFollowingTarget() async throws {
        let rootFileId = hexBytes("00000000000000000000000000000043")
        let linkFileId = hexBytes("00000000000000000000000000000044")
        let deleteRootFileId = hexBytes("00000000000000000000000000000045")
        let inbound = try framed([
            try smb2CreateResponse(fileId: rootFileId, messageId: 0, treeId: 0x3344),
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
            try smb2CreateResponse(fileId: linkFileId, messageId: 2, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 3, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 4, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 5, treeId: 0x3344),
            try smb2CreateResponse(fileId: deleteRootFileId, messageId: 6, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.setInfo, messageId: 7, treeId: 0x3344),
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

        try await session.deleteRecursively(
            treeId: 0x3344,
            path: "root",
            directory: true
        ) { action in
            recorder.append(action)
        }

        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .delete, path: "root\\linked-directory", relativePath: "linked-directory"),
            SMBRecursiveAction(kind: .delete, path: "root", relativePath: "")
        ])
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(try SMB2Header.decode(requests[2]).command, SMB2Commands.create)
        XCTAssertEqual(readUInt32LE(requests[2], at: 104), 0x0020_1001)
        XCTAssertEqual(Array(requests[3][72..<88]), linkFileId)
    }

    // MARK: - A directory that is not empty (issue 249)

    func testDeleteOfADirectoryThatIsNotEmptyThrowsAndClosesTheHandle() async throws {
        let tree: UInt32 = 0x3344
        let fileId = hexBytes("00000000000000000000000000000046")
        let (session, transport) = try recursiveDeleteSession([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: tree),
            try smb2StatusResponse(status: SMB2Status.directoryNotEmpty, command: SMB2Commands.setInfo, messageId: 1, treeId: tree),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: tree)
        ])

        do {
            try await session.deleteNonRecursive(treeId: tree, path: "dir", directory: true)
            XCTFail("expected directoryNotEmpty")
        } catch let error as SMBError {
            XCTAssertEqual(error, .directoryNotEmpty(status: SMB2Status.directoryNotEmpty, operation: "SET_INFO disposition"))
        }

        let requests = try unframed(transport.outbound)
        guard requests.count == 3 else {
            return XCTFail("expected CREATE, SET_INFO and CLOSE, sent \(try requests.map { try SMB2Header.decode($0).command })")
        }
        assertDeletePending(requests[1], fileId: fileId)
        XCTAssertEqual(try SMB2Header.decode(requests[2]).command, SMB2Commands.close)
        XCTAssertEqual(Array(requests[2][72..<88]), fileId)
    }

    func testDeleteOfAFileSendsNoDisposition() async throws {
        let tree: UInt32 = 0x3344
        let (session, transport) = try recursiveDeleteSession([
            try smb2CreateResponse(fileId: hexBytes("00000000000000000000000000000047"), messageId: 0, treeId: tree),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 1, treeId: tree)
        ])

        try await session.deleteNonRecursive(treeId: tree, path: "file.txt", directory: false)

        XCTAssertEqual(try unframed(transport.outbound).map { try SMB2Header.decode($0).command }, [SMB2Commands.create, SMB2Commands.close])
    }

    /// A child that could not be deleted keeps its parent: the parent is a failure, not a `.delete` action.
    func testRecursiveDeleteRecordsTheParentOfAChildItCouldNotDelete() async throws {
        let tree: UInt32 = 0x3344
        let (session, transport) = try recursiveDeleteSession([
            try smb2CreateResponse(fileId: hexBytes("00000000000000000000000000000043"), messageId: 0, treeId: tree),
            try smb2QueryDirectoryResponse(
                entries: [SMBTestWire.makeDirectoryEntry(name: "child.txt", isDirectory: false, nextOffset: 0)],
                messageId: 1, treeId: tree
            ),
            try smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.create, messageId: 2, treeId: tree),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 3, treeId: tree),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 4, treeId: tree),
            try smb2CreateResponse(fileId: hexBytes("00000000000000000000000000000045"), messageId: 5, treeId: tree),
            try smb2StatusResponse(status: SMB2Status.directoryNotEmpty, command: SMB2Commands.setInfo, messageId: 6, treeId: tree),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: tree)
        ])
        let recorder = RecursiveActionRecorder()

        do {
            try await session.deleteRecursively(treeId: tree, path: "root", directory: true, continueOnError: true) { recorder.append($0) }
            XCTFail("expected recursiveOperationIncomplete")
        } catch let SMBError.recursiveOperationIncomplete(failures) {
            XCTAssertEqual(failures.map(\.path), ["root\\child.txt", "root"])
            XCTAssertEqual(failures.last?.error, .directoryNotEmpty(status: SMB2Status.directoryNotEmpty, operation: "SET_INFO disposition"))
        }
        XCTAssertTrue(recorder.actions.isEmpty)
        XCTAssertEqual(try unframed(transport.outbound).count, 8)
    }

    /// SET_INFO FILE_DISPOSITION_INFORMATION (class 13) with DeletePending = 1 on `fileId`.
    private func assertDeletePending(_ request: [UInt8], fileId: [UInt8], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(try SMB2Header.decode(request).command, SMB2Commands.setInfo, file: file, line: line)
        XCTAssertEqual(request[67], 13, "FileDispositionInformation", file: file, line: line)
        XCTAssertEqual(Array(request[80..<96]), fileId, file: file, line: line)
        XCTAssertEqual(request[96], 1, "DeletePending", file: file, line: line)
    }

    // MARK: - The kind of the recursive delete target (issue 158)

    private func recursiveDeleteSession(_ responses: [[UInt8]]) throws -> (SMBSession, InMemoryTransport) {
        let transport = InMemoryTransport(inbound: try framed(responses))
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey
        )
        return (session, transport)
    }

    /// FILE_DIRECTORY_FILE (0x1) and FILE_NON_DIRECTORY_FILE (0x40) in the CreateOptions of each CREATE.
    private func createKinds(_ outbound: [UInt8]) throws -> [String] {
        try unframed(outbound).filter { try SMB2Header.decode($0).command == SMB2Commands.create }.map { request in
            let options = readUInt32LE(request, at: 104)
            return options & 0x1 != 0 ? "directory" : options & 0x40 != 0 ? "file" : "other"
        }
    }

    func testRecursiveDeleteEmptiesADirectoryDeclaredAsAFile() async throws {
        let tree: UInt32 = 0x3344
        let (session, transport) = try recursiveDeleteSession([
            try smb2StatusResponse(status: SMB2Status.fileIsADirectory, command: SMB2Commands.create, messageId: 0, treeId: tree),
            try smb2CreateResponse(fileId: hexBytes("00000000000000000000000000000043"), messageId: 1, treeId: tree),
            try smb2QueryDirectoryResponse(
                entries: [SMBTestWire.makeDirectoryEntry(name: "child.txt", isDirectory: false, nextOffset: 0)],
                messageId: 2, treeId: tree
            ),
            try smb2CreateResponse(fileId: hexBytes("00000000000000000000000000000044"), messageId: 3, treeId: tree),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 4, treeId: tree),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 5, treeId: tree),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: tree),
            try smb2CreateResponse(fileId: hexBytes("00000000000000000000000000000045"), messageId: 7, treeId: tree),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.setInfo, messageId: 8, treeId: tree),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 9, treeId: tree)
        ])
        let recorder = RecursiveActionRecorder()

        try await session.deleteRecursively(treeId: tree, path: "root", directory: false) { recorder.append($0) }

        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .delete, path: "root\\child.txt", relativePath: "child.txt"),
            SMBRecursiveAction(kind: .delete, path: "root", relativePath: "")
        ])
        XCTAssertEqual(try createKinds(transport.outbound), ["file", "directory", "file", "directory"])
    }

    func testRecursiveDeleteRemovesAFileDeclaredAsADirectory() async throws {
        let tree: UInt32 = 0x3344
        let (session, transport) = try recursiveDeleteSession([
            try smb2StatusResponse(status: SMB2Status.notADirectory, command: SMB2Commands.create, messageId: 0, treeId: tree),
            try smb2CreateResponse(fileId: hexBytes("00000000000000000000000000000043"), messageId: 1, treeId: tree),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: tree)
        ])
        let recorder = RecursiveActionRecorder()

        try await session.deleteRecursively(treeId: tree, path: "file.txt", directory: true) { recorder.append($0) }

        XCTAssertEqual(recorder.actions, [SMBRecursiveAction(kind: .delete, path: "file.txt", relativePath: "")])
        XCTAssertEqual(try createKinds(transport.outbound), ["directory", "file"])
    }

    func testRecursiveDeleteOfAFileDeclaredAsAFileSendsOneCreate() async throws {
        let tree: UInt32 = 0x3344
        let (session, transport) = try recursiveDeleteSession([
            try smb2CreateResponse(fileId: hexBytes("00000000000000000000000000000043"), messageId: 0, treeId: tree),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 1, treeId: tree)
        ])

        try await session.deleteRecursively(treeId: tree, path: "file.txt", directory: false)

        XCTAssertEqual(try unframed(transport.outbound).count, 2)
        XCTAssertEqual(try createKinds(transport.outbound), ["file"])
    }

    func testRecursiveDeleteDryRunPlansTheChildrenOfADirectoryDeclaredAsAFile() async throws {
        let tree: UInt32 = 0x3344
        let (session, transport) = try recursiveDeleteSession([
            try smb2CreateResponse(fileId: hexBytes("00000000000000000000000000000043"), messageId: 0, treeId: tree),
            try smb2QueryDirectoryResponse(
                entries: [SMBTestWire.makeDirectoryEntry(name: "child.txt", isDirectory: false, nextOffset: 0)],
                messageId: 1, treeId: tree
            ),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 2, treeId: tree),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 3, treeId: tree)
        ])
        let recorder = RecursiveActionRecorder()

        try await session.deleteRecursively(treeId: tree, path: "root", directory: false, dryRun: true) { recorder.append($0) }

        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .delete, path: "root\\child.txt", relativePath: "child.txt"),
            SMBRecursiveAction(kind: .delete, path: "root", relativePath: "")
        ])
        // Only the listing open: a dry run sends no CREATE that asks for DELETE access.
        XCTAssertEqual(try createKinds(transport.outbound), ["directory"])
    }

    /// A child whose name cannot be decoded is left out of the listing, so the directory cannot be emptied. A dry run must
    /// say so as the real run would, instead of planning the delete as complete (issue 195 記録 9).
    func testRecursiveDeleteDryRunReportsAChildWhoseNameCannotBeDecoded() async throws {
        let tree: UInt32 = 0x3344
        let (session, _) = try recursiveDeleteSession([
            try smb2CreateResponse(fileId: hexBytes("00000000000000000000000000000043"), messageId: 0, treeId: tree),
            try smb2QueryDirectoryResponse(
                entries: [
                    SMBTestWire.makeDirectoryEntry(name: "ok.txt", isDirectory: false, nextOffset: 120),
                    SMBTestWire.makeDirectoryEntry(name: "", isDirectory: false, nextOffset: 0, rawName: [0x00, 0xD8])
                ],
                messageId: 1, treeId: tree
            ),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 2, treeId: tree),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 3, treeId: tree)
        ])
        let recorder = RecursiveActionRecorder()

        do {
            try await session.deleteRecursively(treeId: tree, path: "root", directory: true, continueOnError: true, dryRun: true) {
                recorder.append($0)
            }
            XCTFail("expected the left-out child to be reported")
        } catch let SMBError.recursiveOperationIncomplete(failures) {
            XCTAssertEqual(failures.map(\.path), ["root"])
            XCTAssertEqual(failures.first?.underlying as? SMBCodecError, .invalidValue("entries left out because their names cannot be decoded as UTF-16: 1"))
        }
        XCTAssertEqual(recorder.actions.first, SMBRecursiveAction(kind: .delete, path: "root\\ok.txt", relativePath: "ok.txt"))
    }

    /// `smbcli rm -r --dry-run file.txt` declares the target a directory.
    func testRecursiveDeleteDryRunPlansAFileDeclaredAsADirectory() async throws {
        let tree: UInt32 = 0x3344
        let (session, transport) = try recursiveDeleteSession([
            try smb2StatusResponse(status: SMB2Status.notADirectory, command: SMB2Commands.create, messageId: 0, treeId: tree)
        ])
        let recorder = RecursiveActionRecorder()

        try await session.deleteRecursively(treeId: tree, path: "file.txt", directory: true, dryRun: true) { recorder.append($0) }

        XCTAssertEqual(recorder.actions, [SMBRecursiveAction(kind: .delete, path: "file.txt", relativePath: "")])
        XCTAssertEqual(try createKinds(transport.outbound), ["directory"])
    }

    func testRecursiveDeleteThrowsWhenTheListingOpenAfterTheKindCorrectionFails() async throws {
        let tree: UInt32 = 0x3344
        let (session, _) = try recursiveDeleteSession([
            try smb2StatusResponse(status: SMB2Status.fileIsADirectory, command: SMB2Commands.create, messageId: 0, treeId: tree),
            try smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.create, messageId: 1, treeId: tree)
        ])

        do {
            try await session.deleteRecursively(treeId: tree, path: "root", directory: false, continueOnError: true)
            XCTFail("expected the listing open's ACCESS_DENIED")
        } catch SMBError.accessDenied {}
    }
}
