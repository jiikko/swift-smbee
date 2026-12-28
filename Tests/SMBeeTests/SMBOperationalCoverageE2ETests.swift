import XCTest
@testable import SMBee

final class SMBOperationalCoverageE2ETests: SMBeeTestCase {
    override static var hangWatchdogLimit: Duration { serverBackedHangWatchdogLimit }

    func testStatReportsAllocationSizeOnRealServer() async throws {
        let details = try requireE2E()
        if ProcessInfo.processInfo.environment["SMBEE_E2E_PROFILE"] == "guest" {
            throw XCTSkip("allocation-size stat coverage requires an authenticated Samba profile")
        }
        let stat = try await SMBee.stat(
            host: details.host, port: details.port, credential: details.credential,
            share: details.share, path: "known.txt"
        )
        XCTAssertNotNil(stat.allocationSize)
        XCTAssertGreaterThanOrEqual(stat.allocationSize ?? 0, stat.size)
    }

    func testReadOperationTimeoutReturnsTimedOutOnRealServer() async throws {
        let details = try requireE2E()
        do {
            _ = try await SMBee.read(
                host: details.host, port: details.port, credential: details.credential,
                share: details.share, path: "large-4gib-plus.bin",
                operationTimeout: .milliseconds(1)
            )
            XCTFail("read unexpectedly completed before the operation deadline")
        } catch SMBTransportError.timedOut {
            // Expected: the deadline covers connect, CREATE, QUERY_INFO, and READ.
        }
    }

    /// issue 505 (obaket): case-insensitive (case-preserving) share で、要求 leaf の
    /// case が実体と違っても server 側の canonical name を回収できることを実サーバで
    /// 実証する。in-memory transport の wire テストは「自分が組んだ応答」しか見ないので、
    /// server の列挙が保存されたままの名前を返すかはここでしか分からない。
    func testDirectoryEntryMatchingRecoversCanonicalCaseOnRealServer() async throws {
        let details = try requireE2E()
        if ProcessInfo.processInfo.environment["SMBEE_E2E_PROFILE"] == "guest" {
            throw XCTSkip("canonical-name coverage requires a writable authenticated Samba profile")
        }
        let canonicalName = "Report-\(UUID().uuidString).TXT"
        let payload = Array("canonical".utf8)

        try await SMBee.upload(
            host: details.host, port: details.port, credential: details.credential,
            share: details.share, path: canonicalName, data: payload
        )

        func removeFixture() async throws {
            try await SMBee.delete(
                host: details.host, port: details.port, credential: details.credential,
                share: details.share, path: canonicalName
            )
        }

        // connect 前に失敗したら fixture だけ片付けて抜ける (session はまだ無い)
        let session: SMBClientSession
        do {
            session = try await SMBee.connect(
                host: details.host, port: details.port, credential: details.credential, share: details.share
            )
        } catch {
            try? await removeFixture()
            throw error
        }

        // 検証中に throw しても session.close / fixture 削除を必ず 1 回ずつ通す
        // (defer + Task の fire-and-forget は close の完了を保証できないため使わない)
        var thrown: Error?
        var entry: SMBDirectoryEntry?
        var missing: SMBDirectoryEntry?
        do {
            // 実体と違う case で引いても canonical (case-preserved) name が返る
            entry = try await session.directoryEntry(matching: canonicalName.lowercased())
            // 存在しない leaf は throw ではなく nil (pattern 無マッチ = 空の列挙)
            missing = try await session.directoryEntry(matching: "missing-\(UUID().uuidString).txt")
        } catch {
            thrown = error
        }
        await session.close()

        if let thrown {
            try? await removeFixture()
            throw thrown
        }

        XCTAssertEqual(entry?.name, canonicalName)
        XCTAssertEqual(entry?.fileSize, UInt64(payload.count))
        XCTAssertFalse(entry?.isDirectory ?? true)
        XCTAssertNil(missing)

        // listing の表記と一致する (= write/stat 経路が listing と同じ identity を返せる)
        let entries = try await SMBee.list(
            host: details.host, port: details.port, credential: details.credential, share: details.share
        )
        XCTAssertTrue(
            entries.contains { $0.name == canonicalName },
            "listing should expose the canonical name that directoryEntry(matching:) returned"
        )

        try await removeFixture()
    }

    /// Issue 189 against Samba: a watch with `autoReconnect` outlives a server that drops every connection and then turns
    /// away the first reconnect, as one restarting does. A proxy in front of Samba plays the restart.
    func testAWatchReconnectsAfterTheServerDropsItAndTurnsAwayTheFirstReconnect() async throws {
        let target = try requireE2EProfile("smb302-encrypted-required", "smb311-signing-required")
        let proxy = try SMBE2ERestartingProxy(upstreamHost: target.host, upstreamPort: target.port)
        proxy.start()
        defer { proxy.close() }
        let directory = "smbee-e2e-watch-reconnect-\(UUID().uuidString)"
        try await SMBee.makeDirectory(
            host: target.host, port: target.port, credential: target.credential, share: target.share, path: directory
        )

        let events = SMBE2EWatchEvents()
        let session = try await SMBee.connect(
            host: "127.0.0.1", port: proxy.port, credential: target.credential, share: target.share
        )
        let watch = Task {
            try await session.withChangeNotifications(path: directory, autoReconnect: true) { event in
                events.record(event)
            }
        }

        do {
            try await createFilesUntilAChangeArrives(named: "before", in: directory, target: target, events: events)
            proxy.restart()
            try await waitUntilE2E("the watch reconnects and reports an overflow", timeout: .seconds(30)) {
                events.overflowCount >= 1
            }
            try await createFilesUntilAChangeArrives(named: "after", in: directory, target: target, events: events)
        } catch {
            watch.cancel()
            await session.close()
            if case .failure(let watchError) = await watch.result, !(watchError is CancellationError) {
                XCTFail("the watch failed: \(watchError)")
            }
            throw error
        }
        watch.cancel()
        await session.close()
        _ = await watch.result

        XCTAssertGreaterThanOrEqual(proxy.turnedAwayCount, 1, "the first reconnect was turned away")
        XCTAssertEqual(events.overflowCount, 1, "one overflow for the one reconnect that succeeded")
    }

    // MARK: Short prefix reads (issue 067)

    func testAShortPrefixReadSendsTwoFramesOnRealServer() async throws {
        let target = try requireE2E()
        let transport = SMBE2EObservedTransport()
        let makeTransport: @Sendable () -> SMBTransport = { transport }
        let warnings = WarningRecorder()
        try await withE2ESession(target, warnings: warnings, makeTransport: makeTransport) { session in
            let connected = try transport.frameCounts()
            var heads: [[UInt8]] = []
            for _ in 0..<3 { heads.append(try await session.readPrefix(path: "known.txt", maxLength: 65_536)) }
            await session.wireSessionForTesting().waitForBackgroundClosesForTesting()
            let finished = try transport.frameCounts()
            XCTAssertEqual(finished.sent - connected.sent, 2 * heads.count, "CREATE and READ in one frame, CLOSE in the other")
            // A Samba that reads in another thread sends the response to the CREATE ahead. These two profiles read at once.
            if ["smb311-cmac-signing", "smb311-ccm-encrypted"].contains(target.profile) {
                XCTAssertEqual(finished.received - connected.received, 2 * heads.count, "one frame answers CREATE and READ")
            }

            let content = try await session.read(path: "known.txt")
            XCTAssertFalse(content.isEmpty)
            XCTAssertEqual(heads, Array(repeating: content, count: heads.count))

            try await withThrowingTaskGroup(of: [UInt8].self) { group in
                for _ in 0..<32 { group.addTask { try await session.readPrefix(path: "known.txt", maxLength: 65_536) } }
                for try await head in group { XCTAssertEqual(head, content) }
            }
        }
        XCTAssertEqual(warnings.warnings, [])
    }

    /// A handle that nobody closed would keep the deleted file on the server for as long as the reading session lives.
    func testNoHandleOfAPrefixReadStaysOpenOnRealServer() async throws {
        let target = try requireE2EProfile("smb302-encrypted-required", "smb311-signing-required")
        let content = NetworkPerformancePayload.bytes(count: 100_000)
        let transport = SMBE2EObservedTransport()
        let makeTransport: @Sendable () -> SMBTransport = { transport }
        let warnings = WarningRecorder()
        try await withE2ESession(target, warnings: warnings, makeTransport: makeTransport) { reader in
            try await withE2ESession(target) { other in
                for isCancelled in [false, true] {
                    let path = "smbee-e2e-prefix-\(UUID().uuidString).bin"
                    try await other.upload(path: path, data: content)
                    if isCancelled {
                        let wire = await reader.wireSessionForTesting()
                        let sent = await wire.requestSentCountForTesting()
                        transport.hold()
                        let read = Task { try await reader.readPrefix(path: path, maxLength: 65_536) }
                        await wire.waitForRequestSentCountForTesting(atLeast: sent + 2)
                        read.cancel()
                        let result = await read.result
                        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
                        transport.release()
                    } else {
                        let head = try await reader.readPrefix(path: path, maxLength: 65_536)
                        XCTAssertEqual(head, Array(content.prefix(65_536)))
                    }

                    try await other.delete(path: path)
                    try await waitUntilE2E("the deleted file is gone (isCancelled: \(isCancelled))", timeout: .seconds(20)) {
                        try await other.directoryEntry(matching: path) == nil
                    }
                }
            }
        }
        XCTAssertEqual(warnings.warnings, [])
    }

    func testAPrefixReadOfALockedRangeFailsUntilTheUnlockOnRealServer() async throws {
        let target = try requireE2EProfile("smb302-encrypted-required", "smb311-signing-required")
        let path = "smbee-e2e-prefix-\(UUID().uuidString).bin"
        let content = Array("locked".utf8)
        let warnings = WarningRecorder()
        try await withE2ESession(target, warnings: warnings) { reader in
            try await withE2ESession(target) { holder in
                try await holder.upload(path: path, data: content)
                try await holder.withFileLock(path: path, offset: 0, length: 1) {
                    do {
                        _ = try await reader.readPrefix(path: path, maxLength: 65_536)
                        XCTFail("the first byte is locked")
                    } catch SMBError.lockConflict {
                    }
                }
                let head = try await reader.readPrefix(path: path, maxLength: 65_536)
                XCTAssertEqual(head, content)
                try await holder.delete(path: path)
            }
        }
        XCTAssertEqual(warnings.warnings, [], "a locked file is no reason to stop sending the two requests in one frame")
    }
}

/// Counts the frames in both directions, and keeps back what the server sends from `hold()` to `release()`.
private final class SMBE2EObservedTransport: SMBTransport, @unchecked Sendable {
    private let inner = POSIXSocketTransport()
    private let lock = NSLock()
    private var sent: [UInt8] = []
    private var received: [UInt8] = []
    private var isHeld = false
    private var held: CheckedContinuation<Void, Never>?

    func connect(host: String, port: UInt16) async throws { try await inner.connect(host: host, port: port) }

    func send(_ bytes: [UInt8]) async throws {
        lock.withLock { sent += bytes }
        try await inner.send(bytes)
    }

    func receive(maxLength: Int) async throws -> [UInt8] {
        let bytes = try await inner.receive(maxLength: maxLength)
        lock.withLock { received += bytes }
        await withCheckedContinuation { continuation in
            let goesOn = lock.withLock { () -> Bool in
                if isHeld { held = continuation }
                return !isHeld
            }
            if goesOn { continuation.resume() }
        }
        return bytes
    }

    func close() {
        inner.close()
        release()
    }

    /// To be read when no request waits for its response: a frame that is still on its way throws.
    func frameCounts() throws -> (sent: Int, received: Int) {
        let (sent, received) = lock.withLock { (self.sent, self.received) }
        return (try SMBTestWire.unframed(sent).count, try SMBTestWire.unframed(received).count)
    }

    func hold() { lock.withLock { isHeld = true } }

    func release() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { (isHeld, held) = (false, nil) }
            return held
        }
        continuation?.resume()
    }
}
