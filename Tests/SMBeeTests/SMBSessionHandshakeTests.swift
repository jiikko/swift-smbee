import XCTest
@testable import SMBee

final class SMBSessionHandshakeTests: SMBeeTestCase, SMBeeTestHelpers {
    private let user = SMBCredential(username: "user", password: "pass")
    private let sessionId: UInt64 = 0x1122_3344_5566_7788

    func testEachRequestCarriesItsMessageIdAndTheSessionIdTheServerGave() throws {
        let exchange = try runExchange(credential: user)

        let headers = try exchange.requests.map { try SMB2Header.decode($0) }
        XCTAssertEqual(headers.map(\.messageId), [10, 11, 12])
        XCTAssertEqual(headers.map(\.sessionId), [0, 0, sessionId])

        let finalResponse = try SMBTestWire.sessionSetupSuccessResponse(messageId: 12, sessionId: 7)
        XCTAssertEqual(try exchange.authenticate.receive(finalResponse).sessionId, 7)
    }

    func testNoRequestIsMarkedAsSigned() throws {
        let requests = try runExchange(credential: user).requests

        XCTAssertEqual(try requests.map { try SMB2Header.decode($0).flags & SMB2Flags.signed }, [0, 0, 0])
    }

    // MS-SMB2 §3.2.5.3.1. `messages` is every message up to the final request, which is all a server hashes.
    func testSMB311SigningKeyCoversTheExchangeUpToTheFinalRequest() throws {
        var exchange = try runExchange(credential: user)
        let signingKey = SMBCrypto.smb311SigningKey(
            sessionKey: try serverSessionKey(authenticate: exchange.authenticate.packet),
            preauthIntegrityHash: SMBCrypto.smb311PreauthIntegrityHash(exchange.messages)
        )

        let finalResponse = try serverSignedTestMessage(
            SMBTestWire.sessionSetupSuccessResponse(messageId: 12, sessionId: sessionId), key: signingKey
        )
        _ = try exchange.authenticate.receive(finalResponse).establish(security: &exchange.security)

        XCTAssertEqual(exchange.security.signingKeyForTesting, signingKey)
    }

    func testARefusalInTheFinalResponseKeepsItsStatus() throws {
        let exchange = try runExchange(credential: user)
        let refusal = try smb2StatusResponse(
            status: SMB2Status.logonFailure, command: SMB2Commands.sessionSetup, messageId: 12, treeId: 0
        )

        XCTAssertThrowsError(try exchange.authenticate.receive(refusal)) { error in
            XCTAssertEqual(
                error as? SMBError, .logonFailure(status: SMB2Status.logonFailure, operation: "SESSION_SETUP")
            )
        }
    }

    func testACancelledFinalResponseIsACancellation() throws {
        let exchange = try runExchange(credential: user)
        let cancelled = try smb2StatusResponse(
            status: SMB2Status.cancelled, command: SMB2Commands.sessionSetup, messageId: 12, treeId: 0
        )

        XCTAssertThrowsError(try exchange.authenticate.receive(cancelled)) { error in
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testASuccessWithoutAValidBodyIsRefused() throws {
        let exchange = try runExchange(credential: user)
        let success = try SMBTestWire.sessionSetupSuccessResponse(messageId: 12, sessionId: sessionId)
        var otherStructureSize = success
        writeUInt16LE(8, to: &otherStructureSize, at: SMB2Header.encodedSize)

        for (label, response) in [
            ("no body", Array(success.prefix(SMB2Header.encodedSize))), ("StructureSize 8", otherStructureSize)
        ] {
            XCTAssertThrowsError(try exchange.authenticate.receive(response), label) { error in
                XCTAssertTrue(error is SMBCodecError, "\(label): \(error)")
            }
        }
    }

    func testAnUnsignedFinalResponseIsAcceptedOnSMB30x() throws {
        let finalResponse = try SMBTestWire.sessionSetupSuccessResponse(messageId: 12, sessionId: sessionId)
        for dialect in [SMBNegotiateConstants.dialect300, SMBNegotiateConstants.dialect302] {
            var exchange = try runExchange(credential: user, dialect: dialect)

            let negotiated = try exchange.authenticate.receive(finalResponse).establish(security: &exchange.security)

            XCTAssertEqual(negotiated.answer.dialect, dialect)
        }
    }

    func testTheLogonNamesTheDomainAndTheHostOfTheCaller() throws {
        let exchange = try runExchange(credential: SMBCredential(username: "user", password: "pass", domain: "dom"))

        XCTAssertEqual(Array(exchange.requests[1][88...]), SPNEGO.wrapNegTokenInit(try NTLM.makeType1(domain: "dom")))
        XCTAssertNotNil(exchange.requests[2].firstRange(of: NTLM.utf16le("cifs/server")))
    }

    // MS-NLMP §3.1.5.1.2: taken over the three NTLM messages, with its own 16 bytes at 72 zeroed.
    func testTheNTLMMICCoversTheMessagesOfTheExchange() throws {
        let exchange = try runExchange(credential: user)
        var message = try XCTUnwrap(testNTLMAuthenticateMessage(sessionSetupRequest: exchange.authenticate.packet))
        // The EncryptedRandomSessionKey ends the message. The helper also returns SPNEGO's mechListMIC, which follows it.
        message.removeSubrange((Int(readUInt32LE(message, at: 56)) + Int(readUInt16LE(message, at: 52)))...)
        let mic = Array(message[72..<88])
        message.replaceSubrange(72..<88, with: Array(repeating: 0, count: 16))

        XCTAssertEqual(mic, SMBCrypto.hmacMD5(
            key: try serverSessionKey(authenticate: exchange.authenticate.packet),
            message: try SPNEGO.unwrapNTLMToken(exchange.messages[2]) + SPNEGO.unwrapNTLMToken(exchange.messages[3]) + message
        ))
    }

    func testOnlyACredentialedLogonSendsAMechListMIC() throws {
        let credentialed = try runExchange(credential: user).authenticate.packet
        let mechListMIC = NTLM.makeMechListMIC(exportedSessionKey: try serverSessionKey(authenticate: credentialed))
        XCTAssertEqual(Array(credentialed.suffix(mechListMIC.count)), mechListMIC)

        // The helper returns everything from the NTLM signature on, so a MIC behind the message would end up inside it here.
        let anonymous = try runExchange(credential: .anonymous).authenticate.packet
        let message = try XCTUnwrap(testNTLMAuthenticateMessage(sessionSetupRequest: anonymous))
        XCTAssertEqual(Array(anonymous[88...]), SPNEGO.wrapNegTokenResp(message))
    }

    func testAnAnonymousLogonIsAcceptedWithoutAKey() throws {
        var exchange = try runExchange(credential: .anonymous)
        let finalResponse = try SMBTestWire.sessionSetupSuccessResponse(
            messageId: 12, sessionFlags: SMB2SessionSetup.sessionFlagIsNull, sessionId: sessionId
        )

        let negotiated = try exchange.authenticate.receive(finalResponse).establish(security: &exchange.security)

        XCTAssertTrue(negotiated.credentialIsAnonymous)
        XCTAssertFalse(exchange.security.hasSigningKey)
    }

    func testAMissingEncryptionKeyIsReportedBeforeTheGuestMapping() throws {
        var exchange = try runExchange(credential: user)
        let authenticated = try exchange.authenticate.receive(SMBTestWire.sessionSetupSuccessResponse(
            messageId: 12,
            sessionFlags: SMB2SessionSetup.sessionFlagEncryptData | SMB2SessionSetup.sessionFlagIsGuest,
            sessionId: sessionId
        ))

        XCTAssertThrowsError(try authenticated.establish(security: &exchange.security)) { error in
            XCTAssertEqual(
                error as? SMBError,
                .protocolError("SESSION_SETUP requires encryption but no SMB encryption key was negotiated")
            )
        }
    }

    func testADialectThatCannotAuthenticateIsReportedBeforeTheRaisedMinimum() throws {
        XCTAssertThrowsError(try runExchange(
            credential: user,
            dialect: SMBNegotiateConstants.dialect210,
            policy: SMBSecurityPolicy(minimumDialect: .smb311)
        )) { error in
            XCTAssertEqual(error as? SMBError, .protocolError(SMBNegotiateCodec.authenticatedUnsupportedMessage))
        }
    }

    func testARaisedMinimumDoesNotHideAnotherFailureOfTheNegotiate() throws {
        let policy = SMBSecurityPolicy(minimumDialect: .smb311)
        let negotiate = try SMBSessionHandshake(host: "server", credential: user, policy: policy).negotiate(messageId: 10)
        let refusal = try smb2StatusResponse(
            status: SMB2Status.invalidParameter, command: SMB2Commands.negotiate, messageId: 10, treeId: 0
        )
        var security = SMBSessionSecurityContext()

        XCTAssertThrowsError(try negotiate.receive(refusal, nextMessageId: 11, security: &security)) { error in
            XCTAssertEqual(
                error as? SMBError, .unsupported(status: SMB2Status.invalidParameter, operation: "NEGOTIATE")
            )
        }
    }

    private struct Exchange {
        let requests: [[UInt8]]
        let messages: [[UInt8]]
        let authenticate: SMBSessionHandshake.AuthenticateRequest
        var security: SMBSessionSecurityContext
    }

    /// Answers every request but the final one.
    private func runExchange(
        credential: SMBCredential,
        dialect: UInt16 = SMBNegotiateConstants.dialect311,
        policy: SMBSecurityPolicy = SMBSecurityPolicy()
    ) throws -> Exchange {
        var security = SMBSessionSecurityContext()
        let negotiate = try SMBSessionHandshake(host: "server", credential: credential, policy: policy).negotiate(messageId: 10)
        let negotiateResponse = try SMBTestWire.negotiateResponse(messageId: 10, dialect: dialect)
        let challenge = try negotiate.receive(negotiateResponse, nextMessageId: 11, security: &security)
        let challengeResponse = try SMBTestWire.sessionSetupChallengeResponse(messageId: 11, sessionId: sessionId)
        let authenticate = try challenge.receive(challengeResponse, nextMessageId: 12)
        return Exchange(
            requests: [negotiate.packet, challenge.packet, authenticate.packet],
            messages: [negotiate.packet, negotiateResponse, challenge.packet, challengeResponse, authenticate.packet],
            authenticate: authenticate,
            security: security
        )
    }

    private func serverSessionKey(authenticate packet: [UInt8]) throws -> [UInt8] {
        let message = try XCTUnwrap(testNTLMAuthenticateMessage(sessionSetupRequest: packet))
        return try testNTLMExportedSessionKey(authenticateMessage: message, credential: user)
    }
}
