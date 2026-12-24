import XCTest
@testable import SMBee

final class SMBResponseValidatorTests: SMBeeTestCase {
    private typealias Change = (inout Exchange) -> Void

    func testAResponseThatDoesNotFitItsRequestIsRefused() throws {
        let mistakes: [(message: String, change: Change)] = [
            ("response correlation mismatch command=13/7", { $0.header.command = SMB2Commands.echo }),
            ("SMB response correlation mismatch session=8/9", { $0.header.sessionId = 8 }),
            ("SMB response correlation mismatch tree=6/7", { $0.header.treeId = 6 }),
            ("cleanup response correlation mismatch session=0/9", { $0.request = makeRequest(cleanup: .tree); $0.header.sessionId = 0 }),
            ("cleanup response correlation mismatch tree=0/7", { $0.request = makeRequest(cleanup: .file); $0.header.treeId = 0 }),
            ("async final AsyncId mismatch 5/no interim", { $0.makeAsync(5) }),
            ("async final AsyncId mismatch 5/4", { $0.request?.wire = .statusPending(asyncId: 4); $0.makeAsync(5) }),
            ("sync final response after async interim", { $0.request?.wire = .statusPending(asyncId: 4) }),
            ("missing ASYNC_COMMAND flag", { $0.header.status = SMB2Status.pending }),
            ("interim carries a zero AsyncId", {
                $0.makeAsync(5, status: SMB2Status.pending)
                $0.patch = { packet in packet.replaceSubrange(32..<40, with: repeatElement(0, count: 8)) }
            }),
            ("interim AsyncId mismatch 5/4", {
                $0.request?.wire = .statusPending(asyncId: 4)
                $0.makeAsync(5, status: SMB2Status.pending)
            }),
            ("too many SMB2 STATUS_PENDING", { $0.request?.interimCount = 16; $0.makeAsync(5, status: SMB2Status.pending) }),
            ("too many SMB2 cleanup CLOSE STATUS_PENDING", {
                $0.request = makeRequest(cleanup: .file)
                $0.request?.interimCount = 16
                $0.makeAsync(5, status: SMB2Status.pending)
            }),
            ("duplicate or post-final", { $0.earlierInCompound = SMBResponseProgress(interimCount: 0, finalSeen: true) }),
            ("transform inner session id mismatch 9/8", { $0.transformSessionId = 8 })
        ]
        for (message, change) in mistakes {
            var exchange = Exchange()
            XCTAssertEqual(try exchange.outcome(), "final")
            change(&exchange)
            assertRefused(exchange, message)
        }
    }

    func testARequestThatIsNotACleanupTakesZeroIdsAndAWatchTakesAnyNumberOfInterims() throws {
        var zero = Exchange()
        zero.header.sessionId = 0
        zero.header.treeId = 0
        XCTAssertEqual(try zero.outcome(), "final")

        for (isWatch, earlierInterims) in [(false, 15), (true, 16)] {
            var exchange = Exchange()
            exchange.request = makeRequest(longPoll: isWatch)
            exchange.request?.interimCount = earlierInterims
            exchange.makeAsync(5, status: SMB2Status.pending)
            XCTAssertEqual(try exchange.outcome(), "interim 5 \(earlierInterims + 1)")
        }
    }

    func testAResponseWithoutTheProtectionThatItNeedsIsRefused() throws {
        let cases: [(message: String, change: Change)] = [
            ("missing required signature", { $0.request = makeRequest(policy: .signatureOrAEADRequired) }),
            ("missing required signature", { $0.security.signingRequired = true }),
            ("signature verification failed", { $0.signature = .wrong }),
            ("without SMB2_FLAGS_SERVER_TO_REDIR", { $0.signature = .valid; $0.header.flags = 0 })
        ]
        for (message, change) in cases {
            var exchange = Exchange(security: signing)
            XCTAssertEqual(try exchange.outcome(), "final")
            change(&exchange)
            assertRefused(exchange, message)

            exchange.makeAsync(5, status: SMB2Status.pending)
            XCTAssertEqual(try exchange.outcome(), "interim 5 1", "an interim needs no signature")
        }

        var encrypted = Exchange()
        XCTAssertEqual(try encrypted.outcome(), "final")
        for otherRequest in [makeRequest(generation: 2, policy: .encryptedRequest), makeRequest(policy: .encryptedRequest, isSent: false)] {
            encrypted.request = otherRequest
            XCTAssertEqual(try encrypted.outcome(), "ignored")
        }
        encrypted.request = makeRequest(policy: .encryptedRequest)
        assertRefused(encrypted, "plaintext SMB response to an encrypted request")
        encrypted.transformSessionId = encrypted.header.sessionId
        XCTAssertEqual(try encrypted.outcome(), "final")
    }

    /// Dropping such a frame before its signature is checked would hide that somebody writes to the connection.
    func testAFrameForNoOpenRequestIsDroppedAfterItsSignatureIsChecked() throws {
        let cases: [(name: String, change: Change)] = [
            ("no request", { $0.request = nil }),
            ("not sent yet", { $0.request = makeRequest(isSent: false) }),
            ("another connection", { $0.request = makeRequest(generation: 2) })
        ]
        for (name, change) in cases {
            var exchange = Exchange(security: signing, signature: .valid)
            change(&exchange)
            XCTAssertEqual(try exchange.outcome(), "ignored", name)
            exchange.signature = .wrong
            assertRefused(exchange, "signature verification failed", name)
        }
    }

    func testANotificationAndAFrameForAFinishedRequestAreDroppedWithAnySignature() throws {
        let cases: [(name: String, change: Change)] = [
            ("oplock break", { $0.header.command = SMB2Commands.oplockBreak }),
            ("notification", { $0.header.messageId = UInt64.max }),
            ("finished request", { $0.request?.wire = .finalAccepted })
        ]
        for (name, change) in cases {
            var exchange = Exchange(security: signing, signature: .wrong)
            change(&exchange)
            XCTAssertEqual(try exchange.outcome(), "ignored", name)
            exchange.transformSessionId = 8
            assertRefused(exchange, "transform inner session id mismatch", name)
        }
    }

    /// Every NextCommand here leads to bytes that read as a header, or past the end.
    func testAMalformedCompoundIsRefusedAfterTheHeadersBeforeTheMistakeWereReported() throws {
        func zeros(_ count: Int) -> [UInt8] { [UInt8](repeating: 0, count: count) }
        let first = SMB2Header(command: SMB2Commands.flush, nextCommand: 72, messageId: 1)
        let third = try SMB2Header(command: SMB2Commands.flush, messageId: 3).encode()
        let compounds: [(name: String, nextCommand: UInt32, signature: [UInt8], afterSecondHeader: [UInt8], isValid: Bool)] = [
            ("in order", 72, zeros(16), zeros(8) + third, true),
            ("into its own header", 56, zeros(8) + third.prefix(8), Array(third.dropFirst(8)), false),
            ("unaligned", 68, zeros(16), zeros(4) + third, false),
            ("past the end", 80, zeros(16), zeros(8) + third, false)
        ]
        for (name, nextCommand, signature, afterSecondHeader, isValid) in compounds {
            let second = SMB2Header(command: SMB2Commands.flush, nextCommand: nextCommand, messageId: 2, signature: signature)
            let bytes = try first.encode() + zeros(8) + second.encode() + afterSecondHeader
            var reported: [UInt64] = []
            let split = {
                try SMBResponseValidator.split(
                    SMBReceivedFrame(bytes: bytes, transformSessionId: 9, generation: 1),
                    firstHeader: first,
                    onHeader: { reported.append($0.messageId) }
                )
            }
            if isValid {
                let parts = try split()
                XCTAssertEqual(parts.map(\.header.messageId), [1, 2, 3])
                XCTAssertEqual(parts.map(\.frame.bytes.count), [72, 72, 64])
                XCTAssertEqual(parts.map(\.frame.transformSessionId), [9, 9, 9])
                XCTAssertEqual(reported, [1, 2, 3])
            } else {
                XCTAssertThrowsError(try split(), name)
                XCTAssertEqual(reported, [1, 2], name)
            }
        }
    }

    private var signing: SMBSessionSecurityContext {
        SMBSessionSecurityContext(signingKey: signingKey, signingAlgorithm: .aesCMAC, signingRequired: false)
    }

    private func assertRefused(_ exchange: Exchange, _ message: String, _ name: String = "", line: UInt = #line) {
        XCTAssertThrowsError(try exchange.outcome(), "\(name) \(message)", line: line) { error in
            XCTAssertTrue("\(error)".contains(message), "\(name): \(error)", line: line)
        }
    }
}

private let signingKey = [UInt8](repeating: 0x81, count: 16)

/// A response to a FLUSH that fits its request.
private struct Exchange {
    enum Signature {
        case none, valid, wrong
    }

    var security = SMBSessionSecurityContext()
    var signature = Signature.none
    var header = SMB2Header(command: SMB2Commands.flush, flags: SMB2Flags.serverToRedir, messageId: 42, treeId: 7, sessionId: 9)
    var request: SMBWireRequest? = makeRequest()
    var earlierInCompound: SMBResponseProgress?
    var transformSessionId: UInt64 = 0
    var patch: (inout [UInt8]) -> Void = { _ in }

    mutating func makeAsync(_ asyncId: UInt64, status: UInt32 = SMB2Status.success) {
        header.flags |= SMB2Flags.asyncCommand
        header.asyncId = asyncId
        header.treeId = 0
        header.status = status
    }

    func outcome() throws -> String {
        var packet = try header.encode() + [4, 0, 0, 0]
        if signature != .none {
            let sender: SMBSessionSigningSender = header.flags & SMB2Flags.serverToRedir == 0 ? .client : .server
            packet = try signedTestPacket(packet, algorithm: .aesCMAC, key: signingKey, sender: sender)
            if signature == .wrong { packet[64] ^= 1 }
        }
        patch(&packet)
        var progress = earlierInCompound
        let effect = try SMBResponseValidator.validate(
            SMBReceivedFrame(bytes: packet, transformSessionId: transformSessionId, generation: 1),
            header: SMB2Header.decode(packet),
            expectation: request?.responseExpectation,
            compoundProgress: &progress,
            security: security,
            time: .production()
        )
        switch effect.kind {
        case .ignored: return "ignored"
        case .interim(let asyncId, let interimCount): return "interim \(asyncId) \(interimCount)"
        case .final: return "final"
        }
    }
}

private enum Cleanup {
    case file, tree
}

private func makeRequest(
    generation: UInt64 = 1,
    cleanup: Cleanup? = nil,
    longPoll: Bool = false,
    policy: SMBResponseProtectionPolicy = .sessionDefault,
    isSent: Bool = true
) -> SMBWireRequest {
    let session = UUID()
    let tree = SMBTreeIdentity(sessionInstance: session, generation: generation, treeId: 7, incarnationSequence: 1)
    let request = SMBWireRequest(
        identity: SMBRequestIdentity(sessionInstance: session, generation: generation, requestSequence: 1),
        command: SMB2Commands.flush,
        label: "FLUSH",
        sessionId: 9,
        treeId: 7,
        fileId: nil,
        cleanupKey: cleanup == .file ? SMBFileIdLedgerKey(bytes: [UInt8](repeating: 3, count: 16), treeIdentity: tree) : nil,
        treeIdentity: tree,
        cleanupTreeIdentity: cleanup == .tree ? tree : nil,
        cleanupDeadlines: nil,
        creditCancellationToken: nil,
        maximumCreditCharge: 1,
        longPoll: longPoll,
        requestTimeoutPolicy: .eligible,
        responseProtectionPolicy: policy,
        operationDeadline: nil
    )
    if isSent { request.commit(messageId: 42, charge: 1) }
    return request
}
