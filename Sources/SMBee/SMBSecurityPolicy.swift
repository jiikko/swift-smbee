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

    var wireValue: UInt16 {
        switch self {
        case .smb300: SMBNegotiateConstants.dialect300
        case .smb302: SMBNegotiateConstants.dialect302
        case .smb311: SMBNegotiateConstants.dialect311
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
