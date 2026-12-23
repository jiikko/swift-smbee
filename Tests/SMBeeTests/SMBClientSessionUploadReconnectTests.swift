@testable import SMBee
import XCTest

/// An upload keeps the connection it opened its handle on (issue 132). When a reconnect replaces that connection while
/// `nextChunk` waits, the write fails on the closed old connection. The handle's CLOSE cannot reach the new connection
/// (its FileId may name another open there), but the temporary file of an atomic upload, deleted by its unique name, is
/// deleted there so it is not left on the server.
final class SMBClientSessionUploadReconnectTests: SMBeeTestCase, SMBeeTestHelpers {
    private static let fileId: [UInt8] = Array(0..<16)
    private static let treeId: UInt32 = 0x3344

    func testReconnectDuringAnAtomicUploadDeletesItsTemporaryFileOnTheNewConnection() async throws {
        let first = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2CreateResponse(fileId: Self.fileId, messageId: 4, treeId: Self.treeId)
        ]), credential: .anonymous)
        let second = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2CreateResponse(fileId: Array(16..<32), messageId: 4, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 5, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 6, treeId: Self.treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 7, treeId: 0)
        ]), credential: .anonymous)
        let transports = SMBContinuationTransportFactory(transports: [first, second])
        let recorder = WarningRecorder()
        let session = try await SMBClient.connect(
            host: "server",
            share: "share",
            credential: .anonymous,
            makeTransport: { transports.makeTransport() },
            warningHandler: recorder.record
        )
        let outcome: Result<Void, Error> = try await awaitWithTimeout(seconds: 10, "atomic upload across a reconnect") {
            do {
                try await session.upload(path: "a", atomicReplace: true, totalBytes: 2, nextChunk: { _ in
                    try await session.reconnectForTesting(onRequest: {})
                    return [1, 2]
                })
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        if case .success = outcome {
            XCTFail("an upload whose connection was replaced must not report success")
        }
        XCTAssertEqual(transports.makeCount, 2)
        let afterTreeConnect = try unframed(second.outbound).map { try SMB2Header.decode($0) }.filter { $0.messageId >= 4 }
        XCTAssertEqual(afterTreeConnect.map(\.command), [SMB2Commands.create, SMB2Commands.close], "the temporary file was not deleted")
        let create = try XCTUnwrap(try unframed(second.outbound).first { try SMB2Header.decode($0).command == SMB2Commands.create })
        XCTAssertTrue(Self.contains(create, Array(".smbee-".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })), "the delete did not name the temporary file")
        XCTAssertFalse(recorder.warnings.map(\.reason).contains("upload_cleanup_incomplete"), "the deleted file is reported as left behind")
        await session.close()
    }

    private static func contains(_ packet: [UInt8], _ needle: [UInt8]) -> Bool {
        guard needle.count <= packet.count else { return false }
        return (0...(packet.count - needle.count)).contains { Array(packet[$0..<($0 + needle.count)]) == needle }
    }
}
