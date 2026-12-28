@testable import SMBee

/// Stateless builders of the SMB responses and DirectTCP frames the fakes replay (issue 217). A namespace rather than
/// a protocol extension, so static contexts, fake transports and free functions call the same bytes as the test
/// classes instead of keeping their own copies.
enum SMBTestWire {
    static func hexBytes(_ value: String) -> [UInt8] {
        stride(from: 0, to: value.count, by: 2).map {
            let start = value.index(value.startIndex, offsetBy: $0)
            let end = value.index(start, offsetBy: 2)
            return UInt8(value[start..<end], radix: 16)!
        }
    }

    static func makeNTLMChallengeMessage(targetInfo: [UInt8]) -> [UInt8] {
        let targetName = NTLM.utf16le("Server")
        let targetNameOffset = UInt32(48)
        let targetInfoOffset = targetNameOffset + UInt32(targetName.count)
        var writer = SMBByteWriter()
        writer.writeBytes(Array("NTLMSSP\0".utf8))
        writer.writeUInt32LE(2)
        writer.writeUInt16LE(UInt16(targetName.count))
        writer.writeUInt16LE(UInt16(targetName.count))
        writer.writeUInt32LE(targetNameOffset)
        writer.writeUInt32LE(NTLM.negotiateFlags)
        writer.writeBytes(hexBytes("0123456789abcdef"))
        writer.writeBytes(Array(repeating: 0, count: 8))
        writer.writeUInt16LE(UInt16(targetInfo.count))
        writer.writeUInt16LE(UInt16(targetInfo.count))
        writer.writeUInt32LE(targetInfoOffset)
        writer.writeBytes(targetName)
        writer.writeBytes(targetInfo)
        return writer.bytes
    }

    static func negotiateResponse(
        messageId: UInt64,
        dialect: UInt16 = SMBNegotiateConstants.dialect302,
        capabilities: UInt32 = 0,
        maxTransactSize: UInt32 = 1_048_576,
        maxReadSize: UInt32 = 1_048_576,
        maxWriteSize: UInt32 = 1_048_576
    ) throws -> [UInt8] {
        var response = try SMB2Header(command: SMBNegotiateConstants.commandNegotiate, messageId: messageId).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 65))
        writeUInt16LE(65, to: &response, at: 64)
        writeUInt16LE(SMBNegotiateConstants.signingEnabled, to: &response, at: 66)
        writeUInt16LE(dialect, to: &response, at: 68)
        if dialect == SMBNegotiateConstants.dialect311 {
            writeUInt16LE(2, to: &response, at: 70)
        }
        response.replaceSubrange(72..<88, with: Array(repeating: UInt8(0x42), count: 16))
        writeUInt32LE(capabilities, to: &response, at: 88)
        writeUInt32LE(maxTransactSize, to: &response, at: 92)
        writeUInt32LE(maxReadSize, to: &response, at: 96)
        writeUInt32LE(maxWriteSize, to: &response, at: 100)
        writeUInt16LE(UInt16(response.count), to: &response, at: 120)
        writeUInt16LE(0, to: &response, at: 122)
        if dialect == SMBNegotiateConstants.dialect311 {
            writeUInt32LE(136, to: &response, at: 124)
            response.append(contentsOf: Array(repeating: 0, count: 7))
            appendContext(type: SMBNegotiateConstants.preauthContext, data: [1, 0, 0, 0, 1, 0], to: &response)
            appendContext(type: SMBNegotiateConstants.signingContext, data: [1, 0, 1, 0], padTo8: false, to: &response)
        }
        return response
    }

    static func appendContext(type: UInt16, data: [UInt8], padTo8: Bool = true, to bytes: inout [UInt8]) {
        var writer = SMBByteWriter()
        writer.writeUInt16LE(type)
        writer.writeUInt16LE(UInt16(data.count))
        writer.writeUInt32LE(0)
        writer.writeBytes(data)
        if padTo8 {
            writer.padTo8()
        }
        bytes.append(contentsOf: writer.bytes)
    }

    // SESSION_SETUP success response body (MS-SMB2 §2.2.6): StructureSize=9, SessionFlags,
    // SecurityBufferOffset, SecurityBufferLength. The client decodes SessionFlags from the final response.
    static func sessionSetupSuccessResponse(
        messageId: UInt64,
        sessionFlags: UInt16 = 0,
        sessionId: UInt64 = 0
    ) throws -> [UInt8] {
        var response = try SMB2Header(
            command: SMB2Commands.sessionSetup,
            messageId: messageId,
            sessionId: sessionId
        ).encode()
        response.append(contentsOf: [9, 0, UInt8(sessionFlags & 0xff), UInt8(sessionFlags >> 8), 72, 0, 0, 0])
        return response
    }

    static func sessionSetupChallengeResponse(messageId: UInt64, sessionId: UInt64) throws -> [UInt8] {
        let targetInfo = hexBytes("070008000090d336b734c30100000000")
        let blob = SPNEGO.wrapNegTokenResp(makeNTLMChallengeMessage(targetInfo: targetInfo))
        var response = try SMB2Header(
            status: SMB2Status.moreProcessingRequired,
            command: SMB2Commands.sessionSetup,
            messageId: messageId,
            sessionId: sessionId
        ).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 8))
        writeUInt16LE(9, to: &response, at: 64)
        writeUInt16LE(72, to: &response, at: 68)
        writeUInt16LE(UInt16(blob.count), to: &response, at: 70)
        response.append(contentsOf: blob)
        return response
    }

    static func smb2TreeConnectResponse(
        treeId: UInt32,
        shareType: UInt8,
        shareFlags: UInt32,
        capabilities: UInt32,
        maximalAccess: UInt32,
        messageId: UInt64 = 3,
        sessionId: UInt64 = 0
    ) throws -> [UInt8] {
        var response = try SMB2Header(
            command: SMB2Commands.treeConnect, messageId: messageId, treeId: treeId, sessionId: sessionId
        ).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 16))
        writeUInt16LE(16, to: &response, at: 64)
        response[66] = shareType
        writeUInt32LE(shareFlags, to: &response, at: 68)
        writeUInt32LE(capabilities, to: &response, at: 72)
        writeUInt32LE(maximalAccess, to: &response, at: 76)
        return response
    }

    static func smb2QueryDirectoryResponse(entries: [[UInt8]], messageId: UInt64, treeId: UInt32) throws -> [UInt8] {
        let payload = entries.flatMap { $0 }
        var response = try SMB2Header(command: SMB2Commands.queryDirectory, messageId: messageId, treeId: treeId).encode()
        response.append(contentsOf: Array(repeating: UInt8(0), count: 8))
        writeUInt16LE(9, to: &response, at: 64)
        writeUInt16LE(72, to: &response, at: 66)
        writeUInt32LE(UInt32(payload.count), to: &response, at: 68)
        response.append(contentsOf: payload)
        return response
    }

    static func makeDirectoryEntry(
        name: String,
        isDirectory: Bool,
        fileSize: UInt64 = 0,
        nextOffset: UInt32,
        attributes: UInt32? = nil,
        fileId: UInt64 = 0,
        creationTime: UInt64 = 0,
        lastWriteTime: UInt64 = 0,
        rawName: [UInt8]? = nil
    ) -> [UInt8] {
        let nameBytes = rawName ?? NTLM.utf16le(name)
        var bytes = Array(repeating: UInt8(0), count: 104 + nameBytes.count)
        writeUInt32LE(nextOffset, to: &bytes, at: 0)
        writeUInt64LE(creationTime, to: &bytes, at: 8)
        writeUInt64LE(lastWriteTime, to: &bytes, at: 24)
        writeUInt64LE(fileSize, to: &bytes, at: 40)
        writeUInt32LE(attributes ?? (isDirectory ? 0x10 : 0x80), to: &bytes, at: 56)
        writeUInt32LE(UInt32(nameBytes.count), to: &bytes, at: 60)
        writeUInt64LE(fileId, to: &bytes, at: 96)
        bytes.replaceSubrange(104..<104 + nameBytes.count, with: nameBytes)
        if Int(nextOffset) > bytes.count {
            bytes.append(contentsOf: Array(repeating: 0, count: Int(nextOffset) - bytes.count))
        }
        return bytes
    }

    static func framed(_ messages: [[UInt8]]) throws -> [UInt8] {
        try messages.reduce(into: []) { result, message in
            result.append(contentsOf: try DirectTCPFraming.frame(message))
        }
    }

    static func unframed(_ bytes: [UInt8]) throws -> [[UInt8]] {
        var frames: [[UInt8]] = []
        var cursor = 0
        while cursor < bytes.count {
            guard cursor + 4 <= bytes.count else { throw SMBCodecError.truncated }
            let length = try DirectTCPFraming.length(from: Array(bytes[cursor..<(cursor + 4)]))
            let start = cursor + 4
            let end = start + length
            guard end <= bytes.count else { throw SMBCodecError.truncated }
            frames.append(Array(bytes[start..<end]))
            cursor = end
        }
        return frames
    }

    /// One frame that carries `messages`, each but the last padded to 8 bytes (MS-SMB2 3.3.4.1.3).
    static func compounded(_ messages: [[UInt8]]) -> [UInt8] {
        var frame: [UInt8] = []
        for (index, message) in messages.enumerated() {
            var part = message
            if index < messages.count - 1 {
                while part.count % 8 != 0 { part.append(0) }
                writeUInt32LE(UInt32(part.count), to: &part, at: SMB2Header.FieldOffset.nextCommand)
            }
            frame += part
        }
        return frame
    }

    /// The messages one frame carries, each with the padding that follows it.
    static func uncompounded(_ frame: [UInt8]) throws -> [[UInt8]] {
        var messages: [[UInt8]] = []
        var rest = frame[...]
        while true {
            let next = Int(try SMB2Header.decode(Array(rest)).nextCommand)
            guard next > 0 else { return messages + [Array(rest)] }
            guard next < rest.count else { throw SMBCodecError.truncated }
            messages.append(Array(rest.prefix(next)))
            rest = rest.dropFirst(next)
        }
    }

    static func commands(_ bytes: [UInt8]) throws -> [UInt16] {
        try unframed(bytes).flatMap(uncompounded).map { try SMB2Header.decode($0).command }
    }
}
