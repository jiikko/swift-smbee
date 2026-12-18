import Foundation
import SMBee
@testable import smbcli
import XCTest

final class SMBCLIAuthenticationTests: SMBeeTestCase {
    // Selection never reads stdin, so these orders cannot block on the test runner's stdin when they regress.
    func testURLPasswordWinsOverStdinAndTheEnvironment() throws {
        let selection = try selectCredential(
            username: "test", urlPassword: "from-url", auth: AuthOptions.parse(["--password-stdin", "--domain", "TEST"]),
            environment: ["SMB_PASSWORD": "from-env"]
        )
        guard case let .ready(credential) = selection else { return XCTFail("\(selection)") }
        XCTAssertEqual(credential.username, "test")
        XCTAssertEqual(credential.domain, "TEST")
        XCTAssertEqual(credential.password, "from-url")
    }

    func testStdinWinsOverTheEnvironmentPasswordAndTheEnvironmentOverTheTerminal() throws {
        let stdin = try selectCredential(
            username: "test", urlPassword: nil, auth: AuthOptions.parse(["--password-stdin"]),
            environment: ["SMB_PASSWORD": "from-env"]
        )
        guard case .readPassword("test", .standardInput) = stdin else { return XCTFail("\(stdin)") }

        let environment = try selectCredential(
            username: "test", urlPassword: nil, auth: AuthOptions.parse([]), environment: ["SMB_PASSWORD": "from-env"]
        )
        guard case let .ready(credential) = environment else { return XCTFail("\(environment)") }
        XCTAssertEqual(credential.password, "from-env")

        let terminal = try selectCredential(username: "test", urlPassword: nil, auth: AuthOptions.parse([]), environment: [:])
        guard case .readPassword("test", .terminalIfAvailable) = terminal else { return XCTFail("\(terminal)") }
    }

    func testAPasswordFromStdinLosesOnlyItsLineBreaks() throws {
        XCTAssertEqual(try standardInputPassword(Data(" pass word \r\n".utf8)), " pass word ")
        XCTAssertEqual(try standardInputPassword(Data("pass\n".utf8)), "pass")
        XCTAssertThrowsError(try standardInputPassword(Data([0xff, 0xfe])))
    }

    func testAnExplicitHashWinsOverTheHashEnvironmentAndAnEnvironmentPasswordIsNotTrimmed() throws {
        let credential = try makeCredential(
            username: "test", password: nil, auth: AuthOptions.parse(["--nt-hash", "00112233445566778899aabbccddeeff"]),
            environment: ["SMB_NT_HASH": "not a hash"]
        )
        XCTAssertEqual(credential.ntHash, try parseNTHash("00112233445566778899aabbccddeeff"))
        let environmentCredential = try makeCredential(
            username: "test", password: nil, auth: AuthOptions.parse([]), environment: ["SMB_PASSWORD": "\r\nfrom-env\r\n"]
        )
        XCTAssertEqual(environmentCredential.password, "\r\nfrom-env\r\n")
    }

    // Without a terminal, a missing password is reported instead of prompted for, and no request reaches the server.
    func testSharesWithoutATerminalOrAPasswordSaysWhereToPutThePassword() async throws {
        let requests = LockedCounter()
        let server = try POSIXLoopbackServer(mode: .serveFrames { _ in
            requests.increment()
            return []
        })
        server.start()
        defer { server.close() }

        let process = Process()
        process.executableURL = try smbcliExecutable()
        process.arguments = ["shares", "smb://test@127.0.0.1:\(server.port)", "--json"]
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "SMB_PASSWORD")
        environment.removeValue(forKey: "SMB_NT_HASH")
        process.environment = environment
        let stdin = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardError = stderr
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        // Hang guard only: a pipe is not a terminal, so nothing is read from it.
        for _ in 0..<500 where process.isRunning {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard !process.isRunning else { return XCTFail("the missing password waited for input or the loopback server") }

        XCTAssertEqual(process.terminationStatus, SMBCLIExitCode.usage)
        XCTAssertEqual(requests.value, 0)
        let output = stderr.fileHandleForReading.readDataToEndOfFile()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
        XCTAssertEqual(
            json["error"] as? String,
            "Set SMB_PASSWORD, SMB_NT_HASH, pass --password-stdin/--nt-hash, or include a password in the SMB URL"
        )
    }

    // A password piped to --password-stdin is read to EOF and used: the command goes on to the server instead of reporting
    // the missing password. Only the loopback server is contacted.
    func testSharesReadsAPipedPasswordAndGoesOnToTheServer() async throws {
        let requests = LockedCounter()
        let server = try POSIXLoopbackServer(mode: .serveFrames { _ in
            requests.increment()
            return []
        })
        server.start()
        defer { server.close() }

        let process = Process()
        process.executableURL = try smbcliExecutable()
        process.arguments = ["shares", "smb://test@127.0.0.1:\(server.port)", "--password-stdin", "--json"]
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "SMB_PASSWORD")
        environment.removeValue(forKey: "SMB_NT_HASH")
        process.environment = environment
        let stdin = Pipe()
        process.standardInput = stdin
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        stdin.fileHandleForWriting.write(Data("pass\r\n".utf8))
        try stdin.fileHandleForWriting.close()

        // Hang guard: the server answers nothing, so the command stays at NEGOTIATE once it has the password.
        for _ in 0..<500 where requests.value == 0 && process.isRunning {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(requests.value, 0, "the piped password was not used: the command never reached the server")
    }

    // Keep the pipe open and never contact any real account/server. The real CLI must validate the malformed hash
    // before considering the conflict with --password-stdin or waiting for that pipe's EOF.
    func testSharesRejectsMalformedHashBeforeWaitingForStdin() async throws {
        let requests = LockedCounter()
        let server = try POSIXLoopbackServer(mode: .serveFrames { _ in
            requests.increment()
            return []
        })
        server.start()
        defer { server.close() }

        let process = Process()
        process.executableURL = try smbcliExecutable()
        process.arguments = ["shares", "smb://test@127.0.0.1:\(server.port)", "--nt-hash", "short", "--password-stdin", "--json"]
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "SMB_PASSWORD")
        environment.removeValue(forKey: "SMB_NT_HASH")
        process.environment = environment
        let stdin = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardError = stderr
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        // Hang guard only. Correct behavior does not wait for any SMB operation or stdin input.
        for _ in 0..<500 where process.isRunning {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard !process.isRunning else { return XCTFail("credential rejection waited for stdin or the loopback server") }

        XCTAssertEqual(process.terminationReason, .exit)
        XCTAssertEqual(process.terminationStatus, SMBCLIExitCode.usage)
        XCTAssertEqual(requests.value, 0)
        let output = stderr.fileHandleForReading.readDataToEndOfFile()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
        XCTAssertEqual(json["error"] as? String, "NT hash must be 32 hexadecimal characters")
        XCTAssertEqual(json["category"] as? String, "usage")
        XCTAssertEqual(json["exitCode"] as? Int, Int(SMBCLIExitCode.usage))
    }
}
