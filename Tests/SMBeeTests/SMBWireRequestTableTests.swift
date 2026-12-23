import XCTest
@testable import SMBee

final class SMBWireRequestTableTests: SMBeeTestCase {
    private let session = UUID()

    func testARequestIsFoundByItsMessageIdOnlyWhileItsResponseIsAwaited() {
        var table = SMBWireRequestTable()
        let request = makeRequest(1)
        table.insert(request)
        XCTAssertTrue(table[request.identity] === request)
        XCTAssertTrue(table.awaitingResponse.isEmpty)

        table.awaitResponse(to: request, messageId: 40)
        XCTAssertTrue(table[awaitingResponse: 40] === request)
        XCTAssertEqual(request.messageId, 40)

        XCTAssertTrue(table.stopAwaitingResponse(messageId: 40) === request)
        XCTAssertNil(table[awaitingResponse: 40])
        XCTAssertNil(table.stopAwaitingResponse(messageId: 40))
        XCTAssertTrue(table[request.identity] === request, "the request is still to be settled")
        XCTAssertEqual(request.messageId, 40)
    }

    func testARequestSentBeforeAuthenticationIsFoundByItsMessageIdOnly() {
        var table = SMBWireRequestTable()
        let request = makeRequest(1)
        table.awaitResponse(to: request, messageId: 2)
        XCTAssertTrue(table[awaitingResponse: 2] === request)
        XCTAssertNil(table[request.identity])
        XCTAssertTrue(table.all.isEmpty)
    }

    func testTheEndOfTheSessionTakesEveryRequestOutOfTheMessageIdsOnly() {
        var table = SMBWireRequestTable()
        let requests = (1...3).map { makeRequest($0) }
        for (index, request) in requests.enumerated() {
            table.insert(request)
            if index < 2 { table.awaitResponse(to: request, messageId: UInt64(10 + index)) }
        }
        let awaited = table.stopAwaitingResponses()
        XCTAssertEqual(awaited.keys.sorted(), [10, 11])
        XCTAssertTrue(awaited[10] === requests[0] && awaited[11] === requests[1])
        XCTAssertTrue(table.awaitingResponse.isEmpty)
        XCTAssertEqual(table.all.count, 3)
    }

    func testTheFrameOfAResponseDoesNotStayWithARequestThatStays() {
        var table = SMBWireRequestTable()
        let answered = makeRequest(1)
        let failed = makeRequest(2)
        let frame = SMBReceivedFrame(bytes: [1], transformSessionId: 0, generation: 1)
        for (messageId, request) in [(UInt64(40), answered), (41, failed)] {
            table.insert(request)
            table.awaitResponse(to: request, messageId: messageId)
            request.heldFinal = SMBHeldFinalResponse(frame: frame, status: SMB2Status.success)
        }
        XCTAssertTrue(table.stopAwaitingResponse(messageId: 40) === answered)
        XCTAssertNil(answered.heldFinal)
        XCTAssertNotNil(failed.heldFinal)
        _ = table.stopAwaitingResponses()
        XCTAssertNil(failed.heldFinal)
        XCTAssertEqual(table.all.count, 2)
    }

    func testARemovalAnswersTheCallersThatWaitForThatRequest() async {
        let box = TableBox()
        let first = makeRequest(1)
        let second = makeRequest(2)
        box.table.insert(first)
        box.table.insert(second)
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            XCTAssertTrue(box.table.waitForRemoval(of: first.identity, waiter))
            box.table.remove(second)
            XCTAssertEqual(box.table.removalWaiterCount, 1, "the other request does not answer it")
            box.table.remove(first)
        }
        XCTAssertEqual(box.table.removalWaiterCount, 0)
        XCTAssertTrue(box.table.all.isEmpty)
    }

    func testNobodyWaitsForARequestThatHasLeft() async {
        let box = TableBox()
        let request = makeRequest(1)
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            XCTAssertFalse(box.table.waitForRemoval(of: request.identity, waiter))
            waiter.resume()
        }
        XCTAssertEqual(box.table.removalWaiterCount, 0)
    }

    private final class TableBox {
        var table = SMBWireRequestTable()
    }

    private func makeRequest(_ sequence: UInt64) -> SMBWireRequest {
        SMBWireRequest(
            identity: SMBRequestIdentity(sessionInstance: session, generation: 1, requestSequence: sequence),
            command: SMB2Commands.echo,
            label: "ECHO",
            sessionId: 1,
            treeId: 0,
            fileId: nil,
            cleanupKey: nil,
            treeIdentity: nil,
            cleanupTreeIdentity: nil,
            cleanupDeadlines: nil,
            creditCancellationToken: nil,
            maximumCreditCharge: 1,
            longPoll: false,
            requestTimeoutPolicy: .eligible,
            responseProtectionPolicy: .sessionDefault,
            operationDeadline: nil
        )
    }
}
