import ArgumentParser
import SMBee
@testable import smbcli
import XCTest

final class SMBCLIURLValidationTests: SMBeeTestCase {
    private static let goodShareURL = "smb://u@h/s/p"
    private static let goodServerURL = "smb://u@h"
    /// A port that is not a number, with a password the output must not show.
    private static let badURL = "smb://u:SECRET-221@h:notaport/s/p"

    /// Every subcommand, with each command line that puts `badURL` in one of its URL positions.
    private static let cases: [String: [[String]]] = [
        "probe": [[badURL]],
        "shares": [[badURL]],
        "ls": [[badURL]],
        "ping": [[badURL]],
        "watch": [[badURL]],
        "dfs": [[badURL]],
        "stat": [[badURL]],
        "readlink": [[badURL]],
        "df": [[badURL]],
        "sparse": [[badURL]],
        "lock": [[badURL, "--offset", "0", "--length", "1"]],
        "acl": [[badURL]],
        "setacl": [[badURL]],
        "cat": [[badURL]],
        "mkdir": [[badURL]],
        "rm": [[badURL]],
        "mv": [[badURL, goodShareURL], [goodShareURL, badURL]],
        "cp": [[badURL, goodShareURL], [goodShareURL, badURL]],
        "get": [[badURL, "/tmp/x"], [badURL, "/tmp/x", "--recursive"]],
        "put": [["/tmp/x", badURL], ["/tmp/x", badURL, "--recursive"]],
        "mget": [[badURL, "*.log", "/tmp/x"]],
        "mput": [["/tmp/x", "*.log", badURL]]
    ]

    func testEverySubcommandIsCovered() {
        let names = Set(SMBCLI.configuration.subcommands.map { $0._commandName })
        XCTAssertEqual(names, Set(Self.cases.keys))
    }

    func testAMalformedURLIsAnArgumentMistakeWithTheUsageOfTheCommand() {
        for (name, commandLines) in Self.cases {
            for arguments in commandLines {
                let label = ([name] + arguments).joined(separator: " ")
                XCTAssertThrowsError(try SMBCLI.parseAsRoot([name] + arguments), label) { error in
                    let report = cliFailureReport(error, jsonOutput: false, showsUsage: true)
                    XCTAssertEqual(report.code, SMBCLIExitCode.usage, label)
                    XCTAssertTrue(report.standardError.hasPrefix("Error: invalid SMB URL: "), "\(label): \(report.standardError)")
                    XCTAssertTrue(report.standardError.contains("Usage: smbcli \(name)"), "\(label): \(report.standardError)")
                    XCTAssertFalse(report.standardError.contains("SECRET-221"), label)
                    XCTAssertFalse(cliFailureReport(error, jsonOutput: true, showsUsage: true).standardError.contains("SECRET-221"), label)
                }
            }
        }
    }

    func testWellFormedURLsStillParse() throws {
        XCTAssertNoThrow(try SMBCLI.parseAsRoot(["probe", Self.goodServerURL]))
        XCTAssertNoThrow(try SMBCLI.parseAsRoot(["shares", Self.goodServerURL]))
        XCTAssertNoThrow(try SMBCLI.parseAsRoot(["mv", Self.goodShareURL, "smb://u@h/s/q"]))
        XCTAssertNoThrow(try SMBCLI.parseAsRoot(["get", Self.goodShareURL, "/tmp/x"]))
    }

    func testAServerURLWithAShareIsRefusedWhereOnlyAServerIsTaken() {
        XCTAssertThrowsError(try SMBCLI.parseAsRoot(["shares", Self.goodShareURL])) { error in
            XCTAssertEqual(cliErrorMessage(error), "invalid SMB URL: SMB server URL must not include a share/path")
        }
    }
}
