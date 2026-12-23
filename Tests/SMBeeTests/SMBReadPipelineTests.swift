import XCTest
@testable import SMBee

final class SMBReadPipelineTests: SMBeeTestCase {
    private let chunkSize = 1_048_576

    func testSuspendedReadRecoveryCountsAreAssertedAfterOperationJoin() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath),
            encoding: .utf8
        )
        let testStart = try XCTUnwrap(
            source.range(of: "\n    func testSuspendedAsyncReadCallbackDoesNotHoldSessionOrTerminalWireLease()")
        )
        let testEnd = try XCTUnwrap(
            source.range(
                of: "\n    func testReadCallbackReturningBeforeTerminalJoinReleasesSlotAtJoin()",
                range: testStart.upperBound..<source.endIndex
            )
        )
        let testBody = source[testStart.lowerBound..<testEnd.lowerBound]
        let operationJoin = try XCTUnwrap(testBody.range(of: "try await operation.value"))
        let transferRecoveryCounts = try XCTUnwrap(testBody.range(of: "let lifecycleAfterReturn"))
        XCTAssertLessThan(
            operationJoin.lowerBound,
            transferRecoveryCounts.lowerBound,
            "the final transfer and timer recovery assertions must follow the bounded operation.value wait"
        )
    }

    func testSessionDownloadClosesAndCleansLocalTempBeforePendingProgressFinishesAfterReadError() async throws {
        let testChunkSize = chunkSize
        let fileSize = UInt64(testChunkSize * 3)
        let transport = SMBWritePipelineScriptTransport(remoteFileSize: fileSize)
        let session = makeSession(transport: transport, credits: 81)
        let client = SMBClientSession(session: session, treeId: 1)
        let progressCallbackGate = SMBBlockingCallbackGate()
        let firstProgressEntered = SMBReadPipelineEventSignal()
        let secondProgressDelivered = SMBReadPipelineEventSignal()
        let secondProgressEmitted = SMBReadPipelineEventSignal()
        let failurePhase = SMBReadPipelineFailurePhaseRace()
        let events = SMBReadPipelineProgressErrorEvents()
        let downloadDirectory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("tmp/c3", isDirectory: true)
            .appendingPathComponent("download-progress-error-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: downloadDirectory, withIntermediateDirectories: true)
        let destination = downloadDirectory.appendingPathComponent("download.bin")
        defer {
            progressCallbackGate.release()
            try? FileManager.default.removeItem(at: downloadDirectory)
        }

        let operation = Task {
            await SMBDownloadTestSeams.$afterStreamProgressEmittedForTesting.withValue(
                { bytes in
                    if bytes == UInt64(testChunkSize * 2) {
                        secondProgressEmitted.signal()
                    }
                },
                operation: {
                    await SMBDownloadTestSeams.$beforeStreamReadErrorProgressFinishForTesting.withValue(
                        { failurePhase.signal(.progressFinish) },
                        operation: {
                            await SMBDownloadTestSeams.$beforeStreamReadErrorPropagationForTesting.withValue(
                                { failurePhase.signal(.propagation) },
                                operation: {
                                    do {
                                        try await client.download(path: "progress-error.bin", localFile: destination) { progress in
                                            events.record(.progress(progress.bytesTransferred))
                                            if progress.bytesTransferred == UInt64(testChunkSize) {
                                                firstProgressEntered.signal()
                                                progressCallbackGate.block()
                                            } else if progress.bytesTransferred == UInt64(testChunkSize * 2) {
                                                secondProgressDelivered.signal()
                                            }
                                        }
                                        events.record(.unexpectedSuccess)
                                    } catch {
                                        events.record(.failure)
                                    }
                                }
                            )
                        }
                    )
                }
            )
        }

        try await transport.waitForCommand(SMB2Commands.create)
        try transport.completeCreate()
        try await transport.waitForCommand(SMB2Commands.read, occurrence: 3)
        let requests = transport.readRequests
        XCTAssertEqual(requests.count, 3)

        try transport.respond(
            to: requests[0],
            payload: Array(repeating: 0x31, count: testChunkSize)
        )
        await firstProgressEntered.wait()
        try transport.respond(
            to: requests[1],
            payload: Array(repeating: 0x32, count: testChunkSize)
        )
        await secondProgressEmitted.wait()
        try transport.respond(to: requests[2], status: SMB2Status.accessDenied)
        let failureHandlingPhase = await failurePhase.wait()
        XCTAssertEqual(failureHandlingPhase, .progressFinish)
        XCTAssertGreaterThan(
            transport.sentCommands.filter { $0 == SMB2Commands.close }.count,
            0,
            "CLOSE must be sent while the progress callback is still blocked"
        )
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(atPath: downloadDirectory.path).isEmpty,
            "the temporary download file must be removed before waiting for progress delivery"
        )
        let eventsBeforeRelease = events.events
        XCTAssertFalse(eventsBeforeRelease.contains(.failure))
        XCTAssertFalse(eventsBeforeRelease.contains(.progress(fileSize - UInt64(testChunkSize))))

        progressCallbackGate.release()
        await secondProgressDelivered.wait()
        await operation.value
        let finalEvents = events.events
        guard let secondProgressIndex = finalEvents.firstIndex(of: .progress(fileSize - UInt64(testChunkSize))) else {
            return XCTFail("second coalesced progress notification was not delivered")
        }
        guard let failureIndex = finalEvents.firstIndex(of: .failure) else {
            return XCTFail("download did not report the scripted READ failure")
        }
        XCTAssertLessThan(secondProgressIndex, failureIndex)
        XCTAssertFalse(finalEvents.contains(.unexpectedSuccess))
        await session.closeTransportAndWait(cause: "download_progress_error_test_complete")
    }

    func testFourReadSlotsStayOccupiedDuringCallbackAndDeliverInOffsetOrder() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 81)
        let (executorEvents, executorEventContinuation) = AsyncStream.makeStream(of: SMBSessionExecutorObservation.self)
        session.sessionExecutor.setExecutionObserverForTesting { observation in
            executorEventContinuation.yield(observation)
        }
        let client = SMBClientSession(session: session, treeId: 1)
        let callbackEntered = SMBContinuationCountBarrier()
        let callbackExecution = SMBCallbackExecutionRecorder()
        let callbackGate = SMBContinuationAsyncGate()
        let callbackGateClock = ManualSMBSleeper()
        let collector = SMBReadPipelineChunkCollector()
        defer {
            callbackGate.release()
            transport.failConnection()
        }

        let operation = Task {
            try await client.withReadStream(path: "file.bin", knownSize: UInt64(testChunkSize * 5)) { data in
                let chunkNumber = collector.append(data)
                if chunkNumber == 1 {
                    callbackExecution.record(on: session.sessionExecutor)
                    session.sessionExecutor.recordExecutionContextForTesting(.readCallback)
                    callbackEntered.signal()
                    try await callbackGate.suspend(
                        timeout: .seconds(30),
                        sleeper: { try await callbackGateClock.sleep(for: $0) }
                    )
                }
            }
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "READ pipeline CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        let firstEpoch = transport.readRequests
        XCTAssertEqual(firstEpoch.count, 4)
        XCTAssertEqual(firstEpoch.map(\.offset), [0, 1, 2, 3].map { UInt64($0 * chunkSize) })
        XCTAssertEqual(firstEpoch.map(\.length), Array(repeating: UInt32(chunkSize), count: 4))

        for (index, request) in firstEpoch.enumerated().reversed() where index > 0 {
            try transport.respond(to: request, payload: Array(repeating: UInt8(index + 1), count: chunkSize))
        }
        try transport.respond(to: firstEpoch[0], payload: Array(repeating: 1, count: chunkSize))
        try await smbIssue102AwaitWithTimeout("first ordered READ callback entered") {
            try await callbackEntered.waitForCount(1)
        }
        try await smbIssue102AwaitWithTimeout("all first-epoch READ finals dispatched") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 5)
        }
        XCTAssertEqual(transport.readRequests.count, 4, "the fourth slot remains occupied while onChunk is suspended")

        callbackGate.release()
        try await waitForReadCount(transport, 5)
        let allRequests = transport.readRequests
        XCTAssertEqual(allRequests[4].offset, UInt64(chunkSize * 4))
        XCTAssertEqual(allRequests.map { $0.header.messageId }, [1, 17, 33, 49, 65])
        try transport.respond(to: allRequests[4], payload: Array(repeating: 5, count: chunkSize))
        try await smbIssue102AwaitWithTimeout("five-request READ stream completion") {
            try await operation.value
        }

        XCTAssertEqual(collector.chunks, (1...5).map { Array(repeating: UInt8($0), count: chunkSize) })
        XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.cancel))
        let pendingAfterSuccess = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterSuccess, 0)
        await session.closeTransportAndWait(cause: "read_pipeline_test_complete")
        executorEventContinuation.finish()
        var observations: [SMBSessionExecutorObservation] = []
        for await observation in executorEvents {
            observations.append(observation)
        }
        assertSessionExecutorPlacements(observations, on: session.sessionExecutor, required: [.readCallback, .sendOwnerTask])
        let callbackContext = try XCTUnwrap(observations.last { $0.point == .readCallback })
        XCTAssertTrue(callbackContext.isOnExecutorQueue)
        XCTAssertTrue(callbackContext.taskExecutorMatches)
        let callbackExecutorContext = try XCTUnwrap(callbackExecution.observation)
        XCTAssertTrue(callbackExecutorContext.isOnExecutorQueue)
        XCTAssertTrue(callbackExecutorContext.taskExecutorMatches)
    }

    func testStoppedReadRetiresQueuedUnsentRequestsBeforeMIDCommit() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 81)
        await session.installSenderLoopStateForTesting(sessionId: 1, firstMessageId: 0)
        let client = SMBClientSession(session: session, treeId: 1)
        let sendGate = SMBContinuationAsyncGate()
        let sendGateClock = ManualSMBSleeper()
        transport.installAfterReadSendHook { request in
            guard request.offset == 0 else { return }
            do {
                try await sendGate.suspend(
                    timeout: .seconds(60),
                    sleeper: { try await sendGateClock.sleep(for: $0) }
                )
            } catch {
                // The test releases the first READ after stopping the transfer.
            }
        }
        defer {
            sendGate.release()
            transport.failConnection()
        }

        let operation = Task {
            try await client.withReadStream(
                path: "cancel-with-queued-reads.bin",
                knownSize: UInt64(testChunkSize * 4)
            ) { _ in }
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "queued READ cancellation CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 1)
        try await smbIssue102AwaitWithTimeout("first READ send is held after transport capture") {
            try await sendGate.waitUntilSuspended(
                timeout: .seconds(60),
                sleeper: { try await Task.sleep(for: $0) }
            )
        }
        try await smbIssue102AwaitWithTimeout("three later READs are queued behind the held first send") {
            await session.waitForQueuedPostAuthRequestCountForTesting(atLeast: 3)
        }

        operation.cancel()
        try await smbIssue102AwaitWithTimeout("READ transfer records caller cancellation") {
            await session.waitForReadTransfersStoppedForTesting()
        }
        sendGate.release()
        try await smbIssue102AwaitWithTimeout("sender retires every stopped queued READ") {
            while await session.senderLoopStatisticsForTesting().queuedRequests != 0 {
                await Task.yield()
            }
        }

        XCTAssertEqual(transport.readRequests.count, 1, "stopped unsent tickets must not reach the transport")
        XCTAssertEqual(transport.readRequests.map(\.header.messageId), [1])
        let cursorAfterQueuedRetirement = await session.nextMessageIdForTesting()
        XCTAssertEqual(cursorAfterQueuedRetirement, 17, "queued READs must not allocate MessageIds")
        // Leaving the sender queue is not reclamation: each retired record is reaped only after its credit refund
        // runs in the retirement effect pump's child task, which can still be pending here (CI macos-tsan saw 4).
        try await smbIssue102AwaitWithTimeout("retired queued READ records are reclaimed after their refunds") {
            while await session.activePostAuthRequestRecordCountForTesting() > 1 {
                await Task.yield()
            }
        }
        let activeRecordsBeforeFirstFinal = await session.activePostAuthRequestRecordCountForTesting()
        XCTAssertEqual(activeRecordsBeforeFirstFinal, 1, "only the first sent READ remains active")

        try transport.respond(to: transport.readRequests[0], payload: Array(repeating: 0x31, count: testChunkSize))
        do {
            try await smbIssue102AwaitWithTimeout("cancelled READ transfer completes after its sent request drains") {
                try await operation.value
            }
            XCTFail("cancelled READ transfer unexpectedly succeeded")
        } catch is CancellationError {
            // Expected after the first sent READ drains and queued unsent tickets are retired.
        }
        let activeRecordsAfterDrain = await session.activePostAuthRequestRecordCountForTesting()
        XCTAssertEqual(activeRecordsAfterDrain, 0)
    }

    func testLateReadGrantAcknowledgementUsesCanonicalOwnerAfterSlotReuse() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 81)
        await session.installSenderLoopStateForTesting(sessionId: 1, firstMessageId: 0)
        let client = SMBClientSession(session: session, treeId: 1)
        let ownershipSnapshots = SMBReadTransferOwnershipSnapshotRecorder()
        let chunks = SMBReadPipelineChunkCollector()
        let grantEntered = SMBContinuationCountBarrier()
        let releaseGrant = SMBAsyncCallbackSuspensionGate()
        let grantAcknowledged = SMBContinuationCountBarrier()
        await session.setTransferRequestOwnershipHookForTesting { snapshot in
            ownershipSnapshots.append(snapshot)
        }
        defer {
            releaseGrant.release()
            transport.failConnection()
        }

        let operation = Task {
            try await client.withReadStream(
                path: "late-grant-slot-reuse.bin",
                knownSize: UInt64(testChunkSize * 5)
            ) { data in
                _ = chunks.append(data)
            }
        }
        try await waitForCommand(transport, SMB2Commands.create, label: "late-grant READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        let firstEpoch = transport.readRequests
        let requestA = try XCTUnwrap(firstEpoch.first { $0.offset == 0 })
        XCTAssertEqual(firstEpoch.map(\.offset), (0..<4).map { UInt64($0 * testChunkSize) })
        await session.setCreditGrantAfterAwaitHookForTesting {
            if grantEntered.currentCount == 0 {
                grantEntered.signal()
                await releaseGrant.suspend()
            }
        }
        await session.setFinalCreditGrantAcknowledgedHookForTesting {
            grantAcknowledged.signal()
        }

        try transport.respond(
            to: requestA,
            payload: Array(repeating: 0xa1, count: testChunkSize),
            credits: 1
        )
        try await smbIssue102AwaitWithTimeout("A's production credit grant reaches its acknowledgement gate") {
            try await grantEntered.waitForCount(1)
        }
        let ownerA = try await smbIssue102AwaitWithTimeout("A is delivered and its slot is released while grant ack waits") {
            try await ownershipSnapshots.waitForSnapshot {
                $0.command == SMB2Commands.read
                    && $0.offset == 0
                    && $0.slotReleased
                    && $0.outstandingCreditGrantAcknowledgements == 1
            }
        }
        try await smbIssue102AwaitWithTimeout("A's released slot is reused by a later READ") {
            try await transport.waitForReadCount(5)
        }
        let reusedRequest = try XCTUnwrap(transport.readRequests.first { $0.offset == UInt64(testChunkSize * 4) })
        let ownerB = try XCTUnwrap(ownershipSnapshots.first {
            $0.command == SMB2Commands.read
                && $0.offset == UInt64(testChunkSize * 4)
                && $0.selectedPrecommitOwned
        }, "the reused slot has a new canonical request identity")
        XCTAssertNotEqual(ownerB.identity, ownerA.identity)
        XCTAssertEqual(ownerB.transferIdentifier, ownerA.transferIdentifier)
        XCTAssertEqual(ownerB.slotIndex, ownerA.slotIndex)
        XCTAssertEqual(ownerB.slotSequence, ownerA.slotSequence + 1)
        let slotBeforeAck = try await smbIssue102AwaitWithTimeout(
            "B's sender callback finishes before A's delayed grant is released",
            timeout: .seconds(10)
        ) {
            while true {
                if let snapshot = await session.transferSlotSnapshotForTesting(
                    transferIdentifier: ownerB.transferIdentifier,
                    slotIndex: ownerB.slotIndex
                ), snapshot.sendPhase == "fullySent", snapshot.sendOwnerFinished {
                    return snapshot
                }
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        XCTAssertEqual(slotBeforeAck.requestIdentity, ownerB.identity)
        XCTAssertEqual(ownerB.offset, reusedRequest.offset)
        XCTAssertEqual(slotBeforeAck.offset, UInt64(testChunkSize * 4))
        XCTAssertEqual(slotBeforeAck.slotSequence, ownerB.slotSequence)
        XCTAssertEqual(slotBeforeAck.phase, "committed")
        XCTAssertEqual(slotBeforeAck.sendPhase, "fullySent")
        XCTAssertTrue(slotBeforeAck.sendOwnerFinished)
        XCTAssertNil(slotBeforeAck.payload)
        let ownerCountBeforeAck = slotBeforeAck.epochOutstandingOwnerCount

        releaseGrant.release()
        try await smbIssue102AwaitWithTimeout("A's delayed production grant ack is applied") {
            try await grantAcknowledged.waitForCount(1)
        }
        let ownerAAfterAck = try XCTUnwrap(ownershipSnapshots.latest(for: ownerA.identity))
        XCTAssertEqual(ownerAAfterAck.outstandingCreditGrantAcknowledgements, 0)
        let ownerARecordAfterAck = await session.postAuthRequestRecordSnapshotForTesting(messageId: requestA.header.messageId)
        XCTAssertNil(ownerARecordAfterAck, "A's canonical record is reclaimed through the production ack path")
        let optionalSlotAfterAck = await session.transferSlotSnapshotForTesting(
            transferIdentifier: ownerB.transferIdentifier,
            slotIndex: ownerB.slotIndex
        )
        let slotAfterAck = try XCTUnwrap(optionalSlotAfterAck)
        XCTAssertEqual(slotAfterAck.transferIdentifier, slotBeforeAck.transferIdentifier)
        XCTAssertEqual(slotAfterAck.epoch, slotBeforeAck.epoch)
        XCTAssertEqual(slotAfterAck.requestFrontier, slotBeforeAck.requestFrontier)
        XCTAssertEqual(slotAfterAck.retireFrontier, slotBeforeAck.retireFrontier)
        XCTAssertEqual(slotAfterAck.epochOutstandingOwnerCount, ownerCountBeforeAck - 1)
        XCTAssertEqual(slotAfterAck.phase, slotBeforeAck.phase)
        XCTAssertEqual(slotAfterAck.requestIdentity, slotBeforeAck.requestIdentity)
        XCTAssertEqual(slotAfterAck.slotSequence, slotBeforeAck.slotSequence)
        XCTAssertEqual(slotAfterAck.offset, slotBeforeAck.offset)
        XCTAssertEqual(slotAfterAck.requestedLength, slotBeforeAck.requestedLength)
        XCTAssertEqual(slotAfterAck.sendPhase, slotBeforeAck.sendPhase)
        XCTAssertEqual(slotAfterAck.sendOwnerFinished, slotBeforeAck.sendOwnerFinished)
        XCTAssertEqual(slotAfterAck.payload, slotBeforeAck.payload)
        XCTAssertEqual(slotAfterAck.hasFailure, slotBeforeAck.hasFailure)
        XCTAssertFalse(slotAfterAck.externalOwner)

        let remainingRequests = transport.readRequests.filter { $0.header.messageId != requestA.header.messageId }
        XCTAssertEqual(remainingRequests.count, 4)
        for (index, request) in remainingRequests.enumerated() {
            let marker = UInt8(0xb0 + index)
            try transport.respond(
                to: request,
                payload: Array(repeating: marker, count: testChunkSize),
                credits: 1
            )
        }
        try await smbIssue102AwaitWithTimeout("late-grant READ completes with the reused slot's payload intact") {
            try await operation.value
        }
        XCTAssertEqual(chunks.chunks, [
            Array(repeating: 0xa1, count: testChunkSize),
            Array(repeating: 0xb0, count: testChunkSize),
            Array(repeating: 0xb1, count: testChunkSize),
            Array(repeating: 0xb2, count: testChunkSize),
            Array(repeating: 0xb3, count: testChunkSize)
        ])
        let activeRecordsAfterRead = await session.activePostAuthRequestRecordCountForTesting()
        let pendingAfterRead = await session.pendingCountForTesting()
        let lifecycleAfterRead = await session.transferLifecycleCountsForTesting()
        XCTAssertEqual(activeRecordsAfterRead, 0)
        XCTAssertEqual(pendingAfterRead, 0)
        XCTAssertEqual(lifecycleAfterRead.readTransfers, 0)
        XCTAssertEqual(lifecycleAfterRead.readTimers, 0)
        XCTAssertEqual(lifecycleAfterRead.slotLeases, 0)
        await session.setCreditGrantAfterAwaitHookForTesting(nil)
        await session.setFinalCreditGrantAcknowledgedHookForTesting(nil)
        await session.setTransferRequestOwnershipHookForTesting(nil)
        await session.closeTransportAndWait(cause: "late_grant_slot_reuse_test_complete")
    }

    func testSuspendedAsyncReadCallbackDoesNotHoldSessionOrTerminalWireLease() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let virtualTime = SMBReadPipelineVirtualClock()
        let cleanupSleeper = SMBKeyedManualSleeper()
        let sessionTime = SMBSessionMonotonicTime(
            now: { virtualTime.now() },
            sleep: { try await cleanupSleeper.sleep(for: $0) }
        )
        let session = makeSession(
            transport: transport,
            credits: 81,
            cleanupTimeout: .seconds(30),
            sessionTime: sessionTime,
            cleanupTimeoutSleeper: { try await cleanupSleeper.sleep(for: $0) }
        )
        let executorEvents = SMBSessionExecutorObservationRecorder()
        session.sessionExecutor.setExecutionObserverForTesting { executorEvents.append($0) }
        await session.installSenderLoopStateForTesting(sessionId: 1, firstMessageId: 0)
        let client = SMBClientSession(session: session, treeId: 1)
        let callbackEntered = SMBContinuationCountBarrier()
        let callbackReturned = SMBContinuationCountBarrier()
        let callbackExecution = SMBCallbackExecutionRecorder()
        let callbackGate = SMBAsyncCallbackSuspensionGate()
        let operationReturned = SMBContinuationCountBarrier()
        let readerJoinStarted = SMBContinuationCountBarrier()
        let terminalJoinCompleted = SMBContinuationCountBarrier()
        let ownershipSnapshots = SMBReadTransferOwnershipSnapshotRecorder()
        await session.setTerminalJoinCompletedHookForTesting {
            terminalJoinCompleted.signal()
        }
        await session.setTransferRequestOwnershipHookForTesting { snapshot in
            ownershipSnapshots.append(snapshot)
        }
        await session.setReaderTaskJoinSnapshotHookForTesting { _ in
            readerJoinStarted.signal()
        }
        defer {
            callbackGate.release()
            transport.failConnection()
        }

        let operation = Task {
            defer { operationReturned.signal() }
            try await client.withReadStream(path: "blocked-callback.bin", knownSize: UInt64(testChunkSize * 4)) { _ in
                callbackExecution.record(on: session.sessionExecutor)
                callbackEntered.signal()
                await callbackGate.suspend()
                callbackReturned.signal()
            }
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "blocked callback READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        let recordsBeforeCancellation = await session.activePostAuthRequestRecordCountForTesting()
        XCTAssertGreaterThan(recordsBeforeCancellation, 0, "the drain oracle must start with live post-auth request records")
        let request = transport.readRequests[0]
        try transport.respond(to: request, payload: Array(repeating: 0x5a, count: testChunkSize))
        try await smbIssue102AwaitWithTimeout("async READ callback entered") {
            try await callbackEntered.waitForCount(1)
        }

        operation.cancel()
        try await smbIssue102AwaitWithTimeout("same-session cancellation reaches the transfer while callback is suspended") {
            await session.waitForReadTransfersStoppedForTesting()
        }
        try await smbIssue102AwaitWithTimeout("suspended-callback READ drain deadline") {
            await cleanupSleeper.waitUntilSleeping(for: .seconds(30))
        }
        let stoppedLeaseCounts = await session.readTransferCallbackLeaseCountsForTesting()
        XCTAssertEqual(stoppedLeaseCounts.delivery, 1)
        let readersBeforeDeadline = await session.readerTaskCountForTesting()
        XCTAssertGreaterThan(readersBeforeDeadline, 0)

        virtualTime.advance(by: .seconds(31))
        cleanupSleeper.fire(for: .seconds(30))
        try await smbIssue102AwaitWithTimeout("wire drain deadline closes while async callback is suspended") {
            try await transport.waitForCloseCount(1)
        }
        try await smbIssue102AwaitWithTimeout("transfer deadline starts reader join while callback is suspended") {
            try await readerJoinStarted.waitForCount(1)
        }
        try await smbIssue102AwaitWithTimeout("terminal join completes while callback is suspended") {
            try await terminalJoinCompleted.waitForCount(1)
        }
        let joinedLeaseCounts = await session.readTransferCallbackLeaseCountsForTesting()
        XCTAssertEqual(joinedLeaseCounts.delivery, 1)
        let activeRecordsAfterJoin = await session.activePostAuthRequestRecordCountForTesting()
        XCTAssertEqual(activeRecordsAfterJoin, 1, "the callback's canonical request record remains owned until callback return")
        let senderTasksAfterJoin = await session.senderTaskCountForTesting()
        let readerTasksAfterJoin = await session.readerTaskCountForTesting()
        let pendingAfterJoin = await session.pendingCountForTesting()
        let wireRecordsAfterJoin = await session.wirePendingRecordCountForTesting()
        let lifecycleAfterJoin = await session.transferLifecycleCountsForTesting()
        XCTAssertEqual(senderTasksAfterJoin, 0)
        XCTAssertEqual(readerTasksAfterJoin, 0)
        XCTAssertEqual(pendingAfterJoin, 0)
        XCTAssertEqual(wireRecordsAfterJoin, 0)
        XCTAssertEqual(lifecycleAfterJoin.readTransfers, 1)
        XCTAssertEqual(lifecycleAfterJoin.writeTransfers, 0)
        XCTAssertEqual(lifecycleAfterJoin.pendingReadDecodes, 0)
        XCTAssertEqual(lifecycleAfterJoin.supplierLeases, 0)
        XCTAssertEqual(lifecycleAfterJoin.deliveryLeases, 1)
        XCTAssertEqual(lifecycleAfterJoin.slotLeases, 1)
        XCTAssertEqual(lifecycleAfterJoin.wireOperationBarriers, 0)
        let callbackOwner = try XCTUnwrap(ownershipSnapshots.first {
            $0.command == SMB2Commands.read && $0.deliveryOwned
        })
        let joinedCallbackOwner = try XCTUnwrap(ownershipSnapshots.latest(for: callbackOwner.identity))
        XCTAssertTrue(joinedCallbackOwner.deliveryOwned)
        XCTAssertTrue(joinedCallbackOwner.deliveryUnresolved)
        XCTAssertEqual(joinedCallbackOwner.wire, .sessionTerminal)
        XCTAssertFalse(joinedCallbackOwner.slotReleased, "terminal join retains the callback's slot lease")
        XCTAssertFalse(joinedCallbackOwner.slotVacant, "the callback's slot cannot be reused before its lease returns")
        XCTAssertEqual(transport.closeCount, 1)
        assertSessionExecutorPlacements(
            executorEvents.allObservations,
            on: session.sessionExecutor,
            required: [.readTransferDrainTimerWake, .readCancellationTask]
        )
        let callbackSessionContext = try XCTUnwrap(callbackExecution.observation)
        XCTAssertTrue(callbackSessionContext.isOnExecutorQueue)
        XCTAssertTrue(callbackSessionContext.taskExecutorMatches)

        callbackGate.release()
        try await smbIssue102AwaitWithTimeout("suspended READ callback returned") {
            try await callbackReturned.waitForCount(1)
        }
        let callbackLeaseReturned = try await smbIssue102AwaitWithTimeout("callback return releases its slot lease") {
            try await ownershipSnapshots.waitForSnapshot(for: callbackOwner.identity) {
                !$0.deliveryOwned && $0.slotReleased && $0.deliveryDiscarded
            }
        }
        XCTAssertFalse(callbackLeaseReturned.deliveryOwned)
        XCTAssertTrue(callbackLeaseReturned.slotReleased)
        XCTAssertTrue(callbackLeaseReturned.slotVacant)
        let operationFailed = try await smbIssue102AwaitWithTimeout("cancelled READ operation completes after callback") {
            do {
                try await operation.value
                return false
            } catch {
                return true
            }
        }
        XCTAssertTrue(operationFailed, "cancelled operation unexpectedly succeeded")
        try await smbIssue102AwaitWithTimeout("operation return is recorded once") {
            try await operationReturned.waitForCount(1)
        }
        let readLeaseCountsAfterReturn = await session.readTransferCallbackLeaseCountsForTesting()
        let lifecycleAfterReturn = await session.transferLifecycleCountsForTesting()
        let senderTasksAfterReturn = await session.senderTaskCountForTesting()
        let readerTasksAfterReturn = await session.readerTaskCountForTesting()
        let pendingAfterReturn = await session.pendingCountForTesting()
        let wireRecordsAfterReturn = await session.wirePendingRecordCountForTesting()
        XCTAssertEqual(readLeaseCountsAfterReturn.delivery, 0)
        XCTAssertEqual(readLeaseCountsAfterReturn.retirement, 0)
        XCTAssertEqual(lifecycleAfterReturn.readTransfers, 0)
        XCTAssertEqual(lifecycleAfterReturn.writeTransfers, 0)
        XCTAssertEqual(lifecycleAfterReturn.pendingReadDecodes, 0)
        XCTAssertEqual(lifecycleAfterReturn.readTimers, 0)
        XCTAssertEqual(lifecycleAfterReturn.writeTimers, 0)
        XCTAssertEqual(lifecycleAfterReturn.supplierLeases, 0)
        XCTAssertEqual(lifecycleAfterReturn.deliveryLeases, 0)
        XCTAssertEqual(lifecycleAfterReturn.slotLeases, 0)
        XCTAssertEqual(lifecycleAfterReturn.wireOperationBarriers, 0)
        XCTAssertEqual(senderTasksAfterReturn, 0)
        XCTAssertEqual(readerTasksAfterReturn, 0)
        XCTAssertEqual(pendingAfterReturn, 0)
        XCTAssertEqual(wireRecordsAfterReturn, 0)
        let releasedCounts = await session.readTransferCallbackLeaseCountsForTesting()
        XCTAssertEqual(releasedCounts.delivery, 0)
        XCTAssertEqual(releasedCounts.retirement, 0)
        let activeRecordsAfterCallbackReturn = await session.activePostAuthRequestRecordCountForTesting()
        XCTAssertEqual(activeRecordsAfterCallbackReturn, 0)
        await session.setTransferRequestOwnershipHookForTesting(nil)
    }

    func testReadCallbackReturningBeforeTerminalJoinReleasesSlotAtJoin() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let virtualTime = SMBReadPipelineVirtualClock()
        let cleanupSleeper = SMBKeyedManualSleeper()
        let sessionTime = SMBSessionMonotonicTime(
            now: { virtualTime.now() },
            sleep: { try await cleanupSleeper.sleep(for: $0) }
        )
        let session = makeSession(
            transport: transport,
            credits: 81,
            cleanupTimeout: .seconds(30),
            sessionTime: sessionTime,
            cleanupTimeoutSleeper: { try await cleanupSleeper.sleep(for: $0) }
        )
        await session.installSenderLoopStateForTesting(sessionId: 1, firstMessageId: 0)
        let client = SMBClientSession(session: session, treeId: 1)
        let callbackEntered = SMBContinuationCountBarrier()
        let callbackReturned = SMBContinuationCountBarrier()
        let callbackGate = SMBAsyncCallbackSuspensionGate()
        let readerJoinStarted = SMBContinuationCountBarrier()
        let readerExitEntered = SMBContinuationCountBarrier()
        let readerExitGate = SMBAsyncCallbackSuspensionGate()
        let terminalJoinCompleted = SMBContinuationCountBarrier()
        let ownershipSnapshots = SMBReadTransferOwnershipSnapshotRecorder()
        await session.setTerminalJoinCompletedHookForTesting {
            terminalJoinCompleted.signal()
        }
        await session.setTransferRequestOwnershipHookForTesting { snapshot in
            ownershipSnapshots.append(snapshot)
        }
        await session.setReaderTaskJoinSnapshotHookForTesting { _ in
            readerJoinStarted.signal()
        }
        await session.setReaderTaskExitHookForTesting { _ in
            readerExitEntered.signal()
            await readerExitGate.suspend()
        }
        defer {
            callbackGate.release()
            readerExitGate.release()
            transport.failConnection()
        }

        let operation = Task {
            try await client.withReadStream(path: "prejoin-callback-return.bin", knownSize: UInt64(testChunkSize * 4)) { _ in
                callbackEntered.signal()
                await callbackGate.suspend()
                callbackReturned.signal()
            }
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "prejoin callback READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        let request = transport.readRequests[0]
        try transport.respond(to: request, payload: Array(repeating: 0x5a, count: testChunkSize))
        try await smbIssue102AwaitWithTimeout("async READ callback enters before terminal close") {
            try await callbackEntered.waitForCount(1)
        }

        operation.cancel()
        try await smbIssue102AwaitWithTimeout("prejoin callback cancellation stops the transfer") {
            await session.waitForReadTransfersStoppedForTesting()
        }
        try await smbIssue102AwaitWithTimeout("prejoin callback drain timer is installed") {
            await cleanupSleeper.waitUntilSleeping(for: .seconds(30))
        }
        virtualTime.advance(by: .seconds(31))
        cleanupSleeper.fire(for: .seconds(30))
        try await smbIssue102AwaitWithTimeout("terminal close starts while callback is suspended") {
            try await transport.waitForCloseCount(1)
        }
        try await smbIssue102AwaitWithTimeout("terminal join snapshots its reader before callback return") {
            try await readerJoinStarted.waitForCount(1)
        }
        try await smbIssue102AwaitWithTimeout("reader exit is held inside terminal join") {
            try await readerExitEntered.waitForCount(1)
        }

        let callbackOwner = try XCTUnwrap(ownershipSnapshots.first {
            $0.command == SMB2Commands.read && $0.deliveryOwned
        })
        callbackGate.release()
        try await smbIssue102AwaitWithTimeout("callback returns before terminal reader join") {
            try await callbackReturned.waitForCount(1)
        }
        let prejoinReturn: SMBTransferRequestOwnershipSnapshot
        do {
            prejoinReturn = try await smbIssue102AwaitWithTimeout("prejoin delivery return is recorded") {
                try await ownershipSnapshots.waitForSnapshot(for: callbackOwner.identity) {
                    !$0.deliveryOwned && $0.deliveryDiscarded
                }
            }
        } catch {
            readerExitGate.release()
            _ = try? await smbIssue102AwaitWithTimeout("failure cleanup releases the held reader join") {
                try await terminalJoinCompleted.waitForCount(1)
            }
            throw error
        }
        XCTAssertFalse(prejoinReturn.deliveryOwned)
        XCTAssertTrue(prejoinReturn.deliveryDiscarded)
        XCTAssertFalse(prejoinReturn.slotReleased, "the slot stays charged until terminal send owners join")
        XCTAssertFalse(prejoinReturn.slotVacant)
        let activeRecordsBeforeJoin = await session.activePostAuthRequestRecordCountForTesting()
        XCTAssertEqual(activeRecordsBeforeJoin, 1)

        readerExitGate.release()
        try await smbIssue102AwaitWithTimeout("terminal join releases the returned callback slot") {
            try await terminalJoinCompleted.waitForCount(1)
        }
        let joinedReturn = try XCTUnwrap(ownershipSnapshots.latest(for: callbackOwner.identity))
        XCTAssertTrue(joinedReturn.slotReleased)
        XCTAssertTrue(joinedReturn.slotVacant)
        XCTAssertFalse(joinedReturn.deliveryOwned)
        let activeRecordsAfterJoin = await session.activePostAuthRequestRecordCountForTesting()
        let lifecycleAfterJoin = await session.transferLifecycleCountsForTesting()
        XCTAssertEqual(activeRecordsAfterJoin, 0)
        XCTAssertEqual(lifecycleAfterJoin.slotLeases, 0)
        XCTAssertEqual(lifecycleAfterJoin.wireOperationBarriers, 0)
        let operationFailed = try await smbIssue102AwaitWithTimeout("READ operation completes after terminal join") {
            do {
                try await operation.value
                return false
            } catch {
                return true
            }
        }
        XCTAssertTrue(operationFailed)
        await session.setTransferRequestOwnershipHookForTesting(nil)
        await session.setReaderTaskExitHookForTesting(nil)
    }

    func testDecodeFinishBeforeTerminalJoinReclaimsReturnedOwnerAfterJoin() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 81)
        await session.installSenderLoopStateForTesting(sessionId: 1, firstMessageId: 0)
        let client = SMBClientSession(session: session, treeId: 1)
        let decodeEntered = SMBContinuationCountBarrier()
        let decodeGate = SMBAsyncCallbackSuspensionGate()
        let readerJoinStarted = SMBContinuationCountBarrier()
        let readerExitEntered = SMBContinuationCountBarrier()
        let readerExitGate = SMBAsyncCallbackSuspensionGate()
        let terminalJoinCompleted = SMBContinuationCountBarrier()
        let ownershipSnapshots = SMBReadTransferOwnershipSnapshotRecorder()
        await session.setTerminalJoinCompletedHookForTesting {
            terminalJoinCompleted.signal()
        }
        await session.setReaderTaskJoinSnapshotHookForTesting { _ in
            readerJoinStarted.signal()
        }
        await session.setReaderTaskExitHookForTesting { _ in
            readerExitEntered.signal()
            await readerExitGate.suspend()
        }
        await session.setTransferRequestOwnershipHookForTesting { snapshot in
            ownershipSnapshots.append(snapshot)
        }

        let operation = Task {
            try await SMBDownloadTestSeams.$beforeReadDecodeFinishForTesting.withValue({ ticket in
                guard ticket.offset == 0 else { return nil }
                return Task {
                    decodeEntered.signal()
                    await decodeGate.suspend()
                }
            }, operation: {
                try await client.withReadStream(
                    path: "terminal-decode-owner.bin",
                    knownSize: UInt64(testChunkSize)
                ) { _ in }
            })
        }

        var terminalClose: Task<Void, Never>?
        var testFailure: Error?
        do {
            try await waitForCommand(transport, SMB2Commands.create, label: "terminal decode CREATE")
            try transport.completeCreate()
            try await smbIssue102AwaitWithTimeout("terminal decode READ request") {
                try await transport.waitForReadCount(1)
            }
            let readRequest = try XCTUnwrap(transport.readRequests.first { $0.offset == 0 })
            try transport.respond(to: readRequest, payload: Array(repeating: 0x6d, count: testChunkSize))
            try await smbIssue102AwaitWithTimeout("production READ decode reaches its return gate") {
                try await decodeEntered.waitForCount(1)
            }

            let decodeOwner = try XCTUnwrap(ownershipSnapshots.first {
                $0.command == SMB2Commands.read && $0.offset == 0 && $0.decodeOwned
            })
            XCTAssertFalse(decodeOwner.deliveryOwned)
            XCTAssertFalse(decodeOwner.slotReleased)
            XCTAssertFalse(decodeOwner.slotVacant)

            let closeTask = Task { await session.closeTransportAndWait(cause: "terminal_decode_owner_join") }
            terminalClose = closeTask
            try await smbIssue102AwaitWithTimeout("terminal join snapshots its reader before decode return") {
                try await readerJoinStarted.waitForCount(1)
            }
            try await smbIssue102AwaitWithTimeout("reader exit remains held before terminal join") {
                try await readerExitEntered.waitForCount(1)
            }

            decodeGate.release()
            let decodeReturnedBeforeJoin = try await smbIssue102AwaitWithTimeout(
                "production READ finishDecode returns before terminal send-owner join"
            ) {
                try await ownershipSnapshots.waitForSnapshot(for: decodeOwner.identity) {
                    !$0.decodeOwned
                }
            }
            XCTAssertFalse(decodeReturnedBeforeJoin.slotReleased)
            XCTAssertFalse(decodeReturnedBeforeJoin.slotVacant)
            let recordsBeforeJoin = await session.activePostAuthRequestRecordCountForTesting()
            let lifecycleBeforeJoin = await session.transferLifecycleCountsForTesting()
            XCTAssertEqual(recordsBeforeJoin, 1)
            XCTAssertEqual(lifecycleBeforeJoin.slotLeases, 1)

            readerExitGate.release()
            try await smbIssue102AwaitWithTimeout("terminal join completes after decode owner return") {
                try await terminalJoinCompleted.waitForCount(1)
            }
            try await smbIssue102AwaitWithTimeout("terminal close task joins") {
                await closeTask.value
            }
            let ownerAfterJoin = try XCTUnwrap(ownershipSnapshots.latest(for: decodeOwner.identity))
            XCTAssertFalse(ownerAfterJoin.decodeOwned)
            XCTAssertTrue(ownerAfterJoin.slotReleased)
            XCTAssertTrue(ownerAfterJoin.slotVacant)
            let operationFailed = try await smbIssue102AwaitWithTimeout("terminal READ operation completes") {
                do {
                    try await operation.value
                    return false
                } catch {
                    return true
                }
            }
            XCTAssertTrue(operationFailed, "terminal READ unexpectedly succeeded")
            let recordsAfterJoin = await session.activePostAuthRequestRecordCountForTesting()
            let lifecycleAfterJoin = await session.transferLifecycleCountsForTesting()
            XCTAssertEqual(recordsAfterJoin, 0)
            XCTAssertEqual(lifecycleAfterJoin.readTransfers, 0)
            XCTAssertEqual(lifecycleAfterJoin.pendingReadDecodes, 0)
            XCTAssertEqual(lifecycleAfterJoin.deliveryLeases, 0)
            XCTAssertEqual(lifecycleAfterJoin.slotLeases, 0)
        } catch {
            testFailure = error
        }

        decodeGate.release()
        readerExitGate.release()
        transport.failConnection()
        if let terminalClose {
            try? await smbIssue102AwaitWithTimeout("terminal decode fixture close cleanup") {
                await terminalClose.value
            }
        }
        try? await smbIssue102AwaitWithTimeout("terminal decode fixture operation cleanup") {
            _ = try? await operation.value
        }
        await session.setTransferRequestOwnershipHookForTesting(nil)
        await session.setReaderTaskJoinSnapshotHookForTesting(nil)
        await session.setReaderTaskExitHookForTesting(nil)
        if let testFailure { throw testFailure }
    }

    func testSynchronousReadCallbackOccupiesSessionExecutorUntilItReturns() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 81)
        let client = SMBClientSession(session: session, treeId: 1)
        let callbackEntered = SMBContinuationCountBarrier()
        let callbackReturned = SMBContinuationCountBarrier()
        let callbackExecution = SMBCallbackExecutionRecorder()
        let callbackGate = SMBBlockingCallbackGate()
        let executorEvents = SMBSessionExecutorObservationRecorder()
        session.sessionExecutor.setExecutionObserverForTesting { executorEvents.append($0) }
        defer {
            callbackGate.release()
            transport.failConnection()
        }

        let operation = Task {
            try await client.withReadStream(path: "sync-blocked-callback.bin", knownSize: UInt64(testChunkSize * 4)) { _ in
                callbackExecution.record(on: session.sessionExecutor)
                callbackEntered.signal()
                callbackGate.block()
                callbackReturned.signal()
            }
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "sync-blocked callback READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        try transport.respond(
            to: transport.readRequests[0],
            payload: Array(repeating: 0x4b, count: testChunkSize)
        )
        try await smbIssue102AwaitWithTimeout("synchronous READ callback entered") {
            try await callbackEntered.waitForCount(1)
        }

        operation.cancel()
        XCTAssertTrue(executorEvents.contains(.readCancellationRequested))
        XCTAssertFalse(
            executorEvents.contains(.readCancellationApplied),
            "session cancellation state must wait while the synchronous callback occupies S"
        )

        callbackGate.release()
        try await smbIssue102AwaitWithTimeout("synchronous READ callback returned") {
            try await callbackReturned.waitForCount(1)
        }
        try await smbIssue102AwaitWithTimeout("cancel state advances after synchronous callback returns") {
            await session.waitForReadTransfersStoppedForTesting()
        }
        // The transfer can stop through the driver before the cancellation Task records that it
        // applied, so wait for the applied event itself rather than for the stop.
        try await smbIssue102AwaitWithTimeout("cancellation Task applies after the callback returns") {
            while !executorEvents.contains(.readCancellationApplied) {
                await Task.yield()
            }
        }
        assertSessionExecutorPlacements(
            executorEvents.allObservations,
            on: session.sessionExecutor,
            required: [.readCancellationRequested, .readCancellationTask, .readCancellationApplied]
        )
        let callbackSessionContext = try XCTUnwrap(callbackExecution.observation)
        XCTAssertTrue(callbackSessionContext.isOnExecutorQueue)
        XCTAssertTrue(callbackSessionContext.taskExecutorMatches)

        transport.failConnection()
        do {
            try await smbIssue102AwaitWithTimeout("synchronous callback cancellation cleanup") {
                try await operation.value
            }
            XCTFail("cancelled read stream unexpectedly succeeded")
        } catch {
            // Cancellation or the deliberately failed transport terminates the transfer.
        }
    }

    /// The comparison of the bytes already uploaded runs on the READ window: all its READs go out before the first is
    /// answered, and a changed byte in a middle chunk or a remote that comes back short refuses the resume (issue 204).
    func testUploadResumeComparesTheRemotePrefixWithPipelinedReads() async throws {
        try await assertUploadResumeRefuses(changingByteOfChunk: 1)
        try await assertUploadResumeRefuses(shorteningLastChunkBy: 1)
    }

    private func assertUploadResumeRefuses(
        changingByteOfChunk changedChunk: Int? = nil,
        shorteningLastChunkBy shortening: Int = 0
    ) async throws {
        let chunkCount = 3
        let local = (0..<(chunkSize * 4)).map { UInt8(truncatingIfNeeded: $0 / 7 &+ $0 % 251) }
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 81)
        let client = SMBClientSession(session: session, treeId: 1)
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-resume-\(UUID().uuidString)")
        try Data(local).write(to: fileURL)
        defer {
            transport.failConnection()
            try? FileManager.default.removeItem(at: fileURL)
        }

        let upload = Task { try await client.upload(path: "file.bin", fileURL: fileURL, overwrite: false, resume: true) }
        try await waitForCommand(transport, SMB2Commands.create, label: "resume CREATE")
        try transport.completeCreate(fileSize: UInt64(chunkSize * chunkCount))
        await session.installSenderLoopStateForTesting(sessionId: 1, firstMessageId: 1)
        try await waitForReadCount(transport, chunkCount)

        let reads = Array(transport.readRequests.prefix(chunkCount))
        XCTAssertEqual(reads.map(\.offset), (0..<chunkCount).map { UInt64($0 * chunkSize) })
        for (index, request) in reads.enumerated() {
            let start = Int(request.offset)
            var payload = Array(local[start..<(start + chunkSize)])
            if index == changedChunk { payload[chunkSize / 2] ^= 0xff }
            if index == chunkCount - 1 { payload.removeLast(shortening) }
            try transport.respond(to: request, payload: payload, credits: 16)
        }
        if shortening > 0 {
            // The driver asks for the rest of a short chunk; END_OF_FILE says the remote has nothing more.
            try await waitForReadCount(transport, chunkCount + 1)
            try transport.respond(to: transport.readRequests[chunkCount], status: SMB2Status.endOfFile, credits: 16)
        }
        try await waitForCommand(transport, SMB2Commands.close, label: "resume CLOSE after the refusal")
        try transport.completeClose()
        do {
            try await smbIssue102AwaitWithTimeout("resume refusal") { try await upload.value }
            XCTFail("the resume must be refused")
        } catch let error as SMBCodecError {
            XCTAssertEqual(error, .invalidValue("remote upload resume prefix does not match local source"))
        }
    }

    func testClientSessionReadUsesFourPipelinedReadsAndReturnsOffsetOrderedBytes() async throws {
        let testChunkSize = chunkSize
        let totalSize = testChunkSize * 5
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 81)
        let (executorEvents, executorEventContinuation) = AsyncStream.makeStream(of: SMBSessionExecutorObservation.self)
        session.sessionExecutor.setExecutionObserverForTesting { observation in
            executorEventContinuation.yield(observation)
        }
        let sessionExecutorContext = await session.executionContextForTesting()
        let client = SMBClientSession(session: session, treeId: 1)
        let progress = TransferProgressCollector()
        defer { transport.failConnection() }

        let operation = Task {
            try await client.read(
                path: "file.bin",
                knownSize: UInt64(totalSize),
                onProgress: { value in
                    session.sessionExecutor.recordExecutionContextForTesting(.progressCallback)
                    progress.append(value)
                }
            )
        }
        try await waitForCommand(transport, SMB2Commands.create, label: "readAll CREATE")
        try transport.completeCreate()
        await session.installSenderLoopStateForTesting(sessionId: 1, firstMessageId: 1)
        try await waitForReadCount(transport, 4)

        let firstEpoch = transport.readRequests
        XCTAssertEqual(firstEpoch.count, 4)
        XCTAssertEqual(firstEpoch.map(\.offset), (0..<4).map { UInt64($0 * testChunkSize) })
        XCTAssertEqual(firstEpoch.map { $0.header.messageId }, [1, 17, 33, 49])
        let pendingFirstEpoch = await session.pendingCountForTesting()
        XCTAssertEqual(pendingFirstEpoch, 4)

        for request in firstEpoch.reversed() {
            let chunkNumber = Int(request.offset / UInt64(testChunkSize)) + 1
            try transport.respond(
                to: request,
                payload: Array(repeating: UInt8(chunkNumber), count: testChunkSize),
                credits: 16
            )
        }
        try await waitForReadCount(transport, 5)
        let fifthRequest = transport.readRequests[4]
        XCTAssertEqual(fifthRequest.offset, UInt64(testChunkSize * 4))
        XCTAssertEqual(fifthRequest.header.messageId, 65)
        try transport.respond(
            to: fifthRequest,
            payload: Array(repeating: 5, count: testChunkSize),
            credits: 16
        )

        let data = try await smbIssue102AwaitWithTimeout("pipelined readAll completion") {
            try await operation.value
        }
        XCTAssertEqual(data, (1...5).flatMap { Array(repeating: UInt8($0), count: testChunkSize) })
        #if os(Linux)
        // Only glibc keeps a reserved 5 MiB buffer within a few KiB of the request. Darwin rounds large allocations
        // coarsely and per release (macOS 26 returned 7,897,056 for this read; this Mac rounds a 3 MiB reservation up to
        // 5 MiB), so a capacity there cannot tell the reserved buffer from a regrown one.
        XCTAssertLessThan(data.capacity, totalSize + totalSize / 4, "the whole read lands in one buffer sized up front, not regrown by doubling")
        #endif
        let snapshots = progress.snapshots
        XCTAssertFalse(snapshots.isEmpty)
        XCTAssertEqual(snapshots.last?.bytesTransferred, UInt64(totalSize))
        XCTAssertEqual(snapshots.last?.totalBytes, UInt64(totalSize))
        XCTAssertTrue(snapshots.allSatisfy { $0.bytesTransferred > 0 && $0.bytesTransferred <= UInt64(totalSize) })
        XCTAssertTrue(zip(snapshots, snapshots.dropFirst()).allSatisfy {
            $0.bytesTransferred <= $1.bytesTransferred
        })
        XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.cancel))
        let pendingAfterSuccess = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterSuccess, 0)
        let activeRecordsAfterSuccess = await session.activePostAuthRequestRecordCountForTesting()
        let lifecycleAfterSuccess = await session.transferLifecycleCountsForTesting()
        XCTAssertEqual(activeRecordsAfterSuccess, 0, "successful READ delivery reclaims canonical records before session close")
        XCTAssertEqual(lifecycleAfterSuccess.readTransfers, 0)
        XCTAssertEqual(lifecycleAfterSuccess.writeTransfers, 0)
        XCTAssertEqual(lifecycleAfterSuccess.readTimers, 0)
        XCTAssertEqual(lifecycleAfterSuccess.slotLeases, 0)
        XCTAssertEqual(transport.closeCount, 0, "the recovery oracle runs on an open session")
        await session.closeTransportAndWait(cause: "read_driver_executor_placement_test")
        executorEventContinuation.finish()

        var allObservations: [SMBSessionExecutorObservation] = []
        var observations: [SMBSessionExecutorProbePoint: SMBSessionExecutorObservation] = [:]
        for await observation in executorEvents {
            allObservations.append(observation)
            observations[observation.point] = observation
        }
        assertSessionExecutorPlacements(
            allObservations,
            on: session.sessionExecutor,
            required: [.readDriver, .readDriverAfterStep, .sendOwnerTask]
        )
        for point in [SMBSessionExecutorProbePoint.readDriver, .readDriverAfterStep] {
            let observation = try XCTUnwrap(observations[point], "missing execution probe for \(point)")
            XCTAssertTrue(observation.isOnExecutorQueue)
            XCTAssertTrue(observation.taskExecutorMatches)
            XCTAssertEqual(observation.executorIdentity, sessionExecutorContext.executorIdentity)
        }
        let progressContext = try XCTUnwrap(observations[.progressCallback])
        XCTAssertFalse(progressContext.isOnExecutorQueue)
        XCTAssertFalse(progressContext.taskExecutorMatches)
    }

    func testClientSessionReadShortChunkThenEOFKeepsShortReadErrorAndProgress() async throws {
        let requested = 64 * 1024
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 1)
        let client = SMBClientSession(session: session, treeId: 1)
        let progress = TransferProgressCollector()
        defer { transport.failConnection() }

        let operation = Task {
            try await client.read(path: "short.bin", knownSize: UInt64(requested), onProgress: progress.append)
        }
        try await waitForCommand(transport, SMB2Commands.create, label: "short readAll CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 1)
        let first = transport.readRequests[0]
        XCTAssertEqual(first.offset, 0)
        XCTAssertEqual(first.length, UInt32(requested))
        try transport.respond(to: first, payload: Array(repeating: 0x5a, count: 8), credits: 1)

        try await waitForReadCount(transport, 2)
        let second = transport.readRequests[1]
        XCTAssertEqual(second.offset, 8)
        XCTAssertEqual(second.length, UInt32(requested - 8))
        try transport.respond(to: second, status: SMB2Status.endOfFile, credits: 1)

        do {
            _ = try await smbIssue102AwaitWithTimeout("short readAll EOF result") { try await operation.value }
            XCTFail("EOF after a partial READ must preserve the short-read error")
        } catch let SMBCodecError.invalidValue(message) {
            XCTAssertEqual(message, "short SMB read: expected \(requested) bytes, got 8")
        }
        XCTAssertEqual(transport.readRequests.map(\.offset), [0, 8])
        XCTAssertEqual(progress.snapshots.last?.bytesTransferred, 8)
        XCTAssertEqual(progress.snapshots.last?.totalBytes, UInt64(requested))
        let pendingAfterShortRead = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterShortRead, 0)
    }

    func testClientSessionReadShortResponseDrainsBeforeRebasing() async throws {
        let testChunkSize = chunkSize
        let totalSize = testChunkSize * 4
        let partialSize = testChunkSize / 2
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 81)
        let client = SMBClientSession(session: session, treeId: 1)
        defer { transport.failConnection() }

        let operation = Task {
            try await client.read(path: "short-rebase.bin", knownSize: UInt64(totalSize))
        }
        try await waitForCommand(transport, SMB2Commands.create, label: "short readAll CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        let firstEpoch = transport.readRequests
        try transport.respond(
            to: firstEpoch[0],
            payload: Array(repeating: 0x10, count: partialSize),
            credits: 16
        )
        try await smbIssue102AwaitWithTimeout("short readAll early final dispatch") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 2)
        }
        let pendingDuringShortDrain = await session.pendingCountForTesting()
        XCTAssertEqual(pendingDuringShortDrain, 3)

        for request in firstEpoch.dropFirst().reversed() {
            let marker = UInt8((request.offset / UInt64(testChunkSize)) + 0x20)
            try transport.respond(
                to: request,
                payload: Array(repeating: marker, count: testChunkSize),
                credits: 16
            )
        }
        try await waitForReadCount(transport, 8)
        let rebased = Array(transport.readRequests.dropFirst(4))
        XCTAssertEqual(
            rebased.map(\.offset),
            [
                UInt64(partialSize),
                UInt64(testChunkSize + partialSize),
                UInt64(testChunkSize * 2 + partialSize),
                UInt64(testChunkSize * 3 + partialSize)
            ]
        )
        XCTAssertEqual(rebased.map(\.length), [
            UInt32(testChunkSize),
            UInt32(testChunkSize),
            UInt32(testChunkSize),
            UInt32(testChunkSize - partialSize)
        ])
        for (index, request) in rebased.enumerated().reversed() {
            try transport.respond(
                to: request,
                payload: Array(repeating: UInt8(0x50 + index), count: Int(request.length)),
                credits: 16
            )
        }

        let data = try await smbIssue102AwaitWithTimeout("short readAll rebase completion") {
            try await operation.value
        }
        let expected: [UInt8] = Array(repeating: 0x10, count: partialSize)
            + Array(repeating: 0x50, count: testChunkSize)
            + Array(repeating: 0x51, count: testChunkSize)
            + Array(repeating: 0x52, count: testChunkSize)
            + Array(repeating: 0x53, count: testChunkSize - partialSize)
        XCTAssertEqual(data, expected)
        let pendingAfterRebase = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterRebase, 0)
    }

    func testClientSessionReadOfAForgedHugeSizeFailsAsShortReadInsteadOfTrapping() async throws {
        for forgedSize in [UInt64.max, UInt64(1) << 63, UInt64(1) << 40] {
            let transport = SMBReadPipelineScriptTransport()
            let session = makeSession(transport: transport, credits: 1)
            let client = SMBClientSession(session: session, treeId: 1)
            defer { transport.failConnection() }

            let operation = Task { try await client.read(path: "forged.bin") }
            try await waitForCommand(transport, SMB2Commands.create, label: "forged-size readAll CREATE")
            try transport.completeCreate(fileSize: forgedSize)
            try await waitForReadCount(transport, 1)
            try transport.respond(to: transport.readRequests[0], status: SMB2Status.endOfFile, credits: 1)

            do {
                _ = try await smbIssue102AwaitWithTimeout("forged-size readAll result") { try await operation.value }
                XCTFail("a size the server never backs with data must end as a short read")
            } catch let SMBCodecError.invalidValue(message) {
                XCTAssertEqual(message, "short SMB read: expected \(forgedSize) bytes, got 0")
            }
        }
    }

    func testReadAccumulatorReservesTheExpectedLengthUpToTheLimit() {
        let limit = SMBReadAccumulator.reservationLimit
        XCTAssertEqual(limit, 256 * 1024 * 1024, "raise only after checking iOS without extended virtual addressing reserves it")
        XCTAssertLessThanOrEqual(SMBReadAccumulator(expectedLength: UInt64.max).capacity, limit + 64 * 1024)
        XCTAssertLessThanOrEqual(SMBReadAccumulator(expectedLength: UInt64(limit) * 4).capacity, limit + 64 * 1024)

        let expected = 3 * 1024 * 1024 + 17
        let accumulator = SMBReadAccumulator(expectedLength: UInt64(expected))
        let reserved = accumulator.capacity
        XCTAssertGreaterThanOrEqual(reserved, expected)
        let chunk = [UInt8](repeating: 0xA5, count: 64 * 1024)
        var appended = 0
        while appended < expected {
            let count = min(chunk.count, expected - appended)
            accumulator.append(Array(chunk[0..<count]))
            appended += count
        }
        XCTAssertEqual(accumulator.bytes.count, expected)
        XCTAssertEqual(accumulator.capacity, reserved, "reading exactly the expected length must not regrow the buffer")
    }

    func testClientSessionReadEOFAndEmptySuccessKeepShortReadError() async throws {
        let requested = 64 * 1024
        for status in [SMB2Status.endOfFile, SMB2Status.success] {
            let transport = SMBReadPipelineScriptTransport()
            let session = makeSession(transport: transport, credits: 1)
            let client = SMBClientSession(session: session, treeId: 1)
            defer { transport.failConnection() }

            let operation = Task {
                try await client.read(path: "empty.bin", knownSize: UInt64(requested))
            }
            try await waitForCommand(transport, SMB2Commands.create, label: "EOF readAll CREATE")
            try transport.completeCreate()
            try await waitForReadCount(transport, 1)
            try transport.respond(to: transport.readRequests[0], status: status, credits: 1)

            do {
                _ = try await smbIssue102AwaitWithTimeout("readAll EOF short-read result") { try await operation.value }
                XCTFail("EOF and empty success must preserve the short-read error")
            } catch let SMBCodecError.invalidValue(message) {
                XCTAssertEqual(message, "short SMB read: expected \(requested) bytes, got 0")
            }
            XCTAssertEqual(transport.readRequests.count, 1)
            let pendingAfterEOF = await session.pendingCountForTesting()
            XCTAssertEqual(pendingAfterEOF, 0)
        }
    }

    func testClientSessionReadErrorDrainsCommittedReads() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 81)
        let client = SMBClientSession(session: session, treeId: 1)
        defer { transport.failConnection() }

        let operation = Task {
            try await client.read(path: "denied.bin", knownSize: UInt64(testChunkSize * 4))
        }
        try await waitForCommand(transport, SMB2Commands.create, label: "readAll access-denied CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        let committed = transport.readRequests

        try transport.respond(to: committed[0], status: SMB2Status.accessDenied, credits: 16)
        try await smbIssue102AwaitWithTimeout("readAll access-denied final dispatch") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 2)
        }
        let pendingDuringErrorDrain = await session.pendingCountForTesting()
        XCTAssertEqual(pendingDuringErrorDrain, 3)
        for request in committed.dropFirst().reversed() {
            try transport.respond(
                to: request,
                payload: Array(repeating: 0x33, count: testChunkSize),
                credits: 16
            )
        }
        do {
            _ = try await smbIssue102AwaitWithTimeout("readAll access-denied drain") { try await operation.value }
            XCTFail("access-denied READ unexpectedly succeeded")
        } catch SMBError.accessDenied(status: SMB2Status.accessDenied, operation: "READ") {
            // The READ error remains the public result after committed requests drain.
        }

        XCTAssertEqual(transport.readRequests.count, 4)
        XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.cancel))
        let pendingAfterError = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterError, 0)
    }

    func testClientSessionReadCancellationDrainsCommittedReads() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 81)
        let client = SMBClientSession(session: session, treeId: 1)
        defer { transport.failConnection() }

        let operation = Task {
            try await client.read(path: "cancel.bin", knownSize: UInt64(testChunkSize * 8))
        }
        try await waitForCommand(transport, SMB2Commands.create, label: "readAll cancellation CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        let committed = transport.readRequests
        let pendingBeforeCancel = await session.pendingCountForTesting()
        XCTAssertEqual(pendingBeforeCancel, 4)

        operation.cancel()
        for request in committed.reversed() {
            try transport.respond(
                to: request,
                payload: Array(repeating: 0x5a, count: testChunkSize),
                credits: 16
            )
        }
        do {
            _ = try await smbIssue102AwaitWithTimeout("readAll cancellation drain") { try await operation.value }
            XCTFail("cancelled readAll unexpectedly succeeded")
        } catch is CancellationError {
            // The operation reports cancellation after all committed READs drain.
        }

        XCTAssertEqual(transport.readRequests.count, 4)
        XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.cancel))
        let pendingAfterCancel = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterCancel, 0)
    }

    func testClientSessionReadWithOneCreditSendsOneReadAtATime() async throws {
        let chunkLength = 65_536
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 1)
        let client = SMBClientSession(session: session, treeId: 1)
        defer { transport.failConnection() }

        let operation = Task {
            try await client.read(path: "credit-one.bin", knownSize: UInt64(chunkLength * 2))
        }
        try await waitForCommand(transport, SMB2Commands.create, label: "one-credit readAll CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 1)
        let first = transport.readRequests[0]
        XCTAssertEqual(first.offset, 0)
        XCTAssertEqual(first.length, UInt32(chunkLength))
        XCTAssertEqual(first.header.messageId, 1)
        let pendingWithOneCredit = await session.pendingCountForTesting()
        XCTAssertEqual(pendingWithOneCredit, 1)
        try transport.respond(to: first, payload: Array(repeating: 0x11, count: chunkLength), credits: 1)

        try await waitForReadCount(transport, 2)
        let second = transport.readRequests[1]
        XCTAssertEqual(second.offset, UInt64(chunkLength))
        XCTAssertEqual(second.length, UInt32(chunkLength))
        XCTAssertEqual(second.header.messageId, 2)
        try transport.respond(to: second, payload: Array(repeating: 0x22, count: chunkLength), credits: 1)

        let data = try await smbIssue102AwaitWithTimeout("one-credit readAll completion") {
            try await operation.value
        }
        XCTAssertEqual(data, Array(repeating: 0x11, count: chunkLength) + Array(repeating: 0x22, count: chunkLength))
        XCTAssertEqual(transport.readRequests.count, 2)
        let pendingAfterRead = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterRead, 0)
    }

    func testShortReadDrainsThenRebasesAndOutranksLaterStatusError() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 81)
        let client = SMBClientSession(session: session, treeId: 1)
        let collector = SMBReadPipelineChunkCollector()
        defer { transport.failConnection() }

        let operation = Task {
            try await client.withReadStream(path: "file.bin", knownSize: UInt64(testChunkSize * 4)) { data in
                _ = collector.append(data)
            }
        }
        try await waitForCommand(transport, SMB2Commands.create, label: "short READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        let firstEpoch = transport.readRequests

        try transport.respond(to: firstEpoch[2], status: SMB2Status.accessDenied, credits: 16)
        try transport.respond(
            to: firstEpoch[1],
            payload: Array(repeating: 0x20, count: chunkSize / 2),
            credits: 16
        )
        try transport.respond(to: firstEpoch[0], payload: Array(repeating: 0x10, count: chunkSize), credits: 16)
        try transport.respond(to: firstEpoch[3], payload: Array(repeating: 0x30, count: chunkSize), credits: 16)
        try await waitForReadCount(transport, 7)

        let rebased = Array(transport.readRequests.dropFirst(4))
        XCTAssertEqual(rebased.map(\.offset), [UInt64(chunkSize + chunkSize / 2), UInt64(chunkSize * 2 + chunkSize / 2), UInt64(chunkSize * 3 + chunkSize / 2)])
        XCTAssertEqual(rebased.map(\.length), [UInt32(chunkSize), UInt32(chunkSize), UInt32(chunkSize / 2)])
        for (index, request) in rebased.enumerated().reversed() {
            try transport.respond(to: request, payload: Array(repeating: UInt8(0x40 + index), count: Int(request.length)), credits: 16)
        }
        try await smbIssue102AwaitWithTimeout("short READ rebase completion") {
            try await operation.value
        }

        XCTAssertEqual(collector.chunks, [
            Array(repeating: UInt8(0x10), count: chunkSize),
            Array(repeating: UInt8(0x20), count: chunkSize / 2),
            Array(repeating: UInt8(0x40), count: chunkSize),
            Array(repeating: UInt8(0x41), count: chunkSize),
            Array(repeating: UInt8(0x42), count: chunkSize / 2)
        ])
        let pendingAfterRebase = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterRebase, 0)
        XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.cancel))
        await session.closeTransportAndWait(cause: "read_short_rebase_test_complete")
    }

    func testShortReadDiscardsBoundaryOverflowBeforeGrantAckAndWakesOnAck() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 81)
        let client = SMBClientSession(session: session, treeId: 1)
        let collector = SMBReadPipelineChunkCollector()
        let callbackReturned = SMBContinuationCountBarrier()
        let grantEntered = SMBContinuationCountBarrier()
        let releaseGrant = SMBAsyncCallbackSuspensionGate()
        let ownershipSnapshots = SMBReadTransferOwnershipSnapshotRecorder()
        defer {
            releaseGrant.release()
            transport.failConnection()
        }
        await session.setTransferRequestOwnershipHookForTesting { snapshot in
            ownershipSnapshots.append(snapshot)
        }

        let operation = Task {
            try await client.withReadStream(path: "short-owner-join.bin", knownSize: UInt64(testChunkSize * 2)) { data in
                _ = collector.append(data)
                callbackReturned.signal()
            }
        }
        try await waitForCommand(transport, SMB2Commands.create, label: "short owner-join READ CREATE")
        try transport.completeCreate(credits: 81)
        try await waitForReadCount(transport, 2)
        let firstEpoch = transport.readRequests
        XCTAssertEqual(firstEpoch.map(\.offset), [0, UInt64(testChunkSize)])

        let dispatchCountBeforeShortFinal = await session.receivedPacketDispatchCountForTesting()
        try transport.respond(
            to: firstEpoch[0],
            payload: Array(repeating: 0x31, count: testChunkSize / 2),
            credits: 16
        )
        await session.waitForReceivedPacketDispatchCountForTesting(atLeast: dispatchCountBeforeShortFinal + 1)
        try await smbIssue102AwaitWithTimeout("short prefix delivery completes before overflow final") {
            try await callbackReturned.waitForCount(1)
        }

        await session.setCreditGrantAfterAwaitHookForTesting {
            grantEntered.signal()
            await releaseGrant.suspend()
        }
        try transport.respond(
            to: firstEpoch[1],
            payload: Array(repeating: 0x42, count: testChunkSize),
            credits: 0
        )
        try await smbIssue102AwaitWithTimeout("grant-zero overflow final reaches its acknowledgement gate") {
            try await grantEntered.waitForCount(1)
        }
        let overflowDiscarded = try await smbIssue102AwaitWithTimeout("overflow slot is discarded before its grant ack") {
            try await ownershipSnapshots.waitForSnapshot {
                $0.command == SMB2Commands.read
                    && $0.offset == UInt64(testChunkSize)
                    && $0.deliveryDiscarded
                    && $0.slotReleased
                    && $0.outstandingCreditGrantAcknowledgements == 1
            }
        }
        XCTAssertGreaterThan(overflowDiscarded.epochOutstandingOwnerCount, 0)
        XCTAssertEqual(transport.readRequests.count, 2, "epoch cannot rebase while the canonical overflow record awaits its grant ack")
        XCTAssertEqual(collector.chunks, [Array(repeating: 0x31, count: testChunkSize / 2)])

        releaseGrant.release()
        try await waitForReadCount(transport, 4)
        let rebased = Array(transport.readRequests.dropFirst(2))
        XCTAssertEqual(rebased.map(\.offset), [UInt64(testChunkSize / 2), UInt64(testChunkSize + testChunkSize / 2)])
        XCTAssertEqual(rebased.map(\.length), [UInt32(testChunkSize), UInt32(testChunkSize / 2)])
        for request in rebased {
            try transport.respond(
                to: request,
                payload: Array(repeating: 0x53, count: Int(request.length)),
                credits: 16
            )
        }
        try await smbIssue102AwaitWithTimeout("last grant ack alone wakes the short READ rebase") {
            try await operation.value
        }
        XCTAssertEqual(collector.chunks, [
            Array(repeating: 0x31, count: testChunkSize / 2),
            Array(repeating: 0x53, count: testChunkSize),
            Array(repeating: 0x53, count: testChunkSize / 2)
        ])
        let activeRecordsAfterRebase = await session.activePostAuthRequestRecordCountForTesting()
        let pendingAfterRebase = await session.pendingCountForTesting()
        XCTAssertEqual(activeRecordsAfterRebase, 0)
        XCTAssertEqual(pendingAfterRebase, 0)
        await session.setCreditGrantAfterAwaitHookForTesting(nil)
        await session.setTransferRequestOwnershipHookForTesting(nil)
        await session.closeTransportAndWait(cause: "read_short_owner_ack_test_complete")
    }

    func testEOFAndEmptySuccessFailWithoutRebase() async throws {
        for status in [SMB2Status.endOfFile, SMB2Status.success] {
            let testChunkSize = chunkSize
            let transport = SMBReadPipelineScriptTransport()
            let session = makeSession(transport: transport, credits: 32)
            let client = SMBClientSession(session: session, treeId: 1)
            defer { transport.failConnection() }
            let operation = Task {
                try await client.withReadStream(path: "file.bin", knownSize: UInt64(testChunkSize)) { _ in }
            }
            try await waitForCommand(transport, SMB2Commands.create, label: "EOF READ CREATE")
            try transport.completeCreate()
            try await waitForReadCount(transport, 1)
            try transport.respond(to: transport.readRequests[0], status: status, credits: 1)
            do {
                try await smbIssue102AwaitWithTimeout("EOF or empty READ failure") {
                    try await operation.value
                }
                XCTFail("EOF and empty success must fail the requested stream")
            } catch let error as SMBCodecError {
                guard case .invalidValue(let message) = error else {
                    return XCTFail("unexpected codec error: \(error)")
                }
                XCTAssertTrue(message.contains("short SMB read"), message)
            }
            XCTAssertEqual(transport.readRequests.count, 1)
            let pendingAfterEOF = await session.pendingCountForTesting()
            XCTAssertEqual(pendingAfterEOF, 0)
            XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.cancel))
            await session.closeTransportAndWait(cause: "read_eof_test_complete")
        }
    }

    func testAccessDeniedReadUsesErrorResponseBody() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 16)
        let client = SMBClientSession(session: session, treeId: 1)
        defer { transport.failConnection() }
        let operation = Task {
            try await client.withReadStream(path: "denied.bin", knownSize: UInt64(testChunkSize)) { _ in }
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "access-denied READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 1)
        try transport.respond(to: transport.readRequests[0], status: SMB2Status.accessDenied)
        XCTAssertEqual(transport.errorResponseBodies, [[9, 0, 0, 0, 0, 0, 0, 0]])
        do {
            try await smbIssue102AwaitWithTimeout("access-denied READ response") { try await operation.value }
            XCTFail("access-denied READ unexpectedly succeeded")
        } catch SMBError.accessDenied(status: SMB2Status.accessDenied, operation: "READ") {
            // The fake returned an SMB ERROR response structure, not a successful READ body.
        }

        XCTAssertEqual(transport.readRequests.count, 1)
        XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.cancel))
        let pendingAfterAccessDenied = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterAccessDenied, 0)
    }

    func testReadLengthPrecheckSuccessAlwaysDecodesRetirementPayload() throws {
        let packetLengths = [72, 73, 79, 80, 81, 127, 255, 256, 320]
        let dataOffsets: [UInt8] = [0, 1, 63, 64, 71, 72, 79, 80, 81, 127, 255]
        let dataLengths: [UInt32] = [0, 1, 7, 8, 9, 16, 64, 127, 255, 256, .max]

        for packetLength in packetLengths {
            for dataOffset in dataOffsets {
                for dataLength in dataLengths {
                    var response = try SMB2Header(command: SMB2Commands.read, messageId: 1).encode()
                    response.append(contentsOf: Array(repeating: 0, count: packetLength - response.count))
                    writeUInt16LE(17, to: &response, at: SMB2Header.encodedSize)
                    response[SMB2Header.encodedSize + 2] = dataOffset
                    writeUInt32LE(dataLength, to: &response, at: SMB2Header.encodedSize + 4)
                    guard let checkedLength = try? SMB2Read.responsePayloadLength(response) else { continue }

                    let decodedPayload = try SMB2Read.decodeResponse(response)
                    XCTAssertEqual(decodedPayload.count, checkedLength)
                }
            }
        }
    }

    func testCallerCancellationDrainsCommittedReadsWithoutCancelPackets() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 81)
        let client = SMBClientSession(session: session, treeId: 1)
        let operation = Task {
            try await client.withReadStream(path: "file.bin", knownSize: UInt64(testChunkSize * 8)) { _ in }
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "cancel READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        let committed = transport.readRequests
        operation.cancel()
        for request in committed {
            try transport.respond(to: request, payload: Array(repeating: 0x5a, count: testChunkSize))
        }
        do {
            try await smbIssue102AwaitWithTimeout("cancelled READ transfer drain") {
                try await operation.value
            }
            XCTFail("cancelled stream unexpectedly succeeded")
        } catch is CancellationError {
            // The caller cancellation wins after all committed requests receive finals.
        }

        XCTAssertEqual(transport.readRequests.count, 4, "cancellation stops later commits")
        XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.cancel))
        let pendingAfterCancel = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterCancel, 0)
        await session.closeTransportAndWait(cause: "read_pipeline_cancel_test_complete")
    }

    func testCallbackThrowDrainsOtherCommittedReadsAndPreservesCallbackError() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let cleanupSleeper = ManualSMBSleeper()
        let session = makeSession(
            transport: transport,
            credits: 256,
            cleanupTimeout: .seconds(5),
            cleanupTimeoutSleeper: { try await cleanupSleeper.sleep(for: $0) }
        )
        let client = SMBClientSession(session: session, treeId: 1)
        let callbackEntered = SMBContinuationCountBarrier()
        let callbackGate = SMBContinuationAsyncGate()
        let callbackGateClock = ManualSMBSleeper()
        defer {
            callbackGate.release()
            transport.failConnection()
        }

        let operation = Task {
            try await client.withReadStream(path: "file.bin", knownSize: UInt64(testChunkSize * 8)) { _ in
                callbackEntered.signal()
                try await callbackGate.suspend(
                    timeout: .seconds(30),
                    sleeper: { try await callbackGateClock.sleep(for: $0) }
                )
                throw SMBReadPipelineCallbackFailure.injected
            }
        }
        try await waitForCommand(transport, SMB2Commands.create, label: "callback-error READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        let committed = transport.readRequests
        try transport.respond(to: committed[0], payload: Array(repeating: 0x10, count: testChunkSize))
        try await smbIssue102AwaitWithTimeout("throwing onChunk entered") {
            try await callbackEntered.waitForCount(1)
        }
        let pendingBeforeCallbackThrow = await session.pendingCountForTesting()
        guard pendingBeforeCallbackThrow == 3 else {
            return XCTFail("three other READ responses must still be outstanding before the callback throws")
        }
        callbackGate.release()
        try await waitForSleeperCall(cleanupSleeper, count: 1, label: "callback throw starts bounded READ drain")
        XCTAssertEqual(cleanupSleeper.requestedDurations.count, 1)
        XCTAssertGreaterThan(cleanupSleeper.requestedDurations[0], .seconds(4))
        XCTAssertLessThanOrEqual(cleanupSleeper.requestedDurations[0], .seconds(5))
        let pendingDuringCallbackDrain = await session.pendingCountForTesting()
        XCTAssertEqual(pendingDuringCallbackDrain, 3, "three READ finals are still outstanding when onChunk throws")
        for request in committed.dropFirst() {
            try transport.respond(to: request, payload: Array(repeating: 0x20, count: testChunkSize))
        }
        do {
            try await smbIssue102AwaitWithTimeout("callback failure after READ drain") {
                try await operation.value
            }
            XCTFail("callback error was not propagated")
        } catch SMBReadPipelineCallbackFailure.injected {
            // The callback error is selected after all requests already on the wire drain.
        }

        XCTAssertEqual(transport.readRequests.count, 4)
        XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.cancel))
        let pendingAfterCallbackError = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterCallbackError, 0)
        XCTAssertEqual(transport.closeCount, 0, "callback errors preserve the usable session")

        let nextOperation = Task {
            try await client.withReadStream(path: "still-usable.bin", knownSize: UInt64(testChunkSize)) { _ in }
        }
        try await waitForCommand(transport, SMB2Commands.create, label: "post-callback-error CREATE", occurrence: 2)
        try transport.completeCreate()
        try await waitForReadCount(transport, 5)
        try transport.respond(to: transport.readRequests[4], payload: Array(repeating: 0x5a, count: testChunkSize))
        try await smbIssue102AwaitWithTimeout("session remains usable after callback error") {
            try await nextOperation.value
        }
        XCTAssertEqual(transport.closeCount, 0)
    }

    /// A loss of the connection while the READs drain after `onChunk` threw is still a loss: the window prefers the
    /// session's failure to the callback's error, and that failure is reported as `connectionLost`, not returned raw as if
    /// the caller had thrown it (issue 265).
    func testConnectionLossWhileDrainingAfterCallbackThrowIsReportedAsConnectionLost() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let cleanupSleeper = ManualSMBSleeper()
        let session = makeSession(
            transport: transport,
            credits: 256,
            cleanupTimeout: .seconds(5),
            cleanupTimeoutSleeper: { try await cleanupSleeper.sleep(for: $0) }
        )
        let client = SMBClientSession(session: session, treeId: 1)
        let callbackEntered = SMBContinuationCountBarrier()
        let callbackGate = SMBContinuationAsyncGate()
        let callbackGateClock = ManualSMBSleeper()
        defer {
            callbackGate.release()
            transport.failConnection()
        }

        let operation = Task {
            try await client.withReadStream(path: "file.bin", knownSize: UInt64(testChunkSize * 8)) { _ in
                callbackEntered.signal()
                try await callbackGate.suspend(
                    timeout: .seconds(30),
                    sleeper: { try await callbackGateClock.sleep(for: $0) }
                )
                throw SMBReadPipelineCallbackFailure.injected
            }
        }
        try await waitForCommand(transport, SMB2Commands.create, label: "drain-loss READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        try transport.respond(to: transport.readRequests[0], payload: Array(repeating: 0x10, count: testChunkSize))
        try await smbIssue102AwaitWithTimeout("throwing onChunk entered") {
            try await callbackEntered.waitForCount(1)
        }
        callbackGate.release()
        try await waitForSleeperCall(cleanupSleeper, count: 1, label: "callback throw starts bounded READ drain")
        transport.failConnection()

        do {
            try await smbIssue102AwaitWithTimeout("READ fails after the drain lost its connection") {
                try await operation.value
            }
            XCTFail("the read completed")
        } catch SMBError.connectionLost(let operation) {
            XCTAssertEqual(operation, "READ")
        }
    }

    func testConnectionLossWhileTheCallerHoldsAChunkOutranksTheRefusalOfTheNextChunk() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 81)
        let client = SMBClientSession(session: session, treeId: 1)
        let callbackEntered = SMBContinuationCountBarrier()
        let callbackGate = SMBContinuationAsyncGate()
        let callbackGateClock = ManualSMBSleeper()
        defer {
            callbackGate.release()
            transport.failConnection()
        }

        let operation = Task {
            try await client.withReadStream(path: "file.bin", knownSize: UInt64(testChunkSize * 2)) { _ in
                callbackEntered.signal()
                try await callbackGate.suspend(
                    timeout: .seconds(30),
                    sleeper: { try await callbackGateClock.sleep(for: $0) }
                )
            }
        }
        try await waitForCommand(transport, SMB2Commands.create, label: "held-chunk READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 2)
        try transport.respond(to: transport.readRequests[0], payload: Array(repeating: 0x10, count: testChunkSize))
        try await smbIssue102AwaitWithTimeout("the caller holds the first chunk") {
            try await callbackEntered.waitForCount(1)
        }
        try transport.respond(to: transport.readRequests[1], status: SMB2Status.accessDenied)
        try await smbIssue102AwaitWithTimeout("the refused chunk stops the READ") {
            await session.waitForReadTransfersStoppedForTesting()
        }
        await session.closeTransportAndWait(cause: "held_chunk_connection_loss")
        callbackGate.release()

        do {
            try await smbIssue102AwaitWithTimeout("READ fails after the caller returns the chunk") {
                try await operation.value
            }
            XCTFail("the read completed")
        } catch SMBError.connectionLost(let operation) {
            XCTAssertEqual(operation, "READ")
        }
    }

    func testOperationDeadlineDrainsCommittedReadsWithoutCancelPackets() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let virtualTime = SMBReadPipelineVirtualClock()
        let sessionTime = SMBSessionMonotonicTime(
            now: { virtualTime.now() },
            sleep: { _ in }
        )
        let session = makeSession(transport: transport, credits: 81, sessionTime: sessionTime)
        let client = SMBClientSession(session: session, treeId: 1)
        let deadline = virtualTime.now().advanced(by: .seconds(5))
        let operation = Task {
            try await SMBOperationDeadline.$operationContext.withValue(
                SMBOperationContext(now: { virtualTime.now() }, deadline: deadline),
                operation: {
                    try await client.withReadStream(
                        path: "file.bin",
                        knownSize: UInt64(testChunkSize * 8),
                        operationTimeout: nil
                    ) { _ in }
                }
            )
        }
        try await waitForCommand(transport, SMB2Commands.create, label: "deadline READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        let committed = transport.readRequests
        virtualTime.advance(by: .seconds(6))
        for request in committed {
            try transport.respond(to: request, payload: Array(repeating: 0x6b, count: testChunkSize))
        }
        do {
            try await smbIssue102AwaitWithTimeout("deadline READ transfer drain") {
                try await operation.value
            }
            XCTFail("expired READ operation unexpectedly succeeded")
        } catch SMBTransportError.timedOut {
            // Operation deadline wins after all committed READs finish.
        }

        XCTAssertEqual(transport.readRequests.count, 4)
        XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.cancel))
        let pendingAfterDeadline = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterDeadline, 0)
        await session.closeTransportAndWait(cause: "read_pipeline_deadline_test_complete")
    }

    func testOperationDeadlineClosesWithUnansweredCommittedRead() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let virtualTime = SMBReadPipelineVirtualClock()
        let cleanupSleeper = ManualSMBSleeper()
        let sessionTime = SMBSessionMonotonicTime(
            now: { virtualTime.now() },
            sleep: { _ in }
        )
        let session = makeSession(
            transport: transport,
            credits: 81,
            sessionTime: sessionTime,
            cleanupTimeoutSleeper: { try await cleanupSleeper.sleep(for: $0) }
        )
        let client = SMBClientSession(session: session, treeId: 1)
        let deadline = virtualTime.now().advanced(by: .seconds(5))
        let operationJoined = SMBContinuationCountBarrier()
        let operation = Task {
            defer { operationJoined.signal() }
            try await SMBOperationDeadline.$operationContext.withValue(
                SMBOperationContext(now: { virtualTime.now() }, deadline: deadline),
                operation: {
                    try await client.withReadStream(
                        path: "file.bin",
                        knownSize: UInt64(testChunkSize * 8),
                        operationTimeout: nil
                    ) { _ in }
                }
            )
        }
        defer {
            cleanupSleeper.fireNext()
            transport.failConnection()
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "absolute-deadline READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        try await smbIssue102AwaitWithTimeout("deadline READ send owners join") {
            await session.waitForActiveSendTasksForTesting()
        }
        let committed = transport.readRequests

        virtualTime.advance(by: .seconds(5))
        operation.cancel()
        try await waitForSleeperCall(cleanupSleeper, count: 1, label: "drain at operation deadline")
        XCTAssertFalse(cleanupSleeper.requestedDurations.isEmpty)
        XCTAssertTrue(cleanupSleeper.requestedDurations.allSatisfy { $0 == .zero })
        cleanupSleeper.fireNext()
        try await waitForTransportClose(transport, count: 1, label: "unanswered READ closes at operation deadline")
        XCTAssertTrue(cleanupSleeper.requestedDurations.allSatisfy { $0 == .zero })
        try await smbIssue102AwaitWithTimeout("absolute operation deadline terminal join") {
            try await operationJoined.waitForCount(1)
        }
        if case .failure(let error) = await operation.result {
            guard let transportError = error as? SMBTransportError,
                  transportError == .timedOut || transportError == .connectionClosed else {
                return XCTFail("unexpected absolute-deadline result: \(error)")
            }
        } else {
            XCTFail("operation deadline unexpectedly succeeded")
        }

        XCTAssertEqual(transport.readRequests, committed)
        let pendingAfterDeadline = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterDeadline, 0)
        await session.closeTransportAndWait(cause: "absolute_deadline_test_complete")
    }

    func testLateDrainBeforeTimerCallbackStillClosesTransport() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let virtualTime = SMBReadPipelineVirtualClock()
        let cleanupSleeper = ManualSMBSleeper()
        let sessionTime = SMBSessionMonotonicTime(
            now: { virtualTime.now() },
            sleep: { _ in }
        )
        let session = makeSession(
            transport: transport,
            credits: 81,
            cleanupTimeout: .seconds(5),
            sessionTime: sessionTime,
            cleanupTimeoutSleeper: { try await cleanupSleeper.sleep(for: $0) }
        )
        let client = SMBClientSession(session: session, treeId: 1)
        let operation = Task {
            try await client.withReadStream(path: "file.bin", knownSize: UInt64(testChunkSize * 8)) { _ in }
        }
        defer {
            cleanupSleeper.fireNext()
            transport.failConnection()
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "late-drain READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        try await smbIssue102AwaitWithTimeout("late-drain READ send owners join") {
            await session.waitForActiveSendTasksForTesting()
        }
        let committed = transport.readRequests
        operation.cancel()
        try await waitForSleeperCall(cleanupSleeper, count: 1, label: "late-drain timer")
        XCTAssertFalse(cleanupSleeper.requestedDurations.isEmpty)
        XCTAssertTrue(cleanupSleeper.requestedDurations.allSatisfy { $0 == .seconds(5) })

        virtualTime.advance(by: .seconds(5))
        for request in committed {
            try transport.respond(to: request, payload: patternedPayload(seed: Int(request.offset), count: testChunkSize))
        }
        try await smbIssue102AwaitWithTimeout("finals drain exactly at cleanup deadline") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 5)
        }
        do {
            try await smbIssue102AwaitWithTimeout("late-drain terminal join") { try await operation.value }
            XCTFail("caller cancellation unexpectedly succeeded after the drain deadline")
        } catch is CancellationError {
            // Caller cancellation remains the selected transfer result after forced teardown.
        }

        XCTAssertEqual(transport.closeCount, 1, "a drain recorded at deadline equality must close the wire")
        let pendingAfterLateDrain = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterLateDrain, 0)
    }

    func testReservationGrantedAfterOperationDeadlineIsRefunded() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let virtualTime = SMBReadPipelineVirtualClock()
        let sessionTime = SMBSessionMonotonicTime(
            now: { virtualTime.now() },
            sleep: { _ in }
        )
        let session = makeSession(transport: transport, credits: 32, sessionTime: sessionTime)
        let client = SMBClientSession(session: session, treeId: 1)
        defer { transport.failConnection() }
        let grantingRead = Task {
            try await client.withReadStream(path: "granting.bin", knownSize: UInt64(testChunkSize)) { _ in }
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "granting READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 1)

        let deadline = virtualTime.now().advanced(by: .seconds(5))
        let deadlineRead = Task {
            try await SMBOperationDeadline.$operationContext.withValue(
                SMBOperationContext(now: { virtualTime.now() }, deadline: deadline),
                operation: {
                    try await client.withReadStream(
                        path: "deadline.bin",
                        knownSize: UInt64(testChunkSize + 1),
                        operationTimeout: nil
                    ) { _ in }
                }
            )
        }
        try await waitForCommand(transport, SMB2Commands.create, label: "deadline READ CREATE", occurrence: 2)
        try transport.completeCreate()
        try await waitForReadCount(transport, 2)
        let requests = transport.readRequests
        XCTAssertEqual(requests.map(\.length), [UInt32(testChunkSize), UInt32(testChunkSize)])
        try transport.respond(
            to: requests[1],
            payload: patternedPayload(seed: 0x71, count: Int(requests[1].length)),
            credits: 0
        )
        try await waitForCreditWaiter(session, count: 1)

        virtualTime.advance(by: .seconds(6))
        try transport.respond(
            to: requests[0],
            payload: patternedPayload(seed: 0x32, count: Int(requests[0].length)),
            credits: 3
        )
        try await smbIssue102AwaitWithTimeout("granting READ completion") { try await grantingRead.value }
        do {
            try await smbIssue102AwaitWithTimeout("expired reservation retirement") { try await deadlineRead.value }
            XCTFail("READ reservation after operation deadline unexpectedly succeeded")
        } catch SMBTransportError.timedOut {
            // The acquired credit is returned after the owner observes the expired deadline.
        } catch SMBError.connectionLost(operation: "READ") {
            // The public stream maps an expired timed-out READ to its established connection-loss error.
        } catch {
            throw error
        }

        XCTAssertEqual(transport.readRequests.count, 2, "the expired transfer does not commit another READ")
        // The stream's error can reach the caller while its CLOSE is still on the wire holding one credit,
        // so wait for the CLOSE responses before reading the balance (a missing refund times out here).
        try await smbIssue102AwaitWithTimeout("CLOSE responses and the expired reservation refund") {
            while true {
                let balance = await session.creditBalanceForTesting()
                let pending = await session.pendingCountForTesting()
                if balance >= 3, pending == 0 { return }
                await Task.yield()
            }
        }
        let finalCreditBalance = await session.creditBalanceForTesting()
        XCTAssertEqual(finalCreditBalance, 3, "the unused acquired credit is refunded after both CLOSE requests")
        let pendingAfterReservation = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterReservation, 0)
        await session.closeTransportAndWait(cause: "read_pipeline_reservation_refund_test_complete")
    }

    func testCreditWaitReturnsAfterIndependentClientClose() async throws {
        let transport = SMBReadPipelineScriptTransport()
        let cleanupSleeper = ManualSMBSleeper()
        let virtualTime = SMBReadPipelineVirtualClock(backingSleeper: cleanupSleeper)
        let sessionTime = SMBSessionMonotonicTime(
            now: { virtualTime.now() },
            sleep: { try await cleanupSleeper.sleep(for: $0) }
        )
        let session = makeSession(
            transport: transport,
            credits: 1,
            cleanupTimeout: .seconds(5),
            sessionTime: sessionTime,
            cleanupTimeoutSleeper: { try await cleanupSleeper.sleep(for: $0) }
        )
        let client = SMBClientSession(session: session, treeId: 1)
        defer { transport.failConnection() }
        let operationDeadline = virtualTime.now().advanced(by: .seconds(60))
        let operation = Task {
            try await SMBOperationDeadline.$operationContext.withValue(
                SMBOperationContext(now: { virtualTime.now() }, deadline: operationDeadline),
                operation: {
                    try await client.withReadStream(
                        path: "credit-close.bin",
                        knownSize: 65_536,
                        operationTimeout: nil
                    ) { _ in }
                }
            )
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "credit-close READ CREATE")
        virtualTime.startObservingNow()
        try transport.completeCreate()
        try await waitForReadCount(transport, 1)
        await session.waitForActiveSendTasksForTesting()
        try await smbIssue102AwaitWithTimeout("READ owner parks on its empty credit revision") {
            try await virtualTime.waitForObservedNowCount(3)
        }

        let close = Task { await client.close() }
        try await waitForSleeperCall(cleanupSleeper, count: 1, label: "session close lease-barrier timeout")
        cleanupSleeper.fireNext()
        try await smbIssue102AwaitWithTimeout("client close tears down the session") { await close.value }

        do {
            try await smbIssue102AwaitWithTimeout("READ owner returns after independent close") {
                try await operation.value
            }
            XCTFail("READ unexpectedly succeeded after its session closed")
        } catch SMBError.connectionLost(operation: "READ") {
            // External client close terminalizes the READ transfer and joins its send owner.
        } catch SMBTransportError.connectionClosed {
            // The public stream may preserve the transport close error at this boundary.
        }
    }

    func testFailedPlaintextReadSendDoesNotCommitAnotherRead() async throws {
        try await assertFailedReadSendDoesNotCommitAnotherRead(encrypted: false)
    }

    func testFailedEncryptedReadSendDoesNotCommitAnotherRead() async throws {
        try await assertFailedReadSendDoesNotCommitAnotherRead(encrypted: true)
    }

    private func assertFailedReadSendDoesNotCommitAnotherRead(encrypted: Bool) async throws {
        let transport = SMBReadFailAfterSendTransport(encrypted: encrypted)
        let virtualTime = SMBReadPipelineVirtualClock()
        let sessionTime = SMBSessionMonotonicTime(now: { virtualTime.now() }, sleep: { _ in })
        let requestTrace = SMBReadPipelineRequestTrace()
        let debugLogger = SMBSessionDebugLogger(
            configuration: SMBSessionDebugConfiguration(enabled: true, traceWire: false, traceWireFull: false),
            sink: requestTrace.append
        )
        let session = makeSession(
            transport: transport,
            credits: 2,
            sessionTime: sessionTime,
            debugLogger: debugLogger
        )
        let failingClient = SMBClientSession(session: session, treeId: 1)
        let waitingClient = SMBClientSession(session: session, treeId: 1)
        defer { transport.failConnection() }
        let operationDeadline = virtualTime.now().advanced(by: .seconds(60))
        let failingOperation = Task {
            try await SMBOperationDeadline.$operationContext.withValue(
                SMBOperationContext(now: { virtualTime.now() }, deadline: operationDeadline),
                operation: {
                    try await failingClient.withReadStream(
                        path: encrypted ? "encrypted-send-failure.bin" : "plaintext-send-failure.bin",
                        knownSize: 65_536,
                        operationTimeout: nil
                    ) { _ in }
                }
            )
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "failing READ CREATE")
        let makeWaitingOperation = {
            Task {
                try await SMBOperationDeadline.$operationContext.withValue(
                    SMBOperationContext(now: { virtualTime.now() }, deadline: operationDeadline),
                    operation: {
                        try await waitingClient.withReadStream(
                            path: encrypted ? "encrypted-waiting-read.bin" : "plaintext-waiting-read.bin",
                            knownSize: 65_536,
                            operationTimeout: nil
                        ) { _ in }
                    }
                )
            }
        }
        var waitingOperation: Task<Void, Error>?
        if encrypted {
            waitingOperation = makeWaitingOperation()
            try await waitForCommand(transport, SMB2Commands.create, label: "waiting READ CREATE", occurrence: 2)
        }
        if encrypted {
            await session.installEncryptionStateForTesting(
                encryptionKey: Array(repeating: 0x31, count: 16),
                decryptionKey: Array(repeating: 0x31, count: 16),
                sessionId: 1
            )
        }
        try transport.completeCreate(credits: 1)
        try await transport.waitUntilReadSendIsGated()
        if !encrypted {
            waitingOperation = makeWaitingOperation()
            try await waitForCommand(transport, SMB2Commands.create, label: "waiting READ CREATE", occurrence: 2)
        }
        try transport.completeCreate(credits: 0)
        try await smbIssue102AwaitWithTimeout("second READ owner waits for its first credit") {
            await session.waitForCreditWaiterCountForTesting(atLeast: 1)
        }
        transport.releaseReadSend()

        try await waitForTransportClose(
            transport,
            count: 1,
            label: encrypted ? "encrypted READ send failure closes session" : "plaintext READ send failure closes session"
        )
        try await assertReadFailure(failingOperation, label: "failed READ send terminates its owner")
        try await assertReadFailure(
            try XCTUnwrap(waitingOperation),
            label: "terminal close wakes the other READ owner"
        )

        XCTAssertEqual(transport.readSendCount, 1, "a send failure must not send a later READ (encrypted=\(encrypted))")
        XCTAssertEqual(transport.readRequests.count, encrypted ? 0 : 1)
        XCTAssertEqual(
            requestTrace.readRequestCount,
            1,
            "a failed committed send must not commit another READ before terminal close (encrypted=\(encrypted))"
        )
        let pendingAfterSendFailure = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterSendFailure, 0)
        let wireRecordsAfterSendFailure = await session.wirePendingRecordCountForTesting()
        XCTAssertEqual(wireRecordsAfterSendFailure, 0)
        await session.closeTransportAndWait(cause: "read_pipeline_send_failure_test_complete")
    }

    func testEarlyFinalDoesNotShortenAnotherReadDrainDeadline() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let virtualTime = SMBReadPipelineVirtualClock()
        let cleanupSleeper = ManualSMBSleeper()
        let requestSleeper = ManualSMBSleeper()
        let time = SMBSessionMonotonicTime(now: { virtualTime.now() }, sleep: { _ in })
        let session = makeSession(
            transport: transport,
            credits: 256,
            cleanupTimeout: .seconds(5),
            requestTimeout: .seconds(1),
            sessionTime: time,
            requestTimeoutSleeper: { try await requestSleeper.sleep(for: $0) },
            cleanupTimeoutSleeper: { try await cleanupSleeper.sleep(for: $0) }
        )
        let client = SMBClientSession(session: session, treeId: 1)
        let drainTimersStarted = SMBContinuationCountBarrier()
        await session.setTransferDrainTimerScheduledHookForTesting { drainTimersStarted.signal() }
        let firstSendGate = SMBContinuationAsyncGate()
        let laterSendGate = SMBContinuationAsyncGate()
        let sendGateClock = ManualSMBSleeper()
        transport.installAfterReadSendHook { request in
            switch request.offset {
            case UInt64(testChunkSize):
                do {
                    try await firstSendGate.suspend(
                        timeout: .seconds(60),
                        sleeper: { try await sendGateClock.sleep(for: $0) }
                    )
                } catch {
                    // Teardown releases this synthetic send gate.
                }
            case UInt64(testChunkSize * 2), UInt64(testChunkSize * 3):
                do {
                    try await laterSendGate.suspend(
                        timeout: .seconds(60),
                        sleeper: { try await sendGateClock.sleep(for: $0) }
                    )
                } catch {
                    // Teardown releases these synthetic send gates.
                }
            default:
                break
            }
        }
        defer {
            firstSendGate.release()
            laterSendGate.release()
            transport.failConnection()
        }
        let operation = Task {
            try await client.withReadStream(
                path: "early-final-deadline.bin",
                knownSize: UInt64(testChunkSize * 4)
            ) { _ in }
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "early-final deadline CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        let requests = transport.readRequests
        XCTAssertEqual(requests.map(\.offset), [0, 1, 2, 3].map { UInt64($0 * testChunkSize) })
        try await smbIssue102AwaitWithTimeout("READ at offset one chunk remains in sending phase") {
            try await firstSendGate.waitUntilSuspended(
                timeout: .seconds(60),
                sleeper: { try await Task.sleep(for: $0) }
            )
        }
        try await smbIssue102AwaitWithTimeout("READs at offsets two and three chunks remain in sending phase") {
            try await laterSendGate.waitUntilSuspended(
                timeout: .seconds(60),
                sleeper: { try await Task.sleep(for: $0) }
            )
        }

        try transport.respondTogether([
            (request: requests[0], payload: Array(repeating: 0x10, count: testChunkSize)),
            (request: requests[1], payload: Array(repeating: 0x20, count: testChunkSize / 2))
        ])
        try await smbIssue102AwaitWithTimeout("early R1 final is accepted and stops the READ") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 3)
        }
        try await waitForSleeperCall(cleanupSleeper, count: 1, label: "five-second READ drain starts")

        virtualTime.advance(by: .milliseconds(100))
        firstSendGate.release()
        try await smbIssue102AwaitWithTimeout("CREATE, R0 and R1 are fully sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 3)
        }
        XCTAssertEqual(
            drainTimersStarted.currentCount,
            1,
            "R1 already has a final, so its one-second response timeout must not shorten the five-second drain"
        )

        virtualTime.advance(by: .milliseconds(1_900))
        laterSendGate.release()
        await session.waitForActiveSendTasksForTesting()
        XCTAssertEqual(drainTimersStarted.currentCount, 2, "R2 and R3 have no final, so their response timeout shortens the drain")
        try await waitForSleeperCall(cleanupSleeper, count: 2, label: "one-second READ drain starts")
        XCTAssertEqual(cleanupSleeper.requestedDurations, [.seconds(5), .seconds(1)])
        try transport.respond(to: requests[2], payload: Array(repeating: 0x30, count: testChunkSize))
        try transport.respond(to: requests[3], payload: Array(repeating: 0x40, count: testChunkSize))
        try await smbIssue102AwaitWithTimeout("R2 and R3 finals drain at virtual time two") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 5)
        }

        for expectedCount in 5...7 {
            try await waitForReadCount(transport, expectedCount)
            let request = transport.readRequests[expectedCount - 1]
            try transport.respond(
                to: request,
                payload: Array(repeating: UInt8(0x40 + expectedCount), count: Int(request.length))
            )
        }
        try await smbIssue102AwaitWithTimeout("short READ rebases after all old requests drain") {
            try await operation.value
        }
        XCTAssertEqual(transport.closeCount, 0)
        await session.closeTransportAndWait(cause: "read_pipeline_early_final_deadline_test_complete")
    }

    func testAReadThatStopsAgainAfterARebaseClosesAtItsOwnDrainDeadline() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let clock = ManualSMBSleeper()
        let session = makeSession(
            transport: transport,
            credits: 81,
            cleanupTimeout: .seconds(5),
            sessionTime: clock.sessionTime,
            cleanupTimeoutSleeper: { try await clock.sleep(for: $0) }
        )
        let client = SMBClientSession(session: session, treeId: 1)
        defer { transport.failConnection() }

        let operation = Task {
            try await client.withReadStream(path: "file.bin", knownSize: UInt64(testChunkSize * 2)) { _ in }
        }
        try await waitForCommand(transport, SMB2Commands.create, label: "CREATE of a READ that rebases")
        try transport.completeCreate()
        try await waitForReadCount(transport, 2)
        let firstEpoch = transport.readRequests
        try transport.respond(to: firstEpoch[0], payload: Array(repeating: 0x10, count: testChunkSize / 2))
        try await waitForSleeperCall(clock, count: 1, label: "the short READ starts a drain timer")

        clock.advance(by: .seconds(1))
        try transport.respond(to: firstEpoch[1], payload: Array(repeating: 0x20, count: testChunkSize))
        try await waitForReadCount(transport, 4)

        clock.advance(by: .seconds(1))
        try transport.respond(to: transport.readRequests[2], status: SMB2Status.accessDenied)
        try await waitForSleeperCall(clock, count: 2, label: "the refused READ starts another drain timer")
        XCTAssertEqual(clock.requestedDurations, [.seconds(5), .seconds(5)])
        XCTAssertEqual(transport.closeCount, 0)

        clock.fireNext()
        try await waitForTransportClose(transport, count: 1, label: "the READ without an answer is given up")
        do {
            try await smbIssue102AwaitWithTimeout("the READ returns") { try await operation.value }
            XCTFail("a READ without an answer succeeded")
        } catch SMBError.connectionLost(operation: "READ") {
        }
    }

    func testAConnectionThatEndsWhileAReadGivesUpItsDrainTimerIsReportedAsLost() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let clock = ManualSMBSleeper()
        let session = makeSession(
            transport: transport,
            credits: 81,
            cleanupTimeout: .seconds(5),
            sessionTime: clock.sessionTime,
            cleanupTimeoutSleeper: { try await clock.sleep(for: $0) }
        )
        let client = SMBClientSession(session: session, treeId: 1)
        let timerGivenUp = SMBContinuationCountBarrier()
        let timerMayEnd = SMBAsyncCallbackSuspensionGate()
        await session.setTransferDrainTimerCancellationHookForTesting { _ in
            timerGivenUp.signal()
            await timerMayEnd.suspend()
        }
        defer {
            timerMayEnd.release()
            transport.failConnection()
        }

        let operation = Task {
            try await client.withReadStream(path: "file.bin", knownSize: UInt64(testChunkSize * 2)) { _ in }
        }
        try await waitForCommand(transport, SMB2Commands.create, label: "CREATE of a READ that rebases")
        try transport.completeCreate()
        try await waitForReadCount(transport, 2)
        let requests = transport.readRequests
        try transport.respond(to: requests[0], payload: Array(repeating: 0x10, count: testChunkSize / 2))
        try await waitForSleeperCall(clock, count: 1, label: "the short READ starts a drain timer")
        try transport.respond(to: requests[1], payload: Array(repeating: 0x20, count: testChunkSize))
        try await smbIssue102AwaitWithTimeout("the READ gives up its timer") { try await timerGivenUp.waitForCount(1) }
        let other = Task { try await session.echo() }
        try await waitForCommand(transport, SMB2Commands.echo, label: "a request sent while the timer ends")
        XCTAssertEqual(transport.readRequests.count, 2, "the READ does not go on before its timer has ended")

        await session.closeTransport(cause: "test_connection_ends_during_a_rebase")
        timerMayEnd.release()
        do {
            try await smbIssue102AwaitWithTimeout("the READ returns") { try await operation.value }
            XCTFail("a READ over a closed connection succeeded")
        } catch SMBError.connectionLost(operation: "READ") {
        }
        _ = try await smbIssue102AwaitWithTimeout("the other request returns") { await other.result }
    }

    func testEarlyShortFinalStopsReadAdmissionBeforeSendReturns() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 81)
        let client = SMBClientSession(session: session, treeId: 1)
        let sendGate = SMBContinuationAsyncGate()
        let sendGateClock = ManualSMBSleeper()
        let callbackGate = SMBContinuationAsyncGate()
        let callbackGateClock = ManualSMBSleeper()
        let callbackCount = SMBContinuationCountBarrier()
        transport.installAfterReadSendHook { request in
            guard request.offset == UInt64(testChunkSize * 3) else { return }
            do {
                try await sendGate.suspend(
                    timeout: .seconds(30),
                    sleeper: { try await sendGateClock.sleep(for: $0) }
                )
            } catch {
                // The transport's teardown releases this synthetic send gate.
            }
        }
        let collector = SMBReadPipelineChunkCollector()
        defer {
            sendGate.release()
            callbackGate.release()
            transport.failConnection()
        }

        let operation = Task {
            try await client.withReadStream(path: "file.bin", knownSize: UInt64(testChunkSize * 6)) { data in
                let count = collector.append(data)
                callbackCount.signal()
                if count == 1 {
                    try await callbackGate.suspend(
                        timeout: .seconds(30),
                        sleeper: { try await callbackGateClock.sleep(for: $0) }
                    )
                }
            }
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "early-short READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        try await smbIssue102AwaitWithTimeout("READ at offset three chunks remains gated") {
            try await sendGate.waitUntilSuspended(
                timeout: .seconds(60),
                sleeper: { try await sendGateClock.sleep(for: $0) }
            )
        }
        let firstEpoch = transport.readRequests
        XCTAssertEqual(firstEpoch.map(\.offset), [0, 1, 2, 3].map { UInt64($0 * testChunkSize) })

        try transport.respond(
            to: firstEpoch[0],
            payload: patternedPayload(seed: 0x10, count: testChunkSize),
            credits: 16
        )
        try await smbIssue102AwaitWithTimeout("first callback blocks before early final") {
            try await callbackCount.waitForCount(1)
        }
        try transport.respond(
            to: firstEpoch[3],
            payload: patternedPayload(seed: 0x43, count: testChunkSize / 2),
            credits: 16
        )
        try await smbIssue102AwaitWithTimeout("early short final accepted while READ send is gated") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 3)
        }
        let earlyFinalWasStored = await session.pendingFinalSeenForTesting(messageId: firstEpoch[3].header.messageId)
        XCTAssertTrue(earlyFinalWasStored)

        callbackGate.release()
        try transport.respond(
            to: firstEpoch[1],
            payload: patternedPayload(seed: 0x21, count: testChunkSize),
            credits: 16
        )
        try transport.respond(
            to: firstEpoch[2],
            payload: patternedPayload(seed: 0x32, count: testChunkSize),
            credits: 16
        )
        try await smbIssue102AwaitWithTimeout("earlier READ finals dispatch") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 5)
        }
        sendGate.release()

        try await waitForReadCount(transport, 5)
        let firstFollowUp = transport.readRequests[4]
        let expectedRebaseOffset = UInt64(testChunkSize * 3 + testChunkSize / 2)
        XCTAssertEqual(
            firstFollowUp.offset,
            expectedRebaseOffset,
            "an early short final stops the old epoch before it can commit an overfetch at offset 4 MiB"
        )
        guard firstFollowUp.offset == expectedRebaseOffset else {
            transport.failConnection()
            await session.closeTransportAndWait(cause: "early_final_regression_cleanup")
            do {
                try await operation.value
                XCTFail("failed early-final case unexpectedly succeeded")
            } catch SMBError.connectionLost(operation: "READ") {
                // Cleanup after the regression assertion above.
            } catch SMBTransportError.connectionClosed {
                // Cleanup after the regression assertion above.
            } catch is CancellationError {
                // Cleanup after the regression assertion above.
            }
            return
        }

        try transport.respond(
            to: firstFollowUp,
            payload: patternedPayload(seed: 0x54, count: Int(firstFollowUp.length)),
            credits: 16
        )
        try await waitForReadCount(transport, 6)
        let secondFollowUp = transport.readRequests[5]
        XCTAssertEqual(secondFollowUp.offset, UInt64(testChunkSize * 4 + testChunkSize / 2))
        try transport.respond(
            to: secondFollowUp,
            payload: patternedPayload(seed: 0x65, count: Int(secondFollowUp.length)),
            credits: 16
        )
        try await waitForReadCount(transport, 7)
        let thirdFollowUp = transport.readRequests[6]
        XCTAssertEqual(thirdFollowUp.offset, UInt64(testChunkSize * 5 + testChunkSize / 2))
        XCTAssertEqual(thirdFollowUp.length, UInt32(testChunkSize / 2))
        try transport.respond(
            to: thirdFollowUp,
            payload: patternedPayload(seed: 0x76, count: Int(thirdFollowUp.length)),
            credits: 16
        )
        try await smbIssue102AwaitWithTimeout("early-short read rebase completes") { try await operation.value }

        XCTAssertEqual(collector.chunks, [
            patternedPayload(seed: 0x10, count: testChunkSize),
            patternedPayload(seed: 0x21, count: testChunkSize),
            patternedPayload(seed: 0x32, count: testChunkSize),
            patternedPayload(seed: 0x43, count: testChunkSize / 2),
            patternedPayload(seed: 0x54, count: testChunkSize),
            patternedPayload(seed: 0x65, count: testChunkSize),
            patternedPayload(seed: 0x76, count: testChunkSize / 2)
        ])
        let pendingAfterEarlyFinal = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterEarlyFinal, 0)
    }

    func testEarlyErrorFinalStopsReadAdmissionBeforeSendReturns() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 81)
        let client = SMBClientSession(session: session, treeId: 1)
        let callbackEntered = SMBContinuationCountBarrier()
        let callbackGate = SMBContinuationAsyncGate()
        let callbackGateClock = ManualSMBSleeper()
        let sendGate = SMBContinuationAsyncGate()
        let sendGateClock = ManualSMBSleeper()
        transport.installAfterReadSendHook { request in
            if request.offset == UInt64(testChunkSize * 3) {
                do {
                    try await sendGate.suspend(
                        timeout: .seconds(60),
                        sleeper: { try await sendGateClock.sleep(for: $0) }
                    )
                } catch {
                    // Teardown releases this synthetic send gate.
                }
            } else if request.offset >= UInt64(testChunkSize * 4) {
                try? transport.respond(
                    to: request,
                    payload: patternedPayload(seed: 0x4b, count: Int(request.length)),
                    credits: 16
                )
            }
        }
        defer {
            callbackGate.release()
            sendGate.release()
            transport.failConnection()
        }

        let operation = Task {
            try await client.withReadStream(path: "early-error.bin", knownSize: UInt64(testChunkSize * 6)) { _ in
                callbackEntered.signal()
                try await callbackGate.suspend(
                    timeout: .seconds(30),
                    sleeper: { try await callbackGateClock.sleep(for: $0) }
                )
            }
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "early-error READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        try await smbIssue102AwaitWithTimeout("error READ at offset three chunks remains gated") {
            try await sendGate.waitUntilSuspended(
                timeout: .seconds(60),
                sleeper: { try await sendGateClock.sleep(for: $0) }
            )
        }
        let firstEpoch = transport.readRequests
        XCTAssertEqual(firstEpoch.map(\.offset), [0, 1, 2, 3].map { UInt64($0 * testChunkSize) })
        try transport.respond(
            to: firstEpoch[0],
            payload: patternedPayload(seed: 0x18, count: testChunkSize),
            credits: 16
        )
        try await smbIssue102AwaitWithTimeout("callback blocks before early error") {
            try await callbackEntered.waitForCount(1)
        }
        try transport.respond(to: firstEpoch[3], status: SMB2Status.accessDenied, credits: 16)
        try await smbIssue102AwaitWithTimeout("early access-denied final accepted while send is gated") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 3)
        }
        let earlyErrorWasStored = await session.pendingFinalSeenForTesting(messageId: firstEpoch[3].header.messageId)
        XCTAssertTrue(earlyErrorWasStored)

        callbackGate.release()
        try transport.respond(
            to: firstEpoch[1],
            payload: patternedPayload(seed: 0x29, count: testChunkSize),
            credits: 16
        )
        try transport.respond(
            to: firstEpoch[2],
            payload: patternedPayload(seed: 0x3a, count: testChunkSize),
            credits: 16
        )
        try await smbIssue102AwaitWithTimeout("preceding READ finals dispatch before send release") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 5)
        }
        sendGate.release()

        do {
            try await smbIssue102AwaitWithTimeout("early READ error terminates the stream") {
                try await operation.value
            }
            XCTFail("access-denied READ unexpectedly succeeded")
        } catch SMBError.accessDenied(status: SMB2Status.accessDenied, operation: "READ") {
            // The error body is decoded after send ownership joins and stops the transfer.
        } catch SMBError.connectionLost(operation: "READ") {
            // The public stream maps errors after yielding a chunk to connection loss.
        }

        XCTAssertEqual(transport.readRequests.count, 4, "the early error prevents a fifth READ commit")
        XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.cancel))
        let pendingAfterEarlyError = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterEarlyError, 0)
    }

    func testTransferSendCancellationClosesSessionInsteadOfLeavingTombstone() async throws {
        let transport = SMBReadPipelineCancellationSendTransport()
        let session = makeSession(transport: transport, credits: 16)
        let client = SMBClientSession(session: session, treeId: 1)
        let testChunkSize = chunkSize
        defer { transport.failConnection() }
        let operation = Task {
            try await client.withReadStream(path: "cancelled-send.bin", knownSize: UInt64(testChunkSize)) { _ in }
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "cancelled-send READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 1)
        try await smbIssue102AwaitWithTimeout("cancelled READ send task joins") {
            await session.waitForActiveSendTasksForTesting()
        }

        let closeCountAfterSendFailure = transport.closeCount
        XCTAssertEqual(closeCountAfterSendFailure, 1, "a failed transfer send must close the session immediately")
        if closeCountAfterSendFailure == 0 {
            await session.closeTransportAndWait(cause: "read_pipeline_cancelled_send_test_cleanup")
        }
        do {
            try await smbIssue102AwaitWithTimeout("cancelled READ send owner terminates") { try await operation.value }
            XCTFail("failed READ send unexpectedly succeeded")
        } catch is CancellationError {
            // The failed send terminalizes the transfer and its wire generation.
        } catch SMBTransportError.connectionClosed {
            // The failed send terminalizes the transfer and its wire generation.
        }
        let pendingAfterSendFailure = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterSendFailure, 0)
    }

    func testTransportDisconnectFailsAndReclaimsCommittedReads() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 81)
        let client = SMBClientSession(session: session, treeId: 1)
        let callbackEntered = SMBContinuationCountBarrier()
        let callbackGate = SMBContinuationAsyncGate()
        let callbackGateClock = ManualSMBSleeper()
        defer {
            callbackGate.release()
            transport.failConnection()
        }
        let operation = Task {
            try await client.withReadStream(path: "file.bin", knownSize: UInt64(testChunkSize * 8)) { _ in
                callbackEntered.signal()
                try await callbackGate.suspend(
                    timeout: .seconds(30),
                    sleeper: { try await callbackGateClock.sleep(for: $0) }
                )
            }
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "disconnect READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        try transport.respond(
            to: transport.readRequests[0],
            payload: Array(repeating: 0x7c, count: testChunkSize)
        )
        try await smbIssue102AwaitWithTimeout("disconnect after first yielded READ chunk") {
            try await callbackEntered.waitForCount(1)
        }
        XCTAssertEqual(transport.readRequests.count, 4, "callback still owns the first slot at disconnect")
        transport.failConnection()
        try await waitForTransportClose(transport, count: 2, label: "production READ disconnect terminalizes the session")
        callbackGate.release()
        do {
            try await smbIssue102AwaitWithTimeout("disconnected READ transfer terminal join") {
                try await operation.value
            }
            XCTFail("disconnected READ stream unexpectedly succeeded")
        } catch let error as SMBError {
            XCTAssertEqual(error, .connectionLost(operation: "READ"))
        }

        XCTAssertEqual(transport.readRequests.count, 4)
        XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.cancel))
        let pendingAfterDisconnect = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterDisconnect, 0)
        XCTAssertGreaterThanOrEqual(transport.closeCount, 2, "the transport fault and session terminalization both close it")
    }

    func testSingleCreditKeepsReadRequestsSerialAndMessageIDsStable() async throws {
        let requestLength = 65_536
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 1)
        let client = SMBClientSession(session: session, treeId: 1)
        let operation = Task {
            try await client.withReadStream(path: "file.bin", knownSize: UInt64(requestLength * 3)) { _ in }
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "single-credit READ CREATE")
        try transport.completeCreate()
        for sequence in 0..<3 {
            try await waitForReadCount(transport, sequence + 1)
            let requests = transport.readRequests
            XCTAssertEqual(requests.count, sequence + 1, "one credit permits only one outstanding READ")
            let request = requests[sequence]
            XCTAssertEqual(request.offset, UInt64(sequence * requestLength))
            XCTAssertEqual(request.length, UInt32(requestLength))
            XCTAssertEqual(request.header.messageId, UInt64(sequence + 1))
            try transport.respond(to: request, payload: Array(repeating: UInt8(sequence + 1), count: requestLength))
        }
        try await smbIssue102AwaitWithTimeout("single-credit READ completion") {
            try await operation.value
        }

        XCTAssertEqual(transport.readRequests.map(\.length), Array(repeating: UInt32(requestLength), count: 3))
        XCTAssertEqual(transport.readRequests.map { $0.header.messageId }, [1, 2, 3])
        XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.cancel))
        await session.closeTransportAndWait(cause: "read_pipeline_single_credit_test_complete")
    }

    func testAReadDeliversTheResponseThatComesWhileItAsksForCredit() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        // The CREATE and the first READ leave one credit, so the second READ asks for it without waiting.
        let session = makeSession(transport: transport, credits: 18)
        let client = SMBClientSession(session: session, treeId: 1)
        let asksForTheLastCredit = SMBContinuationCountBarrier()
        let releaseReservation = SMBAsyncCallbackSuspensionGate()
        await session.setTransferCreditSnapshotHookForTesting { _, balance in
            guard balance == 1 else { return }
            asksForTheLastCredit.signal()
            await releaseReservation.suspend()
        }
        let delivered = SMBContinuationCountBarrier()
        defer {
            releaseReservation.release()
            transport.failConnection()
        }

        let operation = Task {
            try await client.withReadStream(path: "file.bin", knownSize: UInt64(testChunkSize * 2)) { _ in delivered.signal() }
        }
        try await waitForCommand(transport, SMB2Commands.create, label: "CREATE of a READ short of credit")
        try transport.completeCreate(credits: 0)
        try await waitForReadCount(transport, 1)
        try await smbIssue102AwaitWithTimeout("the second READ asks for credit") {
            try await asksForTheLastCredit.waitForCount(1)
        }

        try await session.parkCreditWaiterForTesting(charge: 1)
        try transport.respond(
            to: transport.readRequests[0], payload: Array(repeating: 0x10, count: testChunkSize), credits: 0
        )
        try await smbIssue102AwaitWithTimeout("the first READ is answered") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 2)
        }
        releaseReservation.release()
        try await smbIssue102AwaitWithTimeout("the first chunk is delivered") {
            try await delivered.waitForCount(1)
        }

        await session.closeTransportAndWait(cause: "read_answered_while_it_asks_for_credit_test_complete")
        _ = await operation.result
    }

    func testDrainDeadlineClosesTransportAndReclaimsPendingReads() async throws {
        let testChunkSize = chunkSize
        let transport = SMBReadPipelineScriptTransport()
        let virtualTime = SMBReadPipelineVirtualClock()
        let cleanupSleeper = ManualSMBSleeper()
        let time = SMBSessionMonotonicTime(
            now: { virtualTime.now() },
            sleep: { _ in }
        )
        let session = makeSession(
            transport: transport,
            credits: 81,
            cleanupTimeout: .seconds(5),
            sessionTime: time,
            cleanupTimeoutSleeper: { try await cleanupSleeper.sleep(for: $0) }
        )
        let client = SMBClientSession(session: session, treeId: 1)
        let operationJoined = SMBContinuationCountBarrier()
        let operation = Task {
            defer { operationJoined.signal() }
            try await client.withReadStream(path: "file.bin", knownSize: UInt64(testChunkSize * 8)) { _ in }
        }
        defer {
            cleanupSleeper.fireNext()
            transport.failConnection()
        }

        try await waitForCommand(transport, SMB2Commands.create, label: "drain-deadline READ CREATE")
        try transport.completeCreate()
        try await waitForReadCount(transport, 4)
        try await smbIssue102AwaitWithTimeout("drain-deadline READ send owners join") {
            await session.waitForActiveSendTasksForTesting()
        }
        operation.cancel()
        try await waitForSleeperCall(cleanupSleeper, count: 1, label: "five-second drain timeout scheduled")
        let requestedDrainDurations = cleanupSleeper.requestedDurations
        guard !requestedDrainDurations.isEmpty,
              requestedDrainDurations.allSatisfy({ $0 > .seconds(4) && $0 <= .seconds(5) }) else {
            await session.closeTransportAndWait(cause: "invalid_drain_deadline_test_duration")
            return XCTFail("the cleanup sleeper must receive a duration no longer than five seconds")
        }
        virtualTime.advance(by: .milliseconds(4_999))
        XCTAssertEqual(transport.closeCount, 0, "the session remains open before the cleanup deadline")
        virtualTime.advance(by: .milliseconds(1))
        cleanupSleeper.fireNext()
        try await waitForTransportClose(transport, count: 1, label: "drain deadline closes READ transport")
        try await smbIssue102AwaitWithTimeout("READ drain timeout terminal join") {
            try await operationJoined.waitForCount(1)
        }
        if case .failure(let error) = await operation.result {
            XCTAssertTrue(error is CancellationError, "unexpected terminal result: \(error)")
        } else {
            XCTFail("caller cancellation unexpectedly succeeded after the drain deadline")
        }

        XCTAssertEqual(transport.closeCount, 1)
        XCTAssertFalse(transport.sentCommands.contains(SMB2Commands.cancel))
        let pendingAfterDrainTimeout = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterDrainTimeout, 0)
    }

    /// A TreeId that names a later tree between two chunks stops the read with `treeUnavailable` instead of leaving it
    /// waiting or sending the next READ to the later tree (issue 153).
    func testAReadStopsWhenItsTreeIdNamesALaterTreeBetweenChunks() async throws {
        let transport = SMBReadPipelineScriptTransport()
        let session = makeSession(transport: transport, credits: 16)
        let client = SMBClientSession(session: session, treeId: 1)
        defer { transport.failConnection() }

        let size = UInt64(chunkSize * 2)
        let operation = Task { try await client.read(path: "file.bin", knownSize: size) }
        try await waitForCommand(transport, SMB2Commands.create, label: "READ CREATE")
        try transport.completeCreate(credits: 1)
        try await waitForReadCount(transport, 1)
        await session.reassignTreeIdForTesting(1)
        try transport.respond(to: transport.readRequests[0], payload: Array(repeating: 1, count: chunkSize), credits: 16)
        try await waitForCommand(transport, SMB2Commands.close, label: "the read closes the file it opened")
        try transport.completeClose()
        do {
            _ = try await smbIssue102AwaitWithTimeout("the read returns") { try await operation.value }
            XCTFail("a read continued after its TreeId named a later tree")
        } catch SMBError.treeUnavailable(treeId: 1, operation: "READ") {
        }
        XCTAssertEqual(transport.readRequests.count, 1)
    }

    private func makeSession(
        transport: SMBReadPipelineScriptTransport,
        credits: UInt32,
        cleanupTimeout: Duration = .seconds(30),
        requestTimeout: Duration? = nil,
        sessionTime: SMBSessionMonotonicTime = .production(),
        requestTimeoutSleeper: (@Sendable (Duration) async throws -> Void)? = nil,
        cleanupTimeoutSleeper: (@Sendable (Duration) async throws -> Void)? = nil,
        debugLogger: SMBSessionDebugLogger = .environment
    ) -> SMBSession {
        SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: credits,
            cleanupTimeout: cleanupTimeout,
            requestTimeout: requestTimeout,
            sessionTime: sessionTime,
            requestTimeoutSleeper: requestTimeoutSleeper,
            cleanupTimeoutSleeper: cleanupTimeoutSleeper,
            debugLogger: debugLogger
        )
    }

    private func waitForCommand(
        _ transport: SMBReadPipelineScriptTransport,
        _ command: UInt16,
        label: String
    ) async throws {
        try await smbIssue102AwaitWithTimeout(label) {
            try await transport.waitForCommand(command)
        }
    }

    private func waitForReadCount(_ transport: SMBReadPipelineScriptTransport, _ count: Int) async throws {
        try await smbIssue102AwaitWithTimeout("\(count) READ sends") {
            try await transport.waitForReadCount(count)
        }
    }

    private func waitForCommand(
        _ transport: SMBReadPipelineScriptTransport,
        _ command: UInt16,
        label: String,
        occurrence: Int
    ) async throws {
        try await smbIssue102AwaitWithTimeout(label) {
            try await transport.waitForCommand(command, occurrence: occurrence)
        }
    }

    private func waitForSleeperCall(_ sleeper: ManualSMBSleeper, count: Int, label: String) async throws {
        try await smbIssue102AwaitWithTimeout(label) {
            try await sleeper.waitUntilCallCount(
                atLeast: count,
                timeout: .seconds(60),
                sleeper: { try await Task.sleep(for: $0) }
            )
        }
    }

    private func waitForTransportClose(
        _ transport: SMBContinuationScriptTransport,
        count: Int,
        label: String
    ) async throws {
        try await smbIssue102AwaitWithTimeout(label) {
            try await transport.waitForCloseCount(count)
        }
    }

    private func waitForCreditWaiter(_ session: SMBSession, count: Int) async throws {
        try await smbIssue102AwaitWithTimeout("READ credit waiter") {
            await session.waitForCreditWaiterCountForTesting(atLeast: count)
        }
    }

    private func assertReadFailure(_ operation: Task<Void, Error>, label: String) async throws {
        do {
            try await smbIssue102AwaitWithTimeout(label) { try await operation.value }
            XCTFail("READ unexpectedly succeeded")
        } catch SMBError.connectionLost(operation: "READ") {
            // Terminal session failure is the expected public READ result.
        } catch is CancellationError {
            // The terminal session may preserve its cancellation error at the stream boundary.
        } catch SMBTransportError.connectionClosed {
            // The terminal session may preserve its transport close error at the stream boundary.
        }
    }
}

private enum SMBReadPipelineCallbackFailure: Error {
    case injected
}

private enum SMBReadPipelineFailurePhase: Equatable {
    case progressFinish
    case propagation
}

private final class SMBReadPipelineFailurePhaseRace: @unchecked Sendable {
    private let lock = NSLock()
    private var phase: SMBReadPipelineFailurePhase?
    private var waiter: CheckedContinuation<SMBReadPipelineFailurePhase, Never>?

    func signal(_ phase: SMBReadPipelineFailurePhase) {
        let ready = lock.withLock { () -> CheckedContinuation<SMBReadPipelineFailurePhase, Never>? in
            guard self.phase == nil else { return nil }
            self.phase = phase
            defer { waiter = nil }
            return waiter
        }
        ready?.resume(returning: phase)
    }

    func wait() async -> SMBReadPipelineFailurePhase {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> SMBReadPipelineFailurePhase? in
                if let phase { return phase }
                waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

private enum SMBReadPipelineProgressErrorEvent: Equatable {
    case progress(UInt64)
    case failure
    case unexpectedSuccess
}

private final class SMBReadPipelineProgressErrorEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SMBReadPipelineProgressErrorEvent] = []

    func record(_ event: SMBReadPipelineProgressErrorEvent) {
        lock.withLock { storage.append(event) }
    }

    var events: [SMBReadPipelineProgressErrorEvent] {
        lock.withLock { storage }
    }
}

private final class SMBReadPipelineEventSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard !signaled else { return [] }
            signaled = true
            defer { waiters.removeAll() }
            return waiters
        }
        ready.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> Bool in
                guard !signaled else { return true }
                waiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }
}

private final class SMBReadPipelineVirtualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    private var observingNow = false
    private let observedNowBarrier = SMBContinuationCountBarrier()
    private let backingSleeper: ManualSMBSleeper?

    init(backingSleeper: ManualSMBSleeper? = nil) {
        self.backingSleeper = backingSleeper
    }

    func now() -> ContinuousClock.Instant {
        let result = lock.withLock { () -> (ContinuousClock.Instant, Bool) in
            (backingSleeper?.sessionTime.now() ?? instant, observingNow)
        }
        if result.1 { observedNowBarrier.signal() }
        return result.0
    }

    func advance(by duration: Duration) {
        if let backingSleeper {
            backingSleeper.advance(by: duration)
        } else {
            lock.withLock { instant += duration }
        }
    }

    func startObservingNow() {
        lock.withLock { observingNow = true }
    }

    func waitForObservedNowCount(_ count: Int) async throws {
        try await observedNowBarrier.waitForCount(
            count,
            timeout: .seconds(60),
            sleeper: { try await Task.sleep(for: $0) }
        )
    }
}

private final class SMBReadPipelineChunkCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [[UInt8]] = []

    func append(_ chunk: [UInt8]) -> Int {
        lock.withLock {
            storage.append(chunk)
            return storage.count
        }
    }

    var chunks: [[UInt8]] {
        lock.withLock { storage }
    }
}

private final class SMBReadTransferOwnershipSnapshotRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [SMBTransferRequestOwnershipSnapshot] = []
    private let snapshotBarrier = SMBContinuationCountBarrier()

    func append(_ snapshot: SMBTransferRequestOwnershipSnapshot) {
        lock.withLock { storage.append(snapshot) }
        snapshotBarrier.signal()
    }

    func first(where predicate: (SMBTransferRequestOwnershipSnapshot) -> Bool) -> SMBTransferRequestOwnershipSnapshot? {
        lock.withLock { storage.first(where: predicate) }
    }

    func latest(for identity: SMBRequestIdentity) -> SMBTransferRequestOwnershipSnapshot? {
        lock.withLock { storage.last(where: { $0.identity == identity }) }
    }

    func waitForSnapshot(
        for identity: SMBRequestIdentity,
        where predicate: @Sendable (SMBTransferRequestOwnershipSnapshot) -> Bool
    ) async throws -> SMBTransferRequestOwnershipSnapshot {
        while true {
            let nextSnapshotCount = snapshotBarrier.currentCount + 1
            if let snapshot = latest(for: identity), predicate(snapshot) {
                return snapshot
            }
            try await snapshotBarrier.waitForCount(nextSnapshotCount)
        }
    }

    func waitForSnapshot(
        where predicate: @Sendable (SMBTransferRequestOwnershipSnapshot) -> Bool
    ) async throws -> SMBTransferRequestOwnershipSnapshot {
        while true {
            let nextSnapshotCount = snapshotBarrier.currentCount + 1
            if let snapshot = lock.withLock({ storage.last(where: predicate) }) {
                return snapshot
            }
            try await snapshotBarrier.waitForCount(nextSnapshotCount)
        }
    }
}

private final class SMBReadPipelineRequestTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.withLock { lines.append(line) }
    }

    var readRequestCount: Int {
        lock.withLock { lines.filter { $0.hasPrefix("READ request (") }.count }
    }
}

private func patternedPayload(seed: Int, count: Int) -> [UInt8] {
    (0..<count).map { UInt8(truncatingIfNeeded: ($0 &* 31) + seed) }
}

private final class SMBReadFailAfterSendTransport: SMBReadPipelineScriptTransport, @unchecked Sendable {
    private let encrypted: Bool
    private let sendGate = SMBContinuationAsyncGate()
    private let sendGateClock = ManualSMBSleeper()
    private let sendLock = NSLock()
    private var readSendCountStorage = 0

    init(encrypted: Bool) {
        self.encrypted = encrypted
        super.init()
    }

    override func send(_ bytes: [UInt8]) async throws {
        let isTargetRead = Self.commandInFrame(bytes, encrypted: encrypted) == SMB2Commands.read
        try await super.send(bytes)

        guard isTargetRead else { return }
        let failureNumber = sendLock.withLock { () -> Int in
            readSendCountStorage += 1
            return readSendCountStorage
        }
        guard failureNumber == 1 else { return }
        do {
            try await self.sendGate.suspend(
                timeout: .seconds(60),
                sleeper: { try await self.sendGateClock.sleep(for: $0) }
            )
        } catch {
            // The test releases the gate before teardown; cancellation also unblocks it.
        }
        throw CancellationError()
    }

    var readSendCount: Int {
        sendLock.withLock { readSendCountStorage }
    }

    func waitUntilReadSendIsGated() async throws {
        try await smbIssue102AwaitWithTimeout("READ send reaches the injected failure gate") {
            try await self.sendGate.waitUntilSuspended(
                timeout: .seconds(60),
                sleeper: { try await Task.sleep(for: $0) }
            )
        }
    }

    func releaseReadSend() {
        sendGate.release()
    }

    private static func commandInFrame(_ bytes: [UInt8], encrypted: Bool) -> UInt16? {
        guard let length = try? DirectTCPFraming.length(from: Array(bytes.prefix(4))),
              length == bytes.count - 4 else { return nil }
        let packet = Array(bytes.dropFirst(4))
        if packet.starts(with: SMB3TransformHeader.protocolId), encrypted,
           let header = try? SMB3TransformHeader.decode(packet),
           packet.count >= SMB3TransformHeader.encodedSize,
           let plaintext = try? AESCCM.open(
               key: Array(repeating: 0x31, count: 16),
               nonce: Array(header.nonce.prefix(11)),
               ciphertext: Array(packet.dropFirst(SMB3TransformHeader.encodedSize)),
               authenticatedData: try header.authenticatedData(),
               tag: header.signature
           ) {
            return try? SMB2Header.decode(plaintext).command
        }
        guard packet.starts(with: [0xfe, 0x53, 0x4d, 0x42]) else { return nil }
        return try? SMB2Header.decode(packet).command
    }
}
