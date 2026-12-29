/// What a session knows of how its server takes a READ in the frame of the CREATE. The first request that tells decides for the whole
/// session.
struct SMBCompoundedReadSupport {
    private enum State {
        case untried
        case works
        case refused
    }

    private var state = State.untried

    var isRefused: Bool { state == .refused }

    /// Whether a CREATE that failed with `status` in the frame of a READ can succeed by itself.
    ///
    /// INTERNAL_ERROR says that this CREATE would have had to wait for something other than an oplock break, which Windows does not let a
    /// request in front of another do (MS-SMB2 note <266>). It says nothing of the next file.
    static func createCanSucceedByItself(after status: UInt32) -> Bool {
        status == SMB2Status.internalError || canMeanRefused(status)
    }

    mutating func noteThatTheReadSucceeded() {
        if state == .untried { state = .works }
    }

    /// Returns whether this is what tells that the server refuses the frame.
    ///
    /// - Parameter status: Of a request that failed in the frame and has now succeeded by itself.
    mutating func learnRefusal(from status: UInt32) -> Bool {
        guard state == .untried, Self.canMeanRefused(status) else { return false }
        state = .refused
        return true
    }

    /// The file can have caused these as well: they tell of the server only when the same request has succeeded by itself.
    private static func canMeanRefused(_ status: UInt32) -> Bool {
        [SMB2Status.invalidParameter, SMB2Status.notSupported].contains(status)
    }
}
