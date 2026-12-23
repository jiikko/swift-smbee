import XCTest
@testable import SMBee

final class SMBSessionSetupSecurityTests: SMBeeTestCase, SMBeeTestHelpers {
    func testSessionSetupLogonFailureDoesNotRetry() async throws {
        let inbound = try framed([
            SMBTestWire.negotiateResponse(messageId: 0),
            smb2StatusResponse(status: SMB2Status.logonFailure, command: SMB2Commands.sessionSetup, messageId: 1, treeId: 0)
        ])
        let factory = TransportFactorySequence([InMemoryTransport(inbound: inbound)])

        do {
            _ = try await SMBClient.list(
                host: "server",
                share: "share",
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: factory.make
            )
            XCTFail("expected logonFailure")
        } catch SMBError.logonFailure(status: SMB2Status.logonFailure, operation: "SESSION_SETUP#1") {
            XCTAssertEqual(factory.makeCount, 1)
        } catch {
            XCTFail("expected logonFailure, got \(error)")
        }
    }

    func testAuthenticatedConnectRejectsSMB21OnlyServerWithDiagnostic() async throws {
        let inbound = try framed([
            SMBTestWire.negotiateResponse(messageId: 0, dialect: SMBNegotiateConstants.dialect210)
        ])
        let transport = InMemoryTransport(inbound: inbound)

        do {
            _ = try await SMBClient.connect(
                host: "server",
                share: "share",
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: { transport }
            )
            XCTFail("expected SMB 2.1 authenticated connection to be rejected")
        } catch SMBError.protocolError(let message) {
            XCTAssertEqual(message, SMBNegotiateCodec.authenticatedUnsupportedMessage)
            let requests = try unframed(transport.outbound)
            XCTAssertEqual(requests.count, 1)
            let header = try SMB2Header.decode(requests[0])
            XCTAssertEqual(header.command, SMBNegotiateConstants.commandNegotiate)
        } catch {
            XCTFail("expected protocolError, got \(error)")
        }
    }

    // Issue 098: an SMB 3.0.x server without SMB2_GLOBAL_CAP_ENCRYPTION (Samba `smb encrypt = disabled`)
    // disconnects on TRANSFORM frames, so post-auth requests must go out as signed plaintext.
    func testSMB302WithoutServerEncryptionCapabilitySignsTreeConnectInsteadOfEncrypting() async throws {
        let requests = try await connectOutboundRequests(capabilities: 0, sessionFlags: 0)
        XCTAssertGreaterThanOrEqual(requests.count, 4)
        let treeConnect = requests[3]
        XCTAssertEqual(Array(treeConnect[0..<4]), [0xfe, 0x53, 0x4d, 0x42])
        let header = try SMB2Header.decode(treeConnect)
        XCTAssertEqual(header.command, SMB2Commands.treeConnect)
        XCTAssertNotEqual(header.flags & SMB2Flags.signed, 0)
        XCTAssertNotEqual(Array(treeConnect[48..<64]), Array(repeating: UInt8(0), count: 16))
    }

    func testSMB302WithServerEncryptionCapabilityEncryptsTreeConnect() async throws {
        let requests = try await connectOutboundRequests(
            capabilities: SMBNegotiateConstants.globalCapEncryption, sessionFlags: 0)
        XCTAssertGreaterThanOrEqual(requests.count, 4)
        XCTAssertEqual(Array(requests[3][0..<4]), SMB3TransformHeader.protocolId)
    }

    func testTheLogonNamesTheHostOfTheConnection() async throws {
        let requests = try await connectOutboundRequests(capabilities: 0, sessionFlags: 0)
        XCTAssertGreaterThanOrEqual(requests.count, 3)
        XCTAssertNotNil(requests[2].firstRange(of: NTLM.utf16le("cifs/server")))
    }

    // MS-SMB2 "Handling a Validate Negotiate Info Request": the server ends the connection when one of these differs from the
    // NEGOTIATE it received.
    func testValidateNegotiateRepeatsTheOfferOfTheNegotiate() async throws {
        let requests = try await connectOutboundRequests(
            capabilities: 0, sessionFlags: 0, securityPolicy: SMBSecurityPolicy(minimumDialect: .smb302)
        )
        XCTAssertEqual(requests.count, 5)
        let negotiate = try XCTUnwrap(requests.first)
        let validation = try XCTUnwrap(requests.last)
        let capabilitiesAndClientGuid = negotiate[72..<92]
        let securityMode = negotiate[68..<70]
        let dialectCount = negotiate[66..<68]
        let dialects = negotiate[100..<(100 + 2 * Int(readUInt16LE(negotiate, at: 66)))]

        XCTAssertEqual(
            Array(validation.dropFirst(SMB2Ioctl.requestBufferOffset)),
            Array(capabilitiesAndClientGuid + securityMode + dialectCount + dialects)
        )
    }

    func testSessionSetupEncryptDataWithoutEncryptionCapabilityFailsClosed() async throws {
        try await assertSessionSetupEncryptDataFailsClosed(credential: SMBCredential(username: "user", password: "pass"))
    }

    // Anonymous NTLM yields no key material, so an ENCRYPT_DATA session must also fail closed rather than
    // continue in plaintext.
    func testAnonymousSessionSetupEncryptDataFailsClosed() async throws {
        try await assertSessionSetupEncryptDataFailsClosed(credential: .anonymous)
    }

    func testSMB302KeyDerivationLabelAndContextBytes() {
        XCTAssertEqual(hex(SMBCrypto.smb3SigningLabel), "534d4232414553434d414300")
        XCTAssertEqual(hex(SMBCrypto.smb3SigningContext), "536d625369676e00")
        XCTAssertEqual(hex(SMBCrypto.smb302EncryptionLabel), "534d423241455343434d00")
        XCTAssertEqual(hex(SMBCrypto.smb302EncryptionContext), "536572766572496e2000")
        XCTAssertEqual(hex(SMBCrypto.smb302DecryptionContext), "5365727665724f757400")
    }

    func testSMB302EncryptionKeyDerivationLabels() {
        let sessionKey = hexBytes("00112233445566778899aabbccddeeff")
        let encryptionKey = SMBCrypto.smb302EncryptionKey(sessionKey: sessionKey)
        let decryptionKey = SMBCrypto.smb302DecryptionKey(sessionKey: sessionKey)
        XCTAssertEqual(encryptionKey.count, 16)
        XCTAssertEqual(decryptionKey.count, 16)
        XCTAssertNotEqual(encryptionKey, decryptionKey)
        XCTAssertEqual(
            encryptionKey,
            SMBCrypto.sp800108CounterModeHMACSHA256(
                key: sessionKey,
                label: SMBCrypto.smb302EncryptionLabel,
                context: SMBCrypto.smb302EncryptionContext,
                length: 16
            )
        )
        XCTAssertEqual(
            decryptionKey,
            SMBCrypto.sp800108CounterModeHMACSHA256(
                key: sessionKey,
                label: SMBCrypto.smb302EncryptionLabel,
                context: SMBCrypto.smb302DecryptionContext,
                length: 16
            )
        )
        XCTAssertNotEqual(
            decryptionKey,
            SMBCrypto.sp800108CounterModeHMACSHA256(
                key: sessionKey,
                label: SMBCrypto.smb302EncryptionLabel,
                context: Array("ServerOut ".utf8) + [0],
                length: 16
            )
        )
    }

    // Published in Microsoft's Open Specifications blog: "SMB 2 and SMB 3 security in Windows 10: the anatomy of signing and
    // cryptographic keys" (signing) and "Encryption in SMB 3.0: A protocol perspective" (encryption). Python's hmac / hashlib
    // gives the same values.
    func testSMB30KeysMatchThePublishedExamples() {
        let signedSession = hexBytes("7cd451825d0450d235424e44ba6e78cc")
        XCTAssertEqual(hex(SMBCrypto.smb3SigningKey(sessionKey: signedSession)), "0b7e9c5cac36c0f6ea9ab275298cedce")

        let encryptedSession = hexBytes("b4546771b515f766a86735532dd6c4f0")
        XCTAssertEqual(hex(SMBCrypto.smb302EncryptionKey(sessionKey: encryptedSession)), "261b72350558f2e9dcf613070383edbf")
        XCTAssertEqual(hex(SMBCrypto.smb302DecryptionKey(sessionKey: encryptedSession)), "8fe2b57ec34d2db5b1a9727f526bbdb5")
    }

    func testAnonymousCredentialHasEmptyIdentityAndNoSecretMaterial() {
        let credential = SMBCredential.anonymous

        XCTAssertTrue(credential.isAnonymous)
        XCTAssertEqual(credential.username, "")
        XCTAssertEqual(credential.password, "")
        XCTAssertNil(credential.ntHash)
        XCTAssertEqual(credential.domain, "")
    }

    func testMSNLMPSection424NTLMv2SessionKeyExchangeRegressionVector() throws {
        // Regression vector for this implementation's fixed inputs. This is not the
        // literal MS-NLMP 4.2.4 published vector: timestamp and client challenge differ.
        let targetInfo = hexBytes(
            "02000c0044004f004d00410049004e00" +
            "01000c00530045005200560045005200" +
            "0000000000000000"
        )
        let challenge = NTLMChallenge(
            targetName: NTLM.utf16le("Server"),
            flags: NTLM.negotiateFlags,
            serverChallenge: hexBytes("0123456789abcdef"),
            targetInfo: targetInfo
        )
        let authenticate = try NTLM.makeType3(
            credential: SMBCredential(username: "User", password: "Password", domain: "Domain"),
            challenge: challenge,
            timestamp: 0x01c334b736d39000,
            clientChallenge: hexBytes("ffffff0011223344"),
            exportedSessionKey: hexBytes("55555555555555555555555555555555")
        )

        XCTAssertEqual(hex(NTLM.ntowfv2(password: "Password", username: "User", domain: "Domain")), "0c868a403bfd7a93a3001ef22ef02e3f")
        XCTAssertEqual(
            hex(Array(try readSecurityBuffer(authenticate.message, at: 20).prefix(16))),
            "11a818b18b5ecd85485ae35d27f6a3df"
        )
        XCTAssertEqual(hex(authenticate.sessionBaseKey), "6e03ecfd4e8b43789dcd872557efa026")
        XCTAssertEqual(readUInt32LE(authenticate.message, at: 60) & NTLM.negotiateKeyExchange, NTLM.negotiateKeyExchange)
        XCTAssertEqual(readUInt16LE(authenticate.message, at: 52), 16)
        XCTAssertEqual(hex(try readSecurityBuffer(authenticate.message, at: 52)), "531734fe4e46f82f46a28fadaaaf0e49")
        XCTAssertEqual(authenticate.exportedSessionKey, hexBytes("55555555555555555555555555555555"))
    }

    func testAnonymousNTLMType3UsesAnonymousFlagAndEmptyIdentityResponses() throws {
        let challenge = NTLMChallenge(
            targetName: NTLM.utf16le("Server"),
            flags: NTLM.negotiateFlags,
            serverChallenge: hexBytes("0123456789abcdef"),
            targetInfo: hexBytes("02000c0044004f004d00410049004e0000000000")
        )

        let authenticate = try NTLM.makeType3(credential: .anonymous, challenge: challenge)
        let message = authenticate.message

        XCTAssertEqual(Array(message[0..<8]), Array("NTLMSSP\0".utf8))
        XCTAssertEqual(readUInt32LE(message, at: 8), 3)
        XCTAssertEqual(try readSecurityBuffer(message, at: 12), [0x00])
        XCTAssertEqual(try readSecurityBuffer(message, at: 20), [])
        XCTAssertEqual(try readSecurityBuffer(message, at: 28), [])
        XCTAssertEqual(try readSecurityBuffer(message, at: 36), [])
        XCTAssertEqual(try readSecurityBuffer(message, at: 44), [])
        XCTAssertEqual(try readSecurityBuffer(message, at: 52), [])
        XCTAssertEqual(readUInt32LE(message, at: 60) & NTLM.negotiateAnonymous, NTLM.negotiateAnonymous)
        XCTAssertEqual(readUInt32LE(message, at: 60) & NTLM.negotiateKeyExchange, 0)
        XCTAssertEqual(readUInt32LE(message, at: 60) & NTLM.negotiateSign, 0)
        XCTAssertEqual(readUInt32LE(message, at: 60) & NTLM.negotiateSeal, 0)
        XCTAssertEqual(Array(message[64..<72]), [0x06, 0x01, 0xb1, 0x1d, 0x00, 0x00, 0x00, 0x0f], "VERSION")
        XCTAssertEqual(message.count, 73)
        XCTAssertEqual(authenticate.sessionBaseKey, [])
        XCTAssertEqual(authenticate.exportedSessionKey, [])
    }

    func testSessionReadChunkUsesGMACSigningWithoutEncryption() async throws {
        let key = hexBytes("000102030405060708090a0b0c0d0e0f")
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let response = try signedTestPacket(
            try smb2ReadResponse(Array("ok".utf8), messageId: 0, treeId: 0x3344),
            algorithm: .aesGMAC,
            key: key,
            sender: .server
        )
        let transport = InMemoryTransport(inbound: try framed([response]))
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: key,
            signingAlgorithm: .aesGMAC
        )

        let data = try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 2)

        XCTAssertEqual(data, Array("ok".utf8))
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 1)
        let requestHeader = try SMB2Header.decode(requests[0])
        XCTAssertEqual(requestHeader.command, SMB2Commands.read)
        XCTAssertEqual(requestHeader.flags & SMB2Flags.signed, SMB2Flags.signed)
        XCTAssertEqual(
            requestHeader.signature,
            try SMBSessionSigning.signature(algorithm: .aesGMAC, key: key, packet: requests[0], sender: .client)
        )
    }

    func testSessionRejectsUnsignedResponseWhenSigningIsRequired() async throws {
        let key = Array(repeating: UInt8(0x11), count: 16)
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = InMemoryTransport(inbound: try framed([
            try smb2ReadResponse(Array("ok".utf8), messageId: 0, treeId: 0x3344)
        ]))
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport, signingKey: key, signingRequired: true
        )
        do {
            _ = try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 2)
            XCTFail("unsigned response unexpectedly accepted")
        } catch {
            XCTAssertTrue(String(describing: error).contains("signature"))
        }
    }

    // Issue 165: the signed request needs a signed final even though the server did not declare
    // SIGNING_REQUIRED at NEGOTIATE.
    func testSessionRejectsUnsignedResponseToSignedRequestWithoutSigningRequired() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = InMemoryTransport(inbound: try framed([
            try smb2ReadResponse(Array("ok".utf8), messageId: 0, treeId: 0x3344)
        ]))
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport, signingKey: testSessionSigningKey, signingRequired: false
        )
        do {
            _ = try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 2)
            XCTFail("unsigned response to a signed request unexpectedly accepted")
        } catch {
            XCTAssertTrue(String(describing: error).contains("missing required signature"), String(describing: error))
        }
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(try SMB2Header.decode(requests[0]).flags & SMB2Flags.signed, SMB2Flags.signed)
    }

    func testSessionAcceptsSignedResponseToSignedRequestWithoutSigningRequired() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = InMemoryTransport(inbound: try framed([
            try smb2ReadResponse(Array("ok".utf8), messageId: 0, treeId: 0x3344)
        ]))
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey, signingRequired: false
        )
        let data = try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 2)
        XCTAssertEqual(data, Array("ok".utf8))
    }

    // Issue 165: the streamed READ, the WRITE transfer and CHANGE_NOTIFY register their requests on
    // paths of their own, apart from readChunk's, and each must carry the session's policy.
    func testStreamedReadRejectsUnsignedResponseToSignedRequest() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = InMemoryTransport(inbound: try framed([
            try serverSignedTestMessage(smb2CreateResponse(fileId: fileId, messageId: 0, treeId: 0x3344, size: 5)),
            try smb2ReadResponse(Array("hello".utf8), messageId: 1, treeId: 0x3344)
        ]))
        let clientSession = SMBClientSession(session: await signedSessionWithoutSigningRequired(transport), treeId: 0x3344)
        do {
            _ = try await awaitWithTimeout("streamed READ") { try await clientSession.read(path: "file.txt") }
            XCTFail("unsigned READ response to a signed request unexpectedly accepted")
        } catch {
            assertRefusedAsUnsigned(error, command: SMB2Commands.read)
        }
    }

    func testWriteTransferRejectsUnsignedResponseToSignedRequest() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = InMemoryTransport(inbound: try framed([
            try smb2WriteResponse(count: 1, messageId: 0, treeId: 0x3344)
        ]))
        let session = await signedSessionWithoutSigningRequired(transport)
        do {
            try await awaitWithTimeout("WRITE transfer") {
                try await session.write(treeId: 0x3344, fileId: fileId, data: [0x41])
            }
            XCTFail("unsigned WRITE response to a signed request unexpectedly accepted")
        } catch {
            assertRefusedAsUnsigned(error, command: SMB2Commands.write)
        }
    }

    func testChangeNotifyRejectsUnsignedResponseToSignedRequest() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = InMemoryTransport(inbound: try framed([
            try smb2StatusResponse(status: SMB2Status.notifyEnumDir, command: SMB2Commands.changeNotify, messageId: 0, treeId: 0x3344)
        ]))
        let session = await signedSessionWithoutSigningRequired(transport)
        let collector = ChangeNotifyCollector()
        do {
            try await awaitWithTimeout("CHANGE_NOTIFY") {
                try await session.changeNotify(
                    treeId: 0x3344,
                    fileId: fileId,
                    filter: .default,
                    watchTree: false
                ) { event in
                    collector.append(event)
                    throw CancellationError()
                }
            }
            XCTFail("unsigned CHANGE_NOTIFY response to a signed request unexpectedly accepted")
        } catch {
            assertRefusedAsUnsigned(error, command: SMB2Commands.changeNotify)
        }
        XCTAssertEqual(collector.events, [])
    }

    // Issue 165 through SMBClient.connect: a server that signs but does not require signing leaves
    // its TREE_CONNECT response unsigned, and the connect fails instead of handing out the tree.
    func testConnectRejectsUnsignedTreeConnectResponseWhenSigningIsNotRequired() async throws {
        let transport = SMBValidateNegotiateScriptTransport(
            inbound: try framed(authenticatedTreeResponses()),
            signsResponsesToSignedRequests: false
        )
        do {
            let client = try await SMBClient.connect(
                host: "server",
                share: "share",
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: { transport }
            )
            await client.close()
            XCTFail("unsigned TREE_CONNECT response unexpectedly accepted")
        } catch {
            assertRefusedAsUnsigned(error, command: SMB2Commands.treeConnect)
        }
    }

    // Post-auth, as SMBClient.connect leaves a session: a transfer then registers its request on
    // the path a connected session uses, not on the one for a session that never authenticated.
    private func signedSessionWithoutSigningRequired(_ transport: SMBTransport) async -> SMBSession {
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport, signingKey: testSessionSigningKey, signingRequired: false
        )
        await session.installSenderLoopStateForTesting(sessionId: 0, firstMessageId: 0)
        return session
    }

    private func assertRefusedAsUnsigned(_ error: Error, command: UInt16, file: StaticString = #filePath, line: UInt = #line) {
        let description = String(describing: error)
        XCTAssertTrue(
            description.contains("missing required signature") && description.contains("command=\(command)"),
            description,
            file: file,
            line: line
        )
    }

    private func assertSessionSetupEncryptDataFailsClosed(credential: SMBCredential) async throws {
        let inbound = try framed([
            SMBTestWire.negotiateResponse(messageId: 0, capabilities: 0),
            SMBTestWire.sessionSetupChallengeResponse(messageId: 1, sessionId: 0x1122_3344_5566_7788),
            try SMBTestWire.sessionSetupSuccessResponse(messageId: 2, sessionFlags: SMB2SessionSetup.sessionFlagEncryptData)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        do {
            let session = try await SMBClient.connect(
                host: "server", share: "share",
                credential: credential,
                makeTransport: { transport }
            )
            await session.close()
            XCTFail("expected SESSION_SETUP encryption requirement to fail closed")
        } catch let SMBError.protocolError(message) {
            XCTAssertTrue(message.contains("SESSION_SETUP requires encryption"), message)
        }
        let requests = try unframed(transport.outbound)
        XCTAssertFalse(requests.contains { (try? SMB2Header.decode($0).command) == SMB2Commands.treeConnect })
        XCTAssertFalse(requests.contains { Array($0[0..<4]) == SMB3TransformHeader.protocolId })
    }

    /// Connects over a synthetic 3.0.2 exchange and returns every request the client framed.
    /// The script supplies the required signed VALIDATE_NEGOTIATE_INFO response so connect can
    /// finish before this wire-shape assertion closes the transport directly.
    private func connectOutboundRequests(
        capabilities: UInt32,
        sessionFlags: UInt16,
        securityPolicy: SMBSecurityPolicy = SMBSecurityPolicy()
    ) async throws -> [[UInt8]] {
        let inbound = try framed([
            SMBTestWire.negotiateResponse(messageId: 0, capabilities: capabilities),
            SMBTestWire.sessionSetupChallengeResponse(messageId: 1, sessionId: 0x1122_3344_5566_7788),
            try SMBTestWire.sessionSetupSuccessResponse(
                messageId: 2,
                sessionFlags: sessionFlags,
                sessionId: 0x1122_3344_5566_7788
            ),
            SMBTestWire.smb2TreeConnectResponse(treeId: 0x3344, shareType: 1, shareFlags: 0, capabilities: 0, maximalAccess: 0x001f_01ff),
            try SMBValidateNegotiateScript.responseTemplate(capabilities: capabilities)
        ])
        let credential = SMBCredential(username: "user", password: "pass")
        let transport = SMBValidateNegotiateScriptTransport(inbound: inbound, credential: credential)
        let session = try await SMBClient.connect(
            host: "server", share: "share",
            credential: credential,
            securityPolicy: securityPolicy,
            makeTransport: { transport }
        )
        let wireSession = await session.wireSessionForTesting()
        await wireSession.closeTransportAndWait(cause: "wire_shape_test_complete")
        return try unframed(transport.outbound)
    }
}
