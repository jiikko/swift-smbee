import ArgumentParser
import Foundation
@testable import SMBee
@testable import smbcli
import XCTest

// smbcli の pure helper (run() の network 経路から独立した deterministic ロジック) の unit test。
// run() 自体は実サーバ orchestration なので E2E で担保し、ここでは helper だけを対象にする。
final class SMBCLIHelperTests: SMBeeTestCase {
    // MARK: - SMBCLIInterruption (Ctrl-C, issue 173)

    func testFirstCtrlCCancelsTheCommandAndGivesCleanupTheLimit() async {
        let exits = ForcedExitRecorder()
        let scheduled = ScheduledExitRecorder()
        let interruption = SMBCLIInterruption(jsonOutput: false, forceExit: exits.record, scheduleExit: scheduled.record)
        let task = interruption.adopt(Task { try await Task.sleep(for: .seconds(600)) })

        interruption.receiveInterrupt()

        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertTrue(interruption.wasInterrupted)
        XCTAssertEqual(scheduled.delays, [.seconds(5)])
        XCTAssertEqual(exits.reasons, [], "the first Ctrl-C waits for the cleanup")
        scheduled.fire()
        XCTAssertEqual(exits.reasons, [.cleanupTimedOut])
    }

    func testSecondCtrlCExitsWithoutWaitingForTheCleanup() {
        let exits = ForcedExitRecorder()
        let scheduled = ScheduledExitRecorder()
        let interruption = SMBCLIInterruption(jsonOutput: false, forceExit: exits.record, scheduleExit: scheduled.record)
        _ = interruption.adopt(Task { try await Task.sleep(for: .seconds(600)) })

        interruption.receiveInterrupt()
        interruption.receiveInterrupt()

        XCTAssertEqual(exits.reasons, [.secondInterrupt])
        XCTAssertEqual(scheduled.delays.count, 1)
    }

    /// A cancellation handler that blocks (removing a temporary file on a mount that does not answer) must not keep the
    /// cleanup limit from being scheduled.
    func testFirstCtrlCSchedulesTheCleanupLimitBeforeCancelling() async {
        let events = EventLog()
        let interruption = SMBCLIInterruption(
            jsonOutput: false,
            forceExit: { _ in },
            scheduleExit: { _, _ in events.append("schedule") }
        )
        let task = interruption.adopt(Task {
            try await withTaskCancellationHandler {
                try await Task.sleep(for: .seconds(600))
            } onCancel: {
                events.append("cancel")
            }
        })

        interruption.receiveInterrupt()
        _ = await task.result

        XCTAssertEqual(events.entries, ["schedule", "cancel"])
    }

    /// A write to a stdout pipe that nobody reads holds the output lock; Ctrl-C must still cancel, schedule the limit and,
    /// the second time, exit (issue 264).
    func testCtrlCActsWhileAStdoutWriteHoldsTheOutputLock() async throws {
        let stdoutEntered = DispatchSemaphore(value: 0)
        let stdoutRelease = DispatchSemaphore(value: 0)
        let stderrLines = EventLog()
        let stderrWritten = DispatchSemaphore(value: 0)
        let output = SMBCLIStandardError(
            standardError: {
                stderrLines.append($0)
                stderrWritten.signal()
            },
            standardOutput: { _ in
                stdoutEntered.signal()
                stdoutRelease.wait()
            },
            standardOutputSharesStandardError: false,
            standardErrorIsTerminal: false,
            typedPasswords: SMBCLITypedPasswords(in: [])
        )
        DispatchQueue.global().async { output.writeData(Data("blocked".utf8)) }
        XCTAssertEqual(waitOutsideAsync(stdoutEntered, seconds: 5), .success)

        let exits = ForcedExitRecorder()
        let scheduled = ScheduledExitRecorder()
        let interruption = SMBCLIInterruption(
            jsonOutput: false,
            forceExit: exits.record,
            scheduleExit: scheduled.record,
            writeNotice: { output.write($0) }
        )
        let task = interruption.adopt(Task { try await Task.sleep(for: .seconds(600)) })

        // On another thread: a receiveInterrupt that waited for the output lock would otherwise hang the suite.
        let handled = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            interruption.receiveInterrupt()
            handled.signal()
        }
        guard waitOutsideAsync(handled, seconds: 5) == .success else {
            stdoutRelease.signal()
            task.cancel()
            return XCTFail("the first Ctrl-C waited for the output lock")
        }
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertEqual(scheduled.delays, [.seconds(5)])
        DispatchQueue.global().async {
            interruption.receiveInterrupt()
            handled.signal()
        }
        XCTAssertEqual(waitOutsideAsync(handled, seconds: 5), .success, "the second Ctrl-C returned without the output lock")
        XCTAssertEqual(exits.reasons, [.secondInterrupt])
        XCTAssertEqual(stderrLines.entries, [], "the notice waits for the stdout write")

        stdoutRelease.signal()
        XCTAssertEqual(waitOutsideAsync(stderrWritten, seconds: 5), .success, "the notice is written once stdout moves")
        XCTAssertEqual(stderrLines.entries, ["Interrupted: cleaning up (press Ctrl-C again to exit now)\n"])
    }

    /// The forced exit that `forceExit` leaves out: a report blocked on the output lock does not keep it from ending.
    func testTheForcedExitEndsWhileItsReportIsBlocked() {
        let release = DispatchSemaphore(value: 0)
        let terminated = DispatchSemaphore(value: 0)
        let reports = EventLog()
        let interruption = SMBCLIInterruption(
            jsonOutput: true,
            scheduleExit: { _, _ in },
            writeNotice: { _ in },
            reportForcedExit: { reason in
                reports.append("\(reason)")
                release.wait()
            },
            terminate: { terminated.signal() }
        )
        _ = interruption.adopt(Task { try await Task.sleep(for: .seconds(600)) })

        interruption.receiveInterrupt()
        DispatchQueue.global().async { interruption.receiveInterrupt() }

        XCTAssertEqual(terminated.wait(timeout: .now() + 5), .success, "terminated after the report limit")
        XCTAssertEqual(reports.entries, ["secondInterrupt"])
        release.signal()
    }

    func testForcedExitWaitsForItsReportOnlyUpToTheLimit() {
        let release = DispatchSemaphore(value: 0)
        let blocked = EventLog()
        smbcliWait(atMost: .milliseconds(100)) {
            release.wait()
            blocked.append("report")
        }
        XCTAssertEqual(blocked.entries, [], "returned while the report was still blocked")
        release.signal()

        let finished = EventLog()
        smbcliWait(atMost: .seconds(600)) { finished.append("report") }
        XCTAssertEqual(finished.entries, ["report"], "a report that finishes is waited for")
    }

    func testCtrlCBeforeTheCommandStartsCancelsItWhenAdopted() async {
        let interruption = SMBCLIInterruption(jsonOutput: false, forceExit: { _ in }, scheduleExit: { _, _ in })
        interruption.receiveInterrupt()

        let task = interruption.adopt(Task { try await Task.sleep(for: .seconds(600)) })

        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
    }

    func testInterruptedErrorReportsExitCode130() throws {
        let json = try errorJSONString(SMBCLIInterrupted())
        XCTAssertTrue(json.contains("\"exitCode\":130"), json)
        XCTAssertTrue(json.contains("\"category\":\"interrupted\""), json)
        XCTAssertEqual(cliErrorText(SMBCLIInterrupted()), "Error: interrupted\n")
    }

    // MARK: - validateSameShare (mv / cp の same-share guard)

    private func readURL(_ url: String) throws -> SMBURLParser.ReadURL {
        try SMBURLParser.parseReadURL(url)
    }

    func testRemoteParentDirectoryPathsUseScalarSeparatorBoundaries() throws {
        XCTAssertEqual(
            try remoteParentDirectoryPaths(for: "a\\\u{0301}b\\file"),
            ["a", "a\\\u{0301}b"]
        )
    }

    func testVerifiedRelativePathKeepsCombiningMarkAndRefusesPathsOutsideTheRoot() throws {
        func action(_ relativePath: String) -> SMBRecursiveAction {
            SMBRecursiveAction(kind: .upload, path: "share\\" + relativePath, relativePath: relativePath)
        }
        XCTAssertEqual(try verifiedRelativePath(of: action("\u{0301}b\\file")), "\u{0301}b\\file")
        XCTAssertEqual(try verifiedRelativePath(of: action("a/b")), "a\\b")
        for outside in ["", "..\\file", "a\\..\\..\\file", ".", "a\\.\\file"] {
            XCTAssertThrowsError(try verifiedRelativePath(of: action(outside)), outside)
        }
        XCTAssertThrowsError(try verifiedRelativePath(of: SMBRecursiveAction(kind: .upload, path: "share\\file")))
    }

    func testValidateSameShareAllowsIdenticalUserHostPortShare() throws {
        let from = try readURL("smb://user@host:445/share/a.txt")
        let to = try readURL("smb://user@host:445/share/b.txt")
        XCTAssertNoThrow(try validateSameShare(source: from, destination: to, commandName: "mv"))
    }

    func testValidateSameShareRejectsDifferentShare() throws {
        let from = try readURL("smb://user@host/share/a.txt")
        let to = try readURL("smb://user@host/other/b.txt")
        XCTAssertThrowsError(try validateSameShare(source: from, destination: to, commandName: "cp"))
    }

    func testValidateSameShareRejectsDifferentHostPortUser() throws {
        let base = try readURL("smb://user@host:445/share/a.txt")
        let host = try readURL("smb://user@host2:445/share/b.txt")
        let port = try readURL("smb://user@host:446/share/b.txt")
        let user = try readURL("smb://user2@host:445/share/b.txt")
        XCTAssertThrowsError(try validateSameShare(source: base, destination: host, commandName: "mv"))
        XCTAssertThrowsError(try validateSameShare(source: base, destination: port, commandName: "mv"))
        XCTAssertThrowsError(try validateSameShare(source: base, destination: user, commandName: "mv"))
    }

    func testValidateSameShareErrorMessageIncludesCommandName() throws {
        let from = try readURL("smb://user@host/share/a.txt")
        let to = try readURL("smb://user@host/other/b.txt")
        XCTAssertThrowsError(try validateSameShare(source: from, destination: to, commandName: "mv")) { error in
            XCTAssertTrue("\(error)".contains("mv"))
        }
    }

    // MARK: - parseNTHash

    func testParseNTHashAcceptsValid32Hex() throws {
        XCTAssertEqual(try parseNTHash("0123456789abcdefFEDCBA9876543210"), [
            0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10
        ])
    }

    func testParseNTHashRejectsWrongLengthOrNonHex() {
        XCTAssertThrowsError(try parseNTHash("00112233"))
        XCTAssertThrowsError(try parseNTHash("zz112233445566778899aabbccddeeff"))
    }

    // MARK: - parseRange

    func testParseRangeConvertsInclusiveEndToOffsetLength() throws {
        let range = try parseRange("10-19")
        XCTAssertEqual(range.offset, 10)
        XCTAssertEqual(range.length, 10)
    }

    func testParseRangeRejectsMalformedOrReversed() {
        XCTAssertThrowsError(try parseRange("10"))
        XCTAssertThrowsError(try parseRange("20-10"))
        XCTAssertThrowsError(try parseRange("a-b"))
    }

    func testParseRangeAcceptsTheLongestRangeAndRejectsOneByteMore() throws {
        let longest = try parseRange("1-18446744073709551615")
        XCTAssertEqual(longest.offset, 1)
        XCTAssertEqual(longest.length, UInt64.max)
        XCTAssertThrowsError(try parseRange("0-18446744073709551615"))
    }

    // MARK: - formatTransferProgress

    func testFormatTransferProgressWithTotalShowsPercent() {
        let progress = SMBTransferProgress(bytesTransferred: 512, totalBytes: 1024, bytesPerSecond: 256)
        let text = formatTransferProgress(progress)
        XCTAssertTrue(text.contains("(50%)"), text)
        XCTAssertTrue(text.contains("/s"), text)
    }

    func testFormatTransferProgressWithoutTotalOmitsPercent() {
        let progress = SMBTransferProgress(bytesTransferred: 100, totalBytes: nil, bytesPerSecond: 0)
        let text = formatTransferProgress(progress)
        XCTAssertFalse(text.contains("%"), text)
        XCTAssertTrue(text.hasPrefix("transferred "), text)
    }

    // MARK: - makeCredential (排他ルール)

    /// (user in the URL × --anonymous × where a secret comes from), with the environment given (issue 228).
    func testMakeCredentialOverUserAnonymousAndSecretSources() throws {
        enum Expected: Equatable {
            case anonymous(warned: Bool)
            case user
            case refused(String)
        }
        let hash = "00112233445566778899aabbccddeeff"
        let anonymousRefusal = Expected.refused("--anonymous cannot be combined with a username, password, or NT hash")
        let noUserRefusal = Expected.refused("A password or NT hash was given, but the SMB URL has no username (smb://user@host/share)")
        let cases: [(user: String?, flags: [String], urlPassword: String?, environment: [String: String], expected: Expected)] = [
            (nil, ["--anonymous"], nil, [:], .anonymous(warned: false)),
            ("", ["--guest"], nil, [:], .anonymous(warned: false)),
            ("u", ["--anonymous"], nil, [:], anonymousRefusal),
            (nil, ["--anonymous"], "p", [:], anonymousRefusal),
            (nil, ["--anonymous"], nil, ["SMB_PASSWORD": "p"], anonymousRefusal),
            (nil, ["--anonymous", "--nt-hash", hash], nil, [:], anonymousRefusal),
            (nil, [], nil, [:], .anonymous(warned: true)),
            ("", [], nil, [:], .anonymous(warned: true)),
            (nil, [], "p", [:], noUserRefusal),
            (nil, [], nil, ["SMB_PASSWORD": "p"], noUserRefusal),
            (nil, [], nil, ["SMB_NT_HASH": hash], noUserRefusal),
            (nil, ["--nt-hash", hash], nil, [:], noUserRefusal),
            ("u", [], "p", [:], .user),
            ("u", [], nil, ["SMB_PASSWORD": "p"], .user),
            ("u", [], nil, ["SMB_NT_HASH": hash], .user),
            ("u", [], "p", ["SMB_NT_HASH": hash], .refused("Use either an NT hash or a password, not both"))
        ]
        for item in cases {
            let label = "user=\(item.user ?? "nil") flags=\(item.flags) urlPassword=\(item.urlPassword ?? "nil") env=\(item.environment.keys.sorted())"
            let auth = try AuthOptions.parse(item.flags)
            var warnings: [String] = []
            let actual: Expected
            do {
                let credential = try makeCredential(
                    username: item.user,
                    password: item.urlPassword,
                    auth: auth,
                    environment: item.environment,
                    warn: { warnings.append($0) }
                )
                actual = credential.isAnonymous ? .anonymous(warned: !warnings.isEmpty) : .user
                if actual == .user { XCTAssertEqual(credential.username, item.user, label) }
            } catch {
                actual = .refused(cliErrorMessage(error))
            }
            XCTAssertEqual(actual, item.expected, label)
            XCTAssertLessThanOrEqual(warnings.count, 1, label)
        }
    }

    func testMakeCredentialRejectsBothNTHashAndPassword() throws {
        let auth = try AuthOptions.parse(["--nt-hash", "00112233445566778899aabbccddeeff"])
        XCTAssertThrowsError(
            try makeCredential(username: "user", password: "pass", auth: auth)
        )
    }

    /// `shares` takes a server URL, and its password is used like the share URL's password of the other subcommands (issue 161).
    func testServerURLCredentialUsesTheURLPasswordLikeTheShareURL() throws {
        let (endpoint, credential) = try makeServerEndpointAndCredential(url: "smb://user:p%40ss@server:1445", auth: try AuthOptions.parse([]))
        XCTAssertEqual(endpoint.host, "server")
        XCTAssertEqual(endpoint.port, 1445)
        XCTAssertEqual(credential.username, "user")
        XCTAssertEqual(credential.password, "p@ss")
        let shareCredential = try makeEndpointAndCredential(url: "smb://user:p%40ss@server:1445/share", auth: try AuthOptions.parse([])).1
        XCTAssertEqual(credential.password, shareCredential.password)
        XCTAssertEqual(credential.isAnonymous, shareCredential.isAnonymous)

        for options in [["--anonymous"], ["--nt-hash", "00112233445566778899aabbccddeeff"]] {
            XCTAssertThrowsError(
                try makeServerEndpointAndCredential(url: "smb://user:pass@server", auth: try AuthOptions.parse(options)),
                "a URL password with \(options) is refused, as for the share URL"
            )
        }
    }

    /// `smbcli shares` itself takes the credential from the URL: without the password it stops at the missing-password
    /// ValidationError before connecting (the guards below rule out the other password sources), with it the run reaches the transport.
    func testSharesCommandUsesTheURLPassword() async throws {
        try requireURLCredential()
        // With a terminal on stdin a regression would prompt for the password and wait instead of failing.
        guard isatty(STDIN_FILENO) == 0 else {
            throw XCTSkip("stdin is a terminal")
        }
        let transport = InMemoryTransport(inbound: [], mode: .eofWhenDrained)
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }

        do {
            try await Shares.parse(["smb://user:pass@server"]).run()
            XCTFail("shares unexpectedly succeeded against an empty transport")
        } catch let error as ValidationError {
            XCTFail("shares did not use the URL password: \(error)")
        } catch {
            // The empty transport fails the first receive.
        }
        XCTAssertFalse(transport.outbound.isEmpty, "shares connected and sent its NEGOTIATE")
    }

    // MARK: - TransportOptions.duration

    func testTransportDurationNilWhenUnset() throws {
        let options = try TransportOptions.parse([])
        XCTAssertNil(options.duration)
        XCTAssertNil(options.operationDuration)
        XCTAssertNil(options.perFileDuration)
    }

    func testTransportDurationConvertsSeconds() throws {
        let options = try TransportOptions.parse(["--timeout", "2", "--operation-timeout", "2.5", "--per-file-timeout", "1.25"])
        XCTAssertEqual(options.duration, .seconds(2))
        XCTAssertEqual(options.operationDuration, .seconds(2) + .milliseconds(500))
        XCTAssertEqual(options.perFileDuration, .seconds(1) + .milliseconds(250))
    }

    func testTransportDurationRejectsInvalidValues() {
        for value in ["0", "-1", "nan", "inf", "999999999"] {
            XCTAssertThrowsError(try TransportOptions.parse(["--timeout", value]))
        }
    }

    func testOperationAndPerFileDurationsRejectInvalidValues() {
        for option in ["--operation-timeout", "--per-file-timeout"] {
            for value in ["0", "-1", "nan", "inf", "999999999"] {
                XCTAssertThrowsError(try TransportOptions.parse([option, value]))
            }
        }
    }

    /// The message names the option out of range (issue 229).
    func testAnInvalidTimeoutNamesItsOption() {
        for option in ["--timeout", "--operation-timeout", "--per-file-timeout"] {
            XCTAssertThrowsError(try TransportOptions.parse(["--timeout", "5", option, "0"])) { error in
                XCTAssertTrue(TransportOptions.message(for: error).hasPrefix("\(option) must be"), TransportOptions.message(for: error))
            }
        }
    }

    func testSetACLWritesDenyACEsBeforeAllowACEs() throws {
        let command = try SetACL.parse([
            "smb://user@host/share/f",
            "--allow", "S-1-1-0:0x1F01FF", "--allow", "S-1-5-32-545:0x120089",
            "--deny", "S-1-5-21-1-2-3-1001:0x00010000"
        ])
        let dacl = try XCTUnwrap(command.makeDACL())
        XCTAssertEqual(dacl.map(\.type), [1, 0, 0])
        XCTAssertEqual(dacl.map(\.trusteeSID), ["S-1-5-21-1-2-3-1001", "S-1-1-0", "S-1-5-32-545"])

        XCTAssertNil(try SetACL.parse(["smb://user@host/share/f", "--owner", "S-1-5-32-544"]).makeDACL())
    }

    /// The usage line puts the URL last (issue 0346).
    func testSetACLReadsAURLWrittenRightAfterAnACE() {
        let url = "smb://user@host/share/f"
        let everyone = "S-1-1-0:0x1F01FF"
        let users = "S-1-5-32-545:0x120089"
        let commandLines: [(arguments: [String], allow: [String], deny: [String])] = [
            (["--allow", everyone, url], [everyone], []),
            (["--deny", everyone, url], [], [everyone]),
            (["--allow=\(everyone)", url], [everyone], []),
            (["--allow", everyone, "--allow", users, url], [everyone, users], []),
            (["--allow", everyone, "--deny", users, url], [everyone], [users]),
            (["--json", "--allow", everyone, url], [everyone], []),
            (["--deny", everyone, url, "--force"], [], [everyone])
        ]
        for (arguments, allow, deny) in commandLines {
            guard let command = try? SMBCLI.parseAsRoot(["setacl"] + arguments) as? SetACL else {
                XCTFail("refused: \(arguments)")
                continue
            }
            XCTAssertEqual(command.url, url, "\(arguments)")
            XCTAssertEqual(command.allow, allow, "\(arguments)")
            XCTAssertEqual(command.deny, deny, "\(arguments)")
        }
    }

    func testSetACLRefusesAnACEWithoutItsOwnOption() {
        let url = "smb://user@host/share/f"
        let everyone = "S-1-1-0:0x1F01FF"
        let users = "S-1-5-32-545:0x120089"
        let ownOption = "Each ACE needs its own --allow or --deny"
        let commandLines: [(arguments: [String], message: String)] = [
            ([url, "--allow", everyone, users], "Unexpected argument '\(users)'"),
            ([url, "--deny", everyone, users], "Unexpected argument '\(users)'"),
            (["--allow", everyone, users, "--force", url], ownOption),
            (["--allow", everyone, users, "--", url], ownOption),
            (["--deny", everyone, users, url], ownOption),
            ([everyone, url], ownOption)
        ]
        for (arguments, message) in commandLines {
            XCTAssertThrowsError(try SMBCLI.parseAsRoot(["setacl"] + arguments), "\(arguments)") { error in
                let report = cliFailureReport(error, jsonOutput: false, showsUsage: true)
                XCTAssertEqual(report.code, SMBCLIExitCode.usage, "\(arguments)")
                XCTAssertEqual(report.standardError.components(separatedBy: "\n").first, "Error: \(message)", "\(arguments)")
            }
        }
    }

    /// Refused while parsing, before `run` could ask for a password (issue 229).
    func testSetACLRefusesMissingOrMalformedACEsWhileParsing() {
        for arguments in [["smb://user@host/share/f"], ["smb://user@host/share/f", "--allow", "S-1-1-0"]] {
            XCTAssertThrowsError(try SetACL.parse(arguments), "\(arguments)")
        }
    }

    func testSuccessJSONStringShape() throws {
        let data = try XCTUnwrap(successJSONString(command: "put", path: "dir\\file.txt").data(using: .utf8))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(object["ok"] as? Bool, true)
        XCTAssertEqual(object["command"] as? String, "put")
        XCTAssertEqual(object["path"] as? String, "dir\\file.txt")
    }

    func testErrorJSONStringShape() throws {
        let error = SMBError.notFound(status: 0xc000_0034, operation: "CREATE")
        let data = try XCTUnwrap(errorJSONString(error).data(using: .utf8))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(object["ok"] as? Bool, false)
        XCTAssertEqual(object["category"] as? String, "smb")
        XCTAssertEqual(object["exitCode"] as? Int, Int(SMBCLIExitCode.notFound))
        XCTAssertNotNil(object["error"] as? String)
    }

    func testABatchFileFailureNamesTheFileAndKeepsTheUnderlyingExitCode() throws {
        let samples: [Error] = [
            SMBError.notFound(status: 0xc000_0034, operation: "CREATE"),
            SMBError.accessDenied(status: 0xc000_0022, operation: "WRITE"),
            SMBError.connectionLost(operation: "READ"),
            SMBTransportError.timedOut,
            CancellationError(),
            CocoaError(.fileWriteNoPermission)
        ]
        for underlying in samples {
            let wrapped = SMBCLIFileFailure(path: "dir\\a.txt", underlying: underlying)
            XCTAssertEqual(cliErrorOutcome(wrapped), cliErrorOutcome(underlying), "\(underlying)")
            XCTAssertEqual(cliErrorMessage(wrapped), "dir\\a.txt: " + cliErrorMessage(underlying))
        }
        let json = try errorJSONString(SMBCLIFileFailure(
            path: "dir\\a.txt",
            underlying: SMBError.notFound(status: 0xc000_0034, operation: "CREATE")
        ))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(object["error"] as? String, "dir\\a.txt: " + cliErrorMessage(SMBError.notFound(status: 0xc000_0034, operation: "CREATE")))
        XCTAssertEqual(object["exitCode"] as? Int, Int(SMBCLIExitCode.notFound))
        XCTAssertEqual(object["category"] as? String, "smb")
    }

    func testBatchFileContextWrapsOnceAndPassesResultsThrough() async throws {
        let value = try await withBatchFileContext(path: "a") { 7 }
        XCTAssertEqual(value, 7)
        do {
            try await withBatchFileContext(path: "outer") {
                try await withBatchFileContext(path: "inner") { throw SMBError.connectionLost(operation: "READ") }
            }
            XCTFail("expected a failure")
        } catch let failure as SMBCLIFileFailure {
            XCTAssertEqual(failure.path, "inner")
            XCTAssertFalse(failure.underlying is SMBCLIFileFailure)
        }
    }

    func testParseTimeValidationErrorsShowTheMessageNotTheParserWrapper() throws {
        XCTAssertThrowsError(try SMBCLI.parseAsRoot(["get", "smb://u@h/s/f", "/tmp/x", "--dry-run"])) { error in
            XCTAssertEqual(cliErrorText(error), "Error: --dry-run requires --recursive\n")
            guard let data = try? errorJSONString(error).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return XCTFail("error JSON did not encode")
            }
            XCTAssertEqual(object["error"] as? String, "--dry-run requires --recursive")
            XCTAssertEqual(object["category"] as? String, "usage")
        }
        let smbError = SMBError.notFound(status: 0xc000_0034, operation: "CREATE")
        XCTAssertEqual(
            cliErrorText(smbError),
            "Error: The file or directory does not exist (CREATE: 0xC0000034 STATUS_OBJECT_NAME_NOT_FOUND)\n"
        )
        let incomplete = SMBError.recursiveOperationIncomplete(failures: [
            SMBRecursiveFailure(path: "a", message: "m"),
            SMBRecursiveFailure(path: "b", error: SMBError.accessDenied(status: 0xc000_0022, operation: "WRITE"))
        ])
        XCTAssertEqual(
            cliErrorText(incomplete),
            "Error: recursive operation incomplete\na: m\nb: Access was denied (WRITE: 0xC0000022 STATUS_ACCESS_DENIED)\n"
        )
        // The JSON error keeps the failed paths too.
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try errorJSONString(incomplete).utf8)) as? [String: Any]
        )
        XCTAssertEqual(
            json["error"] as? String,
            "recursive operation incomplete\na: m\nb: Access was denied (WRITE: 0xC0000022 STATUS_ACCESS_DENIED)"
        )
        // ... and as structure, so a consumer does not parse the text (issue 229).
        XCTAssertEqual(json["failures"] as? [[String: String]], [
            ["path": "a", "message": "m"],
            ["path": "b", "message": "Access was denied (WRITE: 0xC0000022 STATUS_ACCESS_DENIED)"]
        ])
        let wrapped = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Data(try errorJSONString(SMBCLIFileFailure(path: "dir", underlying: incomplete)).utf8)
            ) as? [String: Any]
        )
        XCTAssertEqual((wrapped["failures"] as? [[String: String]])?.map { $0["path"] }, ["a", "b"])
        let single = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try errorJSONString(SMBError.accessDenied(status: 0xc000_0022, operation: "WRITE")).utf8))
                as? [String: Any]
        )
        XCTAssertNil(single["failures"], "only a recursive failure has the key")
    }

    /// A failure that is not an `SMBError` prints the sentence of SMBee's own errors; another error keeps its message,
    /// whose text does not depend on the platform (issue 190).
    func testRecursiveFailureLinesUseTheSentenceOfSMBeeErrors() throws {
        struct LocalFailure: Error {}
        let refused = SMBTransportError.connectFailed(SMBConnectFailure(reason: .refused, attempts: [], detail: nil))
        let codec = SMBCodecError.invalidValue("bad name")
        let incomplete = SMBError.recursiveOperationIncomplete(failures: [
            SMBRecursiveFailure(path: "a", error: SMBTransportError.timedOut),
            SMBRecursiveFailure(path: "b", error: refused),
            SMBRecursiveFailure(path: "c", error: codec),
            SMBRecursiveFailure(path: "d", error: LocalFailure())
        ])
        let sentences = try ([SMBTransportError.timedOut, refused, codec] as [any LocalizedError]).map { try XCTUnwrap($0.errorDescription) }
        XCTAssertEqual(
            cliErrorText(incomplete),
            "Error: recursive operation incomplete\na: \(sentences[0])\nb: \(sentences[1])\nc: \(sentences[2])\n" +
                "d: \(String(describing: LocalFailure()))\n"
        )
        XCTAssertNotEqual(sentences[0], String(describing: SMBTransportError.timedOut))
    }

    /// A path a server chose cannot add a line of its own to the error text; the JSON error keeps the path as it is
    /// (issue 167).
    func testAServerChosenPathInAnErrorStaysOnItsLine() throws {
        let path = "x\nError: fake.txt\u{1B}[2J"
        let incomplete = SMBError.recursiveOperationIncomplete(failures: [SMBRecursiveFailure(path: path, message: "m")])
        let fileFailure = SMBCLIFileFailure(path: path, underlying: incomplete)

        XCTAssertEqual(
            cliErrorText(incomplete),
            #"Error: recursive operation incomplete"# + "\n" + #"x\u000aError: fake.txt\u001b[2J: m"# + "\n"
        )
        XCTAssertEqual(
            cliErrorText(fileFailure),
            #"Error: x\u000aError: fake.txt\u001b[2J: recursive operation incomplete"# + "\n"
                + #"x\u000aError: fake.txt\u001b[2J: m"# + "\n"
        )
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try errorJSONString(incomplete).utf8)) as? [String: Any]
        )
        XCTAssertEqual(json["error"] as? String, "recursive operation incomplete\n\(path): m")
    }

    // MARK: - Failure output (issue 221)

    func testAParseErrorShowsTheMessageAndTheUsageOfTheCommand() throws {
        let cases: [[String]] = [
            ["get"],
            ["get", "smb://u@h/s/f", "/tmp/x", "--no-such-flag"],
            ["ls", "smb://u@h/s", "--operation-timeout", "0"]
        ]
        for arguments in cases {
            XCTAssertThrowsError(try SMBCLI.parseAsRoot(arguments), "\(arguments)") { error in
                let report = cliFailureReport(error, jsonOutput: false, showsUsage: true)
                XCTAssertFalse(report.standardError.contains("CommandError("), "\(arguments): \(report.standardError)")
                XCTAssertTrue(report.standardError.contains("Usage: smbcli \(arguments[0])"), "\(arguments): \(report.standardError)")
                XCTAssertTrue(report.standardError.hasSuffix("\n"), "\(arguments)")
                XCTAssertEqual(report.code, SMBCLIExitCode.usage, "\(arguments)")

                let json = cliFailureReport(error, jsonOutput: true, showsUsage: true)
                XCTAssertFalse(json.standardError.contains("Usage:"), "\(arguments): \(json.standardError)")
                let object = try? JSONSerialization.jsonObject(with: Data(json.standardError.utf8)) as? [String: Any]
                XCTAssertEqual(object?["error"] as? String, SMBCLI.message(for: error), "\(arguments)")
                XCTAssertEqual(object?["category"] as? String, "usage", "\(arguments)")
            }
        }
    }

    func testAnErrorFromRunGetsNoUsage() {
        let report = cliFailureReport(ValidationError("size verification failed"), jsonOutput: false, showsUsage: false)
        XCTAssertEqual(report.standardError, "Error: size verification failed\n")
        XCTAssertEqual(report.code, SMBCLIExitCode.usage)
    }

    func testTheJSONFormOfAParseErrorComesFromTheArgumentsBeforeTheSeparator() {
        XCTAssertTrue(smbcliJSONOutputRequested(in: ["smbcli", "get", "--json"]))
        XCTAssertFalse(smbcliJSONOutputRequested(in: ["smbcli", "mget", "smb://u@h/s", "--", "--json"]))
        XCTAssertFalse(smbcliJSONOutputRequested(in: ["smbcli", "get"]))
    }

    func testTheJSONFormAfterParsingComesFromTheParsedFlag() throws {
        XCTAssertTrue(SMBCLIParsedCommand(try SMBCLI.parseAsRoot(["get", "smb://u@h/s/f", "/tmp/x", "--json"])).jsonOutput)
        XCTAssertFalse(SMBCLIParsedCommand(try SMBCLI.parseAsRoot(["get", "smb://u@h/s/f", "/tmp/x"])).jsonOutput)
        XCTAssertFalse(SMBCLIParsedCommand(try SMBCLI.parseAsRoot(["mget", "smb://u@h/s", "/tmp/x", "--", "--json"])).jsonOutput)
    }

    func testEveryCommandWithAJSONFlagReportsItsParsedValue() {
        for command in SMBCLI.configuration.subcommands {
            let name = command.configuration.commandName ?? "\(command)"
            XCTAssertEqual(
                command.helpMessage().contains("--json"),
                command is SMBCLIJSONOutputCommand.Type,
                "\(name): a command with --json must conform to SMBCLIJSONOutputCommand, and only such a command"
            )
        }
    }

    // MARK: - --resume with a kept destination (issue 225)

    func testGetAndPutRefuseResumeWithADestinationTheUserAskedToKeep() {
        let commands: [(name: String, arguments: [String])] = [
            ("get", ["get", "smb://u@h/s/f", "/tmp/x"]),
            ("put", ["put", "/tmp/x", "smb://u@h/s/f"])
        ]
        let refused: [[String]] = [
            ["--resume", "--no-overwrite"],
            ["--resume", "--no-replace"],
            ["--resume", "--no-overwrite", "--recursive"],
            ["--resume", "--no-replace", "--recursive", "--skip-existing"]
        ]
        let accepted: [[String]] = [
            ["--resume"],
            ["--resume", "--replace"],
            ["--resume", "--recursive", "--skip-existing"],
            ["--no-overwrite"],
            ["--no-replace", "--recursive", "--skip-existing"]
        ]
        for command in commands {
            for flags in refused {
                XCTAssertThrowsError(try SMBCLI.parseAsRoot(command.arguments + flags), "\(command.name) \(flags)") { error in
                    XCTAssertTrue(
                        cliErrorText(error).contains("--resume writes into an existing destination"),
                        "\(command.name) \(flags): \(cliErrorText(error))"
                    )
                    XCTAssertEqual(SMBCLI.exitCode(for: error), .validationFailure, "\(command.name) \(flags)")
                }
            }
            for flags in accepted {
                XCTAssertNoThrow(try SMBCLI.parseAsRoot(command.arguments + flags), "\(command.name) \(flags)")
            }
        }
    }

    // MARK: - --replace / --no-replace (issue 226)

    private func replacesExisting(_ arguments: [String]) throws -> Bool {
        let command = try SMBCLI.parseAsRoot(arguments)
        switch command {
        case let get as Get: return try get.replacesExisting
        case let put as Put: return try put.replacesExisting
        case let copy as Copy: return try copy.replacesExisting
        case let move as Move: return try move.replacesExisting
        default: throw ValidationError("unexpected command \(type(of: command))")
        }
    }

    func testReplaceFlagsStateTheDirectionAndOmittingThemKeepsEachCommandsOwn() throws {
        let get = ["get", "smb://u@h/s/f", "/tmp/x"]
        let put = ["put", "/tmp/x", "smb://u@h/s/f"]
        let copy = ["cp", "smb://u@h/s/a", "smb://u@h/s/b"]
        let move = ["mv", "smb://u@h/s/a", "smb://u@h/s/b"]

        XCTAssertTrue(try replacesExisting(get))
        XCTAssertTrue(try replacesExisting(put))
        XCTAssertFalse(try replacesExisting(copy))
        XCTAssertFalse(try replacesExisting(move))
        for arguments in [get, put, copy, move] {
            XCTAssertTrue(try replacesExisting(arguments + ["--replace"]), arguments[0])
            XCTAssertFalse(try replacesExisting(arguments + ["--no-replace"]), arguments[0])
            XCTAssertThrowsError(try SMBCLI.parseAsRoot(arguments + ["--replace", "--no-replace"]), arguments[0])
        }
        for arguments in [get, put] {
            XCTAssertFalse(try replacesExisting(arguments + ["--no-overwrite"]), arguments[0])
            XCTAssertFalse(try replacesExisting(arguments + ["--no-overwrite", "--no-replace"]), arguments[0])
            XCTAssertThrowsError(try SMBCLI.parseAsRoot(arguments + ["--replace", "--no-overwrite"]), arguments[0]) { error in
                XCTAssertEqual(cliErrorText(error), "Error: --replace and --no-overwrite cannot be used together\n")
            }
        }
    }

    func testSparseRangesJSONStringUsesStableNumericShape() throws {
        let json = try sparseRangesJSONString([
            SMBAllocatedRange(offset: 4096, length: 8192),
            SMBAllocatedRange(offset: 16384, length: 256)
        ])
        let value = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        XCTAssertEqual(value.count, 2)
        XCTAssertEqual(value[0]["offset"] as? Int, 4096)
        XCTAssertEqual(value[0]["length"] as? Int, 8192)
        XCTAssertEqual(value[1]["offset"] as? Int, 16384)
        XCTAssertEqual(value[1]["length"] as? Int, 256)
    }

    func testByteRangeLockCommandParsesItsSafetyOptions() throws {
        let command = try ByteRangeLock.parse([
            "smb://user@host/share/file.bin", "--offset", "128", "--length", "64",
            "--shared", "--wait", "--hold-seconds", "1.5", "--json"
        ])
        XCTAssertEqual(command.offset, 128)
        XCTAssertEqual(command.length, 64)
        XCTAssertTrue(command.shared)
        XCTAssertTrue(command.wait)
        XCTAssertEqual(command.holdSeconds, 1.5)
        XCTAssertTrue(command.json)
    }

    func testByteRangeLockCommandRejectsUnboundedHoldDuration() throws {
        XCTAssertThrowsError(try ByteRangeLock.validateOptions(length: 1, holdSeconds: 999999999))
        XCTAssertThrowsError(try ByteRangeLock.validateOptions(length: 0, holdSeconds: 1))
        XCTAssertNoThrow(try ByteRangeLock.validateOptions(length: 1, holdSeconds: 7 * 24 * 60 * 60))
    }
}

/// `DispatchSemaphore.wait` is unavailable in an async function on Darwin; a synchronous function may call it.
private func waitOutsideAsync(_ semaphore: DispatchSemaphore, seconds: Double) -> DispatchTimeoutResult {
    semaphore.wait(timeout: .now() + seconds)
}

private final class ScheduledExitRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var scheduled: [(DispatchTimeInterval, @Sendable () -> Void)] = []

    var delays: [DispatchTimeInterval] {
        lock.withLock { scheduled.map(\.0) }
    }

    func record(_ delay: DispatchTimeInterval, _ exit: @escaping @Sendable () -> Void) {
        lock.withLock { scheduled.append((delay, exit)) }
    }

    func fire() {
        let exits = lock.withLock { scheduled.map(\.1) }
        exits.forEach { $0() }
    }
}

private final class ForcedExitRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [SMBCLIInterruption.ForcedExit] = []

    var reasons: [SMBCLIInterruption.ForcedExit] {
        lock.withLock { recorded }
    }

    func record(_ reason: SMBCLIInterruption.ForcedExit) {
        lock.withLock { recorded.append(reason) }
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var entries: [String] {
        lock.withLock { recorded }
    }

    func append(_ entry: String) {
        lock.withLock { recorded.append(entry) }
    }
}
