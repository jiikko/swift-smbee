import XCTest
@testable import SMBee

enum SMBSessionExecutorExpectedPlacement {
    /// A Task started with the session executor as its preference, or code awaited from one.
    case sessionExecutorTask
    /// Session actor code that a test may call directly, without the session executor as task preference.
    case sessionExecutorQueue
    /// Recorded where placement is not part of the contract: `onCancel` handlers, callbacks the test supplies,
    /// and the probes of `testTaskPreferenceForDirectAndStructuredTasks`, which asserts them itself.
    case unconstrained
}

extension SMBSessionExecutorProbePoint {
    var expectedPlacement: SMBSessionExecutorExpectedPlacement {
        switch self {
        case .senderTask, .sendOwnerTask, .senderLoop, .readerTask, .readerLoop,
             .cancellationTask, .readCancellationTask, .readCancellationApplied, .writeCancellationTask,
             .requestTimeoutWake, .cleanupTimeoutWake, .cleanupDrainTimeoutWake, .wireDrainTimerWake,
             .readTransferDrainTimerWake, .writeTransferDrainTimerWake,
             .cleanupCloseTask, .cleanupDisconnectTask, .terminalizerTask, .creditFailureTask,
             .readDriver, .readDriverAfterStep, .writeDriver, .writeDriverAfterStep:
            return .sessionExecutorTask
        case .sessionActor, .closeJoin, .creditGrantAcknowledgement, .creditReservationFastPath:
            return .sessionExecutorQueue
        case .readCancellationRequested, .readCallback, .userCallback, .progressCallback,
             .preferredTask, .ordinaryTask, .taskGroupChild, .detachedTask, .nilPreference, .explicitActor:
            return .unconstrained
        }
    }
}

/// Checks every recorded observation against `expectedPlacement`, so a probe is checked wherever a test happens to
/// reach it, and requires `required` to have been recorded at least once (issue 184).
func assertSessionExecutorPlacements(
    _ observations: [SMBSessionExecutorObservation],
    on executor: SMBSessionExecutor,
    required: Set<SMBSessionExecutorProbePoint>,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    let executorIdentity = executor.executionContextForTesting(.sessionActor).executorIdentity
    for observation in observations {
        switch observation.point.expectedPlacement {
        case .sessionExecutorTask:
            XCTAssertTrue(observation.isOnExecutorQueue, "\(observation.point) was not on its session queue", file: file, line: line)
            XCTAssertTrue(
                observation.taskExecutorMatches,
                "\(observation.point) had the wrong task executor context",
                file: file,
                line: line
            )
            XCTAssertEqual(observation.executorIdentity, executorIdentity, "\(observation.point)", file: file, line: line)
        case .sessionExecutorQueue:
            XCTAssertTrue(observation.isOnExecutorQueue, "\(observation.point) was not on its session queue", file: file, line: line)
            XCTAssertEqual(observation.executorIdentity, executorIdentity, "\(observation.point)", file: file, line: line)
        case .unconstrained:
            break
        }
    }
    let recorded = Set(observations.map(\.point))
    for point in required where !recorded.contains(point) {
        XCTFail("missing execution probe for \(point)", file: file, line: line)
    }
}
