import XCTest
@testable import SMBee

/// The one-shot `SMBClient` call and the `SMBClientSession` method of one operation send the same requests after
/// TREE_CONNECT and close the handle they opened, also when the server refuses the operation (issue 125).
final class SMBEntryLayerParityTests: SMBeeTestCase, SMBeeTestHelpers {
    private struct Operation {
        let name: String
        /// The command the server refuses. CREATE's handle must still be closed.
        let refused: UInt16
        let oneShot: @Sendable (@escaping @Sendable () -> SMBTransport) async throws -> Void
        let session: @Sendable (SMBClientSession) async throws -> Void
    }

    private static let credential = SMBCredential(username: "user", password: "pass")
    private static let fileId = Array(UInt8(0x40)..<UInt8(0x50))
    private static let treeId: UInt32 = 0x3344

    private static let operations: [Operation] = [
        Operation(
            name: "readlink", refused: SMB2Commands.ioctl,
            oneShot: { _ = try await SMBClient.readlink(host: "server", share: "share", path: "link", credential: credential, makeTransport: $0) },
            session: { _ = try await $0.readlink(path: "link") }
        ),
        Operation(
            name: "securityInfo", refused: SMB2Commands.queryInfo,
            oneShot: { _ = try await SMBClient.securityInfo(host: "server", share: "share", path: "file", credential: credential, makeTransport: $0) },
            session: { _ = try await $0.securityInfo(path: "file") }
        ),
        Operation(
            name: "setSecurityInfo", refused: SMB2Commands.setInfo,
            oneShot: {
                try await SMBClient.setSecurityInfo(
                    host: "server", share: "share", path: "file", ownerSID: "S-1-5-32-544", groupSID: nil, dacl: nil,
                    credential: credential, makeTransport: $0
                )
            },
            session: { try await $0.setSecurityInfo(path: "file", ownerSID: "S-1-5-32-544", groupSID: nil, dacl: nil) }
        ),
        Operation(
            name: "volumeInfo", refused: SMB2Commands.queryInfo,
            oneShot: { _ = try await SMBClient.volumeInfo(host: "server", share: "share", credential: credential, makeTransport: $0) },
            session: { _ = try await $0.volumeInfo() }
        ),
        Operation(
            name: "updateMetadata", refused: SMB2Commands.setInfo,
            oneShot: {
                try await SMBClient.updateMetadata(
                    host: "server", share: "share", path: "file", update: SMBFileMetadataUpdate(attributes: 0x80),
                    credential: credential, makeTransport: $0
                )
            },
            session: { try await $0.updateMetadata(path: "file", update: SMBFileMetadataUpdate(attributes: 0x80)) }
        ),
        Operation(
            name: "makeDirectory", refused: SMB2Commands.close,
            oneShot: { try await SMBClient.makeDirectory(host: "server", share: "share", path: "dir", credential: credential, makeTransport: $0) },
            session: { try await $0.makeDirectory(path: "dir") }
        ),
        Operation(
            name: "list", refused: SMB2Commands.queryDirectory,
            oneShot: { _ = try await SMBClient.list(host: "server", share: "share", path: "dir", credential: credential, makeTransport: $0) },
            session: { _ = try await $0.list(path: "dir") }
        ),
        Operation(
            name: "withDirectoryStream", refused: SMB2Commands.queryDirectory,
            oneShot: {
                try await SMBClient.withDirectoryStream(
                    host: "server", share: "share", path: "dir", credential: credential, makeTransport: $0
                ) { _ in }
            },
            session: { try await $0.withDirectoryStream(path: "dir") { _ in } }
        ),
        Operation(
            name: "withChangeNotifications", refused: SMB2Commands.changeNotify,
            oneShot: {
                try await SMBClient.withChangeNotifications(
                    host: "server", share: "share", path: "dir", credential: credential, makeTransport: $0
                ) { _ in }
            },
            session: { try await $0.withChangeNotifications(path: "dir") { _ in } }
        )
    ]

    /// The operations `SMBClientTreeSession` (a tree from `withTree`) also offers, with the server refusing the same command.
    private static let treeOperations: [(name: String, refused: UInt16, tree: @Sendable (SMBClientTreeSession) async throws -> Void)] = [
        ("readlink", SMB2Commands.ioctl, { _ = try await $0.readlink(path: "link") }),
        ("list", SMB2Commands.queryDirectory, { _ = try await $0.list(path: "dir") }),
        ("withDirectoryStream", SMB2Commands.queryDirectory, { try await $0.withDirectoryStream(path: "dir") { _ in } })
    ]

    func testOneShotAndSessionSendTheSameRequestsAndCloseTheHandleWhenTheServerRefuses() async throws {
        for operation in Self.operations {
            let oneShotTransport = try makeTransport(refusing: operation.refused)
            await assertRefused(operation.name) { try await operation.oneShot { oneShotTransport } }

            let sessionTransport = try makeTransport(refusing: operation.refused)
            let session = try await SMBClient.connect(
                host: "server", share: "share", credential: Self.credential, makeTransport: { sessionTransport }
            )
            await assertRefused(operation.name) { try await operation.session(session) }

            let oneShotRequests = try operationRequests(oneShotTransport)
            let sessionRequests = try operationRequests(sessionTransport)
            await session.close()
            XCTAssertEqual(oneShotRequests.map(\.command), sessionRequests.map(\.command), operation.name)
            // The bodies after the 64-byte header: the CREATE's path, access and options, and the operation's own fields.
            XCTAssertEqual(oneShotRequests.map(\.body), sessionRequests.map(\.body), "\(operation.name): request bodies")
            XCTAssertEqual(sessionRequests.first?.command, SMB2Commands.create, operation.name)
            XCTAssertEqual(sessionRequests.last?.command, SMB2Commands.close, operation.name)
            XCTAssertEqual(sessionRequests.last?.fileId, Self.fileId, "\(operation.name): CLOSE closes the opened handle")
            XCTAssertEqual(oneShotRequests.last?.fileId, Self.fileId, "\(operation.name): CLOSE closes the opened handle")
        }
    }

    /// `SMBClientTreeSession` (a tree from `withTree`) is the third entry of the operations in `treeOperations`. It sends
    /// what the one-shot call sends on its own tree and closes the handle when the server refuses the operation.
    func testTreeSessionSendsTheOneShotRequests() async throws {
        for operation in Self.treeOperations {
            let oneShot = try XCTUnwrap(Self.operations.first { $0.name == operation.name }, operation.name)
            let oneShotTransport = try makeTransport(refusing: operation.refused)
            await assertRefused(operation.name) { try await oneShot.oneShot { oneShotTransport } }
            let childTreeId: UInt32 = 0x5566
            let treeTransport = try makeTransport(refusing: operation.refused, childTreeId: childTreeId)
            let session = try await SMBClient.connect(
                host: "server", share: "share", credential: Self.credential, makeTransport: { treeTransport }
            )
            await assertRefused(operation.name) {
                try await session.withTree(share: "other") { tree in try await operation.tree(tree) }
            }
            await session.close()

            let oneShotRequests = try operationRequests(oneShotTransport)
            let treeRequests = try operationRequests(treeTransport)
            XCTAssertEqual(treeRequests.map(\.command), [SMB2Commands.create, operation.refused, SMB2Commands.close], operation.name)
            XCTAssertEqual(oneShotRequests.map(\.command), treeRequests.map(\.command), operation.name)
            XCTAssertEqual(oneShotRequests.map(\.body), treeRequests.map(\.body), "\(operation.name): request bodies")
            XCTAssertEqual(treeRequests.last?.fileId, Self.fileId, "\(operation.name): CLOSE closes the opened handle")
            XCTAssertEqual(
                treeRequests.map(\.treeId), Array(repeating: childTreeId, count: treeRequests.count),
                "\(operation.name): on the tree from withTree"
            )
        }
    }

    /// The one-shot and the session `read` and `withReadStream` send the same CREATE and READ for the same range and close
    /// the handle when the server refuses the READ.
    func testEveryReadEntrySendsTheSameRequestsWhenTheServerRefusesTheRead() async throws {
        let range = SMBReadRange(offset: 0x100, length: 0x200)
        let entries = readEntries(range: range)
        var reference: [(command: UInt16, fileId: [UInt8]?, treeId: UInt32, body: [UInt8])]?
        for entry in entries {
            let transport = try makeTransport(refusing: SMB2Commands.read, size: 0x1000)
            await assertRefused(entry.name) { try await entry.run { transport } }
            let requests = try operationRequests(transport)
            XCTAssertEqual(requests.map(\.command), [SMB2Commands.create, SMB2Commands.read, SMB2Commands.close], entry.name)
            XCTAssertEqual(requests.last?.fileId, Self.fileId, "\(entry.name): CLOSE closes the opened handle")
            if let reference {
                XCTAssertEqual(requests.map(\.body), reference.map(\.body), "\(entry.name): request bodies")
            } else {
                reference = requests
            }
        }
    }

    private func readEntries(range: SMBReadRange) -> [(name: String, run: @Sendable (@escaping @Sendable () -> SMBTransport) async throws -> Void)] {
        [
            ("one-shot read", { transport in
                _ = try await SMBClient.read(
                    host: "server", share: "share", path: "file", range: range, credential: Self.credential, makeTransport: transport
                )
            }),
            ("one-shot withReadStream", { transport in
                try await SMBClient.withReadStream(
                    host: "server", share: "share", path: "file", range: range, credential: Self.credential, makeTransport: transport
                ) { _ in }
            }),
            ("session read", { transport in
                let session = try await SMBClient.connect(host: "server", share: "share", credential: Self.credential, makeTransport: transport)
                do { _ = try await session.read(path: "file", range: range) } catch { await session.close(); throw error }
                await session.close()
            }),
            ("session withReadStream", { transport in
                let session = try await SMBClient.connect(host: "server", share: "share", credential: Self.credential, makeTransport: transport)
                do { try await session.withReadStream(path: "file", range: range) { _ in } } catch { await session.close(); throw error }
                await session.close()
            })
        ]
    }

    /// A range that starts past the end of the file is refused the same way by the one-shot and the session `read` and
    /// `withReadStream`: no READ is sent and the opened handle is closed. The CREATE response says the file is empty.
    func testEveryReadEntryRefusesARangePastTheEndOfTheFile() async throws {
        let range = SMBReadRange(offset: 1, length: 1)
        let entries = readEntries(range: range)
        for entry in entries {
            let transport = try makeTransport(refusing: SMB2Commands.close)
            do {
                try await entry.run { transport }
                XCTFail("\(entry.name) read past the end of the file")
            } catch SMBCodecError.invalidValue(let reason) {
                XCTAssertEqual(reason, "read range starts past end of file (offset 1, file size 0)", entry.name)
            } catch {
                XCTFail("\(entry.name): \(error)")
            }
            let requests = try operationRequests(transport)
            XCTAssertEqual(requests.map(\.command), [SMB2Commands.create, SMB2Commands.close], entry.name)
            XCTAssertEqual(requests.last?.fileId, Self.fileId, "\(entry.name): CLOSE closes the opened handle")
        }
    }

    func testBothEntriesRefuseAnEmptyDACLWithoutForceBeforeOpeningTheFile() async throws {
        let oneShotTransport = try makeTransport(refusing: SMB2Commands.setInfo)
        do {
            try await SMBClient.setSecurityInfo(
                host: "server", share: "share", path: "file", dacl: [], credential: Self.credential, makeTransport: { oneShotTransport }
            )
            XCTFail("one-shot wrote an empty DACL")
        } catch SMBCodecError.invalidValue(let reason) {
            XCTAssertEqual(reason, "refusing to write empty DACL without force")
        }
        let sessionTransport = try makeTransport(refusing: SMB2Commands.setInfo)
        let session = try await SMBClient.connect(
            host: "server", share: "share", credential: Self.credential, makeTransport: { sessionTransport }
        )
        do {
            try await session.setSecurityInfo(path: "file", dacl: [])
            XCTFail("session wrote an empty DACL")
        } catch SMBCodecError.invalidValue(let reason) {
            XCTAssertEqual(reason, "refusing to write empty DACL without force")
        }
        XCTAssertEqual(try operationRequests(oneShotTransport).count, 0)
        XCTAssertEqual(try operationRequests(sessionTransport).count, 0)
    }

    private func assertRefused(_ name: String, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("\(name) succeeded although the server refused it")
        } catch SMBError.accessDenied {
        } catch {
            XCTFail("\(name): \(error)")
        }
    }

    /// CREATE answers with the handle, the refused command answers STATUS_ACCESS_DENIED, everything else succeeds.
    /// With `childTreeId`, a second TREE_CONNECT (`withTree`) comes first and the operation runs on that tree.
    private func makeTransport(refusing refused: UInt16, childTreeId: UInt32? = nil, size: UInt64 = 0) throws -> SMBValidateNegotiateScriptTransport {
        var responses = try authenticatedTreeResponses(treeId: Self.treeId)
        var messageId: UInt64 = 4
        if let childTreeId {
            responses.append(try SMBTestWire.smb2TreeConnectResponse(
                treeId: childTreeId, shareType: 1, shareFlags: 0, capabilities: 0, maximalAccess: 0x001f_01ff, messageId: messageId
            ))
            messageId += 1
        }
        let treeId = childTreeId ?? Self.treeId
        responses.append(
            refused == SMB2Commands.create
                ? try smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.create, messageId: messageId, treeId: treeId)
                : try smb2CreateResponse(fileId: Self.fileId, messageId: messageId, treeId: treeId, size: size)
        )
        messageId += 1
        if refused != SMB2Commands.close {
            responses.append(try smb2StatusResponse(status: SMB2Status.accessDenied, command: refused, messageId: messageId, treeId: treeId))
            messageId += 1
        }
        responses.append(try smb2StatusResponse(
            status: refused == SMB2Commands.close ? SMB2Status.accessDenied : SMB2Status.success,
            command: SMB2Commands.close, messageId: messageId, treeId: treeId
        ))
        // The child tree's TREE_DISCONNECT (when `withTree` ends) comes before the session's own.
        for disconnected in [childTreeId, Self.treeId].compactMap({ $0 }) {
            messageId += 1
            responses.append(try smb2StatusResponse(
                status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: messageId, treeId: disconnected
            ))
        }
        responses.append(try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: messageId + 1, treeId: 0))
        return SMBValidateNegotiateScriptTransport(inbound: try framed(responses))
    }

    /// The requests from the first CREATE up to TREE_DISCONNECT (the operation, without connect and teardown).
    private func operationRequests(
        _ transport: SMBValidateNegotiateScriptTransport
    ) throws -> [(command: UInt16, fileId: [UInt8]?, treeId: UInt32, body: [UInt8])] {
        let frames = try unframed(transport.outbound)
        let headers = try frames.map { try SMB2Header.decode($0) }
        guard let start = headers.firstIndex(where: { $0.command == SMB2Commands.create }) else { return [] }
        let end = headers[start...].firstIndex(where: { $0.command == SMB2Commands.treeDisconnect || $0.command == SMB2Commands.logoff })
            ?? headers.endIndex
        return (start..<end).map { index in
            let command = headers[index].command
            // CLOSE (MS-SMB2 2.2.15): StructureSize 2, Flags 2, Reserved 4, then the 16-byte FileId.
            let fileId = command == SMB2Commands.close ? Array(frames[index][(64 + 8)..<(64 + 24)]) : nil
            return (command, fileId, headers[index].treeId, Array(frames[index][64...]))
        }
    }
}
