import Foundation
import XCTest
@testable import SMBee

#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Issue 189 against Samba: a watch with `autoReconnect` outlives a server that drops every connection and then turns
/// away the first reconnect, as one restarting does. A proxy in front of Samba plays the restart.
/// In `SMBOperationalCoverageE2ETests` because CI and `bin/e2e/container-samba.sh` run that suite on every profile.
extension SMBOperationalCoverageE2ETests {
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
            try await waitUntil("the watch reconnects and reports an overflow", timeout: .seconds(30)) {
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

    /// The watch has subscribed once a change it did not cause by itself arrives: create files until one is reported.
    private func createFilesUntilAChangeArrives(
        named prefix: String,
        in directory: String,
        target: SMBE2ETarget,
        events: SMBE2EWatchEvents
    ) async throws {
        for index in 0..<40 {
            let name = "\(prefix)-\(index).txt"
            try await SMBee.upload(
                host: target.host, port: target.port, credential: target.credential, share: target.share,
                path: "\(directory)\\\(name)", data: Array("x".utf8)
            )
            for _ in 0..<10 {
                if events.names.contains(where: { $0.hasPrefix("\(prefix)-") }) { return }
                // sleep-ok: poll: the notification for the file just created arrives asynchronously
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        XCTFail("no change reported for a \(prefix)- file")
        throw CancellationError()
    }

    private func waitUntil(_ label: String, timeout: Duration, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("timed out waiting until \(label)")
                throw CancellationError()
            }
            // sleep-ok: poll: the reconnect waits out its backoff on the real clock
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}

private final class SMBE2EWatchEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var namesStorage: [String] = []
    private var overflows = 0

    var names: [String] { lock.withLock { namesStorage } }
    var overflowCount: Int { lock.withLock { overflows } }

    func record(_ event: SMBChangeNotifyEvent) {
        lock.withLock {
            switch event {
            case .overflow:
                overflows += 1
            case .changes(let changes):
                namesStorage.append(contentsOf: changes.map(\.name))
            }
        }
    }
}

/// Forwards connections to Samba. `restart()` drops every forwarded connection and turns the next connection away
/// (accepts and closes it at once, as a server still starting does), then forwards again.
private final class SMBE2ERestartingProxy: @unchecked Sendable {
    let port: UInt16
    private let upstreamHost: String
    private let upstreamPort: UInt16
    private let listenFD: Int32
    private let lock = NSLock()
    private var openDescriptors: Set<Int32> = []
    private var turnAwayNext = false
    private var turnedAway = 0

    var turnedAwayCount: Int { lock.withLock { turnedAway } }

    init(upstreamHost: String, upstreamPort: UInt16) throws {
        self.upstreamHost = upstreamHost
        self.upstreamPort = upstreamPort
        let descriptor = socket(AF_INET, streamSocketType, Int32(IPPROTO_TCP))
        guard descriptor >= 0 else { throw SMBTransportError.socketFailure("socket failed") }
        var address = sockaddr_in()
        address.sin_family = saFamily(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(descriptor, 8) == 0 else {
            closeFD(descriptor)
            throw SMBTransportError.socketFailure("bind or listen failed")
        }
        var boundAddress = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &boundAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard named == 0 else {
            closeFD(descriptor)
            throw SMBTransportError.socketFailure("getsockname failed")
        }
        listenFD = descriptor
        port = UInt16(bigEndian: boundAddress.sin_port)
    }

    func start() {
        Thread.detachNewThread { [self] in
            // Ends when `close()` shuts the listening socket down and `accept` fails.
            while true {
                let client = accept(listenFD, nil, nil)
                guard client >= 0 else { return }
                let turnAway = lock.withLock { () -> Bool in
                    guard turnAwayNext else { return false }
                    turnAwayNext = false
                    turnedAway += 1
                    return true
                }
                if turnAway {
                    closeFD(client)
                    continue
                }
                forward(client)
            }
        }
    }

    func restart() {
        let descriptors = lock.withLock { () -> Set<Int32> in
            turnAwayNext = true
            return openDescriptors
        }
        for descriptor in descriptors {
            shutdownBoth(descriptor)
        }
    }

    func close() {
        shutdownBoth(listenFD)
        closeFD(listenFD)
        for descriptor in lock.withLock({ openDescriptors }) {
            shutdownBoth(descriptor)
        }
    }

    private func forward(_ client: Int32) {
        guard let upstream = connectUpstream() else {
            closeFD(client)
            return
        }
        lock.withLock {
            openDescriptors.insert(client)
            openDescriptors.insert(upstream)
        }
        let pair = SMBE2EPipePair()
        for (from, to) in [(client, upstream), (upstream, client)] {
            Thread.detachNewThread { [self] in
                pump(from: from, to: to)
                shutdownBoth(from)
                shutdownBoth(to)
                // The second pump to end closes both descriptors, so neither is closed while the other pump uses it.
                if pair.endOne() {
                    lock.withLock {
                        openDescriptors.remove(client)
                        openDescriptors.remove(upstream)
                    }
                    closeFD(client)
                    closeFD(upstream)
                }
            }
        }
    }

    private func pump(from source: Int32, to destination: Int32) {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let capacity = buffer.count
        while true {
            let received = buffer.withUnsafeMutableBytes { recv(source, $0.baseAddress, capacity, 0) }
            guard received > 0 else { return }
            var offset = 0
            while offset < received {
                let sent = buffer.withUnsafeBytes { send(destination, $0.baseAddress! + offset, received - offset, sendFlags) }
                guard sent > 0 else { return }
                offset += sent
            }
        }
    }

    private func connectUpstream() -> Int32? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = streamSocketType
        var results: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(upstreamHost, String(upstreamPort), &hints, &results) == 0, let first = results else { return nil }
        defer { freeaddrinfo(results) }
        var entry: UnsafeMutablePointer<addrinfo>? = first
        while let current = entry {
            let descriptor = socket(current.pointee.ai_family, current.pointee.ai_socktype, current.pointee.ai_protocol)
            if descriptor >= 0 {
                if connect(descriptor, current.pointee.ai_addr, current.pointee.ai_addrlen) == 0 {
                    noSIGPIPE(descriptor)
                    return descriptor
                }
                closeFD(descriptor)
            }
            entry = current.pointee.ai_next
        }
        return nil
    }

    private var sendFlags: Int32 {
        #if os(Linux)
        Int32(MSG_NOSIGNAL)
        #else
        0
        #endif
    }

    private func noSIGPIPE(_ descriptor: Int32) {
        #if !os(Linux)
        var on: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    private func shutdownBoth(_ descriptor: Int32) {
        #if os(Linux)
        _ = Glibc.shutdown(descriptor, Int32(SHUT_RDWR))
        #else
        _ = Darwin.shutdown(descriptor, SHUT_RDWR)
        #endif
    }
}

private final class SMBE2EPipePair: @unchecked Sendable {
    private let lock = NSLock()
    private var ended = 0

    /// True for the second caller.
    func endOne() -> Bool {
        lock.withLock {
            ended += 1
            return ended == 2
        }
    }
}
