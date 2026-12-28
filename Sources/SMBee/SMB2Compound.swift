/// Compounded requests (MS-SMB2 §3.2.4.1.4): one frame carries several, and the server runs them in order.
enum SMB2Compound {
    /// The FileId of a related request whose file an earlier request of the same frame opens.
    static let openedFileId = [UInt8](repeating: 0xFF, count: 16)

    /// The longest READ that goes out with the CREATE of its file. Windows clients do not send a longer one so (note <116>), and
    /// with one of this length the two responses fit in one frame of any server that takes 64 KiB (§3.3.4.1.3).
    static let maximumReadLength: UInt64 = 65_536

    /// Makes one chain of encoded requests, in which each request uses the session, the tree and the file of the one before it.
    /// To be called before the requests are signed: the padding belongs to the signed bytes (§3.1.4.1).
    static func related(_ requests: [[UInt8]]) throws -> [[UInt8]] {
        guard requests.allSatisfy({ $0.count >= SMB2Header.encodedSize }) else { throw SMBCodecError.truncated }
        return requests.enumerated().map { index, request in
            var packet = request
            if index > 0 { packet[SMB2Header.FieldOffset.flags] |= UInt8(SMB2Flags.relatedOperations & 0xff) }
            guard index < requests.count - 1 else { return packet }
            packet.append(contentsOf: repeatElement(0, count: (8 - packet.count % 8) % 8))
            let next = UInt32(packet.count)
            for byteIndex in 0..<MemoryLayout<UInt32>.size {
                packet[SMB2Header.FieldOffset.nextCommand + byteIndex] = UInt8(truncatingIfNeeded: next >> (byteIndex * 8))
            }
            return packet
        }
    }
}
