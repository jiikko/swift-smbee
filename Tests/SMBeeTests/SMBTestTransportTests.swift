import XCTest
@testable import SMBee

final class SMBTestTransportTests: SMBeeTestCase, SMBeeTestHelpers {
    func testTransportCancellationPropagatesCancellationError() async {
        let transport = BlockingReceiveTransport()
        let task = Task {
            try await transport.receive(maxLength: 1)
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
    }

    func testCancellingBlockedSendDoesNotCancelSharedSessionSendTask() async throws {
        let transport = BlockingSendTransport(inbound: [])
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            initialCredits: 2
        )

        let request = Task { try await session.echo() }
        for _ in 0..<100 where !transport.isSendStarted {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertTrue(transport.isSendStarted)

        request.cancel()
        XCTAssertTrue(transport.outbound.isEmpty, "cancel while transport.send is blocked must not emit a frame")
        do {
            try await awaitWithTimeout("cancelled blocked send") { try await request.value }
            XCTFail("expected CancellationError")
        } catch is CancellationError {
        }
        XCTAssertFalse(transport.didObserveSendCancellation)

        transport.releaseBlockedSend()
        for _ in 0..<100 where transport.outbound.isEmpty {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertFalse(transport.didObserveSendCancellation)

        var outboundFrames: [[UInt8]] = []
        for _ in 0..<100 {
            outboundFrames = try unframed(transport.outbound)
            if outboundFrames.count >= 2 { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertGreaterThanOrEqual(outboundFrames.count, 2)
        let requestHeader = try SMB2Header.decode(outboundFrames[0])
        let cancelHeader = try SMB2Header.decode(outboundFrames[1])
        XCTAssertEqual(requestHeader.command, SMB2Commands.echo)
        XCTAssertEqual(cancelHeader.command, SMB2Commands.cancel)
        XCTAssertEqual(cancelHeader.messageId, requestHeader.messageId)

        // Let the cancelled request's response drain, then satisfy the next request.
        transport.appendInbound(try framed([
            try smb2EchoResponse(messageId: requestHeader.messageId),
            try smb2EchoResponse(messageId: requestHeader.messageId + 1)
        ]))

        try await session.echo()
        XCTAssertFalse(transport.didObserveSendCancellation)
    }

    func testInMemoryTransportSupportsConcurrentSendAndReceive() async throws {
        let bytes = Array(UInt8(0)..<UInt8(128))
        let transport = InMemoryTransport(inbound: bytes, mode: .eofWhenDrained)

        async let sent: Void = withThrowingTaskGroup(of: Void.self) { group in
            for byte in bytes {
                group.addTask { try await transport.send([byte]) }
            }
            try await group.waitForAll()
        }
        async let received: [UInt8] = withThrowingTaskGroup(of: UInt8.self, returning: [UInt8].self) { group in
            for _ in bytes {
                group.addTask { try await transport.receive(maxLength: 1).first! }
            }
            var result: [UInt8] = []
            for try await byte in group {
                result.append(byte)
            }
            return result
        }

        try await sent
        let receivedBytes = try await received
        XCTAssertEqual(transport.outbound.sorted(), bytes)
        XCTAssertEqual(receivedBytes.sorted(), bytes)
    }

    func testInMemorySendGateReleasesAllResponsesForTheMatchingRequest() async throws {
        let firstId: UInt64 = 10
        let secondId: UInt64 = 11
        var final = try SMB2Header.asyncHeader(
            command: SMB2Commands.echo,
            credits: 0,
            messageId: firstId,
            asyncId: 0x1234
        ).encode()
        final.append(contentsOf: [4, 0, 0, 0])
        let transport = InMemoryTransport(inbound: try framed([
            try smb2AsyncPendingResponse(
                command: SMB2Commands.echo,
                messageId: firstId,
                asyncId: 0x1234,
                credits: 1
            ),
            final,
            try smb2EchoResponse(messageId: secondId)
        ]))
        defer { transport.close() }

        try await transport.send(try DirectTCPFraming.frame(
            SMB2Header(command: SMB2Commands.echo, messageId: firstId).encode()
        ))
        let interim = try await transport.receive(maxLength: 4096)
        XCTAssertEqual(try SMB2Header.decode(Array(interim.dropFirst(4))).messageId, firstId)
        let asyncFinal = try await awaitWithTimeout(seconds: 0.5, "same-request async final released") {
            try await transport.receive(maxLength: 4096)
        }
        let finalHeader = try SMB2Header.decode(Array(asyncFinal.dropFirst(4)))
        XCTAssertEqual(finalHeader.messageId, firstId)
        XCTAssertEqual(finalHeader.credits, 0)

        try await transport.send(try DirectTCPFraming.frame(
            SMB2Header(command: SMB2Commands.echo, messageId: secondId).encode()
        ))
        let secondResponse = try await transport.receive(maxLength: 4096)
        XCTAssertEqual(try SMB2Header.decode(Array(secondResponse.dropFirst(4))).messageId, secondId)
    }

    func testInMemorySendGateRejectsUnmatchedCommandAndExtraSend() async throws {
        let transport = InMemoryTransport(inbound: try framed([smb2EchoResponse(messageId: 20)]))
        defer { transport.close() }

        do {
            let wrongCommand = try SMB2Header(command: SMB2Commands.read, messageId: 20).encode()
            try await transport.send(try DirectTCPFraming.frame(wrongCommand))
            XCTFail("a response for ECHO must not be unlocked by READ with the same MessageId")
        } catch SMBCodecError.invalidValue(let message) {
            XCTAssertTrue(message.contains("unexpected SMB request"), message)
        }
        XCTAssertTrue(transport.outbound.isEmpty)

        let matchingRequest = try SMB2Header(command: SMB2Commands.echo, messageId: 20).encode()
        try await transport.send(try DirectTCPFraming.frame(matchingRequest))
        let response = try await transport.receive(maxLength: 4096)
        XCTAssertEqual(try SMB2Header.decode(Array(response.dropFirst(4))).messageId, 20)

        do {
            let extraRequest = try SMB2Header(command: SMB2Commands.echo, messageId: 21).encode()
            try await transport.send(try DirectTCPFraming.frame(extraRequest))
            XCTFail("the fixture must reject a send after all configured responses are consumed")
        } catch SMBCodecError.invalidValue(let message) {
            XCTAssertTrue(message.contains("unexpected SMB request"), message)
        }
    }

    func testInMemorySendGateClassifiesEncryptedRequestsAndCANCELDoesNotUnlockResponses() async throws {
        let echo42 = try SMBWireRequestDescriptor(packet: SMB2Header(
            command: SMB2Commands.echo,
            messageId: 42
        ).encode())
        let cancel42 = try SMBWireRequestDescriptor(packet: SMB2Header(
            command: SMB2Commands.cancel,
            messageId: 42
        ).encode())
        let echo43 = try SMBWireRequestDescriptor(packet: SMB2Header(
            command: SMB2Commands.echo,
            messageId: 43
        ).encode())
        let decoder: SMBWireRequestDecoder = { packet in
            guard packet.starts(with: SMB3TransformHeader.protocolId), let marker = packet.last else {
                return try SMBWireRequestDescriptor(packet: packet)
            }
            switch marker {
            case 0x42: return echo42
            case 0xc0: return cancel42
            case 0x43: return echo43
            default: throw SMBCodecError.invalidValue("unknown encrypted test request marker")
            }
        }
        let transport = InMemoryTransport(
            inbound: try framed([
                try smb2EchoResponse(messageId: 42),
                try smb2EchoResponse(messageId: 43)
            ]),
            mode: .sendGatedWaitUntilClosed,
            responseIdentityOverrides: nil,
            allowedUnansweredRequests: [],
            requestDecoder: decoder
        )
        defer { transport.close() }
        func encryptedRequest(_ marker: UInt8) throws -> [UInt8] {
            try DirectTCPFraming.frame(SMB3TransformHeader.protocolId + [marker])
        }

        try await transport.send(encryptedRequest(0x42))
        let firstResponse = try await transport.receive(maxLength: 4096)
        XCTAssertEqual(try SMB2Header.decode(Array(firstResponse.dropFirst(4))).messageId, 42)

        let waitingReceive = Task { try await transport.receive(maxLength: 4096) }
        try await awaitWithTimeout("receive waits for request 43") {
            while !transport.hasPendingReceiveForTesting { await Task.yield() }
        }
        try await transport.send(encryptedRequest(0xc0))
        XCTAssertTrue(transport.hasPendingReceiveForTesting, "encrypted CANCEL must not release an unrelated response")

        try await transport.send(encryptedRequest(0x43))
        let secondResponse = try await awaitWithTimeout(seconds: 0.5, "request 43 response released") {
            try await waitingReceive.value
        }
        XCTAssertEqual(try SMB2Header.decode(Array(secondResponse.dropFirst(4))).messageId, 43)

        do {
            try await transport.send(encryptedRequest(0x44))
            XCTFail("unexpected encrypted request should fail the scripted fixture")
        } catch SMBCodecError.invalidValue(let message) {
            XCTAssertTrue(message.contains("unknown encrypted test request marker"))
        }
    }

    func testVNITransportReceiveTokensAndTerminalClose() async throws {
        let response = try framed([
            try smb2EchoResponse(messageId: 0),
            try smb2EchoResponse(messageId: 1)
        ])
        let transport = SMBValidateNegotiateScriptTransport(inbound: response)
        try await transport.connect(host: "server", port: 445)

        let first = Task { try await transport.receive(maxLength: 4096) }
        try await awaitWithTimeout("first scripted receive registers") {
            while transport.pendingReceiveTokenForTesting == nil { await Task.yield() }
        }
        let firstToken = try XCTUnwrap(transport.pendingReceiveTokenForTesting)
        do {
            _ = try await transport.receive(maxLength: 4096)
            XCTFail("a second concurrent receive must fail explicitly")
        } catch SMBCodecError.invalidValue(let message) {
            XCTAssertTrue(message.contains("concurrent receive"))
        }

        let request0 = try SMB2Header(command: SMB2Commands.echo, messageId: 0).encode()
        try await transport.send(try DirectTCPFraming.frame(request0))
        let firstResponse = try await first.value
        XCTAssertEqual(try SMB2Header.decode(Array(firstResponse.dropFirst(4))).messageId, 0)

        let second = Task { try await transport.receive(maxLength: 4096) }
        try await awaitWithTimeout("second scripted receive registers") {
            while transport.pendingReceiveTokenForTesting == nil { await Task.yield() }
        }
        let secondToken = try XCTUnwrap(transport.pendingReceiveTokenForTesting)
        XCTAssertNotEqual(firstToken, secondToken)
        transport.cancelPendingReceiveForTesting(token: firstToken)
        XCTAssertTrue(transport.hasPendingReceiveForTesting, "an old cancellation token must leave the current receive alone")

        let request1 = try SMB2Header(command: SMB2Commands.echo, messageId: 1).encode()
        try await transport.send(try DirectTCPFraming.frame(request1))
        let secondResponse = try await second.value
        XCTAssertEqual(try SMB2Header.decode(Array(secondResponse.dropFirst(4))).messageId, 1)

        let pendingAfterAllScripts = Task { try await transport.receive(maxLength: 4096) }
        try await awaitWithTimeout("drained scripted receive registers") {
            while transport.pendingReceiveTokenForTesting == nil { await Task.yield() }
        }
        transport.close()
        do {
            _ = try await pendingAfterAllScripts.value
            XCTFail("close should finish an already registered receive with an error")
        } catch SMBTransportError.connectionClosed {
        }
        do {
            try await transport.connect(host: "server", port: 445)
            XCTFail("connect after close must fail")
        } catch SMBTransportError.connectionClosed {
        }
        do {
            try await transport.send(try DirectTCPFraming.frame(
                SMB2Header(command: SMB2Commands.echo, messageId: 2).encode()
            ))
            XCTFail("send after close must fail")
        } catch SMBTransportError.connectionClosed {
        }
        do {
            _ = try await transport.receive(maxLength: 16)
            XCTFail("receive after close must fail")
        } catch SMBTransportError.connectionClosed {
        }
    }

    func testVNITransportRechecksCancellationAtReceiveRegistration() async throws {
        let gate = SMBReceiveRegistrationGate()
        let transport = SMBValidateNegotiateScriptTransport(
            inbound: [],
            beforeReceiveRegistration: { gate.blockBeforeRegistration() }
        )
        let entered = Task.detached { gate.waitUntilEntered() }
        let receive = Task { try await transport.receive(maxLength: 256) }
        defer { gate.release(); transport.close() }
        try await awaitWithTimeout("receive reached registration gate") { await entered.value }

        receive.cancel()
        gate.release()
        do {
            _ = try await awaitWithTimeout(seconds: 0.5, "cancel-before-registration is observed") { try await receive.value }
            XCTFail("cancelled receive should not register after its cancellation handler has already run")
        } catch is CancellationError {
        }
        XCTAssertFalse(transport.hasPendingReceiveForTesting)
    }

    func testVNITransportRejectsUnexpectedRequestIdentity() async throws {
        let transport = SMBValidateNegotiateScriptTransport(
            inbound: try framed([smb2EchoResponse(messageId: 0)])
        )
        try await transport.connect(host: "server", port: 445)
        let wrongCommand = try SMB2Header(command: SMB2Commands.read, messageId: 0).encode()
        do {
            try await transport.send(try DirectTCPFraming.frame(wrongCommand))
            XCTFail("a response for ECHO must not be unlocked by READ with the same MessageId")
        } catch SMBCodecError.invalidValue(let message) {
            XCTAssertTrue(message.contains("unexpected SMB request"), message)
        }
        XCTAssertTrue(transport.outbound.isEmpty)

        let matchingRequest = try SMB2Header(command: SMB2Commands.echo, messageId: 0).encode()
        try await transport.send(try DirectTCPFraming.frame(matchingRequest))
        let matchingResponse = try await transport.receive(maxLength: 4096)
        XCTAssertEqual(try SMB2Header.decode(Array(matchingResponse.dropFirst(4))).messageId, 0)
        let matchedOutbound = transport.outbound

        let wrongRequest = try SMB2Header(command: SMB2Commands.echo, messageId: 1).encode()
        do {
            try await transport.send(try DirectTCPFraming.frame(wrongRequest))
            XCTFail("a response for another MessageId must not be unlocked by this extra send")
        } catch SMBCodecError.invalidValue(let message) {
            XCTAssertTrue(message.contains("unexpected SMB request"), message)
        }
        XCTAssertEqual(transport.outbound, matchedOutbound)
        transport.close()
    }
}
