import Foundation
import XCTest
@testable import SMBee

/// issue 152: a tree's facade is registered once, when the tree is made, and a retired facade does not come back.
final class SMBTreeFacadeRegistrationTests: SMBeeTestCase {
    func testAFacadeRetiredByACloseThatCouldNotPrepareStaysRetired() async throws {
        let session = SMBSession(host: "server", port: 445, credential: .anonymous, transport: InMemoryTransport(inbound: []))
        let treeId: UInt32 = 7
        let unpublished = SMBTreeIdentity(sessionInstance: UUID(), generation: 0, treeId: treeId, incarnationSequence: 0)
        let tree = await SMBClientTreeSession.make(session: session, treeId: treeId, treeIdentity: unpublished)
        let registered = await session.operationLifecycleRecordCountsForTesting().facades

        let outcome = await tree.closeReporting()
        await tree.prepareCloseIntentForParentClose()

        XCTAssertEqual(outcome, .notAttempted("TREE_DISCONNECT could not register cleanup intent"))
        XCTAssertEqual(registered, 1)
        let remaining = await session.operationLifecycleRecordCountsForTesting().facades
        XCTAssertEqual(remaining, 0)
        do {
            _ = try await tree.stat(path: "a")
            XCTFail("a closed tree must refuse operations")
        } catch SMBError.treeUnavailable(treeId: treeId, operation: "QUERY_INFO") {
        }
    }

    /// Issue 268: the TREE_DISCONNECT that is not a tree's own close registers a facade of its own, and leaves no record of it.
    func testABestEffortTreeDisconnectLeavesNoRecordOfItsFacade() async throws {
        let transport = SMBContinuationWatchTransport()
        let session = await makeSessionWithPublishedTree(transport: transport)
        let before = await session.operationLifecycleRecordCountsForTesting()

        let treeId = Self.treeId
        let disconnect = Task { await session.bestEffortTreeDisconnect(treeId: treeId) }
        try await smbIssue102AwaitWithTimeout("TREE_DISCONNECT is sent") {
            try await transport.waitForCommand(SMB2Commands.treeDisconnect)
        }
        try transport.completeTreeDisconnect()
        guard case .success = await disconnect.value else { return XCTFail("TREE_DISCONNECT should succeed") }

        let after = await session.operationLifecycleRecordCountsForTesting()
        XCTAssertEqual(after.facades, before.facades)
        XCTAssertEqual(after.closeWorkers, 0)
        XCTAssertEqual(after.parentRecords, before.parentRecords)
        XCTAssertEqual(after.executorRecords, before.executorRecords)
        XCTAssertEqual(after.retiredFacades, 0)
        await session.closeTransportAndWait(cause: "best_effort_tree_disconnect_records_test_complete")
    }

    /// Issue 268: a TREE_DISCONNECT on a session whose connection already ended is not attempted, and its facade is not
    /// left behind.
    func testABestEffortTreeDisconnectThatCannotPrepareLeavesNoRecordOfItsFacade() async throws {
        let transport = SMBContinuationWatchTransport()
        let session = await makeSessionWithPublishedTree(transport: transport)
        await session.closeTransportAndWait(cause: "best_effort_tree_disconnect_after_close_test")
        let before = await session.operationLifecycleRecordCountsForTesting()

        let outcome = await session.bestEffortTreeDisconnect(treeId: Self.treeId)

        XCTAssertEqual(outcome, .notAttempted("TREE_DISCONNECT Tree is unavailable"))
        let after = await session.operationLifecycleRecordCountsForTesting()
        XCTAssertEqual(after.facades, before.facades)
        XCTAssertEqual(after.executorRecords, before.executorRecords)
        XCTAssertEqual(after.retiredFacades, 0)
    }

    private static let treeId: UInt32 = 0x0268

    private func makeSessionWithPublishedTree(transport: SMBContinuationWatchTransport) async -> SMBSession {
        let session = SMBSession(host: "server", port: 445, credential: .anonymous, transport: transport, initialCredits: 8)
        await session.installSenderLoopStateForTesting(sessionId: 0x1122_3344_5566_7788, firstMessageId: 10)
        _ = await session.ensureTreeIdentity(treeId: Self.treeId)
        return session
    }

    private enum LifecycleEvent: CaseIterable {
        case acquireFirst, acquireSecond, stopAdmission, retire, releaseFirst, releaseSecond
    }

    private static func orders(of events: [LifecycleEvent]) -> [[LifecycleEvent]] {
        guard !events.isEmpty else { return [[]] }
        return events.indices.flatMap { index -> [[LifecycleEvent]] in
            var rest = events
            let first = rest.remove(at: index)
            return orders(of: rest).map { [first] + $0 }
        }
    }

    /// Every order of two operations, stopping admission and retiring a child facade, after it was registered once (the
    /// make of a tree): no lease starts after the stop or the retire, and once the leases end no record of the child is
    /// left. Registering a retired owner again is not covered: the harness accepts it (issue 152, 案 B not taken) and
    /// production does not do it for a tree.
    func testNoOrderOfLeasesAndRetirementLeavesALeaseOrARecordAfterRetirement() async {
        let session = SMBSessionIncarnationIdentity(sessionInstance: UUID(), generation: 0)
        let orders = Self.orders(of: LifecycleEvent.allCases).filter { order in
            order.firstIndex(of: .acquireFirst)! < order.firstIndex(of: .releaseFirst)!
                && order.firstIndex(of: .acquireSecond)! < order.firstIndex(of: .releaseSecond)!
        }
        XCTAssertEqual(orders.count, 180)
        for order in orders {
            let lifecycle = SMBOperationLifecycle()
            let parent = SMBFacadeOwnerAllocator.make()
            let child = SMBFacadeOwnerAllocator.make()
            await lifecycle.registerFacade(parent)
            await lifecycle.registerFacade(child, parent: parent)
            var first: SMBOperationLease?
            var second: SMBOperationLease?
            var admissionEnded = false
            for event in order {
                switch event {
                case .acquireFirst, .acquireSecond:
                    let lease = await lifecycle.acquire(owner: child, session: session)
                    XCTAssertEqual(lease == nil, admissionEnded, "\(order)")
                    if event == .acquireFirst { first = lease } else { second = lease }
                case .stopAdmission:
                    await lifecycle.stopAdmission(child)
                    admissionEnded = true
                case .retire:
                    await lifecycle.retireFacade(child)
                    admissionEnded = true
                case .releaseFirst:
                    if let first { await lifecycle.release(first) }
                case .releaseSecond:
                    if let second { await lifecycle.release(second) }
                }
            }
            let counts = await lifecycle.recordCountsForTesting()
            XCTAssertEqual(counts.facades, 1, "only the parent stays registered: \(order)")
            XCTAssertEqual(counts.leases, 0, "\(order)")
            XCTAssertEqual(counts.parentRecords, 0, "\(order)")
            XCTAssertEqual(counts.retiredFacades, 0, "\(order)")
            let parentLeases = await lifecycle.activeLeaseCountForTesting(for: parent)
            XCTAssertEqual(parentLeases, 0, "\(order)")
            let refused = await lifecycle.acquire(owner: child, session: session)
            XCTAssertNil(refused, "\(order)")
        }
    }
}
