import Foundation
import XCTest
@testable import SMBee

/// Persistent-session load used to observe first-fault diagnostics around concurrent reads and
/// share enumeration. Connection loss is deliberately observational; other failures are real
/// test failures because they usually indicate a broken harness or an unrelated regression.
final class SMBeeWireStressE2ETests: SMBeeTestCase, SMBeeTestHelpers {
    override static var hangWatchdogLimit: Duration { serverBackedHangWatchdogLimit }

    func testCreditWaitCaptureParsesAndJoinsSyntheticWireTimeline() throws {
        let capture = CreditWaitCapture()
        capture.append("not a wire event")
        capture.append("[wire] queued session=write-session request=4 command=9 label=WRITE ts_ns=500000")
        let startIndex = capture.endIndex
        capture.append("[wire] credit_wait session=read-session request=9 command=8 charge=1 available=0 waiters=1 ts_ns=1000000")
        capture.append("[wire] credit_wait session=write-session request=4 command=9 charge=16 available=0 waiters=2 ts_ns=1100000")
        capture.append("[wire] credit_wait session=other-session charge=1 available=0 waiters=3 ts_ns=1200000")
        capture.append("[wire] queued session=read-session request=9 command=8 label=READ ts_ns=2000000")
        capture.append("[wire] commit session=write-session request=4 message_id=41 charge=16 command=9 label=WRITE")
        capture.append("[wire] commit session=read-session request=9 message_id=41 charge=1 command=8 label=READ")
        capture.append("[wire] sender_frame session=write-session frames=3 message_id=41 ts_ns=2500000")
        capture.append("[wire] sender_frame session=read-session frames=1 message_id=41 ts_ns=5000000")
        capture.append("[wire] recv session=read-session message_id=41 command=8 status=0x00000103 STATUS_PENDING ts_ns=7000000")
        capture.append("[wire] recv session=read-session message_id=41 command=8 status=0x00000000 ts_ns=11000000")

        XCTAssertEqual(capture.endIndex, 11, "every [wire] line should be retained")
        XCTAssertEqual(capture.counts.total, 3)
        XCTAssertEqual(capture.counts.read, 1)
        XCTAssertEqual(capture.counts.write, 1)
        XCTAssertEqual(capture.counts.other, 1)

        let timing = try XCTUnwrap(capture.readTiming(from: startIndex, to: capture.endIndex).timing)
        XCTAssertEqual(timing.readRequestToSentMilliseconds, 4.0, "from its wait for credits")
        XCTAssertEqual(timing.readSentToRecvMilliseconds, 6.0)
        XCTAssertEqual(timing.readRequestToRecvMilliseconds, 10.0)

        let withoutWaitStart = capture.endIndex
        capture.appendRead(request: 10, message: 42, queuedAt: 12_000_000, sentAt: [13_000_000], receivedAt: 15_000_000)
        let withoutWait = try XCTUnwrap(capture.readTiming(from: withoutWaitStart, to: capture.endIndex).timing)
        XCTAssertEqual(withoutWait.readRequestToSentMilliseconds, 1.0, "from the queue when it did not wait")

        let invalid: [(label: String, append: () -> Void)] = [
            ("no time on the queued line", {
                capture.appendRead(request: 11, message: 43, queuedAt: nil, sentAt: [17_000_000], receivedAt: 18_000_000)
            }),
            ("no MessageId", {
                capture.appendRead(request: 12, message: nil, queuedAt: 19_000_000, sentAt: [], receivedAt: nil)
            }),
            ("sent twice", {
                capture.appendRead(request: 13, message: 44, queuedAt: 20_000_000, sentAt: [21_000_000, 22_000_000], receivedAt: 23_000_000)
            }),
            ("received before it was sent", {
                capture.appendRead(request: 14, message: 45, queuedAt: 24_000_000, sentAt: [26_000_000], receivedAt: 25_000_000)
            }),
            ("sent at the time it was queued", {
                capture.appendRead(request: 15, message: 46, queuedAt: 27_000_000, sentAt: [27_000_000], receivedAt: 28_000_000)
            }),
            ("a wait for credits that names no request", {
                capture.append("[wire] credit_wait session=read-session command=8 charge=1 available=0 waiters=1 ts_ns=29000000")
                capture.appendRead(request: 16, message: 47, queuedAt: 30_000_000, sentAt: [31_000_000], receivedAt: 32_000_000)
            })
        ]
        for (label, append) in invalid {
            let start = capture.endIndex
            append()
            XCTAssertTrue(capture.readTiming(from: start, to: capture.endIndex).isInvalid, label)
        }

        XCTAssertEqual(nearestRankPercentile([9, 3, 6, 12], 0.50), 6)
        XCTAssertEqual(nearestRankPercentile([9, 3, 6, 12], 0.95), 12)
        XCTAssertEqual(nearestRankPercentile([], 0.95), 0)
    }

    func testCreditWaitCaptureReadsTheTimelineARealSessionLogs() async throws {
        let capture = CreditWaitCapture()
        SMBPerfLog.enabledOverride = true
        SMBPerfLog.testSink = { capture.append($0) }
        defer {
            SMBPerfLog.testSink = nil
            SMBPerfLog.enabledOverride = nil
        }
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey,
            initialCredits: 1
        )

        let echo = Task { try await session.echo() }
        defer { echo.cancel() }
        try await awaitWithTimeout("the ECHO takes the only credit") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let read = Task {
            try await session.readChunk(treeId: 0x3344, fileId: [UInt8](repeating: 7, count: 16), offset: 0, length: 5)
        }
        defer { read.cancel() }
        try await awaitWithTimeout("the READ waits for a credit") {
            await session.waitForCreditWaiterCountForTesting(atLeast: 1)
        }
        transport.enqueueInbound(try framed([
            try smb2EchoResponse(messageId: 0)
        ]))
        try await awaitWithTimeout("the READ is sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 2)
        }
        transport.enqueueInbound(try framed([
            try smb2ReadResponse(Array("hello".utf8), messageId: 1, treeId: 0x3344)
        ]))
        _ = try await awaitWithTimeout("the READ is answered") { try await read.value }
        try await echo.value

        XCTAssertEqual(capture.counts.read, 1)
        XCTAssertEqual(capture.counts.total, 1)
        XCTAssertNotNil(capture.readTiming(from: 0, to: capture.endIndex).timing)

        await session.grantCreditsForTesting(1)
        let nextStart = capture.endIndex
        let nextRead = Task {
            try await session.readChunk(treeId: 0x3344, fileId: [UInt8](repeating: 7, count: 16), offset: 5, length: 5)
        }
        defer { nextRead.cancel() }
        try await awaitWithTimeout("the next READ is sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 3)
        }
        transport.enqueueInbound(try framed([
            try smb2ReadResponse(Array("world".utf8), messageId: 2, treeId: 0x3344)
        ]))
        _ = try await awaitWithTimeout("the next READ is answered") { try await nextRead.value }

        XCTAssertEqual(capture.counts.total, 1, "the next READ does not wait")
        XCTAssertNotNil(capture.readTiming(from: nextStart, to: capture.endIndex).timing)

        await session.grantCreditsForTesting(1)
        let prefixStart = capture.endIndex
        let prefix = Task { try await session.openReadingStart(treeId: 0x3344, path: "head.bin", length: 5) }
        defer { prefix.cancel() }
        try await awaitWithTimeout("the CREATE and its READ are sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 5)
        }
        transport.enqueueInbound(try framed([
            try smb2CreateResponse(fileId: [UInt8](repeating: 7, count: 16), messageId: 3, treeId: 0x3344),
            try smb2ReadResponse(Array("start".utf8), messageId: 4, treeId: 0x3344)
        ]))
        let start = try await awaitWithTimeout("the CREATE and its READ are answered") { try await prefix.value.start?.get() }

        XCTAssertEqual(start?.data, Array("start".utf8))
        XCTAssertNotNil(capture.readTiming(from: prefixStart, to: capture.endIndex).timing, "a READ in the frame of its CREATE")
    }

    func testPersistentSessionReadPrefixAndListStress() async throws {
        let environment = ProcessInfo.processInfo.environment
        let target = try requireE2E()
        guard environment["SMBEE_E2E_STRESS"] == "1" else {
            throw XCTSkip("Set SMBEE_E2E_STRESS=1 to run wire stress E2E tests")
        }
        let host = target.host
        let port = target.port
        let share = target.share
        let credential = SMBCredential(
            username: target.username,
            password: target.password
        )
        let concurrency = max(1, Int(environment["SMBEE_STRESS_CONCURRENCY"] ?? "4") ?? 4)
        let repetitions = max(1, Int(environment["SMBEE_STRESS_REPETITIONS"] ?? "10") ?? 10)
        let prefixLength = max(1, UInt64(environment["SMBEE_STRESS_PREFIX_LENGTH"] ?? "65536") ?? 65536)
        let session = try await SMBee.connect(host: host, port: port, credential: credential, share: share)
        let path = "smbee-wire-stress-\(UUID().uuidString).bin"
        let payload = (0..<Int(max(prefixLength, 65536))).map { UInt8($0 % 251) }
        let counters = StressCounters()

        do {
            try await session.upload(path: path, data: payload)
            for wave in 0..<repetitions {
                if await counters.connectionLossDetected {
                    await counters.abortWaves(count: repetitions - wave)
                    break
                }
                await withTaskGroup(of: Void.self) { group in
                    for _ in 0..<concurrency {
                        group.addTask {
                            await counters.operationStarted()
                            do {
                                _ = try await session.readPrefix(path: path, maxLength: prefixLength)
                            } catch {
                                await counters.record(error: error)
                            }
                        }
                    }
                    group.addTask {
                        await counters.operationStarted()
                        do {
                            _ = try await session.list()
                        } catch {
                            await counters.record(error: error)
                        }
                    }
                }
            }
        } catch {
            try? await session.delete(path: path)
            await session.close()
            throw error
        }

        let summary = await counters.summary
        print("[wire-stress] operations-before-fault=\(summary.operationsBeforeFault) connection-loss=\(summary.connectionLossOccurred) connection-losses=\(summary.connectionLosses) waves-aborted-after-fault=\(summary.wavesAbortedAfterFault)")
        XCTAssertTrue(summary.unexpected.isEmpty, summary.unexpected.joined(separator: "; "))
        if environment["SMBEE_STRESS_FAIL_ON_CONNECTION_LOSS"] == "1" {
            if summary.connectionLosses > 0 {
                XCTFail("wire stress detected \(summary.connectionLosses) connection-loss operation(s)")
            }
        }
        try? await session.delete(path: path)
        await session.close()
    }

    func testCreditFIFOHeadOfLineBlockingMeasurement() async throws {
        let environment = ProcessInfo.processInfo.environment
        let target = try requireE2E()
        guard environment["SMBEE_E2E_STRESS"] == "1" else {
            throw XCTSkip("Set SMBEE_E2E_STRESS=1 to run wire stress E2E tests")
        }

        let host = target.host
        let port = target.port
        let share = target.share
        let credential = SMBCredential(
            username: target.username,
            password: target.password
        )
        let iterations = max(1, Int(environment["SMBEE_CREDIT_FIFO_ITERATIONS"] ?? "20") ?? 20)
        let writeSizeMiB = max(1, Int(environment["SMBEE_CREDIT_FIFO_WRITE_MIB"] ?? "32") ?? 32)
        let writeSizeProduct = writeSizeMiB.multipliedReportingOverflow(by: 1_048_576)
        let writeSize = try XCTUnwrap(
            writeSizeProduct.overflow ? nil : writeSizeProduct.partialValue,
            "SMBEE_CREDIT_FIFO_WRITE_MIB is too large"
        )
        let prefixLength = UInt64(64 * 1_024)
        let suffix = UUID().uuidString
        let readPath = "smbee-credit-fifo-read-\(suffix).bin"
        let writePath = "smbee-credit-fifo-write-\(suffix).bin"
        let readPayload = (0..<Int(prefixLength)).map { UInt8(truncatingIfNeeded: $0) }
        let writePayload = (0..<writeSize).map { UInt8(truncatingIfNeeded: $0) }
        let session = try await SMBee.connect(
            host: host,
            port: port,
            credential: credential,
            share: share
        )
        let perfCapture = CreditWaitCapture()
        let previousPerfSink = SMBPerfLog.testSink
        SMBPerfLog.testSink = { perfCapture.append($0) }
        defer { SMBPerfLog.testSink = previousPerfSink }

        var baselineMilliseconds: [Double] = []
        var competingMilliseconds: [Double] = []
        var baselineCreditWaits = CreditWaitCounts()
        var competingCreditWaits = CreditWaitCounts()
        var competingOverlaps = WriteOverlapCounts()
        var baselineReadTimings = ReadTimingSummary()
        var competingReadTimings = ReadTimingSummary()

        do {
            try await session.upload(path: readPath, data: readPayload)
            _ = try await session.readPrefix(path: readPath, maxLength: prefixLength)
            // No line arrives without SMBEE_PERF=1, or in a release build: there the log goes only to stderr.
            let capturesCreditWaits = perfCapture.endIndex > 0

            for iteration in 0..<iterations {
                if iteration.isMultiple(of: 2) {
                    let baseline = try await measurePrefixRead(
                        session: session,
                        path: readPath,
                        maxLength: prefixLength,
                        perfCapture: capturesCreditWaits ? perfCapture : nil
                    )
                    baselineMilliseconds.append(baseline.milliseconds)
                    baselineCreditWaits += baseline.creditWaits
                    baselineReadTimings.record(baseline.readTiming)
                    printCreditFIFOSample(
                        condition: "baseline",
                        iteration: iteration,
                        observation: baseline,
                        capturesCreditWaits: capturesCreditWaits
                    )

                    let competing = try await measurePrefixReadDuringWrite(
                        session: session,
                        readPath: readPath,
                        writePath: writePath,
                        maxLength: prefixLength,
                        writePayload: writePayload,
                        perfCapture: capturesCreditWaits ? perfCapture : nil
                    )
                    competingMilliseconds.append(competing.milliseconds)
                    competingCreditWaits += competing.creditWaits
                    competingOverlaps.record(competing.writeOverlap)
                    competingReadTimings.record(competing.readTiming)
                    printCreditFIFOSample(
                        condition: "competing",
                        iteration: iteration,
                        observation: competing,
                        capturesCreditWaits: capturesCreditWaits
                    )
                } else {
                    let competing = try await measurePrefixReadDuringWrite(
                        session: session,
                        readPath: readPath,
                        writePath: writePath,
                        maxLength: prefixLength,
                        writePayload: writePayload,
                        perfCapture: capturesCreditWaits ? perfCapture : nil
                    )
                    competingMilliseconds.append(competing.milliseconds)
                    competingCreditWaits += competing.creditWaits
                    competingOverlaps.record(competing.writeOverlap)
                    competingReadTimings.record(competing.readTiming)
                    printCreditFIFOSample(
                        condition: "competing",
                        iteration: iteration,
                        observation: competing,
                        capturesCreditWaits: capturesCreditWaits
                    )

                    let baseline = try await measurePrefixRead(
                        session: session,
                        path: readPath,
                        maxLength: prefixLength,
                        perfCapture: capturesCreditWaits ? perfCapture : nil
                    )
                    baselineMilliseconds.append(baseline.milliseconds)
                    baselineCreditWaits += baseline.creditWaits
                    baselineReadTimings.record(baseline.readTiming)
                    printCreditFIFOSample(
                        condition: "baseline",
                        iteration: iteration,
                        observation: baseline,
                        capturesCreditWaits: capturesCreditWaits
                    )
                }
            }

            printCreditFIFOSummary(
                condition: "baseline",
                milliseconds: baselineMilliseconds,
                prefixLength: prefixLength,
                writeSize: writeSize
            )
            printCreditFIFOSummary(
                condition: "competing",
                milliseconds: competingMilliseconds,
                prefixLength: prefixLength,
                writeSize: writeSize,
                overlaps: competingOverlaps
            )
            printCreditFIFORatios(
                baseline: baselineMilliseconds,
                competing: competingMilliseconds
            )
            printCreditWaitCounts(
                condition: "baseline",
                counts: baselineCreditWaits,
                captured: capturesCreditWaits
            )
            printCreditWaitCounts(
                condition: "competing",
                counts: competingCreditWaits,
                captured: capturesCreditWaits
            )
            printReadTimingSummary(
                condition: "baseline",
                capturesWireEvents: capturesCreditWaits,
                summary: baselineReadTimings
            )
            printReadTimingSummary(
                condition: "competing",
                capturesWireEvents: capturesCreditWaits,
                summary: competingReadTimings
            )

            try await session.delete(path: readPath)
            try await session.delete(path: writePath)
            await session.close()
        } catch {
            try? await session.delete(path: readPath)
            try? await session.delete(path: writePath)
            await session.close()
            throw error
        }
    }

    private func measurePrefixRead(
        session: SMBClientSession,
        path: String,
        maxLength: UInt64,
        perfCapture: CreditWaitCapture?
    ) async throws -> CreditFIFOObservation {
        let creditWaitsBefore = perfCapture?.counts ?? CreditWaitCounts()
        let captureStartIndex = perfCapture?.endIndex
        let start = ContinuousClock.now
        let data = try await session.readPrefix(path: path, maxLength: maxLength)
        let captureEndIndex = perfCapture?.endIndex
        let elapsed = milliseconds(start.duration(to: .now))
        let readTiming = capturedReadTiming(
            capture: perfCapture,
            startIndex: captureStartIndex,
            endIndex: captureEndIndex
        )
        XCTAssertEqual(data.count, Int(maxLength))
        let creditWaitsAfter = perfCapture?.counts ?? CreditWaitCounts()
        return CreditFIFOObservation(
            milliseconds: elapsed,
            creditWaits: creditWaitsAfter - creditWaitsBefore,
            writeOverlap: .none,
            readTiming: readTiming
        )
    }

    private func measurePrefixReadDuringWrite(
        session: SMBClientSession,
        readPath: String,
        writePath: String,
        maxLength: UInt64,
        writePayload: [UInt8],
        perfCapture: CreditWaitCapture?
    ) async throws -> CreditFIFOObservation {
        let creditWaitsBefore = perfCapture?.counts ?? CreditWaitCounts()
        let writeStarted = WriteProgressSignal()
        let writeTask = Task {
            do {
                try await session.upload(
                    path: writePath,
                    data: writePayload,
                    onProgress: { _ in
                        writeStarted.signalProgress()
                    }
                )
                writeStarted.complete()
            } catch {
                writeStarted.fail(error)
                throw error
            }
        }

        do {
            try await writeStarted.waitForProgress()
            guard writeStarted.isWriteActive else {
                try await writeTask.value
                throw CreditFIFOMeasurementError.writeCompletedBeforeRead
            }
            let captureStartIndex = perfCapture?.endIndex
            let start = ContinuousClock.now
            let data = try await session.readPrefix(path: readPath, maxLength: maxLength)
            let captureEndIndex = perfCapture?.endIndex
            let writeOverlap: WriteOverlap = writeStarted.isWriteActive ? .full : .partial
            let elapsed = milliseconds(start.duration(to: .now))
            let readTiming = capturedReadTiming(
                capture: perfCapture,
                startIndex: captureStartIndex,
                endIndex: captureEndIndex
            )
            XCTAssertEqual(data.count, Int(maxLength))
            try await writeTask.value
            let creditWaitsAfter = perfCapture?.counts ?? CreditWaitCounts()
            return CreditFIFOObservation(
                milliseconds: elapsed,
                creditWaits: creditWaitsAfter - creditWaitsBefore,
                writeOverlap: writeOverlap,
                readTiming: readTiming
            )
        } catch {
            writeTask.cancel()
            _ = try? await writeTask.value
            throw error
        }
    }

    private func printCreditFIFOSummary(
        condition: String,
        milliseconds: [Double],
        prefixLength: UInt64,
        writeSize: Int,
        overlaps: WriteOverlapCounts? = nil
    ) {
        let overlapField = overlaps.map {
            " write_active_samples=\($0.full + $0.partial)" +
                " write_overlap_full=\($0.full)" +
                " write_overlap_partial=\($0.partial)" +
                " write_overlap_none=\($0.none)"
        } ?? ""
        print(
            "CREDIT_FIFO_HOL condition=\(condition) iterations=\(milliseconds.count) " +
                "prefix_bytes=\(prefixLength) write_bytes=\(writeSize)\(overlapField) " +
                "latency_p50_ms=\(format(percentile(milliseconds, 0.50))) " +
                "latency_p95_ms=\(format(percentile(milliseconds, 0.95))) " +
                "latency_max_ms=\(format(milliseconds.max() ?? 0))"
        )
    }

    private func printCreditFIFORatios(baseline: [Double], competing: [Double]) {
        let baselineP50 = percentile(baseline, 0.50)
        let baselineP95 = percentile(baseline, 0.95)
        let baselineMax = baseline.max() ?? 0
        print(
            "CREDIT_FIFO_HOL_RATIO competing_over_baseline " +
                "p50=\(format(ratio(percentile(competing, 0.50), baselineP50))) " +
                "p95=\(format(ratio(percentile(competing, 0.95), baselineP95))) " +
                "max=\(format(ratio(competing.max() ?? 0, baselineMax)))"
        )
    }

    private func printCreditFIFOSample(
        condition: String,
        iteration: Int,
        observation: CreditFIFOObservation,
        capturesCreditWaits: Bool
    ) {
        print(
            "CREDIT_FIFO_HOL_SAMPLE condition=\(condition) iteration=\(iteration + 1) " +
                "latency_ms=\(format(observation.milliseconds)) " +
                "write_overlap=\(observation.writeOverlap.rawValue) " +
                "credit_wait_capture=\(capturesCreditWaits ? "enabled" : "disabled") " +
                "credit_wait_total=\(observation.creditWaits.total) " +
                "credit_wait_read=\(observation.creditWaits.read) " +
                "credit_wait_write=\(observation.creditWaits.write) " +
                "credit_wait_other=\(observation.creditWaits.other) " +
                readTimingSampleFields(observation.readTiming)
        )
    }

    private func printCreditWaitCounts(
        condition: String,
        counts: CreditWaitCounts,
        captured: Bool
    ) {
        print(
            "CREDIT_FIFO_HOL_CREDIT_WAIT condition=\(condition) " +
                "capture=\(captured ? "enabled" : "disabled") total=\(counts.total) " +
                "read=\(counts.read) write=\(counts.write) other=\(counts.other)"
        )
    }

    private func printReadTimingSummary(
        condition: String,
        capturesWireEvents: Bool,
        summary: ReadTimingSummary
    ) {
        guard capturesWireEvents else {
            print(
                "CREDIT_FIFO_HOL_READ_TIMING condition=\(condition) " +
                    "available=false reason=no_wire_lines_captured"
            )
            return
        }
        print(
            "CREDIT_FIFO_HOL_READ_TIMING condition=\(condition) available=true " +
                "samples=\(summary.samples.count) invalid_samples=\(summary.invalidSamples) " +
                "request_to_sent_p50_ms=\(formatReadTimingPercentile(summary.requestToSentMilliseconds, 0.50)) " +
                "request_to_sent_p95_ms=\(formatReadTimingPercentile(summary.requestToSentMilliseconds, 0.95)) " +
                "sent_to_recv_p50_ms=\(formatReadTimingPercentile(summary.sentToRecvMilliseconds, 0.50)) " +
                "sent_to_recv_p95_ms=\(formatReadTimingPercentile(summary.sentToRecvMilliseconds, 0.95))"
        )
    }

    private func formatReadTimingPercentile(_ values: [Double], _ quantile: Double) -> String {
        guard !values.isEmpty else { return "n/a" }
        return format(nearestRankPercentile(values, quantile))
    }

    private func capturedReadTiming(
        capture: CreditWaitCapture?,
        startIndex: Int?,
        endIndex: Int?
    ) -> ReadTimingCaptureResult {
        guard let capture, let startIndex, let endIndex else { return .unavailable }
        return capture.readTiming(from: startIndex, to: endIndex)
    }

    private func readTimingSampleFields(_ result: ReadTimingCaptureResult) -> String {
        switch result {
        case .unavailable:
            return "request_to_sent_ms=unavailable sent_to_recv_ms=unavailable request_to_recv_ms=unavailable"
        case .invalid:
            return "request_to_sent_ms=invalid sent_to_recv_ms=invalid request_to_recv_ms=invalid"
        case .valid(let timing):
            return "request_to_sent_ms=\(format(timing.readRequestToSentMilliseconds)) " +
                "sent_to_recv_ms=\(format(timing.readSentToRecvMilliseconds)) " +
                "request_to_recv_ms=\(format(timing.readRequestToRecvMilliseconds))"
        }
    }

    private func percentile(_ values: [Double], _ quantile: Double) -> Double {
        nearestRankPercentile(values, quantile)
    }

    private func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000 +
            Double(components.attoseconds) / 1_000_000_000_000_000
    }

    private func ratio(_ numerator: Double, _ denominator: Double) -> Double {
        denominator > 0 ? numerator / denominator : 0
    }

    private func format(_ value: Double) -> String {
        String(format: "%.3f", value)
    }
}

private struct CreditFIFOObservation {
    let milliseconds: Double
    let creditWaits: CreditWaitCounts
    let writeOverlap: WriteOverlap
    let readTiming: ReadTimingCaptureResult
}

private enum WriteOverlap: String {
    case full
    case partial
    case none
}

private struct WriteOverlapCounts {
    private(set) var full = 0
    private(set) var partial = 0
    private(set) var none = 0

    mutating func record(_ overlap: WriteOverlap) {
        switch overlap {
        case .full:
            full += 1
        case .partial:
            partial += 1
        case .none:
            none += 1
        }
    }
}

private struct CreditWaitCounts {
    var total = 0
    var read = 0
    var write = 0

    var other: Int {
        total - read - write
    }

    static func += (lhs: inout Self, rhs: Self) {
        lhs.total += rhs.total
        lhs.read += rhs.read
        lhs.write += rhs.write
    }

    static func - (lhs: Self, rhs: Self) -> Self {
        Self(
            total: lhs.total - rhs.total,
            read: lhs.read - rhs.read,
            write: lhs.write - rhs.write
        )
    }
}

private struct ReadTransactionTiming {
    let readRequestToSentMilliseconds: Double
    let readSentToRecvMilliseconds: Double
    let readRequestToRecvMilliseconds: Double
}

private enum ReadTimingCaptureResult {
    case unavailable
    case invalid
    case valid(ReadTransactionTiming)

    var timing: ReadTransactionTiming? {
        guard case .valid(let timing) = self else { return nil }
        return timing
    }

    var isInvalid: Bool {
        if case .invalid = self { return true }
        return false
    }
}

private struct ReadTimingSummary {
    private(set) var samples: [ReadTransactionTiming] = []
    private(set) var invalidSamples = 0

    var requestToSentMilliseconds: [Double] {
        samples.map(\.readRequestToSentMilliseconds)
    }

    var sentToRecvMilliseconds: [Double] {
        samples.map(\.readSentToRecvMilliseconds)
    }

    mutating func record(_ result: ReadTimingCaptureResult) {
        switch result {
        case .unavailable:
            break
        case .invalid:
            invalidSamples += 1
        case .valid(let timing):
            samples.append(timing)
        }
    }
}

private struct WireTimelineEvent {
    let name: String
    let fields: [String: String]
    let flags: Set<String>

    init?(_ message: String) {
        let tokens = message.split(whereSeparator: \Character.isWhitespace).map(String.init)
        guard tokens.count >= 2, tokens[0] == "[wire]" else { return nil }
        name = tokens[1]
        var fields: [String: String] = [:]
        var flags: Set<String> = []
        for token in tokens.dropFirst(2) {
            if let separator = token.firstIndex(of: "=") {
                fields[String(token[..<separator])] = String(token[token.index(after: separator)...])
            } else {
                flags.insert(token)
            }
        }
        self.fields = fields
        self.flags = flags
    }

    var session: String? { fields["session"] }
    var request: UInt64? { fields["request"].flatMap(UInt64.init) }
    var messageID: UInt64? { fields["message_id"].flatMap(UInt64.init) }
    var command: UInt16? { fields["command"].flatMap(UInt16.init) }
    var timestampNanoseconds: UInt64? { fields["ts_ns"].flatMap(UInt64.init) }
    var isFinalResponse: Bool {
        name == "recv" && fields["status"] != nil && !flags.contains("STATUS_PENDING")
    }
}

private final class CreditWaitCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var timeline: [WireTimelineEvent] = []
    private var waitCounts = CreditWaitCounts()

    var endIndex: Int {
        lock.withLock { timeline.endIndex }
    }

    var counts: CreditWaitCounts {
        lock.withLock { waitCounts }
    }

    func append(_ message: String) {
        guard let event = WireTimelineEvent(message) else { return }
        lock.withLock {
            timeline.append(event)
            guard event.name == "credit_wait" else { return }
            waitCounts.total += 1
            switch event.command {
            case 8:
                waitCounts.read += 1
            case 9:
                waitCounts.write += 1
            default:
                break
            }
        }
    }

    /// A request starts at its first line: the wait for its credits, or the queue when it did not wait. A wait of a READ that
    /// does not name this READ leaves its times unknown: it may be the wait that this READ started with.
    func readTiming(from startIndex: Int, to endIndex: Int) -> ReadTimingCaptureResult {
        let events: [WireTimelineEvent]? = lock.withLock {
            guard timeline.indices.contains(startIndex) || startIndex == timeline.endIndex,
                  endIndex >= startIndex,
                  endIndex <= timeline.endIndex else {
                return nil
            }
            return Array(timeline[startIndex..<endIndex])
        }
        guard let events else { return .invalid }
        let queuedReads = events.filter { $0.name == "queued" && $0.command == 8 }
        guard queuedReads.count == 1,
              let session = queuedReads[0].session,
              let request = queuedReads[0].request else {
            return .invalid
        }
        let requestEvents = events.filter { $0.session == session && $0.request == request }
        let readWaits = events.filter { $0.name == "credit_wait" && $0.session == session && $0.command == 8 }
        guard readWaits.allSatisfy({ $0.request == request }),
              let startTimestamp = requestEvents.first?.timestampNanoseconds,
              let messageID = requestEvents.first(where: { $0.name == "commit" })?.messageID else {
            return .invalid
        }
        let sentEvents = events.filter {
            $0.name == "sender_frame" && $0.session == session && $0.messageID == messageID
        }
        let finalResponses = events.filter {
            $0.isFinalResponse && $0.session == session && $0.messageID == messageID && $0.command == 8
        }
        guard sentEvents.count == 1,
              finalResponses.count == 1,
              let sentTimestamp = sentEvents[0].timestampNanoseconds,
              let recvTimestamp = finalResponses[0].timestampNanoseconds,
              startTimestamp < sentTimestamp,
              sentTimestamp < recvTimestamp else {
            return .invalid
        }
        return .valid(ReadTransactionTiming(
            readRequestToSentMilliseconds: nanosecondsToMilliseconds(sentTimestamp - startTimestamp),
            readSentToRecvMilliseconds: nanosecondsToMilliseconds(recvTimestamp - sentTimestamp),
            readRequestToRecvMilliseconds: nanosecondsToMilliseconds(recvTimestamp - startTimestamp)
        ))
    }

    /// The lines that a session writes for one READ.
    func appendRead(request: Int, message: Int?, queuedAt: Int?, sentAt: [Int], receivedAt: Int?) {
        let queuedTime = queuedAt.map { " ts_ns=\($0)" } ?? ""
        append("[wire] queued session=read-session request=\(request) command=8 label=READ\(queuedTime)")
        guard let message else { return }
        append("[wire] commit session=read-session request=\(request) message_id=\(message) charge=1 command=8 label=READ")
        for time in sentAt {
            append("[wire] sender_frame session=read-session frames=1 message_id=\(message) ts_ns=\(time)")
        }
        if let receivedAt {
            append("[wire] recv session=read-session message_id=\(message) command=8 status=0x00000000 ts_ns=\(receivedAt)")
        }
    }
}

private func nanosecondsToMilliseconds(_ nanoseconds: UInt64) -> Double {
    Double(nanoseconds) / 1_000_000
}

private func nearestRankPercentile(_ values: [Double], _ quantile: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    let rank = max(1, Int(ceil(quantile * Double(sorted.count))))
    return sorted[min(rank - 1, sorted.count - 1)]
}

private final class WriteProgressSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?
    private var continuation: CheckedContinuation<Void, Error>?
    private var writeCompleted = false

    var isWriteActive: Bool {
        lock.withLock { !writeCompleted }
    }

    func waitForProgress() async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    func signalProgress() {
        resolve(with: .success(()))
    }

    func complete() {
        lock.withLock {
            writeCompleted = true
        }
        // A completed upload with no progress callback must fail the overlap guard instead
        // of leaving the measurement suspended forever.
        resolve(with: .success(()))
    }

    func fail(_ error: Error) {
        lock.withLock {
            writeCompleted = true
        }
        resolve(with: .failure(error))
    }

    private func resolve(with result: Result<Void, Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

private enum CreditFIFOMeasurementError: LocalizedError {
    case writeCompletedBeforeRead

    var errorDescription: String? {
        "WRITE completed after its first progress callback but before the competing READ started"
    }
}

private actor StressCounters {
    private(set) var operations = 0
    private(set) var connectionLosses = 0
    private(set) var operationsBeforeFault = 0
    private(set) var connectionLossOccurred = false
    private(set) var wavesAbortedAfterFault = 0
    private(set) var unexpected: [String] = []

    func operationStarted() { operations += 1 }

    var connectionLossDetected: Bool { connectionLossOccurred }

    func record(error: Error) {
        if error is SMBTransportError {
            if !connectionLossOccurred {
                connectionLossOccurred = true
                operationsBeforeFault = operations
            }
            connectionLosses += 1
        } else if let error = error as? SMBError, case .connectionLost = error {
            if !connectionLossOccurred {
                connectionLossOccurred = true
                operationsBeforeFault = operations
            }
            connectionLosses += 1
        } else {
            unexpected.append("\(String(reflecting: type(of: error))): \(error)")
        }
    }

    func abortWaves(count: Int) {
        wavesAbortedAfterFault += count
    }

    var summary: (
        operationsBeforeFault: Int,
        connectionLossOccurred: Bool,
        connectionLosses: Int,
        wavesAbortedAfterFault: Int,
        unexpected: [String]
    ) {
        (
            connectionLossOccurred ? operationsBeforeFault : operations,
            connectionLossOccurred,
            connectionLosses,
            wavesAbortedAfterFault,
            unexpected
        )
    }
}
