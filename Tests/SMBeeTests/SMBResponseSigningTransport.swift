import Foundation
@testable import SMBee

/// The key `SMBSession(signingKey:)` fixtures share with `SMBResponseSigningTransport`.
let testSessionSigningKey = [UInt8](repeating: 0x11, count: 16)

/// Wraps a scripted transport and signs each plaintext SMB2 message it delivers, as a server
/// signs its response to a signed request. A session that holds a signing key requires that
/// signature (issue 165), so scripts written as unsigned bytes go through this wrapper.
/// Transform frames and bytes that are not an SMB2 message pass through unchanged. Do not wrap
/// a script whose point is an unsigned or wrongly signed response.
final class SMBResponseSigningTransport: SMBTransport, @unchecked Sendable {
    let inner: SMBTransport
    private let key: [UInt8]
    private let algorithm: SMBSessionSigningAlgorithm
    private let lock = NSLock()
    private var frames = DirectTCPTestFrameReader()
    private var ready: [UInt8] = []
    private var innerReachedEOF = false

    init(_ inner: SMBTransport, key: [UInt8] = testSessionSigningKey, algorithm: SMBSessionSigningAlgorithm = .aesCMAC) {
        self.inner = inner
        self.key = key
        self.algorithm = algorithm
    }

    func connect(host: String, port: UInt16) async throws {
        try await inner.connect(host: host, port: port)
    }

    func send(_ bytes: [UInt8]) async throws {
        try await inner.send(bytes)
    }

    func send(_ segments: [[UInt8]]) async throws {
        try await inner.send(segments)
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        while true {
            let next: [UInt8]? = lock.withLock {
                if !ready.isEmpty {
                    let count = min(maxLength, ready.count)
                    let chunk = Array(ready.prefix(count))
                    ready.removeFirst(count)
                    return chunk
                }
                return innerReachedEOF ? [] : nil
            }
            if let next { return next }
            let bytes = try await inner.receive(maxLength: maxLength)
            try lock.withLock {
                if bytes.isEmpty {
                    // A truncated frame before EOF is delivered as it came.
                    ready.append(contentsOf: frames.remainderAtEOF())
                    innerReachedEOF = true
                    return
                }
                frames.append(bytes)
                while let item = frames.next() {
                    switch item {
                    case .packet(let prefix, let packet):
                        ready.append(contentsOf: prefix)
                        ready.append(contentsOf: try serverSignedTestMessage(packet, key: key, algorithm: algorithm))
                    case .unframed(let bytes):
                        ready.append(contentsOf: bytes)
                    }
                }
            }
        }
    }

    func close() {
        inner.close()
    }
}

/// Signs responses as a server does after authentication, with the key the server derives from
/// what the client sent: the NTLM session key, and on SMB 3.1.1 the preauth integrity hash of the
/// NEGOTIATE and SESSION_SETUP exchange. Messages before the final SESSION_SETUP response pass
/// unchanged; that response is the first one signed, as a server signs it (MS-SMB2 §3.3.5.5.3). Each frame is signed when the session reads it, so a script handed over in one
/// piece still has its post-auth responses signed after the AUTHENTICATE request went out.
final class SMBSessionSetupSigningTransport: SMBTransport, @unchecked Sendable {
    let inner: SMBTransport
    private let credential: SMBCredential
    private let algorithm: SMBSessionSigningAlgorithm
    private let lock = NSLock()
    private var frames = DirectTCPTestFrameReader()
    private var ready: [UInt8] = []
    private var innerReachedEOF = false
    private var preauthMessages: [[UInt8]] = []
    private var dialect: UInt16?
    private var authenticateMessage: [UInt8]?
    private var signingKey: [UInt8]?

    init(_ inner: SMBTransport, credential: SMBCredential, algorithm: SMBSessionSigningAlgorithm) {
        self.inner = inner
        self.credential = credential
        self.algorithm = algorithm
    }

    func connect(host: String, port: UInt16) async throws {
        try await inner.connect(host: host, port: port)
    }

    func send(_ bytes: [UInt8]) async throws {
        try recordPreauthRequest(bytes)
        try await inner.send(bytes)
    }

    func send(_ segments: [[UInt8]]) async throws {
        try recordPreauthRequest(segments.flatMap { $0 })
        try await inner.send(segments)
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        while true {
            let next: [UInt8]? = try lock.withLock {
                if ready.isEmpty, let item = frames.next() {
                    ready = try deliverLocked(item)
                }
                if !ready.isEmpty {
                    let count = min(maxLength, ready.count)
                    let chunk = Array(ready.prefix(count))
                    ready.removeFirst(count)
                    return chunk
                }
                return innerReachedEOF ? [] : nil
            }
            if let next { return next }
            let bytes = try await inner.receive(maxLength: maxLength)
            lock.withLock {
                if bytes.isEmpty {
                    ready.append(contentsOf: frames.remainderAtEOF())
                    innerReachedEOF = true
                } else {
                    frames.append(bytes)
                }
            }
        }
    }

    func close() {
        inner.close()
    }

    private func recordPreauthRequest(_ bytes: [UInt8]) throws {
        var reader = DirectTCPTestFrameReader()
        reader.append(bytes)
        try lock.withLock {
            guard signingKey == nil else { return }
            while let item = reader.next() {
                guard case .packet(_, let packet) = item, packet.count >= SMB2Header.encodedSize else { continue }
                let command = try SMB2Header.decode(packet).command
                guard command == SMBNegotiateConstants.commandNegotiate || command == SMB2Commands.sessionSetup else { continue }
                preauthMessages.append(packet)
                if let message = testNTLMAuthenticateMessage(sessionSetupRequest: packet) {
                    authenticateMessage = message
                }
            }
        }
    }

    private func deliverLocked(_ item: DirectTCPTestFrameReader.Item) throws -> [UInt8] {
        guard case .packet(let prefix, let packet) = item else {
            if case .unframed(let bytes) = item { return bytes }
            return []
        }
        if let signingKey {
            return prefix + (try serverSignedTestMessage(packet, key: signingKey, algorithm: algorithm))
        }
        guard packet.count >= SMB2Header.encodedSize else { return prefix + packet }
        let header = try SMB2Header.decode(packet)
        if header.command == SMBNegotiateConstants.commandNegotiate {
            dialect = readUInt16LE(packet, at: SMB2Header.encodedSize + 4)
            preauthMessages.append(packet)
        } else if header.command == SMB2Commands.sessionSetup, header.status == SMB2Status.moreProcessingRequired {
            preauthMessages.append(packet)
        } else if header.command == SMB2Commands.sessionSetup, header.status == SMB2Status.success {
            let key = try deriveSigningKeyLocked()
            signingKey = key
            return prefix + (try serverSignedTestMessage(packet, key: key, algorithm: algorithm))
        }
        return prefix + packet
    }

    private func deriveSigningKeyLocked() throws -> [UInt8] {
        guard let authenticateMessage, let dialect else {
            throw SMBCodecError.invalidValue("session setup signing fixture saw no NEGOTIATE response or AUTHENTICATE request")
        }
        let sessionKey = try testNTLMExportedSessionKey(authenticateMessage: authenticateMessage, credential: credential)
        guard dialect == SMBNegotiateConstants.dialect311 else {
            return SMBCrypto.smb3SigningKey(sessionKey: sessionKey)
        }
        return SMBCrypto.smb311SigningKey(
            sessionKey: sessionKey,
            preauthIntegrityHash: SMBCrypto.smb311PreauthIntegrityHash(preauthMessages)
        )
    }
}

/// Splits a Direct TCP byte stream into frames as they complete. A broken frame prefix hands back
/// the rest of the stream unchanged, so a script that breaks the framing on purpose still reaches
/// the session as it was written.
struct DirectTCPTestFrameReader {
    enum Item {
        case packet(prefix: [UInt8], packet: [UInt8])
        case unframed([UInt8])
    }

    private var raw: [UInt8] = []

    mutating func append(_ bytes: [UInt8]) {
        raw.append(contentsOf: bytes)
    }

    mutating func next() -> Item? {
        guard raw.count >= 4 else { return nil }
        let prefix = Array(raw.prefix(4))
        guard let length = try? DirectTCPFraming.length(from: prefix) else {
            defer { raw.removeAll() }
            return .unframed(raw)
        }
        guard raw.count >= 4 + length else { return nil }
        let packet = Array(raw[4..<(4 + length)])
        raw.removeFirst(4 + length)
        return .packet(prefix: prefix, packet: packet)
    }

    /// The bytes of an incomplete frame left when the stream ends.
    mutating func remainderAtEOF() -> [UInt8] {
        defer { raw.removeAll() }
        return raw
    }
}

/// Signs each message of a plaintext SMB2 response (a compound chain message by message) as a
/// server does for a signed request. STATUS_PENDING interims stay unsigned, so every async
/// script also covers the client's interim exemption. A message with MessageId 0xFFFF…FF (an
/// oplock or lease break notification) stays unsigned too: it answers no request, and a server
/// sends it with SessionId 0, so no session's key signs it (MS-SMB2 §3.3.4.6, §3.3.4.7). Other
/// bytes pass through unchanged.
func serverSignedTestMessage(
    _ packet: [UInt8],
    key: [UInt8] = testSessionSigningKey,
    algorithm: SMBSessionSigningAlgorithm = .aesCMAC
) throws -> [UInt8] {
    guard packet.count >= SMB2Header.encodedSize, packet.starts(with: [0xFE, 0x53, 0x4D, 0x42]) else {
        return packet
    }
    var result: [UInt8] = []
    var offset = 0
    while offset < packet.count {
        guard packet.count - offset >= SMB2Header.encodedSize else {
            result.append(contentsOf: packet[offset...])
            break
        }
        let next = Int(readUInt32LE(packet, at: offset + 20))
        let end = next == 0 || offset + next > packet.count ? packet.count : offset + next
        var message = Array(packet[offset..<end])
        message[16] |= UInt8(SMB2Flags.serverToRedir) // scripts are written without the flag every server sets
        if readUInt32LE(message, at: 8) == SMB2Status.pending || message[24..<32].allSatisfy({ $0 == 0xFF }) {
            result.append(contentsOf: message)
        } else {
            result.append(contentsOf: try signedTestPacket(message, algorithm: algorithm, key: key, sender: .server))
        }
        offset = end
    }
    return result
}
