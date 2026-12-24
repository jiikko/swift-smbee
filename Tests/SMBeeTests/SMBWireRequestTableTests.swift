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

        request.commit(messageId: 40, charge: 1)
        table.awaitResponse(to: request)
        XCTAssertTrue(table[awaitingResponse: 40] === request)

        XCTAssertTrue(table.stopAwaitingResponse(messageId: 40) === request)
        XCTAssertNil(table[awaitingResponse: 40])
        XCTAssertNil(table.stopAwaitingResponse(messageId: 40))
        XCTAssertTrue(table[request.identity] === request, "the request is still to be settled")
        XCTAssertEqual(request.messageId, 40)
    }

    func testTheEndOfTheSessionTakesEveryRequestOutOfTheMessageIdsOnly() {
        var table = SMBWireRequestTable()
        let requests = (1...3).map { makeRequest($0) }
        for (index, request) in requests.enumerated() {
            table.insert(request)
            guard index < 2 else { continue }
            request.commit(messageId: UInt64(10 + index), charge: 1)
            table.awaitResponse(to: request)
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
            request.commit(messageId: messageId, charge: 1)
            table.awaitResponse(to: request)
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

    func testARequestIsBeingSentFromItsMessageIdUntilItsSendEnds() {
        let request = makeRequest(1)
        request.credit = .prepared(maximumCharge: 4, actualCharge: 3)
        XCTAssertEqual(request.send, .notStarted)

        request.commit(messageId: 40, charge: 3)
        XCTAssertEqual(request.messageId, 40)
        XCTAssertEqual(request.send, .committed(messageId: 40, charge: 3))
        XCTAssertEqual(request.credit, .committed(actualCharge: 3))
        XCTAssertEqual(request.wire, .waiting)
        XCTAssertFalse(request.isFullySent)

        request.finishSend()
        XCTAssertTrue(request.isFullySent)
        XCTAssertEqual(request.wire, .waiting, "the end of the send says nothing of the response")
    }

    func testAFinalResponseWithCreditsKeepsTheRequestUntilTheWindowHasThem() {
        let time = ContinuousClock.now
        for hasGrant in [true, false] {
            let request = makeRequest(1)
            request.commit(messageId: 40, charge: 1)
            request.wire = .statusPending(asyncId: 7)
            request.acceptFinal(at: time, hasGrant: hasGrant)
            XCTAssertTrue(request.hasFinalResponse)
            XCTAssertNil(request.asyncId)
            XCTAssertEqual(request.finalAcceptedAt, time)
            XCTAssertEqual(request.outstandingCreditGrantAcknowledgements, hasGrant ? 1 : 0)
        }
    }

    func testARequestThatNeverLeftTheQueueWasNotSubmitted() {
        let request = makeRequest(1)
        request.endUnsent(caller: .localRefusal)
        XCTAssertEqual(request.caller, .localRefusal)
        XCTAssertEqual(request.send, .neverSubmitted)
    }

    func testARequestRecordsTheErrorThatItsCallerGets() {
        let sameEverywhere: [(Error, SMBRequestCallerState)] = [
            (CancellationError(), .cancelled),
            (SMBTransportError.timedOut, .timedOut),
            (SMBTransportError.connectionClosed, .transportError)
        ]
        for (error, state) in sameEverywhere {
            XCTAssertEqual(SMBRequestCallerState(failure: error), state)
            XCTAssertEqual(SMBRequestCallerState(failureBeforeCommit: error), state)
            let request = makeRequest(1)
            request.endWithSession(error)
            XCTAssertEqual(request.caller, state)
        }
        let refusals: [Error] = [SMBCodecError.truncated, SMBError.treeUnavailable(treeId: 1, operation: "READ")]
        for error in refusals {
            XCTAssertEqual(SMBRequestCallerState(failureBeforeCommit: error), .localRefusal)
            XCTAssertEqual(SMBRequestCallerState(failure: error), .transportError, "the request was sent, or its session ended")
        }
    }

    func testTheEndOfTheSessionKeepsTheAnswerOfACallerAndTheSendThatIsStillGoingOn() {
        let waiting = makeRequest(1)
        waiting.endWithSession(SMBTransportError.connectionClosed)
        XCTAssertEqual(waiting.caller, .transportError)
        XCTAssertEqual(waiting.send, .neverSubmitted)
        XCTAssertEqual(waiting.wire, .sessionTerminal)
        XCTAssertEqual(waiting.credit, .discardedOnTerminal)

        let cancelled = makeRequest(2)
        cancelled.endWithSession(CancellationError())
        XCTAssertEqual(cancelled.caller, .cancelled)

        let answered = makeRequest(3)
        answered.commit(messageId: 40, charge: 1)
        answered.caller = .timedOut
        startCancel(of: answered)
        answered.outstandingCreditGrantAcknowledgements = 1
        answered.endWithSession(SMBTransportError.connectionClosed)
        XCTAssertEqual(answered.caller, .timedOut)
        XCTAssertEqual(answered.send, .committed(messageId: 40, charge: 1))
        XCTAssertEqual(answered.cancel, .sending)
        XCTAssertEqual(answered.outstandingCreditGrantAcknowledgements, 1)
    }

    func testTheTerminalJoinSettlesTheWireWorkOfARequest() {
        let sending = makeRequest(1)
        sending.commit(messageId: 40, charge: 1)
        startCancel(of: sending)
        sending.creditRefundPending = true
        sending.outstandingCreditGrantAcknowledgements = 1
        sending.wireDrainTimer = SMBDeadlineTimer(identity: UUID(), deadline: .now, task: Task {})
        let tree = SMBTreeIdentity(sessionInstance: session, generation: 1, treeId: 5, incarnationSequence: 1)
        sending.creditCancellationToken = SMBTreeCreditCancellationToken(tree: tree, request: sending.identity)
        sending.settleAfterTerminalJoin(nil)
        XCTAssertEqual(sending.caller, .transportError)
        XCTAssertEqual(sending.send, .failed)
        XCTAssertEqual(sending.wire, .sessionTerminal)
        XCTAssertEqual(sending.credit, .discardedOnTerminal)
        XCTAssertEqual(sending.cancel, .idle)
        XCTAssertFalse(sending.creditRefundPending)
        XCTAssertEqual(sending.outstandingCreditGrantAcknowledgements, 0)
        XCTAssertNil(sending.wireDrainTimer)
        XCTAssertNil(sending.creditCancellationToken)

        let sent = makeRequest(2)
        sent.commit(messageId: 41, charge: 1)
        sent.finishSend()
        sent.settleAfterTerminalJoin(nil)
        XCTAssertEqual(sent.send, .fullySent)
    }

    private func queueCancel(of request: SMBWireRequest) {
        var queue = SMBSendQueue()
        queue.appendCancel(of: request)
    }

    private func startCancel(of request: SMBWireRequest) {
        var queue = SMBSendQueue()
        queue.appendCancel(of: request)
        _ = queue.takeCancel()
    }

    /// A request that got its answer from a server, or one that never left the queue.
    private func makeSettledRequest(sent: Bool) -> SMBWireRequest {
        let request = makeRequest(1)
        if sent {
            request.commit(messageId: 40, charge: 1)
            request.finishSend()
            request.originalSendOwnerRecoveredAt = .now
            request.acceptFinal(at: .now, hasGrant: false)
            request.caller = .success
        } else {
            request.endUnsent(caller: .localRefusal)
            request.credit = .refunded
        }
        return request
    }

    func testWhatIsLeftOfARequestKeepsItsRecordAndItsTree() {
        let leftovers: [(String, (SMBWireRequest) -> Void)] = [
            ("a credit refund", { $0.creditRefundPending = true }),
            ("credits of the response", { $0.outstandingCreditGrantAcknowledgements = 1 }),
            ("a CANCEL in the queue", { self.queueCancel(of: $0) }),
            ("a CANCEL being sent", { self.startCancel(of: $0) })
        ]
        for sent in [true, false] {
            XCTAssertTrue(makeSettledRequest(sent: sent).isReclaimable)
            XCTAssertTrue(makeSettledRequest(sent: sent).isWireWorkComplete)
            for (name, leave) in leftovers {
                let request = makeSettledRequest(sent: sent)
                leave(request)
                XCTAssertFalse(request.isReclaimable, name)
                XCTAssertFalse(request.isWireWorkComplete, name)
            }
        }

        let failedSend = makeRequest(1)
        failedSend.commit(messageId: 40, charge: 1)
        let neverSent = makeSettledRequest(sent: false)
        for request in [failedSend, neverSent] {
            request.settleAfterTerminalJoin(nil)
            XCTAssertTrue(request.isReclaimable)
            XCTAssertFalse(request.isWireWorkComplete, "the join ends the barrier itself")
        }

        let waiting = makeSettledRequest(sent: true)
        waiting.caller = .pending
        XCTAssertFalse(waiting.isReclaimable, "the caller has no answer yet")
        XCTAssertTrue(waiting.isWireWorkComplete, "the tree does not wait for a caller to be answered")

        let draining = makeSettledRequest(sent: true)
        draining.wireDrainTimer = SMBDeadlineTimer(identity: UUID(), deadline: .now, task: Task {})
        XCTAssertFalse(draining.isReclaimable || draining.isWireWorkComplete)

        let sending = makeRequest(1)
        sending.commit(messageId: 40, charge: 1)
        sending.originalSendOwnerRecoveredAt = .now
        sending.acceptFinal(at: .now, hasGrant: false)
        sending.caller = .cancelled
        XCTAssertFalse(sending.isReclaimable || sending.isWireWorkComplete)

        let returning = makeSettledRequest(sent: true)
        returning.originalSendOwnerRecoveredAt = nil
        XCTAssertFalse(returning.isWireWorkComplete, "the sender loop still has the request")

        for wire in [SMBRequestWireState.waiting, .statusPending(asyncId: 7), .sessionTerminal] {
            let unfinished = makeSettledRequest(sent: true)
            unfinished.wire = wire
            XCTAssertFalse(unfinished.isWireWorkComplete, "\(wire)")
        }

        let refused = makeSettledRequest(sent: false)
        refused.caller = .pending
        XCTAssertFalse(refused.isReclaimable || refused.isWireWorkComplete, "the caller of an unsent request has no answer yet")
    }

    func testAFinalResponseIsFinishedAfterItHasComeAndTheSendHasEnded() {
        let request = makeRequest(1)
        request.commit(messageId: 40, charge: 1)
        request.finishSend()
        XCTAssertFalse(request.canFinishFinalResponse)
        request.acceptFinal(at: .now, hasGrant: false)
        XCTAssertTrue(request.canFinishFinalResponse)

        startCancel(of: request)
        XCTAssertFalse(request.canFinishFinalResponse)
        SMBSendQueue().endCancel(of: request)
        XCTAssertTrue(request.canFinishFinalResponse)

        let sending = makeRequest(2)
        sending.commit(messageId: 41, charge: 1)
        sending.acceptFinal(at: .now, hasGrant: false)
        XCTAssertFalse(sending.canFinishFinalResponse)
    }

    func testOnlyTheseEndsOfARequestLetItsSessionForgetIt() {
        let wires: [SMBRequestWireState] = [.notApplicable, .waiting, .statusPending(asyncId: 7), .finalAccepted, .sessionTerminal]
        let credits: [SMBRequestCreditState] = [
            .notApplicable, .waiting, .reserved(maximumCharge: 1), .prepared(maximumCharge: 1, actualCharge: 1),
            .committed(actualCharge: 1), .refunded, .discardedOnTerminal
        ]
        let returned: [SMBRequestCreditState] = [.notApplicable, .refunded, .discardedOnTerminal]
        let ends: [(send: SMBRequestSendState, hasMessageId: Bool, wires: [SMBRequestWireState], credits: [SMBRequestCreditState])] = [
            (.neverSubmitted, false, [.notApplicable, .sessionTerminal], returned),
            (.neverSubmitted, true, [], []),
            (.fullySent, true, [.finalAccepted, .sessionTerminal], [.committed(actualCharge: 1), .refunded, .discardedOnTerminal]),
            (.fullySent, false, [], []),
            (.failed, true, [.sessionTerminal], returned),
            (.notStarted, false, [], []),
            (.committed(messageId: 40, charge: 1), true, [], [])
        ]
        for end in ends {
            for wire in wires {
                for credit in credits {
                    let request = makeRequest(1)
                    if end.hasMessageId {
                        request.commit(messageId: 40, charge: 1)
                        request.finishSend()
                    }
                    request.caller = .cancelled
                    request.send = end.send
                    request.wire = wire
                    request.credit = credit
                    XCTAssertEqual(
                        request.isReclaimable,
                        end.wires.contains(wire) && end.credits.contains(credit),
                        "\(end.send) with MessageId \(end.hasMessageId), \(wire), \(credit)"
                    )
                }
            }
        }
    }

    func testARequestIsFoundByItsMessageIdUntilItsResponseIsFinished() {
        var table = SMBWireRequestTable()
        let request = makeRequest(1)
        table.insert(request)
        XCTAssertFalse(table.isAwaitingResponse(request))
        request.commit(messageId: 40, charge: 1)
        table.awaitResponse(to: request)
        XCTAssertTrue(table.isAwaitingResponse(request))
        XCTAssertTrue(table.stopAwaitingResponse(messageId: 40) === request)
        XCTAssertFalse(table.isAwaitingResponse(request))
        XCTAssertEqual(request.messageId, 40)
    }

    func testAStoppedTimerIsCancelledAndForgotten() {
        let request = makeRequest(1)
        let response = Task { _ = try? await Task.sleep(for: .seconds(3600)) }
        let hard = Task { _ = try? await Task.sleep(for: .seconds(3600)) }
        request.responseTimer = SMBDeadlineTimer(identity: UUID(), deadline: .now, task: response)
        request.cleanupHardTimer = SMBDeadlineTimer(identity: UUID(), deadline: .now, task: hard)
        request.stopResponseTimer()
        XCTAssertNil(request.responseTimer)
        XCTAssertTrue(response.isCancelled && !hard.isCancelled)
        request.stopCleanupHardTimer()
        XCTAssertNil(request.cleanupHardTimer)
        XCTAssertTrue(hard.isCancelled)
    }

    private final class TableBox {
        var table = SMBWireRequestTable()
    }

    func testTheCancelsGoBeforeTheRequestsAndBothKeepTheirOrder() {
        var queue = SMBSendQueue()
        XCTAssertTrue(queue.isEmpty)
        XCTAssertNil(queue.takeCancel())
        XCTAssertNil(queue.takeRequest())

        queue.append(makeQueued(1))
        XCTAssertFalse(queue.isEmpty)
        queue.append(makeQueued(2))
        queue.appendCancel(of: makeRequest(3))
        queue.append(makeQueued(4))
        queue.appendCancel(of: makeRequest(5))
        XCTAssertNil(queue.takeRequest())
        XCTAssertEqual(takeAll(from: &queue), ["CANCEL of 3", "CANCEL of 5", "1", "2", "4"])
        XCTAssertTrue(queue.isEmpty)
    }

    func testTheStateOfACancelFollowsTheQueue() {
        var queue = SMBSendQueue()
        let sent = makeRequest(1)
        queue.appendCancel(of: sent)
        XCTAssertFalse(queue.isEmpty)
        XCTAssertEqual(sent.cancel, .queued)
        XCTAssertTrue(queue.takeCancel() === sent)
        XCTAssertEqual(sent.cancel, .sending)
        queue.removeCancel(of: sent)
        XCTAssertEqual(sent.cancel, .sending, "the sender loop has the CANCEL")

        let answered = makeRequest(2)
        queue.appendCancel(of: answered)
        queue.appendCancel(of: makeRequest(3))
        queue.removeCancel(of: answered)
        XCTAssertEqual(answered.cancel, .idle)
        XCTAssertEqual(takeAll(from: &queue), ["CANCEL of 3"])
    }

    func testARequestIsTakenBackWithItsCredits() throws {
        var queue = SMBSendQueue()
        for sequence in UInt64(1)...3 { queue.append(makeQueued(sequence)) }
        let request = queue.requests[1].record
        let removed = try XCTUnwrap(queue.remove(request))
        XCTAssertTrue(removed.record === request)
        XCTAssertEqual(removed.reservedCharge, 2)
        XCTAssertNil(queue.remove(request))
        XCTAssertEqual(takeAll(from: &queue), ["1", "3"])
    }

    func testTheCleanupOfATreeLeavesItsOwnDisconnectAndTheRequestsOfOtherTrees() {
        let tree = SMBTreeIdentity(sessionInstance: session, generation: 1, treeId: 5, incarnationSequence: 1)
        let otherTree = SMBTreeIdentity(sessionInstance: session, generation: 1, treeId: 6, incarnationSequence: 2)
        var queue = SMBSendQueue()
        queue.append(makeQueued(1, tree: tree))
        queue.append(makeQueued(2, tree: otherTree))
        queue.append(makeQueued(3, tree: tree, disconnectsTree: true))
        queue.append(makeQueued(4, tree: tree))
        queue.append(makeQueued(5))
        XCTAssertEqual(queue.removeRequests(of: tree).map(\.record.identity.requestSequence), [1, 4])
        XCTAssertEqual(takeAll(from: &queue), ["2", "3", "5"])
    }

    func testTheEndOfTheSessionGivesTheRequestsBackAndEndsTheCancels() {
        var queue = SMBSendQueue()
        let cancelled = makeRequest(1)
        queue.appendCancel(of: cancelled)
        queue.append(makeQueued(2))
        queue.append(makeQueued(3))
        XCTAssertEqual(queue.removeAll().map(\.record.identity.requestSequence), [2, 3])
        XCTAssertTrue(queue.isEmpty)
        XCTAssertEqual(cancelled.cancel, .idle)
    }

    private func takeAll(from queue: inout SMBSendQueue) -> [String] {
        var taken: [String] = []
        for _ in 0..<(queue.cancels.count + queue.requests.count) {
            if let request = queue.takeCancel() {
                taken.append("CANCEL of \(request.identity.requestSequence)")
            } else if let request = queue.takeRequest() {
                taken.append("\(request.record.identity.requestSequence)")
            }
        }
        return taken
    }

    /// Its charge is its sequence number.
    private func makeQueued(_ sequence: UInt64, tree: SMBTreeIdentity? = nil, disconnectsTree: Bool = false) -> SMBQueuedRequest {
        SMBQueuedRequest(
            record: makeRequest(sequence, tree: tree, disconnectsTree: disconnectsTree),
            packet: [],
            reservedCharge: UInt16(sequence),
            sendKind: .signed
        )
    }

    private func makeRequest(
        _ sequence: UInt64,
        tree: SMBTreeIdentity? = nil,
        disconnectsTree: Bool = false
    ) -> SMBWireRequest {
        SMBWireRequest(
            identity: SMBRequestIdentity(sessionInstance: session, generation: 1, requestSequence: sequence),
            command: SMB2Commands.echo,
            label: "ECHO",
            sessionId: 1,
            treeId: 0,
            fileId: nil,
            cleanupKey: nil,
            treeIdentity: tree,
            cleanupTreeIdentity: disconnectsTree ? tree : nil,
            cleanupDeadlines: nil,
            creditCancellationToken: nil,
            maximumCreditCharge: 1,
            longPoll: false,
            requestTimeoutPolicy: .eligible,
            responseProtectionPolicy: .sessionDefault,
            operationDeadline: nil,
            transferOwner: nil
        )
    }
}
