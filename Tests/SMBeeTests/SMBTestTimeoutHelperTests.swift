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

final class SMBTestTimeoutHelperTests: SMBeeTestCase {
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

    func testHangWatchdogReportsTheLabelAfterItsLimit() async {
        let expired = expectation(description: "watchdog expired")
        let message = SMBWatchdogMessage()
        let watchdog = SMBTestHangWatchdog(label: "probe-label", limit: .milliseconds(50)) { text in
            message.set(text)
            expired.fulfill()
        }
        await fulfillment(of: [expired], timeout: 10)
        watchdog.cancel()
        XCTAssertTrue(message.value.contains("probe-label"), message.value)
    }

    func testCancelledHangWatchdogDoesNotExpire() async {
        let expired = expectation(description: "watchdog expired")
        expired.isInverted = true
        let watchdog = SMBTestHangWatchdog(label: "cancelled", limit: .milliseconds(50)) { _ in expired.fulfill() }
        watchdog.cancel()
        // Inverted: the wait passes only if nothing fulfils it for 0.5 s, ten times the 50 ms limit.
        await fulfillment(of: [expired], timeout: 0.5)
    }
}

private final class SMBWatchdogMessage: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = ""

    var value: String { lock.withLock { stored } }

    func set(_ text: String) {
        lock.withLock { stored = text }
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

final class SMBTestHangWatchdogWiringTests: SMBeeTestCase {
    override static var hangWatchdogLimit: Duration { .seconds(321) }

    func testInvokeTestArmsTheWatchdogWithTheTestNameAndTheClassLimit() {
        let armed = SMBTestHangWatchdog.lastArmed.current
        XCTAssertEqual(armed?.label, name)
        XCTAssertEqual(armed?.limit, .seconds(321))
    }
}
