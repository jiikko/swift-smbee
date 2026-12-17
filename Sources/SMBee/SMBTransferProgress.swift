/// One progress snapshot of a transfer. Every count is of this transfer: a ranged read counts the bytes of its range, and a
/// resumed upload or download counts the bytes after the part already at the destination, from 0.
public struct SMBTransferProgress: Sendable {
    /// Bytes this transfer has moved so far.
    public let bytesTransferred: UInt64
    /// Bytes this transfer will move. Every snapshot SMBee delivers sets it; nil is for a snapshot built elsewhere.
    public let totalBytes: UInt64?
    /// `bytesTransferred` divided by the time since the transfer started sending (an average, not a recent rate).
    public let bytesPerSecond: Double

    public init(bytesTransferred: UInt64, totalBytes: UInt64?, bytesPerSecond: Double) {
        self.bytesTransferred = bytesTransferred
        self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond
    }
}
