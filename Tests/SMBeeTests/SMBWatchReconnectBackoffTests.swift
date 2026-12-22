import Foundation
import XCTest
@testable import SMBee
@testable import smbcli

/// Issue 189: a watch with `autoReconnect` waits between failed reconnects, stops at once when the reconnect itself is
/// refused for a reason other than the connection, and stops waiting when the session is closed.
private let watchReconnectWatchedPath = "watched-dir-4f1c"

final class SMBWatchReconnectBackoffTests: SMBeeTestCase, SMBeeTestHelpers {
    func testRefusedReconnectsWaitLongerEachTimeUntilTheAttemptsRunOut() async throws {
        let refusal = SMBTransportError.connectFailed(SMBConnectFailure(reason: .refused, attempts: [], detail: nil))
        let transports = SMBContinuationTransportFactory(transports: (0..<3).map { _ in SMBConnectRefusingTransport(refusal) })
        let sleeps = SMBRecordedSleeps()
        let warnings = WarningRecorder()
        let watch = try await startWatch(
            transports: transports, sleeper: sleeps.sleep, warnings: warnings, maxReconnectAttempts: 3
        )

        do {
            try await smbIssue102AwaitWithTimeout("watch gives up") { try await watch.task.value }
            XCTFail("the watch should throw the last reconnect failure")
        } catch SMBTransportError.connectFailed(let failure) {
            XCTAssertEqual(failure.reason, .refused)
            // `smbcli watch --reconnect` ends with what the watch throws.
            XCTAssertEqual(cliErrorOutcome(SMBTransportError.connectFailed(failure)), SMBCLIErrorOutcome(code: 5, category: "smb"))
        }
        XCTAssertEqual(transports.makeCount, 3)
        XCTAssertEqual(sleeps.durations, [.seconds(2), .seconds(4)])
        XCTAssertEqual(warnings.warnings.map(\.reason), Array(repeating: "watch_reconnect_failed", count: 3))
        // docs/api-stability.md: a warning never names a remote path.
        XCTAssertEqual(warnings.warnings.filter { $0.message.contains(watchReconnectWatchedPath) }.map(\.message), [])
    }

    func testResubscriptionsFailingBeforeAcceptanceShareTheReconnectBudget() async throws {
        for fault in [SMBIssue108WatchFaultTransport.Interruption.duringCreate, .shareLostDuringCreate, .beforeNotifyAcceptance] {
            try await assertRecovery(
                [fault, fault, fault], limit: 3,
                last: fault == .shareLostDuringCreate ? .shareUnavailable : .transportTimedOut,
                waits: [.seconds(2), .seconds(4)]
            )
        }
    }

    func testASubscriptionThatLastedTenSecondsRefreshesTheBudgetButAnOpenedDirectoryDoesNot() async throws {
        // Every clock read is 10s after the one before, so each accepted subscription has lasted 10s when it is lost.
        try await assertRecovery(
            [.duringCreate, .afterPending, .beforeNotifyAcceptance, .afterDirectFinal, .duringCreate, .shareLostDuringCreate],
            limit: 2, last: .shareUnavailable, waits: [.seconds(2), .seconds(2), .seconds(2)], clockStep: .seconds(10),
            stages: ["resubscribe", "resubscribe", "resubscribe", "resubscribe"]
        )
    }

    func testSubscriptionsLostRightAfterAcceptanceWaitAndRunOutOfTheirOwnBudget() async throws {
        // Issue 310: a server that accepts CHANGE_NOTIFY and drops at once used to be reconnected forever without a wait.
        try await assertRecovery(
            [.afterPending, .afterDirectFinal, .afterPending], limit: 3, last: .shareUnavailable,
            waits: [.seconds(2), .seconds(4)], clockStep: .seconds(9),
            stages: ["short_subscription", "short_subscription", "short_subscription"]
        )
    }

    func testASubscriptionThatLastedTenSecondsStartsTheShortCountAgain() async throws {
        // Clock reads: acceptance and loss of each subscription. The second lasts 20s, so the third starts at attempt 1 again.
        try await assertRecovery(
            [.afterPending, .afterPending, .afterPending, .afterPending], limit: 2, last: .shareUnavailable,
            waits: [.seconds(2), .seconds(2)], clockSteps: [.zero, .zero, .zero, .seconds(20)],
            stages: ["short_subscription", "short_subscription", "short_subscription"]
        )
    }

    func testASubscriptionIsAgedFromItsFirstAcceptanceNotItsLatestChange() async throws {
        // 9s per clock read. The first subscription is accepted (interim), delivers a change and is lost: 18s since the
        // interim response, so it is not short, though only 9s passed since the change.
        try await assertRecovery(
            [.afterPendingAndChange, .afterPending, .afterPending], limit: 2, last: .shareUnavailable,
            waits: [.seconds(2)], clockStep: .seconds(9),
            stages: ["short_subscription", "short_subscription"]
        )
    }

    func testTimeSpentInTheOverflowCallbackDoesNotAgeTheNextSubscription() async throws {
        // A rescan of a minute after each reconnect must not let a subscription lost right after acceptance pass as long.
        let clock = SMBSteppingClock(step: .zero)
        try await assertRecovery(
            [.afterPending, .afterPending], limit: 2, last: .shareUnavailable,
            waits: [.seconds(2)], clock: clock, onChange: { event in
                if case .overflow = event { clock.advance(by: .seconds(60)) }
            },
            stages: ["short_subscription", "short_subscription"]
        )
    }

    func testAFailedResubscriptionBetweenShortSubscriptionsKeepsTheirCountButRefreshesTheReconnectBudget() async throws {
        // The reconnect budget (limit 2) is refreshed by each acceptance, so the two failures before acceptance never reach it;
        // the two short subscriptions do.
        try await assertRecovery(
            [.duringCreate, .afterPending, .beforeNotifyAcceptance, .afterDirectFinal], limit: 2, last: .transportTimedOut,
            waits: [.seconds(2), .seconds(2), .seconds(2)], clockStep: .zero,
            stages: ["resubscribe", "short_subscription", "resubscribe", "short_subscription"]
        )
    }

    func testFailedConnectAndFailedResubscribeUseOneBudget() async throws {
        let frames = try SMBTestWire.framed(SMBIssue102WireFixtures.anonymousSessionResponses())
        let transports = SMBContinuationTransportFactory(transports: [
            SMBConnectRefusingTransport(SMBTransportError.timedOut),
            SMBIssue108WatchFaultTransport(inbound: frames, interruption: .shareLostDuringCreate),
            SMBConnectRefusingTransport(SMBError.accessDenied(status: SMB2Status.accessDenied, operation: "unexpected reconnect"))
        ])
        let sleeps = SMBRecordedSleeps()
        let warnings = WarningRecorder()
        let watch = try await startWatch(transports: transports, sleeper: sleeps.sleep, warnings: warnings, maxReconnectAttempts: 2)
        do {
            try await smbIssue102AwaitWithTimeout("mixed failures use one budget") { try await watch.task.value }
            XCTFail("second failure must terminate")
        } catch {
            XCTAssertEqual(SMBFailureKind(error), .shareUnavailable)
        }
        XCTAssertEqual(transports.makeCount, 2)
        XCTAssertEqual(sleeps.durations, [.seconds(2)])
        XCTAssertEqual(warnings.warnings.map(\.reason), ["watch_reconnect_failed", "watch_reconnect_failed"])
        XCTAssertTrue(warnings.warnings.last?.message.contains("attempt=2 max=2") == true)
        await watch.client.close()
    }

    private func assertRecovery(
        _ faults: [SMBIssue108WatchFaultTransport.Interruption],
        limit: Int, last: SMBFailureKind, waits: [Duration], clockStep: Duration = .zero, clockSteps: [Duration] = [],
        clock: SMBSteppingClock? = nil, onChange: @escaping @Sendable (SMBChangeNotifyEvent) async throws -> Void = { _ in },
        stages: [String]? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let frames = try SMBTestWire.framed(SMBIssue102WireFixtures.anonymousSessionResponses())
        // The final nonretryable refusal bounds the old implementation without relying on a clock or exhausting the fake factory.
        let sentinel = SMBConnectRefusingTransport(SMBError.accessDenied(status: SMB2Status.accessDenied, operation: "unexpected reconnect"))
        let transports = SMBContinuationTransportFactory(transports: faults.map { SMBIssue108WatchFaultTransport(inbound: frames, interruption: $0) } + [sentinel])
        let sleeps = SMBRecordedSleeps()
        let warnings = WarningRecorder()
        let watch = try await startWatch(
            transports: transports, sleeper: sleeps.sleep, warnings: warnings, maxReconnectAttempts: limit,
            clock: (clock ?? SMBSteppingClock(step: clockStep, steps: clockSteps)).now, onChange: onChange
        )
        do {
            try await smbIssue102AwaitWithTimeout("bounded watch recovery") { try await watch.task.value }
            XCTFail("the last resubscribe failure must reach the caller", file: file, line: line)
        } catch {
            XCTAssertEqual(SMBFailureKind(error), last, file: file, line: line)
        }
        XCTAssertEqual(transports.makeCount, faults.count, file: file, line: line)
        XCTAssertEqual(sleeps.durations, waits, file: file, line: line)
        if let stages {
            let reported = warnings.warnings.filter { $0.reason == "watch_reconnect_failed" }.map {
                $0.message.split(separator: " ").first { $0.hasPrefix("stage=") }.map(String.init) ?? ""
            }
            XCTAssertEqual(reported, stages.map { "stage=\($0)" }, file: file, line: line)
        }
        await watch.client.close()
    }

    func testARejectedLogonOnReconnectIsTriedOnce() async throws {
        let rejections = try (0..<5).map { _ in
            SMBValidateNegotiateScriptTransport(
                inbound: try SMBTestWire.framed(Array(SMBIssue102WireFixtures.anonymousSessionResponses().prefix(2)) + [
                    try smb2StatusResponse(status: SMB2Status.logonFailure, command: SMB2Commands.sessionSetup, messageId: 2, treeId: 0)
                ]),
                credential: .anonymous
            )
        }
        let transports = SMBContinuationTransportFactory(transports: rejections)
        let sleeps = SMBRecordedSleeps()
        let warnings = WarningRecorder()
        let watch = try await startWatch(transports: transports, sleeper: sleeps.sleep, warnings: warnings)

        do {
            try await smbIssue102AwaitWithTimeout("watch stops on the logon failure") { try await watch.task.value }
            XCTFail("a rejected logon should propagate")
        } catch let error as SMBError {
            guard case .logonFailure = error else { return XCTFail("\(error)") }
            XCTAssertEqual(cliErrorOutcome(error).code, 3)
        }
        XCTAssertEqual(transports.makeCount, 1)
        XCTAssertEqual(sleeps.durations, [])
        XCTAssertEqual(warnings.warnings.count, 1)
        XCTAssertTrue(warnings.warnings.first?.message.contains("retryable=false") == true, "\(warnings.warnings)")
    }

    func testAShareTheReconnectCannotFindEndsTheWatchAtOnceWithNotFound() async throws {
        let missingShares = try (0..<5).map { _ in
            SMBValidateNegotiateScriptTransport(
                inbound: try SMBTestWire.framed(Array(SMBIssue102WireFixtures.anonymousSessionResponses().prefix(3)) + [
                    try smb2StatusResponse(status: SMB2Status.badNetworkName, command: SMB2Commands.treeConnect, messageId: 3, treeId: 0)
                ]),
                credential: .anonymous
            )
        }
        let transports = SMBContinuationTransportFactory(transports: missingShares)
        let sleeps = SMBRecordedSleeps()
        let watch = try await startWatch(transports: transports, sleeper: sleeps.sleep, warnings: WarningRecorder())

        do {
            try await smbIssue102AwaitWithTimeout("watch stops on the missing share") { try await watch.task.value }
            XCTFail("a share the reconnect cannot find should propagate")
        } catch {
            // `smbcli watch --reconnect` ends with what the watch throws (docs/smbcli-exit-codes.md, exit code 4).
            XCTAssertEqual(cliErrorOutcome(error).code, 4, "\(error)")
        }
        XCTAssertEqual(transports.makeCount, 1)
        XCTAssertEqual(sleeps.durations, [])
    }

    func testCloseDuringTheBackoffEndsTheWatch() async throws {
        let refusal = SMBTransportError.connectFailed(SMBConnectFailure(reason: .refused, attempts: [], detail: nil))
        let transports = SMBContinuationTransportFactory(transports: (0..<5).map { _ in SMBConnectRefusingTransport(refusal) })
        let parked = SMBParkedSleep()
        let watch = try await startWatch(transports: transports, sleeper: parked.sleep, warnings: WarningRecorder())

        try await smbIssue102AwaitWithTimeout("backoff starts") { try await parked.waitUntilEntered() }
        await watch.client.close()

        try await smbIssue102AwaitWithTimeout("watch returns after close") { try await watch.task.value }
        XCTAssertTrue(parked.wasCancelled)
        XCTAssertEqual(transports.makeCount, 1)
    }

    func testCancellingTheWatchDuringTheBackoffStopsIt() async throws {
        let refusal = SMBTransportError.connectFailed(SMBConnectFailure(reason: .refused, attempts: [], detail: nil))
        let transports = SMBContinuationTransportFactory(transports: (0..<5).map { _ in SMBConnectRefusingTransport(refusal) })
        let parked = SMBParkedSleep()
        let watch = try await startWatch(transports: transports, sleeper: parked.sleep, warnings: WarningRecorder())

        try await smbIssue102AwaitWithTimeout("backoff starts") { try await parked.waitUntilEntered() }
        watch.task.cancel()

        do {
            try await smbIssue102AwaitWithTimeout("watch stops after cancel") { try await watch.task.value }
            XCTFail("a cancelled watch should throw CancellationError")
        } catch is CancellationError {}
        XCTAssertTrue(parked.wasCancelled)
        XCTAssertEqual(transports.makeCount, 1)
        await watch.client.close()
    }

    func testTheBackoffDoublesFromTwoSecondsAndStopsAtThirty() {
        XCTAssertEqual((1...7).map { SMBWatchReconnectPolicy.backoff(afterFailures: $0) }, [
            .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30), .seconds(30), .seconds(30)
        ])
    }

    /// Issue 267: the provider is the caller's, so a connection-loss error it throws is not the connection failing.
    func testACredentialProviderThatThrowsATransportErrorEndsTheWatchAtOnceWithThatError() async throws {
        let transports = SMBContinuationTransportFactory(transports: [])
        let sleeps = SMBRecordedSleeps()
        let warnings = WarningRecorder()
        let watch = try await startWatch(
            transports: transports, sleeper: sleeps.sleep, warnings: warnings,
            credentialProvider: { throw SMBTransportError.timedOut }
        )

        do {
            try await smbIssue102AwaitWithTimeout("watch stops on the provider's error") { try await watch.task.value }
            XCTFail("the provider's error should propagate")
        } catch SMBTransportError.timedOut {
        }
        XCTAssertEqual(transports.makeCount, 0)
        XCTAssertEqual(sleeps.durations, [])
        XCTAssertEqual(warnings.warnings.map(\.reason), ["watch_reconnect_failed"])
        let message = warnings.warnings.first?.message ?? ""
        XCTAssertTrue(message.contains("retryable=false"), message)
        XCTAssertTrue(message.contains("error=SMBee.SMBTransportError: timedOut"), message)
    }

    func testACredentialProviderThatIsCancelledEndsTheWatchAsCancelledWithoutAWarning() async throws {
        let transports = SMBContinuationTransportFactory(transports: [])
        let sleeps = SMBRecordedSleeps()
        let warnings = WarningRecorder()
        let watch = try await startWatch(
            transports: transports, sleeper: sleeps.sleep, warnings: warnings,
            credentialProvider: { throw CancellationError() }
        )

        do {
            try await smbIssue102AwaitWithTimeout("watch stops on the provider's cancellation") { try await watch.task.value }
            XCTFail("the provider's cancellation should propagate")
        } catch is CancellationError {
        }
        XCTAssertEqual(transports.makeCount, 0)
        XCTAssertEqual(sleeps.durations, [])
        XCTAssertEqual(warnings.warnings.map(\.reason), [])
    }

    func testReconnectFailuresThatAreNotAboutTheConnectionAreNotRetried() {
        XCTAssertFalse(SMBWatchReconnectPolicy.isReconnectFailureRetryable(SMBError.logonFailure(status: 0, operation: "SESSION_SETUP")))
        XCTAssertFalse(SMBWatchReconnectPolicy.isReconnectFailureRetryable(SMBError.accessDenied(status: 0, operation: "TREE_CONNECT")))
        XCTAssertFalse(SMBWatchReconnectPolicy.isReconnectFailureRetryable(
            SMBError.unsupported(status: SMB2Status.badNetworkName, operation: "TREE_CONNECT")
        ))
        XCTAssertTrue(SMBWatchReconnectPolicy.isReconnectFailureRetryable(SMBTransportError.connectionClosed))
        XCTAssertTrue(SMBWatchReconnectPolicy.isReconnectFailureRetryable(SMBTransportError.invalidAddress))
    }

    private struct Watch {
        let client: SMBClientSession
        let task: Task<Void, Error>
    }

    /// Starts a watch on a session whose connection drops once the CHANGE_NOTIFY is sent, so the watch reconnects
    /// through `transports`.
    private func startWatch(
        transports: SMBContinuationTransportFactory,
        sleeper: @escaping @Sendable (Duration) async throws -> Void,
        warnings: WarningRecorder,
        maxReconnectAttempts: Int = 5,
        credentialProvider: @escaping SMBCredentialProvider = { .anonymous },
        clock: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        onChange: @escaping @Sendable (SMBChangeNotifyEvent) async throws -> Void = { _ in }
    ) async throws -> Watch {
        let transport = SMBContinuationWatchTransport()
        let oldSession = SMBSession(
            host: "server", port: 445, credential: .anonymous, transport: transport, initialCredits: 4,
            warningHandler: warnings.record
        )
        let reconnectInfo = SMBClientSession.ReconnectInfo(
            host: "server",
            port: 445,
            share: "share",
            credentialProvider: credentialProvider,
            makeTransport: { transports.makeTransport() },
            requestTimeout: nil,
            requestTimeoutSleeper: { try await Task.sleep(for: $0) },
            securityPolicy: SMBSecurityPolicy(),
            warningHandler: warnings.record
        )
        let client = SMBClientSession(
            session: oldSession, treeId: 0x3344, reconnectInfo: reconnectInfo, reconnectBackoffSleeper: sleeper, watchClock: clock
        )
        let task = Task {
            try await client.withChangeNotifications(
                path: watchReconnectWatchedPath, autoReconnect: true, maxReconnectAttempts: maxReconnectAttempts,
                onChange: onChange
            )
        }
        try await smbIssue102AwaitWithTimeout("watch CREATE") { try await transport.waitForCommand(SMB2Commands.create) }
        try transport.completeCreate()
        try await smbIssue102AwaitWithTimeout("watch CHANGE_NOTIFY") {
            try await transport.waitForCommand(SMB2Commands.changeNotify)
        }
        transport.failConnection()
        return Watch(client: client, task: task)
    }
}

/// A server that refuses the connection, as one restarting does.
private final class SMBConnectRefusingTransport: SMBTransport, @unchecked Sendable {
    private let error: Error

    init(_ error: Error) {
        self.error = error
    }

    func connect(host: String, port: UInt16) async throws {
        throw error
    }

    func send(_ bytes: [UInt8]) async throws {
        throw SMBTransportError.connectionClosed
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        throw SMBTransportError.connectionClosed
    }

    func close() {}
}

/// The n-th read is `steps[n]` (then `step`) after the one before, so the age of an accepted subscription is set by the
/// test, not by the machine.
private final class SMBSteppingClock: @unchecked Sendable {
    private let lock = NSLock()
    private let step: Duration
    private var steps: ArraySlice<Duration>
    private var instant = ContinuousClock.now

    init(step: Duration, steps: [Duration] = []) {
        self.step = step
        self.steps = steps[...]
    }

    func advance(by duration: Duration) {
        lock.withLock { instant = instant.advanced(by: duration) }
    }

    @Sendable func now() -> ContinuousClock.Instant {
        lock.withLock {
            instant = instant.advanced(by: steps.popFirst() ?? step)
            return instant
        }
    }
}

private final class SMBRecordedSleeps: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Duration] = []

    var durations: [Duration] {
        lock.withLock { storage }
    }

    @Sendable func sleep(_ duration: Duration) async throws {
        lock.withLock { storage.append(duration) }
    }
}

/// A backoff that waits until it is cancelled, and reports that it started and how it ended.
private final class SMBParkedSleep: @unchecked Sendable {
    private let lock = NSLock()
    private let entered = SMBContinuationCountBarrier()
    private var cancelled = false

    var wasCancelled: Bool {
        lock.withLock { cancelled }
    }

    func waitUntilEntered() async throws {
        try await entered.waitForCount(1)
    }

    @Sendable func sleep(_ duration: Duration) async throws {
        entered.signal()
        do {
            try await Task.sleep(for: .seconds(3600))
        } catch {
            lock.withLock { cancelled = true }
            throw error
        }
    }
}
