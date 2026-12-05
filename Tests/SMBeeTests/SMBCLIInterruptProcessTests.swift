import Foundation
import XCTest

/// Sends a real SIGINT to the `smbcli` executable (issue 173): the unit tests of `SMBCLIInterruption` call its methods directly
/// and pass whether or not `main` installs the handler, ignores SIGINT, or ends by the signal.
final class SMBCLIInterruptProcessTests: SMBeeTestCase {
    func testCtrlCStopsTheCommandAndEndsSmbcliBySIGINT() async throws {
        let run = try await interruptProbe(json: false)

        XCTAssertEqual(run.reason, .uncaughtSignal, "a shell stops its loop only when the child died of SIGINT: \(run.stderr)")
        XCTAssertEqual(run.status, SIGINT, run.stderr)
        XCTAssertTrue(run.stderr.contains("Interrupted: cleaning up"), run.stderr)
        XCTAssertTrue(run.stderr.hasSuffix("Error: interrupted\n"), "the cancelled command reached main's error path: \(run.stderr)")
        XCTAssertFalse(run.stderr.contains("did not finish within"), run.stderr)
    }

    func testCtrlCWithJSONOutputReportsTheInterruptedErrorAsJSON() async throws {
        let run = try await interruptProbe(json: true)

        XCTAssertEqual(run.reason, .uncaughtSignal, run.stderr)
        XCTAssertEqual(run.status, SIGINT, run.stderr)
        let lines = run.stderr.split(separator: "\n")
        XCTAssertEqual(lines.count, 1, "--json keeps stderr to the error object: \(run.stderr)")
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data((lines.last ?? "").utf8)) as? [String: Any],
            run.stderr
        )
        XCTAssertEqual(object["category"] as? String, "interrupted")
        XCTAssertEqual(object["exitCode"] as? Int, 130)
    }

    private struct InterruptedRun {
        let reason: Process.TerminationReason
        let status: Int32
        let stderr: String
    }

    /// Starts `smbcli probe` against a server that never answers, sends SIGINT once the NEGOTIATE arrived, and waits for the exit.
    private func interruptProbe(json: Bool) async throws -> InterruptedRun {
        let requests = LockedCounter()
        let server = try POSIXLoopbackServer(mode: .serveFrames { _ in
            requests.increment()
            return []
        })
        server.start()
        defer { server.close() }

        let process = Process()
        process.executableURL = try smbcliExecutable()
        process.arguments = ["probe", "smb://127.0.0.1:\(server.port)"] + (json ? ["--json"] : [])
        let stderr = Pipe()
        process.standardError = stderr
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        try await waitUntil("the NEGOTIATE reached the server") { requests.value > 0 }
        process.interrupt()
        try await waitUntil("smbcli exited after SIGINT") { !process.isRunning }

        let output = String(bytes: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "<stderr is not UTF-8>"
        return InterruptedRun(reason: process.terminationReason, status: process.terminationStatus, stderr: output)
    }

    private func smbcliExecutable() throws -> URL {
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

    private func waitUntil(_ what: String, condition: @Sendable () -> Bool) async throws {
        // The limit is a hang guard: both conditions hold within milliseconds when the wiring works.
        for _ in 0..<1_500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("timed out waiting until \(what)")
        throw CancellationError()
    }
}
