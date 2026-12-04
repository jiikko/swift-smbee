import XCTest
@testable import SMBee

final class SMBCreditWindowTests: SMBeeTestCase, SMBeeTestHelpers {
    func testSMB2CreditWindowWaitsForGrant() async throws {
        let window = SMB2CreditWindow(initialCredits: 1, diagnosticSessionId: "test")

        let firstReserve = try await window.reserve(charge: 1)
        XCTAssertEqual(firstReserve, 0)
        let task = Task {
            try await window.reserve(charge: 2)
        }
        while await window.pendingWaiterCount == 0 {
            await Task.yield()
        }
        let balanceBeforeGrant = await window.balance
        XCTAssertEqual(balanceBeforeGrant, 0)

        let firstGrant = await window.grant(1)
        XCTAssertEqual(firstGrant, 1)
        await Task.yield()
        let balanceAfterPartialGrant = await window.balance
        XCTAssertEqual(balanceAfterPartialGrant, 1)

        let secondGrant = await window.grant(1)
        XCTAssertEqual(secondGrant, 0)
        let balanceAfterReserve = try await task.value
        XCTAssertEqual(balanceAfterReserve, 0)
        let finalBalance = await window.balance
        XCTAssertEqual(finalBalance, 0)
    }

    func testSMB2CreditWindowAccountsForChargeTwoGrant() async throws {
        let window = SMB2CreditWindow(initialCredits: 1, diagnosticSessionId: "test")

        let parked = Task { try await window.reserve(charge: 2) }
        while await window.pendingWaiterCount == 0 {
            await Task.yield()
        }
        let balanceBeforeGrant = await window.balance
        XCTAssertEqual(balanceBeforeGrant, 1)

        let balanceAfterGrant = await window.grant(2)
        XCTAssertEqual(balanceAfterGrant, 1)
        let parkedBalance = try await parked.value
        XCTAssertEqual(parkedBalance, 1)
        let balanceAfterSecondReserve = try await window.reserve(charge: 1)
        XCTAssertEqual(balanceAfterSecondReserve, 0)
    }

    func testSMB2CreditWindowReserveIsCancellable() async throws {
        let window = SMB2CreditWindow(initialCredits: 0, diagnosticSessionId: "test")
        let task = Task {
            try await window.reserve(charge: 1)
        }
        while await window.pendingWaiterCount == 0 {
            await Task.yield()
        }
        task.cancel()
        do {
            _ = try await awaitWithTimeout("cancelled reserve") { try await task.value }
            XCTFail("cancelled reserve unexpectedly returned")
        } catch is CancellationError {
        }
        let waiters = await window.pendingWaiterCount
        XCTAssertEqual(waiters, 0)
    }

    func testSMB2CreditWindowFailAllWaitersDrainsParkedReserves() async throws {
        let window = SMB2CreditWindow(initialCredits: 0, diagnosticSessionId: "test")
        let task = Task {
            try await window.reserve(charge: 1)
        }
        while await window.pendingWaiterCount == 0 {
            await Task.yield()
        }
        await window.failAllWaiters(SMBTransportError.connectionClosed)
        do {
            _ = try await awaitWithTimeout("drained reserve") { try await task.value }
            XCTFail("drained reserve unexpectedly returned")
        } catch let error as SMBTransportError {
            XCTAssertEqual(error, .connectionClosed)
        }
        let waiters = await window.pendingWaiterCount
        XCTAssertEqual(waiters, 0)

        do {
            _ = try await window.reserve(charge: 1)
            XCTFail("reserve unexpectedly succeeded after failure")
        } catch let error as SMBTransportError {
            XCTAssertEqual(error, .connectionClosed)
        }
        let balance = await window.balance
        XCTAssertEqual(balance, 0)
        _ = await window.grant(10)
        let balanceAfterGrant = await window.balance
        XCTAssertEqual(balanceAfterGrant, 0)
        _ = await window.refund(charge: 1)
        let balanceAfterRefund = await window.balance
        XCTAssertEqual(balanceAfterRefund, 0)

        await window.failAllWaiters(SMBTransportError.connectionClosed)
    }

    func testSMB2CreditWindowResetReactivatesWindowAndOldFailureCanWinRace() async throws {
        let window = SMB2CreditWindow(initialCredits: 0, diagnosticSessionId: "test")
        let parked = Task { try await window.reserve(charge: 1) }
        while await window.pendingWaiterCount == 0 { await Task.yield() }

        await window.failAllWaiters(SMBTransportError.connectionClosed)
        _ = try? await parked.value
        await window.reset(initialCredits: 2)
        let reserveAfterReset = try await window.reserve(charge: 1)
        XCTAssertEqual(reserveAfterReset, 1)

        // The window does not identify connection generations: a delayed old event
        // transitions the reset window back to failed, as specified.
        await window.failAllWaiters(SMBTransportError.connectionClosed)
        do {
            _ = try await window.reserve(charge: 1)
            XCTFail("reserve unexpectedly succeeded after delayed failure")
        } catch is SMBTransportError {
        }
    }

    func testSMB2CreditWindowDoesNotConsumeZeroChargeRequests() async throws {
        let window = SMB2CreditWindow(initialCredits: 1, diagnosticSessionId: "test")

        let reserve = try await window.reserve(charge: 0)
        XCTAssertEqual(reserve, 1)
        let balance = await window.balance
        XCTAssertEqual(balance, 1)
        let refund = await window.refund(charge: 0)
        XCTAssertEqual(refund, 1)
        let grant = await window.grant(2)
        XCTAssertEqual(grant, 3)
    }

    func testWriteChunkRangesCoverBoundarySizes() throws {
        let chunkSize = 4
        let cases: [(Int, [Range<Int>])] = [
            (0, []),
            (chunkSize - 1, [0..<3]),
            (chunkSize, [0..<4]),
            (chunkSize + 1, [0..<4, 4..<5]),
            (chunkSize * 2 + 1, [0..<4, 4..<8, 8..<9])
        ]

        for (dataCount, expectedRanges) in cases {
            var cursor = 0
            var ranges: [Range<Int>] = []
            while let range = try SMBChunkedTransfer.nextWriteRange(
                cursor: cursor,
                dataCount: dataCount,
                chunkSize: chunkSize
            ) {
                ranges.append(range)
                cursor = range.upperBound
            }

            XCTAssertEqual(ranges.map { "\($0.lowerBound)..<\($0.upperBound)" }, expectedRanges.map { "\($0.lowerBound)..<\($0.upperBound)" })
            XCTAssertEqual(cursor, dataCount)
        }
    }

    func testTransferChunkSizeRespectsNegotiatedLimitsAndTransformOverhead() {
        XCTAssertEqual(
            SMBTransferLimits.negotiatedChunkSize(localLimit: 64 * 1024, negotiatedLimit: 1_048_576),
            64 * 1024
        )
        XCTAssertEqual(
            SMBTransferLimits.negotiatedChunkSize(localLimit: 64 * 1024, negotiatedLimit: 32 * 1024),
            32 * 1024
        )
        XCTAssertEqual(
            SMBTransferLimits.negotiatedChunkSize(
                localLimit: 64 * 1024,
                negotiatedLimit: UInt32(SMB3TransformHeader.encodedSize + 4096),
                transformOverhead: SMB3TransformHeader.encodedSize
            ),
            4096
        )
        XCTAssertEqual(
            SMBTransferLimits.negotiatedChunkSize(
                localLimit: 64 * 1024,
                negotiatedLimit: UInt32(SMB3TransformHeader.encodedSize),
                transformOverhead: SMB3TransformHeader.encodedSize
            ),
            1
        )
        XCTAssertEqual(
            SMBTransferLimits.creditWindowChunkSize(
                localLimit: 512 * 1024,
                negotiatedLimit: 1_048_576,
                availableCredits: 2
            ),
            128 * 1024
        )
        XCTAssertEqual(
            SMBTransferLimits.creditWindowChunkSize(
                localLimit: 512 * 1024,
                negotiatedLimit: 1_048_576,
                transformOverhead: SMB3TransformHeader.encodedSize,
                availableCredits: 1
            ),
            64 * 1024
        )
        XCTAssertEqual(
            SMBTransferLimits.creditWindowChunkSize(
                localLimit: 512 * 1024,
                negotiatedLimit: 1_048_576,
                availableCredits: 0
            ),
            64 * 1024
        )
    }

    func testCreditRequestGrowsWindowTowardTarget() {
        XCTAssertEqual(SMB2Credit.creditRequest(balance: 1, charge: 1, target: 256), 255)
        XCTAssertEqual(SMB2Credit.creditRequest(balance: 256, charge: 1, target: 256), 1)
        XCTAssertEqual(SMB2Credit.creditRequest(balance: 300, charge: 16, target: 256), 16)
        XCTAssertEqual(SMB2Credit.creditRequest(balance: 1, charge: 16, target: 256), 255)
    }

    func testCreditWindowChunkSizeExpandsWithGrantedCredits() {
        XCTAssertEqual(
            SMBTransferLimits.creditWindowChunkSize(
                localLimit: 1_048_576,
                negotiatedLimit: 1_048_576,
                availableCredits: 1
            ),
            64 * 1024
        )
        XCTAssertEqual(
            SMBTransferLimits.creditWindowChunkSize(
                localLimit: 1_048_576,
                negotiatedLimit: 1_048_576,
                availableCredits: 16
            ),
            1_048_576
        )
    }
}
