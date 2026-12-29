/// A validation or wire-format error detected before an SMB operation can complete.
///
/// Public APIs use `invalidValue` for invalid arguments and inconsistent local or
/// remote data, `localDestination` when the local destination of a download refuses it, and `truncated` when a received
/// protocol message ends unexpectedly.
public enum SMBCodecError: Error, Equatable, Sendable {
    // Carries no operation (issue 302 item 3): a value here would break every `catch SMBCodecError.truncated` and the
    // comparisons of the 77 throw sites, and wrapping it in `SMBError` higher up changes its `SMBFailureKind`. It is
    // thrown only for a malformed response, which the wire diagnostics name. Reconsider on a report of `truncated` from a
    // real server or at the error review before 1.0, by adding a new case such as `truncatedResponse(operation:)`.
    case truncated
    case invalidValue(String)
    case localDestination(SMBLocalDestinationProblem)
}

/// Why a download refused its local destination, so a caller can skip an existing file or start a resume over without
/// reading the message (issue 303).
public enum SMBLocalDestinationProblem: Equatable, Sendable {
    /// Something already exists at the destination and `overwrite` is false.
    case alreadyExists
    /// The destination of a file download is a directory.
    case isDirectory
    /// The local file of a resumed download is not the start of the remote file: its first bytes differ, or it is longer.
    case resumeMismatch
}

struct SMBByteWriter {
    private(set) var bytes: [UInt8]

    init(capacity: Int = 0) {
        bytes = []
        bytes.reserveCapacity(capacity)
    }

    mutating func writeUInt8(_ value: UInt8) {
        bytes.append(value)
    }

    mutating func writeUInt16LE(_ value: UInt16) {
        bytes.append(UInt8(value & 0xff))
        bytes.append(UInt8((value >> 8) & 0xff))
    }

    /// Range-checked UInt16 write for variable-length counts derived from input data.
    /// The plain `UInt16(Int)` initializer traps at runtime on overflow, turning an
    /// oversized path/blob/ACL into a process crash instead of a thrown codec error.
    mutating func writeUInt16LE(count: Int, of label: String) throws {
        guard let value = UInt16(exactly: count) else {
            throw SMBCodecError.invalidValue("\(label) length \(count) exceeds UInt16 range")
        }
        writeUInt16LE(value)
    }

    mutating func writeUInt32LE(_ value: UInt32) {
        bytes.append(UInt8(value & 0xff))
        bytes.append(UInt8((value >> 8) & 0xff))
        bytes.append(UInt8((value >> 16) & 0xff))
        bytes.append(UInt8((value >> 24) & 0xff))
    }

    mutating func writeUInt64LE(_ value: UInt64) {
        writeUInt32LE(UInt32(value & 0xffff_ffff))
        writeUInt32LE(UInt32((value >> 32) & 0xffff_ffff))
    }

    mutating func writeBytes(_ value: [UInt8]) {
        bytes.append(contentsOf: value)
    }

    mutating func padTo8() {
        while bytes.count % 8 != 0 {
            bytes.append(0)
        }
    }
}

extension [UInt8] {
    /// For a field whose value is known only after the bytes behind it are written: `SMBByteWriter` can only append.
    mutating func overwriteLE(_ value: some FixedWidthInteger & UnsignedInteger, at offset: Int) {
        for byteIndex in 0..<(value.bitWidth / 8) {
            self[offset + byteIndex] = UInt8(truncatingIfNeeded: value >> (byteIndex * 8))
        }
    }
}

// Decoders start by copying the body (`Array(bytes.dropFirst(SMB2Header.encodedSize))`) and some read fields by absolute
// position (`readUInt32LE(_:at:)`) instead. A start position (`SMBByteReader(bytes:offset:)` already compiles: `offset` has
// a default) would let them read in place. Decide it with the cursor-vs-position question for the LE reads, so that
// decoders read one way (issues 138, 146). The (Offset, Length) bounds checks of eight responses are written separately
// too; folding them and adding a lower bound narrows what is accepted, so check the real servers' offsets with smoke first.
struct SMBByteReader {
    let bytes: [UInt8]
    private(set) var offset: Int = 0

    mutating func readUInt8() throws -> UInt8 {
        guard offset < bytes.count else { throw SMBCodecError.truncated }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func readUInt16LE() throws -> UInt16 {
        let raw = try readBytes(count: 2)
        return UInt16(raw[0]) | (UInt16(raw[1]) << 8)
    }

    mutating func readUInt32LE() throws -> UInt32 {
        let raw = try readBytes(count: 4)
        return UInt32(raw[0])
            | (UInt32(raw[1]) << 8)
            | (UInt32(raw[2]) << 16)
            | (UInt32(raw[3]) << 24)
    }

    mutating func readUInt64LE() throws -> UInt64 {
        let low = UInt64(try readUInt32LE())
        let high = UInt64(try readUInt32LE())
        return low | (high << 32)
    }

    mutating func readBytes(count: Int) throws -> [UInt8] {
        guard count >= 0, offset + count <= bytes.count else { throw SMBCodecError.truncated }
        let value = Array(bytes[offset..<offset + count])
        offset += count
        return value
    }

    mutating func skip(count: Int) throws {
        _ = try readBytes(count: count)
    }
}
