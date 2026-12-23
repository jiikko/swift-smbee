import Foundation
import XCTest
@testable import SMBee

final class SMBNegotiatedSessionTests: SMBeeTestCase {
    private let serverGuid = UUID()

    func testOnlyACredentialedSMB30SessionRequiresNegotiateValidation() throws {
        let expectations: [(dialect: UInt16, isRequired: Bool)] = [
            (SMBNegotiateConstants.dialect300, true),
            (SMBNegotiateConstants.dialect302, true),
            (SMBNegotiateConstants.dialect311, false)
        ]
        for expected in expectations {
            let label = "dialect 0x" + String(expected.dialect, radix: 16)
            XCTAssertEqual(try negotiated(dialect: expected.dialect).requiresNegotiateValidation, expected.isRequired, label)
            XCTAssertFalse(
                try negotiated(dialect: expected.dialect, credentialIsAnonymous: true).requiresNegotiateValidation,
                "anonymous, \(label)"
            )
        }
    }

    func testNegotiateValidationIsSealedWhenThePolicyTheShareOrTheSessionDemandsEncryption() throws {
        XCTAssertFalse(try negotiated().sealsNegotiateValidation(shareEncryptionRequired: false))
        XCTAssertTrue(try negotiated().sealsNegotiateValidation(shareEncryptionRequired: true))
        XCTAssertTrue(
            try negotiated(policy: SMBSecurityPolicy(requireEncryption: true)).sealsNegotiateValidation(shareEncryptionRequired: false)
        )
        XCTAssertTrue(
            try negotiated(sessionFlags: SMB2SessionSetup.sessionFlagEncryptData).sealsNegotiateValidation(shareEncryptionRequired: false)
        )
        XCTAssertFalse(
            try negotiated(sessionFlags: SMB2SessionSetup.sessionFlagIsGuest).sealsNegotiateValidation(shareEncryptionRequired: false)
        )
    }

    func testNegotiateValidationAcceptsTheNegotiatedValuesAndRejectsEachChangedOne() throws {
        let negotiated = try negotiated()
        XCTAssertNoThrow(try negotiated.checkNegotiateValidation(validated()))

        let changed: [(label: String, response: SMB2ValidateNegotiateInfoResponse)] = [
            ("capabilities", validated(capabilities: 0)),
            ("server guid", validated(serverGuid: UUID())),
            ("security mode", validated(securityMode: SMBNegotiateConstants.signingEnabled)),
            ("dialect", validated(dialect: SMBNegotiateConstants.dialect300))
        ]
        for change in changed {
            XCTAssertThrowsError(try negotiated.checkNegotiateValidation(change.response), change.label)
        }
    }

    func testSecurityReportsAnAlgorithmOnlyWhenTheSessionHasItsKey() throws {
        var context = SMBSessionSecurityContext(signingKey: nil, signingAlgorithm: .aesGMAC, signingRequired: true)
        context.encryptionAlgorithm = .aes256CCM
        let negotiated = try negotiated(dialect: SMBNegotiateConstants.dialect311)

        XCTAssertEqual(
            negotiated.security(with: context),
            SMBNegotiatedSecurity(dialect: .smb311, signing: nil, encryption: nil, isGuest: false, isNull: false, isAnonymous: false)
        )

        context.setSigningKeyForTesting(Array(repeating: 0x5a, count: 16))
        context.setEncryptionKeysForTesting(encryption: Array(repeating: 0x6b, count: 32), decryption: Array(repeating: 0x7c, count: 32))
        XCTAssertEqual(
            negotiated.security(with: context),
            SMBNegotiatedSecurity(
                dialect: .smb311, signing: .aesGMAC, encryption: .aes256CCM, isGuest: false, isNull: false, isAnonymous: false
            )
        )
    }

    func testSecurityReportsTheSessionFlagsAndTheCredentialKindSeparately() throws {
        let context = SMBSessionSecurityContext()
        let reported = try [
            negotiated(sessionFlags: SMB2SessionSetup.sessionFlagIsGuest),
            negotiated(sessionFlags: SMB2SessionSetup.sessionFlagIsNull),
            negotiated(credentialIsAnonymous: true)
        ].map { negotiated in
            let security = try XCTUnwrap(negotiated.security(with: context))
            return [security.isGuest, security.isNull, security.isAnonymous]
        }
        XCTAssertEqual(reported, [[true, false, false], [false, true, false], [false, false, true]])
    }

    func testSecurityIsNilForADialectWithoutAuthentication() throws {
        XCTAssertNil(try negotiated(dialect: SMBNegotiateConstants.dialect210).security(with: SMBSessionSecurityContext()))
    }

    func testReadingASizeLimitForEachChunkOfATransferCopiesOnlyAReference() {
        XCTAssertEqual(MemoryLayout<SMBNegotiatedSession?>.size, MemoryLayout<AnyObject?>.size)
    }

    private func negotiated(
        dialect: UInt16 = SMBNegotiateConstants.dialect302,
        sessionFlags: UInt16 = 0,
        credentialIsAnonymous: Bool = false,
        policy: SMBSecurityPolicy = SMBSecurityPolicy()
    ) throws -> SMBNegotiatedSession {
        SMBNegotiatedSession(
            offer: try SMBNegotiateRequestSnapshot.clientOffer(clientGuid: UUID(), dialects: SMBNegotiateCodec.authenticatedDialects),
            answer: SMBProbeResult(
                dialect: dialect,
                signingRequired: true,
                rawSecurityMode: SMBNegotiateConstants.signingEnabled | SMBNegotiateConstants.signingRequired,
                serverGuid: serverGuid,
                maxTransactSize: 0x10000,
                maxReadSize: 0x10000,
                maxWriteSize: 0x10000,
                capabilities: SMBNegotiateConstants.globalCapEncryption
            ),
            sessionFlags: sessionFlags,
            credentialIsAnonymous: credentialIsAnonymous,
            policy: policy
        )
    }

    private func validated(
        capabilities: UInt32 = SMBNegotiateConstants.globalCapEncryption,
        serverGuid: UUID? = nil,
        securityMode: UInt16 = SMBNegotiateConstants.signingEnabled | SMBNegotiateConstants.signingRequired,
        dialect: UInt16 = SMBNegotiateConstants.dialect302
    ) -> SMB2ValidateNegotiateInfoResponse {
        SMB2ValidateNegotiateInfoResponse(
            capabilities: capabilities,
            serverGuid: serverGuid ?? self.serverGuid,
            securityMode: securityMode,
            dialect: dialect
        )
    }
}
