/// What one connection settled with its server, and the rules that follow from it (issue 0326). `SMBSessionHandshake` returns
/// it only after its last check, so a session holds all of it or none.
final class SMBNegotiatedSession: Sendable {
    let offer: SMBNegotiateRequestSnapshot
    let answer: SMBProbeResult
    let sessionFlags: UInt16
    let credentialIsAnonymous: Bool
    let policy: SMBSecurityPolicy

    init(
        offer: SMBNegotiateRequestSnapshot,
        answer: SMBProbeResult,
        sessionFlags: UInt16,
        credentialIsAnonymous: Bool,
        policy: SMBSecurityPolicy
    ) {
        self.offer = offer
        self.answer = answer
        self.sessionFlags = sessionFlags
        self.credentialIsAnonymous = credentialIsAnonymous
        self.policy = policy
    }

    /// SMBee policy exception: anonymous credentials skip VALIDATE_NEGOTIATE and receive no downgrade detection.
    var requiresNegotiateValidation: Bool {
        !credentialIsAnonymous
            && (answer.dialect == SMBNegotiateConstants.dialect300 || answer.dialect == SMBNegotiateConstants.dialect302)
    }

    func sealsNegotiateValidation(shareEncryptionRequired: Bool) -> Bool {
        policy.requireEncryption || shareEncryptionRequired
            || (sessionFlags & SMB2SessionSetup.sessionFlagEncryptData) != 0
    }

    func checkNegotiateValidation(_ validated: SMB2ValidateNegotiateInfoResponse) throws {
        guard validated.capabilities == answer.capabilities,
              validated.serverGuid == answer.serverGuid,
              validated.securityMode == answer.rawSecurityMode,
              validated.dialect == answer.dialect
        else {
            throw SMBCodecError.invalidValue("VALIDATE_NEGOTIATE_INFO response does not match NEGOTIATE")
        }
    }

    /// nil when the dialect is not one SMBee authenticates with.
    func security(with context: SMBSessionSecurityContext) -> SMBNegotiatedSecurity? {
        guard let dialect = SMBDialect(wireValue: answer.dialect) else { return nil }
        return SMBNegotiatedSecurity(
            dialect: dialect,
            signing: context.hasSigningKey ? context.signingAlgorithm : nil,
            encryption: context.hasEncryptionKey ? context.encryptionAlgorithm : nil,
            isGuest: (sessionFlags & SMB2SessionSetup.sessionFlagIsGuest) != 0,
            isNull: (sessionFlags & SMB2SessionSetup.sessionFlagIsNull) != 0,
            isAnonymous: credentialIsAnonymous
        )
    }
}
