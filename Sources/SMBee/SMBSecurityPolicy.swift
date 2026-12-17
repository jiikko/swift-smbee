// After the minimum-dialect check, the 3.0.x / 3.1.1 branches compare the raw wire value
// (`SMBNegotiateConstants.dialect3xx` in `SMBClient.swift` (connect, validateNegotiateAfterTreeConnect,
// verifyFinalSessionSetupResponse, logNegotiatePerf), `SMBSessionCrypto.swift` and `SMBNegotiate.swift`), so a dialect added
// here and to `authenticatedDialects` takes the 3.0.x branches unless each comparison is changed; the compiler does not stop it.
// Moving them to a property switched over every case is left until a dialect is added or SMB 2.x authentication is decided:
// MS-SMB2 defines nothing after 3.1.1, and the set is closed until then (issue 147). Do it then, with a test that pins the
// NEGOTIATE dialect order if `authenticatedDialects` comes from `allCases`, and with smoke (it is on the wire).
/// An SMB dialect that SMBee authenticates with. Order follows the protocol version.
public enum SMBDialect: Comparable, CaseIterable, Sendable {
    case smb300
    case smb302
    case smb311

    init?(wireValue: UInt16) {
        switch wireValue {
        case SMBNegotiateConstants.dialect300: self = .smb300
        case SMBNegotiateConstants.dialect302: self = .smb302
        case SMBNegotiateConstants.dialect311: self = .smb311
        default: return nil
        }
    }

    var displayName: String {
        switch self {
        case .smb300: "SMB 3.0"
        case .smb302: "SMB 3.0.2"
        case .smb311: "SMB 3.1.1"
        }
    }
}

/// Requirements a connection must meet before `connect` returns it. A reconnect of the
/// returned session is held to the same policy.
public struct SMBSecurityPolicy: Hashable, Sendable {
    /// Fail the connect unless every request after authentication is encrypted. Guest, null and
    /// anonymous sessions have no encryption key, so they fail under this requirement.
    public var requireEncryption: Bool
    /// The lowest dialect offered in NEGOTIATE. Dialects below it are not offered.
    public var minimumDialect: SMBDialect

    public init(requireEncryption: Bool = false, minimumDialect: SMBDialect = .smb300) {
        self.requireEncryption = requireEncryption
        self.minimumDialect = minimumDialect
    }
}

/// What the current connection of a session negotiated. A reconnect can change it.
public struct SMBNegotiatedSecurity: Hashable, Sendable {
    public let dialect: SMBDialect
    /// The algorithm of the session's signing key; nil for guest, null and anonymous sessions,
    /// which have no key. When `encryption` is set the cipher protects requests instead, so the
    /// key signs nothing on the wire.
    public let signing: SMBSessionSigningAlgorithm?
    /// nil when requests after authentication are sent in plaintext.
    public let encryption: SMBSessionEncryptionAlgorithm?
    /// Only an anonymous connect can report a guest or null session: a connect with credentials
    /// that the server maps to one fails.
    public let isGuest: Bool
    public let isNull: Bool
    public let isAnonymous: Bool

    public var isEncrypted: Bool { encryption != nil }
    /// Requests carry a signature: there is a signing key and no cipher.
    public var isSigned: Bool { signing != nil && encryption == nil }

    public init(
        dialect: SMBDialect,
        signing: SMBSessionSigningAlgorithm?,
        encryption: SMBSessionEncryptionAlgorithm?,
        isGuest: Bool,
        isNull: Bool,
        isAnonymous: Bool
    ) {
        self.dialect = dialect
        self.signing = signing
        self.encryption = encryption
        self.isGuest = isGuest
        self.isNull = isNull
        self.isAnonymous = isAnonymous
    }
}
