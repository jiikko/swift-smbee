import Foundation
import XCTest

/// Every SMBee test class except the network performance harness (copied into old commits, see
/// `SMBeeNetworkPerformanceE2ETests`) inherits this (SwiftLint `no_direct_xctestcase_subclass`), so a test whose await never
/// resumes ends the run with its name and the stacks of every thread, instead of hanging until the CI step
/// timeout (issue 013). Waits with their own wall-clock guard still fail first with a label. The watchdog covers
/// only `invokeTest()` (setUp, the test, tearDown): a hang before the first test starts or after the last one ends
/// is outside it.
class SMBeeTestCase: XCTestCase {
    /// Longer than the 60-second backstop of the test waits (`SMBContinuationCountBarrier.waitForCount(_:)`), so a
    /// labeled failure wins, and far above the slowest unit test on CI (about 10 seconds under ASan on Linux).
    class var hangWatchdogLimit: Duration { .seconds(120) }

    /// Ends a hung test in the 20- to 30-minute jobs that run the Samba-backed classes (e2e, samba-compat,
    /// wire-stress) with its name before the job timeout, when the hang starts in the first 10 (or 20) minutes.
    static let serverBackedHangWatchdogLimit: Duration = .seconds(600)

    /// `SMBEE_TEST_HANG_WATCHDOG=off` disarms it, for a debugger session that stops a test longer than the limit.
    private static let watchdogDisabled = ProcessInfo.processInfo.environment["SMBEE_TEST_HANG_WATCHDOG"] == "off"

    override func invokeTest() {
        guard !Self.watchdogDisabled else {
            super.invokeTest()
            return
        }
        let watchdog = SMBTestHangWatchdog(label: name, limit: Self.hangWatchdogLimit)
        defer { watchdog.cancel() }
        super.invokeTest()
    }

    /// A new directory of its own under the temporary directory, removed when the test ends (issue 241 記録 1). Tests that
    /// build the path by hand have written a name without its UUID (issue 149) and left the directory behind.
    func makeScratchDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    /// The `smbcli` executable that `swift build` put next to the test bundle, for tests that run it as a process.
    func smbcliExecutable() throws -> URL {
        #if os(macOS)
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        #else
        let products = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        #endif
        let executable = products.appendingPathComponent("smbcli")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            XCTFail("no smbcli next to the test bundle at \(executable.path); build the package (swift build) before swift test")
            throw CocoaError(.fileNoSuchFile)
        }
        return executable
    }

    /// Runs smbcli to its end, without the credential variables of the environment and without a terminal. The output is read
    /// after the exit, so a command that writes more than a pipe holds does not end.
    func runSmbcli(_ arguments: [String]) async throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = try smbcliExecutable()
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["SMB_PASSWORD"] = nil
        environment["SMB_NT_HASH"] = nil
        process.environment = environment
        let stderr = Pipe()
        process.standardError = stderr
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardInput = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        // A hang guard: the commands run here end within a second.
        for _ in 0..<1_500 where process.isRunning {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard !process.isRunning else {
            XCTFail("smbcli \(arguments[0]) did not exit")
            throw CancellationError()
        }
        func text(_ pipe: Pipe) -> String {
            String(bytes: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "<not UTF-8>"
        }
        return (process.terminationStatus, text(stdout), text(stderr))
    }
}

/// Runs `onExpire` on a background queue unless cancelled within `limit`. The main thread of a hung test is
/// parked in the XCTest run loop, so the expiry must not depend on it.
final class SMBTestHangWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var item: DispatchWorkItem?

    init(
        label: String,
        limit: Duration,
        onExpire: @escaping @Sendable (String) -> Void = SMBTestHangWatchdog.terminate
    ) {
        let message = "SMBee test hang watchdog: \(label) did not finish within \(limit) (issue 013)"
        let item = DispatchWorkItem { onExpire(message) }
        self.item = item
        let (seconds, attoseconds) = limit.components
        let nanoseconds = Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000)
        DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(nanoseconds), execute: item)
        SMBTestHangWatchdog.lastArmed.record(label: label, limit: limit)
    }

    func cancel() {
        let item = lock.withLock { () -> DispatchWorkItem? in
            defer { self.item = nil }
            return self.item
        }
        item?.cancel()
    }

    /// The label and limit of the most recently armed watchdog, so a test can check what `invokeTest()` armed.
    static let lastArmed = SMBArmedWatchdogRecord()

    @Sendable static func terminate(_ message: String) {
        writeStandardError(message)
        dumpAllThreadStacks()
        fatalError(message)
    }

    private static func writeStandardError(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    /// The CI test steps sample a hung xctest only after 480 seconds, and the watchdog ends the process before
    /// that, so it records the stacks itself. Best effort: a missing tool or a refused attach leaves the message.
    private static func dumpAllThreadStacks() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        #if os(macOS)
        process.arguments = ["sample", "\(pid)", "3"]
        #else
        process.arguments = ["lldb", "--batch", "-p", "\(pid)", "-o", "thread backtrace all"]
        #endif
        process.standardOutput = FileHandle.standardError
        process.standardError = FileHandle.standardError
        do {
            try process.run()
        } catch {
            writeStandardError("SMBee test hang watchdog: could not start the stack dump: \(error)")
            return
        }
        let stopper = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(60), execute: stopper)
        process.waitUntilExit()
        stopper.cancel()
        if process.terminationStatus != 0 {
            writeStandardError("SMBee test hang watchdog: the stack dump exited with status \(process.terminationStatus)")
        }
    }
}

final class SMBArmedWatchdogRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var value: (label: String, limit: Duration)?

    var current: (label: String, limit: Duration)? { lock.withLock { value } }

    func record(label: String, limit: Duration) {
        lock.withLock { value = (label, limit) }
    }
}
