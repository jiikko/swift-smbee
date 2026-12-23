import Foundation

#if os(Linux)
import Glibc
#else
import Darwin
#endif

internal typealias POSIXSocketWriter = @Sendable (Int32, [UInt8], Int) throws -> POSIXSocketCallResult<Int>
internal typealias POSIXSocketReader = @Sendable (Int32, UnsafeMutableRawPointer?, Int) -> POSIXSocketCallResult<Int>
/// Returns the call's errno, or 0 when it succeeded.
internal typealias POSIXSocketLifecycleHook = @Sendable (Int32) -> Int32
internal typealias POSIXSocketSendEnqueueHook = @Sendable () -> Void

internal struct POSIXSocketCallResult<Value> {
    let value: Value
    let errno: Int32

    init(_ value: Value, errno: Int32 = 0) {
        self.value = value
        self.errno = errno
    }
}

internal struct POSIXSocketPollValue {
    let result: Int32
    let revents: Int16
}

internal struct POSIXSocketErrorValue {
    let result: Int32
    let socketError: Int32
}

/// Why one candidate address did not connect (issue 191). `connectBlocking` collects these into
/// ``SMBTransportError/connectFailed(_:)``.
private struct ConnectCandidateFailure: Error {
    static let deadline = ConnectCandidateFailure(operation: "connect (timeout)", code: nil, reason: .timedOut)

    let operation: String
    let code: Int32?
    let reason: SMBConnectFailure.Reason

    init(operation: String, code: Int32?, reason: SMBConnectFailure.Reason) {
        self.operation = operation
        self.code = code
        self.reason = reason
    }

    init(errno code: Int32, operation: String) {
        self.init(operation: operation, code: code, reason: SMBConnectFailure.Reason(errno: code))
    }
}

extension SMBConnectFailure.Reason {
    /// The reason one failed call gives, by its `errno`.
    init(errno code: Int32) {
        switch code {
        case ECONNREFUSED:
            self = .refused
        case ETIMEDOUT:
            self = .timedOut
        case EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ENETDOWN:
            self = .unreachable
        // EADDRNOTAVAIL and EAGAIN from connect(2) mean that no local port was left (Linux).
        case EMFILE, ENFILE, ENOBUFS, ENOMEM, EADDRNOTAVAIL, EAGAIN:
            self = .localResources
        case EPERM, EACCES:
            self = .notPermitted
        default:
            self = .other
        }
    }
}

/// The syscall boundary used while establishing a POSIX connection.
///
/// Each operation captures its return value and `errno` together so a test fake (and the
/// live implementation) cannot observe an `errno` subsequently changed by another call.
internal struct POSIXSocketSyscalls: @unchecked Sendable {
    /// `getaddrinfo`: its return code, and `errno` for `EAI_SYSTEM`. A replacement that returns 0 must hand back a
    /// list that `freeAddressInfo` frees, and one that returns anything else must leave the result nil.
    var getAddressInfo: @Sendable (
        String,
        String,
        UnsafePointer<addrinfo>,
        UnsafeMutablePointer<UnsafeMutablePointer<addrinfo>?>
    ) -> POSIXSocketCallResult<Int32> = { host, service, hints, result in
        let code = DarwinOrGlibc.getaddrinfo(host, service, hints, result)
        return POSIXSocketCallResult(code, errno: code == EAI_SYSTEM ? DarwinOrGlibc.errnoValue : 0)
    }
    /// `freeaddrinfo`, for the list `getAddressInfo` handed back.
    var freeAddressInfo: @Sendable (UnsafeMutablePointer<addrinfo>?) -> Void = { freeaddrinfo($0) }
    let socket: @Sendable (Int32, Int32, Int32) -> POSIXSocketCallResult<Int32>
    let connect: @Sendable (
        Int32,
        UnsafePointer<sockaddr>?,
        socklen_t
    ) -> POSIXSocketCallResult<Int32>
    let fcntl: @Sendable (Int32, Int32, Int32) -> POSIXSocketCallResult<Int32>
    let poll: @Sendable (Int32, Int16, Int32) -> POSIXSocketCallResult<POSIXSocketPollValue>
    let getSocketError: @Sendable (Int32) -> POSIXSocketCallResult<POSIXSocketErrorValue>
    let setSocketOption: @Sendable (
        Int32,
        Int32,
        Int32,
        UnsafeRawPointer?,
        socklen_t
    ) -> POSIXSocketCallResult<Int32>
    var now: @Sendable () -> ContinuousClock.Instant

    static var live: POSIXSocketSyscalls {
        let clock = ContinuousClock()
        return POSIXSocketSyscalls(
            socket: { family, type, protocolValue in
                let value = DarwinOrGlibc.socket(family, type, protocolValue)
                return POSIXSocketCallResult(value, errno: value < 0 ? DarwinOrGlibc.errnoValue : 0)
            },
            connect: { descriptor, address, length in
                let value = DarwinOrGlibc.connect(descriptor, address, length)
                return POSIXSocketCallResult(value, errno: value < 0 ? DarwinOrGlibc.errnoValue : 0)
            },
            fcntl: { descriptor, command, value in
                let result = DarwinOrGlibc.fcntl(descriptor, command, value)
                return POSIXSocketCallResult(result, errno: result < 0 ? DarwinOrGlibc.errnoValue : 0)
            },
            poll: { descriptor, events, timeout in
                var pollDescriptor = pollfd(fd: descriptor, events: events, revents: 0)
                let result = DarwinOrGlibc.poll(&pollDescriptor, 1, timeout)
                return POSIXSocketCallResult(
                    POSIXSocketPollValue(result: result, revents: pollDescriptor.revents),
                    errno: result < 0 ? DarwinOrGlibc.errnoValue : 0
                )
            },
            getSocketError: { descriptor in
                var socketErrorValue: Int32 = 0
                var socketErrorLength = socklen_t(MemoryLayout<Int32>.size)
                let result = DarwinOrGlibc.getsockopt(
                    descriptor,
                    SOL_SOCKET,
                    SO_ERROR,
                    &socketErrorValue,
                    &socketErrorLength
                )
                return POSIXSocketCallResult(
                    POSIXSocketErrorValue(result: result, socketError: socketErrorValue),
                    errno: result < 0 ? DarwinOrGlibc.errnoValue : 0
                )
            },
            setSocketOption: { descriptor, level, name, value, length in
                let result = DarwinOrGlibc.setsockopt(descriptor, level, name, value, length)
                return POSIXSocketCallResult(result, errno: result < 0 ? DarwinOrGlibc.errnoValue : 0)
            },
            now: { clock.now }
        )
    }
}

/// An ``SMBTransport`` over a TCP socket, on Apple platforms and Linux. SMBee uses it when no transport is passed.
public final class POSIXSocketTransport: SMBTransport, @unchecked Sendable {
    private enum ConnectionState {
        case idle
        case connecting
        case open(Int32)
        case closed
        case poisoned
    }

    private struct DescriptorLeaseRecord {
        var leaseCount = 0
        var retired = false
        var shutdownRequired = false
        // This records completion of the shutdown attempt, not shutdown success.
        var shutdownAttemptCompleted = true
        var closeClaimed = false
    }

    private let connectionLock = NSLock()
    private var connectionState: ConnectionState = .idle
    private var connectingDescriptor: Int32 = -1
    // Keyed by the raw fd value (issues/073). That is sound only while connect tries its
    // candidates one at a time: a failed candidate is closed and its record removed on the
    // connect thread before the next socket() can hand out the same number, and
    // closeClaimedDescriptorIfNeeded only removes a record that is still the closed one.
    // If candidates are ever connected in parallel, key this by a (generation, fd) identity.
    private var descriptorLeaseRecords: [Int32: DescriptorLeaseRecord] = [:]
    // Guarded by connectionLock (issue 253).
    private var warningSink: (@Sendable (SMBWarningReason, String) -> Void)?
    private var socketCloseFailureReported = false
    private var invariantBreakReported = false
    private var pendingInvariantBreak: String?
    private let timeout: Duration?
    private let writer: POSIXSocketWriter
    private let reader: POSIXSocketReader
    private let shutdownDescriptor: POSIXSocketLifecycleHook
    private let closeDescriptor: POSIXSocketLifecycleHook
    private let sendEnqueueHook: POSIXSocketSendEnqueueHook
    private let syscalls: POSIXSocketSyscalls
    private let sendQueue = DispatchQueue(label: "dev.smbee.posix.send")
    /// A receive waits as long as the peer is silent (a CHANGE_NOTIFY for hours), so it must not hold a thread that other work
    /// needs (issue 174). Swift's cooperative pool has one thread per CPU, and a shared concurrent queue gets GCD's threads for
    /// non-overcommit work (70 on a 14-core Mac, 25 measured on Linux), which the app's own `DispatchQueue.global()` work also
    /// uses. A serial queue of each transport gets an overcommit thread instead: connect and receive never run at once on one
    /// transport, so serial costs nothing. Overcommit threads have a cap for the whole process too (512 on Darwin, 255 in
    /// swift-corelibs-libdispatch), shared with `sendQueue` and the session executors, so a few hundred sessions each waiting
    /// on a CHANGE_NOTIFY are the ceiling now; readiness notification (epoll / kqueue) would lift it.
    private let blockingQueue = DispatchQueue(label: "dev.smbee.posix.blocking")

    private func runBlocking<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            blockingQueue.async {
                continuation.resume(with: Result { try body() })
            }
        }
    }

    /// The real syscalls behind the default writer / reader / lifecycle hooks. Internal so
    /// tests can wrap the live behaviour (e.g. observe a send blocked in the kernel) instead
    /// of re-implementing the per-platform flags.
    static let liveWriter: POSIXSocketWriter = { descriptor, bytes, offset in
        let count = bytes.withUnsafeBytes { buffer in
            DarwinOrGlibc.send(
                descriptor,
                buffer.baseAddress!.advanced(by: offset),
                bytes.count - offset,
                DarwinOrGlibc.sendFlagsSuppressingSIGPIPE
            )
        }
        return POSIXSocketCallResult(count, errno: count < 0 ? DarwinOrGlibc.errnoValue : 0)
    }
    static let liveReader: POSIXSocketReader = { descriptor, buffer, maxLength in
        let count = DarwinOrGlibc.recv(descriptor, buffer, maxLength, 0)
        return POSIXSocketCallResult(count, errno: count < 0 ? DarwinOrGlibc.errnoValue : 0)
    }
    static let liveShutdown: POSIXSocketLifecycleHook = { descriptor in DarwinOrGlibc.shutdown(descriptor) }
    static let liveClose: POSIXSocketLifecycleHook = { descriptor in DarwinOrGlibc.close(descriptor) }

    // POSIX is used instead of SwiftNIO for Phase 0 to keep the transport dependency-free
    // while still providing the Linux path required by the E2E plan.
    /// - Parameter timeout: Bounds `connect` once the host name has resolved (name resolution itself is not bounded),
    ///   and then each send and receive. When the name resolves to several addresses, each untried address gets an even
    ///   share of the connect time left, and one that does not answer in its share fails over to the next. An address
    ///   that would have answered later than its share is not waited for, even when the addresses after it fail at once.
    ///   nil waits as long as the system does for each address in turn. A send or receive that a caught signal interrupts
    ///   is called again with the whole timeout, so it can wait up to about twice the timeout before it fails with `timedOut`.
    public init(timeout: Duration? = nil) {
        self.timeout = timeout
        self.writer = Self.liveWriter
        self.reader = Self.liveReader
        self.shutdownDescriptor = Self.liveShutdown
        self.closeDescriptor = Self.liveClose
        self.sendEnqueueHook = {}
        self.syscalls = .live
    }

    internal init(
        timeout: Duration?,
        syscalls: POSIXSocketSyscalls,
        writer: @escaping POSIXSocketWriter = POSIXSocketTransport.liveWriter,
        reader: @escaping POSIXSocketReader = POSIXSocketTransport.liveReader,
        shutdown: @escaping POSIXSocketLifecycleHook,
        close: @escaping POSIXSocketLifecycleHook
    ) {
        self.timeout = timeout
        self.writer = writer
        self.reader = reader
        self.shutdownDescriptor = shutdown
        self.closeDescriptor = close
        self.sendEnqueueHook = {}
        self.syscalls = syscalls
    }

    internal init(
        socketFileDescriptor: Int32 = 1,
        timeout: Duration? = nil,
        syscalls: POSIXSocketSyscalls = .live,
        writer: @escaping POSIXSocketWriter,
        reader: @escaping POSIXSocketReader = POSIXSocketTransport.liveReader,
        shutdown: @escaping POSIXSocketLifecycleHook = { _ in 0 },
        close: @escaping POSIXSocketLifecycleHook = { _ in 0 },
        sendEnqueued: @escaping POSIXSocketSendEnqueueHook = {}
    ) {
        self.timeout = timeout
        self.writer = writer
        self.reader = reader
        self.shutdownDescriptor = shutdown
        self.closeDescriptor = close
        self.sendEnqueueHook = sendEnqueued
        self.syscalls = syscalls
        self.connectionState = .open(socketFileDescriptor)
        self.descriptorLeaseRecords[socketFileDescriptor] = DescriptorLeaseRecord()
    }

    /// Connects to an SMB endpoint.
    ///
    /// Once address resolution has completed, cancellation/`close()` is observed by a
    /// nonblocking-connect heartbeat within about 100 ms plus scheduler delay. DNS
    /// resolution itself is performed by `getaddrinfo` and is not bounded by this guarantee.
    public func connect(host: String, port: UInt16) async throws {
        try Task.checkCancellation()
        try beginConnect()
        try await withTaskCancellationHandler {
            do {
                try await runBlocking {
                    try self.connectBlocking(host: host, port: port)
                }
            } catch {
                self.resetFailedConnectionAttempt()
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: {
            self.interruptBlockingIO()
        }
        try Task.checkCancellation()
    }

    public func send(_ bytes: [UInt8]) async throws {
        try await enqueueSend(segments: [bytes])
    }

    public func send(_ segments: [[UInt8]]) async throws {
        try await enqueueSend(segments: segments)
    }

    public func receive(maxLength: Int) async throws -> [UInt8] {
        try Task.checkCancellation()
        let bytes = try await withTaskCancellationHandler {
            do {
                return try await runBlocking {
                    try self.receiveBlocking(maxLength: maxLength)
                }
            } catch {
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: {
            self.interruptBlockingIO()
        }
        try Task.checkCancellation()
        return bytes
    }

    /// Makes this transport terminal and starts interrupting its blocking I/O.
    ///
    /// This instance is one-shot: `connect()` after `close()` always throws
    /// `connectionClosed`. The physical descriptor close happens after all in-flight
    /// descriptor leases drain; this method does not wait for that drain. Reopening the
    /// terminal state could let queued sends from the old connection reach a new socket,
    /// so reconnect creates a new transport instance instead.
    public func close() {
        retireAndInterruptDescriptors(transitionToTerminal(.closed))
    }

    /// Where this transport reports the failures it absorbs (issue 253). `SMBSession.init` installs a sink that reports
    /// through `SMBSessionDiagnostics.warn`; the first install wins, so a transport that two sessions receive reports to the
    /// first.
    func installWarningSink(_ sink: @escaping @Sendable (SMBWarningReason, String) -> Void) {
        connectionLock.withLock {
            if warningSink == nil { warningSink = sink }
        }
    }

    private func warn(_ reason: SMBWarningReason, _ detail: String) {
        let sink = connectionLock.withLock { warningSink }
        sink?(reason, detail)
    }

    /// `shutdown` and `close` fail with ECONNRESET, ENOTCONN, EINVAL or EINTR when the peer has gone, which is not news.
    /// EBADF (and ENOTSOCK from `shutdown`) means the descriptor was closed by someone else, a sign of a double close.
    /// Reported once per transport: one descriptor closed elsewhere fails both the shutdown and the close.
    private func noteLifecycleFailure(_ call: String, errno: Int32) {
        guard errno == EBADF || (call == "shutdown" && errno == ENOTSOCK) else { return }
        let first = connectionLock.withLock {
            defer { socketCloseFailureReported = true }
            return !socketCloseFailureReported
        }
        guard first else { return }
        warn(.socketCloseFailed, "call=\(call) errno=\(errno)")
    }

    /// Marks a broken lease invariant. Called with `connectionLock` held: the report waits for
    /// `reportPendingInvariantBreak`, because the warning handler may call back into this transport.
    private func noteInvariantBreakLocked(_ check: String) {
        guard !invariantBreakReported, pendingInvariantBreak == nil else { return }
        pendingInvariantBreak = check
    }

    /// Called without `connectionLock`. Reports the first broken invariant, once per transport.
    func reportPendingInvariantBreak() {
        let check: String? = connectionLock.withLock {
            guard let check = pendingInvariantBreak else { return nil }
            pendingInvariantBreak = nil
            invariantBreakReported = true
            return check
        }
        guard let check else { return }
        warn(.transportInvariantBroken, "check=\(check)")
    }

    // Task cancel 時に blocking syscall を「起こす」ための操作。
    // Linux では別スレッドが blocking recv()/send() 中の fd を close() しても
    // その syscall は起きない (POSIX 上、close は他スレッドの blocking I/O を
    // 中断する保証がない)。shutdown(SHUT_RDWR) は blocked recv/send を確実に
    // エラー復帰させるため、cancel 経路では close ではなく shutdown で起こしてから
    // physical close は lease が drain し、shutdown の試行が完了してから行う。
    private func interruptBlockingIO() {
        close()
    }

    deinit {
        close()
    }

    private func connectBlocking(host: String, port: UInt16) throws {
        // `addrinfo` のメンバ順は Darwin と glibc で異なる (Linux は ai_addr が
        // ai_canonname より前) ため、memberwise initializer は使わず zero 初期化 +
        // 個別代入でプラットフォーム非依存にする。
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        // glibc では `SOCK_STREAM` が `__socket_type` enum なので Int32 へ変換が要る。
        #if os(Linux)
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #else
        hints.ai_socktype = SOCK_STREAM
        #endif
        // glibc では `IPPROTO_TCP` が `Int`、Darwin では `Int32`。両対応で Int32 に包む。
        hints.ai_protocol = Int32(IPPROTO_TCP)
        var result: UnsafeMutablePointer<addrinfo>?
        let service = String(port)
        let resolution = syscalls.getAddressInfo(host, service, &hints, &result)
        guard resolution.value == 0, let first = result else {
            if isConnectionTerminal() { throw SMBTransportError.connectionClosed }
            throw Self.resolutionError(code: resolution.value, errno: resolution.errno)
        }
        defer { syscalls.freeAddressInfo(result) }

        // The timeout bounds the whole connect (issue 242). Each address gets an even share of the time left, so an
        // address that never answers does not use up the time of the ones after it.
        let connectDeadline = timeout.map { syscalls.now().advanced(by: $0) }
        var untriedCount = 0
        var counted: UnsafeMutablePointer<addrinfo>? = first
        while let node = counted {
            untriedCount += 1
            counted = node.pointee.ai_next
        }

        var failures: [ConnectCandidateFailure] = []
        var current: UnsafeMutablePointer<addrinfo>? = first
        while let candidate = current {
            if isConnectionTerminal() { throw SMBTransportError.connectionClosed }
            if let connectDeadline, !failures.isEmpty, syscalls.now() >= connectDeadline {
                throw Self.connectError(failures, stoppedByTimeout: true)
            }
            let candidateDeadline = connectDeadline.map { self.candidateDeadline(within: $0, sharedBy: untriedCount) }
            untriedCount -= 1
            let socketResult = syscalls.socket(
                candidate.pointee.ai_family,
                candidate.pointee.ai_socktype,
                candidate.pointee.ai_protocol
            )
            let descriptor = socketResult.value
            if descriptor < 0 {
                failures.append(ConnectCandidateFailure(errno: socketResult.errno, operation: "socket"))
            } else {
                guard installConnectingDescriptor(descriptor) else {
                    noteLifecycleFailure("close", errno: closeDescriptor(descriptor))
                    throw SMBTransportError.connectionClosed
                }
                do {
                    try connectInstalledCandidate(
                        descriptor,
                        address: candidate.pointee.ai_addr,
                        length: candidate.pointee.ai_addrlen,
                        deadline: candidateDeadline
                    )
                    return
                } catch {
                    if isConnectionTerminal() { throw SMBTransportError.connectionClosed }
                    let failure = error as? ConnectCandidateFailure
                        ?? ConnectCandidateFailure(operation: "connect (\(error))", code: nil, reason: .other)
                    failures.append(failure)
                }
            }
            current = candidate.pointee.ai_next
        }
        if isConnectionTerminal() { throw SMBTransportError.connectionClosed }
        // The last address ran into the whole connect's deadline: the caller waited out its timeout, and is told so
        // rather than what an earlier address said.
        let stoppedByTimeout = failures.last?.reason == .timedOut
            && connectDeadline.map { syscalls.now() >= $0 } == true
        throw Self.connectError(failures, stoppedByTimeout: stoppedByTimeout)
    }

    private func candidateDeadline(
        within connectDeadline: ContinuousClock.Instant,
        sharedBy untriedCount: Int
    ) -> ContinuousClock.Instant {
        let now = syscalls.now()
        let left = now.duration(to: connectDeadline)
        guard untriedCount > 1, left > .zero else { return connectDeadline }
        return now.advanced(by: left / untriedCount)
    }

    private static func connectError(_ failures: [ConnectCandidateFailure], stoppedByTimeout: Bool) -> SMBTransportError {
        .connectFailed(SMBConnectFailure(
            reason: SMBConnectFailure.Reason(summarizing: failures.map(\.reason), stoppedByTimeout: stoppedByTimeout),
            attempts: failures.map { SMBConnectFailure.Attempt(operation: $0.operation, code: $0.code) }
        ))
    }

    /// An unknown host stays ``SMBTransportError/invalidAddress``, as before issue 191. Only the codes that say the
    /// resolver could not answer for now, or this machine ran short, become `connectFailed`. The GNU-only codes
    /// (`EAI_NODATA`, `EAI_ADDRFAMILY`) are not named: they need `_GNU_SOURCE` on glibc, and they mean an unknown host.
    static func resolutionError(code: Int32, errno: Int32) -> SMBTransportError {
        let resolve = SMBConnectFailure.Attempt(operation: "getaddrinfo", code: code)
        switch code {
        case EAI_AGAIN, EAI_FAIL:
            return .connectFailed(SMBConnectFailure(reason: .nameResolution, attempts: [resolve]))
        case EAI_MEMORY:
            return .connectFailed(SMBConnectFailure(reason: .localResources, attempts: [resolve]))
        case EAI_SYSTEM:
            return .connectFailed(SMBConnectFailure(
                reason: SMBConnectFailure.Reason(errno: errno),
                attempts: [resolve, SMBConnectFailure.Attempt(operation: "getaddrinfo (errno)", code: errno)]
            ))
        default:
            return .invalidAddress
        }
    }

    /// A failure of the connect syscalls for one candidate address, unless the transport is closing (`connectionClosed`).
    /// EBADF means a concurrent close. connect and poll call again after EINTR before they get here; the setup calls that do
    /// get here (fcntl, getsockopt, setsockopt) do not block, so an EINTR from them is read as a close too.
    private func candidateFailure(operation: String, errnoValue: Int32) -> Error {
        if isConnectionTerminal() || errnoValue == EBADF || errnoValue == EINTR {
            return SMBTransportError.connectionClosed
        }
        return ConnectCandidateFailure(errno: errnoValue, operation: operation)
    }

    private func sendBlocking(
        _ segments: [[UInt8]],
        beforeWriterCall: () -> Bool
    ) throws -> Int32 {
        let descriptor = try acquireOpenDescriptorLease()
        defer { releaseDescriptorLease(descriptor) }

        for segment in segments where !segment.isEmpty {
            var sent = 0
            var callStarted = interruptibleCallStart()
            while sent < segment.count {
                guard beforeWriterCall(), descriptorAllowsSyscall(descriptor) else {
                    throw SMBTransportError.connectionClosed
                }
                let result: POSIXSocketCallResult<Int>
                do {
                    result = try writer(descriptor, segment, sent)
                } catch {
                    // The write boundary is unknown once the writer has been entered.
                    // Retire the connection before returning this lease so no new send
                    // can start in the partial-write failure window.
                    poison()
                    throw error
                }
                let count = result.value
                if count < 0, result.errno == EINTR {
                    // The next attempt rechecks cancellation/poison, so an interrupted send cannot spin forever.
                    do {
                        try checkInterruptedCallWithinTimeout(since: callStarted)
                    } catch {
                        poison()
                        throw error
                    }
                    continue
                }
                guard count > 0, count <= segment.count - sent else {
                    let error = socketError(operation: "send", errnoValue: count < 0 ? result.errno : nil)
                    poison()
                    throw error
                }
                sent += count
                callStarted = interruptibleCallStart()
            }
        }
        return descriptor
    }

    private func receiveBlocking(maxLength: Int) throws -> [UInt8] {
        let descriptor = try acquireOpenDescriptorLease()
        defer { releaseDescriptorLease(descriptor) }

        let callStarted = interruptibleCallStart()
        return try [UInt8](unsafeUninitializedCapacity: maxLength) { buffer, initializedCount in
            initializedCount = 0
            var count: Int
            var errnoValue: Int32
            repeat {
                guard descriptorAllowsSyscall(descriptor) else {
                    throw SMBTransportError.connectionClosed
                }
                let result = reader(
                    descriptor,
                    buffer.baseAddress.map { UnsafeMutableRawPointer($0) },
                    maxLength
                )
                count = result.value
                errnoValue = result.errno
                if count < 0, errnoValue == EINTR {
                    try checkInterruptedCallWithinTimeout(since: callStarted)
                }
            } while count < 0 && errnoValue == EINTR
            guard count > 0 else {
                if count == 0 { throw SMBTransportError.connectionClosed }
                // The same word as NWConnectionTransport.ioError, so a failure reads alike on either transport (issue 302).
                throw socketError(operation: "receive", errnoValue: errnoValue)
            }
            guard count <= maxLength else {
                throw SMBTransportError.socketFailure("receive returned an invalid byte count")
            }
            initializedCount = count
        }
    }

    private func connectInstalledCandidate(
        _ descriptor: Int32,
        address: UnsafePointer<sockaddr>?,
        length: socklen_t,
        deadline: ContinuousClock.Instant?
    ) throws {
        var candidateFinished = false
        defer {
            if !candidateFinished {
                let completion = finishConnectingCandidate(descriptor, promote: false)
                closeClaimedDescriptorIfNeeded(descriptor, claimed: completion.closeClaimed)
            }
        }

        try disableSIGPIPEIfNeeded(descriptor)
        try connectSocket(descriptor, address: address, length: length, deadline: deadline)
        applyTCPNoDelayIfNeeded(descriptor)
        try applySocketTimeoutIfNeeded(descriptor)

        let completion = finishConnectingCandidate(descriptor, promote: true)
        candidateFinished = true
        closeClaimedDescriptorIfNeeded(descriptor, claimed: completion.closeClaimed)
        guard completion.promoted else { throw SMBTransportError.connectionClosed }
    }

    private func connectSocket(
        _ descriptor: Int32,
        address: UnsafePointer<sockaddr>?,
        length: socklen_t,
        deadline: ContinuousClock.Instant?
    ) throws {
        guard descriptorAllowsSyscall(descriptor) else { throw SMBTransportError.connectionClosed }
        let getFlagsResult = syscalls.fcntl(descriptor, F_GETFL, 0)
        let flags = getFlagsResult.value
        guard flags >= 0 else {
            throw candidateFailure(
                operation: "fcntl(F_GETFL)",
                errnoValue: getFlagsResult.errno
            )
        }
        guard descriptorAllowsSyscall(descriptor) else { throw SMBTransportError.connectionClosed }
        let setNonblockingResult = syscalls.fcntl(descriptor, F_SETFL, flags | DarwinOrGlibc.oNonBlock)
        guard setNonblockingResult.value >= 0 else {
            throw candidateFailure(
                operation: "fcntl(F_SETFL)",
                errnoValue: setNonblockingResult.errno
            )
        }

        guard descriptorAllowsSyscall(descriptor) else { throw SMBTransportError.connectionClosed }
        let connectResult = syscalls.connect(descriptor, address, length)
        if connectResult.value == 0 || connectResult.errno == EISCONN {
            try restoreBlockingFlags(flags, descriptor: descriptor)
            return
        }
        switch connectResult.errno {
        case EINTR, EINPROGRESS, EALREADY:
            break
        default:
            throw candidateFailure(
                operation: "connect",
                errnoValue: connectResult.errno
            )
        }

        while true {
            guard descriptorAllowsSyscall(descriptor) else { throw SMBTransportError.connectionClosed }
            let pollTimeout = try connectPollTimeout(deadline: deadline)
            let pollResult = syscalls.poll(descriptor, Int16(POLLOUT), pollTimeout)

            if pollResult.value.result == 0 {
                // For an unbounded connect this is only the 100 ms retirement heartbeat.
                // For a finite connect, an early poll timeout is likewise not terminal
                // until the absolute monotonic deadline has actually elapsed.
                guard descriptorAllowsSyscall(descriptor) else { throw SMBTransportError.connectionClosed }
                if let deadline, syscalls.now() >= deadline { throw ConnectCandidateFailure.deadline }
                continue
            }
            if pollResult.value.result < 0 {
                guard descriptorAllowsSyscall(descriptor) else { throw SMBTransportError.connectionClosed }
                if pollResult.errno == EINTR {
                    if let deadline, syscalls.now() >= deadline { throw ConnectCandidateFailure.deadline }
                    continue
                }
                // In particular, Darwin's poll(2) EAGAIN is a syscall failure, not a
                // connect timeout (the generic socket error normalizer maps EAGAIN).
                throw candidateFailure(operation: "poll", errnoValue: pollResult.errno)
            }

            let revents = pollResult.value.revents
            if revents & Int16(POLLNVAL) != 0 {
                throw ConnectCandidateFailure(operation: "poll (POLLNVAL)", code: nil, reason: .other)
            }
            let completionEvents = Int16(POLLOUT | POLLERR | POLLHUP)
            guard revents & completionEvents != 0 else {
                throw ConnectCandidateFailure(operation: "poll (revents \(revents))", code: nil, reason: .other)
            }

            // SO_ERROR is meaningful only after poll reports a positive completion event.
            guard descriptorAllowsSyscall(descriptor) else { throw SMBTransportError.connectionClosed }
            let socketErrorResult = syscalls.getSocketError(descriptor)
            guard socketErrorResult.value.result == 0 else {
                throw candidateFailure(
                    operation: "getsockopt(SO_ERROR)",
                    errnoValue: socketErrorResult.errno
                )
            }
            let socketErrorValue = socketErrorResult.value.socketError
            guard socketErrorValue == 0 else {
                throw ConnectCandidateFailure(errno: socketErrorValue, operation: "connect")
            }

            try restoreBlockingFlags(flags, descriptor: descriptor)
            return
        }
    }

    private func connectPollTimeout(deadline: ContinuousClock.Instant?) throws -> Int32 {
        guard let deadline else { return 100 }
        let remaining = syscalls.now().duration(to: deadline)
        guard remaining > .zero else { throw ConnectCandidateFailure.deadline }
        return remaining.pollMillisecondsCeiling(maximum: 100)
    }

    private func restoreBlockingFlags(_ flags: Int32, descriptor: Int32) throws {
        // Restoration is part of confirming the connection. A terminal transition
        // prevents a new restoration syscall, and a transition during the syscall is
        // detected before the caller can promote the candidate.
        guard descriptorAllowsSyscall(descriptor) else { throw SMBTransportError.connectionClosed }
        let restoreResult = syscalls.fcntl(descriptor, F_SETFL, flags)
        guard restoreResult.value >= 0 else {
            throw candidateFailure(
                operation: "fcntl(F_SETFL restore)",
                errnoValue: restoreResult.errno
            )
        }
        guard descriptorAllowsSyscall(descriptor) else { throw SMBTransportError.connectionClosed }
    }

    // ピアが切断済みのソケットへの send() は SIGPIPE を発生させ、デフォルト動作は
    // クラッシュレポート無しのプロセス即死 (Obaket で「切れた SMB セッションへの
    // preview read でアプリごと落ちる」として実際に発生)。Darwin では fd 単位の
    // SO_NOSIGPIPE で抑止し、send は EPIPE エラーとして返して SMBTransportError に
    // 正規化させる。Linux に SO_NOSIGPIPE は無いので send 側の MSG_NOSIGNAL で抑止する。
    private func disableSIGPIPEIfNeeded(_ descriptor: Int32) throws {
        #if !os(Linux)
        var enabled: Int32 = 1
        let length = socklen_t(MemoryLayout<Int32>.size)
        guard descriptorAllowsSyscall(descriptor) else { throw SMBTransportError.connectionClosed }
        let result = syscalls.setSocketOption(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, length)
        guard result.value == 0 else {
            throw candidateFailure(
                operation: "setsockopt(SO_NOSIGPIPE)",
                errnoValue: result.errno
            )
        }
        #endif
    }

    private func applyTCPNoDelayIfNeeded(_ descriptor: Int32) {
        var enabled: Int32 = 1
        let length = socklen_t(MemoryLayout<Int32>.size)
        guard descriptorAllowsSyscall(descriptor) else { return }
        let result = syscalls.setSocketOption(
            descriptor,
            Int32(IPPROTO_TCP),
            Int32(TCP_NODELAY),
            &enabled,
            length
        )
        // Darwin refuses the option with EINVAL once the socket is shut down (a cancellation or close() racing the
        // connect) or the peer reset it, which the operation reports itself (measured on macOS 27.0.1, 2026-12-07).
        guard result.value != 0, result.errno != EINVAL else { return }
        // The connection still works, only without TCP_NODELAY. Each connect candidate tries it.
        warn(.socketOptionFailed, "option=TCP_NODELAY errno=\(result.errno)")
    }

    private func applySocketTimeoutIfNeeded(_ descriptor: Int32) throws {
        guard let timeout else { return }
        var value = timeout.timevalValue
        let length = socklen_t(MemoryLayout<timeval>.size)
        guard descriptorAllowsSyscall(descriptor) else { throw SMBTransportError.connectionClosed }
        let receiveResult = syscalls.setSocketOption(descriptor, SOL_SOCKET, SO_RCVTIMEO, &value, length)
        guard receiveResult.value == 0 else {
            throw candidateFailure(
                operation: "setsockopt(SO_RCVTIMEO)",
                errnoValue: receiveResult.errno
            )
        }
        var sendValue = timeout.timevalValue
        guard descriptorAllowsSyscall(descriptor) else { throw SMBTransportError.connectionClosed }
        let sendResult = syscalls.setSocketOption(descriptor, SOL_SOCKET, SO_SNDTIMEO, &sendValue, length)
        guard sendResult.value == 0 else {
            throw candidateFailure(
                operation: "setsockopt(SO_SNDTIMEO)",
                errnoValue: sendResult.errno
            )
        }
    }

    private func enqueueSend(segments: [[UInt8]]) async throws {
        try Task.checkCancellation()
        let operation = POSIXSendOperation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                operation.install(continuation)
                sendEnqueueHook()
                sendQueue.async { [self] in
                    guard operation.activate() else { return }
                    do {
                        let descriptor = try sendBlocking(segments, beforeWriterCall: operation.beginWriterCall)
                        if isSocketOpen(descriptor), let continuation = operation.completeSuccessfully() {
                            continuation.resume()
                        } else if let continuation = operation.completeWithFailure() {
                            if operation.didCallWriter {
                                poison()
                            }
                            continuation.resume(throwing: SMBTransportError.connectionClosed)
                        }
                    } catch {
                        if let continuation = operation.completeWithFailure() {
                            if operation.didCallWriter {
                                // A writer call that errors before writing any bytes still
                                // poisons conservatively: its write boundary is not observable,
                                // so a retry could duplicate data.
                                poison()
                            }
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            operation.cancel { [self] in
                if operation.didCallWriter {
                    poison()
                }
            }
        }
    }

    private func acquireOpenDescriptorLease() throws -> Int32 {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        guard case .open(let descriptor) = connectionState,
              var record = descriptorLeaseRecords[descriptor],
              !record.retired else {
            throw SMBTransportError.connectionClosed
        }
        record.leaseCount += 1
        descriptorLeaseRecords[descriptor] = record
        return descriptor
    }

    private func releaseDescriptorLease(_ descriptor: Int32) {
        connectionLock.lock()
        guard var record = descriptorLeaseRecords[descriptor] else {
            noteInvariantBreakLocked("release_unknown_lease")
            connectionLock.unlock()
            reportPendingInvariantBreak()
            assertionFailure("released an unknown POSIX descriptor lease")
            return
        }
        assert(record.leaseCount > 0, "POSIX descriptor lease count underflow")
        record.leaseCount -= 1
        let closeClaimed = claimCloseIfEligible(record: &record)
        descriptorLeaseRecords[descriptor] = record
        connectionLock.unlock()

        closeClaimedDescriptorIfNeeded(descriptor, claimed: closeClaimed)
    }

    /// Admission check for a syscall on a leased descriptor.
    ///
    /// This is deliberately not atomic with the syscall itself: a terminal transition can
    /// land between the check and the call, so one in-flight syscall may still run after
    /// retirement. That is safe for the race this lease machinery exists to prevent
    /// (issues/073) — the lease keeps the descriptor from being closed and reused, so the
    /// late syscall reaches the same, already shut-down open-file description rather than an
    /// unrelated fd. Making it strictly atomic would require holding `connectionLock` across
    /// a blocking syscall, which deadlocks the terminal transition that must interrupt it.
    private func descriptorAllowsSyscall(_ descriptor: Int32) -> Bool {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        guard let record = descriptorLeaseRecords[descriptor] else { return false }
        return record.leaseCount > 0 && !record.retired
    }

    private func isSocketOpen(_ descriptor: Int32) -> Bool {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        guard case .open(let currentDescriptor) = connectionState,
              currentDescriptor == descriptor,
              let record = descriptorLeaseRecords[descriptor] else {
            return false
        }
        return !record.retired
    }

    private func isConnectionTerminal() -> Bool {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        switch connectionState {
        case .closed, .poisoned:
            return true
        case .idle, .connecting, .open:
            return false
        }
    }

    private func beginConnect() throws {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        guard case .idle = connectionState else { throw SMBTransportError.connectionClosed }
        connectionState = .connecting
    }

    private func installConnectingDescriptor(_ descriptor: Int32) -> Bool {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        guard case .connecting = connectionState else { return false }
        connectingDescriptor = descriptor
        descriptorLeaseRecords[descriptor] = DescriptorLeaseRecord(leaseCount: 1)
        return true
    }

    private func finishConnectingCandidate(
        _ descriptor: Int32,
        promote: Bool
    ) -> (promoted: Bool, closeClaimed: Bool) {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        guard var record = descriptorLeaseRecords[descriptor] else {
            // Reported by `closeClaimedDescriptorIfNeeded`, which every caller runs next.
            noteInvariantBreakLocked("finish_unknown_candidate")
            assertionFailure("finished an unknown POSIX connecting descriptor")
            return (false, false)
        }
        assert(record.leaseCount > 0, "POSIX candidate lease count underflow")

        let canPromote: Bool
        if case .connecting = connectionState {
            canPromote = promote && connectingDescriptor == descriptor && !record.retired
        } else {
            canPromote = false
        }

        if canPromote {
            connectingDescriptor = -1
            connectionState = .open(descriptor)
        } else {
            if connectingDescriptor == descriptor {
                connectingDescriptor = -1
            }
            if !record.retired {
                record.retired = true
                record.shutdownRequired = false
                record.shutdownAttemptCompleted = true
            }
        }

        record.leaseCount -= 1
        let closeClaimed = claimCloseIfEligible(record: &record)
        descriptorLeaseRecords[descriptor] = record
        return (canPromote, closeClaimed)
    }

    private func resetFailedConnectionAttempt() {
        connectionLock.lock()
        if case .connecting = connectionState {
            connectingDescriptor = -1
            connectionState = .idle
        }
        connectionLock.unlock()
    }

    private func transitionToTerminal(_ terminalState: ConnectionState) -> [Int32] {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        switch connectionState {
        case .closed, .poisoned:
            return []
        case .idle, .connecting, .open:
            break
        }

        var descriptors: [Int32] = []
        if case .open(let descriptor) = connectionState, descriptor >= 0 {
            descriptors.append(descriptor)
        }
        if connectingDescriptor >= 0, !descriptors.contains(connectingDescriptor) {
            descriptors.append(connectingDescriptor)
        }
        connectingDescriptor = -1
        connectionState = terminalState

        for descriptor in descriptors {
            guard var record = descriptorLeaseRecords[descriptor] else {
                // Reported by `retireAndInterruptDescriptors`, which every caller runs next.
                noteInvariantBreakLocked("terminal_unknown_descriptor")
                assertionFailure("terminal transition found an unknown POSIX descriptor")
                continue
            }
            record.retired = true
            record.shutdownRequired = true
            record.shutdownAttemptCompleted = false
            descriptorLeaseRecords[descriptor] = record
        }
        return descriptors
    }

    private func poison() {
        retireAndInterruptDescriptors(transitionToTerminal(.poisoned))
    }

    private func retireAndInterruptDescriptors(_ descriptors: [Int32]) {
        reportPendingInvariantBreak()
        for descriptor in descriptors {
            noteLifecycleFailure("shutdown", errno: shutdownDescriptor(descriptor))
            markShutdownAttemptCompleted(descriptor)
        }
    }

    private func markShutdownAttemptCompleted(_ descriptor: Int32) {
        connectionLock.lock()
        guard var record = descriptorLeaseRecords[descriptor] else {
            noteInvariantBreakLocked("shutdown_unknown_descriptor")
            connectionLock.unlock()
            reportPendingInvariantBreak()
            assertionFailure("completed shutdown for an unknown POSIX descriptor")
            return
        }
        assert(record.shutdownRequired, "completed an unrequired POSIX descriptor shutdown")
        record.shutdownAttemptCompleted = true
        let closeClaimed = claimCloseIfEligible(record: &record)
        descriptorLeaseRecords[descriptor] = record
        connectionLock.unlock()

        closeClaimedDescriptorIfNeeded(descriptor, claimed: closeClaimed)
    }

    private func claimCloseIfEligible(record: inout DescriptorLeaseRecord) -> Bool {
        guard record.retired,
              record.leaseCount == 0,
              record.shutdownAttemptCompleted,
              !record.closeClaimed else {
            return false
        }
        record.closeClaimed = true
        return true
    }

    private func closeClaimedDescriptorIfNeeded(_ descriptor: Int32, claimed: Bool) {
        reportPendingInvariantBreak()
        guard claimed else { return }
        noteLifecycleFailure("close", errno: closeDescriptor(descriptor))

        connectionLock.lock()
        if descriptorLeaseRecords[descriptor]?.closeClaimed == true {
            descriptorLeaseRecords.removeValue(forKey: descriptor)
        }
        connectionLock.unlock()
    }

    private func socketError(
        operation: String,
        errnoValue: Int32? = nil
    ) -> Error {
        let errnoValue = errnoValue ?? DarwinOrGlibc.errnoValue
        if isConnectionTerminal() {
            return SMBTransportError.connectionClosed
        }
        // SO_RCVTIMEO / SO_SNDTIMEO end a call with EAGAIN. ETIMEDOUT on a connected socket is the kernel giving up on
        // the connection, so it is a lost connection as on NWConnectionTransport.ioError (issue 295 H).
        if errnoValue == EAGAIN || errnoValue == EWOULDBLOCK {
            return SMBTransportError.timedOut
        }
        if errnoValue == EBADF {
            return SMBTransportError.connectionClosed
        }
        return SMBTransportError.socketFailure("\(operation) failed: errno \(errnoValue)")
    }

    /// send and recv call again after EINTR: a signal that the host process catches interrupts a blocked call even with
    /// SA_RESTART when a socket timeout is set (Linux, signal(7); measured on Linux 6.18, and on macOS 27.0.1 for a handler
    /// without SA_RESTART, 2026-12-12), and the connection is still open. A close wakes the call with shutdown, not a signal,
    /// and retires the descriptor that the next attempt checks first. Every restarted call waits the whole socket timeout again,
    /// so a signal that keeps arriving would hold the call past its limit: once the timeout has passed since the call began,
    /// this reports `timedOut` instead.
    private func checkInterruptedCallWithinTimeout(since callStarted: ContinuousClock.Instant?) throws {
        if let timeout, let callStarted, syscalls.now() - callStarted >= timeout {
            throw SMBTransportError.timedOut
        }
    }

    /// Without a timeout an interrupted call has no limit to keep, so the clock is not read on every send and recv.
    private func interruptibleCallStart() -> ContinuousClock.Instant? {
        timeout == nil ? nil : syscalls.now()
    }
}

private final class POSIXSendOperation: @unchecked Sendable {
    private enum State {
        case queued
        case active
        case completed
        case failed
        case cancelledBeforeStart
        case aborting
        case cancelled
    }

    private let lock = NSLock()
    private var state = State.queued
    private var continuation: CheckedContinuation<Void, Error>?
    private var writerCallCount = 0

    func install(_ continuation: CheckedContinuation<Void, Error>) {
        var resumeCancellation = false
        lock.lock()
        if case .cancelledBeforeStart = state {
            state = .cancelled
            resumeCancellation = true
        } else {
            self.continuation = continuation
        }
        lock.unlock()

        if resumeCancellation {
            continuation.resume(throwing: CancellationError())
        }
    }

    func activate() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard case .queued = state else { return false }
        state = .active
        return true
    }

    func beginWriterCall() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard case .active = state else { return false }
        writerCallCount += 1
        return true
    }

    var didCallWriter: Bool {
        lock.lock()
        defer { lock.unlock() }
        return writerCallCount > 0
    }

    func cancel(onActive: @escaping @Sendable () -> Void) {
        var continuationToResume: CheckedContinuation<Void, Error>?
        var abortActive = false

        lock.lock()
        switch state {
        case .queued:
            state = .cancelledBeforeStart
            continuationToResume = continuation
            continuation = nil
        case .active:
            state = .aborting
            abortActive = true
        case .completed, .failed, .cancelledBeforeStart, .aborting, .cancelled:
            break
        }
        lock.unlock()

        if abortActive {
            onActive()
            completeCancellation()
        } else {
            continuationToResume?.resume(throwing: CancellationError())
        }
    }

    func completeSuccessfully() -> CheckedContinuation<Void, Error>? {
        lock.lock()
        defer { lock.unlock() }
        guard case .active = state else { return nil }
        state = .completed
        let continuation = self.continuation
        self.continuation = nil
        return continuation
    }

    func completeWithFailure() -> CheckedContinuation<Void, Error>? {
        lock.lock()
        defer { lock.unlock() }
        guard case .active = state else { return nil }
        state = .failed
        let continuation = self.continuation
        self.continuation = nil
        return continuation
    }

    private func completeCancellation() {
        lock.lock()
        guard case .aborting = state else {
            lock.unlock()
            return
        }
        state = .cancelled
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()

        continuation?.resume(throwing: CancellationError())
    }
}

private extension Duration {
    /// Rounded up to whole microseconds, and at least 1µs: SO_RCVTIMEO / SO_SNDTIMEO of (0, 0) mean no limit, so a timeout
    /// below 1µs (zero and negative too) would otherwise turn into a recv that never times out (issue 142). Zero and
    /// negative are not refused: `POSIXSocketTransport.init(timeout:)` does not throw, and the connect that comes first
    /// already fails them with `timedOut` unless it completes at once.
    var timevalValue: timeval {
        guard self > .microseconds(1) else { return timeval(tv_sec: 0, tv_usec: 1) }
        let components = self.components
        let attosecondsPerMicrosecond: Int64 = 1_000_000_000_000
        var seconds = components.seconds
        var microseconds = (components.attoseconds + attosecondsPerMicrosecond - 1) / attosecondsPerMicrosecond
        if microseconds == 1_000_000 {
            if seconds == .max {
                microseconds = 999_999
            } else {
                seconds += 1
                microseconds = 0
            }
        }
        return timeval(tv_sec: DarwinOrGlibc.time(seconds), tv_usec: DarwinOrGlibc.suseconds(microseconds))
    }

    func pollMillisecondsCeiling(maximum: Int32) -> Int32 {
        precondition(maximum > 0)
        guard self < .milliseconds(Int64(maximum)) else { return maximum }
        let attosecondsPerMillisecond: Int64 = 1_000_000_000_000_000
        let attoseconds = max(0, components.attoseconds)
        let roundedFraction = (attoseconds + attosecondsPerMillisecond - 1) / attosecondsPerMillisecond
        let milliseconds = max(1, max(0, components.seconds) * 1_000 + roundedFraction)
        return Int32(min(milliseconds, Int64(maximum)))
    }
}

private enum DarwinOrGlibc {
    static var errnoValue: Int32 {
        #if os(Linux)
        Glibc.errno
        #else
        Darwin.errno
        #endif
    }

    // Linux は send フラグの MSG_NOSIGNAL で SIGPIPE を抑止する
    // (Darwin は fd 単位の SO_NOSIGPIPE で抑止済みなのでフラグ不要)。
    static var sendFlagsSuppressingSIGPIPE: Int32 {
        #if os(Linux)
        Int32(MSG_NOSIGNAL)
        #else
        0
        #endif
    }

    static var oNonBlock: Int32 {
        #if os(Linux)
        Int32(Glibc.O_NONBLOCK)
        #else
        Int32(Darwin.O_NONBLOCK)
        #endif
    }

    static func getaddrinfo(
        _ host: String,
        _ service: String,
        _ hints: UnsafePointer<addrinfo>,
        _ result: UnsafeMutablePointer<UnsafeMutablePointer<addrinfo>?>
    ) -> Int32 {
        #if os(Linux)
        Glibc.getaddrinfo(host, service, hints, result)
        #else
        Darwin.getaddrinfo(host, service, hints, result)
        #endif
    }

    static func socket(_ family: Int32, _ type: Int32, _ protocolValue: Int32) -> Int32 {
        #if os(Linux)
        Glibc.socket(family, type, protocolValue)
        #else
        Darwin.socket(family, type, protocolValue)
        #endif
    }

    /// Returns errno, or 0 when the call succeeded.
    static func close(_ fd: Int32) -> Int32 {
        #if os(Linux)
        let result = Glibc.close(fd)
        #else
        let result = Darwin.close(fd)
        #endif
        return result < 0 ? errnoValue : 0
    }

    /// Returns errno, or 0 when the call succeeded.
    static func shutdown(_ fd: Int32) -> Int32 {
        // SHUT_RDWR で read/write 両方向を落とす。blocking recv/send を「起こす」ための操作。
        #if os(Linux)
        let result = Glibc.shutdown(fd, Int32(SHUT_RDWR))
        #else
        let result = Darwin.shutdown(fd, SHUT_RDWR)
        #endif
        return result < 0 ? errnoValue : 0
    }

    static func connect(_ fd: Int32, _ address: UnsafePointer<sockaddr>?, _ length: socklen_t) -> Int32 {
        #if os(Linux)
        Glibc.connect(fd, address, length)
        #else
        Darwin.connect(fd, address, length)
        #endif
    }

    static func send(_ fd: Int32, _ buffer: UnsafeRawPointer?, _ length: Int, _ flags: Int32) -> Int {
        #if os(Linux)
        Glibc.send(fd, buffer, length, flags)
        #else
        Darwin.send(fd, buffer, length, flags)
        #endif
    }

    static func recv(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ length: Int, _ flags: Int32) -> Int {
        #if os(Linux)
        Glibc.recv(fd, buffer, length, flags)
        #else
        Darwin.recv(fd, buffer, length, flags)
        #endif
    }

    static func fcntl(_ fd: Int32, _ command: Int32, _ value: Int32) -> Int32 {
        #if os(Linux)
        Glibc.fcntl(fd, command, value)
        #else
        Darwin.fcntl(fd, command, value)
        #endif
    }

    static func poll(_ fds: UnsafeMutablePointer<pollfd>?, _ nfds: nfds_t, _ timeout: Int32) -> Int32 {
        #if os(Linux)
        Glibc.poll(fds, nfds, timeout)
        #else
        Darwin.poll(fds, nfds, timeout)
        #endif
    }

    static func getsockopt(
        _ fd: Int32,
        _ level: Int32,
        _ optionName: Int32,
        _ optionValue: UnsafeMutableRawPointer?,
        _ optionLength: UnsafeMutablePointer<socklen_t>?
    ) -> Int32 {
        #if os(Linux)
        Glibc.getsockopt(fd, level, optionName, optionValue, optionLength)
        #else
        Darwin.getsockopt(fd, level, optionName, optionValue, optionLength)
        #endif
    }

    static func setsockopt(
        _ fd: Int32,
        _ level: Int32,
        _ optionName: Int32,
        _ optionValue: UnsafeRawPointer?,
        _ optionLength: socklen_t
    ) -> Int32 {
        #if os(Linux)
        Glibc.setsockopt(fd, level, optionName, optionValue, optionLength)
        #else
        Darwin.setsockopt(fd, level, optionName, optionValue, optionLength)
        #endif
    }

    static func time(_ value: Int64) -> time_t {
        time_t(value)
    }

    static func suseconds(_ value: Int64) -> suseconds_t {
        suseconds_t(value)
    }
}
