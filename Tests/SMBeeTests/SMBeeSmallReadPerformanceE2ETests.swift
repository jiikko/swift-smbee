import Foundation
import XCTest
@testable import SMBee

// Issue 067: what a batch of small reads costs on a real Samba, the shape of a consumer that reads the head of
// every visible file to make thumbnails. One sample is one batch: N files read one after another (the consumer
// reads them through a gate of width 1), so the batch time is N times the per-file round trips. The study
// (bin/ci/network-performance-study-run with STUDY_WORKLOAD=small-read) adds RTT to see whether the CREATE and
// CLOSE round trips that a compound request (067 B) would remove are large enough to matter.
//
// Variants, the two consumer shapes of 067 (both CREATE, READ, CLOSE per file since issue 202; the JSONL records
// the commands per file, so a change in that count shows in the samples):
//   prefix  readPrefix(path:maxLength:)   thumbnails: the head of a file
//   range   read(path:range:)             video windows: a range of a file
//
// Env (on top of SMBEE_E2E_*): SMBEE_NETWORK_PERF_SMALL_READS=1 runs it; SMBEE_NETWORK_PERF_SMALL_READ_FILES is
// the comma-separated batch sizes (default 30); SMBEE_NETWORK_PERF_SMALL_READ_KIB is the bytes read from each file
// (default 64); SMBEE_NETWORK_PERF_WARMUP / _SAMPLES / _JSONL / _METADATA_JSON as for the transfer benchmark,
// with samples counted in batches.
final class SMBeeSmallReadPerformanceE2ETests: SMBeeTestCase {
    // A 60-file batch at 20 ms of added RTT takes seconds; warm-ups and samples of three variants run past 120 s.
    override static var hangWatchdogLimit: Duration { serverBackedHangWatchdogLimit }

    func testBatchOfSmallReadsLatencyAndRoundTrips() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["SMBEE_NETWORK_PERF_SMALL_READS"] == "1" else {
            throw XCTSkip("Set SMBEE_NETWORK_PERF_SMALL_READS=1 to run the Samba small-read benchmark")
        }
        let configuration = try NetworkPerformanceConfiguration(environment: environment)
        let smallReads = try SmallReadConfiguration(environment: environment)
        let host = environment["SMBEE_E2E_HOST"] ?? "127.0.0.1"
        let port = try XCTUnwrap(UInt16(environment["SMBEE_E2E_PORT"] ?? "445"))
        let share = environment["SMBEE_E2E_SHARE"] ?? "public"
        let credential = SMBCredential(
            username: environment["SMBEE_E2E_USERNAME"] ?? "smbee",
            password: environment["SMBEE_E2E_PASSWORD"] ?? "smbee"
        )
        let recorder = try SmallReadRecorder(configuration: configuration)

        // The override is a process-wide static; this benchmark must run alone in its process.
        let counter = TransportCounter()
        SMBTransportTestOverride.factory = { CountingTransport(inner: POSIXSocketTransport(), counter: counter) }
        defer { SMBTransportTestOverride.factory = nil }

        let session = try await SMBee.connect(host: host, port: port, credential: credential, share: share)
        let suffix = UUID().uuidString
        // Each file is twice the prefix, so every read stops before the end of the file as a thumbnail read does.
        let fileBytes = smallReads.prefixBytes * 2
        let payload = NetworkPerformancePayload.bytes(count: fileBytes)
        let expectedPrefix = Array(payload.prefix(smallReads.prefixBytes))
        let paths = (0..<smallReads.fileCounts.max()!).map { "network-perf-small-\($0)-\(suffix).bin" }
        var created: [String] = []
        do {
            for path in paths {
                try await session.upload(path: path, data: payload)
                created.append(path)
            }
            for fileCount in smallReads.fileCounts {
                let batch = Array(paths.prefix(fileCount))
                for variant in SmallReadVariant.allCases {
                    for _ in 0..<configuration.warmupIterations {
                        _ = try await variant.readBatch(batch, session: session, prefixBytes: smallReads.prefixBytes)
                    }
                    var milliseconds: [Double] = []
                    for iteration in 1...configuration.measuredIterations {
                        let start = NetworkPerformanceSnapshot.take(counter: counter)
                        let received = try await variant.readBatch(batch, session: session, prefixBytes: smallReads.prefixBytes)
                        let end = NetworkPerformanceSnapshot.take(counter: counter)
                        // Compared outside the measured interval.
                        let contentMatches = received.allSatisfy { $0 == expectedPrefix }
                        XCTAssertTrue(contentMatches, "\(variant.rawValue): a read returned other bytes than the file's head")
                        let sample = end.sample(since: start)
                        milliseconds.append(sample.wallMilliseconds)
                        try recorder.record(
                            variant: variant, fileCount: fileCount, prefixBytes: smallReads.prefixBytes,
                            iteration: iteration, sample: sample, contentMatches: contentMatches
                        )
                    }
                    recorder.summary(variant: variant, fileCount: fileCount, milliseconds: milliseconds)
                }
            }
            for path in created { try await session.delete(path: path) }
            await session.close()
        } catch {
            for path in created { try? await session.delete(path: path) }
            await session.close()
            throw error
        }
    }
}

enum SmallReadVariant: String, CaseIterable {
    case prefix
    case range

    func readBatch(_ paths: [String], session: SMBClientSession, prefixBytes: Int) async throws -> [[UInt8]] {
        var received: [[UInt8]] = []
        received.reserveCapacity(paths.count)
        let range = SMBReadRange(offset: 0, length: UInt64(prefixBytes))
        for path in paths {
            switch self {
            case .prefix:
                received.append(try await session.readPrefix(path: path, maxLength: UInt64(prefixBytes)))
            case .range:
                received.append(try await session.read(path: path, range: range))
            }
        }
        return received
    }
}

struct SmallReadConfiguration {
    var fileCounts: [Int]
    var prefixBytes: Int

    init(environment: [String: String]) throws {
        fileCounts = try (environment["SMBEE_NETWORK_PERF_SMALL_READ_FILES"] ?? "30")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .map { value in
                guard let count = Int(value), count > 0, count <= 1_000 else {
                    throw NetworkPerformanceError.invalidEnvironment("SMBEE_NETWORK_PERF_SMALL_READ_FILES: \(value)")
                }
                return count
            }
        guard !fileCounts.isEmpty else {
            throw NetworkPerformanceError.invalidEnvironment("SMBEE_NETWORK_PERF_SMALL_READ_FILES is empty")
        }
        let rawKiB = environment["SMBEE_NETWORK_PERF_SMALL_READ_KIB"] ?? "64"
        guard let kib = Int(rawKiB), kib > 0, kib <= 1_024 else {
            throw NetworkPerformanceError.invalidEnvironment("SMBEE_NETWORK_PERF_SMALL_READ_KIB: \(rawKiB)")
        }
        prefixBytes = kib * 1_024
    }
}

/// Writes one JSONL line per batch in the shape bin/ci/summarize-network-performance-study reads. `operation` names
/// the variant and the batch size (`prefix-x30`) because the summary groups by operation and size; `size_bytes` is
/// the bytes the batch reads.
final class SmallReadRecorder {
    private let configuration: NetworkPerformanceConfiguration
    private let output: NetworkPerformanceRecorder

    init(configuration: NetworkPerformanceConfiguration) throws {
        self.configuration = configuration
        output = try NetworkPerformanceRecorder(configuration: configuration)
    }

    static func operation(_ variant: SmallReadVariant, fileCount: Int) -> String {
        "\(variant.rawValue)-x\(fileCount)"
    }

    func record(
        variant: SmallReadVariant, fileCount: Int, prefixBytes: Int, iteration: Int,
        sample: NetworkPerformanceSample, contentMatches: Bool
    ) throws {
        let operation = Self.operation(variant, fileCount: fileCount)
        let commandsAvailable = !sample.transport.sawEncryptedFrame && !sample.transport.sawUnparsedSend
        let perFile: (Int) -> Any = { count in commandsAvailable ? Double(count) / Double(fileCount) : NSNull() }
        print(
            "PERF_SMALL_READ_SAMPLE operation=\(operation) iteration=\(iteration) " +
                "batch_ms=\(format(sample.wallMilliseconds)) per_file_ms=\(format(sample.wallMilliseconds / Double(fileCount)))"
        )
        guard output.writesJSONL else { return }
        let sizeBytes = prefixBytes * fileCount
        var line = configuration.metadata
        line["workload"] = "small-read"
        line["operation"] = operation
        line["variant"] = variant.rawValue
        line["file_count"] = fileCount
        line["prefix_bytes"] = prefixBytes
        line["size_bytes"] = sizeBytes
        line["iteration"] = iteration
        line["warmup_iterations"] = configuration.warmupIterations
        line["measured_iterations"] = configuration.measuredIterations
        line["wall_ms"] = sample.wallMilliseconds
        line["per_file_ms"] = sample.wallMilliseconds / Double(fileCount)
        line["throughput_mib_s"] = Double(sizeBytes) / 1_048_576 / (sample.wallMilliseconds / 1_000)
        line["client_user_cpu_ms"] = sample.userCPUMilliseconds
        line["client_system_cpu_ms"] = sample.systemCPUMilliseconds
        line["client_max_rss_kib"] = sample.maxRSSKiB
        line["sent_bytes"] = sample.transport.sentBytes
        line["received_bytes"] = sample.transport.receivedBytes
        line["send_calls"] = sample.transport.sendCalls
        line["receive_calls"] = sample.transport.receiveCalls
        line["create_commands_per_file"] = perFile(sample.transport.createCommands)
        line["query_info_commands_per_file"] = perFile(sample.transport.queryInfoCommands)
        line["read_commands_per_file"] = perFile(sample.transport.readCommands)
        line["close_commands_per_file"] = perFile(sample.transport.closeCommands)
        line["size_matches"] = contentMatches
        line["sha256_matches"] = NSNull()
        try output.writeLine(line)
    }

    func summary(variant: SmallReadVariant, fileCount: Int, milliseconds: [Double]) {
        let sorted = milliseconds.sorted()
        let median = sorted[(sorted.count - 1) / 2]
        print(
            "PERF_SMALL_READ operation=\(Self.operation(variant, fileCount: fileCount)) batches=\(milliseconds.count) " +
                "batch_median_ms=\(format(median)) per_file_median_ms=\(format(median / Double(fileCount)))"
        )
    }

    private func format(_ value: Double) -> String {
        String(format: "%.3f", value)
    }
}
