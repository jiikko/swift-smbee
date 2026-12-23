import Foundation
import XCTest
@testable import SMBee

final class SMBNegotiateValidationTests: SMBeeTestCase, SMBeeTestHelpers {
    private let sessionId: UInt64 = 0x1122_3344_5566_7788
    private let treeId: UInt32 = 0x3344
    private let signingKey = Array(repeating: UInt8(0x11), count: 16)
    private let serverGuidBytes = Array(repeating: UInt8(0x42), count: 16)

    func testValidateNegotiateInputAndIoctlRequestMatchFixedMSProtocolsBytes() throws {
        let snapshot = try requestSnapshot()
        let expectedInput: [UInt8] = [
            0x40, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x01, 0x00, 0x03, 0x00,
            0x00, 0x03, 0x02, 0x03, 0x11, 0x03
        ]
        XCTAssertEqual(try SMB2ValidateNegotiateInfo.encodeInput(snapshot: snapshot), expectedInput)

        let negotiate = try SMBNegotiateCodec.encodeRequest(snapshot: snapshot, messageId: 9, salt: Array(repeating: 0xaa, count: 32))
        XCTAssertEqual(Array(negotiate[72..<76]), [0x40, 0x00, 0x00, 0x00])
        XCTAssertEqual(Array(negotiate[76..<92]), Array(repeating: 0, count: 16))
        XCTAssertEqual(Array(negotiate[68..<70]), [0x01, 0x00])
        XCTAssertEqual(Array(negotiate[100..<106]), [0x00, 0x03, 0x02, 0x03, 0x11, 0x03])

        let request = try SMB2ValidateNegotiateInfo.encodeRequest(
            messageId: 0x0807_0605_0403_0201,
            sessionId: sessionId,
            treeId: treeId,
            snapshot: snapshot
        )
        XCTAssertEqual(request.count, 150)
        XCTAssertEqual(try SMB2Header.decode(request).command, SMB2Commands.ioctl)
        XCTAssertEqual(Array(request[68..<72]), [0x04, 0x02, 0x14, 0x00])
        XCTAssertEqual(Array(request[72..<88]), Array(repeating: 0xff, count: 16))
        XCTAssertEqual(Array(request[88..<92]), [0x78, 0x00, 0x00, 0x00])
        XCTAssertEqual(Array(request[92..<96]), [0x1e, 0x00, 0x00, 0x00])
        XCTAssertEqual(Array(request[96..<100]), [0x00, 0x00, 0x00, 0x00])
        XCTAssertEqual(Array(request[100..<104]), [0x78, 0x00, 0x00, 0x00])
        XCTAssertEqual(Array(request[104..<108]), [0x00, 0x00, 0x00, 0x00])
        XCTAssertEqual(Array(request[108..<112]), [0x18, 0x00, 0x00, 0x00])
        XCTAssertEqual(Array(request[112..<116]), [0x01, 0x00, 0x00, 0x00])
        XCTAssertEqual(Array(request[116..<120]), [0x00, 0x00, 0x00, 0x00])
        XCTAssertEqual(Array(request[120..<150]), expectedInput)
    }

    func testValidateNegotiateAcceptsSignedExactAndLongerResponseBuffer() async throws {
        let run = await runTreeConnect(response: .signed(outputLength: 32))
        XCTAssertEqual(run.treeId, treeId)
        XCTAssertNil(run.error)
        XCTAssertEqual(run.counts.sent, 1)
        XCTAssertEqual(run.counts.succeeded, 1)
        XCTAssertFalse(run.wasClosed)
    }

    func testValidateNegotiateAcceptsSignedResponseWithOutputCountExactly24() async throws {
        let run = await runTreeConnect(response: .signed(outputLength: 24))
        XCTAssertEqual(run.treeId, treeId)
        XCTAssertNil(run.error)
        XCTAssertEqual(run.counts.sent, 1)
        XCTAssertEqual(run.counts.succeeded, 1)
        XCTAssertFalse(run.wasClosed)
    }

    func testValidateNegotiateRejectsEachNegotiatedFieldMismatch() async throws {
        let mismatches: [(String, UInt32, [UInt8], UInt16, UInt16)] = [
            ("capabilities", 0x41, serverGuidBytes, 0x0003, SMBNegotiateConstants.dialect302),
            ("server guid", 0x40, [0x43] + Array(repeating: UInt8(0x42), count: 15), 0x0003, SMBNegotiateConstants.dialect302),
            ("security mode", 0x40, serverGuidBytes, 0x0001, SMBNegotiateConstants.dialect302),
            ("dialect", 0x40, serverGuidBytes, 0x0003, SMBNegotiateConstants.dialect300)
        ]

        for mismatch in mismatches {
            let run = await runTreeConnect(
                response: .signed(outputLength: 24),
                responseCapabilities: mismatch.1,
                responseGuidBytes: mismatch.2,
                responseSecurityMode: mismatch.3,
                responseDialect: mismatch.4
            )
            XCTAssertNil(run.treeId, mismatch.0)
            XCTAssertNotNil(run.error, mismatch.0)
            XCTAssertEqual(run.counts.sent, 1, mismatch.0)
            XCTAssertEqual(run.counts.succeeded, 0, mismatch.0)
            XCTAssertTrue(run.wasClosed, mismatch.0)
        }
    }

    func testValidateNegotiateRejectsDowngradedNegotiateSecurityModeFixture() async throws {
        let credential = SMBCredential(username: "user", password: "pass")
        let transport = SMBValidateNegotiateScriptTransport(inbound: try frame([
            negotiateResponse(
                dialect: SMBNegotiateConstants.dialect302,
                securityMode: SMBNegotiateConstants.signingEnabled,
                capabilities: 0
            ),
            SMBTestWire.sessionSetupChallengeResponse(messageId: 1, sessionId: sessionId),
            sessionSetupSuccessResponse(messageId: 2, sessionId: sessionId, flags: 0),
            treeConnectResponse(messageId: 3, sessionId: sessionId),
            try SMBValidateNegotiateScript.responseTemplate(
                capabilities: 0,
                securityMode: SMBNegotiateConstants.signingEnabled | SMBNegotiateConstants.signingRequired
            )
        ]), credential: credential)

        do {
            _ = try await SMBClient.connect(
                host: "server",
                share: "share",
                credential: credential,
                makeTransport: { transport }
            )
            XCTFail("expected NEGOTIATE SecurityMode downgrade to fail")
        } catch {
            XCTAssertTrue(String(describing: error).contains("does not match NEGOTIATE"), String(describing: error))
        }

        let requests = try SMBTestWire.unframed(transport.outbound)
        let requestCommands = requests.compactMap { try? SMB2Header.decode($0).command }
        XCTAssertTrue(requests.contains { packet in
            (try? SMB2Header.decode(packet).command) == SMB2Commands.ioctl &&
                packet.count >= 72 && Array(packet[68..<72]) == [0x04, 0x02, 0x14, 0x00]
        }, "expected a VNI IOCTL, found SMB commands \(requestCommands)")
        XCTAssertGreaterThan(transport.closeCount, 0)
    }

    func testNegotiateResponseRetainsRawSecurityMode() throws {
        XCTAssertEqual(try serverResult(rawSecurityMode: 0x0003).rawSecurityMode, 0x0003)
        XCTAssertEqual(try serverResult(rawSecurityMode: 0x0001).rawSecurityMode, 0x0001)
    }

    func testValidateNegotiateRequiresSignedPlaintextEvenWhenSigningIsNotRequired() async throws {
        let unsigned = await runTreeConnect(
            response: .unsigned(outputLength: 24),
            negotiateSecurityMode: SMBNegotiateConstants.signingEnabled
        )
        XCTAssertNil(unsigned.treeId)
        XCTAssertTrue(unsigned.wasClosed)
        XCTAssertEqual(unsigned.counts.succeeded, 0)

        let corrupted = await runTreeConnect(
            response: .corruptSignature(outputLength: 24),
            negotiateSecurityMode: SMBNegotiateConstants.signingEnabled
        )
        XCTAssertNil(corrupted.treeId)
        XCTAssertTrue(corrupted.wasClosed)
        XCTAssertEqual(corrupted.counts.succeeded, 0)
    }

    func testValidateNegotiateRequiresValidAEADForEncryptedResponse() async throws {
        let valid = await runTreeConnect(response: .encrypted(outputLength: 24), encryptedSession: true)
        XCTAssertEqual(valid.treeId, treeId)
        XCTAssertEqual(valid.counts.succeeded, 1)
        XCTAssertFalse(valid.wasClosed)

        let invalid = await runTreeConnect(response: .corruptAEAD(outputLength: 24), encryptedSession: true)
        XCTAssertNil(invalid.treeId)
        XCTAssertNotNil(invalid.error)
        XCTAssertEqual(invalid.counts.succeeded, 0)
        XCTAssertTrue(invalid.wasClosed)
    }

    // Issue 118: a 3.0.x server that supports encryption without demanding it (no ENCRYPT_DATA, plaintext
    // share) still gets VALIDATE_NEGOTIATE in a transform when the caller requires encryption.
    func testRequireEncryptionSealsValidateNegotiateWhenTheServerDoesNotDemandIt() async throws {
        let run = await runTreeConnect(
            response: .encrypted(outputLength: 24),
            encryptedSession: true,
            sessionDemandsEncryption: false,
            securityPolicy: SMBSecurityPolicy(requireEncryption: true)
        )
        XCTAssertEqual(run.treeId, treeId, run.error ?? "")
        XCTAssertEqual(run.counts.succeeded, 1)
        let sent = try SMBTestWire.unframed(run.outbound)
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(sent.allSatisfy { $0.starts(with: SMB3TransformHeader.protocolId) }, "TREE_CONNECT and IOCTL must both be sealed")
    }

    func testAShareThatDemandsEncryptionGetsValidateNegotiateSealed() async throws {
        let run = await runTreeConnect(
            response: .encrypted(outputLength: 24),
            encryptedSession: true,
            sessionDemandsEncryption: false,
            shareFlags: SMBTreeConnectConstants.shareFlagEncryptData
        )
        XCTAssertEqual(run.treeId, treeId, run.error ?? "")
        let sent = try SMBTestWire.unframed(run.outbound)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.last?.starts(with: SMB3TransformHeader.protocolId), true)
    }

    func testValidateNegotiateRejectsStatusesShortOutputAndOutOfRangeOutput() async throws {
        for status in [SMB2Status.accessDenied, SMB2Status.notSupported] {
            let run = await runTreeConnect(response: .error(status: status))
            XCTAssertNil(run.treeId)
            XCTAssertNotNil(run.error)
            XCTAssertEqual(run.counts.succeeded, 0)
            XCTAssertTrue(run.wasClosed)
        }

        let short = await runTreeConnect(response: .short)
        XCTAssertNil(short.treeId)
        XCTAssertTrue(short.wasClosed)

        let outOfRange = await runTreeConnect(response: .outOfRange)
        XCTAssertNil(outOfRange.treeId)
        XCTAssertTrue(outOfRange.wasClosed)
    }

    func testValidateNegotiateDoesNotRunForSMB311OrAnonymousCredentials() async throws {
        for (credential, dialect) in [
            (SMBCredential(username: "user", password: "pass"), SMBNegotiateConstants.dialect311),
            (.anonymous, SMBNegotiateConstants.dialect302)
        ] {
            let transport = InMemoryTransport(inbound: try frame([
                treeConnectResponse(messageId: 0, sessionId: sessionId)
            ]))
            let session = SMBSession(host: "server", port: 445, credential: credential, transport: transport)
            await session.installValidateNegotiateStateForTesting(
                snapshot: try requestSnapshot(),
                serverResult: try serverResult(dialect: dialect),
                sessionId: sessionId
            )

            let connectedTreeId = try await session.treeConnect(share: "share")
            XCTAssertEqual(connectedTreeId, treeId)
            let counts = await session.validateNegotiateCountsForTesting()
            XCTAssertEqual(counts.sent, 0)
            XCTAssertEqual(counts.succeeded, 0)
            await session.closeTransport(cause: "unit_test")
        }
    }

    // Issue 164: credentials mapped to guest/null fail on every dialect, 3.1.1 included, before
    // TREE_CONNECT; a guest/null final SESSION_SETUP response carries no signature.
    func testCredentialMappedToGuestOrNullFailsOnEveryDialect() async throws {
        for dialect in [SMBNegotiateConstants.dialect300, SMBNegotiateConstants.dialect302, SMBNegotiateConstants.dialect311] {
            for sessionFlag in [SMB2SessionSetup.sessionFlagIsGuest, SMB2SessionSetup.sessionFlagIsNull] {
                let label = "dialect 0x\(String(dialect, radix: 16)) flag \(sessionFlag)"
                let transport = InMemoryTransport(inbound: try frame([
                    negotiateResponse(dialect: dialect, securityMode: SMBNegotiateConstants.signingEnabled),
                    SMBTestWire.sessionSetupChallengeResponse(messageId: 1, sessionId: sessionId),
                    sessionSetupSuccessResponse(messageId: 2, sessionId: sessionId, flags: sessionFlag),
                    treeConnectResponse(messageId: 3, sessionId: sessionId)
                ]))

                do {
                    _ = try await SMBClient.connect(
                        host: "server",
                        share: "share",
                        credential: SMBCredential(username: "user", password: "pass"),
                        makeTransport: { transport }
                    )
                    XCTFail("\(label): expected the guest/null mapping to fail")
                } catch SMBError.protocolError(let message) {
                    XCTAssertTrue(message.contains("guest or null"), "\(label): \(message)")
                }

                let outbound = try SMBTestWire.unframed(transport.outbound)
                XCTAssertFalse(
                    outbound.contains { (try? SMB2Header.decode($0).command) == SMB2Commands.treeConnect },
                    label
                )
            }
        }
    }

    func testASessionWhoseConnectWasRefusedSendsNoTreeConnect() async throws {
        let transport = InMemoryTransport(inbound: try frame([
            negotiateResponse(dialect: SMBNegotiateConstants.dialect302, securityMode: SMBNegotiateConstants.signingEnabled),
            SMBTestWire.sessionSetupChallengeResponse(messageId: 1, sessionId: sessionId),
            sessionSetupSuccessResponse(messageId: 2, sessionId: sessionId, flags: SMB2SessionSetup.sessionFlagIsGuest),
            treeConnectResponse(messageId: 3, sessionId: sessionId)
        ]))
        let session = SMBSession(
            host: "server", port: 445, credential: SMBCredential(username: "user", password: "pass"), transport: transport
        )
        do {
            try await session.connect()
            XCTFail("expected the guest mapping to fail")
        } catch SMBError.protocolError {
        }

        do {
            _ = try await session.treeConnect(share: "share")
            XCTFail("a tree was connected on a refused session")
        } catch SMBTransportError.connectionClosed {
        }

        XCTAssertEqual(try SMBTestWire.commands(transport.outbound), [
            SMB2Commands.negotiate, SMB2Commands.sessionSetup, SMB2Commands.sessionSetup
        ])
    }

    // Issue 116: servers that predate SMB2_SIGNING_CAPABILITIES (Windows 10 / Server 2019, Samba < 4.15)
    // omit the signing context, and a server may pick the AES-128-CCM we offer. Both must connect.
    func testSMB311CryptoSelectionAcceptsEveryOfferedAlgorithmAndDefaultsSigningToCMAC() throws {
        let cmac = SMBNegotiateConstants.aesCMAC
        let gcm = SMBNegotiateConstants.aes128GCM
        let ccm = SMBNegotiateConstants.aes128CCM
        let none = SMBNegotiateConstants.noCommonCipher
        let cases: [(signing: UInt16?, cipher: UInt16?, expected: SMB311CryptoNegotiation.Selection)] = [
            (nil, nil, .init(signing: .aesCMAC, encryption: nil)),
            (nil, gcm, .init(signing: .aesCMAC, encryption: .aes128GCM)),
            (cmac, ccm, .init(signing: .aesCMAC, encryption: .aes128CCM)),
            (cmac, gcm, .init(signing: .aesCMAC, encryption: .aes128GCM)),
            (cmac, none, .init(signing: .aesCMAC, encryption: nil)),
            (cmac, SMBNegotiateConstants.aes256GCM, .init(signing: .aesCMAC, encryption: .aes256GCM)),
            (cmac, SMBNegotiateConstants.aes256CCM, .init(signing: .aesCMAC, encryption: .aes256CCM))
        ]
        for testCase in cases {
            var result = try serverResult(dialect: SMBNegotiateConstants.dialect311)
            result.signingAlgorithm = testCase.signing
            result.cipher = testCase.cipher
            XCTAssertEqual(try SMB311CryptoNegotiation.resolve(result), testCase.expected, "\(testCase)")
        }
    }

    func testSMB311CryptoSelectionRejectsValuesWeDidNotOffer() throws {
        var hmac = try serverResult(dialect: SMBNegotiateConstants.dialect311)
        hmac.signingAlgorithm = 0x0000
        XCTAssertThrowsError(try SMB311CryptoNegotiation.resolve(hmac))

        var gmac = try serverResult(dialect: SMBNegotiateConstants.dialect311)
        gmac.signingAlgorithm = SMBNegotiateConstants.aesGMAC
        XCTAssertThrowsError(try SMB311CryptoNegotiation.resolve(gmac), "issue 311: AES-GMAC is no longer offered")

        var unknownCipher = try serverResult(dialect: SMBNegotiateConstants.dialect311)
        unknownCipher.cipher = 0x0005
        XCTAssertThrowsError(try SMB311CryptoNegotiation.resolve(unknownCipher))

        var noPreauth = try serverResult(dialect: SMBNegotiateConstants.dialect311)
        noPreauth.preauthHashAlgorithm = nil
        XCTAssertThrowsError(try SMB311CryptoNegotiation.resolve(noPreauth))
    }

    func testSMB311NegotiateResponseRequiresExactlyOneSelectedAlgorithm() throws {
        let gmac = SMBNegotiateConstants.aesGMAC
        let gcm = SMBNegotiateConstants.aes128GCM
        let malformed: [(String, [NegotiateContextFixture])] = [
            ("two signing algorithms", [.sha512Preauth, .signing(gmac, SMBNegotiateConstants.aesCMAC)]),
            ("no signing algorithm", [.sha512Preauth, .signing()]),
            ("two ciphers", [.sha512Preauth, .ciphers(gcm, SMBNegotiateConstants.aes128CCM)]),
            ("no cipher", [.sha512Preauth, .ciphers()]),
            ("duplicate signing context", [.sha512Preauth, .signing(gmac), .signing(SMBNegotiateConstants.aesCMAC)]),
            ("duplicate encryption context", [.sha512Preauth, .ciphers(gcm), .ciphers(SMBNegotiateConstants.noCommonCipher)]),
            ("duplicate preauth context", [.sha512Preauth, .sha512Preauth, .signing(gmac)])
        ]
        for (name, contexts) in malformed {
            let response = try negotiateResponse(
                dialect: SMBNegotiateConstants.dialect311,
                securityMode: SMBNegotiateConstants.signingEnabled,
                smb311Contexts: contexts
            )
            XCTAssertThrowsError(try SMBNegotiateCodec.decodeResponse(response), name)
        }
    }

    func testSMB311NoCommonCipherIsNotEncryptionSupport() throws {
        let response = try negotiateResponse(
            dialect: SMBNegotiateConstants.dialect311,
            securityMode: SMBNegotiateConstants.signingEnabled,
            smb311Contexts: [.sha512Preauth, .ciphers(SMBNegotiateConstants.noCommonCipher)]
        )
        let result = try SMBNegotiateCodec.decodeResponse(response)
        XCTAssertEqual(result.cipher, SMBNegotiateConstants.noCommonCipher)
        XCTAssertFalse(result.supportsEncryption)
    }

    func testSMB311ConnectUsesTheNegotiatedSigningAndCipher() async throws {
        let cmac = SMBNegotiateConstants.aesCMAC
        let cases: [(contexts: [NegotiateContextFixture], signing: SMBSessionSigningAlgorithm, encryption: SMBSessionEncryptionAlgorithm?)] = [
            ([.sha512Preauth], .aesCMAC, nil),
            ([.sha512Preauth, .ciphers(SMBNegotiateConstants.aes128CCM), .signing(cmac)], .aesCMAC, .aes128CCM),
            ([.sha512Preauth, .ciphers(SMBNegotiateConstants.aes128GCM), .signing(cmac)], .aesCMAC, .aes128GCM),
            ([.sha512Preauth, .ciphers(SMBNegotiateConstants.noCommonCipher), .signing(cmac)], .aesCMAC, nil),
            ([.sha512Preauth, .ciphers(SMBNegotiateConstants.aes256GCM), .signing(cmac)], .aesCMAC, .aes256GCM),
            ([.sha512Preauth, .ciphers(SMBNegotiateConstants.aes256CCM), .signing(cmac)], .aesCMAC, .aes256CCM)
        ]
        for testCase in cases {
            let session = try await connectSMB311(contexts: testCase.contexts)
            let crypto = await session.negotiatedCryptoForTesting()
            let hasSigningKey = await session.hasSigningKeyForTesting()
            await session.closeTransport(cause: "unit_test")
            XCTAssertEqual(crypto.signing, testCase.signing, "\(testCase.contexts.map(\.data))")
            XCTAssertTrue(hasSigningKey)
            XCTAssertEqual(crypto.encryptionKeyLength, testCase.encryption?.keyLength, "\(testCase.contexts.map(\.data))")
            if let encryption = testCase.encryption {
                XCTAssertEqual(crypto.encryption, encryption)
            }
        }
    }

    func testSMB311ConnectRejectsASigningAlgorithmWeDidNotOffer() async throws {
        for (label, value) in [("HMAC-SHA256", UInt16(0x0000)), ("AES-GMAC (issue 311)", SMBNegotiateConstants.aesGMAC)] {
            do {
                let session = try await connectSMB311(contexts: [.sha512Preauth, .signing(value)])
                await session.closeTransport(cause: "unit_test")
                XCTFail("expected \(label) (not offered) to be rejected")
            } catch SMBCodecError.invalidValue(let message) {
                XCTAssertTrue(message.contains("did not offer"), "\(label): \(message)")
            }
        }
    }

    // Issue 118: every outcome that leaves the session without an encryption key fails the connect
    // under requireEncryption, before TREE_CONNECT is sent.
    func testRequireEncryptionRejectsEveryPlaintextOutcome() async throws {
        let gcm = NegotiateContextFixture.ciphers(SMBNegotiateConstants.aes128GCM)
        let cmac = NegotiateContextFixture.signing(SMBNegotiateConstants.aesCMAC)
        let user = SMBCredential(username: "user", password: "pass")
        let cases: [(label: String, dialect: UInt16, capabilities: UInt32, contexts: [NegotiateContextFixture],
                     credential: SMBCredential, flags: UInt16)] = [
            ("3.1.1 without a cipher", SMBNegotiateConstants.dialect311, SMBNegotiateConstants.globalCapEncryption,
             [.sha512Preauth, cmac], user, 0),
            ("3.1.1 with no common cipher", SMBNegotiateConstants.dialect311, SMBNegotiateConstants.globalCapEncryption,
             [.sha512Preauth, .ciphers(SMBNegotiateConstants.noCommonCipher), cmac], user, 0),
            ("3.1.1 guest", SMBNegotiateConstants.dialect311, SMBNegotiateConstants.globalCapEncryption,
             [.sha512Preauth, gcm, cmac], user, SMB2SessionSetup.sessionFlagIsGuest),
            ("3.1.1 null", SMBNegotiateConstants.dialect311, SMBNegotiateConstants.globalCapEncryption,
             [.sha512Preauth, gcm, cmac], user, SMB2SessionSetup.sessionFlagIsNull),
            ("3.1.1 anonymous", SMBNegotiateConstants.dialect311, SMBNegotiateConstants.globalCapEncryption,
             [.sha512Preauth, gcm, cmac], .anonymous, 0),
            ("3.0.2 without CAP_ENCRYPTION", SMBNegotiateConstants.dialect302, 0, [], user, 0),
            ("3.0.2 guest", SMBNegotiateConstants.dialect302, SMBNegotiateConstants.globalCapEncryption, [], user,
             SMB2SessionSetup.sessionFlagIsGuest),
            ("3.0.2 demanding encryption without CAP_ENCRYPTION", SMBNegotiateConstants.dialect302, 0, [], user,
             SMB2SessionSetup.sessionFlagEncryptData)
        ]
        for testCase in cases {
            let transport = InMemoryTransport(inbound: try frame([
                negotiateResponse(
                    dialect: testCase.dialect,
                    securityMode: SMBNegotiateConstants.signingEnabled,
                    capabilities: testCase.capabilities,
                    smb311Contexts: testCase.contexts
                ),
                SMBTestWire.sessionSetupChallengeResponse(messageId: 1, sessionId: sessionId),
                sessionSetupSuccessResponse(messageId: 2, sessionId: sessionId, flags: testCase.flags),
                treeConnectResponse(messageId: 3, sessionId: sessionId)
            ]))
            do {
                _ = try await SMBClient.connect(
                    host: "server",
                    share: "share",
                    credential: testCase.credential,
                    securityPolicy: SMBSecurityPolicy(requireEncryption: true),
                    makeTransport: { transport }
                )
                XCTFail("\(testCase.label): expected the connect to fail")
            } catch SMBError.securityPolicyNotMet(let message) {
                XCTAssertTrue(message.contains("encryption is required"), "\(testCase.label): \(message)")
            }
            let outbound = try SMBTestWire.unframed(transport.outbound)
            XCTAssertFalse(
                outbound.contains { (try? SMB2Header.decode($0).command) == SMB2Commands.treeConnect },
                testCase.label
            )
        }
    }

    func testRequireEncryptionAcceptsAnEncryptedSessionAndReportsIt() async throws {
        let session = try await connectSMB311(
            contexts: [.sha512Preauth, .ciphers(SMBNegotiateConstants.aes128GCM), .signing(SMBNegotiateConstants.aesCMAC)],
            securityPolicy: SMBSecurityPolicy(requireEncryption: true)
        )
        let security = await session.negotiatedSecurity()
        await session.closeTransport(cause: "unit_test")
        let afterClose = await session.negotiatedSecurity()
        XCTAssertNil(afterClose, "a closed connection must not be reported as the current one")
        XCTAssertEqual(security, SMBNegotiatedSecurity(
            dialect: .smb311, signing: .aesCMAC, encryption: .aes128GCM, isGuest: false, isNull: false, isAnonymous: false
        ))
        XCTAssertEqual(security?.isEncrypted, true)
        XCTAssertEqual(security?.isSigned, false, "an encrypted session sends no signatures")
    }

    func testAServerThatDemandsEncryptionIsAcceptedOnceACipherIsNegotiated() async throws {
        let session = try await connectSMB311(
            contexts: [.sha512Preauth, .ciphers(SMBNegotiateConstants.aes128GCM), .signing(SMBNegotiateConstants.aesCMAC)],
            sessionFlags: SMB2SessionSetup.sessionFlagEncryptData
        )
        let security = await session.negotiatedSecurity()
        await session.closeTransport(cause: "unit_test")
        XCTAssertEqual(security?.isEncrypted, true)
    }

    func testMinimumDialectNarrowsTheOfferAndRejectsALowerSelection() async throws {
        for (minimum, offered) in [
            (SMBDialect.smb300, [SMBNegotiateConstants.dialect300, SMBNegotiateConstants.dialect302, SMBNegotiateConstants.dialect311]),
            (.smb302, [SMBNegotiateConstants.dialect302, SMBNegotiateConstants.dialect311]),
            (.smb311, [SMBNegotiateConstants.dialect311])
        ] {
            let transport = InMemoryTransport(inbound: try frame([
                negotiateResponse(dialect: SMBNegotiateConstants.dialect300, securityMode: SMBNegotiateConstants.signingEnabled)
            ]))
            let session = SMBSession(
                host: "server",
                port: 445,
                credential: SMBCredential(username: "user", password: "pass"),
                transport: transport,
                securityPolicy: SMBSecurityPolicy(minimumDialect: minimum)
            )
            do {
                try await session.connect()
                if minimum > .smb300 { XCTFail("\(minimum): expected 3.0 to be rejected") }
            } catch SMBError.securityPolicyNotMet(let message) {
                XCTAssertGreaterThan(minimum, .smb300, message)
                XCTAssertTrue(message.contains("selected SMB 3.0,"), message)
                XCTAssertTrue(message.contains("minimum \(minimum.displayName)"), message)
            } catch {
                // With minimum 3.0 the script ends after NEGOTIATE, so SESSION_SETUP fails on the transport.
                XCTAssertEqual(minimum, .smb300, "\(error)")
            }
            await session.closeTransport(cause: "unit_test")
            let negotiate = try XCTUnwrap(try SMBTestWire.unframed(transport.outbound).first)
            XCTAssertEqual(offeredDialects(in: negotiate), offered, "\(minimum)")
        }
    }

    /// A server that shares none of the offered dialects answers NEGOTIATE with STATUS_NOT_SUPPORTED (MS-SMB2 3.3.5.4;
    /// Samba with `server max protocol = SMB3_02` does so for an offer of 3.1.1 only, measured in E2E). With a raised minimum
    /// that is the policy not being met; with the full 3.x offer the server's status is kept (issue 304).
    func testANegotiateThatSharesNoOfferedDialectNamesThePolicyOrKeepsTheStatus() async throws {
        for minimum in [SMBDialect.smb300, .smb302, .smb311] {
            let transport = InMemoryTransport(inbound: try frame([
                smb2StatusResponse(status: SMB2Status.notSupported, command: SMB2Commands.negotiate, messageId: 0, treeId: 0)
            ]))
            let session = SMBSession(
                host: "server",
                port: 445,
                credential: SMBCredential(username: "user", password: "pass"),
                transport: transport,
                securityPolicy: SMBSecurityPolicy(minimumDialect: minimum)
            )
            do {
                try await session.connect()
                XCTFail("\(minimum): expected the refused NEGOTIATE to fail connect")
            } catch SMBError.securityPolicyNotMet(let message) {
                XCTAssertGreaterThan(minimum, .smb300, message)
                XCTAssertTrue(message.contains("minimum \(minimum.displayName)"), message)
            } catch SMBError.unsupported(let status, let operation) {
                XCTAssertEqual(minimum, .smb300)
                XCTAssertEqual(status, SMB2Status.notSupported)
                XCTAssertEqual(operation, "NEGOTIATE")
            } catch {
                XCTFail("\(minimum): \(String(reflecting: error))")
            }
            await session.closeTransport(cause: "unit_test")
        }
    }

    func testNegotiatedSecurityReportsAGuestSessionAsNeitherSignedNorEncrypted() async throws {
        let transport = InMemoryTransport(inbound: try frame([
            negotiateResponse(dialect: SMBNegotiateConstants.dialect311, securityMode: SMBNegotiateConstants.signingEnabled),
            SMBTestWire.sessionSetupChallengeResponse(messageId: 1, sessionId: sessionId),
            sessionSetupSuccessResponse(messageId: 2, sessionId: sessionId, flags: SMB2SessionSetup.sessionFlagIsGuest),
            treeConnectResponse(messageId: 3, sessionId: sessionId)
        ]))
        let clientSession = try await SMBClient.connect(
            host: "server",
            share: "share",
            credential: .anonymous,
            makeTransport: { transport }
        )
        let security = try await clientSession.negotiatedSecurity()
        await clientSession.wireSessionForTesting().closeTransport(cause: "unit_test")
        XCTAssertEqual(security, SMBNegotiatedSecurity(
            dialect: .smb311, signing: nil, encryption: nil, isGuest: true, isNull: false, isAnonymous: true
        ))
        XCTAssertFalse(security.isSigned)
    }

    func testReconnectIsHeldToTheSecurityPolicy() async throws {
        let plaintextServer = InMemoryTransport(inbound: try frame([
            negotiateResponse(dialect: SMBNegotiateConstants.dialect311, securityMode: SMBNegotiateConstants.signingEnabled),
            SMBTestWire.sessionSetupChallengeResponse(messageId: 1, sessionId: sessionId),
            sessionSetupSuccessResponse(messageId: 2, sessionId: sessionId, flags: 0),
            treeConnectResponse(messageId: 3, sessionId: sessionId)
        ]))
        let client = SMBClientSession(
            session: SMBSession(host: "server", port: 445, credential: .anonymous, transport: InMemoryTransport()),
            treeId: treeId,
            reconnectInfo: SMBClientSession.ReconnectInfo(
                host: "server",
                port: 445,
                share: "share",
                credentialProvider: { SMBCredential(username: "user", password: "pass") },
                makeTransport: { plaintextServer },
                requestTimeout: nil,
                requestTimeoutSleeper: { try await Task.sleep(for: $0) },
                securityPolicy: SMBSecurityPolicy(requireEncryption: true),
                warningHandler: nil
            )
        )
        do {
            try await client.reconnectForTesting(onRequest: {})
            XCTFail("expected the reconnect to a plaintext server to fail")
        } catch SMBError.securityPolicyNotMet {}
        let outbound = try SMBTestWire.unframed(plaintextServer.outbound)
        XCTAssertFalse(outbound.contains { (try? SMB2Header.decode($0).command) == SMB2Commands.treeConnect })
        await client.close()
    }

    // The policy given to SMBClient.connect must reach the reconnect: the first server is 3.1.1 (anonymous,
    // so TREE_CONNECT needs no signature), the reconnect lands on 3.0 and is refused by minimumDialect.
    func testConnectHandsItsSecurityPolicyToTheReconnect() async throws {
        let firstServer = InMemoryTransport(inbound: try frame([
            negotiateResponse(dialect: SMBNegotiateConstants.dialect311, securityMode: SMBNegotiateConstants.signingEnabled),
            SMBTestWire.sessionSetupChallengeResponse(messageId: 1, sessionId: sessionId),
            sessionSetupSuccessResponse(messageId: 2, sessionId: sessionId, flags: SMB2SessionSetup.sessionFlagIsGuest),
            treeConnectResponse(messageId: 3, sessionId: sessionId)
        ]))
        let downgradedServer = InMemoryTransport(inbound: try frame([
            negotiateResponse(dialect: SMBNegotiateConstants.dialect300, securityMode: SMBNegotiateConstants.signingEnabled)
        ]))
        let servers = SMBTestTransportQueue([firstServer, downgradedServer])
        let client = try await SMBClient.connect(
            host: "server",
            share: "share",
            credential: .anonymous,
            securityPolicy: SMBSecurityPolicy(minimumDialect: .smb311),
            makeTransport: { servers.next() }
        )
        do {
            try await client.reconnectForTesting(onRequest: {})
            XCTFail("expected the reconnect to a 3.0 server to be refused")
        } catch SMBError.securityPolicyNotMet {}
        XCTAssertEqual(servers.handedOut, 2)
        await client.close()
    }

    func testEachConnectSendsAFreshNonZeroPreauthSalt() async throws {
        var salts: [[UInt8]] = []
        for _ in 0..<2 {
            let transport = try negotiateOnlyTransport()
            let session = SMBSession(
                host: "server",
                port: 445,
                credential: SMBCredential(username: "user", password: "pass"),
                transport: transport
            )
            // The script ends after NEGOTIATE, so SESSION_SETUP fails on the transport.
            _ = try? await session.connect()
            await session.closeTransport(cause: "unit_test")
            salts.append(try preauthSalt(sentOn: transport))
        }

        assertFreshNonZeroSalts(salts)
    }

    func testEachProbeSendsAFreshNonZeroPreauthSalt() async throws {
        var salts: [[UInt8]] = []
        for _ in 0..<2 {
            let transport = try negotiateOnlyTransport()
            _ = try await SMBProbe.probe(host: "server", makeTransport: { transport })
            salts.append(try preauthSalt(sentOn: transport))
        }

        assertFreshNonZeroSalts(salts)
    }

    private func negotiateOnlyTransport() throws -> InMemoryTransport {
        InMemoryTransport(inbound: try frame([
            negotiateResponse(dialect: SMBNegotiateConstants.dialect300, securityMode: SMBNegotiateConstants.signingEnabled)
        ]))
    }

    private func assertFreshNonZeroSalts(_ salts: [[UInt8]], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(salts.map(\.count), [32, 32], file: file, line: line)
        XCTAssertFalse(salts.contains(Array(repeating: 0, count: 32)), file: file, line: line)
        XCTAssertNotEqual(salts[0], salts[1], file: file, line: line)
    }

    private func preauthSalt(sentOn transport: InMemoryTransport) throws -> [UInt8] {
        try preauthSalt(in: try XCTUnwrap(try SMBTestWire.unframed(transport.outbound).first))
    }

    private func preauthSalt(in negotiate: [UInt8]) throws -> [UInt8] {
        guard negotiate.count >= 98 else { throw SMBCodecError.truncated }
        var offset = Int(readUInt32LE(negotiate, at: 92))
        for _ in 0..<Int(readUInt16LE(negotiate, at: 96)) {
            guard offset + 8 <= negotiate.count else { throw SMBCodecError.truncated }
            let type = readUInt16LE(negotiate, at: offset)
            let dataLength = Int(readUInt16LE(negotiate, at: offset + 2))
            let data = offset + 8
            guard data + dataLength <= negotiate.count else { throw SMBCodecError.truncated }
            if type == SMBNegotiateConstants.preauthContext {
                guard dataLength >= 4 else { throw SMBCodecError.truncated }
                let hashCount = Int(readUInt16LE(negotiate, at: data))
                let saltLength = Int(readUInt16LE(negotiate, at: data + 2))
                let saltStart = data + 4 + 2 * hashCount
                guard saltStart + saltLength <= data + dataLength else { throw SMBCodecError.truncated }
                return Array(negotiate[saltStart..<saltStart + saltLength])
            }
            offset = (data + dataLength + 7) & ~7
        }
        throw SMBCodecError.invalidValue("NEGOTIATE request has no preauth integrity context")
    }

    /// NEGOTIATE request: DialectCount at body offset 2, Dialects at body offset 36.
    private func offeredDialects(in negotiate: [UInt8]) -> [UInt16] {
        let count = Int(negotiate[66]) | Int(negotiate[67]) << 8
        return (0..<count).map { UInt16(negotiate[100 + 2 * $0]) | UInt16(negotiate[101 + 2 * $0]) << 8 }
    }

    enum FinalSessionSetupSigning {
        case unsigned
        /// SMB2_FLAGS_SIGNED with a zero signature.
        case flagOnly
        /// Signed with the key the server derives from `signer`'s password.
        case signed(SMBCredential)

        var setsFlagWithoutSigning: Bool {
            if case .flagOnly = self { return true }
            return false
        }
    }

    // Issue 201 §1 (MS-SMB2 §3.2.5.3.1): a 3.1.1 final SESSION_SETUP response must carry SMB2_FLAGS_SIGNED.
    func testSMB311FinalSessionSetupResponseWithoutTheSignedFlagIsRefused() async throws {
        do {
            let session = try await connectSMB311(contexts: [.sha512Preauth], finalResponse: .unsigned)
            await session.closeTransport(cause: "unit_test")
            XCTFail("expected an unsigned final SESSION_SETUP response to be refused")
        } catch SMBError.protocolError(let message) {
            XCTAssertTrue(message.contains("not signed"), message)
        }
    }

    // Issue 164's guest / null refusal keeps its error when the response is also unsigned, as a server does not
    // sign a guest session's response.
    func testSMB311GuestMappingIsRefusedAsGuestBeforeTheSignedCheck() async throws {
        for flag in [SMB2SessionSetup.sessionFlagIsGuest, SMB2SessionSetup.sessionFlagIsNull] {
            do {
                let session = try await connectSMB311(contexts: [.sha512Preauth], sessionFlags: flag, finalResponse: .unsigned)
                await session.closeTransport(cause: "unit_test")
                XCTFail("expected flag \(flag) to be refused")
            } catch SMBError.protocolError(let message) {
                XCTAssertTrue(message.contains("guest or null"), message)
            }
        }
    }

    func testSMB311ConnectRefusedAfterAuthenticationReleasesTheCredential() async throws {
        let refusals: [(label: String, flags: UInt16, policy: SMBSecurityPolicy, finalResponse: FinalSessionSetupSigning)] = [
            ("no cipher under requireEncryption", 0, SMBSecurityPolicy(requireEncryption: true), .flagOnly),
            ("mapped to guest", SMB2SessionSetup.sessionFlagIsGuest, SMBSecurityPolicy(), .flagOnly),
            ("unsigned final response", 0, SMBSecurityPolicy(), .unsigned)
        ]
        for refusal in refusals {
            let session = try smb311Session(
                contexts: [.sha512Preauth],
                sessionFlags: refusal.flags,
                securityPolicy: refusal.policy,
                finalResponse: refusal.finalResponse
            )
            do {
                try await session.connect()
                XCTFail("\(refusal.label): expected the connect to be refused")
            } catch is SMBError {
                let retainsCredential = await session.retainsAuthenticationCredentialForTesting()
                XCTAssertFalse(retainsCredential, refusal.label)
            }
            await session.closeTransport(cause: "unit_test")
        }
    }

    func testSMB311ConnectPreparesTheSigningContext() async throws {
        let session = try await connectSMB311(contexts: [.sha512Preauth])
        let isPrepared = await session.hasPreparedSigningContextForTesting()
        XCTAssertTrue(isPrepared)
        await session.closeTransport(cause: "unit_test")
    }

    // §3.2.5.1.3: the signature is verified only when Session.SigningRequired.
    func testSMB311FinalSessionSetupSignatureIsVerifiedOnlyWhenSigningIsRequired() async throws {
        let user = SMBCredential(username: "user", password: "pass")
        let other = SMBCredential(username: "user", password: "other")
        let session = try await connectSMB311(contexts: [.sha512Preauth], signingRequired: true, finalResponse: .signed(user))
        await session.closeTransport(cause: "unit_test")
        let optional = try await connectSMB311(contexts: [.sha512Preauth], signingRequired: false, finalResponse: .signed(other))
        await optional.closeTransport(cause: "unit_test")
        do {
            let refused = try await connectSMB311(contexts: [.sha512Preauth], signingRequired: true, finalResponse: .signed(other))
            await refused.closeTransport(cause: "unit_test")
            XCTFail("expected a final SESSION_SETUP response signed with another key to be refused")
        } catch SMBCodecError.invalidValue(let message) {
            XCTAssertTrue(message.contains("signature verification failed"), message)
        }
    }

    // The AES-256 exception in `verifyFinalSessionSetupResponse`: the signing key's L under an AES-256 cipher is
    // unverified against Windows (issue 117), so the MAC is not checked there. Remove this test with the exception.
    func testSMB311FinalSessionSetupSignatureIsNotVerifiedUnderAnAES256Cipher() async throws {
        let other = SMBCredential(username: "user", password: "other")
        let cmac = NegotiateContextFixture.signing(SMBNegotiateConstants.aesCMAC)
        for cipher in [SMBNegotiateConstants.aes256GCM, SMBNegotiateConstants.aes256CCM] {
            let session = try await connectSMB311(
                contexts: [.sha512Preauth, .ciphers(cipher), cmac],
                signingRequired: true,
                finalResponse: .signed(other)
            )
            await session.closeTransport(cause: "unit_test")
        }
        do {
            let unsigned = try await connectSMB311(
                contexts: [.sha512Preauth, .ciphers(SMBNegotiateConstants.aes256GCM), cmac],
                signingRequired: true,
                finalResponse: .unsigned
            )
            await unsigned.closeTransport(cause: "unit_test")
            XCTFail("expected the SIGNED check to run under an AES-256 cipher too")
        } catch SMBError.protocolError(let message) {
            XCTAssertTrue(message.contains("not signed"), message)
        }
        do {
            let refused = try await connectSMB311(
                contexts: [.sha512Preauth, .ciphers(SMBNegotiateConstants.aes128GCM), cmac],
                signingRequired: true,
                finalResponse: .signed(other)
            )
            await refused.closeTransport(cause: "unit_test")
            XCTFail("expected an AES-128 session to verify the final SESSION_SETUP signature")
        } catch SMBCodecError.invalidValue(let message) {
            XCTAssertTrue(message.contains("signature verification failed"), message)
        }
    }

    // Issue 201 §3: an anonymous credential that also names a user or holds a secret would log on anonymously
    // and skip issue 164's guest refusal; both ways of building one are refused before anything is sent.
    func testAnonymousCredentialCarryingAUserOrSecretIsRefusedBeforeAnyTraffic() async throws {
        var named = SMBCredential.anonymous
        named.username = "user"
        var secret = SMBCredential.anonymous
        secret.password = "pass"
        var flagged = SMBCredential(username: "user", password: "pass")
        flagged.isAnonymous = true
        var hashed = try SMBCredential(username: "", ntHash: Array(repeating: 1, count: 16))
        hashed.isAnonymous = true
        var domained = SMBCredential.anonymous
        domained.domain = "CORP"
        for (label, credential) in [
            ("username", named), ("password", secret), ("flag", flagged), ("hash", hashed), ("domain", domained)
        ] {
            let transport = SMBValidateNegotiateScriptTransport(inbound: [])
            let session = SMBSession(host: "server", port: 445, credential: credential, transport: transport)
            do {
                try await session.connect()
                XCTFail("\(label): expected the credential to be refused")
            } catch SMBCodecError.invalidValue(let message) {
                XCTAssertTrue(message.contains("anonymous credential"), "\(label): \(message)")
            }
            XCTAssertTrue(transport.connectedHosts.isEmpty, "\(label): the server must not be contacted")
            XCTAssertTrue(transport.outbound.isEmpty, "\(label): nothing may be sent")
            await session.closeTransport(cause: "unit_test")
        }
    }

    private func connectSMB311(
        contexts: [NegotiateContextFixture],
        credential: SMBCredential = SMBCredential(username: "user", password: "pass"),
        sessionFlags: UInt16 = 0,
        securityPolicy: SMBSecurityPolicy = SMBSecurityPolicy(),
        signingRequired: Bool = false,
        finalResponse: FinalSessionSetupSigning = .flagOnly
    ) async throws -> SMBSession {
        let session = try smb311Session(
            contexts: contexts,
            credential: credential,
            sessionFlags: sessionFlags,
            securityPolicy: securityPolicy,
            signingRequired: signingRequired,
            finalResponse: finalResponse
        )
        do {
            try await session.connect()
        } catch {
            await session.closeTransport(cause: "unit_test")
            throw error
        }
        return session
    }

    /// Not connected yet; the scripted server answers one SMB 3.1.1 handshake.
    private func smb311Session(
        contexts: [NegotiateContextFixture],
        credential: SMBCredential = SMBCredential(username: "user", password: "pass"),
        sessionFlags: UInt16 = 0,
        securityPolicy: SMBSecurityPolicy = SMBSecurityPolicy(),
        signingRequired: Bool = false,
        finalResponse: FinalSessionSetupSigning = .flagOnly
    ) throws -> SMBSession {
        let inner = InMemoryTransport(inbound: try frame([
            negotiateResponse(
                dialect: SMBNegotiateConstants.dialect311,
                securityMode: SMBNegotiateConstants.signingEnabled | (signingRequired ? SMBNegotiateConstants.signingRequired : 0),
                smb311Contexts: contexts
            ),
            SMBTestWire.sessionSetupChallengeResponse(messageId: 1, sessionId: sessionId),
            sessionSetupSuccessResponse(
                messageId: 2, sessionId: sessionId, flags: sessionFlags, signedFlag: finalResponse.setsFlagWithoutSigning
            )
        ]))
        let transport: SMBTransport
        switch finalResponse {
        case .unsigned, .flagOnly: transport = inner
        case .signed(let signer): transport = SMBSessionSetupSigningTransport(inner, credential: signer, algorithm: .aesCMAC)
        }
        return SMBSession(
            host: "server",
            port: 445,
            credential: credential,
            transport: transport,
            securityPolicy: securityPolicy
        )
    }

    func testValidateNegotiateRequestIsSignedBeforeSessionEncryption() async throws {
        let run = await runTreeConnect(response: .encrypted(outputLength: 24), encryptedSession: true)
        XCTAssertEqual(run.treeId, treeId)
        let packets = try SMBTestWire.unframed(run.outbound)
        XCTAssertEqual(packets.count, 2)
        XCTAssertTrue(packets[1].starts(with: SMB3TransformHeader.protocolId))
        let transform = try SMB3TransformHeader.decode(packets[1])
        let ciphertext = Array(packets[1].dropFirst(SMB3TransformHeader.encodedSize))
        let request = try AESCCM.open(
            key: signingKey,
            nonce: Array(transform.nonce.prefix(11)),
            ciphertext: ciphertext,
            authenticatedData: transform.authenticatedData(),
            tag: transform.signature
        )
        let header = try SMB2Header.decode(request)
        XCTAssertEqual(header.command, SMB2Commands.ioctl)
        XCTAssertNotEqual(header.flags & SMB2Flags.signed, 0)
        XCTAssertNotEqual(header.signature, Array(repeating: 0, count: 16))
        let normalizedRequest = testPacketSignatureInput(request)
        let expectedSignature = try SMBSessionSigning.signature(
            algorithm: .aesCMAC,
            key: signingKey,
            packet: normalizedRequest,
            sender: .client
        )
        XCTAssertEqual(header.signature, expectedSignature)
    }

    func testValidateNegotiatePlaintextExceptionStillRedactsWhenEncryptionKeyExists() async throws {
        let capture = SMBTraceLogCapture()
        let logger = SMBSessionDebugLogger(
            configuration: SMBSessionDebugConfiguration(enabled: true, traceWire: true, traceWireFull: true),
            sink: { capture.append($0) }
        )
        let negotiateRequest = try requestSnapshot()
        let validationResponse = try validateResponse(
            protection: .signed(outputLength: 24),
            capabilities: SMBNegotiateConstants.globalCapEncryption,
            guidBytes: serverGuidBytes,
            securityMode: SMBNegotiateConstants.signingEnabled | SMBNegotiateConstants.signingRequired,
            dialect: SMBNegotiateConstants.dialect302
        )
        let encryptedTreeConnectResponse = try encryptServerPacket(
            treeConnectResponse(messageId: 0, sessionId: sessionId),
            key: signingKey,
            invalidTag: false
        )
        let inbound = try frame([encryptedTreeConnectResponse, validationResponse])
        let transport = InMemoryTransport(
            inbound: inbound,
            mode: .sendGatedWaitUntilClosed,
            responseIdentityOverrides: [
                SMBWireRequestIdentity(messageId: 0, command: SMB2Commands.treeConnect),
                SMBWireRequestIdentity(messageId: 1, command: SMB2Commands.ioctl)
            ],
            allowedUnansweredRequests: [],
            requestDecoder: smbEncryptedRequestDecoder(key: signingKey)
        )
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: signingKey,
            debugLogger: logger,
            unconnectedTreeIds: .refuse
        )
        await session.installValidateNegotiateStateForTesting(
            snapshot: negotiateRequest,
            serverResult: try serverResult(),
            sessionId: sessionId,
            sessionFlags: 0,
            encryptionKey: signingKey,
            decryptionKey: signingKey
        )

        let connectedTreeId = try await session.treeConnect(share: "share")
        XCTAssertEqual(connectedTreeId, treeId)
        let packets = try SMBTestWire.unframed(transport.outbound)
        XCTAssertEqual(packets.count, 2)
        XCTAssertTrue(packets[0].starts(with: SMB3TransformHeader.protocolId))
        XCTAssertFalse(packets[1].starts(with: SMB3TransformHeader.protocolId))
        let validationRequest = try SMB2ValidateNegotiateInfo.encodeRequest(
            messageId: 1,
            sessionId: sessionId,
            treeId: treeId,
            snapshot: negotiateRequest
        )
        XCTAssertEqual(try SMB2Header.decode(packets[1]).command, SMB2Commands.ioctl)
        XCTAssertTrue(capture.messages.contains {
            $0.hasPrefix("FSCTL_VALIDATE_NEGOTIATE_INFO request") &&
                $0.contains("<redacted; encrypted session plaintext>")
        })
        XCTAssertTrue(capture.messages.contains {
            $0.hasPrefix("SMB response (\(validationResponse.count) bytes): ") &&
                $0.contains("<redacted; encrypted session plaintext>")
        })
        XCTAssertFalse(capture.messages.joined(separator: "\n").contains(SMBDebug.hex(validationRequest)))
        XCTAssertFalse(capture.messages.joined(separator: "\n").contains(SMBDebug.hex(validationResponse)))
        let counts = await session.validateNegotiateCountsForTesting()
        XCTAssertEqual(counts.sent, 1)
        XCTAssertEqual(counts.succeeded, 1)
        await session.closeTransport(cause: "validate_negotiate_trace_redaction_test")
    }

    private enum Protection {
        case signed(outputLength: Int)
        case short
        case unsigned(outputLength: Int)
        case corruptSignature(outputLength: Int)
        case encrypted(outputLength: Int)
        case corruptAEAD(outputLength: Int)
        case error(status: UInt32)
        case outOfRange
    }

    private struct RunResult {
        let treeId: UInt32?
        let error: String?
        let counts: (sent: Int, succeeded: Int)
        let wasClosed: Bool
        let outbound: [UInt8]
    }

    private func runTreeConnect(
        response protection: Protection,
        negotiateSecurityMode: UInt16 = 0x0003,
        responseCapabilities: UInt32 = 0x0000_0040,
        responseGuidBytes: [UInt8]? = nil,
        responseSecurityMode: UInt16? = nil,
        responseDialect: UInt16 = SMBNegotiateConstants.dialect302,
        encryptedSession: Bool = false,
        sessionDemandsEncryption: Bool? = nil,
        shareFlags: UInt32 = 0,
        securityPolicy: SMBSecurityPolicy = SMBSecurityPolicy()
    ) async -> RunResult {
        do {
            let guidBytes = responseGuidBytes ?? serverGuidBytes
            let response = try validateResponse(
                protection: protection,
                capabilities: responseCapabilities,
                guidBytes: guidBytes,
                securityMode: responseSecurityMode ?? negotiateSecurityMode,
                dialect: responseDialect
            )
            let treeConnectReply = try treeConnectResponse(messageId: 0, sessionId: sessionId, shareFlags: shareFlags)
            let protectedTreeConnectReply = encryptedSession
                ? try encryptServerPacket(treeConnectReply, key: signingKey, invalidTag: false)
                : try signedTestPacket(
                    treeConnectReply,
                    algorithm: .aesCMAC,
                    key: signingKey,
                    sender: .server
                )
            let responses = try frame([protectedTreeConnectReply, response])
            let requestEncryptionKey = signingKey
            let transport = InMemoryTransport(
                inbound: responses,
                mode: .sendGatedWaitUntilClosed,
                responseIdentityOverrides: [
                    SMBWireRequestIdentity(messageId: 0, command: SMB2Commands.treeConnect),
                    SMBWireRequestIdentity(messageId: 1, command: SMB2Commands.ioctl)
                ],
                allowedUnansweredRequests: [],
                requestDecoder: smbEncryptedRequestDecoder(key: requestEncryptionKey)
            )
            let session = SMBSession(
                host: "server",
                port: 445,
                credential: SMBCredential(username: "user", password: "pass"),
                transport: transport,
                securityPolicy: securityPolicy,
                signingKey: signingKey,
                signingRequired: (negotiateSecurityMode & SMBNegotiateConstants.signingRequired) != 0,
                unconnectedTreeIds: .refuse
            )
            await session.installValidateNegotiateStateForTesting(
                snapshot: try requestSnapshot(),
                serverResult: try serverResult(rawSecurityMode: negotiateSecurityMode),
                sessionId: sessionId,
                sessionFlags: (sessionDemandsEncryption ?? encryptedSession) ? SMB2SessionSetup.sessionFlagEncryptData : 0,
                encryptionKey: encryptedSession ? signingKey : nil,
                decryptionKey: encryptedSession ? signingKey : nil
            )

            var tree: UInt32?
            var errorDescription: String?
            do {
                tree = try await SMBValidationHangGuard.run(label: "TREE_CONNECT and VNI transaction") {
                    try await session.treeConnect(share: "share")
                }
            } catch let timeout as SMBIssue102WaitTimeout {
                XCTFail("the tree connect hung: \(timeout)")
                errorDescription = String(describing: timeout)
            } catch {
                errorDescription = String(describing: error)
            }
            let counts = await session.validateNegotiateCountsForTesting()
            let closed = await session.isTransportClosedForTesting()
            let outbound = transport.outbound
            await session.closeTransport(cause: "unit_test")
            return RunResult(treeId: tree, error: errorDescription, counts: counts, wasClosed: closed, outbound: outbound)
        } catch {
            return RunResult(treeId: nil, error: String(describing: error), counts: (0, 0), wasClosed: false, outbound: [])
        }
    }

    private func validateResponse(
        protection: Protection,
        capabilities: UInt32,
        guidBytes: [UInt8],
        securityMode: UInt16,
        dialect: UInt16
    ) throws -> [UInt8] {
        switch protection {
        case .error(let status):
            return try signedTestPacket(
                ioctlError(status: status, messageId: 1), algorithm: .aesCMAC, key: signingKey, sender: .server
            )
        case .outOfRange:
            let packet = try ioctlSuccess(
                capabilities: capabilities,
                guidBytes: guidBytes,
                securityMode: securityMode,
                dialect: dialect,
                outputOffset: 500,
                outputCount: 100
            )
            return try signedTestPacket(packet, algorithm: .aesCMAC, key: signingKey, sender: .server)
        case .signed(let outputLength):
            return try signedTestPacket(
                ioctlSuccess(capabilities: capabilities, guidBytes: guidBytes, securityMode: securityMode, dialect: dialect, outputLength: outputLength),
                algorithm: .aesCMAC,
                key: signingKey,
                sender: .server
            )
        case .short:
            return try signedTestPacket(
                ioctlSuccess(
                    capabilities: capabilities,
                    guidBytes: guidBytes,
                    securityMode: securityMode,
                    dialect: dialect,
                    outputLength: 24,
                    outputCount: 23
                ),
                algorithm: .aesCMAC,
                key: signingKey,
                sender: .server
            )
        case .unsigned(let outputLength):
            return try ioctlSuccess(capabilities: capabilities, guidBytes: guidBytes, securityMode: securityMode, dialect: dialect, outputLength: outputLength)
        case .corruptSignature(let outputLength):
            var packet = try signedTestPacket(
                ioctlSuccess(capabilities: capabilities, guidBytes: guidBytes, securityMode: securityMode, dialect: dialect, outputLength: outputLength),
                algorithm: .aesCMAC,
                key: signingKey,
                sender: .server
            )
            packet[48] ^= 0x01
            return packet
        case .encrypted(let outputLength):
            let packet = try ioctlSuccess(capabilities: capabilities, guidBytes: guidBytes, securityMode: securityMode, dialect: dialect, outputLength: outputLength)
            return try encryptServerPacket(packet, key: signingKey, invalidTag: false)
        case .corruptAEAD(let outputLength):
            let packet = try ioctlSuccess(capabilities: capabilities, guidBytes: guidBytes, securityMode: securityMode, dialect: dialect, outputLength: outputLength)
            return try encryptServerPacket(packet, key: signingKey, invalidTag: true)
        }
    }

    private func requestSnapshot() throws -> SMBNegotiateRequestSnapshot {
        try SMBNegotiateRequestSnapshot(
            clientGuid: Array(repeating: 0, count: 16),
            capabilities: SMBNegotiateConstants.globalCapEncryption,
            securityMode: SMBNegotiateConstants.signingEnabled,
            dialects: SMBNegotiateCodec.authenticatedDialects
        )
    }

    private func serverResult(
        dialect: UInt16 = SMBNegotiateConstants.dialect302,
        rawSecurityMode: UInt16 = 0x0003
    ) throws -> SMBProbeResult {
        try SMBNegotiateCodec.decodeResponse(negotiateResponse(dialect: dialect, securityMode: rawSecurityMode))
    }

    private struct NegotiateContextFixture {
        var type: UInt16
        var data: [UInt8]

        static let sha512Preauth = Self(type: SMBNegotiateConstants.preauthContext, data: [1, 0, 0, 0, 1, 0])

        static func signing(_ algorithms: UInt16...) -> Self {
            Self(type: SMBNegotiateConstants.signingContext, data: algorithmList(algorithms))
        }

        static func ciphers(_ ciphers: UInt16...) -> Self {
            Self(type: SMBNegotiateConstants.encryptionContext, data: algorithmList(ciphers))
        }

        private static func algorithmList(_ values: [UInt16]) -> [UInt8] {
            var bytes: [UInt8] = [UInt8(values.count & 0xff), UInt8(values.count >> 8)]
            for value in values {
                bytes += [UInt8(value & 0xff), UInt8(value >> 8)]
            }
            return bytes
        }
    }

    private func negotiateResponse(
        dialect: UInt16,
        securityMode: UInt16,
        capabilities: UInt32 = SMBNegotiateConstants.globalCapEncryption,
        smb311Contexts: [NegotiateContextFixture] = [.sha512Preauth, .signing(SMBNegotiateConstants.aesCMAC)]
    ) throws -> [UInt8] {
        let contexts = dialect == SMBNegotiateConstants.dialect311 ? smb311Contexts : []
        var packet = try SMB2Header(command: SMBNegotiateConstants.commandNegotiate, messageId: 0).encode()
        packet += Array(repeating: 0, count: 65)
        writeUInt16LE(65, to: &packet, at: 64)
        writeUInt16LE(securityMode, to: &packet, at: 66)
        writeUInt16LE(dialect, to: &packet, at: 68)
        writeUInt16LE(UInt16(contexts.count), to: &packet, at: 70)
        packet.replaceSubrange(72..<88, with: serverGuidBytes)
        writeUInt32LE(capabilities, to: &packet, at: 88)
        writeUInt32LE(1_048_576, to: &packet, at: 92)
        writeUInt32LE(1_048_576, to: &packet, at: 96)
        writeUInt32LE(1_048_576, to: &packet, at: 100)
        if !contexts.isEmpty {
            writeUInt32LE(136, to: &packet, at: 124)
            packet += Array(repeating: 0, count: 7)
            for (index, context) in contexts.enumerated() {
                SMBTestWire.appendContext(type: context.type, data: context.data, padTo8: index < contexts.count - 1, to: &packet)
            }
        }
        return packet
    }

    private func sessionSetupSuccessResponse(
        messageId: UInt64, sessionId: UInt64, flags: UInt16, signedFlag: Bool = false
    ) throws -> [UInt8] {
        var packet = try SMB2Header(
            command: SMB2Commands.sessionSetup,
            flags: signedFlag ? SMB2Flags.signed : 0,
            messageId: messageId,
            sessionId: sessionId
        ).encode()
        packet += [9, 0, UInt8(flags & 0xff), UInt8(flags >> 8), 72, 0, 0, 0]
        return packet
    }

    private func treeConnectResponse(
        messageId: UInt64,
        sessionId: UInt64,
        shareFlags: UInt32 = 0,
        capabilities: UInt32 = 0
    ) throws -> [UInt8] {
        try SMBTestWire.smb2TreeConnectResponse(
            treeId: treeId, shareType: 1, shareFlags: shareFlags, capabilities: capabilities, maximalAccess: 0x001f_01ff,
            messageId: messageId, sessionId: sessionId
        )
    }

    private func ioctlSuccess(
        capabilities: UInt32,
        guidBytes: [UInt8],
        securityMode: UInt16,
        dialect: UInt16,
        outputLength: Int = 24,
        outputOffset: UInt32 = 112,
        outputCount: UInt32? = nil,
        output: [UInt8]? = nil
    ) throws -> [UInt8] {
        var data: [UInt8] = []
        appendUInt32LE(capabilities, to: &data)
        data.append(contentsOf: guidBytes)
        appendUInt16LE(securityMode, to: &data)
        appendUInt16LE(dialect, to: &data)
        if let output {
            data = output
        } else if outputLength > data.count {
            data += Array(repeating: 0xa5, count: outputLength - data.count)
        } else if outputLength < data.count {
            data = Array(data.prefix(outputLength))
        }

        var packet = try SMB2Header(
            status: SMB2Status.success,
            command: SMB2Commands.ioctl,
            messageId: 1,
            treeId: treeId,
            sessionId: sessionId
        ).encode()
        packet += Array(repeating: 0, count: 48)
        writeUInt16LE(49, to: &packet, at: 64)
        writeUInt32LE(SMB2ValidateNegotiateInfo.ctlCode, to: &packet, at: 68)
        packet.replaceSubrange(72..<88, with: SMB2ValidateNegotiateInfo.fileId)
        writeUInt32LE(outputOffset, to: &packet, at: 96)
        writeUInt32LE(outputCount ?? UInt32(data.count), to: &packet, at: 100)
        writeUInt32LE(0, to: &packet, at: 104)
        if packet.count < Int(outputOffset) {
            packet += Array(repeating: 0, count: Int(outputOffset) - packet.count)
        }
        packet += data
        return packet
    }

    private func ioctlError(status: UInt32, messageId: UInt64) throws -> [UInt8] {
        var packet = try ioctlSuccess(
            capabilities: SMBNegotiateConstants.globalCapEncryption,
            guidBytes: serverGuidBytes,
            securityMode: 0x0003,
            dialect: SMBNegotiateConstants.dialect302
        )
        writeUInt32LE(status, to: &packet, at: 8)
        writeUInt64LE(messageId, to: &packet, at: 24)
        return packet
    }

    private func encryptServerPacket(_ packet: [UInt8], key: [UInt8], invalidTag: Bool) throws -> [UInt8] {
        let nonce = Array(UInt8(0x00)...UInt8(0x0a))
        var header = SMB3TransformHeader(
            signature: Array(repeating: 0, count: 16),
            nonce: nonce + Array(repeating: 0, count: 5),
            originalMessageSize: UInt32(packet.count),
            flags: SMB3TransformHeader.encryptedFlag,
            sessionId: sessionId
        )
        let sealed = try AESCCM.seal(
            key: key,
            nonce: nonce,
            plaintext: packet,
            authenticatedData: header.authenticatedData(),
            tagLength: 16
        )
        header.signature = sealed.tag
        if invalidTag { header.signature[0] ^= 1 }
        return try header.encode() + sealed.ciphertext
    }

    private func frame(_ packets: [[UInt8]]) throws -> [UInt8] {
        try packets.reduce(into: []) { result, packet in
            result.append(contentsOf: try DirectTCPFraming.frame(packet))
        }
    }

}

/// Hands out the given transports in order, one per `makeTransport` call.
private final class SMBTestTransportQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var transports: [InMemoryTransport]
    private var count = 0

    init(_ transports: [InMemoryTransport]) {
        self.transports = transports
    }

    var handedOut: Int {
        lock.withLock { count }
    }

    func next() -> SMBTransport {
        lock.withLock {
            count += 1
            return transports.isEmpty ? InMemoryTransport() : transports.removeFirst()
        }
    }
}
