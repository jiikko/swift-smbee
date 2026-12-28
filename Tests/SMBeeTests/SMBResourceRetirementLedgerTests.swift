import Foundation
import XCTest
@testable import SMBee

final class SMBResourceRetirementLedgerTests: SMBeeTestCase {
    private let sessionInstance = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!

    func testNextAttemptStateFollowsTheTransitionTable() {
        let states: [SMBCleanupAttemptState?] = [nil, .sending, .draining(5), .retiredUnknown]
        let tree = SMBTreeIdentity(sessionInstance: sessionInstance, generation: 1, treeId: 1, incarnationSequence: 1)
        let cases: [(String, SMBCleanupLedgerTransition, [SMBCleanupAttemptState?])] = [
            ("beginAttempt", .beginAttempt, [.sending, .sending, .draining(5), .retiredUnknown]),
            ("retire", .retireUnsentForDeadline, [nil, .retiredUnknown, .draining(5), .retiredUnknown]),
            ("abandon", .abandonUnsent, [nil, nil, .draining(5), .retiredUnknown]),
            ("beginDrain", .beginDrain(messageId: 9), [nil, .draining(9), .draining(5), .retiredUnknown]),
            ("final(same) ok", .finalResponse(messageId: 5, succeeded: true), [nil, nil, nil, nil]),
            ("final(same) failed", .finalResponse(messageId: 5, succeeded: false),
             [nil, .retiredUnknown, .retiredUnknown, .retiredUnknown]),
            ("final(other) ok", .finalResponse(messageId: 6, succeeded: true), [nil, nil, .draining(5), nil]),
            ("treeDisconnected", .treeDisconnected(tree), [nil, .sending, .draining(5), .retiredUnknown]),
            ("terminal", .terminal, [nil, nil, nil, nil])
        ]
        for (name, transition, expected) in cases {
            for (state, next) in zip(states, expected) {
                XCTAssertEqual(
                    SMBResourceRetirementLedger.nextAttemptState(after: state, transition),
                    next,
                    "\(name) from \(String(describing: state))"
                )
            }
        }
    }

    func testFileAttemptIgnoresAnotherOwnerAndOnlyItsOwnerSettlesIt() {
        var ledger = SMBResourceRetirementLedger()
        let key = fileKey(ledger: &ledger, treeId: 4)
        let owner = requestIdentity(11)
        let staleOwner = requestIdentity(10)

        XCTAssertTrue(ledger.transitionCleanupLedger(key, owner: owner, .retireUnsentForDeadline) == (nil, false),
                      "only beginAttempt creates an entry")
        XCTAssertTrue(ledger.transitionCleanupLedger(key, owner: owner, .beginAttempt) == (.sending, true))
        XCTAssertTrue(ledger.transitionCleanupLedger(key, owner: staleOwner, .retireUnsentForDeadline) == (.sending, false),
                      "an older attempt cannot retire a newer owner")
        XCTAssertTrue(ledger.transitionCleanupLedger(key, owner: nil, .abandonUnsent) == (.sending, false))
        XCTAssertTrue(ledger.transitionCleanupLedger(key, owner: owner, .retireUnsentForDeadline) == (.retiredUnknown, true))
        XCTAssertTrue(ledger.transitionCleanupLedger(key, owner: owner, .retireUnsentForDeadline) == (.retiredUnknown, false))
        XCTAssertTrue(ledger.transitionCleanupLedger(key, owner: owner, .finalResponse(messageId: 1, succeeded: false))
                      == (.retiredUnknown, false))
        XCTAssertTrue(ledger.transitionCleanupLedger(key, owner: staleOwner, .finalResponse(messageId: 1, succeeded: true))
                      == (.retiredUnknown, false))
        XCTAssertTrue(ledger.transitionCleanupLedger(key, owner: owner, .finalResponse(messageId: 1, succeeded: true)) == (nil, true))
        XCTAssertNil(ledger.cleanupLedger[key])
    }

    func testTerminalClearsEveryFileAttemptRegardlessOfOwner() {
        var ledger = SMBResourceRetirementLedger()
        let first = fileKey(ledger: &ledger, treeId: 1)
        let second = fileKey(ledger: &ledger, treeId: 2)
        _ = ledger.transitionCleanupLedger(first, owner: requestIdentity(1), .beginAttempt)
        _ = ledger.transitionCleanupLedger(second, owner: requestIdentity(2), .beginAttempt)

        XCTAssertTrue(ledger.transitionCleanupLedger(nil, owner: nil, .terminal) == (nil, true))
        XCTAssertTrue(ledger.cleanupLedger.isEmpty)
        XCTAssertTrue(ledger.transitionCleanupLedger(nil, owner: nil, .terminal) == (nil, false), "an empty ledger has no change to report")
    }

    func testTreeDisconnectDropsOnlyThatTreesRetiredFileAttemptsForTheRetiringOwner() {
        var ledger = SMBResourceRetirementLedger()
        let tree = ledger.registerTreeIdentity(treeId: 7, sessionInstance: sessionInstance, generation: 1)
        let otherTree = ledger.registerTreeIdentity(treeId: 8, sessionInstance: sessionInstance, generation: 1)
        let retired = SMBFileIdLedgerKey(bytes: Array(repeating: 1, count: 16), treeIdentity: tree)
        let sending = SMBFileIdLedgerKey(bytes: Array(repeating: 2, count: 16), treeIdentity: tree)
        let otherTreeRetired = SMBFileIdLedgerKey(bytes: Array(repeating: 1, count: 16), treeIdentity: otherTree)
        for key in [retired, sending, otherTreeRetired] {
            _ = ledger.transitionCleanupLedger(key, owner: requestIdentity(1), .beginAttempt)
        }
        _ = ledger.transitionCleanupLedger(retired, owner: requestIdentity(1), .retireUnsentForDeadline)
        _ = ledger.transitionCleanupLedger(otherTreeRetired, owner: requestIdentity(1), .retireUnsentForDeadline)
        let treeOwner = requestIdentity(30)
        _ = ledger.transitionTreeLifecycle(tree, owner: treeOwner, event: .beginQuarantine)

        XCTAssertTrue(ledger.transitionCleanupLedger(nil, owner: treeOwner, .treeDisconnected(tree)) == (nil, false),
                      "a quarantined Tree that is not retired keeps its FileId attempts")
        _ = ledger.transitionTreeLifecycle(tree, owner: treeOwner, event: .retire)
        XCTAssertTrue(ledger.transitionCleanupLedger(nil, owner: requestIdentity(31), .treeDisconnected(tree)) == (nil, false),
                      "only the owner that retired the Tree can drop its attempts")
        XCTAssertTrue(ledger.transitionCleanupLedger(nil, owner: treeOwner, .treeDisconnected(tree)) == (nil, true))

        XCTAssertNil(ledger.cleanupLedger[retired])
        XCTAssertEqual(ledger.cleanupLedger[sending]?.state, .sending)
        XCTAssertEqual(ledger.cleanupLedger[otherTreeRetired]?.state, .retiredUnknown)
    }

    func testTreeLifecycleRequiresTheQuarantineOwnerAndForgetsTheRetiredIdentity() {
        var ledger = SMBResourceRetirementLedger()
        let tree = ledger.registerTreeIdentity(treeId: 7, sessionInstance: sessionInstance, generation: 1)
        let owner = requestIdentity(21)
        let staleOwner = requestIdentity(19)

        XCTAssertNil(ledger.transitionTreeLifecycle(tree, owner: owner, event: .retire), "retire needs a quarantine first")
        XCTAssertEqual(ledger.transitionTreeLifecycle(tree, owner: owner, event: .beginQuarantine), .quarantined)
        XCTAssertEqual(ledger.transitionTreeLifecycle(tree, owner: staleOwner, event: .retire), .quarantined)
        XCTAssertEqual(ledger.transitionTreeLifecycle(tree, owner: owner, event: .forgetRetired), .quarantined)
        XCTAssertEqual(ledger.transitionTreeLifecycle(tree, owner: owner, event: .retire), .retired)
        XCTAssertEqual(ledger.treeIdentityByTreeId[7], tree)

        XCTAssertNil(ledger.transitionTreeLifecycle(tree, owner: owner, event: .forgetRetired))
        XCTAssertFalse(ledger.hasBegunCleanup(of: tree))
        XCTAssertNil(ledger.treeIdentityByTreeId[7])
    }

    func testForgettingARetiredTreeKeepsANewerIncarnationOfTheTreeId() {
        var ledger = SMBResourceRetirementLedger()
        let old = ledger.registerTreeIdentity(treeId: 7, sessionInstance: sessionInstance, generation: 1)
        let owner = requestIdentity(21)
        _ = ledger.transitionTreeLifecycle(old, owner: owner, event: .beginQuarantine)
        _ = ledger.transitionTreeLifecycle(old, owner: owner, event: .retire)
        let newer = ledger.registerTreeIdentity(treeId: 7, sessionInstance: sessionInstance, generation: 1)
        XCTAssertNotEqual(old, newer)

        XCTAssertNil(ledger.transitionTreeLifecycle(old, owner: owner, event: .forgetRetired))
        XCTAssertEqual(ledger.treeIdentityByTreeId[7], newer)
    }

    func testTreeCleanupAttemptIgnoresAnotherOwnerAndTerminalRemovesIt() {
        var ledger = SMBResourceRetirementLedger()
        let tree = ledger.registerTreeIdentity(treeId: 3, sessionInstance: sessionInstance, generation: 1)
        let owner = requestIdentity(40)

        XCTAssertEqual(ledger.transitionTreeCleanupLedger(tree, owner: owner, event: .beginAttempt), .sending)
        XCTAssertEqual(ledger.transitionTreeCleanupLedger(tree, owner: requestIdentity(39), event: .abandonUnsent), .sending)
        XCTAssertEqual(ledger.transitionTreeCleanupLedger(tree, owner: owner, event: .beginDrain(messageId: 8)), .draining(8))
        XCTAssertNil(ledger.transitionTreeCleanupLedger(tree, owner: owner, event: .terminal))
    }

    func testOnlyACleanupThatFailedItsCallerCounts() {
        var ledger = SMBResourceRetirementLedger()
        let tree = ledger.registerTreeIdentity(treeId: 3, sessionInstance: sessionInstance, generation: 1)
        let unanswered = fileKey(ledger: &ledger, treeId: 4)
        let refused = fileKey(ledger: &ledger, treeId: 5)
        let owner = requestIdentity(42)

        _ = ledger.transitionCleanupLedger(unanswered, owner: owner, .beginAttempt)
        _ = ledger.transitionCleanupLedger(refused, owner: owner, .beginAttempt)
        ledger.beginTreeCleanup(tree, owner: owner)
        XCTAssertEqual(ledger.failedCleanupCount, 0, "each still has time")

        _ = ledger.transitionCleanupLedger(unanswered, owner: owner, .beginDrain(messageId: 8))
        XCTAssertEqual(ledger.failedCleanupCount, 1)
        _ = ledger.transitionCleanupLedger(refused, owner: owner, .finalResponse(messageId: 9, succeeded: false))
        XCTAssertEqual(ledger.failedCleanupCount, 2)
        ledger.retireTreeCleanupUnsentForDeadline(tree, owner: owner)
        XCTAssertEqual(ledger.failedCleanupCount, 3)

        _ = ledger.transitionCleanupLedger(unanswered, owner: owner, .finalResponse(messageId: 8, succeeded: true))
        XCTAssertEqual(ledger.failedCleanupCount, 2, "a late answer resolves it")
    }

    func testATreeCleanupGivenUpAtItsDeadlineStaysUnresolvedAndEndsTheQuarantine() {
        var ledger = SMBResourceRetirementLedger()
        let tree = ledger.registerTreeIdentity(treeId: 3, sessionInstance: sessionInstance, generation: 1)
        let owner = requestIdentity(41)
        ledger.beginTreeCleanup(tree, owner: owner)

        ledger.retireTreeCleanupUnsentForDeadline(tree, owner: owner)

        XCTAssertEqual(ledger.treeCleanupLedger[tree]?.state, .retiredUnknown,
                       "the server may still hold the tree, so the cleanup keeps counting toward the limit that closes the connection")
        XCTAssertFalse(ledger.admitsTreeDisconnect(of: tree, owner: owner), "the TREE_DISCONNECT was given up")
        XCTAssertEqual(ledger.transitionTreeLifecycle(tree, owner: owner, event: .forgetRetired), .retiredUnknown,
                       "only a tree the server confirmed gone is forgotten")
        XCTAssertTrue(ledger.hasBegunCleanup(of: tree))
    }

    func testOnlyTheRequestThatQuarantinedATreeMayDisconnectItAndOnlyUntilTheServerAnswers() {
        var ledger = SMBResourceRetirementLedger()
        let tree = ledger.registerTreeIdentity(treeId: 5, sessionInstance: sessionInstance, generation: 1)
        let otherTree = ledger.registerTreeIdentity(treeId: 6, sessionInstance: sessionInstance, generation: 1)
        let owner = requestIdentity(50)
        XCTAssertFalse(ledger.hasBegunCleanup(of: tree))
        XCTAssertFalse(ledger.admitsTreeDisconnect(of: tree, owner: owner), "the tree is still in use")

        ledger.beginTreeCleanup(tree, owner: owner)

        XCTAssertTrue(ledger.hasBegunCleanup(of: tree))
        XCTAssertFalse(ledger.hasBegunCleanup(of: otherTree))
        XCTAssertTrue(ledger.admitsTreeDisconnect(of: tree, owner: owner))
        XCTAssertFalse(ledger.admitsTreeDisconnect(of: tree, owner: requestIdentity(51)))

        ledger.resolveTreeCleanup(tree, owner: owner, messageId: 9, succeeded: true)

        XCTAssertTrue(ledger.hasBegunCleanup(of: tree))
        XCTAssertFalse(ledger.admitsTreeDisconnect(of: tree, owner: owner))
    }

    private func fileKey(ledger: inout SMBResourceRetirementLedger, treeId: UInt32) -> SMBFileIdLedgerKey {
        let tree = ledger.registerTreeIdentity(treeId: treeId, sessionInstance: sessionInstance, generation: 1)
        return SMBFileIdLedgerKey(bytes: Array(repeating: UInt8(truncatingIfNeeded: treeId), count: 16), treeIdentity: tree)
    }

    private func requestIdentity(_ sequence: UInt64) -> SMBRequestIdentity {
        SMBRequestIdentity(sessionInstance: sessionInstance, generation: 1, requestSequence: sequence)
    }
}
