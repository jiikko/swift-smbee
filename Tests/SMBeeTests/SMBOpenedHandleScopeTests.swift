import XCTest
@testable import SMBee

/// issue 170: every CREATE in the client goes through `withOpenedHandle`, which owns the CLOSE.
final class SMBOpenedHandleScopeTests: SMBeeTestCase, SMBeeTestHelpers {
    private let fileId = SMBTestWire.hexBytes("00112233445566778899aabbccddeeff")
    private let treeId: UInt32 = 0x3344

    private struct BodyFailure: Error {}

    func testHandleIsClosedWhenTheBodyThrows() async throws {
        let (session, transport) = try makeSession(closeStatus: SMB2Status.success)

        do {
            try await withOpenedHandle(on: session, treeId: treeId, request: .sparse(path: "a")) { _ in throw BodyFailure() }
            XCTFail("the body's error must be thrown")
        } catch is BodyFailure {
        }

        try assertClosedOnce(transport)
    }

    func testHandleIsClosedAfterTheBodyReturnsAndTheValueIsReturned() async throws {
        let (session, transport) = try makeSession(closeStatus: SMB2Status.success)

        let seen = try await withOpenedHandle(on: session, treeId: treeId, request: .sparse(path: "a")) { opened in opened.fileId }

        XCTAssertEqual(seen, fileId)
        try assertClosedOnce(transport)
    }

    func testReportingFailureThrowsACloseThatFailsAfterTheBody() async throws {
        let (session, transport) = try makeSession(closeStatus: SMB2Status.accessDenied)

        do {
            try await withOpenedHandle(on: session, treeId: treeId, request: .sparse(path: "a"), closing: .reportingFailure) { _ in }
            XCTFail("a failed CLOSE must be thrown")
        } catch SMBError.accessDenied {
        }

        try assertClosedOnce(transport)
    }

    func testBestEffortClosingReturnsTheValueWhenTheCloseFails() async throws {
        let (session, transport) = try makeSession(closeStatus: SMB2Status.accessDenied)

        let value = try await withOpenedHandle(on: session, treeId: treeId, request: .sparse(path: "a")) { _ in 7 }

        XCTAssertEqual(value, 7)
        try assertClosedOnce(transport)
    }

    private func makeSession(closeStatus: UInt32) throws -> (SMBSession, InMemoryTransport) {
        var close = try SMB2Header(status: closeStatus, command: SMB2Commands.close, messageId: 1, treeId: treeId).encode()
        if closeStatus != SMB2Status.success {
            // The error response body a failed CLOSE carries.
            close.append(contentsOf: [9, 0, 0, 0, 0, 0, 0, 0, 0])
        }
        let transport = InMemoryTransport(inbound: try framed([
            try smb2CreateResponse(fileId: fileId, messageId: 0, treeId: treeId),
            close
        ]))
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )
        return (session, transport)
    }

    private func assertClosedOnce(_ transport: InMemoryTransport, file: StaticString = #filePath, line: UInt = #line) throws {
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.map { try? SMB2Header.decode($0).command }, [SMB2Commands.create, SMB2Commands.close], file: file, line: line)
        guard requests.count == 2 else { return }
        XCTAssertEqual(Array(requests[1][72..<88]), fileId, file: file, line: line)
    }
}
