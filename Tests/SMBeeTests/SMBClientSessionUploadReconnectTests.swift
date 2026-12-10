import Foundation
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
        let session = try await SMBClient.connect(
            host: "server", share: "share", credential: .anonymous, makeTransport: { transports.makeTransport() }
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
        await session.close()
    }
}
