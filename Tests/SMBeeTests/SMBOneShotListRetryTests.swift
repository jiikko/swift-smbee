import XCTest
@testable import SMBee

/// issue 123: a one-shot LIST must not replay entries the caller has already received.
final class SMBOneShotListRetryTests: SMBeeTestCase, SMBeeTestHelpers {
    func testListDoesNotReconnectAfterEntriesWereDelivered() async throws {
        let first = try SMBStaticListRetryScriptTransport(steps: [.page(page("a.txt")), .dropConnection])
        let retry = try SMBStaticListRetryScriptTransport(steps: completeListing)
        let transports = SMBContinuationTransportFactory(transports: [first, retry])
        let delivered = TestDirectoryEntryCollector()

        let error = await listError(transports: transports) { entry in
            delivered.append(entry)
        }

        XCTAssertEqual(error as? SMBError, .connectionLost(operation: "LIST"))
        XCTAssertEqual(transports.makeCount, 1, "entries already handed to onEntry must not be replayed on a new connection")
        XCTAssertEqual(delivered.entries.map(\.name), ["a.txt"])
    }

    func testListReconnectsOnceWhenConnectionDropsBeforeAnyEntry() async throws {
        let first = try SMBStaticListRetryScriptTransport(steps: [.dropConnection])
        let retry = try SMBStaticListRetryScriptTransport(steps: completeListing)
        let transports = SMBContinuationTransportFactory(transports: [first, retry])

        let entries = try await SMBClient.list(
            host: "server",
            share: "share",
            credential: .anonymous,
            makeTransport: transports.makeTransport
        )

        XCTAssertEqual(transports.makeCount, 2)
        XCTAssertEqual(entries.map(\.name), ["a.txt", "b.txt"])
    }

    func testBufferedListStartsOverWithoutDuplicatesWhenConnectionDropsAfterFirstPage() async throws {
        let first = try SMBStaticListRetryScriptTransport(steps: [.page(page("a.txt")), .dropConnection])
        let retry = try SMBStaticListRetryScriptTransport(steps: completeListing)
        let transports = SMBContinuationTransportFactory(transports: [first, retry])

        let entries = try await SMBClient.list(
            host: "server",
            share: "share",
            credential: .anonymous,
            makeTransport: transports.makeTransport
        )

        XCTAssertEqual(transports.makeCount, 2)
        XCTAssertEqual(entries.map(\.name), ["a.txt", "b.txt"])
    }

    func testListReportsConnectionLostWhenRetryAlsoDrops() async throws {
        let first = try SMBStaticListRetryScriptTransport(steps: [.dropConnection])
        let retry = try SMBStaticListRetryScriptTransport(steps: [.dropConnection])
        let transports = SMBContinuationTransportFactory(transports: [first, retry])

        let error = await listError(transports: transports) { _ in }

        XCTAssertEqual(error as? SMBError, .connectionLost(operation: "LIST"))
        XCTAssertEqual(transports.makeCount, 2)
    }

    func testListDoesNotReconnectWhenEntryCallbackThrowsTransportError() async throws {
        let first = try SMBStaticListRetryScriptTransport(steps: completeListing)
        let retry = try SMBStaticListRetryScriptTransport(steps: completeListing)
        let transports = SMBContinuationTransportFactory(transports: [first, retry])
        let delivered = TestDirectoryEntryCollector()

        let error = await listError(transports: transports) { entry in
            delivered.append(entry)
            throw SMBTransportError.connectionClosed
        }

        XCTAssertEqual(error as? SMBTransportError, .connectionClosed, "the caller gets back what onEntry threw (issue 265)")
        XCTAssertEqual(transports.makeCount, 1, "an error thrown by onEntry is not a reason to list again")
        XCTAssertEqual(delivered.entries.map(\.name), ["a.txt"])
    }

    private var completeListing: [SMBStaticListRetryScriptTransport.Step] {
        [.page(page("a.txt")), .page(page("b.txt")), .noMoreFiles]
    }

    private func page(_ name: String) -> [UInt8] {
        SMBTestWire.makeDirectoryEntry(name: name, isDirectory: false, fileSize: 1, nextOffset: 0)
    }

    private func listError(
        transports: SMBContinuationTransportFactory,
        onEntry: @escaping @Sendable (SMBDirectoryEntry) async throws -> Void
    ) async -> Error? {
        do {
            try await SMBClient.withDirectoryStream(
                host: "server",
                share: "share",
                credential: .anonymous,
                makeTransport: transports.makeTransport,
                onEntry: onEntry
            )
            return nil
        } catch {
            return error
        }
    }
}
