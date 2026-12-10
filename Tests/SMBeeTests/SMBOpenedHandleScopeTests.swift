import XCTest
@testable import SMBee

/// issue 170: `withOpenedHandle` owns the CLOSE of the handle it opens.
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

    func testHandleIsClosedWhenTheTaskIsCancelledAndTheBodyThrows() async throws {
        let (session, transport) = try makeSession(closeStatus: SMB2Status.success)
        let treeId = treeId

        let task = Task {
            try await withOpenedHandle(on: session, treeId: treeId, request: .sparse(path: "a")) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                throw CancellationError()
            }
        }
        let result = await task.result

        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        try assertClosedOnce(transport)
    }

    func testReportingFailureKeepsTheBodysErrorWhenTheCloseAlsoFails() async throws {
        let (session, transport) = try makeSession(closeStatus: SMB2Status.accessDenied)

        do {
            try await withOpenedHandle(on: session, treeId: treeId, request: .sparse(path: "a"), closing: .reportingFailure) { _ in
                throw BodyFailure()
            }
            XCTFail("the body's error must be thrown")
        } catch is BodyFailure {
        }

        try assertClosedOnce(transport)
    }

    func testAFailedCreateRunsNoBodyAndSendsNoClose() async throws {
        var create = try SMB2Header(status: SMB2Status.accessDenied, command: SMB2Commands.create, messageId: 0, treeId: treeId).encode()
        create.append(contentsOf: [9, 0, 0, 0, 0, 0, 0, 0, 0])
        let transport = InMemoryTransport(inbound: try framed([create]))
        let session = makeSession(on: transport)
        var bodyRan = false

        do {
            try await withOpenedHandle(on: session, treeId: treeId, request: .sparse(path: "a")) { _ in bodyRan = true }
            XCTFail("a failed CREATE must be thrown")
        } catch SMBError.accessDenied {
        }

        XCTAssertFalse(bodyRan)
        XCTAssertEqual(try unframed(transport.outbound).map { try? SMB2Header.decode($0).command }, [SMB2Commands.create])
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
        return (makeSession(on: transport), transport)
    }

    private func makeSession(on transport: InMemoryTransport) -> SMBSession {
        SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )
    }

    private func assertClosedOnce(_ transport: InMemoryTransport, file: StaticString = #filePath, line: UInt = #line) throws {
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.map { try? SMB2Header.decode($0).command }, [SMB2Commands.create, SMB2Commands.close], file: file, line: line)
        guard requests.count == 2 else { return }
        XCTAssertEqual(Array(requests[1][72..<88]), fileId, file: file, line: line)
    }
}
