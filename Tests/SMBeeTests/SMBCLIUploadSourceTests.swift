import ArgumentParser
import Foundation
@testable import SMBee
@testable import smbcli
import XCTest

/// `smbcli put` and `mput` of a local file that cannot be sent (issue 0351).
final class SMBCLIUploadSourceTests: SMBCLIScriptedTransferTestCase {
    func testPutOfASourceItCannotSendEndsBeforeItConnects() async throws {
        try requireURLCredential()
        let local = try makeScratchDirectory()
        let danglingLink = local.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: danglingLink.path, withDestinationPath: "nowhere")
        let pipe = Pipe()
        defer { try? pipe.fileHandleForReading.close() }
        try pipe.fileHandleForWriting.write(contentsOf: Data("from a pipe".utf8))
        let namedPipe = try SMBWatchedNamedPipe(in: local)
        var sources = [
            local.path, local.path + "/missing", danglingLink.path, "/dev/fd/\(pipe.fileHandleForReading.fileDescriptor)", namedPipe.path
        ]
        if geteuid() != 0 { sources.append(try makeUnreadableFile(at: local.appendingPathComponent("locked.txt")).path) }

        for source in sources {
            for flags in [
                [], ["--create-dirs"], ["--create-dirs", "--atomic-replace"], ["--skip-existing"], ["--no-overwrite"], ["--resume"]
            ] {
                try await withNoConnection {
                    do {
                        try await Put.parse([source, "\(self.share)/dir/a.txt"] + flags).run()
                        XCTFail("\(flags): \(source) was uploaded")
                    } catch {
                        XCTAssertFalse(error is SMBError, "\(flags): \(error)")
                        XCTAssertEqual(error is ValidationError, source == local.path, "only -r is missing for a directory: \(error)")
                    }
                }
            }
        }
        XCTAssertFalse(namedPipe.hadWaitingReader(), "opening a named pipe waits until someone writes to it")
    }

    /// `put -r` refuses a symbolic link, so it cannot be the advice for one.
    func testPutOfALinkToADirectoryAsksForTheDirectoryItself() throws {
        let directory = try makeScratchDirectory()
        let link = try makeScratchDirectory().appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)

        for (source, advice) in [(directory, "Use --recursive to upload it"), (link, "Use --recursive with the directory itself to upload it")] {
            XCTAssertThrowsError(try requireLocalSourceFile(source)) { error in
                XCTAssertTrue(error is ValidationError && "\(error)".hasSuffix(advice), "\(error)")
            }
        }
    }

    func testPutOfTheNullDeviceLeavesAnEmptyFile() async throws {
        try requireURLCredential()
        let transport = try scriptedTransport([SMB2Commands.create, SMB2Commands.flush, SMB2Commands.close])

        try await run({ try await Put.parse(["/dev/null", "\(self.share)/a.txt"] + $0).run() }, [], on: transport)

        XCTAssertEqual(try commands(transport), [SMB2Commands.create, SMB2Commands.flush, SMB2Commands.close])
    }

    func testMputMakesNoParentForAFileItCannotSend() async throws {
        try requireURLCredential()
        // Linux has a regular file that says it holds 0 bytes but is not empty; root can read the other source.
        var sources = [(directory: "/proc/sys/kernel/random", name: "uuid")]
            .filter { FileManager.default.fileExists(atPath: $0.directory) }
        if geteuid() != 0 {
            let local = try makeScratchDirectory()
            sources.append((local.path, try makeUnreadableFile(at: local.appendingPathComponent("a.txt")).lastPathComponent))
        }
        guard !sources.isEmpty else { throw XCTSkip("root can read a mode 000 file") }

        for source in sources {
            for flags in [[], ["--recursive"], ["--skip-existing"], ["--atomic-replace"]] {
                let transport = try scriptedTransport([SMB2Commands.create, SMB2Commands.close])

                do {
                    try await run(
                        { try await MPut.parse([source.directory, source.name, "\(self.share)/up"] + $0).run() }, flags, on: transport
                    )
                    XCTFail("\(flags): \(source.name) was uploaded")
                } catch let failure as SMBCLIFileFailure {
                    XCTAssertEqual(failure.path, "up\\\(source.name)", "\(flags)")
                }

                XCTAssertEqual(try commands(transport), [], "\(flags): up was made for a file that is not sent")
            }
        }
    }

    private func makeUnreadableFile(at url: URL) throws -> URL {
        try Data("hello".utf8).write(to: url)
        XCTAssertEqual(chmod(url.path, 0), 0)
        return url
    }
}
