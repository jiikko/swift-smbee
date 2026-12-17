import XCTest
@testable import SMBee

/// An error a caller's callback throws is the caller's, also when its type is a connection loss: every entry that takes a
/// callback returns it as it is, without reporting a lost connection or connecting again (issues 262, 265).
final class SMBUserCallbackErrorTests: SMBeeTestCase, SMBeeTestHelpers {
    private struct Entry {
        let name: String
        /// The command whose response hands the callback its first value.
        let delivering: UInt16
        let run: @Sendable (@escaping @Sendable () -> SMBTransport, SMBTransportError) async throws -> Void
    }

    private static let credential = SMBCredential(username: "user", password: "pass")
    private static let fileId = Array(UInt8(0x40)..<UInt8(0x50))
    private static let treeId: UInt32 = 0x3344

    private static let entries: [Entry] = [
        Entry(name: "one-shot withDirectoryStream", delivering: SMB2Commands.queryDirectory) { transport, thrown in
            try await SMBClient.withDirectoryStream(
                host: "server", share: "share", path: "dir", credential: credential, makeTransport: transport
            ) { _ in throw thrown }
        },
        Entry(name: "one-shot withChangeNotifications", delivering: SMB2Commands.changeNotify) { transport, thrown in
            try await SMBClient.withChangeNotifications(
                host: "server", share: "share", path: "dir", credential: credential, makeTransport: transport
            ) { _ in throw thrown }
        },
        Entry(name: "one-shot withReadStream", delivering: SMB2Commands.read) { transport, thrown in
            try await SMBClient.withReadStream(
                host: "server", share: "share", path: "file", credential: credential, makeTransport: transport
            ) { _ in throw thrown }
        },
        Entry(name: "session withDirectoryStream", delivering: SMB2Commands.queryDirectory) { transport, thrown in
            try await onSession(transport) { session in
                try await session.withDirectoryStream(path: "dir") { _ in throw thrown }
            }
        },
        Entry(name: "session withChangeNotifications", delivering: SMB2Commands.changeNotify) { transport, thrown in
            try await onSession(transport) { session in
                try await session.withChangeNotifications(path: "dir", autoReconnect: true) { _ in throw thrown }
            }
        },
        Entry(name: "session withReadStream", delivering: SMB2Commands.read) { transport, thrown in
            try await onSession(transport) { session in
                try await session.withReadStream(path: "file") { _ in throw thrown }
            }
        },
        Entry(name: "session withPrefixReadStream", delivering: SMB2Commands.read) { transport, thrown in
            try await onSession(transport) { session in
                try await session.withPrefixReadStream(path: "file", maxLength: 16) { _ in throw thrown }
            }
        }
    ]

    func testEveryCallbackEntryReturnsAConnectionLossTheCallbackThrewAsItIs() async throws {
        for entry in Self.entries {
            for thrown in [SMBTransportError.timedOut, .connectionClosed] {
                let name = "\(entry.name) (\(thrown))"
                let transports = LockedCounter()
                let script = try makeTransport(delivering: entry.delivering)
                let recorder = WarningRecorder()
                var caught: Error?
                do {
                    try await SMBClient.withWarningHandler(recorder.record) {
                        try await entry.run({
                            transports.increment()
                            return script
                        }, thrown)
                    }
                } catch {
                    caught = error
                }
                XCTAssertEqual(caught as? SMBTransportError, thrown, "\(name): got \(String(describing: caught))")
                XCTAssertEqual(transports.value, 1, "\(name): connected again")
                XCTAssertEqual(recorder.warnings.map(\.reason), [], name)
                XCTAssertTrue(
                    try unframed(script.outbound).contains { try SMB2Header.decode($0).command == entry.delivering },
                    "\(name): the callback was not reached"
                )
            }
        }
    }

    private static func onSession(
        _ transport: @escaping @Sendable () -> SMBTransport,
        _ body: (SMBClientSession) async throws -> Void
    ) async throws {
        let session = try await SMBClient.connect(host: "server", share: "share", credential: credential, makeTransport: transport)
        do {
            try await body(session)
        } catch {
            await session.close()
            throw error
        }
        await session.close()
    }

    /// CREATE opens a five-byte file, `delivering` answers with one value for the callback, and CLOSE, TREE_DISCONNECT
    /// and LOGOFF succeed.
    private func makeTransport(delivering: UInt16) throws -> SMBValidateNegotiateScriptTransport {
        var responses = try authenticatedTreeResponses(treeId: Self.treeId)
        responses.append(try smb2CreateResponse(fileId: Self.fileId, messageId: 4, treeId: Self.treeId, size: 5))
        switch delivering {
        case SMB2Commands.queryDirectory:
            responses.append(try smb2QueryDirectoryResponse(
                entries: [SMBTestWire.makeDirectoryEntry(name: "a.txt", isDirectory: false, fileSize: 1, nextOffset: 0)],
                messageId: 5, treeId: Self.treeId
            ))
        case SMB2Commands.changeNotify:
            responses.append(try smb2ChangeNotifyResponse(
                entries: [makeFileNotifyEntry(action: 1, name: "a.txt", nextOffset: 0)], messageId: 5, treeId: Self.treeId
            ))
        default:
            responses.append(try smb2ReadResponse(Array("hello".utf8), messageId: 5, treeId: Self.treeId))
        }
        responses.append(try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: Self.treeId))
        responses.append(try smb2StatusResponse(
            status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: Self.treeId
        ))
        responses.append(try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0))
        return SMBValidateNegotiateScriptTransport(inbound: try framed(responses))
    }
}
