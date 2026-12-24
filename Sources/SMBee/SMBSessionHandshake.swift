import Foundation

/// NEGOTIATE and SESSION_SETUP of one authenticated connection, without the I/O (issue 0326). `SMBSession.connect` sends each
/// request's `packet` and hands the response back to that request, which returns the next one.
///
/// Each request puts its own `packet` into the SMB 3.1.1 preauth integrity hash, so exactly those bytes must go on the wire.
/// If they change on the way (a credit patch, for example), the derived keys differ from the server's and every signed
/// request fails. The session sends them as they are for this reason (`SMBPostAuthSendKind.unsigned`).
struct SMBSessionHandshake {
    private let host: String
    private let credential: SMBCredential
    private let policy: SMBSecurityPolicy

    init(host: String, credential: SMBCredential, policy: SMBSecurityPolicy) throws {
        // Issue 201 §3: `isAnonymous` is a public var, so a credential can carry a name or a secret and still log on
        // anonymously (NTLM sends neither), which also skips issue 164's guest refusal. Refuse it before any traffic.
        // A credential representation that cannot hold both is issue 063's work.
        if credential.isAnonymous,
           !credential.username.isEmpty || !credential.password.isEmpty || credential.ntHash != nil || !credential.domain.isEmpty {
            throw SMBCodecError.invalidValue("an anonymous credential cannot carry a username, password, NT hash, or domain")
        }
        self.host = host
        self.credential = credential
        self.policy = policy
    }

    func negotiate(messageId: UInt64) throws -> NegotiateRequest {
        let offer = try SMBNegotiateRequestSnapshot.clientOffer(
            clientGuid: UUID(),
            dialects: SMBNegotiateCodec.authenticatedDialects.filter {
                SMBDialect(wireValue: $0).map { $0 >= policy.minimumDialect } ?? false
            }
        )
        return NegotiateRequest(
            packet: try SMBNegotiateCodec.encodeRequest(
                snapshot: offer,
                messageId: messageId,
                salt: SMBNegotiateCodec.makePreauthSalt()
            ),
            handshake: self,
            offer: offer
        )
    }

    struct NegotiateRequest {
        let packet: [UInt8]
        fileprivate let handshake: SMBSessionHandshake
        fileprivate let offer: SMBNegotiateRequestSnapshot

        func receive(
            _ response: [UInt8],
            nextMessageId: UInt64,
            security: inout SMBSessionSecurityContext
        ) throws -> ChallengeRequest {
            let answer = try decodeAnswer(response)
            security.signingRequired = answer.signingRequired
            try checkDialect(answer.dialect)
            if answer.dialect == SMBNegotiateConstants.dialect311 {
                let selection = try SMB311CryptoNegotiation.resolve(answer)
                security.signingAlgorithm = selection.signing
                if let encryption = selection.encryption {
                    security.encryptionAlgorithm = encryption
                }
            }
            let negotiateMessage = try NTLM.makeType1(domain: handshake.credential.domain)
            return ChallengeRequest(
                packet: try SMB2SessionSetup.encodeRequest(
                    messageId: nextMessageId,
                    sessionId: 0,
                    securityBlob: SPNEGO.wrapNegTokenInit(negotiateMessage),
                    signed: false
                ),
                answer: answer,
                handshake: handshake,
                offer: offer,
                negotiateMessage: negotiateMessage,
                preauthMessages: [packet, response]
            )
        }

        private func decodeAnswer(_ response: [UInt8]) throws -> SMBProbeResult {
            let minimum = handshake.policy.minimumDialect
            do {
                return try SMBNegotiateCodec.decodeResponse(response)
            } catch SMBError.unsupported(let status, "NEGOTIATE")
                        where status == SMB2Status.notSupported && minimum > .smb300 {
                // The server shares none of the offered dialects (MS-SMB2 3.3.5.4; Samba with `server max protocol = SMB3_02`
                // answers an offer of 3.1.1 only this way). The offer starts at the policy's minimum, so a raised minimum is
                // what it did not meet (issue 304). With the full 3.x offer the status stays as `unsupported`: `protocolError`
                // would say the reply broke the protocol and drop the status.
                throw SMBError.securityPolicyNotMet(
                    "the server supports no dialect at or above the required minimum \(minimum.displayName)"
                )
            }
        }

        private func checkDialect(_ dialect: UInt16) throws {
            guard SMBNegotiateCodec.supportsAuthenticatedConnection(dialect: dialect) else {
                throw SMBError.protocolError(SMBNegotiateCodec.authenticatedUnsupportedMessage)
            }
            let minimum = handshake.policy.minimumDialect
            guard let negotiatedDialect = SMBDialect(wireValue: dialect), negotiatedDialect >= minimum else {
                let selected = SMBDialect(wireValue: dialect)?.displayName
                    ?? "dialect 0x" + String(format: "%04x", Int(dialect))
                throw SMBError.securityPolicyNotMet(
                    "the server selected \(selected), below the required minimum \(minimum.displayName)"
                )
            }
        }
    }

    /// The first SESSION_SETUP, which asks for the NTLM CHALLENGE.
    struct ChallengeRequest {
        let packet: [UInt8]
        let answer: SMBProbeResult
        fileprivate let handshake: SMBSessionHandshake
        fileprivate let offer: SMBNegotiateRequestSnapshot
        fileprivate let negotiateMessage: [UInt8]
        fileprivate let preauthMessages: [[UInt8]]

        func receive(_ response: [UInt8], nextMessageId: UInt64) throws -> AuthenticateRequest {
            let header = try SMB2Header.decode(response)
            if header.status != SMB2Status.moreProcessingRequired {
                try SMBErrorMapper.throwIfFailure(status: header.status, operation: "SESSION_SETUP#1")
                // Preserve the legacy mapping for unexpected successful SESSION_SETUP#1 replies.
                throw SMBErrorMapper.map(status: header.status, operation: "SESSION_SETUP#1")
            }
            let challengeMessage = try SPNEGO.unwrapNTLMToken(SMB2SessionSetup.decodeResponse(response))
            let credential = handshake.credential
            let authenticate = try NTLM.makeType3(
                credential: credential,
                challenge: NTLM.parseChallenge(challengeMessage),
                serverName: handshake.host,
                negotiateMessage: negotiateMessage,
                challengeMessage: challengeMessage
            )
            let mechListMIC = credential.isAnonymous ? nil : NTLM.makeMechListMIC(exportedSessionKey: authenticate.exportedSessionKey)
            return AuthenticateRequest(
                packet: try SMB2SessionSetup.encodeRequest(
                    messageId: nextMessageId,
                    sessionId: header.sessionId,
                    securityBlob: SPNEGO.wrapNegTokenResp(authenticate.message, mechListMIC: mechListMIC),
                    signed: false
                ),
                offer: offer,
                answer: answer,
                credentialIsAnonymous: credential.isAnonymous,
                policy: handshake.policy,
                sessionKey: authenticate.exportedSessionKey,
                preauthMessages: preauthMessages + [packet, response]
            )
        }
    }

    /// The final SESSION_SETUP, which carries the NTLM AUTHENTICATE.
    struct AuthenticateRequest {
        let packet: [UInt8]
        fileprivate let offer: SMBNegotiateRequestSnapshot
        fileprivate let answer: SMBProbeResult
        fileprivate let credentialIsAnonymous: Bool
        fileprivate let policy: SMBSecurityPolicy
        fileprivate let sessionKey: [UInt8]
        fileprivate let preauthMessages: [[UInt8]]

        func receive(_ response: [UInt8]) throws -> Authenticated {
            let header = try SMB2Header.decode(response)
            try SMBErrorMapper.throwIfFailure(status: header.status, operation: "SESSION_SETUP")
            return Authenticated(
                sessionId: header.sessionId,
                negotiated: SMBNegotiatedSession(
                    offer: offer,
                    answer: answer,
                    sessionFlags: try SMB2SessionSetup.decodeSessionFlags(response),
                    credentialIsAnonymous: credentialIsAnonymous,
                    policy: policy
                ),
                sessionKey: sessionKey,
                // Without the response. MS-SMB2 §3.2.5.3.1: the preauth integrity hash covers messages up to the final
                // SESSION_SETUP *request*. Folding the terminal STATUS_SUCCESS response would derive a signing/encryption
                // key that differs from the server's, so every signed/encrypted 3.1.1 op would fail verification.
                preauthMessages: preauthMessages + [packet],
                response: response,
                header: header
            )
        }
    }

    /// The server accepted the logon, but the session may still be refused and has no keys yet.
    struct Authenticated {
        let sessionId: UInt64
        fileprivate let negotiated: SMBNegotiatedSession
        fileprivate let sessionKey: [UInt8]
        fileprivate let preauthMessages: [[UInt8]]
        fileprivate let response: [UInt8]
        fileprivate let header: SMB2Header

        func establish(security: inout SMBSessionSecurityContext) throws -> SMBNegotiatedSession {
            let outcome = SMBSessionSetupOutcome(
                credentialIsAnonymous: negotiated.credentialIsAnonymous,
                sessionFlags: negotiated.sessionFlags
            )
            if case .keyed = outcome {
                security.installSessionKeys(
                    dialect: negotiated.answer.dialect,
                    sessionKey: sessionKey,
                    preauthMessages: preauthMessages,
                    serverSupportsEncryption: negotiated.answer.supportsEncryption
                )
            }
            // After the keys, so its refusal (securityPolicyNotMet) comes before the guest / null one on every outcome.
            try requireEncryptionKeyIfDemanded(security)
            switch outcome {
            case .anonymous:
                // ⓥ Anonymous NTLM does not provide session key material, so SMB signing/encryption keys
                // cannot be derived here. If a server requires signing/encryption for guest access, the
                // later signed or encrypted operation is expected to fail until guest E2E coverage defines
                // a server-specific fallback.
                break
            case .mappedToGuestOrNull:
                // issue 164: refused on every dialect. A guest/null session has no key, so every later
                // request and response would be plaintext and unsigned. Its final response carries no
                // signature, so 3.1.1's check (`verifyFinalSessionSetupResponse`) cannot run before this,
                // and 3.0.x has no check, so a fake server or a MITM setting the flag would get that session.
                // Callers that want guest access pass `.anonymous`.
                throw SMBError.protocolError(
                    "credentials were mapped to a guest or null session (a server can map an unknown user or a wrong password to guest)"
                )
            case .keyed:
                try security.prepareSigningContext()
                try verifyFinalSessionSetupResponse(security)
            }
            return negotiated
        }

        /// MS-SMB2 §3.2.5.3.1: a session whose SESSION_SETUP response sets SMB2_SESSION_FLAG_ENCRYPT_DATA must
        /// not send plaintext. Without an encryption key (anonymous session, or a server that did not advertise
        /// encryption support) fail closed instead of letting sendSigned fall back to signed/unsigned plaintext.
        private func requireEncryptionKeyIfDemanded(_ security: SMBSessionSecurityContext) throws {
            // The caller's policy is checked first so every refusal under it reports securityPolicyNotMet.
            if negotiated.policy.requireEncryption, !security.hasEncryptionKey {
                throw SMBError.securityPolicyNotMet(
                    "encryption is required but the session has no SMB encryption key (server without encryption, guest, null or anonymous)"
                )
            }
            if (negotiated.sessionFlags & SMB2SessionSetup.sessionFlagEncryptData) != 0, !security.hasEncryptionKey {
                throw SMBError.protocolError("SESSION_SETUP requires encryption but no SMB encryption key was negotiated")
            }
        }

        /// Runs after the guest / null refusal (issue 164), so a credentialed connect mapped to guest keeps that
        /// error. Anonymous sessions do not reach it: they have no key to sign with.
        private func verifyFinalSessionSetupResponse(_ security: SMBSessionSecurityContext) throws {
            // 3.0.x is not checked: the server signs this response only under signing, and what an attacker gains by
            // changing its SessionFlags after issue 164 is a failed connect (IS_GUEST / IS_NULL), or, by clearing
            // ENCRYPT_DATA, a VALIDATE_NEGOTIATE IOCTL sent signed but unencrypted (it carries only the NEGOTIATE values;
            // other requests are sealed whenever the session has an encryption key). VALIDATE_NEGOTIATE does not cover
            // SessionFlags, so it is not the reason. Revisit if a 3.0.x flag starts to lower protection (issue 201).
            guard negotiated.answer.dialect == SMBNegotiateConstants.dialect311 else { return }
            // MS-SMB2 §3.2.5.3.1: a 3.1.1 final SESSION_SETUP response without SMB2_FLAGS_SIGNED is an error.
            guard (header.flags & SMB2Flags.signed) != 0 else {
                throw SMBError.protocolError("the final SESSION_SETUP response of an SMB 3.1.1 session is not signed")
            }
            // §3.2.5.1.3 verifies the signature only when Session.SigningRequired.
            guard security.signingRequired else { return }
            // Under an AES-256 cipher the signing key is derived with L=128 (`installSessionKeys`), which matches Samba
            // but is unverified against Windows (issue 117). Every later request is sealed, so this response is the only
            // place the key would meet the wire; a wrong L would refuse every such connect. Verify here once Windows
            // Server 2022+ is shown to agree.
            if security.hasEncryptionKey, security.encryptionAlgorithm.keyLength == 32 { return }
            _ = try security.verify(response, header: header, decryptedFromTransform: false)
        }
    }
}

private enum SMBSessionSetupOutcome {
    /// The caller asked for anonymous; no key.
    case anonymous
    /// Credentials were sent but the server answered IS_GUEST or IS_NULL (refused, issue 164).
    case mappedToGuestOrNull
    /// The session derives signing and, when offered, encryption keys.
    case keyed

    init(credentialIsAnonymous: Bool, sessionFlags: UInt16) {
        if credentialIsAnonymous {
            self = .anonymous
        } else if (sessionFlags & (SMB2SessionSetup.sessionFlagIsGuest | SMB2SessionSetup.sessionFlagIsNull)) != 0 {
            self = .mappedToGuestOrNull
        } else {
            self = .keyed
        }
    }
}
