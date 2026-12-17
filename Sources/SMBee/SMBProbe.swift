import Foundation

// The retry and the frame receive are written out here instead of shared with `SMBClient.withSession` and the session's
// reader (issue 146). Sharing the receive would move the session's reader, which reads each frame on its actor, into a
// function off the actor, so every frame would cross executors on the READ path. The probe's retry has no session to
// close and no warning to report, so a shared loop would only take branches for them. Reconsider when the probe gains
// a session (an authenticated probe) or the reader stops reading on the actor.
/// Reads what a server offers in NEGOTIATE, without logging on.
public enum SMBProbe {
    /// Sends one NEGOTIATE and returns what the server selected.
    ///
    /// The default transport has no receive timeout, so a host that accepts the TCP connection but never answers keeps
    /// this call waiting. To bound it, wrap the call in ``SMBOperationDeadline/run(timeout:operation:)`` or pass a
    /// `makeTransport` that returns a `POSIXSocketTransport(timeout:)`.
    public static func probe(
        host: String,
        port: UInt16 = 445,
        makeTransport: @Sendable () -> SMBTransport = { SMBClient.makeDefaultTransport() }
    ) async throws -> SMBProbeResult {
        var retryConnectionLoss = true
        while true {
            let transport = makeTransport()
            do {
                let result = try await probeOnce(host: host, port: port, transport: transport)
                transport.close()
                return result
            } catch {
                transport.close()
                guard error.isSMBConnectionLoss else {
                    throw error
                }
                guard retryConnectionLoss else {
                    throw SMBError.connectionLost(operation: "PROBE")
                }
                retryConnectionLoss = false
            }
        }
    }

    private static func probeOnce(
        host: String,
        port: UInt16,
        transport: SMBTransport
    ) async throws -> SMBProbeResult {
        do {
            try await transport.connect(host: host, port: port)
        } catch {
            throw SMBTransportError.normalizingConnectError(error)
        }

        let request = try SMBNegotiateCodec.encodeRequest(clientGuid: UUID(), salt: SMBNegotiateCodec.makePreauthSalt())
        if ProcessInfo.processInfo.environment["SMBEE_DEBUG"] == "1" {
            let traceWire = ProcessInfo.processInfo.environment["SMBEE_TRACE_WIRE"] == "1"
            FileHandle.standardError.write(
                Data("NEGOTIATE request (\(request.count) bytes): \(SMBDebug.packetSummary(request, traceWire: traceWire))\n".utf8)
            )
        }
        try await transport.send(DirectTCPFraming.segments([request]))
        let response = try await receiveFramedMessage(from: transport)
        if ProcessInfo.processInfo.environment["SMBEE_DEBUG"] == "1" {
            let traceWire = ProcessInfo.processInfo.environment["SMBEE_TRACE_WIRE"] == "1"
            FileHandle.standardError.write(
                Data("NEGOTIATE response (\(response.count) bytes): \(SMBDebug.packetSummary(response, traceWire: traceWire))\n".utf8)
            )
        }
        return try SMBNegotiateCodec.decodeResponse(response)
    }

    private static func receiveFramedMessage(from transport: SMBTransport) async throws -> [UInt8] {
        let header = try await receiveExactly(4, from: transport)
        let length = try DirectTCPFraming.length(from: header)
        return try await receiveExactly(length, from: transport)
    }

    private static func receiveExactly(_ count: Int, from transport: SMBTransport) async throws -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(count)
        while bytes.count < count {
            let chunk = try await transport.receive(maxLength: count - bytes.count)
            guard !chunk.isEmpty else { throw SMBTransportError.connectionClosed }
            bytes.append(contentsOf: chunk)
        }
        return bytes
    }
}

public enum SMBURLParser {
    public struct ReadURL: Equatable, Sendable {
        public var username: String?
        public var password: String?
        public var host: String
        public var port: UInt16
        public var share: String
        public var path: String
    }

    public struct ServerURL: Equatable, Sendable {
        public var username: String?
        public var password: String?
        public var host: String
        public var port: UInt16
    }

    public static func parseServerURL(_ value: String) throws -> ServerURL {
        let (components, host, port) = try serverComponents(value, usage: "smb://[user@]host[:port]")
        guard components.percentEncodedPath.isEmpty || components.percentEncodedPath == "/" else {
            throw SMBCodecError.invalidValue("SMB server URL must not include a share/path")
        }
        let (username, password) = try userInfo(components)
        return ServerURL(username: username, password: password, host: host, port: port)
    }

    public static func parseReadURL(_ value: String) throws -> ReadURL {
        let (components, host, port) = try serverComponents(value, usage: "smb://[user@]host[:port]/share[/path]")
        // Leading and trailing slashes are dropped (`smb://host/share/dir/`), but an empty component inside the path
        // (`a//b`) is refused, as `SMBPath.normalize` refuses it for the library's paths.
        let trimmedPath = SMBPathSeparator.trimmingBoundarySeparators(components.percentEncodedPath, kind: .slash)
        let parts = try (trimmedPath.isEmpty ? [] : SMBPathSeparator.split(
            trimmedPath,
            kind: .slash,
            omittingEmptySubsequences: false
        )).map { try decodeSMBURLPathComponent($0) }
        guard let share = parts.first else {
            throw SMBCodecError.invalidValue("SMB URL must include a share")
        }
        let normalizedShare = try SMBShareName(share).rawValue
        let path = parts.dropFirst().joined(separator: "\\")
        let normalizedPath = try SMBPath.normalize(path)
        let (username, password) = try userInfo(components)
        return ReadURL(username: username, password: password, host: host, port: port, share: normalizedShare, path: normalizedPath)
    }

    /// The `smb` URL's components, host and port (445 when the URL names none). `usage` is the form the error shows.
    private static func serverComponents(_ value: String, usage: String) throws -> (URLComponents, String, UInt16) {
        guard let components = URLComponents(string: value), components.scheme == "smb", let host = components.host else {
            throw SMBCodecError.invalidValue("expected \(usage)")
        }
        let port = components.port ?? 445
        guard (1...65535).contains(port) else {
            throw SMBCodecError.invalidValue("invalid port")
        }
        return (components, host, UInt16(port))
    }

    private static func userInfo(_ components: URLComponents) throws -> (username: String?, password: String?) {
        (
            try components.percentEncodedUser.map(decodeSMBURLUserInfo),
            try components.percentEncodedPassword.map(decodeSMBURLUserInfo)
        )
    }

    private static func decodeSMBURLPathComponent(_ value: String) throws -> String {
        guard let decoded = value.removingPercentEncoding else {
            throw SMBCodecError.invalidValue("SMB URL path contains invalid percent encoding")
        }
        switch SMBPath.componentProblem(decoded) {
        case .empty: throw SMBCodecError.invalidValue("SMB URL path must not contain empty components")
        case .dotOrDotDot: throw SMBCodecError.invalidValue("SMB URL path must not contain . or .. components")
        case .separator: throw SMBCodecError.invalidValue("SMB URL path component must not contain path separators")
        case .nul: throw SMBCodecError.invalidValue("SMB URL path must not contain NUL")
        case nil: return decoded
        }
    }

    private static func decodeSMBURLUserInfo(_ value: String) throws -> String {
        guard let decoded = value.removingPercentEncoding else {
            throw SMBCodecError.invalidValue("SMB URL user info contains invalid percent encoding")
        }
        return decoded
    }
}
