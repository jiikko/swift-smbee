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
        await tree.prepareCloseIntentIfMatching(session: session, treeId: treeId)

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
}
