struct SMBTreeConnectResult: Equatable, Sendable {
    var treeId: UInt32
    var shareType: UInt8
    var shareFlags: UInt32
    var capabilities: UInt32
    var maximalAccess: UInt32

    var encryptionRequired: Bool {
        (shareFlags & SMBTreeConnectConstants.shareFlagEncryptData) != 0
    }
}

enum SMBTreeConnectConstants {
    static let shareFlagEncryptData: UInt32 = 0x0000_8000
    static let shareCapDFS: UInt32 = 0x0000_0008
}

enum SMB2Status {
    static let success: UInt32 = 0x0000_0000
    static let pending: UInt32 = 0x0000_0103
    static let notifyEnumDir: UInt32 = 0x0000_010c
    static let bufferOverflow: UInt32 = 0x8000_0005
    static let noMoreFiles: UInt32 = 0x8000_0006
    static let noSuchFile: UInt32 = 0xc000_000f
    static let invalidParameter: UInt32 = 0xc000_000d
    static let bufferTooSmall: UInt32 = 0xc000_0023
    static let invalidDeviceRequest: UInt32 = 0xc000_0010
    static let endOfFile: UInt32 = 0xc000_0011
    static let cancelled: UInt32 = 0xc000_0120
    static let moreProcessingRequired: UInt32 = 0xc000_0016
    static let accessDenied: UInt32 = 0xc000_0022
    static let objectNameInvalid: UInt32 = 0xc000_0033
    static let objectNameNotFound: UInt32 = 0xc000_0034
    static let objectNameCollision: UInt32 = 0xc000_0035
    static let objectPathNotFound: UInt32 = 0xc000_003a
    static let sharingViolation: UInt32 = 0xc000_0043
    static let fileLockConflict: UInt32 = 0xc000_0054
    static let lockNotGranted: UInt32 = 0xc000_0055
    static let rangeNotLocked: UInt32 = 0xc000_007e
    static let logonFailure: UInt32 = 0xc000_006d
    static let quotaExceeded: UInt32 = 0xc000_0044
    static let diskFull: UInt32 = 0xc000_007f
    static let fileIsADirectory: UInt32 = 0xc000_00ba
    static let notSupported: UInt32 = 0xc000_00bb
    static let networkNameDeleted: UInt32 = 0xc000_00c9
    static let directoryNotEmpty: UInt32 = 0xc000_0101
    static let notADirectory: UInt32 = 0xc000_0103
    static let internalError: UInt32 = 0xc000_00e5
    // Not mapped to an `SMBError` case of their own; named so an `.unsupported` error says which (issue 223).
    static let badNetworkName: UInt32 = 0xc000_00cc
    static let accountRestriction: UInt32 = 0xc000_006e
    static let passwordExpired: UInt32 = 0xc000_0071
    static let accountDisabled: UInt32 = 0xc000_0072
    static let accountExpired: UInt32 = 0xc000_0193
    static let passwordMustChange: UInt32 = 0xc000_0224
    static let accountLockedOut: UInt32 = 0xc000_0234
    static let fsDriverRequired: UInt32 = 0xc000_019c
    static let notFound: UInt32 = 0xc000_0225
    static let userSessionDeleted: UInt32 = 0xc000_0203
    static let networkSessionExpired: UInt32 = 0xc000_035c

    /// `0xC0000034 STATUS_OBJECT_NAME_NOT_FOUND`, or the hex alone for a status not named here (issue 222).
    /// Only warning and error statuses are named: an error also carries a Win32 code in this field (NetrShareEnum's
    /// WERROR in `DCERPC.swift`), and those small values would collide with the success and informational statuses.
    static func text(_ status: UInt32) -> String {
        guard status >= 0x8000_0000, let name = names[status] else { return hex(status) }
        return "\(hex(status)) \(name)"
    }

    /// Eight upper-case hex digits after `0x`, as NT status values are usually written.
    private static func hex(_ value: UInt32) -> String {
        let digits = String(value, radix: 16, uppercase: true)
        return "0x" + String(repeating: "0", count: 8 - digits.count) + digits
    }

    /// Keyed by the constants above, so a name cannot drift from its value. The names are MS-ERREF 2.3.1.
    private static let names: [UInt32: String] = [
        bufferOverflow: "STATUS_BUFFER_OVERFLOW",
        noMoreFiles: "STATUS_NO_MORE_FILES",
        noSuchFile: "STATUS_NO_SUCH_FILE",
        invalidParameter: "STATUS_INVALID_PARAMETER",
        bufferTooSmall: "STATUS_BUFFER_TOO_SMALL",
        invalidDeviceRequest: "STATUS_INVALID_DEVICE_REQUEST",
        endOfFile: "STATUS_END_OF_FILE",
        cancelled: "STATUS_CANCELLED",
        moreProcessingRequired: "STATUS_MORE_PROCESSING_REQUIRED",
        accessDenied: "STATUS_ACCESS_DENIED",
        objectNameInvalid: "STATUS_OBJECT_NAME_INVALID",
        objectNameNotFound: "STATUS_OBJECT_NAME_NOT_FOUND",
        objectNameCollision: "STATUS_OBJECT_NAME_COLLISION",
        objectPathNotFound: "STATUS_OBJECT_PATH_NOT_FOUND",
        sharingViolation: "STATUS_SHARING_VIOLATION",
        fileLockConflict: "STATUS_FILE_LOCK_CONFLICT",
        lockNotGranted: "STATUS_LOCK_NOT_GRANTED",
        rangeNotLocked: "STATUS_RANGE_NOT_LOCKED",
        logonFailure: "STATUS_LOGON_FAILURE",
        quotaExceeded: "STATUS_QUOTA_EXCEEDED",
        diskFull: "STATUS_DISK_FULL",
        fileIsADirectory: "STATUS_FILE_IS_A_DIRECTORY",
        notSupported: "STATUS_NOT_SUPPORTED",
        networkNameDeleted: "STATUS_NETWORK_NAME_DELETED",
        directoryNotEmpty: "STATUS_DIRECTORY_NOT_EMPTY",
        notADirectory: "STATUS_NOT_A_DIRECTORY",
        internalError: "STATUS_INTERNAL_ERROR",
        badNetworkName: "STATUS_BAD_NETWORK_NAME",
        accountRestriction: "STATUS_ACCOUNT_RESTRICTION",
        passwordExpired: "STATUS_PASSWORD_EXPIRED",
        accountDisabled: "STATUS_ACCOUNT_DISABLED",
        accountExpired: "STATUS_ACCOUNT_EXPIRED",
        passwordMustChange: "STATUS_PASSWORD_MUST_CHANGE",
        accountLockedOut: "STATUS_ACCOUNT_LOCKED_OUT",
        fsDriverRequired: "STATUS_FS_DRIVER_REQUIRED",
        notFound: "STATUS_NOT_FOUND",
        userSessionDeleted: "STATUS_USER_SESSION_DELETED",
        networkSessionExpired: "STATUS_NETWORK_SESSION_EXPIRED"
    ]
}

enum SMB2Flags {
    static let serverToRedir: UInt32 = 0x0000_0001
    static let asyncCommand: UInt32 = 0x0000_0002
    static let relatedOperations: UInt32 = 0x0000_0004
    static let signed: UInt32 = 0x0000_0008
}

enum SMB2AsyncInterim {
    static let maxPendingResponses = 16

    static func isInterim(_ header: SMB2Header) throws -> Bool {
        guard header.status == SMB2Status.pending else { return false }
        guard header.isAsync else {
            throw SMBCodecError.invalidValue("SMB2 STATUS_PENDING response missing ASYNC_COMMAND flag")
        }
        return true
    }
}
