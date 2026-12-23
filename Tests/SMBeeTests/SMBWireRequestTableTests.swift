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

    func testARequestIsBeingSentFromItsMessageIdUntilItsSendEnds() {
        let request = makeRequest(1)
        request.credit = .prepared(maximumCharge: 4, actualCharge: 3)
        request.queuedRequestOwned = true
        XCTAssertFalse(request.sendHasStarted)

        request.commit(messageId: 40, charge: 3)
        XCTAssertEqual(request.messageId, 40)
        XCTAssertEqual(request.send, .committed(messageId: 40, charge: 3))
        XCTAssertEqual(request.credit, .committed(actualCharge: 3))
        XCTAssertEqual(request.wire, .waiting)
        XCTAssertFalse(request.queuedRequestOwned)
        XCTAssertTrue(request.originalSendOwned)
        XCTAssertTrue(request.sendHasStarted && !request.isFullySent && request.ownsSendWork)

        request.finishSend()
        XCTAssertTrue(request.isFullySent && !request.ownsSendWork)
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

    func testARequestThatNeverLeftTheQueueOwnsNoSend() {
        let request = makeRequest(1)
        request.queuedRequestOwned = true
        request.endUnsent(caller: .localRefusal)
        XCTAssertEqual(request.caller, .localRefusal)
        XCTAssertEqual(request.send, .neverSubmitted)
        XCTAssertFalse(request.ownsSendWork)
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
        waiting.queuedRequestOwned = true
        waiting.unselectedControlOwned = true
        waiting.endWithSession(SMBTransportError.connectionClosed)
        XCTAssertEqual(waiting.caller, .transportError)
        XCTAssertEqual(waiting.send, .neverSubmitted)
        XCTAssertEqual(waiting.wire, .sessionTerminal)
        XCTAssertEqual(waiting.credit, .discardedOnTerminal)
        XCTAssertFalse(waiting.ownsSendWork)

        let cancelled = makeRequest(2)
        cancelled.endWithSession(CancellationError())
        XCTAssertEqual(cancelled.caller, .cancelled)

        let answered = makeRequest(3)
        answered.commit(messageId: 40, charge: 1)
        answered.caller = .timedOut
        answered.selectedCancelOwned = true
        answered.outstandingCreditGrantAcknowledgements = 1
        answered.endWithSession(SMBTransportError.connectionClosed)
        XCTAssertEqual(answered.caller, .timedOut)
        XCTAssertEqual(answered.send, .committed(messageId: 40, charge: 1))
        XCTAssertTrue(answered.originalSendOwned && answered.selectedCancelOwned)
        XCTAssertEqual(answered.outstandingCreditGrantAcknowledgements, 1)
    }

    func testTheTerminalJoinSettlesTheWireWorkOfARequest() {
        let sending = makeRequest(1)
        sending.commit(messageId: 40, charge: 1)
        sending.selectedCancelOwned = true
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
        XCTAssertFalse(sending.ownsSendWork || sending.creditRefundPending)
        XCTAssertEqual(sending.outstandingCreditGrantAcknowledgements, 0)
        XCTAssertNil(sending.wireDrainTimer)
        XCTAssertNil(sending.creditCancellationToken)

        let sent = makeRequest(2)
        sent.commit(messageId: 41, charge: 1)
        sent.finishSend()
        sent.settleAfterTerminalJoin(nil)
        XCTAssertEqual(sent.send, .fullySent)
    }

    /// A request that got its answer from a server, or one that never left the queue.
    private func makeSettledRequest(sent: Bool, transferOwner: SMBTransferRequestOwner? = nil) -> SMBWireRequest {
        let request = makeRequest(1, transferOwner: transferOwner)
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
            ("a place in the queue", { $0.queuedRequestOwned = true }),
            ("a CANCEL in the queue", { $0.unselectedControlOwned = true }),
            ("a CANCEL being sent", { $0.selectedCancelOwned = true })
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
        sending.send = .fullySent
        XCTAssertTrue(sending.originalSendOwned)
        XCTAssertFalse(sending.isReclaimable || sending.isWireWorkComplete || sending.canFinishFinalResponse)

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

        let sentBeforeAuthentication = makeRequest(2)
        sentBeforeAuthentication.send = .committed(messageId: 41, charge: 1)
        sentBeforeAuthentication.acceptFinal(at: .now, hasGrant: false)
        XCTAssertFalse(sentBeforeAuthentication.ownsSendWork)
        XCTAssertFalse(sentBeforeAuthentication.canFinishFinalResponse)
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

    func testTheRequestOfATransferStaysUntilTheTransferHasLetItGo() {
        let window = SMBTransferWindow(transferIdentifier: 9, direction: .read)
        let handle = SMBTransferRequestHandle(key: SMBTransferRequestKey(
            requestIdentity: makeRequest(1).identity, transferIdentifier: 9, epoch: 0, slotIndex: 0, slotSequence: 1
        ))
        let owner = SMBTransferRequestOwner(handle: handle, window: window, supplierOwned: false)
        let request = makeSettledRequest(sent: true, transferOwner: owner)
        XCTAssertFalse(request.isReclaimable, "its slot is not released and its data is not delivered")
        owner.slotReleased = true
        XCTAssertFalse(request.isReclaimable)
        owner.deliveryState = .delivered
        XCTAssertTrue(request.isReclaimable)

        request.outstandingCreditGrantAcknowledgements = 1
        XCTAssertFalse(request.isReclaimable)
        request.outstandingCreditGrantAcknowledgements = 0

        let completion = SMBRetirementReceiptCompletion()
        owner.handle.receiptSlot = SMBRetirementReceipt(identity: request.identity, completion: completion)
        XCTAssertFalse(request.isReclaimable || request.isWireWorkComplete)
        completion.complete()
        XCTAssertTrue(request.isReclaimable && request.isWireWorkComplete)
    }

    func testARequestIsFoundByItsMessageIdUntilItsResponseIsFinished() {
        var table = SMBWireRequestTable()
        let request = makeRequest(1)
        table.insert(request)
        XCTAssertFalse(table.isAwaitingResponse(request))
        table.awaitResponse(to: request, messageId: 40)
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

    private func makeRequest(_ sequence: UInt64, transferOwner: SMBTransferRequestOwner? = nil) -> SMBWireRequest {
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
            operationDeadline: nil,
            transferOwner: transferOwner
        )
    }
}
