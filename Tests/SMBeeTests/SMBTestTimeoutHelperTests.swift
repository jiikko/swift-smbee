import Foundation
import XCTest

/// Parks callers on a continuation that ignores task cancellation, like `Task.value` of a stuck task.
private final class SMBUncancellableParking: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var released = false

    func park() async {
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock { () -> Bool in
                if released { return true }
                continuations.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release() {
        let parked = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            released = true
            defer { continuations = [] }
            return continuations
        }
        parked.forEach { $0.resume() }
    }
}

final class SMBTestTimeoutHelperTests: XCTestCase {
    /// A task group cannot leave a child behind, so a timeout built on one never returns while
    /// the operation ignores cancellation (issue 013). The outer expectation bounds this test even
    /// if the helper regresses to that shape.
    func testAwaitWithTimeoutReturnsWhileTheOperationIgnoresCancellation() async {
        let parking = SMBUncancellableParking()
        let returned = expectation(description: "helper returned")
        let timedOut = SMBTimeoutObserved()
        Task {
            do {
                try await smbIssue102AwaitWithTimeout("parked operation", timeout: .milliseconds(100)) {
                    await parking.park()
                }
            } catch is SMBIssue102WaitTimeout {
                timedOut.set()
            } catch {
            }
            returned.fulfill()
        }
        await fulfillment(of: [returned], timeout: 10)
        parking.release()
        XCTAssertTrue(timedOut.value, "the helper reports its own timeout instead of waiting for the operation")
    }
}

private final class SMBTimeoutObserved: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false

    var value: Bool { lock.withLock { stored } }

    func set() {
        lock.withLock { stored = true }
    }
}
