import Foundation
import XCTest
@testable import SMBee

final class SMBSessionTransferTests: SMBeeTestCase {
    func testSignalResumesEveryParkedWaitAndAWaitForAnOlderRevisionDoesNotPark() async throws {
        let host = SMBSessionTransferHost()
        let parked = SMBContinuationCountBarrier()
        let waits = (0..<2).map { _ in
            Task { await host.wait(after: 0) { parked.signal() } }
        }
        try await parked.waitForCount(2)

        await host.signal()

        for wait in waits {
            let didPark = try await smbIssue102AwaitWithTimeout("a parked wait resumes") { await wait.value }
            XCTAssertTrue(didPark)
        }
        let parksForOlderRevision = try await smbIssue102AwaitWithTimeout("a wait for an older revision returns") {
            await host.wait(after: 0)
        }
        XCTAssertFalse(parksForOlderRevision)
    }

    func testRemovalResumesAParkedWaitAndNoLaterWaitParks() async throws {
        let host = SMBSessionTransferHost()
        let parked = SMBContinuationCountBarrier()
        let wait = Task { await host.wait(after: 0) { parked.signal() } }
        try await parked.waitForCount(1)

        await host.markRemoved()

        let didPark = try await smbIssue102AwaitWithTimeout("the parked wait resumes at removal") { await wait.value }
        XCTAssertTrue(didPark)
        let parksAfterRemoval = try await smbIssue102AwaitWithTimeout("a wait after removal returns") {
            await host.wait(after: host.revision)
        }
        XCTAssertFalse(parksAfterRemoval)
    }

    func testOnlyACreditSignalAdvancesTheCreditRevision() {
        let transfer = makeTransfer()

        transfer.signal()
        XCTAssertEqual(transfer.revision, 1)
        XCTAssertEqual(transfer.creditRevision, 0)

        transfer.signalCreditAvailability()
        XCTAssertEqual(transfer.revision, 2)
        XCTAssertEqual(transfer.creditRevision, 1)
    }

    func testOnlyTheRunningDrainTimerIsConsumedAndOnlyOnce() throws {
        let transfer = makeTransfer()
        let deadline = ContinuousClock.now
        let runUntilCancelled: (UUID) -> Task<Void, Never> = { _ in Task { try? await Task.sleep(for: .seconds(60)) } }
        transfer.replaceDrainTimer(deadline: deadline, start: runUntilCancelled)
        let replaced = try XCTUnwrap(transfer.drainTimer)
        transfer.replaceDrainTimer(deadline: deadline, start: runUntilCancelled)
        let running = try XCTUnwrap(transfer.drainTimer)
        defer { running.task.cancel() }

        XCTAssertTrue(replaced.task.isCancelled)
        XCTAssertFalse(running.task.isCancelled)
        XCTAssertFalse(transfer.consumeDrainTimer(replaced.identity))
        XCTAssertEqual(transfer.drainTimer?.identity, running.identity)
        XCTAssertTrue(transfer.consumeDrainTimer(running.identity))
        XCTAssertFalse(transfer.consumeDrainTimer(running.identity))
    }

    func testATakenDrainTimerIsNoLongerConsumed() throws {
        let transfer = makeTransfer()
        transfer.replaceDrainTimer(deadline: .now) { _ in Task {} }

        let taken = try XCTUnwrap(transfer.takeDrainTimer())

        XCTAssertFalse(transfer.consumeDrainTimer(taken.identity))
        XCTAssertNil(transfer.takeDrainTimer())
    }

    func testADrainTimeoutIsReportedUnderTheDirectionOfTheTransfer() {
        XCTAssertEqual(makeTransfer(direction: .read).drainTimeoutCause, "read_transfer_drain_timeout")
        XCTAssertEqual(makeTransfer(direction: .write).drainTimeoutCause, "write_transfer_drain_timeout")
    }

    func testAnAnsweredChunkReachesTheCallerWhileTheTransferHasNoCreditForTheNextRequest() async throws {
        for direction in [SMBTransferDirection.read, .write] {
            let transport = SMBWritePipelineScriptTransport()
            defer { transport.failConnection() }
            let transfer = try await startThreeChunksWithCreditForTwo(direction, transport: transport)

            for index in 0..<2 {
                try transfer.respond(to: index, credits: 0)
                try await transfer.waitForDeliveredChunks(index + 1)
            }
            XCTAssertEqual(transfer.requestCount, 2, "\(direction)")

            await transfer.session.grantCreditsForTesting(17)
            try await transfer.waitForRequests(3)
            try transfer.respond(to: 2)
            try await transfer.waitForEnd()
            XCTAssertEqual(transfer.deliveredChunkCount, 3, "\(direction)")
        }
    }

    func testATransferThatLosesItsTreeDeliversTheChunksOnTheWireBeforeItFails() async throws {
        for direction in [SMBTransferDirection.read, .write] {
            let transport = SMBWritePipelineScriptTransport()
            defer { transport.failConnection() }
            let transfer = try await startThreeChunksWithCreditForTwo(direction, transport: transport)

            await transfer.session.reassignTreeIdForTesting(SMBScriptedTransfer.treeId)
            try transfer.respond(to: 0)
            try await transfer.waitUntilStopped()
            try transfer.respond(to: 1)

            do {
                try await transfer.waitForEnd()
                XCTFail("the \(direction) went on in a later tree")
            } catch {
                let operation = direction == .read ? "READ" : "WRITE"
                XCTAssertEqual(
                    error as? SMBError,
                    .treeUnavailable(treeId: SMBScriptedTransfer.treeId, operation: operation),
                    "\(direction): \(error)"
                )
            }
            XCTAssertEqual(transfer.deliveredChunkCount, 2, "\(direction)")
            XCTAssertEqual(transfer.requestCount, 2, "\(direction)")
        }
    }

    func testATransferThatLosesItsTreeFailsWithTheErrorOfAnEarlierChunk() async throws {
        for direction in [SMBTransferDirection.read, .write] {
            let transport = SMBWritePipelineScriptTransport()
            defer { transport.failConnection() }
            let transfer = try await startThreeChunksWithCreditForTwo(direction, transport: transport)

            await transfer.session.reassignTreeIdForTesting(SMBScriptedTransfer.treeId)
            try transfer.respond(to: 0)
            try await transfer.waitUntilStopped()
            try transfer.respond(to: 1, status: SMB2Status.accessDenied)

            do {
                try await transfer.waitForEnd()
                XCTFail("the \(direction) went on in a later tree")
            } catch {
                let operation = direction == .read ? "READ" : "WRITE"
                XCTAssertEqual(
                    error as? SMBError,
                    .accessDenied(status: SMB2Status.accessDenied, operation: operation),
                    "\(direction): \(error)"
                )
            }
            XCTAssertEqual(transfer.deliveredChunkCount, 1, "\(direction)")
        }
    }

    func testATransferAsksAgainWhenCreditCameWhileItWasRefused() async throws {
        for direction in [SMBTransferDirection.read, .write] {
            let transport = SMBWritePipelineScriptTransport()
            defer { transport.failConnection() }
            // One credit stays after the CREATE and two chunks: a transfer that took the last one does not ask for more.
            let session = SMBSession(
                host: "server", port: 445, credential: .anonymous, transport: transport, initialCredits: 34
            )
            let asksForTheThirdChunk = SMBContinuationCountBarrier()
            await session.setTransferCreditSnapshotHookForTesting { [weak session] _, balance in
                guard balance < 16, let session else { return }
                await session.refundCreditsForTesting(16)
                if asksForTheThirdChunk.currentCount == 0 {
                    // Another request takes all the credit before the transfer gets any.
                    try? await session.parkCreditWaiterForTesting(charge: UInt16(balance) + 16)
                }
                asksForTheThirdChunk.signal()
            }
            let transfer = SMBScriptedTransfer(direction, chunks: 3, session: session, transport: transport)
            try await transfer.completeCreate(credits: 0)

            try await transfer.waitForRequests(3)

            XCTAssertEqual(asksForTheThirdChunk.currentCount, 2, "\(direction)")
            for index in 0..<3 { try transfer.respond(to: index) }
            try await transfer.waitForEnd()
            XCTAssertEqual(transfer.deliveredChunkCount, 3, "\(direction)")
        }
    }

    func testTheRequestsOfATransferAskForTheCreditTheWindowLacks() async throws {
        for direction in [SMBTransferDirection.read, .write] {
            let transport = SMBWritePipelineScriptTransport()
            defer { transport.failConnection() }
            let transfer = try await startThreeChunksWithCreditForTwo(direction, transport: transport)

            // The first request leaves 16 credits in the window, the second none.
            let target = UInt16(SMB2Credit.targetWindowCredits)
            XCTAssertEqual(transfer.requestHeaders.map(\.creditCharge), [16, 16], "\(direction)")
            XCTAssertEqual(transfer.requestHeaders.map(\.credits), [target - 16, target], "\(direction)")

            transfer.cancel()
            try await transfer.waitUntilStopped()
        }
    }

    func testATransferThatStopsBetweenItsCreditAndItsRequestGivesTheCreditBack() async throws {
        let cases: [(direction: SMBTransferDirection, stop: SMBStopAfterCredit)] = [
            (.read, .deadline(look: 1)), (.read, .deadline(look: 2)), (.read, .retiredFileId),
            (.write, .deadline(look: 1)), (.write, .retiredFileId)
        ]
        for (direction, stop) in cases {
            let label = "\(direction) \(stop)"
            let transport = SMBWritePipelineScriptTransport()
            defer { transport.failConnection() }
            let clock = SMBActivationTestClock()
            let looks = SMBLookCountdown()
            let sessionTime = SMBSessionMonotonicTime(
                now: {
                    if looks.isTheLast() { clock.advance(by: .seconds(5), resumeDueSleeps: false) }
                    return clock.source.now()
                },
                sleep: clock.source.sleep
            )
            let session = SMBSession(
                host: "server", port: 445, credential: .anonymous, transport: transport, initialCredits: 33,
                sessionTime: sessionTime
            )
            await session.setTransferCreditSnapshotHookForTesting { [weak session] _, _ in
                switch stop {
                case .deadline(let look): looks.start(look)
                case .retiredFileId:
                    await session?.retireFileIdForTesting(SMBScriptedTransfer.fileId, treeId: SMBScriptedTransfer.treeId)
                }
            }
            let context = SMBOperationContext(now: clock.source.now, deadline: clock.source.now().advanced(by: .seconds(5)))
            let transfer = SMBOperationDeadline.$operationContext.withValue(context) {
                SMBScriptedTransfer(direction, chunks: 1, session: session, transport: transport)
            }
            try await transfer.completeCreate(credits: 0)

            do {
                try await transfer.waitForEnd()
                XCTFail("\(label): the transfer completed")
            } catch {}

            XCTAssertEqual(transfer.requestCount, 0, label)
            try await transfer.waitForCreditBalance(32, label)
        }
    }

    func testACancelledTransferDoesNotReportTheChunksAnsweredAfterTheCancellation() async throws {
        for direction in [SMBTransferDirection.read, .write] {
            let transport = SMBWritePipelineScriptTransport()
            defer { transport.failConnection() }
            let transfer = try await startThreeChunksWithCreditForTwo(direction, transport: transport)

            transfer.cancel()
            try await transfer.waitUntilStopped()
            try transfer.respond(to: 0)
            try transfer.respond(to: 1)

            do {
                try await transfer.waitForEnd()
                XCTFail("the cancelled \(direction) completed")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(direction): \(error)")
            }
            XCTAssertEqual(transfer.deliveredChunkCount, 0, "\(direction)")
        }
    }

    func testATransferWhoseRequestTimesOutThrowsTheTimeout() async throws {
        for direction in [SMBTransferDirection.read, .write] {
            let transport = SMBWritePipelineScriptTransport()
            defer { transport.failConnection() }
            let clock = SMBActivationTestClock()
            let requestSleeper = SMBKeyedManualSleeper()
            let session = SMBSession(
                host: "server",
                port: 445,
                credential: .anonymous,
                transport: transport,
                initialCredits: 33,
                requestTimeout: .seconds(5),
                sessionTime: clock.source,
                requestTimeoutSleeper: { try await requestSleeper.sleep(for: $0) }
            )
            let transfer = SMBScriptedTransfer(direction, chunks: 2, session: session, transport: transport)
            try await transfer.completeCreate()
            try await transfer.waitForRequests(2)
            try await smbIssue102AwaitWithTimeout("the \(direction) requests have a timer") {
                await requestSleeper.waitUntilSleeping(for: .seconds(5))
            }

            clock.advance(by: .seconds(5), resumeDueSleeps: false)
            requestSleeper.fire(for: .seconds(5))

            do {
                try await transfer.waitForEnd()
                XCTFail("the \(direction) completed")
            } catch {
                XCTAssertEqual(error as? SMBTransportError, .timedOut, "\(direction): \(error)")
            }
        }
    }

    /// CREATE takes one credit and each 1 MiB request 16.
    private func startThreeChunksWithCreditForTwo(
        _ direction: SMBTransferDirection,
        transport: SMBWritePipelineScriptTransport
    ) async throws -> SMBScriptedTransfer {
        let session = SMBSession(host: "server", port: 445, credential: .anonymous, transport: transport, initialCredits: 33)
        let transfer = SMBScriptedTransfer(direction, chunks: 3, session: session, transport: transport)
        try await transfer.completeCreate(credits: 0)
        try await transfer.waitForRequests(2)
        return transfer
    }
}

/// What ends a transfer that has its credit and has not made its request yet.
private enum SMBStopAfterCredit {
    /// The deadline has passed when the session looks at its clock for the `look`-th time. The test cannot tell which check stopped
    /// the transfer: one more look before the first check moves the stop of `look: 2` there.
    case deadline(look: Int)
    case retiredFileId
}

private final class SMBLookCountdown: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining = 0

    func start(_ looks: Int) {
        lock.withLock { remaining = looks }
    }

    func isTheLast() -> Bool {
        lock.withLock {
            guard remaining > 0 else { return false }
            remaining -= 1
            return remaining == 0
        }
    }
}

private func makeTransfer(direction: SMBTransferDirection = .read) -> SMBSessionTransfer {
    SMBSessionTransfer(
        identifier: 1,
        direction: direction,
        generation: 1,
        treeIdentity: SMBTreeIdentity(sessionInstance: UUID(), generation: 1, treeId: 7, incarnationSequence: 1),
        fileId: [],
        startingOffset: 0,
        operationDeadline: nil
    )
}

/// Runs every call on one actor, as the session does.
private actor SMBSessionTransferHost {
    private let transfer = makeTransfer()

    var revision: UInt64 { transfer.revision }

    /// Returns whether the wait parked.
    func wait(after revision: UInt64, onParked: () -> Void = {}) async -> Bool {
        var didPark = false
        await withCheckedContinuation { continuation in
            didPark = transfer.park(continuation, after: revision)
            if didPark { onParked() }
        }
        return didPark
    }

    func signal() {
        transfer.signal()
    }

    func markRemoved() {
        transfer.markRemoved()
    }
}
