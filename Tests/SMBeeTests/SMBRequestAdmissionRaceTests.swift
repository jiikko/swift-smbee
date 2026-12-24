import Foundation
import XCTest
@testable import SMBee

/// A task that does not prefer the session's executor lets other work of the session run at every `await`, even at the call that hands
/// over its continuation. The tests put that other work into each turn around the call: whoever waits is always answered (issue 0341).
final class SMBRequestAdmissionRaceTests: SMBeeTestCase {
    func testTheCallerHearsThatTheConnectionEndedWhileItsRequestWentToTheQueue() async throws {
        for turns in 0...4 {
            let session = await makeSession()
            session.sessionExecutor.setExecutionObserverForTesting { observation in
                guard observation.point == .creditReservationFastPath else { return }
                Task(executorPreference: session.sessionExecutor) {
                    for _ in 0..<turns { await goRoundTheQueue() }
                    await session.closeTransport(cause: "test")
                }
            }

            do {
                try await smbIssue102AwaitWithTimeout("the connection ended \(turns) turns after the credit") { try await session.echo() }
                XCTFail("nobody answered the ECHO, \(turns) turns after the credit")
            } catch SMBTransportError.connectionClosed {}
            await end(session)
        }
    }

    func testASecondCloseOfATreeHearsThatTheFirstIsPrepared() async throws {
        for turns in 0...30 {
            let session = await makeSession()
            let ensured = await session.ensureTreeIdentity(treeId: 0xA)
            let tree = try XCTUnwrap(ensured)
            let begun = SMBContinuationBooleanLatch()
            let goOn = SMBContinuationBooleanLatch()
            await session.setTreeCleanupQuarantineBegunHookForTesting { _ in
                begun.signal(true)
                _ = await goOn.wait()
            }
            let first = Task(executorPreference: session.sessionExecutor) {
                await session.prepareTreeCleanupIntent(tree, facadeOwner: SMBFacadeOwnerAllocator.make())
            }
            _ = await begun.wait()

            let heard = try await smbIssue102AwaitWithTimeout("the first close went on \(turns) turns before the second") {
                await session.prepareTreeCleanupIntent(tree, turns: turns, afterSignalling: goOn)
            }
            let intent = await first.value
            XCTAssertNotNil(intent)
            XCTAssertEqual(heard?.owner, intent?.owner, "the first close went on \(turns) turns before the second")
            await end(session)
        }
    }

    private func makeSession() async -> SMBSession {
        let session = SMBSession(
            host: "server", port: 445, credential: .anonymous, transport: ControlledReceiveTransport(), initialCredits: 1
        )
        await session.setWireStateForTesting(sessionId: 1, nextMessageId: 10)
        return session
    }

    private func end(_ session: SMBSession) async {
        session.sessionExecutor.setExecutionObserverForTesting(nil)
        await session.closeTransportAndWait(cause: "test_end")
    }
}

private extension SMBSession {
    func prepareTreeCleanupIntent(
        _ tree: SMBTreeIdentity,
        turns: Int,
        afterSignalling latch: SMBContinuationBooleanLatch
    ) async -> SMBTreeCleanupIntent? {
        latch.signal(true)
        for _ in 0..<turns { await goRoundTheQueue() }
        return await prepareTreeCleanupIntent(tree, facadeOwner: SMBFacadeOwnerAllocator.make())
    }

    /// For a task that does not prefer the session's executor, which leaves the actor at the call and comes back to it.
    private func goRoundTheQueue() async {
        _ = pendingCountForTesting()
    }
}

/// For a task that prefers the session's executor.
private func goRoundTheQueue() async {
    await withUnsafeContinuation { $0.resume() }
}
