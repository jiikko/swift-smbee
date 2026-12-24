import XCTest
@testable import SMBee

/// The requests of a transfer, moved by the calls that the session makes for them, without the session.
final class SMBTransferRequestTests: SMBeeTestCase {
    private let start = ContinuousClock.now

    // MARK: - From the preparation to the delivery

    func testAReadIsForgottenAfterItsDataIsDeliveredAndItsCreditsAreCounted() throws {
        let transfer = Transfer(.read)
        let request = try transfer.prepare()
        assertHolders(of: request, ["slot", "result"])
        request.startCreditWait()
        assertHolders(of: request, ["credit wait", "slot", "result"])
        XCTAssertEqual(request.record.credit, .waiting)
        request.endCreditWait(charge: 1)
        assertHolders(of: request, ["slot", "result"])
        XCTAssertEqual(request.record.credit, .reserved(maximumCharge: 2))

        let ticket = try XCTUnwrap(request.issueTicket(messageID: 9, requestedLength: 4))
        XCTAssertEqual(request.owner.ticket, ticket)
        XCTAssertTrue(ticket.requestHandle === request.owner.handle)
        XCTAssertEqual(request.record.credit, .prepared(maximumCharge: 2, actualCharge: 1))
        XCTAssertNil(request.issueTicket(messageID: 10, requestedLength: 4), "it has its ticket")

        XCTAssertTrue(request.select(ticket))
        assertHolders(of: request, ["sender loop", "slot", "result"])
        request.commitToWire(ticket, messageId: 40, charge: 1)
        assertHolders(of: request, ["slot", "result"])
        XCTAssertEqual(request.record.messageId, 40)
        assertRecord(of: request, caller: .pending, send: .committed(messageId: 40, charge: 1), wire: .waiting, credit: .committed(actualCharge: 1))
        XCTAssertFalse(request.finishSend(ticket, responseDeadline: nil, at: nil), "the send has not started")
        XCTAssertTrue(transfer.window.markSendStarted(ticket))
        XCTAssertTrue(request.finishSend(ticket, responseDeadline: nil, at: nil))
        XCTAssertTrue(transfer.window.markSendOwnerFinished(ticket, at: nil))

        XCTAssertFalse(request.beginDecode(ticket), "the response has not come")
        request.record.acceptFinal(at: start, hasGrant: true)
        XCTAssertTrue(request.acceptFinal(.pendingReadDecode, for: ticket, at: nil))
        assertRecord(of: request, caller: .success, send: .fullySent, wire: .finalAccepted, credit: .committed(actualCharge: 1))
        XCTAssertFalse(request.acceptFinal(connectionClosed, for: ticket, at: nil), "the response has come")
        XCTAssertEqual(request.record.wire, .finalAccepted)

        XCTAssertTrue(request.beginDecode(ticket))
        assertHolders(of: request, ["decoder", "slot", "result"])
        XCTAssertTrue(request.finishDecode(.success(payload: [1, 2, 3, 4]), for: ticket, at: nil))
        assertHolders(of: request, ["slot", "result"])
        XCTAssertFalse(request.finishDecode(.success(payload: [5]), for: ticket, at: nil), "the data has been decoded")

        XCTAssertFalse(request.finishDelivery(ticket, advanceFrontier: true, outcome: .delivered), "nobody has taken the data")
        XCTAssertEqual(transfer.window.beginNextRetirement()?.ticket, ticket)
        request.beginDelivery(ticket)
        assertHolders(of: request, ["consumer", "slot"])
        XCTAssertTrue(request.finishDelivery(ticket, advanceFrontier: true, outcome: .delivered))
        assertHolders(of: request, [])
        XCTAssertEqual(request.owner.deliveryState, .delivered)
        XCTAssertEqual(transfer.window.retireFrontier, 4)

        XCTAssertFalse(request.record.isReclaimable, "the credits of the response are not counted yet")
        XCTAssertTrue(request.acknowledgeCreditGrant())
        XCTAssertTrue(request.record.isReclaimable)
        XCTAssertFalse(request.acknowledgeCreditGrant(), "they are counted once")
        XCTAssertNil(request.owner.retirementReceipt)
    }

    func testTheSupplierHoldsAWriteUntilItReturns() throws {
        let request = try Transfer(.write).prepare(supplierOwned: true)
        assertHolders(of: request, ["supplier", "slot", "result"])
        request.supplierReturned()
        assertHolders(of: request, ["slot", "result"])
    }

    func testDataThatTheConsumerRefusedDoesNotMoveTheTransferOn() throws {
        let transfer = Transfer(.read)
        let (request, ticket) = try transfer.answer()
        XCTAssertNotNil(transfer.window.beginNextRetirement())
        request.beginDelivery(ticket)
        XCTAssertTrue(request.finishDelivery(ticket, advanceFrontier: false, outcome: .failed))
        assertHolders(of: request, [])
        XCTAssertEqual(request.owner.deliveryState, .failed)
        XCTAssertEqual(transfer.window.retireFrontier, 0)
        XCTAssertTrue(request.record.isReclaimable)
    }

    func testAStoppedTransferDiscardsOnlyTheResultsThatHaveCome() throws {
        let transfer = Transfer(.read)
        let (sent, sentTicket) = try transfer.send()
        let (answered, answeredTicket) = try transfer.answer()
        transfer.stop(at: start)
        XCTAssertFalse(sent.discardResult(of: sentTicket))
        assertHolders(of: sent, ["slot", "result"])
        XCTAssertTrue(answered.discardResult(of: answeredTicket))
        assertHolders(of: answered, [])
        XCTAssertEqual(answered.owner.deliveryState, .discarded)
        XCTAssertTrue(answered.record.isReclaimable)
    }

    func testAStoppedTransferWaitsForTheCreditsOfItsPreparation() throws {
        let transfer = Transfer(.write)
        let request = try transfer.prepare(supplierOwned: true)
        XCTAssertTrue(transfer.window.wireDrained, "a supplier does not use the wire")
        request.supplierReturned()
        request.startCreditWait()
        transfer.stop(at: start)
        XCTAssertFalse(transfer.window.wireDrained)
        request.endCreditWait(charge: 1)
        XCTAssertFalse(transfer.window.wireDrained, "the caller has not given the credits back")
        request.revokePreparation(at: start)
        XCTAssertTrue(transfer.window.wireDrained)
    }

    /// The failure of the session is the result of every request that gets no response, sent or not.
    func testTheFailureOfTheSessionKeepsTheAnswerThatTheCallerHas() throws {
        let transfer = Transfer(.read)
        let (queued, queuedTicket) = try transfer.queue()
        queued.endCaller(.transportError, wire: nil)
        queued.endCaller(.timedOut, wire: nil)
        XCTAssertTrue(queued.acceptFinal(connectionClosed, for: queuedTicket, at: start))
        assertRecord(
            of: queued, caller: .transportError, send: .neverSubmitted, wire: .notApplicable,
            credit: .prepared(maximumCharge: 2, actualCharge: 1)
        )

        let (sent, sentTicket) = try transfer.send()
        sent.endCaller(.cancelled, wire: nil)
        XCTAssertEqual(sent.record.wire, .waiting, "the response can still come")
        XCTAssertTrue(sent.acceptFinal(connectionClosed, for: sentTicket, at: start))
        assertRecord(of: sent, caller: .cancelled, send: .fullySent, wire: .sessionTerminal, credit: .committed(actualCharge: 1))

        let (expired, _) = try transfer.send()
        expired.endCaller(.timedOut, wire: .sessionTerminal)
        assertRecord(of: expired, caller: .timedOut, send: .fullySent, wire: .sessionTerminal, credit: .committed(actualCharge: 1))

        let (refused, refusedTicket) = try transfer.send()
        XCTAssertTrue(refused.acceptFinal(.failure(error: SMBTransportError.timedOut, isSessionFatal: false), for: refusedTicket, at: start))
        XCTAssertEqual(refused.record.wire, .finalAccepted, "the server answered")
        XCTAssertEqual(refused.record.caller, .success)
    }

    // MARK: - A preparation that ends without a ticket

    func testARevokedPreparationLeavesNothing() throws {
        let transfer = Transfer(.write)
        for (charge, credit) in [(UInt16(0), SMBRequestCreditState.notApplicable), (1, .refunded)] {
            let request = try transfer.prepare(supplierOwned: true)
            request.startCreditWait()
            request.endCreditWait(charge: charge)
            request.revokePreparation(at: nil)
            assertHolders(of: request, [])
            assertRecord(of: request, caller: .noWireWork, send: .neverSubmitted, wire: .notApplicable, credit: credit)
            XCTAssertEqual(request.owner.deliveryState, .notApplicable)
            XCTAssertNil(request.owner.retirementReceipt)
            XCTAssertTrue(request.record.isReclaimable)
            XCTAssertNil(request.issueTicket(messageID: 9, requestedLength: 4))
        }
    }

    func testAPreparationRevokedAfterTheSessionEndedKeepsTheFailureOfTheSession() throws {
        for joinComesFirst in [true, false] {
            let transfer = Transfer(.write)
            let request = try transfer.prepare(supplierOwned: true)
            transfer.closeSession()
            if joinComesFirst { transfer.joinSession(at: start) }
            request.revokePreparation(at: start)
            if !joinComesFirst { transfer.joinSession(at: start) }
            assertHolders(of: request, [])
            assertRecord(of: request, caller: .transportError, send: .neverSubmitted, wire: .sessionTerminal, credit: .discardedOnTerminal)
        }
    }

    /// The refund is counted even when no credits came: the cleanup that refused the request reports to it either way.
    func testAPreparationRefusedDuringItsCreditWaitEndsAfterTheWaitAndTheRefund() throws {
        for refundComesFirst in [true, false] {
            let transfer = Transfer(.read)
            let request = try transfer.prepare()
            request.startCreditWait()
            request.refusePreparation(transfer.refusal, at: start, cleanupTimeout: .seconds(5))
            assertHolders(of: request, ["credit wait", "slot", "refund"])
            assertRecord(of: request, caller: .noWireWork, send: .neverSubmitted, wire: .notApplicable, credit: .waiting)
            let receipt = try XCTUnwrap(request.owner.retirementReceipt)
            request.refusePreparation(transfer.refusal, at: start, cleanupTimeout: .seconds(5))
            XCTAssertEqual(request.owner.retirementReceipt, receipt, "a second refusal does not start over")
            assertHolders(of: request, ["credit wait", "slot", "refund"])

            if refundComesFirst {
                XCTAssertTrue(request.acknowledgePreparationRefund())
                assertHolders(of: request, ["credit wait", "slot"])
            }
            request.endCreditWait(charge: 0)
            XCTAssertEqual(request.record.credit, .notApplicable)
            XCTAssertFalse(receipt.isComplete || request.record.isReclaimable, "the slot is still taken")
            request.revokePreparation(at: start)
            if !refundComesFirst {
                assertHolders(of: request, ["refund"])
                XCTAssertFalse(receipt.isComplete || request.record.isReclaimable)
                XCTAssertTrue(request.acknowledgePreparationRefund())
            }
            assertHolders(of: request, [])
            XCTAssertTrue(receipt.isComplete && request.record.isReclaimable)
            XCTAssertFalse(request.acknowledgePreparationRefund(), "it is counted once")
        }
    }

    func testARefusedPreparationIsLeftToWhoeverStillHoldsPartOfIt() throws {
        let supplied = Transfer(.write)
        let atItsSupplier = try supplied.prepare(supplierOwned: true)
        atItsSupplier.refusePreparation(supplied.refusal, at: start, cleanupTimeout: .seconds(5))
        assertHolders(of: atItsSupplier, ["supplier", "slot"])

        let credited = Transfer(.read)
        let withItsCredits = try credited.prepare()
        withItsCredits.startCreditWait()
        withItsCredits.endCreditWait(charge: 1)
        withItsCredits.refusePreparation(credited.refusal, at: start, cleanupTimeout: .seconds(5))
        assertHolders(of: withItsCredits, ["slot"])

        for request in [atItsSupplier, withItsCredits] {
            XCTAssertNil(request.owner.retirementReceipt, "nothing is on its way back to the session")
            request.revokePreparation(at: start)
            assertHolders(of: request, [])
            XCTAssertTrue(request.record.isReclaimable)
        }
    }

    func testARefusedPreparationThatHoldsNothingEndsAtOnce() throws {
        let transfer = Transfer(.read)
        let request = try transfer.prepare()
        request.refusePreparation(transfer.refusal, at: start, cleanupTimeout: .seconds(5))
        assertHolders(of: request, [])
        XCTAssertTrue(request.record.isReclaimable)
    }

    func testARefusalStopsTheTransferAtTheOffsetOfTheRequest() throws {
        for (operationDeadline, drainDeadline) in [(nil, 5), (2, 2), (9, 5)] as [(Int?, Int)] {
            let transfer = Transfer(.read)
            _ = try transfer.queue()
            let request = try transfer.prepare(operationDeadline: operationDeadline.map(time))
            XCTAssertFalse(transfer.window.isStopped)
            request.refusePreparation(transfer.refusal, at: start, cleanupTimeout: .seconds(5))
            guard case .offsetFailure(offset: 4, let error)? = transfer.window.selectedStopReason() else {
                return XCTFail("stopped for \(String(describing: transfer.window.selectedStopReason()))")
            }
            XCTAssertEqual(error as? SMBError, transfer.refusal.callerError as? SMBError)
            XCTAssertEqual(transfer.window.drainDeadline, time(drainDeadline))
            XCTAssertEqual(request.record.admissionRefusal?.operation, transfer.refusal.operation)
        }
    }

    // MARK: - A request that has its ticket and is taken back

    func testARequestThatWasNotSentIsTakenBackAfterItsRefund() throws {
        let transfer = Transfer(.read)
        let (request, ticket) = try transfer.queue(charge: 2)
        XCTAssertNil(request.retireUnsent(ticket, at: start), "the transfer goes on")
        XCTAssertNil(request.owner.retirementReceipt)
        assertHolders(of: request, ["slot", "result"])

        transfer.stop(at: start)
        let receipt = try XCTUnwrap(request.retireUnsent(ticket, at: start))
        XCTAssertEqual(request.owner.reservedCharge, 2, "what the session gives back")
        XCTAssertEqual(ticket.requestHandle.receiptSlot, receipt)
        XCTAssertEqual(receipt.identity, request.record.identity)
        assertHolders(of: request, ["slot", "refund"])
        assertRecord(
            of: request, caller: .noWireWork, send: .neverSubmitted, wire: .notApplicable,
            credit: .prepared(maximumCharge: 2, actualCharge: 2)
        )
        XCTAssertFalse(receipt.isComplete || request.record.isReclaimable)
        XCTAssertNil(request.retireUnsent(ticket, at: start), "it is taken back once")
        XCTAssertEqual(ticket.requestHandle.receiptSlot, receipt)

        request.acknowledgeRefund(ticket, at: start)
        assertHolders(of: request, [])
        XCTAssertEqual(request.record.credit, .refunded)
        XCTAssertTrue(receipt.isComplete && request.record.isReclaimable && request.record.isWireWorkComplete)
    }

    func testTheSlotOfASelectedRequestStaysUntilTheSenderLoopReturnsIt() throws {
        for refundComesFirst in [true, false] {
            let transfer = Transfer(.read)
            let (request, ticket) = try transfer.queue()
            XCTAssertTrue(request.select(ticket))
            transfer.stop(at: start)
            let receipt = try XCTUnwrap(request.retireUnsent(ticket, at: start))
            assertHolders(of: request, ["sender loop", "slot", "refund"])
            if refundComesFirst {
                request.acknowledgeRefund(ticket, at: start)
                assertHolders(of: request, ["sender loop", "slot"])
            } else {
                request.returnSelection(ticket, at: start)
                assertHolders(of: request, ["slot", "refund"])
            }
            XCTAssertFalse(receipt.isComplete || request.record.isReclaimable || request.record.isWireWorkComplete)
            if refundComesFirst {
                request.returnSelection(ticket, at: start)
            } else {
                request.acknowledgeRefund(ticket, at: start)
            }
            assertHolders(of: request, [])
            XCTAssertTrue(receipt.isComplete && request.record.isReclaimable && request.record.isWireWorkComplete)
        }
    }

    func testARequestThatTheSenderLoopRejectedKeepsItsFirstEnd() throws {
        let transfer = Transfer(.read)
        let (request, ticket) = try transfer.queue()
        XCTAssertTrue(request.select(ticket))
        request.rejectBeforeCommit(caller: .localRefusal)
        request.rejectBeforeCommit(caller: .timedOut)
        XCTAssertEqual(request.record.caller, .localRefusal)
        XCTAssertEqual(request.record.send, .neverSubmitted)
        request.returnSelection(ticket, at: start)
        assertHolders(of: request, ["slot", "result"], "its transfer still has to take it back")
    }

    func testARequestOnTheWireOrWithItsResultIsNotTakenBack() throws {
        let transfer = Transfer(.read)
        let (failed, failedTicket) = try transfer.queue()
        XCTAssertTrue(failed.acceptFinal(connectionClosed, for: failedTicket, at: start))
        let (sending, sendingTicket) = try transfer.queue()
        XCTAssertTrue(sending.select(sendingTicket))
        sending.commitToWire(sendingTicket, messageId: 40, charge: 1)
        XCTAssertTrue(transfer.window.markSendStarted(sendingTicket))
        transfer.stop(at: start)
        for (request, ticket) in [(failed, failedTicket), (sending, sendingTicket)] {
            XCTAssertNil(request.retireUnsent(ticket, at: start))
            XCTAssertNil(request.owner.retirementReceipt)
            assertHolders(of: request, ["slot", "result"])
        }
    }

    // MARK: - The end of the session

    func testTheRequestsThatNobodyHoldsEndWithTheSession() throws {
        let transfer = Transfer(.read)
        let (sent, sentTicket) = try transfer.send()
        let (queued, queuedTicket) = try transfer.queue()
        let preparing = try transfer.prepare()
        preparing.startCreditWait()
        let requests = [sent, queued, preparing]

        for (request, ticket) in [(sent, sentTicket), (queued, queuedTicket)] {
            XCTAssertTrue(request.acceptFinal(connectionClosed, for: ticket, at: start))
        }
        transfer.closeSession()
        for request in requests { XCTAssertFalse(request.owner.slotReleased) }
        transfer.joinSession(at: start)
        for request in requests {
            assertHolders(of: request, [])
            XCTAssertTrue(request.record.isReclaimable)
        }
        XCTAssertEqual(requests.map(\.owner.deliveryState), [.discarded, .discarded, .notApplicable])
    }

    func testADeliveryThatEndedBeforeTheSessionKeepsItsOutcome() throws {
        let transfer = Transfer(.read)
        let (request, ticket) = try transfer.answer()
        XCTAssertNotNil(transfer.window.beginNextRetirement())
        request.beginDelivery(ticket)
        XCTAssertTrue(request.finishDelivery(ticket, advanceFrontier: true, outcome: .delivered))
        transfer.closeSession()
        transfer.joinSession(at: start)
        XCTAssertEqual(request.owner.deliveryState, .delivered)
    }

    /// The slot is gone after the join, so the end of the credit wait does not find the request any more.
    func testTheJoinEndsAPreparationThatWasRefusedDuringItsCreditWait() throws {
        let transfer = Transfer(.read)
        let request = try transfer.prepare()
        request.startCreditWait()
        request.refusePreparation(transfer.refusal, at: start, cleanupTimeout: .seconds(5))
        let receipt = try XCTUnwrap(request.owner.retirementReceipt)
        transfer.closeSession()
        XCTAssertFalse(receipt.isComplete)
        transfer.joinSession(at: start)
        assertHolders(of: request, [])
        XCTAssertTrue(receipt.isComplete && request.record.isReclaimable)
        XCTAssertNil(transfer.table.transferRequest(preparing: request.owner.handle.key.slotIndex, in: transfer.window))
    }

    func testWhatACallbackHoldsStaysUntilItReturnsEvenAfterTheJoin() throws {
        for joinComesFirst in [true, false] {
            for holder in ["decoder", "consumer"] {
                let transfer = Transfer(.read)
                let request: SMBTransferRequest
                let ticket: SMBTransferTicket
                let finish: () -> Bool
                if holder == "decoder" {
                    (request, ticket) = try transfer.send()
                    XCTAssertTrue(request.acceptFinal(.pendingReadDecode, for: ticket, at: nil))
                    XCTAssertTrue(request.beginDecode(ticket))
                    finish = { request.finishDecode(.success(payload: [1, 2, 3, 4]), for: ticket, at: nil) }
                } else {
                    (request, ticket) = try transfer.answer()
                    XCTAssertNotNil(transfer.window.beginNextRetirement())
                    request.beginDelivery(ticket)
                    finish = { request.finishDelivery(ticket, advanceFrontier: true, outcome: .delivered) }
                }

                transfer.closeSession()
                if joinComesFirst {
                    transfer.joinSession(at: start)
                    assertHolders(of: request, holder == "decoder" ? [holder, "slot", "result"] : [holder, "slot"])
                    XCTAssertFalse(request.record.isReclaimable)
                    XCTAssertTrue(finish(), holder)
                } else {
                    XCTAssertTrue(finish(), holder)
                    assertHolders(of: request, ["slot"], "the connection may still use it")
                    transfer.joinSession(at: start)
                }
                assertHolders(of: request, [], holder)
                XCTAssertEqual(request.owner.deliveryState, .discarded, holder)
                XCTAssertEqual(transfer.window.retireFrontier, 0, holder)
                XCTAssertTrue(request.record.isReclaimable, holder)
            }
        }
    }

    func testASupplierThatReturnsAfterTheJoinEndsItsPreparation() throws {
        let transfer = Transfer(.write)
        let request = try transfer.prepare(supplierOwned: true)
        transfer.closeSession()
        transfer.joinSession(at: start)
        assertHolders(of: request, ["supplier", "slot", "result"])
        request.supplierReturned()
        request.revokePreparation(at: start)
        assertHolders(of: request, [])
        XCTAssertTrue(request.record.isReclaimable)
    }

    /// Not an order of the product: the session joins its sender loop and its refunds before it sends the join. If it ever stopped
    /// waiting for them, the slot and the receipt would still wait for the refund.
    func testARefundThatReportsAfterTheJoinReleasesTheSlot() throws {
        for isSelected in [false, true] {
            let transfer = Transfer(.read)
            let (request, ticket) = try transfer.queue()
            if isSelected { XCTAssertTrue(request.select(ticket)) }
            transfer.stop(at: start)
            let receipt = try XCTUnwrap(request.retireUnsent(ticket, at: start))
            transfer.closeSession()
            transfer.joinSession(at: start)
            assertHolders(of: request, ["slot"])
            XCTAssertFalse(receipt.isComplete || request.record.isReclaimable)
            request.acknowledgeRefund(ticket, at: start)
            assertHolders(of: request, [])
            XCTAssertEqual(request.record.credit, .discardedOnTerminal)
            XCTAssertTrue(receipt.isComplete && request.record.isReclaimable)
        }
    }

    // MARK: - Looking a request up

    func testOnlyTheRequestsOfTheTransferAreFound() throws {
        let transfer = Transfer(.read)
        let (request, ticket) = try transfer.queue()
        XCTAssertTrue(transfer.table.transferRequest(for: ticket)?.record === request.record)
        XCTAssertTrue(transfer.table.transferRequest(for: request.record.identity)?.record === request.record)
        XCTAssertNil(transfer.table.transferRequest(preparing: ticket.slotIndex, in: transfer.window), "it has its ticket")
        let preparing = try transfer.prepare()
        XCTAssertEqual(
            Set(transfer.table.transferRequests(of: transfer.window).map(\.record.identity)),
            [request.record.identity, preparing.record.identity]
        )
        XCTAssertTrue(transfer.table.transferRequests(of: Transfer(.read).window).isEmpty)

        let ordinary = transfer.makeRecord(sequence: 90, operationDeadline: nil, owner: nil)
        transfer.table.insert(ordinary)
        XCTAssertNil(transfer.table.transferRequest(for: ordinary.identity))
        XCTAssertEqual(transfer.table.transferRequests(of: transfer.window).count, 2)
    }

    func testARefusalCoversTheRequestsOfItsTree() throws {
        let transfer = Transfer(.read)
        let request = try transfer.prepare()
        XCTAssertTrue(request.isCovered(by: .tree(transfer.tree)))
        XCTAssertFalse(request.isCovered(by: .tree(Transfer(.read).tree)))
    }

    // MARK: - Helpers

    private let connectionClosed = SMBTransferFinalResult.failure(error: SMBTransportError.connectionClosed, isSessionFatal: true)

    private func time(_ seconds: Int) -> ContinuousClock.Instant { start.advanced(by: .seconds(seconds)) }

    /// The window has its own account of who holds the slot, so it is compared with the request's.
    private func assertHolders(
        of request: SMBTransferRequest,
        _ expected: [String],
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(request.holders, expected, message, file: file, line: line)
        let slot = request.owner.window.slotSnapshotForTesting(request.owner.handle.key.slotIndex)
        XCTAssertEqual(slot?.externalOwner, request.owner.hasExternalOwner, "the holder that the window knows", file: file, line: line)
        XCTAssertEqual(slot?.phase == "vacant", request.owner.slotReleased, "the slot is \(slot?.phase ?? "missing")", file: file, line: line)
    }

    private func assertRecord(
        of request: SMBTransferRequest,
        caller: SMBRequestCallerState,
        send: SMBRequestSendState,
        wire: SMBRequestWireState,
        credit: SMBRequestCreditState,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(request.record.caller, caller, file: file, line: line)
        XCTAssertEqual(request.record.send, send, file: file, line: line)
        XCTAssertEqual(request.record.wire, wire, file: file, line: line)
        XCTAssertEqual(request.record.credit, credit, file: file, line: line)
    }
}

private extension SMBTransferRequest {
    /// What still keeps the request.
    var holders: [String] {
        [
            (owner.supplierOwned, "supplier"),
            (owner.decodeOwned, "decoder"),
            (owner.deliveryOwned, "consumer"),
            (owner.selectedPrecommitOwned, "sender loop"),
            (owner.reservationPending, "credit wait"),
            (!owner.slotReleased, "slot"),
            (owner.deliveryUnresolved && !owner.deliveryOwned, "result"),
            (record.creditRefundPending, "refund")
        ].filter(\.0).map(\.1)
    }
}

/// A transfer without its session. Each request asks for 4 bytes.
private final class Transfer {
    let window: SMBTransferWindow
    let tree = SMBTreeIdentity(sessionInstance: UUID(), generation: 1, treeId: 3, incarnationSequence: 1)
    var table = SMBWireRequestTable()

    init(_ direction: SMBTransferDirection) {
        window = SMBTransferWindow(transferIdentifier: 7, direction: direction)
    }

    var refusal: SMBTransferAdmissionRefusal {
        SMBTransferAdmissionRefusal(
            scope: .tree(tree),
            operation: "READ",
            callerError: SMBError.treeUnavailable(treeId: tree.treeId, operation: "READ")
        )
    }

    func prepare(supplierOwned: Bool = false, operationDeadline: ContinuousClock.Instant? = nil) throws -> SMBTransferRequest {
        let sequence = UInt64(table.all.count + 1)
        let slotIndex = try XCTUnwrap(window.beginPreparing(
            candidateLength: 4,
            countsTowardWireDrain: false,
            requestIdentity: makeIdentity(sequence),
            externalOwner: supplierOwned
        ))
        let handle = SMBTransferRequestHandle(key: try XCTUnwrap(window.preparingRequestKey(slotIndex: slotIndex)))
        let owner = SMBTransferRequestOwner(handle: handle, window: window, supplierOwned: supplierOwned)
        table.insert(makeRecord(sequence: sequence, operationDeadline: operationDeadline, owner: owner))
        return try XCTUnwrap(table.transferRequest(preparing: slotIndex, in: window))
    }

    /// A request that waits in the send queue.
    func queue(charge: UInt16 = 1) throws -> (SMBTransferRequest, SMBTransferTicket) {
        let request = try prepare()
        request.startCreditWait()
        request.endCreditWait(charge: charge)
        return (request, try XCTUnwrap(request.issueTicket(messageID: 9, requestedLength: 4)))
    }

    func send() throws -> (SMBTransferRequest, SMBTransferTicket) {
        let (request, ticket) = try queue()
        XCTAssertTrue(request.select(ticket))
        request.commitToWire(ticket, messageId: 40, charge: 1)
        XCTAssertTrue(window.markSendStarted(ticket))
        XCTAssertTrue(request.finishSend(ticket, responseDeadline: nil, at: nil))
        XCTAssertTrue(window.markSendOwnerFinished(ticket, at: nil))
        return (request, ticket)
    }

    /// A request whose data waits for the consumer.
    func answer() throws -> (SMBTransferRequest, SMBTransferTicket) {
        let (request, ticket) = try send()
        XCTAssertTrue(request.acceptFinal(.success(payload: [1, 2, 3, 4]), for: ticket, at: nil))
        return (request, ticket)
    }

    func stop(at time: ContinuousClock.Instant) {
        window.stop(for: .callerCancelled, at: time, cleanupTimeout: .seconds(5))
    }

    func closeSession() {
        window.markTerminalClose()
    }

    /// Every task of the session has ended.
    func joinSession(at time: ContinuousClock.Instant) {
        window.markTerminalSendOwnersJoined(at: time)
        let requests = table.transferRequests(of: window)
        for request in requests {
            request.record.settleAfterTerminalJoin(SMBTransportError.connectionClosed)
            request.settleAfterTerminalJoin()
        }
        window.reclaimSlotsAfterTerminalJoin()
        for request in requests { request.slotsReclaimedAfterTerminalJoin() }
    }

    func makeRecord(
        sequence: UInt64,
        operationDeadline: ContinuousClock.Instant?,
        owner: SMBTransferRequestOwner?
    ) -> SMBWireRequest {
        SMBWireRequest(
            identity: makeIdentity(sequence),
            command: window.direction.command,
            label: "transfer response",
            sessionId: 1,
            treeId: tree.treeId,
            fileId: nil,
            cleanupKey: nil,
            treeIdentity: tree,
            cleanupTreeIdentity: nil,
            cleanupDeadlines: nil,
            creditCancellationToken: nil,
            maximumCreditCharge: 2,
            longPoll: false,
            requestTimeoutPolicy: .eligible,
            responseProtectionPolicy: .sessionDefault,
            operationDeadline: operationDeadline,
            transferOwner: owner
        )
    }

    private func makeIdentity(_ sequence: UInt64) -> SMBRequestIdentity {
        SMBRequestIdentity(sessionInstance: tree.sessionInstance, generation: 1, requestSequence: sequence)
    }
}
