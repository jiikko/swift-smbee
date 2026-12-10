import XCTest
@testable import SMBee

/// Checks every recorded observation against the placement its probe point requires, so a probe is checked wherever a test
/// happens to reach it, and requires `required` to have been recorded at least once (issue 184).
func assertSessionExecutorPlacements(
    _ observations: [SMBSessionExecutorObservation],
    on executor: SMBSessionExecutor,
    required: Set<SMBSessionExecutorProbePoint>,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    let executorIdentity = executor.executionContextForTesting(.sessionActor).executorIdentity
    for observation in observations {
        switch observation.point {
        // A Task started with the session executor as its preference, or code awaited from one.
        case .senderTask, .sendOwnerTask, .senderLoop, .readerTask, .readerLoop,
             .cancellationTask, .readCancellationTask, .readCancellationApplied, .writeCancellationTask,
             .requestTimeoutWake, .cleanupTimeoutWake, .cleanupDrainTimeoutWake, .wireDrainTimerWake,
             .readTransferDrainTimerWake, .writeTransferDrainTimerWake,
             .cleanupCloseTask, .cleanupDisconnectTask, .terminalizerTask, .creditFailureTask,
             .readDriver, .readDriverAfterStep, .writeDriver, .writeDriverAfterStep:
            XCTAssertTrue(observation.isOnExecutorQueue, "\(observation.point) was not on its session queue", file: file, line: line)
            XCTAssertTrue(
                observation.taskExecutorMatches,
                "\(observation.point) had the wrong task executor context",
                file: file,
                line: line
            )
            XCTAssertEqual(observation.executorIdentity, executorIdentity, "\(observation.point)", file: file, line: line)
        // Session actor code that a test may call directly, without the session executor as task preference.
        case .sessionActor, .closeJoin, .creditGrantAcknowledgement, .creditReservationFastPath:
            XCTAssertTrue(observation.isOnExecutorQueue, "\(observation.point) was not on its session queue", file: file, line: line)
            XCTAssertEqual(observation.executorIdentity, executorIdentity, "\(observation.point)", file: file, line: line)
        // Placement is not part of the contract: `onCancel` handlers, callbacks the test supplies, and the probes of
        // `testTaskPreferenceForDirectAndStructuredTasks`, which asserts them itself.
        case .readCancellationRequested, .readCallback, .userCallback, .progressCallback,
             .preferredTask, .ordinaryTask, .taskGroupChild, .detachedTask, .nilPreference, .explicitActor:
            break
        }
    }
    let recorded = Set(observations.map(\.point))
    for point in required where !recorded.contains(point) {
        XCTFail("missing execution probe for \(point)", file: file, line: line)
    }
}
