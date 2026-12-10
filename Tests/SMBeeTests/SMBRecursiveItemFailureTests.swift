import Foundation
import XCTest
@testable import SMBee

/// Under `continueOnError`, what one item of a recursive operation records and what ends the whole operation (issue 190).
final class SMBRecursiveItemFailureTests: SMBeeTestCase, SMBeeTestHelpers {
    func testAnItemFailureThatLeavesTheConnectionUsableIsRecorded() throws {
        let recorded: [Error] = [
            SMBError.accessDenied(status: SMB2Status.accessDenied, operation: "CREATE"),
            SMBError.notFound(status: SMB2Status.objectNameNotFound, operation: "CREATE"),
            SMBError.sharingViolation(status: SMB2Status.sharingViolation, operation: "CREATE"),
            SMBCodecError.invalidValue("reply")
        ]
        for error in recorded {
            let collector = SMBRecursiveFailureCollector()
            XCTAssertNoThrow(try collector.recordItemFailure(error, path: "a", continueOnError: true), "\(error)")
            XCTAssertEqual(collector.failures.map(\.path), ["a"], "\(error)")
        }
    }

    func testCancellationAndAFailureOfTheConnectionOrShareEndTheOperation() {
        let ending: [Error] = [
            CancellationError(),
            SMBTransportError.connectionClosed,
            SMBTransportError.timedOut,
            SMBTransportError.invalidAddress,
            SMBError.connectionLost(operation: "READ"),
            SMBError.networkNameDeleted(status: SMB2Status.networkNameDeleted, operation: "READ")
        ]
        for error in ending {
            let collector = SMBRecursiveFailureCollector()
            XCTAssertThrowsError(try collector.recordItemFailure(error, path: "a", continueOnError: true), "\(error)")
            XCTAssertEqual(collector.failures.count, 0, "\(error)")
        }
    }

    func testThePerItemTimeoutIsRecordedAndOtherwiseThrownAsTimedOut() {
        let collector = SMBRecursiveFailureCollector()
        XCTAssertNoThrow(try collector.recordItemFailure(SMBRecursiveItemTimedOut(), path: "a", continueOnError: true))
        XCTAssertEqual(collector.failures, [SMBRecursiveFailure(path: "a", error: SMBTransportError.timedOut)])

        XCTAssertThrowsError(try collector.recordItemFailure(SMBRecursiveItemTimedOut(), path: "b", continueOnError: false)) { error in
            XCTAssertEqual(error as? SMBTransportError, .timedOut)
        }
    }

    func testTheItemDeadlineRunningOutIsAPerItemTimeout() async {
        do {
            let firesAtOnce: @Sendable (Duration) async throws -> Void = { _ in }
            _ = try await SMBOperationDeadline.$sleeperForTesting.withValue(firesAtOnce) {
                try await SMBOperationDeadline.runRecursiveItem(timeout: .seconds(5)) {
                    try await Task.sleep(for: .seconds(60))
                    return 0
                }
            }
            XCTFail("expected the item's deadline to run out")
        } catch {
            XCTAssertTrue(error is SMBRecursiveItemTimedOut, "\(error)")
        }
    }

    func testARequestTimeoutBeforeTheItemDeadlineStaysTimedOut() async {
        do {
            let neverFires: @Sendable (Duration) async throws -> Void = { _ in try await Task.sleep(for: .seconds(60)) }
            _ = try await SMBOperationDeadline.$sleeperForTesting.withValue(neverFires) {
                try await SMBOperationDeadline.runRecursiveItem(timeout: .seconds(30)) { () async throws -> Int in
                    throw SMBTransportError.timedOut
                }
            }
            XCTFail("expected the request timeout")
        } catch {
            XCTAssertEqual(error as? SMBTransportError, .timedOut)
        }
    }

    /// The connection for the last file is lost: before issue 190 the loss was recorded and the download ended with
    /// `recursiveOperationIncomplete`.
    func testDownloadDirectoryStopsWhenAFileLosesTheConnection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let listTransport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: hexBytes("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"), messageId: 4, treeId: 0x3344),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "ok.txt", isDirectory: false, fileSize: 2, nextOffset: 0)
            ], messageId: 5, treeId: 0x3344),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "lost.txt", isDirectory: false, fileSize: 3, nextOffset: 0)
            ], messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 9, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 10, treeId: 0)
        ]))
        let okTransport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: hexBytes("00112233445566778899aabbccddeeff"), messageId: 4, treeId: 0x3344, size: 2),
            smb2ReadResponse(Array("ok".utf8), messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]))
        let factory = TransportFactorySequence([listTransport, okTransport]) {
            SMBValidateNegotiateScriptTransport(inbound: [])
        }

        do {
            try await SMBClient.downloadDirectory(
                host: "server",
                share: "share",
                path: "remote",
                localDirectory: root.appendingPathComponent("downloaded"),
                continueOnError: true,
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: factory.make
            )
            XCTFail("expected the connection loss")
        } catch SMBError.recursiveOperationIncomplete(let failures) {
            XCTFail("the loss was recorded as an item failure: \(failures)")
        } catch {
            XCTAssertTrue(SMBRecursiveFailureCollector.endsTheOperation(error), "\(error)")
        }
    }
}
