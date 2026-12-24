import Foundation
import XCTest
@testable import SMBee

private actor SMBPreparationTestEvents {
    private var counts: [String: Int] = [:]
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var anyWaiters: [([String], CheckedContinuation<String, Never>)] = []

    func record(_ name: String) {
        counts[name, default: 0] += 1
        let parked = waiters.removeValue(forKey: name) ?? []
        parked.forEach { $0.resume() }
        var retained: [([String], CheckedContinuation<String, Never>)] = []
        for (names, continuation) in anyWaiters {
            if names.contains(name) {
                continuation.resume(returning: name)
            } else {
                retained.append((names, continuation))
            }
        }
        anyWaiters = retained
    }

    func waitFor(_ name: String) async {
        if count(name) > 0 { return }
        await withCheckedContinuation { continuation in
            if count(name) > 0 {
                continuation.resume()
            } else {
                waiters[name, default: []].append(continuation)
            }
        }
    }

    func waitForAny(_ names: [String]) async -> String {
        for name in names where count(name) > 0 {
            return name
        }
        return await withCheckedContinuation { continuation in
            for name in names where count(name) > 0 {
                continuation.resume(returning: name)
                return
            }
            anyWaiters.append((names, continuation))
        }
    }

    func count(_ name: String) -> Int { counts[name, default: 0] }
}

private actor SMBPreparationTestGate {
    private let events: SMBPreparationTestEvents
    private let enteredName: String
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(events: SMBPreparationTestEvents, enteredName: String) {
        self.events = events
        self.enteredName = enteredName
    }

    func pause() async {
        await events.record(enteredName)
        if opened { return }
        await withCheckedContinuation { continuation in
            if opened {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }

    func open() {
        opened = true
        let parked = waiters
        waiters.removeAll()
        parked.forEach { $0.resume() }
    }
}

final class SMBCleanupPreparationTests: SMBeeTestCase {
    func testResourceIdentityDeadlinesAndFiniteHardBound() {
        let session = UUID()
        let treeA = SMBTreeIdentity(sessionInstance: session, generation: 4, treeId: 0, incarnationSequence: 1)
        let treeB = SMBTreeIdentity(sessionInstance: session, generation: 4, treeId: 8, incarnationSequence: 2)
        let fileBytes = Array(repeating: UInt8(0x2A), count: 16)
        let fileA = SMBFileIdLedgerKey(bytes: fileBytes, treeIdentity: treeA)
        let fileB = SMBFileIdLedgerKey(bytes: fileBytes, treeIdentity: treeB)

        XCTAssertNotEqual(fileA, fileB, "the same FileId in different Tree incarnations has separate ledger keys")
        let unscopedBits = fileBytes.withUnsafeBytes { rawBytes in
            (
                rawBytes.loadUnaligned(fromByteOffset: 0, as: UInt64.self),
                rawBytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self)
            )
        }
        XCTAssertEqual(fileA.firstWord, unscopedBits.0)
        XCTAssertEqual(fileA.secondWord, unscopedBits.1)

        let now = ContinuousClock.now
        let deadlines = SMBCleanupDeadlines(intentAt: now)
        XCTAssertEqual(deadlines.softAt, now.advanced(by: .seconds(5)))
        XCTAssertEqual(deadlines.hardAt, deadlines.softAt.advanced(by: .seconds(60)))

        let shorterRequest = SMBCleanupDeadlines(intentAt: now, requestTimeout: .seconds(12))
        XCTAssertEqual(shorterRequest.hardAt, deadlines.softAt.advanced(by: .seconds(12)))
        let longerRequest = SMBCleanupDeadlines(intentAt: now, requestTimeout: .seconds(120))
        XCTAssertEqual(longerRequest.hardAt, deadlines.softAt.advanced(by: .seconds(60)))
        let noRequestTimeout = SMBCleanupDeadlines(intentAt: now, requestTimeout: nil)
        XCTAssertEqual(noRequestTimeout.hardAt, deadlines.hardAt)
    }

    /// `cleanupTimeout:` and `requestTimeout:` of `SMBClient.init` reach these deadlines as given, and that initializer does
    /// not throw: a negative value is a deadline already past, the same as zero, and must not trap (issue 142).
    func testNegativeCleanupBudgetAndRequestTimeoutCountAsZero() {
        let now = ContinuousClock().now
        let negative = SMBCleanupDeadlines(intentAt: now, softBudget: .seconds(-5), requestTimeout: .nanoseconds(-1))
        let zero = SMBCleanupDeadlines(intentAt: now, softBudget: .zero, requestTimeout: .zero)
        XCTAssertEqual(negative, zero)
        XCTAssertEqual(negative.softAt, now)
        XCTAssertEqual(negative.hardAt, now)
    }

    func testCleanupDispositionUsesStrictSoftDeadlineForFullSendFinalAndOwner() {
        let intentAt = ContinuousClock().now
        let softAt = intentAt.advanced(by: .seconds(5))
        let hardAt = intentAt.advanced(by: .seconds(20))
        let deadlines = SMBCleanupDeadlines(intentAt: intentAt, softAt: softAt, hardAt: hardAt)
        let boundaries: [(offset: Duration, label: String)] = [
            (.nanoseconds(-1), "D−1ns"),
            (.zero, "D"),
            (.nanoseconds(1), "D+1ns")
        ]

        for boundary in boundaries {
            let fullSendResult = deadlines.disposition(
                for: .softTimeout,
                at: softAt,
                fullSendCompletedAt: softAt.advanced(by: boundary.offset),
                finalAcceptedAt: nil,
                sendOwnerRecoveredAt: nil
            )
            XCTAssertEqual(
                fullSendResult,
                boundary.offset < .zero ? .draining : .terminal,
                "full-send at \(boundary.label)"
            )

            let finalResult = deadlines.disposition(
                for: .finalAccepted,
                at: softAt.advanced(by: boundary.offset),
                fullSendCompletedAt: softAt.advanced(by: .nanoseconds(-1)),
                finalAcceptedAt: nil,
                sendOwnerRecoveredAt: softAt.advanced(by: .nanoseconds(-1))
            )
            XCTAssertEqual(
                finalResult,
                boundary.offset < .zero ? .completedBeforeSoft : .completedAfterSoft,
                "final at \(boundary.label)"
            )

            let ownerResult = deadlines.disposition(
                for: .sendOwnerRecovered,
                at: softAt.advanced(by: boundary.offset),
                fullSendCompletedAt: softAt.advanced(by: .nanoseconds(-1)),
                finalAcceptedAt: softAt.advanced(by: .nanoseconds(-1)),
                sendOwnerRecoveredAt: nil
            )
            XCTAssertEqual(
                ownerResult,
                boundary.offset < .zero ? .completedBeforeSoft : .completedAfterSoft,
                "send owner recovery at \(boundary.label)"
            )
        }
    }

    func testTreeScopedReservationRefusesATokenCancelledBeforeItArrives() async throws {
        let tree = treeIdentity(id: 6, incarnation: 1)
        let window = SMB2CreditWindow(initialCredits: 0, diagnosticSessionId: "prep-scoped-cancelled")
        let request = requestIdentity(sequence: 61)
        let token = SMBTreeCreditCancellationToken(tree: tree, request: request)
        XCTAssertNil(token.cancel())

        do {
            _ = try await window.reserveUpToWithBalance(
                maximumCharge: 1,
                waitIfUnavailable: false,
                command: SMB2Commands.read,
                treeIdentity: tree,
                requestIdentity: request,
                cancellationToken: token
            )
            XCTFail("a token cancelled by tree quarantine before the reservation must refuse it")
        } catch is CancellationError {}
    }

    func testTreeScopedReservationRefusesASecondReservationForTheSameRequestUntilTheFirstReturns() async throws {
        let tree = treeIdentity(id: 5, incarnation: 1)
        let request = requestIdentity(sequence: 51)
        let window = SMB2CreditWindow(initialCredits: 3, diagnosticSessionId: "prep-scoped-duplicate")
        let claimed = POSIXAsyncCounter()
        let (gate, opener) = AsyncStream<Void>.makeStream()
        let heldToken = SMBTreeCreditCancellationToken(
            tree: tree,
            request: request,
            grantClaimedBeforeAcceptForTesting: { _ in
                claimed.increment()
                return Task {
                    for await _ in gate { return }
                }
            }
        )
        let first = Task {
            try await window.reserveUpToWithBalance(
                maximumCharge: 1,
                waitIfUnavailable: true,
                command: SMB2Commands.read,
                treeIdentity: tree,
                requestIdentity: request,
                cancellationToken: heldToken
            )
        }
        await claimed.wait(until: 1)

        do {
            _ = try await window.reserveUpTo(
                maximumCharge: 1,
                command: SMB2Commands.read,
                treeIdentity: tree,
                requestIdentity: request,
                cancellationToken: SMBTreeCreditCancellationToken(tree: tree, request: request)
            )
            XCTFail("a second reservation for a request whose first is still running must be refused")
        } catch is CancellationError {}

        opener.yield()
        opener.finish()
        let firstResult = try await first.value
        XCTAssertEqual(firstResult.charge, 1)

        let balance = try await window.reserve(
            charge: 1,
            command: SMB2Commands.read,
            treeIdentity: tree,
            requestIdentity: request,
            cancellationToken: SMBTreeCreditCancellationToken(tree: tree, request: request)
        )
        XCTAssertEqual(balance, 1, "the request can reserve again once its first reservation has returned")
    }

    func testTreeScopedCancellationLeavesOtherTreeWaiterAndWindowAlive() async throws {
        let treeA = treeIdentity(id: 3, incarnation: 1)
        let treeB = treeIdentity(id: 4, incarnation: 1)
        let requestA = requestIdentity(sequence: 31)
        let requestB = requestIdentity(sequence: 32)
        let tokenA = SMBTreeCreditCancellationToken(tree: treeA, request: requestA)
        let tokenB = SMBTreeCreditCancellationToken(tree: treeB, request: requestB)
        let window = SMB2CreditWindow(initialCredits: 0, diagnosticSessionId: "prep-tree-cancel")

        let taskA = Task {
            try await window.reserveUpTo(
                maximumCharge: 1,
                command: SMB2Commands.read,
                treeIdentity: treeA,
                requestIdentity: requestA,
                cancellationToken: tokenA
            )
        }
        await window.waitForPendingWaiterCount(atLeast: 1)
        let taskB = Task {
            try await window.reserveUpTo(
                maximumCharge: 1,
                command: SMB2Commands.read,
                treeIdentity: treeB,
                requestIdentity: requestB,
                cancellationToken: tokenB
            )
        }
        await window.waitForPendingWaiterCount(atLeast: 2)

        let cancelled = await window.cancelWaiters(
            treeIdentity: treeA,
            requestIdentities: [requestA],
            error: CancellationError()
        )
        XCTAssertEqual(cancelled, 1)
        do {
            _ = try await taskA.value
            XCTFail("Tree A's waiter should be cancelled")
        } catch is CancellationError {
        }

        let pending = await window.pendingWaiterCount
        XCTAssertEqual(pending, 1, "Tree B remains parked in the active window")
        XCTAssertTrue(tokenA.isCancelled)
        _ = await window.grant(1)
        let reservationB = try await taskB.value
        XCTAssertEqual(reservationB, 1)
        let balance = await window.balance
        XCTAssertEqual(balance, 0)
        let remainingWaiters = await window.pendingWaiterCount
        XCTAssertEqual(remainingWaiters, 0)
    }

    func testTreeScopedCancellationKeepsRemainingWaitersInFIFOOrder() async throws {
        let treeA = treeIdentity(id: 20, incarnation: 1)
        let treeB = treeIdentity(id: 21, incarnation: 1)
        let requestA = requestIdentity(sequence: 60)
        let requestB1 = requestIdentity(sequence: 61)
        let requestB2 = requestIdentity(sequence: 62)
        let tokenA = SMBTreeCreditCancellationToken(tree: treeA, request: requestA)
        let tokenB1 = SMBTreeCreditCancellationToken(tree: treeB, request: requestB1)
        let tokenB2 = SMBTreeCreditCancellationToken(tree: treeB, request: requestB2)
        let window = SMB2CreditWindow(initialCredits: 0, diagnosticSessionId: "prep-tree-fifo")
        let events = SMBPreparationTestEvents()
        let hookGate = SMBPreparationTestGate(events: events, enteredName: "first-grant-hook")
        await window.setReservationAcquiredHookForTesting { _ in await hookGate.pause() }

        let taskA = Task {
            try await window.reserveUpTo(
                maximumCharge: 1,
                command: SMB2Commands.read,
                treeIdentity: treeA,
                requestIdentity: requestA,
                cancellationToken: tokenA
            )
        }
        await window.waitForPendingWaiterCount(atLeast: 1)
        let firstB = Task {
            try await window.reserveUpTo(
                maximumCharge: 1,
                command: SMB2Commands.read,
                treeIdentity: treeB,
                requestIdentity: requestB1,
                cancellationToken: tokenB1
            )
        }
        await window.waitForPendingWaiterCount(atLeast: 2)
        let secondB = Task {
            try await window.reserveUpTo(
                maximumCharge: 1,
                command: SMB2Commands.read,
                treeIdentity: treeB,
                requestIdentity: requestB2,
                cancellationToken: tokenB2
            )
        }
        await window.waitForPendingWaiterCount(atLeast: 3)

        _ = await window.cancelWaiters(
            treeIdentity: treeA,
            requestIdentities: [requestA],
            error: CancellationError()
        )
        do {
            _ = try await taskA.value
            XCTFail("Tree A request should be cancelled")
        } catch is CancellationError {
        }
        _ = await window.grant(1)
        await events.waitFor("first-grant-hook")
        let firstWaiterWon = tokenB1.hasClaimedOrAcceptedGrant && !tokenB2.hasClaimedOrAcceptedGrant
        XCTAssertTrue(firstWaiterWon, "cancelling A preserves B's observed registration order")
        await hookGate.open()
        if !firstWaiterWon {
            _ = await window.cancelWaiters(
                treeIdentity: treeB,
                requestIdentities: [requestB1, requestB2],
                error: CancellationError()
            )
            _ = await firstB.result
            _ = await secondB.result
            return
        }
        let firstCharge = try await firstB.value
        XCTAssertEqual(firstCharge, 1)

        _ = await window.grant(1)
        let secondCharge = try await secondB.value
        XCTAssertEqual(secondCharge, 1)
        let remaining = await window.pendingWaiterCount
        XCTAssertEqual(remaining, 0)
    }

    /// The three tree-scoped entries a reservation can take (issue 295 A).
    private enum ScopedReservationEntry: CaseIterable {
        case reserve
        case reserveUpTo
        case reserveUpToWithBalance

        func reserve(
            _ window: SMB2CreditWindow,
            charge: UInt16,
            command: UInt16 = SMB2Commands.read,
            tree: SMBTreeIdentity,
            request: SMBRequestIdentity,
            token: SMBTreeCreditCancellationToken
        ) async throws -> UInt16 {
            switch self {
            case .reserve:
                _ = try await window.reserve(
                    charge: charge, command: command, treeIdentity: tree, requestIdentity: request, cancellationToken: token
                )
                return charge
            case .reserveUpTo:
                return try await window.reserveUpTo(
                    maximumCharge: charge, command: command, treeIdentity: tree, requestIdentity: request, cancellationToken: token
                )
            case .reserveUpToWithBalance:
                return try await window.reserveUpToWithBalance(
                    maximumCharge: charge, waitIfUnavailable: true, command: command, treeIdentity: tree, requestIdentity: request,
                    cancellationToken: token
                ).charge
            }
        }
    }

    func testCancelAfterGrantBeforeAcknowledgementRefundsExactlyOnce() async throws {
        for entry in ScopedReservationEntry.allCases {
            try await assertCancelAfterGrantBeforeAcknowledgementRefundsExactlyOnce(entry)
        }
    }

    /// A charge of zero claims nothing, so every entry returns without accepting or refunding. Production never asks for zero
    /// (`max(1, …)` before every tree-scoped entry); this pins the entries' common contract.
    func testAZeroChargeReservationReturnsWithoutClaimingInEveryEntry() async throws {
        for entry in ScopedReservationEntry.allCases {
            let tree = treeIdentity(id: 10, incarnation: 1)
            let request = requestIdentity(sequence: 42)
            let token = SMBTreeCreditCancellationToken(tree: tree, request: request)
            let window = SMB2CreditWindow(initialCredits: 1, diagnosticSessionId: "prep-zero-charge")
            let charge = try await entry.reserve(window, charge: 0, tree: tree, request: request, token: token)
            XCTAssertEqual(charge, 0, "\(entry)")
            let balance = await window.balance
            XCTAssertEqual(balance, 1, "\(entry)")
            XCTAssertNil(token.cancel(), "\(entry): nothing was claimed, so cancelling refunds nothing")
        }
    }

    func testTheLogOfACreditWaitNamesItsRequestAndCommandInEveryEntry() async throws {
        for entry in ScopedReservationEntry.allCases {
            let perfLog = capturePerfLog()
            let tree = treeIdentity(id: 11, incarnation: 1)
            let request = requestIdentity(sequence: 43)
            let window = SMB2CreditWindow(initialCredits: 0, diagnosticSessionId: "prep-wait-log")
            let reservation = Task {
                try await entry.reserve(
                    window,
                    charge: 1,
                    command: SMB2Commands.queryDirectory,
                    tree: tree,
                    request: request,
                    token: SMBTreeCreditCancellationToken(tree: tree, request: request)
                )
            }
            try await smbIssue102AwaitWithTimeout("\(entry) waits for a credit") {
                await window.waitForPendingWaiterCount(atLeast: 1)
            }
            _ = await window.grant(1)
            _ = try await reservation.value

            let events = perfLog.messages.filter { $0.contains(" session=prep-wait-log request=43 command=14 charge=1 ") }
                .map { $0.split(separator: " ")[1] }
            XCTAssertEqual(events, ["credit_wait", "credit_granted"], "\(entry)")
        }
    }

    private func assertCancelAfterGrantBeforeAcknowledgementRefundsExactlyOnce(_ entry: ScopedReservationEntry) async throws {
        let tree = treeIdentity(id: 9, incarnation: 5)
        let request = requestIdentity(sequence: 41)
        let events = SMBPreparationTestEvents()
        let hookGate = SMBPreparationTestGate(events: events, enteredName: "reservation-hook")
        // Pauses between the claim and the acceptance, the window tree quarantine can still cancel in.
        let token = SMBTreeCreditCancellationToken(
            tree: tree,
            request: request,
            grantClaimedBeforeAcceptForTesting: { _ in Task { await hookGate.pause() } }
        )
        let window = SMB2CreditWindow(initialCredits: 1, diagnosticSessionId: "prep-late-grant")

        let reservationTask = Task {
            try await entry.reserve(window, charge: 1, tree: tree, request: request, token: token)
        }
        // Hang guard: an entry that skips the acceptance never reaches the hook.
        try await smbIssue102AwaitWithTimeout("\(entry) reaches the claim before its acceptance") {
            await events.waitFor("reservation-hook")
        }

        let cancelledWaiters = await window.cancelWaiters(
            treeIdentity: tree,
            requestIdentities: [request],
            error: CancellationError()
        )
        XCTAssertEqual(cancelledWaiters, 0, "\(entry): the grant already left the waiter queue")
        let refundedBalance = await window.balance
        XCTAssertEqual(refundedBalance, 1, "\(entry): the in-flight grant was refunded once")

        await hookGate.open()
        do {
            _ = try await reservationTask.value
            XCTFail("\(entry): the cancelled grant cannot be delivered to the caller")
        } catch is CancellationError {
        }
        _ = await window.cancelWaiters(
            treeIdentity: tree,
            requestIdentities: [request],
            error: CancellationError()
        )
        let finalBalance = await window.balance
        XCTAssertEqual(finalBalance, 1, "\(entry): a duplicate cancel cannot refund the same reservation twice")
    }

    func testCancellationTokenHandlesCancelBeforeLateGrantOnce() {
        let tree = treeIdentity(id: 12, incarnation: 1)
        let token = SMBTreeCreditCancellationToken(tree: tree, request: requestIdentity(sequence: 52))

        XCTAssertNil(token.cancel(), "no grant exists when cancellation wins")
        guard case .refundOnce = token.claimGrant(charge: 1) else {
            return XCTFail("a reservation arriving after cancellation must be refunded")
        }
        guard case .rejected = token.claimGrant(charge: 1) else {
            return XCTFail("the same cancellation token cannot settle a second grant")
        }
        XCTAssertFalse(token.acceptGrant())
    }

    func testCancellationBeforeWaiterRegistrationDoesNotPark() async {
        let tree = treeIdentity(id: 12, incarnation: 2)
        let request = requestIdentity(sequence: 53)
        let token = SMBTreeCreditCancellationToken(tree: tree, request: request)
        XCTAssertNil(token.cancel())

        let window = SMB2CreditWindow(initialCredits: 0, diagnosticSessionId: "prep-cancel-before-register")
        do {
            _ = try await window.reserveUpTo(
                maximumCharge: 1,
                command: SMB2Commands.read,
                treeIdentity: tree,
                requestIdentity: request,
                cancellationToken: token
            )
            XCTFail("a pre-cancelled reservation must be rejected")
        } catch is CancellationError {
        } catch {
            XCTFail("expected cancellation, got \(error)")
        }

        let pendingWaiterCount = await window.pendingWaiterCount
        let remainingBalance = await window.balance
        XCTAssertEqual(pendingWaiterCount, 0)
        XCTAssertEqual(remainingBalance, 0)
    }

    func testReentrantChildCloseReturnsAfterStartingSharedWorker() async {
        let events = SMBPreparationTestEvents()
        let owner = SMBFacadeOwner(rawValue: 60)
        let session = sessionIdentity(generation: 1)
        let lifecycle = SMBOperationLifecycle(
            onWorkerEntryForTesting: { _ in
                if SMBOperationTaskContext.ancestry.isEmpty { await events.record("worker-context-empty") }
                await events.record("worker-entry")
            },
            onBarrierEvaluationForTesting: { _, blocked in
                await events.record(blocked ? "barrier-blocked" : "barrier-clear")
            }
        )
        await lifecycle.registerFacade(owner)
        let lease = await lifecycle.acquire(owner: owner, session: session)
        guard let lease else { return XCTFail("lease admission should start open") }

        let disposition = await SMBOperationTaskContext.withLease(lease) {
            await lifecycle.close(owner: owner) {
                await events.record("cleanup-ran")
                return .success
            }
        }
        guard case .startedOnly = disposition else { return XCTFail("an active callback must not join its close") }
        let barrierEvaluation = await events.waitForAny(["barrier-blocked", "barrier-clear"])
        XCTAssertEqual(barrierEvaluation, "barrier-blocked")
        let closing = await lifecycle.isClosingForTesting(owner)
        XCTAssertTrue(closing)
        await assertEventCount(events, "cleanup-ran", 0)

        await lifecycle.release(lease)
        let joined = await lifecycle.close(owner: owner) {
            await events.record("duplicate-cleanup")
            return .notAttempted("must share the first worker")
        }
        guard case .joined(.success) = joined else { return XCTFail("the outside caller joins the existing worker") }
        await assertEventCount(events, "cleanup-ran", 1)
        await assertEventCount(events, "duplicate-cleanup", 0)
        await assertEventCount(events, "worker-entry", 1)
        await assertEventCount(events, "worker-context-empty", 1)
    }

    func testAncestryFindsActiveParentPastExpiredNestedFrame() async {
        let events = SMBPreparationTestEvents()
        let parent = SMBFacadeOwner(rawValue: 70)
        let nested = SMBFacadeOwner(rawValue: 71)
        let sessionP = sessionIdentity(generation: 2)
        let sessionQ = sessionIdentity(generation: 7)
        let lifecycle = SMBOperationLifecycle(
            onWorkerEntryForTesting: { _ in await events.record("worker-entry") },
            onBarrierEvaluationForTesting: { _, blocked in
                await events.record(blocked ? "barrier-blocked" : "barrier-clear")
            },
            onCloseDecisionForTesting: { _, shouldJoin in
                await events.record(shouldJoin ? "close-joined" : "close-start-only")
            }
        )
        await lifecycle.registerFacade(parent)
        await lifecycle.registerFacade(nested)
        let parentLease = await lifecycle.acquire(owner: parent, session: sessionP)
        let nestedLease = await lifecycle.acquire(owner: nested, session: sessionQ)
        guard let parentLease, let nestedLease else { return XCTFail("both facade leases should be admitted") }

        let nestedAncestry = await SMBOperationTaskContext.withLease(parentLease) {
            await SMBOperationTaskContext.withLease(nestedLease) {
                let ancestry = SMBOperationTaskContext.ancestry
                await lifecycle.release(nestedLease)
                return ancestry
            }
        }
        let closeTask = Task {
            await SMBOperationTaskContext.$ancestry.withValue(nestedAncestry) {
                await lifecycle.close(owner: parent) {
                    await events.record("parent-cleanup")
                    return .success
                }
            }
        }
        let closeDecision = await events.waitForAny(["close-start-only", "close-joined"])
        XCTAssertEqual(closeDecision, "close-start-only")
        await assertEventCount(events, "close-joined", 0)
        let barrierEvaluation = await events.waitForAny(["barrier-blocked", "barrier-clear"])
        XCTAssertEqual(barrierEvaluation, "barrier-blocked")
        await assertEventCount(events, "parent-cleanup", 0)

        await lifecycle.release(parentLease)
        let disposition = await closeTask.value
        guard case .startedOnly = disposition else {
            return XCTFail("the full ancestry scan finds the active P lease past expired Q")
        }
        let joined = await lifecycle.close(owner: parent) {
            await events.record("duplicate-parent-cleanup")
            return .notAttempted("the first worker must remain shared")
        }
        guard case .joined(.success) = joined else { return XCTFail("the outside close joins after release") }
        await assertEventCount(events, "parent-cleanup", 1)
        await assertEventCount(events, "duplicate-parent-cleanup", 0)
    }

    func testActiveLeaseCallbackDoesNotJoinAnotherFacadeClose() async {
        let callbackOwner = SMBFacadeOwner(rawValue: 75)
        let targetOwner = SMBFacadeOwner(rawValue: 76)
        let lifecycle = SMBOperationLifecycle()
        await lifecycle.registerFacade(callbackOwner)
        await lifecycle.registerFacade(targetOwner)
        let lease = await lifecycle.acquire(owner: callbackOwner, session: sessionIdentity(generation: 3))
        guard let lease else { return XCTFail("callback lease should be admitted") }

        let disposition = await SMBOperationTaskContext.withLease(lease) {
            await lifecycle.close(owner: targetOwner) { .success }
        }
        guard case .startedOnly = disposition else {
            return XCTFail("a callback holding any active lease returns after starting another close")
        }
        await lifecycle.release(lease)
    }

    func testCloseWorkerUsesCapturedSessionExecutorPreference() async {
        let events = SMBPreparationTestEvents()
        let owner = SMBFacadeOwner(rawValue: 77)
        let executor = SMBSessionExecutor(label: "SMBee.test.prepared-close")
        let lifecycle = SMBOperationLifecycle(
            onWorkerEntryForTesting: { _ in
                let observation = executor.executionContextForTesting(.cleanupCloseTask)
                await events.record(observation.taskExecutorMatches ? "preferred-executor" : "wrong-executor")
            }
        )
        await lifecycle.registerFacade(owner, sessionExecutor: executor)

        let disposition = await lifecycle.close(owner: owner) { .success }
        guard case .joined(.success) = disposition else { return XCTFail("external close joins the worker") }
        await assertEventCount(events, "preferred-executor", 1)
        await assertEventCount(events, "wrong-executor", 0)
    }

    func testCloseWaitsForOperationSetupRetirementAndWireReceiptsAndSharesResult() async {
        let events = SMBPreparationTestEvents()
        let parent = SMBFacadeOwner(rawValue: 80)
        let child = SMBFacadeOwner(rawValue: 81)
        let session = sessionIdentity(generation: 8)
        let lifecycle = SMBOperationLifecycle(
            onWorkerEntryForTesting: { _ in
                if SMBOperationTaskContext.ancestry.isEmpty { await events.record("worker-context-empty") }
                await events.record("worker-entry")
            },
            onBarrierEvaluationForTesting: { _, blocked in
                await events.record(blocked ? "barrier-blocked" : "barrier-clear")
            }
        )
        await lifecycle.registerFacade(parent)
        await lifecycle.registerFacade(child, parent: parent)
        let parentLease = await lifecycle.acquire(owner: parent, session: session)
        let childLease = await lifecycle.acquire(
            owner: child,
            session: session,
            tree: treeIdentity(id: 2, incarnation: 1)
        )
        guard let parentLease, let childLease else { return XCTFail("operation leases should be admitted") }
        let setup = await lifecycle.beginBarrier(owner: child, kind: .wire)
        let retirement = await lifecycle.beginBarrier(owner: parent, kind: .retirement)
        let wire = await lifecycle.beginBarrier(owner: child, kind: .wire)

        let firstClose = Task {
            await lifecycle.close(owner: parent) {
                await events.record("cleanup-ran")
                return .success
            }
        }
        await events.waitFor("worker-entry")
        let barrierEvaluation = await events.waitForAny(["barrier-blocked", "barrier-clear"])
        XCTAssertEqual(barrierEvaluation, "barrier-blocked")
        let closing = await lifecycle.isClosingForTesting(parent)
        XCTAssertTrue(closing)
        let activeLeasesBeforeRelease = await lifecycle.activeLeaseCountForTesting(for: parent)
        XCTAssertEqual(activeLeasesBeforeRelease, 2)
        await assertEventCount(events, "cleanup-ran", 0)
        let rejectedLease = await lifecycle.acquire(owner: parent, session: session)
        XCTAssertNil(rejectedLease, "closing owner rejects new leases")
        let rejectedChildLease = await lifecycle.acquire(owner: child, session: session)
        XCTAssertNil(rejectedChildLease, "a parent close stops admission on its child facades")

        let secondClose = Task {
            await lifecycle.close(owner: parent) {
                await events.record("second-cleanup")
                return .notAttempted("close result must be shared")
            }
        }
        await lifecycle.release(parentLease)
        await lifecycle.release(childLease)
        let activeLeasesAfterRelease = await lifecycle.activeLeaseCountForTesting(for: parent)
        XCTAssertEqual(activeLeasesAfterRelease, 0)
        await assertEventCount(events, "cleanup-ran", 0)

        await lifecycle.completeBarrier(setup)
        await lifecycle.completeBarrier(retirement)
        await assertEventCount(events, "cleanup-ran", 0)
        await lifecycle.completeBarrier(wire)

        guard case .joined(.success) = await firstClose.value else { return XCTFail("first close result") }
        guard case .joined(.success) = await secondClose.value else { return XCTFail("concurrent close shares result") }
        await assertEventCount(events, "cleanup-ran", 1)
        await assertEventCount(events, "second-cleanup", 0)
        await assertEventCount(events, "worker-entry", 1)
        await assertEventCount(events, "worker-context-empty", 1)
    }

    func testReparentingFacadeMovesExistingLeaseAndBarrierCounts() async {
        let events = SMBPreparationTestEvents()
        let parent = SMBFacadeOwner(rawValue: 82)
        let child = SMBFacadeOwner(rawValue: 83)
        let newParent = SMBFacadeOwner(rawValue: 86)
        let session = sessionIdentity(generation: 10)
        let lifecycle = SMBOperationLifecycle(
            onBarrierEvaluationForTesting: { _, blocked in
                await events.record(blocked ? "parent-blocked" : "parent-clear")
            }
        )
        await lifecycle.registerFacade(parent)
        await lifecycle.registerFacade(newParent)
        await lifecycle.registerFacade(child, parent: parent)
        let lease = await lifecycle.acquire(owner: child, session: session)
        let barrier = await lifecycle.beginBarrier(owner: child, kind: .wire)
        guard let lease else { return XCTFail("child lease should be active before reparenting") }

        let parentLeasesBefore = await lifecycle.activeLeaseCountForTesting(for: parent)
        let parentBarriersBefore = await lifecycle.activeBarrierCountForTesting(for: parent)
        let newParentLeasesBefore = await lifecycle.activeLeaseCountForTesting(for: newParent)
        let newParentBarriersBefore = await lifecycle.activeBarrierCountForTesting(for: newParent)
        XCTAssertEqual(parentLeasesBefore, 1)
        XCTAssertEqual(parentBarriersBefore, 1)
        XCTAssertEqual(newParentLeasesBefore, 0)
        XCTAssertEqual(newParentBarriersBefore, 0)

        await lifecycle.registerFacade(child, parent: newParent)
        let parentLeasesAfter = await lifecycle.activeLeaseCountForTesting(for: parent)
        let parentBarriersAfter = await lifecycle.activeBarrierCountForTesting(for: parent)
        let newParentLeasesAfter = await lifecycle.activeLeaseCountForTesting(for: newParent)
        let newParentBarriersAfter = await lifecycle.activeBarrierCountForTesting(for: newParent)
        XCTAssertEqual(parentLeasesAfter, 0)
        XCTAssertEqual(parentBarriersAfter, 0)
        XCTAssertEqual(newParentLeasesAfter, 1)
        XCTAssertEqual(newParentBarriersAfter, 1)

        let closeTask = Task {
            await lifecycle.close(owner: newParent) {
                await events.record("parent-cleanup")
                return .success
            }
        }
        let evaluation = await events.waitForAny(["parent-blocked", "parent-clear"])
        XCTAssertEqual(evaluation, "parent-blocked", "existing child ownership moves under the newly registered parent")
        await assertEventCount(events, "parent-cleanup", 0)

        await lifecycle.release(lease)
        await assertEventCount(events, "parent-cleanup", 0, "the child wire barrier remains part of the parent subtree")
        await lifecycle.completeBarrier(barrier)
        guard case .joined(.success) = await closeTask.value else { return XCTFail("parent cleanup should run after both receipts clear") }
        await assertEventCount(events, "parent-cleanup", 1)
    }

    func testReparentingRejectsCycleWithoutChangingLeaseOrBarrierCounts() async {
        let parent = SMBFacadeOwner(rawValue: 90)
        let child = SMBFacadeOwner(rawValue: 91)
        let lifecycle = SMBOperationLifecycle()
        await lifecycle.registerFacade(parent)
        await lifecycle.registerFacade(child, parent: parent)
        guard let lease = await lifecycle.acquire(owner: child, session: sessionIdentity(generation: 10)) else {
            return XCTFail("child lease should be active before cycle rejection")
        }
        let barrier = await lifecycle.beginBarrier(owner: child, kind: .wire)

        await lifecycle.registerFacade(parent, parent: child)

        let parentLeases = await lifecycle.activeLeaseCountForTesting(for: parent)
        let parentBarriers = await lifecycle.activeBarrierCountForTesting(for: parent)
        let childLeases = await lifecycle.activeLeaseCountForTesting(for: child)
        let childBarriers = await lifecycle.activeBarrierCountForTesting(for: child)
        XCTAssertEqual(parentLeases, 1, "cycle rejection preserves the old parent lease count")
        XCTAssertEqual(parentBarriers, 1, "cycle rejection preserves the old parent barrier count")
        XCTAssertEqual(childLeases, 1, "cycle rejection does not double-count the child lease")
        XCTAssertEqual(childBarriers, 1, "cycle rejection does not double-count the child barrier")

        let countsStayedValid = parentLeases == 1
            && parentBarriers == 1
            && childLeases == 1
            && childBarriers == 1
        if countsStayedValid {
            await lifecycle.release(lease)
            await lifecycle.completeBarrier(barrier)
        }
    }

    func testReparentingWakesOldParentBarrierWaiterAfterCountsMove() async {
        let parent = SMBFacadeOwner(rawValue: 87)
        let child = SMBFacadeOwner(rawValue: 88)
        let newParent = SMBFacadeOwner(rawValue: 89)
        let waiterRegistered = SMBContinuationBooleanLatch()
        let waiterResumed = SMBContinuationCountBarrier()
        let lifecycle = SMBOperationLifecycle(
            onBarrierWaiterEventForTesting: { owner, event in
                guard owner == parent else { return }
                switch event {
                case .registered:
                    waiterRegistered.signal(true)
                case .resumed:
                    waiterResumed.signal()
                }
            }
        )
        await lifecycle.registerFacade(parent)
        await lifecycle.registerFacade(newParent)
        await lifecycle.registerFacade(child, parent: parent)
        guard let childLease = await lifecycle.acquire(owner: child, session: sessionIdentity(generation: 10)) else {
            return XCTFail("child lease should be active")
        }
        let childBarrier = await lifecycle.beginBarrier(owner: child, kind: .wire)

        let parentClose = Task {
            await lifecycle.close(owner: parent) { .success }
        }
        let didRegisterWaiter = await waiterRegistered.wait()
        XCTAssertTrue(didRegisterWaiter, "the old parent close has installed its waiter")

        await lifecycle.registerFacade(child, parent: newParent)
        let resumesAfterReparent = waiterResumed.currentCount
        XCTAssertEqual(resumesAfterReparent, 1, "reparenting itself wakes the now-ready old parent")
        if resumesAfterReparent == 0 {
            await lifecycle.expireClose(parent)
        }

        guard case .joined(let outcome) = await parentClose.value else {
            await lifecycle.release(childLease)
            await lifecycle.completeBarrier(childBarrier)
            return XCTFail("old parent close should finish when the child moves away")
        }
        if resumesAfterReparent == 1 {
            XCTAssertEqual(outcome, .success)
        } else {
            XCTAssertEqual(outcome, .failed(SMBCleanupFailure(
                description: "operation lease barrier exceeded the cleanup soft deadline",
                reason: "TREE_DISCONNECT was not sent: operations on the share did not finish within the cleanup time limit",
                isExpected: false
            )))
        }
        await lifecycle.release(childLease)
        await lifecycle.completeBarrier(childBarrier)
    }

    func testRetiredFacadeKeepsAncestryUntilItsLastLeaseIsReleased() async {
        let parent = SMBFacadeOwner(rawValue: 84)
        let child = SMBFacadeOwner(rawValue: 85)
        let lifecycle = SMBOperationLifecycle()
        await lifecycle.registerFacade(parent)
        await lifecycle.registerFacade(child, parent: parent)
        let lease = await lifecycle.acquire(owner: child, session: sessionIdentity(generation: 10))
        guard let lease else { return XCTFail("child lease should be active before retirement") }

        await lifecycle.retireFacade(child)
        let countsWhileLeaseIsActive = await lifecycle.recordCountsForTesting()
        let parentLeasesWhileLeaseIsActive = await lifecycle.activeLeaseCountForTesting(for: parent)
        XCTAssertEqual(countsWhileLeaseIsActive.parentRecords, 1)
        XCTAssertEqual(countsWhileLeaseIsActive.retiredFacades, 1)
        XCTAssertEqual(parentLeasesWhileLeaseIsActive, 1)

        await lifecycle.release(lease)
        let countsAfterLastRelease = await lifecycle.recordCountsForTesting()
        let parentLeasesAfterRelease = await lifecycle.activeLeaseCountForTesting(for: parent)
        XCTAssertEqual(countsAfterLastRelease.parentRecords, 0)
        XCTAssertEqual(countsAfterLastRelease.retiredFacades, 0)
        XCTAssertEqual(countsAfterLastRelease.leases, 0)
        XCTAssertEqual(parentLeasesAfterRelease, 0)
    }

    func testStaleInheritedAncestryDoesNotSkipCloseJoin() async {
        let events = SMBPreparationTestEvents()
        let gate = SMBPreparationTestGate(events: events, enteredName: "cleanup-entered")
        let owner = SMBFacadeOwner(rawValue: 90)
        let lifecycle = SMBOperationLifecycle(
            onWorkerEntryForTesting: { _ in await events.record("worker-entry") },
            onBarrierEvaluationForTesting: { _, blocked in
                await events.record(blocked ? "barrier-blocked" : "barrier-clear")
            }
        )
        await lifecycle.registerFacade(owner)
        let lease = await lifecycle.acquire(owner: owner, session: sessionIdentity(generation: 9))
        guard let lease else { return XCTFail("lease admission should start open") }
        let staleAncestry = await SMBOperationTaskContext.withLease(lease) {
            SMBOperationTaskContext.ancestry
        }
        await lifecycle.release(lease)

        let closeTask = Task {
            await SMBOperationTaskContext.$ancestry.withValue(staleAncestry) {
                let result = await lifecycle.close(owner: owner) {
                    await gate.pause()
                    return .success
                }
                await events.record("close-returned")
                return result
            }
        }
        await events.waitFor("cleanup-entered")
        await assertEventCount(events, "close-returned", 0, "an inactive inherited frame must still join")
        await gate.open()
        guard case .joined(.success) = await closeTask.value else { return XCTFail("stale ancestry should join") }
        await assertEventCount(events, "close-returned", 1)
    }

    /// A reconnect replaces the wire session while a `withTree` body still holds the parent lease taken on the old one,
    /// and the client session keeps its facade owner. The lease the new session hands out first must not reuse the ID
    /// of the one still active, or `withLease` traps (issue 207).
    func testLeasesFromTwoWireSessionsForTheSameOwnerStayDistinctWhileBothAreActive() async throws {
        let owner = SMBFacadeOwnerAllocator.make()
        let oldSession = SMBSession(host: "server", port: 445, credential: .anonymous, transport: InMemoryTransport())
        let newSession = SMBSession(host: "server", port: 445, credential: .anonymous, transport: InMemoryTransport())
        await oldSession.registerFacade(owner: owner)
        await newSession.registerFacade(owner: owner)
        let optionalOldLease = await oldSession.acquireOperationLease(owner: owner, tree: nil)
        let optionalNewLease = await newSession.acquireOperationLease(owner: owner, tree: nil)
        let oldLease = try XCTUnwrap(optionalOldLease)
        let newLease = try XCTUnwrap(optionalNewLease)
        guard oldLease.id != newLease.id else {
            // Entering both would trap the test process; fail instead so the regression reads as one failure.
            XCTFail("the new wire session reused the active lease ID \(newLease.id)")
            return
        }

        let bothActive = await SMBOperationTaskContext.withLease(oldLease) {
            await SMBOperationTaskContext.withLease(newLease) {
                SMBOperationTaskContext.hasActiveLease()
            }
        }
        XCTAssertTrue(bothActive)
        await oldSession.releaseOperationLease(oldLease)
        await newSession.releaseOperationLease(newLease)
        XCTAssertFalse(SMBOperationTaskContext.hasActiveLease())
    }

    func testSourceShapeOperationLifecycleWritesStayInsideTransition() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = root.appendingPathComponent("Sources/SMBee/SMBOperationLease.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        let nsSource = source as NSString
        let mutation = try NSRegularExpression(
            pattern: "(facadeParents|facadeExecutors|knownFacades|leases|subtreeLeaseCounts|subtreeBarrierCounts|barriers|closing|closeWorkers|barrierWaiters|nextBarrierSequence)"
                + "\\s*(\\[[^\\]]*\\])?\\s*(=|\\.(insert|remove|removeValue|updateValue|removeAll)\\b|\\+=)"
        )
        let matches = mutation.matches(in: source, range: NSRange(location: 0, length: nsSource.length))
        let start = nsSource.range(of: "private func transitionOperationLifecycle(")
        XCTAssertNotEqual(start.location, NSNotFound)
        let transition = memberRange(containing: start.location, source: source, nsSource: nsSource)
        let outside = matches.filter { !NSLocationInRange($0.range.location, transition) }
        let lines = outside.map { lineNumber($0.range.location, source: source) }
        XCTAssertEqual(lines, [], "operation lifecycle state writes escaped transition at lines \(lines)")
    }

    private func treeIdentity(id: UInt32, incarnation: UInt64) -> SMBTreeIdentity {
        SMBTreeIdentity(
            sessionInstance: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            generation: 1,
            treeId: id,
            incarnationSequence: incarnation
        )
    }

    private func requestIdentity(sequence: UInt64) -> SMBRequestIdentity {
        SMBRequestIdentity(
            sessionInstance: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            generation: 1,
            requestSequence: sequence
        )
    }

    private func sessionIdentity(generation: UInt64) -> SMBSessionIncarnationIdentity {
        SMBSessionIncarnationIdentity(
            sessionInstance: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
            generation: generation
        )
    }

    private func memberRange(containing location: Int, source: String, nsSource: NSString) -> NSRange {
        let afterStart = NSRange(location: location, length: nsSource.length - location)
        let nextMember = try? NSRegularExpression(pattern: "\\n    (private |fileprivate |nonisolated )*(func|var|let) ")
            .firstMatch(in: source, range: afterStart)
        let end = nextMember?.range.location ?? nsSource.length
        return NSRange(location: location, length: end - location)
    }

    private func lineNumber(_ location: Int, source: String) -> Int {
        source.prefix(location).filter { $0 == "\n" }.count + 1
    }

    private func assertEventCount(
        _ events: SMBPreparationTestEvents,
        _ event: String,
        _ expected: Int,
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let actual = await events.count(event)
        XCTAssertEqual(actual, expected, message, file: file, line: line)
    }
}
