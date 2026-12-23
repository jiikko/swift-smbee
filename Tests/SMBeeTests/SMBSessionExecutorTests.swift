import XCTest
@testable import SMBee

final class SMBSessionExecutorTests: SMBeeTestCase {
    func testTaskPreferenceForDirectAndStructuredTasks() async throws {
        let executor = SMBSessionExecutor(label: "SMBee.session.executor-test")

        let preferredTask = Task(executorPreference: executor) {
            executor.executionContextForTesting(.preferredTask)
        }
        let preferred = await preferredTask.value
        assertUsesExecutor(preferred)

        let ordinaryTask = await withTaskExecutorPreference(executor, isolation: nil) {
            await Task {
                executor.executionContextForTesting(.ordinaryTask)
            }.value
        }
        XCTAssertFalse(ordinaryTask.isOnExecutorQueue)
        XCTAssertFalse(ordinaryTask.taskExecutorMatches)

        let inheritedChild = await withTaskExecutorPreference(executor, isolation: nil) {
            await withTaskGroup(of: SMBSessionExecutorObservation.self) { group in
                group.addTask {
                    executor.executionContextForTesting(.taskGroupChild)
                }
                return await group.next()
            }
        }
        let child = try XCTUnwrap(inheritedChild)
        assertUsesExecutor(child)

        let nilPreference = await withTaskExecutorPreference(executor, isolation: nil) {
            await withTaskExecutorPreference(nil, isolation: nil) {
                executor.executionContextForTesting(.nilPreference)
            }
        }
        assertUsesExecutor(nilPreference)

        let detachedTask = Task.detached {
            executor.executionContextForTesting(.detachedTask)
        }
        let detached = await detachedTask.value
        XCTAssertFalse(detached.isOnExecutorQueue)
        XCTAssertFalse(detached.taskExecutorMatches)

        let explicitActor = await withTaskExecutorPreference(executor, isolation: nil) {
            await MainActor.run {
                MainActor.preconditionIsolated()
                return executor.executionContextForTesting(.explicitActor)
            }
        }
        XCTAssertFalse(explicitActor.isOnExecutorQueue)
    }

    func testSessionActorSenderAndReaderUseOneSessionExecutor() async throws {
        let response = try echoResponse(messageId: 0, sessionId: 1)
        let transport = InMemoryTransport(inbound: try DirectTCPFraming.frame(response))
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: transport
        )
        let (stream, continuation) = AsyncStream.makeStream(of: SMBSessionExecutorObservation.self)
        session.sessionExecutor.setExecutionObserverForTesting { observation in
            continuation.yield(observation)
        }

        let actorContext = await session.executionContextForTesting()
        XCTAssertTrue(actorContext.isOnExecutorQueue)
        await session.installSenderLoopStateForTesting(sessionId: 1)
        try await session.echoThroughSenderLoopForTesting()
        await session.waitForActiveSendTasksForTesting()
        await session.closeTransportAndWait(cause: "session_executor_placement_test")
        continuation.finish()

        var observations: [SMBSessionExecutorObservation] = []
        for await observation in stream {
            observations.append(observation)
        }
        assertSessionExecutorPlacements(
            observations,
            on: session.sessionExecutor,
            required: [.senderTask, .senderLoop, .creditReservationFastPath, .readerTask, .readerLoop, .closeJoin]
        )
        XCTAssertEqual(session.sessionExecutor.executionContextForTesting(.sessionActor).executorIdentity, actorContext.executorIdentity)

        let secondSession = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: InMemoryTransport()
        )
        let secondActorContext = await secondSession.executionContextForTesting()
        XCTAssertNotEqual(actorContext.executorIdentity, secondActorContext.executorIdentity)
    }

    func testTimerCleanupAndTerminalizerTasksUseSessionExecutor() async throws {
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: InMemoryTransport(mode: .waitUntilClosed),
            requestTimeoutSleeper: { _ in },
            cleanupTimeoutSleeper: { _ in }
        )
        let (stream, continuation) = AsyncStream.makeStream(of: SMBSessionExecutorObservation.self)
        session.sessionExecutor.setExecutionObserverForTesting { observation in
            continuation.yield(observation)
        }

        let timeout = await session.startRequestTimeoutForTesting()
        await timeout.value
        await session.closeTransportAndWait(cause: "before_cleanup_executor_test")
        await session.disconnect(treeId: 1)
        await session.beginWireDrainTerminalizationForTesting()
        await session.waitForWireDrainTerminalizationCountForTesting(atLeast: 1)
        continuation.finish()

        var allObservations: [SMBSessionExecutorObservation] = []
        var observations: [SMBSessionExecutorProbePoint: SMBSessionExecutorObservation] = [:]
        for await observation in stream {
            allObservations.append(observation)
            observations[observation.point] = observation
        }
        assertSessionExecutorPlacements(
            allObservations,
            on: session.sessionExecutor,
            required: [.requestTimeoutWake, .cleanupDisconnectTask, .terminalizerTask, .closeJoin, .creditFailureTask]
        )

        for point in [
            SMBSessionExecutorProbePoint.requestTimeoutWake,
            .cleanupDisconnectTask,
            .terminalizerTask,
            .closeJoin
        ] {
            let observation = try XCTUnwrap(observations[point], "missing execution probe for \(point)")
            assertUsesExecutor(observation)
        }
    }

    func testCleanupTimeoutAndDrainTimerTasksUseSessionExecutor() async throws {
        let cleanupSleeper = ManualSMBSleeper()
        let drainSleeper = ManualSMBSleeper()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: InMemoryTransport(mode: .waitUntilClosed),
            cleanupTimeout: .seconds(5),
            requestTimeout: .seconds(7),
            sessionTime: cleanupSleeper.sessionTime,
            requestTimeoutSleeper: { try await drainSleeper.sleep(for: $0) },
            cleanupTimeoutSleeper: { try await cleanupSleeper.sleep(for: $0) }
        )
        let executorEvents = SMBSessionExecutorObservationRecorder()
        session.sessionExecutor.setExecutionObserverForTesting { executorEvents.append($0) }

        let registeredClose = Task {
            try await session.parkCleanupPendingForTesting(
                messageId: 10,
                sessionId: 1,
                treeId: 1,
                fileId: [UInt8](repeating: 0x10, count: 16)
            )
        }
        try await smbIssue102AwaitWithTimeout("registered cleanup timer sleeps") {
            try await cleanupSleeper.waitUntilCallCount(
                atLeast: 1,
                timeout: .seconds(60),
                sleeper: { try await Task.sleep(for: $0) }
            )
        }
        XCTAssertTrue(cleanupSleeper.fireNext())
        do {
            try await smbIssue102AwaitWithTimeout("registered cleanup timeout releases its caller") {
                try await registeredClose.value
            }
            XCTFail("registered cleanup unexpectedly completed")
        } catch SMBTransportError.timedOut {
        }

        let (sentCloseParked, sentCloseParkedContinuation) = AsyncStream.makeStream(of: Void.self)
        let sentClose = Task {
            try await session.parkCleanupPendingForTesting(
                messageId: 11,
                sessionId: 1,
                treeId: 1,
                fileId: [UInt8](repeating: 0x11, count: 16),
                onRegistered: { sentCloseParkedContinuation.yield(()) }
            )
        }
        try await smbIssue102AwaitWithTimeout("sent cleanup request is parked") {
            var iterator = sentCloseParked.makeAsyncIterator()
            _ = await iterator.next()
        }
        sentCloseParkedContinuation.finish()
        try await smbIssue102AwaitWithTimeout("sent cleanup timeout sleeps") {
            try await cleanupSleeper.waitUntilCallCount(
                atLeast: 2,
                timeout: .seconds(60),
                sleeper: { try await Task.sleep(for: $0) }
            )
        }
        await session.markRequestSentWithoutReaderForTesting(messageId: 11)
        XCTAssertTrue(cleanupSleeper.fireNext())
        do {
            try await smbIssue102AwaitWithTimeout("sent cleanup timeout releases its caller") {
                try await sentClose.value
            }
            XCTFail("sent cleanup unexpectedly completed")
        } catch SMBTransportError.timedOut {
        }
        try await smbIssue102AwaitWithTimeout("fixed cleanup hard deadline sleeps") {
            try await cleanupSleeper.waitUntilCallCount(
                atLeast: 3,
                timeout: .seconds(60),
                sleeper: { try await Task.sleep(for: $0) }
            )
        }
        XCTAssertEqual(cleanupSleeper.requestedDurations, [.seconds(5), .seconds(5), .seconds(7)])
        XCTAssertEqual(drainSleeper.callCount, 0, "scoped cleanup no longer uses a second request-timeout adapter")
        XCTAssertTrue(cleanupSleeper.fireNext())
        try await smbIssue102AwaitWithTimeout("cleanup drain timeout closes the session") {
            while !executorEvents.contains(.cleanupDrainTimeoutWake) {
                await Task.yield()
            }
        }

        await session.closeTransportAndWait(cause: "cleanup_timer_executor_test_complete")
        assertSessionExecutorPlacements(
            executorEvents.allObservations,
            on: session.sessionExecutor,
            required: [.cleanupTimeoutWake, .cleanupDrainTimeoutWake, .closeJoin]
        )
    }

    func testRecursiveActionCallbackUsesTheSessionExecutor() async throws {
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: InMemoryTransport()
        )
        let client = SMBClientSession(session: session, treeId: 1)
        let callbackExecution = SMBCallbackExecutionRecorder()

        try await client.delete(path: "dry-run.txt", dryRun: true) { _ in
            callbackExecution.record(on: session.sessionExecutor)
        }

        let observation = try XCTUnwrap(callbackExecution.observation)
        XCTAssertTrue(observation.isOnExecutorQueue)
        XCTAssertTrue(observation.taskExecutorMatches)
    }

    func testRecursiveTransferActionsUseAnExecutorOfTheTransfer() async throws {
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: InMemoryTransport()
        )
        let client = SMBClientSession(session: session, treeId: 1)
        let localDirectory = try makeScratchDirectory()
        for name in ["a.txt", "b.txt"] {
            try Data().write(to: localDirectory.appendingPathComponent(name))
        }
        let recorder = TaskExecutorRecorder()

        try await client.uploadDirectory(
            path: "", localDirectory: localDirectory, dryRun: true, onAction: { _ in recorder.recordCurrent() }
        )

        XCTAssertEqual(recorder.executors.count, 2)
        let executor = try XCTUnwrap(recorder.executors.first ?? nil, "the action ran on the caller's own task")
        XCTAssertTrue(recorder.executors.allSatisfy { $0 == executor })
        XCTAssertNotEqual(executor, session.sessionExecutor.asUnownedTaskExecutor())
    }

    private func assertUsesExecutor(
        _ observation: SMBSessionExecutorObservation,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(observation.isOnExecutorQueue, "\(observation.point) was not on its session queue", file: file, line: line)
        XCTAssertTrue(observation.taskExecutorMatches, "\(observation.point) had the wrong task executor context", file: file, line: line)
    }

    private func echoResponse(messageId: UInt64, sessionId: UInt64) throws -> [UInt8] {
        var response = try SMB2Header(
            command: SMB2Commands.echo,
            messageId: messageId,
            sessionId: sessionId
        ).encode()
        response.append(contentsOf: [4, 0, 0, 0])
        return response
    }
}

private final class TaskExecutorRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [UnownedTaskExecutor?] = []

    var executors: [UnownedTaskExecutor?] { lock.withLock { storage } }

    func recordCurrent() {
        let executor = withUnsafeCurrentTask { $0?.unownedTaskExecutor }
        lock.withLock { storage.append(executor) }
    }
}
