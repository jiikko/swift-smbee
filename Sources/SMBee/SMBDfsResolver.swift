/// One referral request: the server SMBee connects to and the DFS path it asks about. The loop check and the referral
/// cache both key on it, so a lookup through an address and one through a name stay apart, as their connections do.
struct SMBDfsHop: Hashable, Sendable {
    let server: String
    let path: String

    var visitKey: String { "\(server.lowercased())/\(path.lowercased())" }
}

/// Follows DFS referrals. The fetch, the cache and the warning handler are given, so the rules (loop, maxHops, the
/// non-DFS fallback, the cache) run in unit tests without a server (issue 134).
struct SMBDfsResolver: Sendable {
    typealias FetchReferral = @Sendable (SMBDfsHop) async throws -> SMBDfsReferralResult
    typealias CacheKey = @Sendable (SMBDfsHop) -> SMBDfsReferralCache.Key

    /// The statuses a server answers a referral request with when the path is not in a DFS namespace. Samba 4.22
    /// answers `STATUS_NOT_FOUND` for a share that is not a DFS root and for a server name that is not its own (measured
    /// 2026-12-10, issue 150); MS-SMB2 3.3.5.15.2 has a server without DFS answer `STATUS_FS_DRIVER_REQUIRED`. Any
    /// other `.unsupported` status the request itself failed with is still read as not DFS, but reported, so the set can
    /// be checked against more servers (`isReadAsNotDFS`).
    static let nonDFSStatuses: Set<UInt32> = [SMB2Status.notFound, SMB2Status.fsDriverRequired]

    /// Whether a referral that failed with `.unsupported(status)` is read as "the path is not in DFS". Not when the
    /// session is gone, the account is refused or the share name is unknown: the operation that follows would fail the
    /// same way and hide the cause. Not on `STATUS_BUFFER_OVERFLOW` either: the namespace has more referrals than the
    /// 64 KiB the request asks for (issue 150).
    static func isReadAsNotDFS(status: UInt32) -> Bool {
        if nonDFSStatuses.contains(status) { return true }
        return status != SMB2Status.bufferOverflow
            && SMBFailureKind(SMBError.unsupported(status: status, operation: "IOCTL")) == .operationFailed
    }

    let cache: SMBDfsReferralCache
    let cacheKey: CacheKey
    let fetchReferral: FetchReferral
    let warningHandler: SMBWarningHandler?

    /// The first referral is asked of `host`, whatever server `path` names (issue 180), and so is the path itself when
    /// it is not in a DFS namespace. Later referrals are asked of the server each referral names.
    func resolve(host: String, path: String, maxHops: Int) async throws -> SMBDfsResolvedPath {
        guard maxHops > 0 else {
            throw SMBCodecError.invalidValue("DFS maxHops must be greater than zero")
        }
        var hop = SMBDfsHop(server: host, path: path)
        // Swift's String equality treats NFC and NFD spellings as the same key, so two hops whose paths differ only in
        // Unicode normalization read as a loop. smbcli mput compares raw bytes for the same reason (issue 273). Kept as
        // String here: a referral that names the same target in another normalization is not expected. Revisit if a
        // server returns such a referral and this reports a false "DFS referral loop detected".
        var visited = Set<String>()

        for hopCount in 0..<maxHops {
            let unc = try Self.parseHopPath(hop.path, hopCount: hopCount)
            let endpoint = try SMBDfsReferralTarget(host: unc.server, share: unc.share)
            guard visited.insert(hop.visitKey).inserted else {
                throw SMBCodecError.invalidValue("DFS referral loop detected")
            }
            let referral: SMBDfsReferralResult
            do {
                referral = try await cachedReferral(for: hop)
            } catch let SMBError.unsupported(status, _) where Self.isReadAsNotDFS(status: status) {
                reportFallback(status: status, hop: hop, hops: hopCount)
                return SMBDfsResolvedPath(
                    host: hop.server, share: endpoint.share,
                    path: unc.relativePath, hops: hopCount
                )
            }
            guard let target = referral.targets.first,
                  let networkAddress = referral.referrals.first(where: { $0.target == target })?.networkAddress else {
                throw Self.noUsableTargetError(referral)
            }
            let nextPath = networkAddress + (try SMBClient.dfsPathSuffix(hop.path, consumedUTF16Bytes: referral.pathConsumed))
            hop = SMBDfsHop(server: target.host, path: nextPath)
        }
        throw SMBCodecError.invalidValue("DFS referral exceeded maxHops (\(maxHops))")
    }

    /// Hop 0 is the caller's path, so a malformed one is the caller's error; a later hop's path comes from a referral
    /// (issue 295 I).
    private static func parseHopPath(_ path: String, hopCount: Int) throws -> SMBDfsUNCPath {
        if hopCount == 0 {
            return try SMBDfsUNCPath(path, form: "DFS path must be in \\\\server\\share[\\path] form")
        }
        return try SMBDfsUNCPath(path, form: SMBDfsReferralTarget.referralTargetForm)
    }

    /// When no target is left, say why instead of reporting an empty referral: the first target dropped for its share name
    /// (issue 195 記録 6), entries in versions the decoder does not read, or a name list (issue 288).
    private static func noUsableTargetError(_ referral: SMBDfsReferralResult) -> Error {
        for address in referral.referrals.compactMap(\.networkAddress) {
            do {
                _ = try SMBDfsReferralTarget.parse(networkAddress: address)
            } catch {
                return SMBCodecError.invalidValue("DFS referral did not include a usable share target (\(address): \(error))")
            }
        }
        if !referral.unreadReferralVersions.isEmpty {
            let versions = Set(referral.unreadReferralVersions).sorted().map(String.init).joined(separator: ", ")
            return SMBCodecError.invalidValue("DFS referral used referral version \(versions), which SMBee does not read")
        }
        if referral.referrals.contains(where: \.isNameList) {
            return SMBCodecError.invalidValue("DFS referral is a name list (a domain or DC referral), which SMBee does not follow")
        }
        return SMBCodecError.invalidValue("DFS referral did not include a share target")
    }

    private func cachedReferral(for hop: SMBDfsHop) async throws -> SMBDfsReferralResult {
        let key = cacheKey(hop)
        if let cached = await cache.get(key) { return cached }
        let referral = try await fetchReferral(hop)
        if let ttl = referral.referrals.map(\.timeToLive).min(), ttl > 0 {
            await cache.put(referral, for: key, ttl: ttl)
        }
        return referral
    }

    private func reportFallback(status: UInt32, hop: SMBDfsHop, hops: Int) {
        guard !Self.nonDFSStatuses.contains(status) else { return }
        warningHandler?(SMBWarning(
            reason: SMBWarningReason.dfsFallbackUnexpectedStatus.rawValue,
            message: "[dfs] referral on \(hop.server) failed with \(SMB2Status.text(status)) after hops=\(hops); treated as not DFS"
        ))
    }
}
