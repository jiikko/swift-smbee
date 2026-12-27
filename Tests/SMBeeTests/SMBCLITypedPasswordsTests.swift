import ArgumentParser
import Foundation
import SMBee
@testable import smbcli
import XCTest

/// A password typed on the command line does not come back on stderr (issue 349).
final class SMBCLITypedPasswordsTests: SMBeeTestCase {
    /// The real command, because what is hidden comes from the arguments of the process. None of these reaches the network.
    func testAURLInTheWrongPlaceComesBackWithoutItsPassword() async throws {
        let directory = try makeScratchDirectory().path
        let url = "smb://user:SECRET-349@127.0.0.1:1/share/a"
        let usage = SMBCLIExitCode.usage
        let cases: [(arguments: [String], status: Int32)] = [
            ([url], usage),
            (["stta", url], usage),
            (["stat", url, url], usage),
            (["stat", "--json", url, url], usage),
            (["stat", "--timeout", url, url], usage),
            (["stat", "--timeout=\(url)", url], usage),
            (["stat", "--debug=\(url)", url], usage),
            (["stat", "--password-stdin", url, url], usage),
            (["mget", url, "*.log", url], usage),
            (["mget", "--json", url, "*.log", url], usage),
            (["mput", url, "*.log", url], usage),
            (["mput", directory, url, url], SMBCLIExitCode.success)
        ]
        for (arguments, status) in cases {
            let run = try await runSmbcli(arguments)
            XCTAssertEqual(run.status, status, "\(arguments): \(run.stderr)")
            XCTAssertFalse((run.stdout + run.stderr).contains("SECRET-349"), "\(arguments): \(run.stdout)\(run.stderr)")
            let text = run.stderr.replacingOccurrences(of: #"\/"#, with: "/")
            XCTAssertTrue(text.contains("smb://***@127.0.0.1:1/share/a"), "\(arguments): \(run.stderr)")
        }
    }

    func testAPasswordIsHiddenWhateverItsCharacters() throws {
        let passwords = ["S3CRET", "S3@CRET", "S3/CRET#?", "S3=CRET", "S3'CRET", #"S3"CRET\"#, "S3\nCRET", "S3\u{9B}CRET\u{202E}"]
        for password in passwords {
            let url = "smb://user:\(password)@host/share"
            XCTAssertEqual(try message(for: ["stta", url]), "2 unexpected arguments: 'stta', 'smb://***@host/share'", password)
            XCTAssertEqual(try jsonMessage(for: ["stta", url]), "2 unexpected arguments: 'stta', 'smb://***@host/share'", password)

            let streams = RecordedStreams()
            streams.writer(standardOutputSharesStandardError: false, arguments: ["mput", ".", url, url])
                .writeErrorLine("Warning: no files matched '\(url)'")
            XCTAssertEqual(streams.standardError, "Warning: no files matched 'smb://***@host/share'\n", password)
        }
    }

    func testAPasswordIsHiddenHoweverTheURLIsMistyped() throws {
        let cases: [(typed: String, shown: String)] = [
            ("smb://user:S3CRET", "smb://***"),
            ("smb://user:S3/CRET", "smb://***"),
            ("SMB://user:S3CRET", "SMB://***"),
            ("smb:///user:S3CRET", "smb://***"),
            ("//user:S3CRET@host/share", "//***@host/share"),
            ("smb//user:S3CRET@host/share", "smb//***@host/share"),
            ("smb:/user:S3CRET@host/share", "smb:/***@host/share"),
            ("smb:/user:S3CRET", "smb:/***"),
            ("SMB:/user:S3CRET", "SMB:/***"),
            ("cifs:/user:S3CRET@host/share", "***@host/share"),
            ("user:S3CRET@host/share", "***@host/share"),
            ("user:S3//CRET@host/share", "***@host/share"),
            ("DOMAIN/user:S3CRET@host/share", "***@host/share"),
            ("smb://user:S3CRET@host/a\nsmb://user:S3CRET@host/b", "smb://***@host/b")
        ]
        for (typed, shown) in cases {
            XCTAssertEqual(try message(for: ["stta", typed]), "2 unexpected arguments: 'stta', '\(shown)'")
        }
        for value in ["user:S3CRET@host", "user:S3=CRET@host"] {
            XCTAssertEqual(
                try message(for: ["stat", "--timeout=\(value)", "smb://user@host/share"]),
                "The value '***@host' is invalid for '--timeout <timeout>'"
            )
        }
    }

    func testAPasswordGivenToPasswordStdinIsHidden() throws {
        let url = "smb://user@host/share"
        for password in ["S3CRET", "S3//CRET", "a"] {
            XCTAssertEqual(try message(for: ["stat", url, "--password-stdin", password]), "Unexpected argument '***'")
        }
        for password in ["S3CRET", "S3=CRET"] {
            XCTAssertEqual(
                try message(for: ["stat", url, "--password-stdin=\(password)"]),
                "The option '--password-stdin' does not take any value, but '***' was specified."
            )
        }
        XCTAssertEqual(try message(for: ["stat", "--password-stdin", url, url]), "Unexpected argument '\(url)'")
        XCTAssertEqual(try message(for: ["stat", url, "--password-stdin", "./out"]), "Unexpected argument './out'")
        XCTAssertEqual(try message(for: ["stat", url, "--password-stdin", "--tmieout"]), "Unknown option '--tmieout'. Did you mean '--timeout'?")
    }

    /// The command takes the password for the argument that is missing, and names it.
    func testAPasswordGivenToPasswordStdinIsHiddenWhereAnArgumentIsMissing() async throws {
        let directory = try makeScratchDirectory().path
        let url = "smb://user@127.0.0.1:1/share"
        let cases: [(arguments: [String], shown: String)] = [
            (["mget", url, "*.log", "--password-stdin", "SECRET-349"], "Local destination directory does not exist: '***'"),
            (["mput", "--password-stdin", "SECRET-349", "*.log", url], "Local source directory does not exist: '***'"),
            (["mput", directory, "--password-stdin", "SECRET-349", url], "Warning: no files matched '***'")
        ]
        for (arguments, shown) in cases {
            for json in [[], ["--json"]] {
                let run = try await runSmbcli(arguments + json)
                XCTAssertTrue(run.stderr.contains(shown), "\(arguments + json): \(run.stderr)")
                XCTAssertFalse((run.stdout + run.stderr).contains("SECRET-349"), "\(arguments + json): \(run.stdout)\(run.stderr)")
            }
        }
    }

    /// `watch` takes a domain typed in front of the user for the host, and the user info for the share.
    func testAUserInfoTakenForAShareIsHiddenInANotice() throws {
        let cases: [(userInfo: String, shown: String)] = [
            ("user:S3CRET", "***"), ("user:S3%40CRET", "***"), ("us%20er:S3%25%23CRET", "***"),
            ("user:S3/CRET", "***/***"), ("user:S3@/CRET", "***@/***"), ("user:S3/CRET@/", "***/***@/"), ("user@corp.example:S3/CRET", "***/***")
        ]
        for (userInfo, shown) in cases {
            let url = "smb://DOMAIN/\(userInfo)@host/share/a"
            let endpoint = try SMBURLParser.parseReadURL(url)
            let streams = RecordedStreams()
            streams.writer(standardOutputSharesStandardError: false, standardErrorIsTerminal: true, arguments: ["watch", url])
                .writeWaitingNotice("Watching \(noticePath(share: endpoint.share, path: endpoint.path)) for changes; Ctrl-C stops.")

            let notice = streams.standardError.replacingOccurrences(of: #"\"#, with: "/")
            XCTAssertEqual(notice, "Watching \(shown)@host/share/a for changes; Ctrl-C stops.\n", userInfo)
        }
    }

    /// Foundation names the file in the error it throws, on Darwin as a path, as a name with `/` for `:` and as a URL.
    func testAURLTakenForALocalFileIsNamedWithoutItsPassword() throws {
        let files = FileManager.default
        // Without the directory above it, none of the calls can succeed and leave a file named after the URL.
        let missingDirectory = try makeScratchDirectory().appendingPathComponent("missing", isDirectory: true)
        let other = missingDirectory.appendingPathComponent("other")
        let calls: [(name: String, call: (URL) throws -> Void)] = [
            ("read", { _ = try FileHandle(forReadingFrom: $0) }),
            ("write", { _ = try FileHandle(forWritingTo: $0) }),
            ("attributes", { _ = try files.attributesOfItem(atPath: $0.path) }),
            ("list", { _ = try files.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }),
            ("create", { try files.createDirectory(at: $0, withIntermediateDirectories: false) }),
            ("move", { try files.moveItem(at: $0, to: other) }),
            ("replace", { _ = try files.replaceItemAt($0, withItemAt: other) }),
            ("remove", { try files.removeItem(at: $0) })
        ]
        let urls = [
            "smb://user:%@host", "smb://user:%@host/share/a", "user:%@host", "user:%@host/share/a", "smb://user:%",
            "smb://user:%@host/share/a@2x.png", "smb://user:%/share/a.png", "smb:/user:%@host/share/a", "DOMAIN/user:%@host/share/a",
            "smb://user@corp.example:%@host/share/a", "smb://user:S3/%@"
        ]
        let typedURLs = urls.flatMap { url in
            (["S3CRET", "S3%40CRET", "S3#CRET é"] + (url.contains("@host") ? ["S3//CRET", "S3@CRET", "S3@/CRET", "S3/CRET@/"] : [])).map { url.replacingOccurrences(of: "%", with: $0) }
        }
        for typed in typedURLs {
            // One writer for all the calls: a writer looks for the passwords when it is made, and one for each call took this
            // test past the time limit of a test case on CI.
            let streams = RecordedStreams()
            let output = streams.writer(standardOutputSharesStandardError: false, arguments: ["put", typed, typed])
            let file = URL(fileURLWithPath: typed, relativeTo: missingDirectory)
            // `get` makes the directory of the file as well.
            for target in [file, file.deletingLastPathComponent()] where target.path.contains("S3") {
                for (name, call) in calls where target == file || name == "create" {
                    XCTAssertThrowsError(try call(target), "\(name) \(target.path)") { error in
                        for jsonOutput in [false, true] {
                            let report = cliFailureReport(error, jsonOutput: jsonOutput, showsUsage: false).standardError
                            XCTAssertTrue(report.contains("S3"), "\(name) \(target.path): \(report)")
                            output.write(report)
                            let shown = streams.standardErrorCalls.last ?? ""
                            XCTAssertTrue(shown.contains("***") && !shown.contains("S3") && !shown.contains("CRET"), "\(name) \(target.path): \(shown)")
                        }
                    }
                }
            }
        }
    }

    func testAUserInfoThatBeginsAnotherOneDoesNotLeaveTheRestOfItsPassword() throws {
        XCTAssertEqual(
            try message(for: ["stta", "smb://user:S3@host/a", "smb://user:S3@CRET@host/b"]),
            "3 unexpected arguments: 'stta', 'smb://***@host/a', 'smb://***@host/b'"
        )
    }

    func testAnArgumentWithoutAPasswordComesBackAsItWasTyped() throws {
        let arguments = [
            "smb://user@host:445/share", "smb://host:445/share", "smb://host:/share", "smb://[fe80::1]:445/share", "smb://[fe80::1]/share",
            "smb://host/share/a:b", "icon@2x.png", "10:20", "logs//12:30.txt", "S-1-1-0:0x1F01FF",
            "/backup/10:00@nas.sql", "/backup//10:00@nas.sql", "./10:00@nas.sql", "../10:00@nas.sql"
        ]
        for argument in arguments {
            XCTAssertEqual(try message(for: ["stta", argument]), "2 unexpected arguments: 'stta', '\(argument)'")
        }
    }

    func testTheOtherArgumentsStayReadableNextToAURLWithAPassword() throws {
        XCTAssertEqual(
            try message(for: ["stta", "smb://DOMAIN/user:S3/CRET@host/a:b/c@2x.png", "DOMAIN", "a:b", "c@2x.png"]),
            "5 unexpected arguments: 'stta', 'smb://***@2x.png', 'DOMAIN', 'a:b', 'c@2x.png'"
        )
        XCTAssertEqual(
            try message(for: ["stta", "smb://user:S3CRET/@host/share", "icon@2x.png"]),
            "3 unexpected arguments: 'stta', 'smb://***@host/share', 'icon@2x.png'"
        )
        XCTAssertEqual(
            try message(for: ["stta", "smb://user:S3/a/CRET@host/share", "a:b"]),
            "3 unexpected arguments: 'stta', 'smb://***@host/share', 'a:b'"
        )
    }

    /// A script reads the paths of the files from stdout, so they stay exact there.
    func testAPathOnStandardOutputIsWrittenAsItIs() {
        let streams = RecordedStreams()
        let output = streams.writer(standardOutputSharesStandardError: false, arguments: ["smb://user:S3CRET@host/a"])

        output.writeLine("downloaded a -> smb:/user:S3CRET@host/a")

        XCTAssertEqual(streams.standardOutput, "downloaded a -> smb:/user:S3CRET@host/a\n")
    }

    /// The line after `Error: ` that `smbcli` started with `arguments` writes to stderr, before the usage of the command.
    private func message(for arguments: [String]) throws -> String {
        let written = try standardError(for: arguments, jsonOutput: false)
        XCTAssertTrue(written.hasPrefix("Error: ") && written.contains("\nUsage: "), written)
        return String(written.dropFirst("Error: ".count).prefix { $0 != "\n" })
    }

    private func jsonMessage(for arguments: [String]) throws -> String? {
        let written = try standardError(for: arguments, jsonOutput: true)
        return try (JSONSerialization.jsonObject(with: Data(written.utf8)) as? [String: Any])?["error"] as? String
    }

    private func standardError(for arguments: [String], jsonOutput: Bool) throws -> String {
        let streams = RecordedStreams()
        XCTAssertThrowsError(try SMBCLI.parseAsRoot(arguments), "\(arguments)") { error in
            streams.writer(standardOutputSharesStandardError: false, arguments: arguments)
                .write(cliFailureReport(error, jsonOutput: jsonOutput, showsUsage: true).standardError)
        }
        return streams.standardError
    }
}
