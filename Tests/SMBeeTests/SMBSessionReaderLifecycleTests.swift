import Foundation
import XCTest
@testable import SMBee

final class SMBSessionReaderLifecycleTests: SMBeeTestCase, SMBeeTestHelpers {
    func testSessionReaderStartsAfterEachFullSendAndStopsWhenNoResponseIsOutstanding() async throws {
        let transport = ControlledReceiveTransport()
        transport.blockNextSend()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 1
        )
        let clock = ManualSMBSleeper()
        let sendStarted = Task {
            try await transport.waitForSendAttemptCount(
                atLeast: 1,
                timeout: .seconds(1),
                sleeper: { try await clock.sleep(for: $0) }
            )
        }
        let echo = Task { try await session.echo() }
        try await awaitWithTimeout("blocked full-send entered") { try await sendStarted.value }
        XCTAssertEqual(transport.receiveCount, 0, "reader starts only after full-send success")

        transport.releaseBlockedSend()
        try await awaitWithTimeout("reader starts after full-send") {
            try await transport.waitForReceiveCount(
                atLeast: 1,
                timeout: .seconds(1),
                sleeper: { try await clock.sleep(for: $0) }
            )
        }
        let optionalFirstHandle = await session.readerHandleForTesting()
        let firstHandle = try XCTUnwrap(optionalFirstHandle)
        let optionalFirstReader = await session.readerTaskForTesting(handle: firstHandle)
        let firstReader = try XCTUnwrap(optionalFirstReader)
        let request = try XCTUnwrap(try unframed(transport.outbound).first)
        let messageId = try SMB2Header.decode(request).messageId
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: messageId)]))
        try await awaitWithTimeout("ECHO response") { try await echo.value }
        try await awaitWithTimeout("reader exits when the final response is dispatched") { await firstReader.value }
        let handleAtIdle = await session.readerHandleForTesting()
        let readerCountAtIdle = await session.readerTaskCountForTesting()
        XCTAssertNil(handleAtIdle)
        XCTAssertEqual(readerCountAtIdle, 0)
        XCTAssertEqual(transport.receiveCount, 2, "the idle session must not issue another receive")

        let secondEcho = Task { try await session.echo() }
        try await awaitWithTimeout("second request completes its full send") {
            await session.waitForRequestSentCountForTesting(atLeast: 2)
        }
        try await awaitWithTimeout("second request starts a new reader") {
            try await transport.waitForReceiveCount(
                atLeast: 3,
                timeout: .seconds(1),
                sleeper: { try await clock.sleep(for: $0) }
            )
        }
        let optionalSecondHandle = await session.readerHandleForTesting()
        let secondHandle = try XCTUnwrap(optionalSecondHandle)
        let optionalSecondReader = await session.readerTaskForTesting(handle: secondHandle)
        let secondReader = try XCTUnwrap(optionalSecondReader)
        XCTAssertNotEqual(secondHandle, firstHandle)
        let secondRequest = try XCTUnwrap(try unframed(transport.outbound).last)
        let secondMessageId = try SMB2Header.decode(secondRequest).messageId
        XCTAssertEqual(transport.maxConcurrentReceiveCount, 1)
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: secondMessageId)]))
        try await awaitWithTimeout("second ECHO response") { try await secondEcho.value }
        try await awaitWithTimeout("second reader exits at idle") { await secondReader.value }

        let pendingCount = await session.pendingCountForTesting()
        let readerRunning = await session.receiveLoopRunningForTesting()
        XCTAssertEqual(pendingCount, 0)
        XCTAssertFalse(readerRunning)
        XCTAssertEqual(transport.maxConcurrentReceiveCount, 1)
        XCTAssertEqual(transport.receiveCount, 4, "each response uses only the frame header and body receives")

        await session.closeTransportAndWait(cause: "test_idle_reader_join")
        XCTAssertEqual(transport.activeReceiveCount, 0)
        XCTAssertEqual(transport.closeCount, 1)
    }

    func testNextSendCanRestartReaderBeforeThePreviousTaskReturns() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 1
        )
        let exitGate = SMBReaderTaskExitGate()
        defer { exitGate.releaseAll() }
        let exitCount = LockedCounter()
        await session.setReaderTaskExitHookForTesting { handle in
            exitCount.increment()
            if exitCount.value == 1 { await exitGate.hold(handle) }
        }

        let first = Task { try await session.echo() }
        try await awaitWithTimeout("first ECHO is sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let optionalFirstHandle = await session.readerHandleForTesting()
        let firstHandle = try XCTUnwrap(optionalFirstHandle)
        let optionalFirstReader = await session.readerTaskForTesting(handle: firstHandle)
        let firstReader = try XCTUnwrap(optionalFirstReader)
        let firstRequest = try XCTUnwrap(try unframed(transport.outbound).first)
        let firstMessageId = try SMB2Header.decode(firstRequest).messageId
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: firstMessageId)]))

        let exitClock = ManualSMBSleeper()
        try await awaitWithTimeout("old reader has committed its dormant transition") {
            try await exitGate.waitForCount(
                1,
                timeout: .seconds(1),
                sleeper: { try await exitClock.sleep(for: $0) }
            )
        }
        try await awaitWithTimeout("first response reaches its caller") { try await first.value }
        let readerRunningWhileOldReturns = await session.receiveLoopRunningForTesting()
        let readerTaskCountWhileOldReturns = await session.readerTaskCountForTesting()
        XCTAssertFalse(readerRunningWhileOldReturns)
        XCTAssertEqual(readerTaskCountWhileOldReturns, 1, "the old task remains tracked while it returns")

        transport.blockNextSend()
        let second = Task { try await session.echo() }
        let sendClock = ManualSMBSleeper()
        try await awaitWithTimeout("second full-send is held after the old reader stopped") {
            try await transport.waitForSendAttemptCount(
                atLeast: 2,
                timeout: .seconds(1),
                sleeper: { try await sendClock.sleep(for: $0) }
            )
        }
        XCTAssertEqual(transport.receiveCount, 2, "the old reader must not enter an idle receive")

        transport.releaseBlockedSend()
        try await awaitWithTimeout("second send completes and wakes a replacement reader") {
            await session.waitForRequestSentCountForTesting(atLeast: 2)
        }
        let receiveClock = ManualSMBSleeper()
        try await awaitWithTimeout("replacement reader starts receiving") {
            try await transport.waitForReceiveCount(
                atLeast: 3,
                timeout: .seconds(1),
                sleeper: { try await receiveClock.sleep(for: $0) }
            )
        }
        let optionalSecondHandle = await session.readerHandleForTesting()
        let secondHandle = try XCTUnwrap(optionalSecondHandle)
        let optionalSecondReader = await session.readerTaskForTesting(handle: secondHandle)
        let secondReader = try XCTUnwrap(optionalSecondReader)
        XCTAssertNotEqual(secondHandle, firstHandle)
        let readerTaskCountWithOverlap = await session.readerTaskCountForTesting()
        XCTAssertEqual(readerTaskCountWithOverlap, 2)
        let secondRequest = try XCTUnwrap(try unframed(transport.outbound).last)
        let secondMessageId = try SMB2Header.decode(secondRequest).messageId
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: secondMessageId)]))

        try await awaitWithTimeout("replacement reader delivers the response") { try await second.value }
        try await awaitWithTimeout("replacement reader returns to dormant") { await secondReader.value }
        let readerTaskCountWithOldTask = await session.readerTaskCountForTesting()
        XCTAssertEqual(readerTaskCountWithOldTask, 1, "only the held old task remains")

        exitGate.release(firstHandle)
        try await awaitWithTimeout("old reader completes without clearing a newer lifecycle") { await firstReader.value }
        let finalReaderTaskCount = await session.readerTaskCountForTesting()
        let finalReaderRunning = await session.receiveLoopRunningForTesting()
        XCTAssertEqual(finalReaderTaskCount, 0)
        XCTAssertFalse(finalReaderRunning)
        await session.setReaderTaskExitHookForTesting(nil)
        await session.closeTransportAndWait(cause: "test_reader_restart_during_old_exit")
    }

    func testCloseJoinsOldAndReplacementReaderTasks() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 1
        )
        let exitGate = SMBReaderTaskExitGate()
        defer { exitGate.releaseAll() }
        await session.setReaderTaskExitHookForTesting { handle in await exitGate.hold(handle) }

        let first = Task { try await session.echo() }
        try await awaitWithTimeout("first ECHO is sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let optionalFirstHandle = await session.readerHandleForTesting()
        let firstHandle = try XCTUnwrap(optionalFirstHandle)
        let firstRequest = try XCTUnwrap(try unframed(transport.outbound).first)
        let firstMessageId = try SMB2Header.decode(firstRequest).messageId
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: firstMessageId)]))
        let firstExitClock = ManualSMBSleeper()
        try await awaitWithTimeout("old reader is retained after its final response") {
            try await exitGate.waitForCount(
                1,
                timeout: .seconds(1),
                sleeper: { try await firstExitClock.sleep(for: $0) }
            )
        }
        try await awaitWithTimeout("first ECHO completes") { try await first.value }

        let second = Task { try await session.echo() }
        try await awaitWithTimeout("second ECHO is sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 2)
        }
        let receiveClock = ManualSMBSleeper()
        try await awaitWithTimeout("replacement reader parks in transport receive") {
            try await transport.waitUntilReceiveIsBlocked(
                timeout: .seconds(1),
                sleeper: { try await receiveClock.sleep(for: $0) }
            )
        }
        let optionalSecondHandle = await session.readerHandleForTesting()
        let secondHandle = try XCTUnwrap(optionalSecondHandle)
        let optionalSecondReader = await session.readerTaskForTesting(handle: secondHandle)
        let secondReader = try XCTUnwrap(optionalSecondReader)
        XCTAssertNotEqual(secondHandle, firstHandle)
        let readerTaskCountWithOverlap = await session.readerTaskCountForTesting()
        XCTAssertEqual(readerTaskCountWithOverlap, 2)

        await session.closeTransport(cause: "test_close_with_overlapping_readers")
        do {
            try await awaitWithTimeout("second ECHO fails with the closed transport") { try await second.value }
            XCTFail("closing the transport must fail the pending ECHO")
        } catch SMBTransportError.connectionClosed {
        }
        let bothExitClock = ManualSMBSleeper()
        try await awaitWithTimeout("both reader tasks reach their controlled exit gates") {
            try await exitGate.waitForCount(
                2,
                timeout: .seconds(1),
                sleeper: { try await bothExitClock.sleep(for: $0) }
            )
        }

        let joinSnapshot = SMBContinuationCountBarrier()
        let completeJoinSnapshotCount = LockedCounter()
        await session.setReaderTaskJoinSnapshotHookForTesting { count in
            if count == 2 { completeJoinSnapshotCount.increment() }
            joinSnapshot.signal()
        }
        let joinWillAwait = SMBContinuationCountBarrier()
        await session.setReaderTaskJoinWillAwaitHookForTesting { _ in
            joinWillAwait.signal()
        }
        let closeCompleted = SMBContinuationCountBarrier()
        let closing = Task {
            await session.closeTransportAndWait(cause: "test_join_both_reader_tasks")
            closeCompleted.signal()
        }
        let snapshotClock = ManualSMBSleeper()
        try await awaitWithTimeout("shutdown snapshots both reader tasks") {
            try await joinSnapshot.waitForCount(
                1,
                timeout: .seconds(1),
                sleeper: { try await snapshotClock.sleep(for: $0) }
            )
        }
        try await awaitWithTimeout("shutdown begins awaiting a snapshotted reader") {
            try await joinWillAwait.waitForCount(
                1,
                timeout: .seconds(1),
                sleeper: { try await snapshotClock.sleep(for: $0) }
            )
        }
        XCTAssertEqual(completeJoinSnapshotCount.value, 1, "shutdown must snapshot both reader tasks")
        XCTAssertEqual(closeCompleted.currentCount, 0, "close remains suspended on the snapshotted readers")

        let closeWaitClock = ManualSMBSleeper()
        let closeWait = Task {
            try await closeCompleted.waitForCount(
                1,
                timeout: .seconds(1),
                sleeper: { try await closeWaitClock.sleep(for: $0) }
            )
        }
        let timerGuardClock = ManualSMBSleeper()
        try await awaitWithTimeout("install close-join absence guard") {
            try await closeWaitClock.waitUntilCallCount(
                atLeast: 1,
                timeout: .seconds(1),
                sleeper: { try await timerGuardClock.sleep(for: $0) }
            )
        }
        exitGate.release(secondHandle)
        try await awaitWithTimeout("replacement reader exits after close") { await secondReader.value }
        closeWaitClock.fireNext()
        do {
            try await awaitWithTimeout("close still waits for the old reader") { try await closeWait.value }
            XCTFail("closeTransportAndWait returned while the old reader was held")
        } catch is SMBContinuationWaitTimedOut {
            // The replacement exited, while the old task is still part of the join set.
        }

        exitGate.release(firstHandle)
        try await awaitWithTimeout("shutdown joins both reader tasks") { await closing.value }
        let readerTaskCountAfterClose = await session.readerTaskCountForTesting()
        XCTAssertEqual(readerTaskCountAfterClose, 0)
        XCTAssertEqual(transport.activeReceiveCount, 0)
        XCTAssertEqual(transport.closeCount, 1)
        await session.setReaderTaskExitHookForTesting(nil)
        await session.setReaderTaskJoinSnapshotHookForTesting(nil)
        await session.setReaderTaskJoinWillAwaitHookForTesting(nil)
    }

    func testCloseJoinsReplacementAfterOldReaderExits() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 1
        )
        let exitGate = SMBReaderTaskExitGate()
        defer { exitGate.releaseAll() }
        await session.setReaderTaskExitHookForTesting { handle in await exitGate.hold(handle) }

        let first = Task { try await session.echo() }
        try await awaitWithTimeout("first ECHO is sent before symmetric join case") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let optionalFirstHandle = await session.readerHandleForTesting()
        let firstHandle = try XCTUnwrap(optionalFirstHandle)
        let optionalFirstReader = await session.readerTaskForTesting(handle: firstHandle)
        let firstReader = try XCTUnwrap(optionalFirstReader)
        let firstRequest = try XCTUnwrap(try unframed(transport.outbound).first)
        let firstMessageId = try SMB2Header.decode(firstRequest).messageId
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: firstMessageId)]))

        let firstExitClock = ManualSMBSleeper()
        try await awaitWithTimeout("old reader reaches its exit gate before replacement") {
            try await exitGate.waitForCount(
                1,
                timeout: .seconds(1),
                sleeper: { try await firstExitClock.sleep(for: $0) }
            )
        }
        try await awaitWithTimeout("first ECHO completes before replacement") { try await first.value }

        let second = Task { try await session.echo() }
        try await awaitWithTimeout("replacement ECHO is sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 2)
        }
        let receiveClock = ManualSMBSleeper()
        try await awaitWithTimeout("replacement reader blocks in receive") {
            try await transport.waitUntilReceiveIsBlocked(
                timeout: .seconds(1),
                sleeper: { try await receiveClock.sleep(for: $0) }
            )
        }
        let optionalSecondHandle = await session.readerHandleForTesting()
        let secondHandle = try XCTUnwrap(optionalSecondHandle)
        let optionalSecondReader = await session.readerTaskForTesting(handle: secondHandle)
        let secondReader = try XCTUnwrap(optionalSecondReader)
        XCTAssertNotEqual(secondHandle, firstHandle)

        await session.closeTransport(cause: "test_close_with_replacement_joined_last")
        do {
            try await awaitWithTimeout("replacement ECHO fails with closed transport") { try await second.value }
            XCTFail("closing the transport must fail the pending replacement ECHO")
        } catch SMBTransportError.connectionClosed {
        }
        let bothExitClock = ManualSMBSleeper()
        try await awaitWithTimeout("both old and replacement readers reach their exit gates") {
            try await exitGate.waitForCount(
                2,
                timeout: .seconds(1),
                sleeper: { try await bothExitClock.sleep(for: $0) }
            )
        }

        let joinSnapshot = SMBContinuationCountBarrier()
        let snapshotCount = LockedCounter()
        await session.setReaderTaskJoinSnapshotHookForTesting { count in
            if count == 2 { snapshotCount.increment() }
            joinSnapshot.signal()
        }
        // firstReader.value completing does not prove the close task has moved past its join
        // of that Task, so the absence check below waits for close to report that it is now
        // awaiting the replacement.
        let awaitingReplacement = SMBContinuationCountBarrier()
        await session.setReaderTaskJoinWillAwaitHookForTesting { handle in
            if handle == secondHandle { awaitingReplacement.signal() }
        }
        let closeCompleted = SMBContinuationCountBarrier()
        let closing = Task {
            await session.closeTransportAndWait(cause: "test_join_replacement_after_old")
            closeCompleted.signal()
        }
        let snapshotClock = ManualSMBSleeper()
        try await awaitWithTimeout("shutdown snapshots both reader tasks in symmetric case") {
            try await joinSnapshot.waitForCount(
                1,
                timeout: .seconds(1),
                sleeper: { try await snapshotClock.sleep(for: $0) }
            )
        }
        XCTAssertEqual(snapshotCount.value, 1, "shutdown must snapshot both readers")

        let closeWaitClock = ManualSMBSleeper()
        let closeWait = Task {
            try await closeCompleted.waitForCount(
                1,
                timeout: .seconds(1),
                sleeper: { try await closeWaitClock.sleep(for: $0) }
            )
        }
        let timerGuardClock = ManualSMBSleeper()
        try await awaitWithTimeout("install close-join guard for the replacement") {
            try await closeWaitClock.waitUntilCallCount(
                atLeast: 1,
                timeout: .seconds(1),
                sleeper: { try await timerGuardClock.sleep(for: $0) }
            )
        }

        exitGate.release(firstHandle)
        try await awaitWithTimeout("old reader exits while replacement remains gated") { await firstReader.value }
        let awaitingClock = ManualSMBSleeper()
        try await awaitWithTimeout("close begins awaiting the replacement reader") {
            try await awaitingReplacement.waitForCount(
                1,
                timeout: .seconds(1),
                sleeper: { try await awaitingClock.sleep(for: $0) }
            )
        }
        closeWaitClock.fireNext()
        do {
            try await awaitWithTimeout("close still waits for the replacement reader") { try await closeWait.value }
            XCTFail("closeTransportAndWait returned while only the replacement reader was held")
        } catch is SMBContinuationWaitTimedOut {
            // The old reader exited; the replacement remains in the close join set.
        }

        exitGate.release(secondHandle)
        try await awaitWithTimeout("replacement reader exits after its gate opens") { await secondReader.value }
        try await awaitWithTimeout("shutdown joins the replacement reader") { await closing.value }
        let taskCountAfterClose = await session.readerTaskCountForTesting()
        XCTAssertEqual(taskCountAfterClose, 0)
        XCTAssertEqual(transport.activeReceiveCount, 0)
        XCTAssertEqual(transport.closeCount, 1)
        await session.setReaderTaskExitHookForTesting(nil)
        await session.setReaderTaskJoinSnapshotHookForTesting(nil)
        await session.setReaderTaskJoinWillAwaitHookForTesting(nil)
    }

    func testConnectionSlotRejectsCandidatePublishedAfterClose() {
        let slot = SMBTransportConnectionSlot<TestTransportResource>()
        let candidate = TestTransportResource()

        XCTAssertNil(slot.close())
        XCTAssertFalse(slot.install(candidate))
        XCTAssertNil(slot.value)
        XCTAssertNil(slot.close(), "close is idempotent")
    }

    func testRetiredPendingFullSendDoesNotStartAnIdleReceive() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 1
        )
        let retiredPending = Task {
            try await session.parkPendingForTesting(messageId: 0x77, command: SMB2Commands.echo)
        }
        try await awaitWithTimeout("pending record installed for retired-send model") {
            await session.waitForPendingCountForTesting(atLeast: 1)
        }
        await session.failPendingResponseForTesting(messageId: 0x77)
        do {
            try await awaitWithTimeout("retired pending continuation") { try await retiredPending.value }
            XCTFail("retired pending record should resume its waiter")
        } catch is CancellationError {
        }

        await session.sendDidSucceedForTesting(messageId: 0x77)
        let readerRunningBeforeClose = await session.receiveLoopRunningForTesting()
        XCTAssertFalse(readerRunningBeforeClose, "a send with no remaining wire response must leave the reader dormant")
        await session.closeTransportAndWait(cause: "test_retired_pending_send_bootstrap_join")
        let readerTaskCountAfterClose = await session.readerTaskCountForTesting()
        XCTAssertEqual(readerTaskCountAfterClose, 0)
        XCTAssertEqual(transport.receiveCount, 0, "idle completion must not enter transport.receive")
    }

    func testUnsentResponseIsDiscardedAndReaderRemainsSingle() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 1
        )
        defer { transport.close() }

        let requestB = Task {
            try await session.parkPendingForTesting(messageId: 0xB0, command: SMB2Commands.echo)
        }
        let requestC = Task {
            try await session.parkPendingForTesting(messageId: 0xC0, command: SMB2Commands.echo)
        }
        try await awaitWithTimeout("both unsent ECHOs are registered") {
            await session.waitForPendingCountForTesting(atLeast: 2)
        }
        try await session.dispatchReceivedPacketForTesting(smb2EchoResponse(messageId: 0xB0))

        let taskCountAfterBootstrap = await session.sendDidSucceedInOrderForTesting([0xB0, 0xC0])
        XCTAssertEqual(taskCountAfterBootstrap, 1, "both sent requests share one reader")
        let pendingAfterBootstrap = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterBootstrap, 2, "the discarded response is not replayed after send completion")

        let receiveClock = ManualSMBSleeper()
        try await awaitWithTimeout("single reader waits for C's final") {
            try await transport.waitUntilReceiveIsBlocked(
                timeout: .seconds(1),
                sleeper: { try await receiveClock.sleep(for: $0) }
            )
        }
        XCTAssertEqual(
            transport.maxConcurrentReceiveCount,
            1,
            "send completion and orphan replay must never leave two readers in transport.receive"
        )
        let optionalCurrentHandle = await session.readerHandleForTesting()
        let currentHandle = try XCTUnwrap(optionalCurrentHandle)
        let optionalCurrentReader = await session.readerTaskForTesting(handle: currentHandle)
        let currentReader = try XCTUnwrap(optionalCurrentReader)
        transport.enqueueInbound(try framed([
            smb2EchoResponse(messageId: 0xB0),
            smb2EchoResponse(messageId: 0xC0)
        ]))
        try await awaitWithTimeout("fresh B and C finals are delivered by the sole reader") {
            _ = try await requestB.value
            _ = try await requestC.value
        }
        try await awaitWithTimeout("sole reader becomes dormant after both finals") { await currentReader.value }
        XCTAssertEqual(transport.maxConcurrentReceiveCount, 1)
        await session.closeTransportAndWait(cause: "test_orphan_replay_reader_join")
    }

    func testStaleCallbacksCannotMutateAClosedGeneration() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 1
        )
        await session.closeTransportAndWait(cause: "test_stale_callback_setup_close")

        // A terminal wire makes the pending-count helper return before this Task registers.
        // Synchronize on the insertion callback so the stale callbacks have a record to test.
        let registration = POSIXAsyncCounter()
        let responseWaiter = Task {
            try await session.parkPendingForTesting(
                messageId: 0x88,
                command: SMB2Commands.echo,
                sent: true,
                onRegistered: { registration.increment() }
            )
        }
        try await awaitWithTimeout("sent record installed behind terminal fence") {
            await registration.wait(until: 1)
        }
        try await session.dispatchReceivedPacketForTesting(smb2EchoResponse(messageId: 0x88))
        let pendingAfterStaleReceive = await session.wirePendingRecordCountForTesting()
        XCTAssertEqual(pendingAfterStaleReceive, 1, "a stale receive cannot remove a terminal-generation record")
        if let handle = await session.readerHandleForTesting() {
            await session.readerDidExitForTesting(
                generation: 1,
                handle: handle,
                error: SMBTransportError.socketFailure("stale reader completion")
            )
        } else {
            await session.readerDidExitForTesting(
                generation: 1,
                handle: UUID(),
                error: SMBTransportError.socketFailure("stale reader completion")
            )
        }
        let pendingAfterStaleReaderExit = await session.wirePendingRecordCountForTesting()
        XCTAssertEqual(pendingAfterStaleReaderExit, 1, "a stale reader exit cannot remove a terminal-generation record")
        await session.sendDidSucceedForTesting(messageId: 0x88)
        let pendingAfterStaleSend = await session.wirePendingRecordCountForTesting()
        XCTAssertEqual(pendingAfterStaleSend, 1, "a stale send completion cannot remove a terminal-generation record")

        let pending = await session.wirePendingRecordCountForTesting()
        let readerRunning = await session.receiveLoopRunningForTesting()
        let readerTask = await session.readerTaskForTesting()
        XCTAssertEqual(pending, 1)
        XCTAssertFalse(readerRunning)
        XCTAssertNil(readerTask)
        XCTAssertEqual(transport.receiveCount, 0)

        await session.failPendingResponseForTesting(messageId: 0x88)
        do {
            try await awaitWithTimeout("stale callback waiter cleanup") { try await responseWaiter.value }
            XCTFail("the stale frame must not complete a terminal-generation request")
        } catch is CancellationError {
        }
    }

    func testRequestTimerCannotMutateAClosedGeneration() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 1
        )
        await session.closeTransportAndWait(cause: "test_stale_timer_setup_close")

        let messageId: UInt64 = 0x89
        // A terminal wire makes the pending-count helper return before this Task registers
        // (same race as testStaleCallbacksCannotMutateAClosedGeneration). Wait for insertion.
        let registration = POSIXAsyncCounter()
        let pending = Task {
            try await session.parkPendingForTesting(
                messageId: messageId,
                command: SMB2Commands.echo,
                sent: true,
                onRegistered: { registration.increment() }
            )
        }
        try await awaitWithTimeout("terminal-generation test record installed") {
            await registration.wait(until: 1)
        }
        let identity = UUID()
        await session.setRequestTimeoutIdentityForTesting(messageId: messageId, identity: identity)
        await session.requestDidTimeOutForTesting(
            messageId: messageId,
            command: SMB2Commands.echo,
            generation: 1,
            identity: identity
        )

        let pendingAfterStaleTimer = await session.wirePendingRecordCountForTesting()
        XCTAssertEqual(pendingAfterStaleTimer, 1, "a timer from a terminal generation cannot retire a record")
        await session.failPendingResponseForTesting(messageId: messageId)
        do {
            try await awaitWithTimeout("terminal-generation timer fixture drains") { try await pending.value }
            XCTFail("fixture record should be released")
        } catch is CancellationError {
        }
    }

    func testWrongReaderCompletionHandleIsIgnoredAndStoppingHandleIsAcknowledged() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 1
        )
        let echo = Task { try await session.echo() }
        try await awaitWithTimeout("ECHO send starts the reader") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let actualHandle = await session.readerHandleForTesting()
        XCTAssertNotNil(actualHandle)
        await session.readerDidExitForTesting(
            generation: 1,
            handle: UUID(),
            error: SMBTransportError.socketFailure("wrong handle")
        )
        let readerStillRunning = await session.receiveLoopRunningForTesting()
        XCTAssertTrue(readerStillRunning)
        XCTAssertEqual(transport.closeCount, 0)

        let request = try XCTUnwrap(try unframed(transport.outbound).first)
        let messageId = try SMB2Header.decode(request).messageId
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: messageId)]))
        try await awaitWithTimeout("ECHO after stale completion") { try await echo.value }
        await session.closeTransportAndWait(cause: "test_reader_ack_join")
        let stoppedHandle = await session.readerHandleForTesting()
        XCTAssertNil(stoppedHandle, "the matching stop acknowledgement clears the handle")
    }

    func testCloseWhileCreditGrantHookIsSuspendedPreservesAcceptedFinal() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 1
        )
        let grantGate = SMBContinuationAsyncGate()
        let gateClock = ManualSMBSleeper()
        let hookEntered = SMBContinuationCountBarrier()
        await session.setCreditGrantAfterAwaitHookForTesting {
            hookEntered.signal()
            try? await grantGate.suspend(
                timeout: .seconds(2),
                sleeper: { try await gateClock.sleep(for: $0) }
            )
        }
        let echo = Task { try await session.echo() }
        try await awaitWithTimeout("ECHO sent before suspended grant") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let request = try XCTUnwrap(try unframed(transport.outbound).first)
        let messageId = try SMB2Header.decode(request).messageId
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: messageId)]))
        let eventClock = ManualSMBSleeper()
        try await awaitWithTimeout("credit grant reached the injected await") {
            try await hookEntered.waitForCount(
                1,
                timeout: .seconds(1),
                sleeper: { try await eventClock.sleep(for: $0) }
            )
        }
        try await awaitWithTimeout("accepted ECHO completes while credit acknowledgement is paused") {
            try await echo.value
        }

        await session.closeTransport(cause: "test_close_during_credit_ack")
        grantGate.release()
        await session.closeTransportAndWait(cause: "test_credit_ack_post_close_join")
        let dispatchCount = await session.receivedPacketDispatchCountForTesting()
        let pending = await session.pendingCountForTesting()
        XCTAssertEqual(dispatchCount, 1, "final acceptance precedes the delayed credit acknowledgement")
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(transport.closeCount, 1)
        await session.setCreditGrantAfterAwaitHookForTesting(nil)
        grantGate.reset()
        hookEntered.reset()
    }

    func testReaderDropsRemainingFramesAfterGenerationChanges() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 2
        )
        let grantGate = SMBContinuationAsyncGate()
        let gateClock = ManualSMBSleeper()
        let hookEntered = SMBContinuationCountBarrier()
        let hookCount = LockedCounter()
        await session.setCreditGrantAfterAwaitHookForTesting {
            hookCount.increment()
            if hookCount.value == 2 {
                hookEntered.signal()
                try? await grantGate.suspend(
                    timeout: .seconds(2),
                    sleeper: { try await gateClock.sleep(for: $0) }
                )
            }
        }

        let firstEcho = Task { try await session.echo() }
        try await awaitWithTimeout("first ECHO sent before generation test") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let firstRequest = try XCTUnwrap(try unframed(transport.outbound).first)
        let firstMessageId = try SMB2Header.decode(firstRequest).messageId
        let secondEcho = Task { try await session.echo() }
        try await awaitWithTimeout("second ECHO sent before generation test") {
            await session.waitForRequestSentCountForTesting(atLeast: 2)
        }
        let secondRequest = try XCTUnwrap(try unframed(transport.outbound).last)
        let secondMessageId = try SMB2Header.decode(secondRequest).messageId
        transport.enqueueInbound(try framed([
            smb2EchoResponse(messageId: firstMessageId),
            smb2EchoResponse(messageId: secondMessageId),
            smb2EchoResponse(messageId: 0x2222)
        ]))

        let eventClock = ManualSMBSleeper()
        try await awaitWithTimeout("second accepted response reached the suspended credit grant") {
            try await hookEntered.waitForCount(
                1,
                timeout: .seconds(1),
                sleeper: { try await eventClock.sleep(for: $0) }
            )
        }
        try await awaitWithTimeout("first frame was processed before the generation changed") {
            try await firstEcho.value
        }
        try await awaitWithTimeout("second final completes before its credit acknowledgement") {
            try await secondEcho.value
        }
        let dispatchCountBeforeClose = await session.receivedPacketDispatchCountForTesting()
        XCTAssertEqual(dispatchCountBeforeClose, 2)

        await session.closeTransport(cause: "test_close_during_reader_generation")
        grantGate.release()
        await session.closeTransportAndWait(cause: "test_reader_generation_join")
        XCTAssertEqual(hookCount.value, 2, "the third frame must not start credit processing")
        let dispatchCountAfterClose = await session.receivedPacketDispatchCountForTesting()
        XCTAssertEqual(dispatchCountAfterClose, 2)
        XCTAssertEqual(transport.closeCount, 1)
        await session.setCreditGrantAfterAwaitHookForTesting(nil)
        grantGate.reset()
        hookEntered.reset()
    }

    func testStaleFrameGenerationCannotGrantCreditDispatchOrQueueOrphan() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 2
        )
        defer { transport.close() }

        let activeRequest = Task {
            try await session.parkPendingForTesting(messageId: 0x140, command: SMB2Commands.echo)
        }
        try await awaitWithTimeout("generation 1 request is registered") {
            await session.waitForPendingCountForTesting(atLeast: 1)
        }
        await session.sendDidSucceedForTesting(messageId: 0x140, generation: 1)
        let receiveClock = ManualSMBSleeper()
        try await awaitWithTimeout("generation 1 reader becomes active") {
            try await transport.waitUntilReceiveIsBlocked(
                timeout: .seconds(1),
                sleeper: { try await receiveClock.sleep(for: $0) }
            )
        }

        let creditBefore = await session.creditBalanceForTesting()
        let dispatchBefore = await session.receivedPacketDispatchCountForTesting()
        let staleFrame = try smb2EchoResponse(messageId: 0x240, credits: 7)
        let shouldContinue = try await session.processRawFrameForTesting(
            staleFrame,
            generation: 2,
            handle: UUID()
        )
        XCTAssertFalse(shouldContinue, "generation 2 frame must be fenced from active generation 1")

        let creditAfter = await session.creditBalanceForTesting()
        let dispatchAfter = await session.receivedPacketDispatchCountForTesting()
        XCTAssertEqual(creditAfter, creditBefore, "stale frame credits must not change the window")
        XCTAssertEqual(dispatchAfter, dispatchBefore, "stale frame must not reach response dispatch")

        await session.closeTransportAndWait(cause: "test_stale_frame_generation_join")
        do {
            try await awaitWithTimeout("generation test pending request closes") { try await activeRequest.value }
            XCTFail("close should fail the active generation 1 request")
        } catch SMBTransportError.connectionClosed {
        }
    }

    func testSessionCloseReclaimsTransportPublishedAfterConnectClose() async throws {
        let transport = LateConnectPublicationTransport()
        defer { transport.resetConnectGate() }
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 1
        )
        let enteredClock = ManualSMBSleeper()
        let connecting = Task { try await session.connect() }
        try await smbIssue102AwaitWithTimeout("transport connect entered") {
            try await transport.connectEntered.waitForCount(
                1,
                timeout: .seconds(1),
                sleeper: { try await enteredClock.sleep(for: $0) }
            )
        }

        let closing = Task {
            await session.closeTransportAndWait(cause: "test_connect_close_publication_race")
            return transport.closeCount
        }
        let closeClock = ManualSMBSleeper()
        try await smbIssue102AwaitWithTimeout("session closed transport before candidate publication") {
            try await transport.closeObserved.waitForCount(
                1,
                timeout: .seconds(1),
                sleeper: { try await closeClock.sleep(for: $0) }
            )
        }
        transport.releaseConnect()
        do {
            try await smbIssue102AwaitWithTimeout("stale connect fails after close") { try await connecting.value }
            XCTFail("close must prevent the session from continuing after connect")
        } catch SMBTransportError.connectionClosed {
            // Expected: the stale connect completion is rejected and closes its candidate.
        }
        let closeCountWhenCloseReturned = try await smbIssue102AwaitWithTimeout("close joins connect and late candidate cleanup") {
            await closing.value
        }

        XCTAssertEqual(closeCountWhenCloseReturned, 2, "close returned before the connect had closed its late candidate")
        XCTAssertTrue(transport.publishedAfterClose)
        XCTAssertFalse(transport.resourceIsOpen)
        XCTAssertEqual(transport.closeCount, 2, "the late candidate is re-closed after connect unwinds")
        let terminal = await session.isTransportClosedForTesting()
        XCTAssertTrue(terminal)
    }

    func testIdleEOFIsObservedOnlyWhenTheNextRequestStartsAReader() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 1
        )
        let clock = ManualSMBSleeper()
        let echo = Task { try await session.echo() }
        try await awaitWithTimeout("reader started") {
            try await transport.waitForReceiveCount(
                atLeast: 1,
                timeout: .seconds(1),
                sleeper: { try await clock.sleep(for: $0) }
            )
        }
        let request = try XCTUnwrap(try unframed(transport.outbound).first)
        let messageId = try SMB2Header.decode(request).messageId
        let optionalReaderHandle = await session.readerHandleForTesting()
        let readerHandle = try XCTUnwrap(optionalReaderHandle)
        let optionalReader = await session.readerTaskForTesting(handle: readerHandle)
        let reader = try XCTUnwrap(optionalReader)
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: messageId)]))
        try await awaitWithTimeout("ECHO response before idle EOF") { try await echo.value }
        try await awaitWithTimeout("reader stops at pending zero") { await reader.value }
        XCTAssertEqual(transport.receiveCount, 2)
        let readerRunningAtIdle = await session.receiveLoopRunningForTesting()
        let isClosedAtIdle = await session.isTransportClosedForTesting()
        XCTAssertFalse(readerRunningAtIdle)
        XCTAssertFalse(isClosedAtIdle)
        XCTAssertEqual(transport.closeCount, 0)

        transport.finishInput()
        let nextEcho = Task { try await session.echo() }
        do {
            try await awaitWithTimeout("EOF after the next send") { try await nextEcho.value }
            XCTFail("the next demand should observe the finished transport")
        } catch SMBTransportError.connectionClosed {
        }
        let isClosed = await session.isTransportClosedForTesting()
        let readerRunning = await session.receiveLoopRunningForTesting()
        XCTAssertTrue(isClosed)
        XCTAssertFalse(readerRunning)
        XCTAssertEqual(transport.closeCount, 1)
        await session.closeTransportAndWait(cause: "test_idle_eof_join")
    }

    func testControlledReceiveWaitersTimeoutCancelAndResetDrain() async throws {
        let transport = ControlledReceiveTransport()
        let timeoutClock = ManualSMBSleeper()
        let timedWait = Task {
            try await transport.waitForReceiveCount(
                atLeast: 1,
                timeout: .seconds(1),
                sleeper: { try await timeoutClock.sleep(for: $0) }
            )
        }
        try await timeoutClock.waitUntilCallCount(atLeast: 1)
        timeoutClock.fireNext()
        do {
            try await awaitWithTimeout("event waiter injected timeout") { try await timedWait.value }
            XCTFail("event wait should time out")
        } catch is SMBTestEventWaitTimedOut {
        }

        let outboundTimeoutClock = ManualSMBSleeper()
        let outboundTimedWait = Task {
            try await transport.waitForOutboundFrameCount(
                atLeast: 1,
                timeout: .seconds(1),
                sleeper: { try await outboundTimeoutClock.sleep(for: $0) }
            )
        }
        try await awaitWithTimeout("outbound frame timeout sleeper registration") {
            try await outboundTimeoutClock.waitUntilCallCount(atLeast: 1)
        }
        outboundTimeoutClock.fireNext()
        do {
            try await awaitWithTimeout("outbound frame waiter timeout") { try await outboundTimedWait.value }
            XCTFail("outbound frame event should time out")
        } catch is SMBTestEventWaitTimedOut {
        }

        let outboundCancelClock = ManualSMBSleeper()
        let outboundCancelledWait = Task {
            try await transport.waitForOutboundFrameCount(
                atLeast: 2,
                timeout: .seconds(1),
                sleeper: { try await outboundCancelClock.sleep(for: $0) }
            )
        }
        try await awaitWithTimeout("outbound frame cancellation sleeper registration") {
            try await outboundCancelClock.waitUntilCallCount(atLeast: 1)
        }
        outboundCancelledWait.cancel()
        do {
            try await awaitWithTimeout("outbound frame waiter cancellation") {
                try await outboundCancelledWait.value
            }
            XCTFail("cancelled outbound frame wait should throw")
        } catch is CancellationError {
        }

        let cancelClock = ManualSMBSleeper()
        let cancelledWait = Task {
            try await transport.waitForReceiveCount(
                atLeast: 2,
                timeout: .seconds(1),
                sleeper: { try await cancelClock.sleep(for: $0) }
            )
        }
        try await cancelClock.waitUntilCallCount(atLeast: 1)
        cancelledWait.cancel()
        do {
            try await awaitWithTimeout("event waiter cancellation") { try await cancelledWait.value }
            XCTFail("cancelled event wait should throw")
        } catch is CancellationError {
        }

        let receiveBlockClock = ManualSMBSleeper()
        let receive = Task { try await transport.receive(maxLength: 4) }
        try await awaitWithTimeout("receive fixture blocked event") {
            try await transport.waitUntilReceiveIsBlocked(
                timeout: .seconds(1),
                sleeper: { try await receiveBlockClock.sleep(for: $0) }
            )
        }
        let resetClock = ManualSMBSleeper()
        let drainedWait = Task {
            try await transport.waitForReceiveCount(
                atLeast: Int.max,
                timeout: .seconds(1),
                sleeper: { try await resetClock.sleep(for: $0) }
            )
        }
        let outboundResetClock = ManualSMBSleeper()
        let outboundDrainedWait = Task {
            try await transport.waitForOutboundFrameCount(
                atLeast: Int.max,
                timeout: .seconds(1),
                sleeper: { try await outboundResetClock.sleep(for: $0) }
            )
        }
        try await resetClock.waitUntilCallCount(atLeast: 1)
        try await awaitWithTimeout("outbound reset waiter sleeper registration") {
            try await outboundResetClock.waitUntilCallCount(atLeast: 1)
        }
        transport.reset()
        do {
            _ = try await awaitWithTimeout("reset drains receive") { try await receive.value }
            XCTFail("reset receive should be cancelled")
        } catch is CancellationError {
        }
        do {
            try await awaitWithTimeout("reset drains outbound event waiter") {
                try await outboundDrainedWait.value
            }
            XCTFail("reset should drain outbound frame waiter")
        } catch is CancellationError {
        }
        do {
            try await awaitWithTimeout("reset drains event waiter") { try await drainedWait.value }
            XCTFail("reset event waiter should be cancelled")
        } catch is CancellationError {
        }
        XCTAssertEqual(transport.activeReceiveCount, 0)
        XCTAssertEqual(transport.receiveCount, 0)
    }

    func testManualSleeperResetDrainsSleepAndCallCountWaiters() async throws {
        let clock = ManualSMBSleeper()
        let sleep = Task { try await clock.sleep(for: .seconds(1)) }
        let countEventClock = ManualSMBSleeper()
        try await clock.waitUntilCallCount(
            atLeast: 1,
            timeout: .seconds(1),
            sleeper: { try await countEventClock.sleep(for: $0) }
        )

        let timeoutClock = ManualSMBSleeper()
        let timeoutStarted = SMBContinuationCountBarrier()
        let countWait = Task {
            try await clock.waitUntilCallCount(
                atLeast: 2,
                timeout: .seconds(1),
                sleeper: { duration in
                    timeoutStarted.signal()
                    try await timeoutClock.sleep(for: duration)
                }
            )
        }
        let eventWaitClock = ManualSMBSleeper()
        try await awaitWithTimeout("manual sleeper count timeout starts") {
            try await timeoutStarted.waitForCount(
                1,
                timeout: .seconds(1),
                sleeper: { try await eventWaitClock.sleep(for: $0) }
            )
        }

        clock.reset()
        do {
            try await awaitWithTimeout("manual sleeper reset cancels time wait") { try await sleep.value }
            XCTFail("reset should cancel a parked sleep")
        } catch is CancellationError {
        }
        do {
            try await awaitWithTimeout("manual sleeper reset drains count waiter") { try await countWait.value }
            XCTFail("reset should drain a parked call-count waiter")
        } catch is CancellationError {
        }
        timeoutStarted.reset()
        eventWaitClock.reset()
    }

    func testAsyncBarrierTimeoutCancellationAndResetDrain() async throws {
        let gate = SMBContinuationAsyncGate()
        let timeoutClock = ManualSMBSleeper()
        let timeoutWait = Task {
            try await gate.suspend(
                timeout: .seconds(1),
                sleeper: { try await timeoutClock.sleep(for: $0) }
            )
        }
        let eventClock = ManualSMBSleeper()
        try await gate.waitUntilSuspended(
            timeout: .seconds(1),
            sleeper: { try await eventClock.sleep(for: $0) }
        )
        try await timeoutClock.waitUntilCallCount(atLeast: 1)
        timeoutClock.fireNext()
        do {
            try await awaitWithTimeout("barrier injected timeout") { try await timeoutWait.value }
            XCTFail("barrier timeout should fail")
        } catch is SMBContinuationWaitTimedOut {
        }
        XCTAssertEqual(gate.waiterCount, 0)

        let cancelClock = ManualSMBSleeper()
        let cancelled = Task {
            try await gate.suspend(
                timeout: .seconds(1),
                sleeper: { try await cancelClock.sleep(for: $0) }
            )
        }
        try await gate.waitUntilSuspended(
            timeout: .seconds(1),
            sleeper: { try await eventClock.sleep(for: $0) }
        )
        cancelled.cancel()
        do {
            try await awaitWithTimeout("barrier cancellation") { try await cancelled.value }
            XCTFail("cancelled barrier should throw")
        } catch is CancellationError {
        }
        XCTAssertEqual(gate.waiterCount, 0)

        let resetClock = ManualSMBSleeper()
        let drained = Task {
            try await gate.suspend(
                timeout: .seconds(1),
                sleeper: { try await resetClock.sleep(for: $0) }
            )
        }
        try await gate.waitUntilSuspended(
            timeout: .seconds(1),
            sleeper: { try await eventClock.sleep(for: $0) }
        )
        gate.reset()
        do {
            try await awaitWithTimeout("barrier reset drain") { try await drained.value }
            XCTFail("reset should drain the barrier waiter")
        } catch is CancellationError {
        }
        XCTAssertEqual(gate.waiterCount, 0)
    }

    func testCreditWaiterProgressesThroughTheResidentReader() async throws {
        let transport = ControlledReceiveTransport()
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 2
        )
        let first = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 131_072)
        }
        try await awaitWithTimeout("first request sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let second = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 131_072, length: 131_072)
        }
        try await awaitWithTimeout("second request parked on credit") {
            await session.waitForCreditWaiterCountForTesting(atLeast: 1)
        }
        XCTAssertEqual(transport.sendAttemptCount, 1)

        let firstRequest = try XCTUnwrap(try unframed(transport.outbound).first)
        let firstHeader = try SMB2Header.decode(firstRequest)
        XCTAssertEqual(firstHeader.command, SMB2Commands.read)
        XCTAssertEqual(firstHeader.creditCharge, 2)
        XCTAssertEqual(readUInt32LE(firstRequest, at: 68), 131_072)
        transport.enqueueInbound(try framed([
            smb2ReadResponse([0x41], messageId: firstHeader.messageId, treeId: 0x3344, credits: 1)
        ]))
        try await awaitWithTimeout("grant releases second request") {
            await session.waitForRequestSentCountForTesting(atLeast: 2)
        }
        let requests = try unframed(transport.outbound).filter {
            try SMB2Header.decode($0).command == SMB2Commands.read
        }
        let secondRequest = try XCTUnwrap(requests.last)
        let secondHeader = try SMB2Header.decode(secondRequest)
        XCTAssertEqual(secondHeader.creditCharge, 1, "the queued READ is resized to the one granted credit")
        XCTAssertEqual(readUInt32LE(secondRequest, at: 68), UInt32(SMB2Credit.unitSize))
        transport.enqueueInbound(try framed([
            smb2ReadResponse([0x42], messageId: secondHeader.messageId, treeId: 0x3344, credits: 1)
        ]))
        _ = try await awaitWithTimeout("first READ completes") { try await first.value }
        _ = try await awaitWithTimeout("second READ completes") { try await second.value }
        let pendingCount = await session.pendingCountForTesting()
        XCTAssertEqual(pendingCount, 0)
        XCTAssertEqual(transport.maxConcurrentReceiveCount, 1)
        await session.closeTransportAndWait(cause: "test_credit_progress_reader_join")
    }

    func testSendingResponsesAreFIFOBufferedAndCreditIsNotGrantedTwice() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 2
        )
        let clock = ManualSMBSleeper()

        let first = Task { try await session.echo() }
        try await awaitWithTimeout("first ECHO sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let firstID = try SMB2Header.decode(try XCTUnwrap(try unframed(transport.outbound).first)).messageId
        transport.blockNextSend()
        let second = Task { try await session.echo() }
        try await awaitWithTimeout("second ECHO send blocks") {
            try await transport.waitForBlockedSendCount(
                // The attempt counter is signalled before the blocked bytes are stored; wait for the
                // blocked send itself so firstBlockedSendBytes is set.
                atLeast: 1,
                timeout: .seconds(1),
                sleeper: { try await clock.sleep(for: $0) }
            )
        }
        let blockedSend = try XCTUnwrap(transport.firstBlockedSendBytes)
        let secondID = try SMB2Header.decode(Array(blockedSend.dropFirst(4))).messageId
        let asyncId: UInt64 = 0x1234_5678
        var asyncFinal = try SMB2Header.asyncHeader(
            command: SMB2Commands.echo,
            credits: 0,
            messageId: secondID,
            asyncId: asyncId
        ).encode()
        asyncFinal.append(contentsOf: [4, 0, 0, 0])
        transport.enqueueInbound(try framed([
            try smb2AsyncPendingResponse(
                command: SMB2Commands.echo,
                messageId: secondID,
                asyncId: asyncId,
                credits: 1
            ),
            asyncFinal,
            smb2EchoResponse(messageId: firstID)
        ]))
        try await awaitWithTimeout("pre-send interim, final and in-flight response reach the reader") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 3)
        }
        _ = try await awaitWithTimeout("first ECHO completes while the second send remains blocked") {
            try await first.value
        }
        let pendingBeforeSendCompletion = await session.pendingCountForTesting()
        let asyncIdBeforeSendCompletion = await session.pendingAsyncIdForTesting(messageId: secondID)
        let finalSeenBeforeSendCompletion = await session.pendingFinalSeenForTesting(messageId: secondID)
        let callerResumedBeforeSendCompletion = await session.pendingContinuationResumedForTesting(messageId: secondID)
        XCTAssertEqual(pendingBeforeSendCompletion, 1, "response is gated until full-send completion")
        XCTAssertEqual(asyncIdBeforeSendCompletion, asyncId, "STATUS_PENDING correlation is committed while sending")
        XCTAssertTrue(finalSeenBeforeSendCompletion, "the final is accepted while sending")
        XCTAssertFalse(callerResumedBeforeSendCompletion, "the caller gate stays closed until full-send completion")

        transport.releaseBlockedSend()
        try await awaitWithTimeout("accepted ECHO final releases after send completion") { try await second.value }
        let pendingAfterReplay = await session.pendingCountForTesting()
        let creditBalance = await session.creditBalanceForTesting()
        let grantReceiptCount = await session.creditGrantReceiptCountForTesting()
        XCTAssertEqual(pendingAfterReplay, 0)
        XCTAssertEqual(creditBalance, 2, "the two interim grants are applied once; the legal async final grants zero")
        XCTAssertEqual(grantReceiptCount, 3, "each accepted slice grants once, including the zero-credit final")
        await session.closeTransportAndWait(cause: "test_fifo_orphan_reader_join")
    }

    func testUnknownPreSendResponsesDoNotOverflowOrReplay() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 2
        )
        let firstEcho = Task { try await session.echo() }
        let clock = ManualSMBSleeper()
        try await awaitWithTimeout("first ECHO is sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let firstID = try SMB2Header.decode(try XCTUnwrap(try unframed(transport.outbound).first)).messageId
        transport.blockNextSend()
        let blockedEcho = Task { try await session.echo() }
        defer { blockedEcho.cancel() }
        try await awaitWithTimeout("second ECHO is blocked before send completion") {
            try await transport.waitForBlockedSendCount(
                // The attempt counter is signalled before the blocked bytes are stored; wait for the
                // blocked send itself so firstBlockedSendBytes is set.
                atLeast: 1,
                timeout: .seconds(1),
                sleeper: { try await clock.sleep(for: $0) }
            )
        }
        let blockedSend = try XCTUnwrap(transport.firstBlockedSendBytes)
        let messageId = try SMB2Header.decode(Array(blockedSend.dropFirst(4))).messageId
        let unknownMessageId = messageId &+ 1_000
        let unknownFrames = try (0..<65).map { _ in
            try DirectTCPFraming.frame(smb2EchoResponse(messageId: unknownMessageId))
        }.flatMap { $0 }
        transport.enqueueInbound(unknownFrames + (try DirectTCPFraming.frame(smb2EchoResponse(messageId: firstID))))
        try await awaitWithTimeout("first ECHO completes after unsolicited frames are discarded") {
            try await firstEcho.value
        }
        let closedAfterUnknowns = await session.isTransportClosedForTesting()
        let balanceAfterFirst = await session.creditBalanceForTesting()
        let grantsAfterFirst = await session.creditGrantReceiptCountForTesting()
        XCTAssertFalse(closedAfterUnknowns, "unknown MessageIds do not overflow or close the wire")
        XCTAssertEqual(balanceAfterFirst, 1, "only the known first response grants a credit")
        XCTAssertEqual(grantsAfterFirst, 1, "unknown response credits are discarded")

        transport.releaseBlockedSend()
        try await awaitWithTimeout("second ECHO completes its send") {
            await session.waitForRequestSentCountForTesting(atLeast: 2)
        }
        transport.enqueueInbound(try DirectTCPFraming.frame(smb2EchoResponse(messageId: messageId)))
        try await awaitWithTimeout("second ECHO receives a fresh response") { try await blockedEcho.value }
        let balanceAfterSecond = await session.creditBalanceForTesting()
        let grantsAfterSecond = await session.creditGrantReceiptCountForTesting()
        XCTAssertEqual(balanceAfterSecond, 2)
        XCTAssertEqual(grantsAfterSecond, 2)
        await session.closeTransportAndWait(cause: "test_unknown_unsent_frames_join")
    }

    func testCloseDrainsBlockedCancelSendAfterOriginalResponseIsCancelled() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 1
        )
        let clock = ManualSMBSleeper()
        let echo = Task { try await session.echo() }
        try await awaitWithTimeout("ECHO full-send") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let echoRequest = try XCTUnwrap(try unframed(transport.outbound).first)
        let echoMessageId = try SMB2Header.decode(echoRequest).messageId
        try await awaitWithTimeout("reader receive begins") {
            try await transport.waitForReceiveCount(
                atLeast: 1,
                timeout: .seconds(1),
                sleeper: { try await clock.sleep(for: $0) }
            )
        }
        transport.blockNextSend()
        echo.cancel()
        do {
            try await awaitWithTimeout("cancelled ECHO caller") { try await echo.value }
            XCTFail("cancelled ECHO should throw CancellationError")
        } catch is CancellationError {
        }
        try await awaitWithTimeout("CANCEL send is registered as blocked") {
            try await transport.waitForBlockedSendCount(
                atLeast: 1,
                timeout: .seconds(1),
                sleeper: { try await clock.sleep(for: $0) }
            )
        }
        XCTAssertEqual(transport.blockedSendCount, 1, "the CANCEL send waiter returns only after blocked registration")

        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: echoMessageId)]))
        try await awaitWithTimeout("late final retires the cancellation record") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 1)
        }
        let retiredRecordCount = await session.wirePendingRecordCountForTesting()
        XCTAssertEqual(retiredRecordCount, 0, "the blocked CANCEL must outlive its pending record")

        await session.closeTransportAndWait(cause: "test_blocked_cancel_send_drain")
        XCTAssertEqual(transport.blockedSendCount, 0)
        let wireRecordCount = await session.wirePendingRecordCountForTesting()
        XCTAssertEqual(wireRecordCount, 0)
    }

    /// The final of a cancelled request arrives while its CANCEL is still being sent. When the CANCEL ends, the session must
    /// not cancel a receive in progress: the socket transports close the connection then, and the next request failed with
    /// `connectionClosed` (issue 319).
    func testFinalDuringTheCancelSendKeepsTheConnectionForTheNextRequest() async throws {
        let transport = ControlledReceiveTransport(closesOnReceiveCancel: true)
        let session = SMBSession(host: "test", port: 445, credential: .anonymous, transport: transport, initialCredits: 4)
        // Only a session past authentication sends through the sender loop, where the CANCEL holds the request.
        await session.installSenderLoopStateForTesting(sessionId: 1, firstMessageId: 300)
        let clock = ManualSMBSleeper()
        let cancelled = Task { try await session.echo() }
        try await awaitWithTimeout("first ECHO full-send") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let firstRequest = try XCTUnwrap(try unframed(transport.outbound).first)
        let firstMessageId = try SMB2Header.decode(firstRequest).messageId
        transport.blockNextSend()
        cancelled.cancel()
        do {
            try await awaitWithTimeout("cancelled ECHO caller") { try await cancelled.value }
            XCTFail("cancelled ECHO should throw CancellationError")
        } catch is CancellationError {
        }
        try await awaitWithTimeout("CANCEL send blocks") {
            try await transport.waitForBlockedSendCount(
                atLeast: 1, timeout: .seconds(1), sleeper: { try await clock.sleep(for: $0) }
            )
        }
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: firstMessageId)]))
        try await awaitWithTimeout("the final arrives during the CANCEL send") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 1)
        }
        let heldByTheCancelSend = await session.pendingFinalSeenForTesting(messageId: firstMessageId)
        XCTAssertTrue(heldByTheCancelSend, "the request is still pending although its final arrived")
        // A reader still in a receive here is cancelled when the CANCEL has been sent, and the transport closes.
        try await awaitWithTimeout("the reader stops: no response is awaited") {
            while await session.receiveLoopRunningForTesting() {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        transport.releaseBlockedSend()
        try await awaitWithTimeout("CANCEL is on the wire") {
            try await transport.waitForOutboundFrameCount(
                atLeast: 2, timeout: .seconds(1), sleeper: { try await clock.sleep(for: $0) }
            )
        }

        let next = Task { try await session.echo() }
        try await awaitWithTimeout("next ECHO full-send") {
            try await transport.waitForOutboundFrameCount(
                atLeast: 3, timeout: .seconds(1), sleeper: { try await clock.sleep(for: $0) }
            )
        }
        let nextRequest = try XCTUnwrap(try unframed(transport.outbound).last)
        let nextHeader = try SMB2Header.decode(nextRequest)
        XCTAssertEqual(nextHeader.command, SMB2Commands.echo)
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: nextHeader.messageId)]))
        try await awaitWithTimeout("next ECHO succeeds") { try await next.value }
        XCTAssertEqual(transport.closeCount, 0, "the connection stays open")
        await session.closeTransportAndWait(cause: "test_final_during_cancel_send")
    }

    /// Someone on the path sends the client's own signed ECHO back. Its signature verifies and its body has the size of an
    /// ECHO response, so only the missing SMB2_FLAGS_SERVER_TO_REDIR tells it from the server's answer (issue 322).
    func testASignedRequestSentBackToTheClientIsNotAResponse() async throws {
        let (transport, session, echo, _) = try await sendSignedEcho()
        transport.enqueueInbound(transport.outbound)
        do {
            try await awaitWithTimeout("ECHO ends") { try await echo.value }
            XCTFail("the ECHO succeeded although the server never answered")
        } catch SMBCodecError.invalidValue(let message) {
            XCTAssertTrue(message.contains("SMB2_FLAGS_SERVER_TO_REDIR"), message)
        }
        await session.closeTransportAndWait(cause: "test_reflected_request")
    }

    /// The answer to no request is discarded (MS-SMB2 3.2.5.1.2) before SMB2_FLAGS_SERVER_TO_REDIR is looked at.
    func testASignedMessageForNoRequestIsIgnoredWithoutTheResponseFlag() async throws {
        let (transport, session, echo, messageId) = try await sendSignedEcho()
        let unknown = try signedTestPacket(
            smb2EchoResponse(messageId: messageId + 100), algorithm: .aesCMAC, key: testSessionSigningKey, sender: .client
        )
        XCTAssertEqual(try SMB2Header.decode(unknown).flags & SMB2Flags.serverToRedir, 0)
        transport.enqueueInbound(try framed([unknown, serverSignedTestMessage(smb2EchoResponse(messageId: messageId))]))
        try await awaitWithTimeout("ECHO succeeds") { try await echo.value }
        await session.closeTransportAndWait(cause: "test_unknown_message_id")
    }

    /// Not the order of the specification, which discards the answer to no request (MS-SMB2 3.2.5.1.2) before its signature is
    /// checked (3.2.5.1.3). The reason is in docs/smb-protocol.md, 「署名した要求への応答」.
    func testAResponseForNoRequestWithAWrongSignatureEndsTheConnection() async throws {
        let (transport, session, echo, messageId) = try await sendSignedEcho()
        var unknown = try serverSignedTestMessage(smb2EchoResponse(messageId: messageId + 100))
        unknown[48] ^= 1
        transport.enqueueInbound(try framed([unknown, serverSignedTestMessage(smb2EchoResponse(messageId: messageId))]))
        do {
            try await awaitWithTimeout("ECHO ends") { try await echo.value }
            XCTFail("the connection went on after a message whose signature does not verify")
        } catch SMBCodecError.invalidValue(let message) {
            XCTAssertTrue(message.contains("signature verification failed"), message)
        }
        let closed = await session.isTransportClosedForTesting()
        XCTAssertTrue(closed)
        await session.closeTransportAndWait(cause: "test_unknown_message_id_wrong_signature")
    }

    func testASecondAnswerIsDiscardedBeforeItsSignatureIsChecked() async throws {
        let (transport, session, echo, messageId) = try await sendSignedEcho(initialCredits: 2)
        transport.blockNextSend()
        let answeredWhileSending = Task { try await session.echo() }
        let clock = ManualSMBSleeper()
        try await awaitWithTimeout("second ECHO send blocks") {
            try await transport.waitForBlockedSendCount(
                atLeast: 1, timeout: .seconds(1), sleeper: { try await clock.sleep(for: $0) }
            )
        }
        let request = Array(try XCTUnwrap(transport.firstBlockedSendBytes).dropFirst(4))
        let answer = try serverSignedTestMessage(smb2EchoResponse(messageId: SMB2Header.decode(request).messageId))
        var secondAnswer = answer
        secondAnswer[48] ^= 1
        transport.enqueueInbound(try framed([
            answer, secondAnswer, serverSignedTestMessage(smb2EchoResponse(messageId: messageId))
        ]))
        try await awaitWithTimeout("first ECHO succeeds") { try await echo.value }

        transport.releaseBlockedSend()
        try await awaitWithTimeout("second ECHO succeeds") { try await answeredWhileSending.value }
        XCTAssertEqual(transport.closeCount, 0)
        await session.closeTransportAndWait(cause: "test_second_answer_wrong_signature")
    }

    func testASecondAnswerToACancelledRequestIsDiscardedBeforeItsSignatureIsChecked() async throws {
        let (transport, session, cancelled, messageId) = try await sendSignedEcho(initialCredits: 4, pastAuthentication: true)
        let other = Task { try await session.echo() }
        try await awaitWithTimeout("other ECHO full-send") {
            await session.waitForRequestSentCountForTesting(atLeast: 2)
        }
        let otherRequest = try XCTUnwrap(try unframed(transport.outbound).last)
        let otherMessageId = try SMB2Header.decode(otherRequest).messageId
        transport.blockNextSend()
        cancelled.cancel()
        let clock = ManualSMBSleeper()
        try await awaitWithTimeout("CANCEL send blocks") {
            try await transport.waitForBlockedSendCount(
                atLeast: 1, timeout: .seconds(1), sleeper: { try await clock.sleep(for: $0) }
            )
        }
        let answer = try serverSignedTestMessage(smb2EchoResponse(messageId: messageId))
        var secondAnswer = answer
        secondAnswer[48] ^= 1
        transport.enqueueInbound(try framed([
            answer, secondAnswer, serverSignedTestMessage(smb2EchoResponse(messageId: otherMessageId))
        ]))
        try await awaitWithTimeout("other ECHO succeeds") { try await other.value }
        XCTAssertEqual(transport.closeCount, 0)

        transport.releaseBlockedSend()
        await session.closeTransportAndWait(cause: "test_second_answer_to_cancelled_request")
    }

    func testAMessageForTheReservedMessageIdOrAnOplockBreakIsDiscardedBeforeItsSignatureIsChecked() async throws {
        let (transport, session, echo, messageId) = try await sendSignedEcho()
        var reservedMessageId = try signedTestPacket(
            smb2EchoResponse(messageId: .max), algorithm: .aesCMAC, key: testSessionSigningKey, sender: .server
        )
        reservedMessageId[48] ^= 1
        var oplockBreak = try serverSignedTestMessage(
            SMB2Header(command: SMB2Commands.oplockBreak, messageId: messageId).encode() + [4, 0, 0, 0]
        )
        oplockBreak[48] ^= 1
        transport.enqueueInbound(try framed([
            reservedMessageId, oplockBreak, serverSignedTestMessage(smb2EchoResponse(messageId: messageId))
        ]))
        try await awaitWithTimeout("ECHO succeeds") { try await echo.value }
        XCTAssertEqual(transport.closeCount, 0)
        await session.closeTransportAndWait(cause: "test_notification_wrong_signature")
    }

    private func sendSignedEcho(initialCredits: UInt32 = 1, pastAuthentication: Bool = false) async throws -> (
        transport: ControlledReceiveTransport, session: SMBSession, echo: Task<Void, any Error>, messageId: UInt64
    ) {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server", port: 445, credential: SMBCredential(username: "user", password: "pass"),
            transport: transport, signingKey: testSessionSigningKey, initialCredits: initialCredits
        )
        if pastAuthentication {
            await session.installSenderLoopStateForTesting(sessionId: 1, firstMessageId: 300)
        }
        let echo = Task { try await session.echo() }
        try await awaitWithTimeout("ECHO full-send") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let request = try XCTUnwrap(try unframed(transport.outbound).first)
        return (transport, session, echo, try SMB2Header.decode(request).messageId)
    }

    func testOrdinaryCancellationTombstonesCloseOnTheSixtyFifth() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 1
        )
        let clock = ManualSMBSleeper()

        for index in 1...65 {
            let echo = Task { try await session.echo() }
            try await awaitWithTimeout("ECHO \(index) sent") {
                await session.waitForRequestSentCountForTesting(atLeast: index)
            }
            let request = try XCTUnwrap(try unframed(transport.outbound).last {
                try SMB2Header.decode($0).command == SMB2Commands.echo
            })
            let messageId = try SMB2Header.decode(request).messageId
            transport.enqueueInbound(try framed([
                try smb2AsyncPendingResponse(
                    command: SMB2Commands.echo,
                    messageId: messageId,
                    asyncId: UInt64(index),
                    credits: 1
                )
            ]))
            try await awaitWithTimeout("ECHO \(index) interim dispatch") {
                await session.waitForReceivedPacketDispatchCountForTesting(atLeast: index)
            }
            echo.cancel()
            do {
                try await awaitWithTimeout("cancelled ECHO \(index)") { try await echo.value }
                XCTFail("cancelled ECHO should throw CancellationError")
            } catch is CancellationError {
            }
            if index < 65 {
                let tombstoneCount = await session.ordinaryCancellationTombstoneCountForTesting()
                XCTAssertEqual(tombstoneCount, index)
                try await awaitWithTimeout("CANCEL \(index) send") {
                    try await transport.waitForSendAttemptCount(
                        atLeast: index * 2,
                        timeout: .seconds(1),
                        sleeper: { try await clock.sleep(for: $0) }
                    )
                }
            }
        }

        let terminal = await session.isTransportClosedForTesting()
        let tombstones = await session.ordinaryCancellationTombstoneCountForTesting()
        XCTAssertTrue(terminal)
        XCTAssertEqual(tombstones, 0, "wire-fatal overflow drains all tombstones")
        await session.closeTransportAndWait(cause: "test_cancellation_tombstone_bound_join")
    }

    func testIdleSessionHasNoReaderAndCanDeinit() async throws {
        let transport = ControlledReceiveTransport()
        let weakSession = try await completeIdleRequestAndReleaseSession(transport: transport)
        XCTAssertNil(weakSession.value, "an idle session has no reader task retaining it")
        XCTAssertEqual(transport.closeCount, 1)
        XCTAssertFalse(transport.hasPendingReceive)
        XCTAssertEqual(transport.activeReceiveCount, 0)
    }

    func testRequestTimerSleeperDoesNotRetainSession() async throws {
        let clock = ManualSMBSleeper()
        var session: SMBSession? = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: ControlledReceiveTransport(),
            requestTimeoutSleeper: { try await clock.sleep(for: $0) }
        )
        let weakSession = WeakSMBSessionReference(session!)
        let timer = await session!.startRequestTimeoutForTesting()
        try await clock.waitUntilCallCount(atLeast: 1)

        session = nil
        XCTAssertNil(weakSession.value, "detached timer sleeper must hold only weak session")
        clock.fireNext()
        try await awaitWithTimeout("timer callback exits after weak session disappears") {
            await timer.value
        }
    }

    func testQueuedNormalTimeoutCannotEraseCancellationTombstone() async throws {
        let transport = ControlledReceiveTransport()
        let timerSleeper = ManualSMBSleeper()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 1,
            requestTimeout: .seconds(5),
            requestTimeoutSleeper: { try await timerSleeper.sleep(for: $0) }
        )
        let echo = Task { try await session.echo() }
        try await awaitWithTimeout("ECHO sent before cancellation") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let request = try XCTUnwrap(try unframed(transport.outbound).first)
        let header = try SMB2Header.decode(request)
        let optionalTimeoutIdentity = await session.requestTimeoutIdentityForTesting(messageId: header.messageId)
        let timeoutIdentity = try XCTUnwrap(optionalTimeoutIdentity)
        try await awaitWithTimeout("normal timeout sleeper installed") {
            try await timerSleeper.waitUntilCallCount(atLeast: 1)
        }

        echo.cancel()
        do {
            try await awaitWithTimeout("cancelled ECHO caller") { try await echo.value }
            XCTFail("cancelled ECHO should throw")
        } catch is CancellationError {
        }
        let tombstoneCount = await session.ordinaryCancellationTombstoneCountForTesting()
        XCTAssertEqual(tombstoneCount, 1)
        await session.setRequestTimeoutIdentityForTesting(messageId: header.messageId, identity: timeoutIdentity)

        await session.requestDidTimeOutForTesting(
            messageId: header.messageId,
            command: SMB2Commands.echo,
            generation: 1,
            identity: timeoutIdentity
        )
        let pendingAfterStaleTimeout = await session.wirePendingRecordCountForTesting()
        XCTAssertEqual(pendingAfterStaleTimeout, 1, "queued stale timeout must preserve correlation")

        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: header.messageId)]))
        try await awaitWithTimeout("late final drains cancellation tombstone") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 1)
        }
        let pendingAfterFinal = await session.wirePendingRecordCountForTesting()
        XCTAssertEqual(pendingAfterFinal, 0)
        await session.closeTransportAndWait(cause: "test_stale_request_timeout_join")
    }

    func testSessionSendFailureClosesTransportAndFailsOtherPendingRequests() async throws {
        let transport = FailingSendTransport(failure: SMBTransportError.socketFailure("send failed"))
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            initialCredits: 3
        )
        let firstPending = Task { try await session.parkPendingForTesting(messageId: 1, command: 8) }
        let secondPending = Task { try await session.parkPendingForTesting(messageId: 2, command: 9) }
        try await awaitWithTimeout("park pending session requests") {
            await session.waitForPendingCountForTesting(atLeast: 2)
        }
        let pendingBeforeSend = await session.pendingCountForTesting()
        XCTAssertEqual(pendingBeforeSend, 2)

        let sendFailure = Task { try await session.echo() }
        do {
            try await awaitWithTimeout("session send failure") { try await sendFailure.value }
            XCTFail("echo unexpectedly succeeded with a failing transport")
        } catch SMBTransportError.connectionClosed {
        }
        do {
            try await awaitWithTimeout("first pending failed by send_failure") { _ = try await firstPending.value }
            XCTFail("first pending unexpectedly succeeded")
        } catch SMBTransportError.connectionClosed {
        }
        do {
            try await awaitWithTimeout("second pending failed by send_failure") { _ = try await secondPending.value }
            XCTFail("second pending unexpectedly succeeded")
        } catch SMBTransportError.connectionClosed {
        }
        let pendingAfterSendFailure = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterSendFailure, 0)
        // Pin the transport actually being closed: failing the pendings via failWire alone
        // (without closeTransport) would leave closeCount == 0 and must fail this test.
        XCTAssertEqual(transport.closeCount, 1)
    }

    func testGracefulDisconnectKeepsTheReaderUntilLogoffResponse() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 2
        )
        let treeId: UInt32 = 0x3344
        let disconnect = Task { await session.disconnect(treeId: treeId) }
        let clock = ManualSMBSleeper()
        try await waitForOutboundFrameCount(1, transport: transport)
        try await awaitWithTimeout("TREE_DISCONNECT send completes before the reader assertion") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let firstReaderHandle = await session.readerHandleForTesting()
        let readerRunningDuringTreeDisconnect = await session.receiveLoopRunningForTesting()
        XCTAssertNotNil(firstReaderHandle)
        XCTAssertTrue(readerRunningDuringTreeDisconnect)
        XCTAssertEqual(transport.closeCount, 0, "graceful disconnect awaits its response")

        let treeDisconnect = try SMB2Header.decode(try XCTUnwrap(try unframed(transport.outbound).first))
        transport.enqueueInbound(try framed([
            smb2StatusResponse(
                status: SMB2Status.success,
                command: SMB2Commands.treeDisconnect,
                messageId: treeDisconnect.messageId,
                treeId: treeId
            )
        ]))
        try await waitForOutboundFrameCount(2, transport: transport)
        try await awaitWithTimeout("LOGOFF send completes after TREE_DISCONNECT") {
            await session.waitForRequestSentCountForTesting(atLeast: 2)
        }
        try await awaitWithTimeout("reader is active for LOGOFF") {
            try await transport.waitForReceiveCount(
                atLeast: 3,
                timeout: .seconds(1),
                sleeper: { try await clock.sleep(for: $0) }
            )
        }
        let logoff = try SMB2Header.decode(try XCTUnwrap(try unframed(transport.outbound).last))
        XCTAssertEqual(logoff.command, SMB2Commands.logoff)
        let readerHandleDuringLogoff = await session.readerHandleForTesting()
        let readerRunningDuringLogoff = await session.receiveLoopRunningForTesting()
        XCTAssertNotNil(readerHandleDuringLogoff)
        XCTAssertTrue(readerRunningDuringLogoff)
        XCTAssertEqual(transport.closeCount, 0, "reader stays active while LOGOFF is pending")

        transport.enqueueInbound(try framed([
            smb2StatusResponse(
                status: SMB2Status.success,
                command: SMB2Commands.logoff,
                messageId: logoff.messageId,
                treeId: 0
            )
        ]))
        try await awaitWithTimeout("graceful disconnect closes after LOGOFF response") {
            await disconnect.value
        }
        XCTAssertEqual(transport.closeCount, 1)
        let readerRunningAfterLogoff = await session.receiveLoopRunningForTesting()
        XCTAssertFalse(readerRunningAfterLogoff)
    }

    func testClientCloseJoinsReaderWhenCancelledDrainTurnsTerminal() async throws {
        let transport = ControlledReceiveTransport()
        let clock = SMBActivationTestClock()
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey,
            cleanupTimeout: .seconds(5),
            wireDrainGrace: .seconds(5),
            sessionTime: clock.source
        )
        await session.installSenderLoopStateForTesting(sessionId: 1, firstMessageId: 0)
        let exitGate = SMBReaderTaskExitGate()
        defer { exitGate.releaseAll() }
        await session.setReaderTaskExitHookForTesting { handle in await exitGate.hold(handle) }
        let closeJoinSnapshots = SMBContinuationCountBarrier()
        await session.setReaderTaskJoinSnapshotHookForTesting { _ in closeJoinSnapshots.signal() }
        let clientSession = SMBClientSession(session: session, treeId: 0x3344)

        try await clientSession.startKeepAlive(interval: .milliseconds(10))
        try await waitForOutboundFrameCount(1, transport: transport)
        let closeCompletions = SMBContinuationCountBarrier()
        let firstClose = Task {
            await clientSession.close()
            closeCompletions.signal()
        }
        try await awaitWithTimeout("client close waits for its cancelled ECHO drain") {
            await session.waitForCancelledResponseDrainWaiterCountForTesting(atLeast: 1)
        }
        try await awaitWithTimeout("client close arms the ECHO drain deadline") {
            await clock.waitForSleepCount(atLeast: 1)
        }

        let secondCloseJoined = SMBContinuationCountBarrier()
        let secondClose = Task {
            await clientSession.closeForTesting { event in
                if event == .joinedExistingCleanup { secondCloseJoined.signal() }
            }
            closeCompletions.signal()
        }
        try await awaitWithTimeout("second client close joins the in-flight cleanup") {
            try await secondCloseJoined.waitForCount(1)
        }

        clock.advance(by: .seconds(5), resumeDueSleeps: true)
        try await awaitWithTimeout("terminal reader reaches the controlled exit hook") {
            try await exitGate.waitForCount(1)
        }
        try await awaitWithTimeout("terminalizer and client close both snapshot the reader join") {
            try await closeJoinSnapshots.waitForCount(2)
        }
        XCTAssertEqual(closeCompletions.currentCount, 0, "both client closes must remain pending while reader exit is held")

        exitGate.releaseAll()
        try await awaitWithTimeout("both client close calls finish after reader exit") {
            try await closeCompletions.waitForCount(2)
        }
        await firstClose.value
        await secondClose.value
        XCTAssertEqual(transport.closeCount, 1)
        await session.setReaderTaskExitHookForTesting(nil)
        await session.setReaderTaskJoinSnapshotHookForTesting(nil)
    }

    private func completeIdleRequestAndReleaseSession(
        transport: ControlledReceiveTransport
    ) async throws -> WeakSMBSessionReference {
        var session: SMBSession? = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 1
        )
        let weakSession = WeakSMBSessionReference(session!)
        let activeSession = session!
        let echo = Task { try await activeSession.echo() }
        let receiveClock = ManualSMBSleeper()
        try await awaitWithTimeout("reader starts after the complete send") {
            try await transport.waitForReceiveCount(
                atLeast: 1,
                timeout: .seconds(1),
                sleeper: { try await receiveClock.sleep(for: $0) }
            )
        }
        let optionalHandle = await activeSession.readerHandleForTesting()
        let handle = try XCTUnwrap(optionalHandle)
        let optionalReader = await activeSession.readerTaskForTesting(handle: handle)
        let reader = try XCTUnwrap(optionalReader)
        let request = try XCTUnwrap(try unframed(transport.outbound).first)
        let messageId = try SMB2Header.decode(request).messageId
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: messageId)]))
        try await awaitWithTimeout("ECHO completes") { try await echo.value }
        try await awaitWithTimeout("response completion makes the reader dormant") { await reader.value }
        let readerTaskCount = await activeSession.readerTaskCountForTesting()
        XCTAssertEqual(readerTaskCount, 0)
        XCTAssertEqual(transport.receiveCount, 2)
        XCTAssertFalse(transport.hasPendingReceive)
        XCTAssertEqual(transport.activeReceiveCount, 0)

        await activeSession.waitForActiveSendTasksForTesting()
        session = nil
        return weakSession
    }
}
