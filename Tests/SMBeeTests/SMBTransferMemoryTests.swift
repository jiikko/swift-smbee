import Foundation
import XCTest
@testable import SMBee

final class SMBTransferMemoryTests: SMBeeTestCase {
    private static let chunkSize = 1_048_576
    fileprivate static let chunkCount = 64
    private static let payloadSize = chunkCount * chunkSize

    func testATransferDoesNotHoldItsPayload() async throws {
        if sanitizerIsLoaded() { throw XCTSkip("a sanitizer replaces the malloc that this test reads") }
        // A READ peaks at 4 to 11 MiB and a WRITE at 2 to 6 MiB, and up to 0.4 MiB is left. A driver that keeps the chunks until
        // the end peaks at 64 MiB or more (issue 0331).
        let limit = Self.payloadSize / 2
        for transfer in [SMBMeasuredTransfer.read, .writeOfChunks] {
            let growth = try await Self.growth(of: transfer, callerKeeps: .nothing)
            XCTAssertLessThan(growth.peak, limit, "\(transfer)")
            XCTAssertLessThan(growth.afterwards, limit / 8, "\(transfer): a part of the payload stays after the transfer")
            for payload in [SMBKeptPayload.chunks, .oneBuffer] {
                let control = try await Self.growth(of: transfer, callerKeeps: payload).peak
                XCTAssertGreaterThan(control, limit, "\(transfer): the measurement does not see a payload that is kept as \(payload)")
            }
        }
        let growth = try await Self.growth(of: .writeOfAnArray, callerKeeps: .nothing)
        XCTAssertLessThan(growth.afterwards, limit / 8, "the array that was written stays after the transfer")
        let control = try await Self.growth(of: .writeOfAnArray, callerKeeps: .nothing, sessionKeeps: Self.payloadSize).afterwards
        XCTAssertGreaterThan(control, limit, "the measurement does not see what the session keeps")
    }

    /// What malloc lends out beyond the start of a transfer: the most when the caller gets or supplies a chunk, and what is
    /// left when it is over. The second is read while the session is there, because what a session keeps goes with it.
    private static func growth(
        of transfer: SMBMeasuredTransfer,
        callerKeeps payload: SMBKeptPayload,
        sessionKeeps byteCount: Int = 0
    ) async throws -> (peak: Int, afterwards: Int) {
        try await smbIssue102AwaitWithTimeout("the \(transfer) ends", timeout: .seconds(30)) {
            let transport = SMBWritePipelineScriptTransport(retainsWriteData: false)
            defer { transport.failConnection() }
            let caller = SMBMeasuringCaller(keeps: payload)
            let session = SMBSession(
                host: "server", port: 445, credential: .anonymous,
                transport: SMBResponseSigningTransport(transport), signingKey: testSessionSigningKey, initialCredits: 512,
                warningHandler: warningHandler(holding: byteCount)
            )
            let client = SMBClientSession(session: session, treeId: 1)
            async let answers: Void = answerEveryRequest(of: transfer, on: transport)
            switch transfer {
            case .read:
                try await client.withReadStream(path: "file.bin", knownSize: UInt64(payloadSize)) { caller.handle($0) }
                XCTAssertEqual(caller.handledCount, chunkCount)
            case .writeOfChunks:
                try await client.upload(path: "file.bin", totalBytes: UInt64(payloadSize)) { _ in
                    guard caller.handledCount < chunkCount else { return [] }
                    let chunk = [UInt8](repeating: 0, count: chunkSize)
                    caller.handle(chunk)
                    return chunk
                }
                XCTAssertEqual(caller.handledCount, chunkCount)
            case .writeOfAnArray:
                // Not a local constant: this side would keep the array too, and one that the session keeps would not show.
                try await client.upload(path: "file.bin", data: [UInt8](repeating: 0, count: payloadSize))
            }
            try await answers
            return (caller.peakGrowth, withExtendedLifetime(client) { caller.growth })
        }
    }

    /// Memory that only a session has: it holds its warning handler for as long as it is there.
    private static func warningHandler(holding byteCount: Int) -> SMBWarningHandler {
        let bytes = [UInt8](repeating: 0, count: byteCount)
        return { _ in withExtendedLifetime(bytes) {} }
    }

    private static func answerEveryRequest(
        of transfer: SMBMeasuredTransfer,
        on transport: SMBWritePipelineScriptTransport
    ) async throws {
        try await transport.waitForCommand(SMB2Commands.create)
        try transport.completeCreate()
        for index in 0..<chunkCount {
            switch transfer {
            case .read:
                try await transport.waitForReadCount(index + 1)
                let request = transport.readRequests[index]
                let payload = [UInt8](repeating: 0, count: Int(request.length))
                try transport.respond(to: request, payload: payload, credits: 16)
            case .writeOfChunks, .writeOfAnArray:
                let request = try await transport.waitForWrite(atOffset: UInt64(index * chunkSize))
                try transport.respond(to: request, credits: 16)
            }
        }
    }
}

private enum SMBMeasuredTransfer { case read, writeOfChunks, writeOfAnArray }

/// What the caller keeps, for a peak that the measurement has to see. The two forms need different parts of it: malloc takes
/// the chunks from an arena and maps the buffer, and the buffer is gone when the last chunk comes.
private enum SMBKeptPayload { case nothing, chunks, oneBuffer }

/// Looks at malloc each time the caller of a transfer gets a chunk or supplies one, so a driver that takes the whole payload
/// first and then lets go of it as it delivers shows too.
private final class SMBMeasuringCaller: @unchecked Sendable {
    private let lock = NSLock()
    private let bytesInUseBefore = mallocBytesInUse()
    private let keeps: SMBKeptPayload
    private var chunks: [[UInt8]] = []
    private var buffer: [UInt8] = []
    private var count = 0
    private var peak = 0

    init(keeps payload: SMBKeptPayload) {
        keeps = payload
    }

    var handledCount: Int { lock.withLock { count } }
    var peakGrowth: Int { lock.withLock { peak } }
    var growth: Int { mallocBytesInUse() - bytesInUseBefore }

    func handle(_ chunk: [UInt8]) {
        let growth = growth
        lock.withLock {
            count += 1
            peak = max(peak, growth)
            switch keeps {
            case .nothing: break
            case .chunks: chunks.append(chunk)
            case .oneBuffer:
                buffer += chunk
                if count == SMBTransferMemoryTests.chunkCount - 1 { buffer = [] }
            }
        }
    }
}
