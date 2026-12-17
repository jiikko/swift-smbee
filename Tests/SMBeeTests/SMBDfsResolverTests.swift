import XCTest
@testable import SMBee

final class SMBDfsResolverTests: SMBeeTestCase, SMBeeTestHelpers {
    private final class FetchLog: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [SMBDfsHop] = []
        func append(_ hop: SMBDfsHop) { lock.withLock { storage.append(hop) } }
        var hops: [SMBDfsHop] { lock.withLock { storage } }
    }

    private final class WarningLog: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [SMBWarning] = []
        func append(_ warning: SMBWarning) { lock.withLock { storage.append(warning) } }
        var warnings: [SMBWarning] { lock.withLock { storage } }
    }

    private static func referral(to networkAddress: String, consumed path: String, ttl: UInt32 = 300) -> SMBDfsReferralResult {
        // PathConsumed counts UTF-16 bytes from the first server-name character (one leading separator dropped).
        let consumedBytes = (path.utf16.count - 1) * 2
        let entry = SMBDfsReferral(
            versionNumber: 3, serverType: 1, flags: 0, timeToLive: ttl,
            dfsPath: path, alternatePath: path, networkAddress: networkAddress
        )
        return SMBDfsReferralResult(pathConsumed: consumedBytes, headerFlags: 0, referrals: [entry])
    }

    private static func notDFS(status: UInt32 = SMB2Status.notFound) -> SMBError {
        .unsupported(status: status, operation: "IOCTL")
    }

    private func makeResolver(
        cache: SMBDfsReferralCache = SMBDfsReferralCache(),
        log: FetchLog,
        warnings: WarningLog? = nil,
        answer: @escaping @Sendable (SMBDfsHop) throws -> SMBDfsReferralResult
    ) -> SMBDfsResolver {
        var warningHandler: SMBWarningHandler?
        if let warnings {
            warningHandler = { warnings.append($0) }
        }
        return SMBDfsResolver(
            cache: cache,
            cacheKey: { hop in
                SMBDfsReferralCache.Key(
                    host: hop.server, port: 445, path: hop.path,
                    credential: SMBCredential(username: "u", password: "p"), securityPolicy: SMBSecurityPolicy()
                )
            },
            fetchReferral: { hop in
                log.append(hop)
                return try answer(hop)
            },
            warningHandler: warningHandler
        )
    }

    func testTheFirstReferralGoesToTheHostArgumentAndLaterOnesToTheReferralTarget() async throws {
        let log = FetchLog()
        let resolver = makeResolver(log: log) { hop in
            if hop.path.lowercased().hasPrefix("\\\\namespace.example\\dfs\\link") {
                return Self.referral(to: "\\\\target.example\\share", consumed: "\\\\namespace.example\\dfs\\link")
            }
            throw Self.notDFS()
        }

        let resolved = try await resolver.resolve(host: "192.0.2.10", path: "\\\\namespace.example\\dfs\\link\\file.txt", maxHops: 8)

        XCTAssertEqual(log.hops.map(\.server), ["192.0.2.10", "target.example"])
        XCTAssertEqual(resolved.host, "target.example")
        XCTAssertEqual(resolved.share, "share")
        XCTAssertEqual(resolved.path, "file.txt")
        XCTAssertEqual(resolved.hops, 1)
    }

    func testAPathWithoutAReferralIsReachedThroughTheHostArgument() async throws {
        let log = FetchLog()
        let resolver = makeResolver(log: log) { _ in throw Self.notDFS() }

        let resolved = try await resolver.resolve(host: "192.0.2.10", path: "\\\\fileserver.example\\share\\dir\\file.txt", maxHops: 8)

        XCTAssertEqual(log.hops.map(\.server), ["192.0.2.10"])
        XCTAssertEqual(resolved.host, "192.0.2.10")
        XCTAssertEqual(resolved.share, "share")
        XCTAssertEqual(resolved.path, "dir\\file.txt")
        XCTAssertEqual(resolved.hops, 0)
    }

    /// The caller's own path is checked as the caller's, not as a referral target, and before anything is asked (issue 295 I).
    func testAMalformedCallerPathIsRefusedAsTheCallersPathBeforeAnyReferral() async throws {
        let log = FetchLog()
        let resolver = makeResolver(log: log) { _ in throw Self.notDFS() }

        do {
            _ = try await resolver.resolve(host: "server", path: "\\\\server-only", maxHops: 8)
            XCTFail("a path without a share resolved")
        } catch let error as SMBCodecError {
            XCTAssertEqual(error, .invalidValue("DFS path must be in \\\\server\\share[\\path] form"))
        }
        XCTAssertEqual(log.hops, [])
    }

    func testAReferralLoopIsRefused() async throws {
        let log = FetchLog()
        let resolver = makeResolver(log: log) { hop in
            if hop.path.lowercased().hasPrefix("\\\\server\\dfs\\a") {
                return Self.referral(to: "\\\\server\\dfs\\b", consumed: "\\\\server\\dfs\\a")
            }
            return Self.referral(to: "\\\\server\\dfs\\a", consumed: "\\\\server\\dfs\\b")
        }

        do {
            _ = try await resolver.resolve(host: "server", path: "\\\\server\\dfs\\a", maxHops: 8)
            XCTFail("a referral loop resolved")
        } catch let error as SMBCodecError {
            XCTAssertEqual(error, .invalidValue("DFS referral loop detected"))
        }
        XCTAssertEqual(log.hops.count, 2)
    }

    func testAReferralWhoseOnlyTargetHasAnUnusableShareNameSaysWhy() async throws {
        let log = FetchLog()
        let resolver = makeResolver(log: log) { _ in
            Self.referral(to: "\\\\target.example\\..", consumed: "\\\\server\\dfs\\link")
        }

        do {
            _ = try await resolver.resolve(host: "server", path: "\\\\server\\dfs\\link", maxHops: 8)
            XCTFail("a referral without a usable target resolved")
        } catch let error as SMBCodecError {
            XCTAssertEqual(error, .invalidValue(
                "DFS referral did not include a usable share target (\\\\target.example\\..: "
                    + "\(SMBCodecError.invalidValue("SMB share name must not be . or ..")))"
            ))
        }
    }

    func testAReferralWithOnlyVersionsSMBeeDoesNotReadSaysWhich() async throws {
        let resolver = makeResolver(log: FetchLog()) { _ in
            SMBDfsReferralResult(pathConsumed: 0, headerFlags: 0, referrals: [], unreadReferralVersions: [2, 1, 2])
        }

        do {
            _ = try await resolver.resolve(host: "server", path: "\\\\server\\dfs\\link", maxHops: 8)
            XCTFail("a referral in versions SMBee does not read resolved")
        } catch let error as SMBCodecError {
            XCTAssertEqual(error, .invalidValue("DFS referral used referral version 1, 2, which SMBee does not read"))
        }
    }

    func testANameListReferralSaysSMBeeDoesNotFollowIt() async throws {
        let resolver = makeResolver(log: FetchLog()) { _ in
            let nameList = SMBDfsReferral(
                versionNumber: 3, serverType: 0, flags: 0x0002, timeToLive: 300,
                dfsPath: nil, alternatePath: nil, networkAddress: nil
            )
            return SMBDfsReferralResult(pathConsumed: 0, headerFlags: 0, referrals: [nameList])
        }

        do {
            _ = try await resolver.resolve(host: "server", path: "\\\\server\\dfs\\link", maxHops: 8)
            XCTFail("a name list referral resolved")
        } catch let error as SMBCodecError {
            XCTAssertEqual(error, .invalidValue("DFS referral is a name list (a domain or DC referral), which SMBee does not follow"))
        }
    }

    func testAChainLongerThanMaxHopsIsRefused() async throws {
        let log = FetchLog()
        let resolver = makeResolver(log: log) { hop in
            let next = log.hops.count
            return Self.referral(to: "\\\\server\\dfs\\l\(next)", consumed: hop.path)
        }

        do {
            _ = try await resolver.resolve(host: "server", path: "\\\\server\\dfs\\l0", maxHops: 3)
            XCTFail("a chain longer than maxHops resolved")
        } catch let error as SMBCodecError {
            XCTAssertEqual(error, .invalidValue("DFS referral exceeded maxHops (3)"))
        }
        XCTAssertEqual(log.hops.count, 3)
    }

    func testASecondResolutionUsesTheCachedReferral() async throws {
        let log = FetchLog()
        let cache = SMBDfsReferralCache()
        let resolver = makeResolver(cache: cache, log: log) { hop in
            if hop.server == "server" {
                return Self.referral(to: "\\\\target\\share", consumed: "\\\\server\\dfs\\link")
            }
            throw Self.notDFS()
        }

        _ = try await resolver.resolve(host: "server", path: "\\\\server\\dfs\\link", maxHops: 8)
        _ = try await resolver.resolve(host: "server", path: "\\\\server\\dfs\\link", maxHops: 8)

        XCTAssertEqual(log.hops.map(\.server), ["server", "target", "target"])
    }

    func testAFallbackOnAStatusOutsideTheNonDFSSetIsReported() async throws {
        let log = FetchLog()
        let warnings = WarningLog()
        let resolver = makeResolver(log: log, warnings: warnings) { _ in throw Self.notDFS(status: 0xC000_009A) }

        _ = try await resolver.resolve(host: "192.0.2.10", path: "\\\\server\\share\\file-7c2e", maxHops: 8)

        XCTAssertEqual(warnings.warnings.map(\.reason), ["dfs_fallback_unexpected_status"])
        XCTAssertTrue(warnings.warnings.first?.message.contains("on 192.0.2.10") == true)
        XCTAssertTrue(warnings.warnings.first?.message.contains("0xC000009A") == true)
        // docs/api-stability.md: a warning never names a remote path.
        XCTAssertEqual(warnings.warnings.filter { $0.message.contains("file-7c2e") }.map(\.message), [])
    }

    /// What servers answer for a path outside DFS falls back, whatever `SMBFailureKind` makes of the status (issue 150).
    func testTheAnswersOfAServerWithoutDFSFallBack() async throws {
        let statuses: [UInt32] = [
            0xC000_0225, // STATUS_NOT_FOUND (Samba 4.22, measured)
            0xC000_019C, // STATUS_FS_DRIVER_REQUIRED (MS-SMB2 3.3.5.15.2)
            0xC000_00BB, // STATUS_NOT_SUPPORTED
            0xC000_0010  // STATUS_INVALID_DEVICE_REQUEST
        ]
        for status in statuses {
            let resolver = makeResolver(log: FetchLog()) { _ in throw Self.notDFS(status: status) }
            let resolved = try await resolver.resolve(host: "server", path: "\\\\server\\share\\file", maxHops: 8)
            XCTAssertEqual(resolved.hops, 0, "0x\(String(status, radix: 16))")
        }
    }

    /// A failure of the session, the account or the share name, and a referral list over the requested 64 KiB, reach the
    /// caller: read as not DFS, the operation that follows would fail with another error (issue 150).
    func testAFailureThatIsNotAnAnswerAboutDFSIsThrown() async throws {
        let statuses: [UInt32] = [
            0x8000_0005, // STATUS_BUFFER_OVERFLOW
            0xC000_0203, // STATUS_USER_SESSION_DELETED
            0xC000_035C, // STATUS_NETWORK_SESSION_EXPIRED
            0xC000_0071, // STATUS_PASSWORD_EXPIRED
            0xC000_00CC  // STATUS_BAD_NETWORK_NAME
        ]
        for status in statuses {
            let warnings = WarningLog()
            let resolver = makeResolver(log: FetchLog(), warnings: warnings) { _ in throw Self.notDFS(status: status) }
            do {
                _ = try await resolver.resolve(host: "server", path: "\\\\server\\share\\file", maxHops: 8)
                XCTFail("0x\(String(status, radix: 16)) was read as not DFS")
            } catch let error as SMBError {
                XCTAssertEqual(error, Self.notDFS(status: status))
            }
            XCTAssertEqual(warnings.warnings, [])
        }
    }

    func testAFallbackOnAKnownNonDFSStatusIsNotReported() async throws {
        let warnings = WarningLog()
        // Written out, not read from the set under test: dropping a status from the set must turn this red.
        for status: UInt32 in [0xC000_0225, 0xC000_019C] {
            let resolver = makeResolver(log: FetchLog(), warnings: warnings) { _ in throw Self.notDFS(status: status) }
            _ = try await resolver.resolve(host: "server", path: "\\\\server\\share\\file", maxHops: 8)
        }
        XCTAssertEqual(warnings.warnings, [])
    }

    func testAFailureOtherThanUnsupportedIsThrown() async throws {
        let resolver = makeResolver(log: FetchLog()) { _ in throw SMBError.accessDenied(status: SMB2Status.accessDenied, operation: "IOCTL") }
        do {
            _ = try await resolver.resolve(host: "server", path: "\\\\server\\share\\file", maxHops: 8)
            XCTFail("an access failure was read as not DFS")
        } catch let error as SMBError {
            XCTAssertEqual(error, .accessDenied(status: SMB2Status.accessDenied, operation: "IOCTL"))
        }
    }

    func testConnectFollowingDFSAsksTheHostArgumentForAPathOutsideDFS() async throws {
        let treeId: UInt32 = 0x3344
        let referralTreeId: UInt32 = 0x5566
        let hop = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(treeId: treeId, credential: .anonymous) + [
            SMBTestWire.smb2TreeConnectResponse(treeId: referralTreeId, shareType: 1, shareFlags: 0, capabilities: 0, maximalAccess: 0x001f_01ff, messageId: 4),
            smb2StatusResponse(status: SMB2Status.notFound, command: SMB2Commands.ioctl, messageId: 5, treeId: referralTreeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 6, treeId: referralTreeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]), credential: .anonymous)
        let target = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(treeId: treeId, credential: .anonymous) + [
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 4, treeId: treeId),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 5, treeId: 0)
        ]), credential: .anonymous)
        let factory = TransportFactorySequence([hop, target])

        let connection = try await SMBClient.connectFollowingDFS(
            host: "192.0.2.10", credential: .anonymous, path: "\\\\fileserver.example\\share\\dir",
            makeTransport: factory.make
        )
        await connection.session.close()

        XCTAssertEqual(hop.connectedHosts, ["192.0.2.10"])
        XCTAssertEqual(target.connectedHosts, ["192.0.2.10"])
        XCTAssertEqual(connection.path, "dir")
        XCTAssertEqual(connection.hops, 0)
    }
}
