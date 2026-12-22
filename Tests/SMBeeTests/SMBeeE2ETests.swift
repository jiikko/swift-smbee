import XCTest
@testable import SMBee

// swiftlint:disable:next type_body_length
final class SMBeeE2ETests: SMBeeTestCase {
    override static var hangWatchdogLimit: Duration { serverBackedHangWatchdogLimit }

    // swiftlint:disable:next function_body_length
    func testProbeNegotiatesExpectedProfile() async throws {
        let target = try requireE2E()

        let environment = ProcessInfo.processInfo.environment
        let host = target.host
        let port = target.port

        let result = try await SMBProbe.probe(host: host, port: port)
        switch environment["SMBEE_E2E_PROFILE"] ?? "smb302-encrypted-required" {
        case "guest":
            XCTAssertEqual(result.dialect, SMBNegotiateConstants.dialect302)
            XCTAssertFalse(result.signingRequired)
            XCTAssertNil(result.signingAlgorithm)
            XCTAssertNil(result.cipher)
            XCTAssertNil(result.preauthHashAlgorithm)
        case "smb302-encrypted-required":
            XCTAssertEqual(result.dialect, SMBNegotiateConstants.dialect302)
            XCTAssertTrue(result.signingRequired)
            XCTAssertNil(result.signingAlgorithm)
            XCTAssertNil(result.cipher)
            XCTAssertNil(result.preauthHashAlgorithm)
        case "smb302-signing-required":
            XCTAssertEqual(result.dialect, SMBNegotiateConstants.dialect302)
            XCTAssertTrue(result.signingRequired)
            XCTAssertNil(result.signingAlgorithm)
            XCTAssertNil(result.cipher)
            XCTAssertFalse(result.supportsEncryption)
            XCTAssertNil(result.preauthHashAlgorithm)
        case "smb302-max-trans-32k":
            XCTAssertEqual(result.dialect, SMBNegotiateConstants.dialect302)
            XCTAssertTrue(result.signingRequired)
            XCTAssertEqual(result.maxTransactSize, 32 * 1024)
        case "smb311-signing-required":
            XCTAssertEqual(result.dialect, SMBNegotiateConstants.dialect311)
            XCTAssertTrue(result.signingRequired)
            XCTAssertEqual(result.signingAlgorithm, SMBNegotiateConstants.aesCMAC)
            XCTAssertNil(result.cipher)
            XCTAssertEqual(result.preauthHashAlgorithm, SMBNegotiateConstants.sha512)
        case "smb311-signing-optional":
            XCTAssertEqual(result.dialect, SMBNegotiateConstants.dialect311)
            XCTAssertFalse(result.signingRequired)
            XCTAssertEqual(result.signingAlgorithm, SMBNegotiateConstants.aesCMAC)
            XCTAssertNil(result.cipher)
            XCTAssertEqual(result.preauthHashAlgorithm, SMBNegotiateConstants.sha512)
        case "smb311-encrypted-required":
            XCTAssertEqual(result.dialect, SMBNegotiateConstants.dialect311)
            XCTAssertTrue(result.signingRequired)
            XCTAssertEqual(result.signingAlgorithm, SMBNegotiateConstants.aesCMAC)
            XCTAssertEqual(result.cipher, SMBNegotiateConstants.aes128GCM)
            XCTAssertEqual(result.preauthHashAlgorithm, SMBNegotiateConstants.sha512)
        case "smb311-cmac-signing":
            XCTAssertEqual(result.dialect, SMBNegotiateConstants.dialect311)
            XCTAssertTrue(result.signingRequired)
            XCTAssertEqual(result.signingAlgorithm, SMBNegotiateConstants.aesCMAC)
            XCTAssertNil(result.cipher)
            XCTAssertEqual(result.preauthHashAlgorithm, SMBNegotiateConstants.sha512)
        case "smb311-ccm-encrypted":
            XCTAssertEqual(result.dialect, SMBNegotiateConstants.dialect311)
            XCTAssertTrue(result.signingRequired)
            XCTAssertEqual(result.signingAlgorithm, SMBNegotiateConstants.aesCMAC)
            XCTAssertEqual(result.cipher, SMBNegotiateConstants.aes128CCM)
            XCTAssertEqual(result.preauthHashAlgorithm, SMBNegotiateConstants.sha512)
        case "smb311-aes256-encrypted":
            XCTAssertEqual(result.dialect, SMBNegotiateConstants.dialect311)
            XCTAssertTrue(result.signingRequired)
            XCTAssertEqual(result.signingAlgorithm, SMBNegotiateConstants.aesCMAC)
            XCTAssertEqual(result.cipher, SMBNegotiateConstants.aes256GCM)
            XCTAssertEqual(result.preauthHashAlgorithm, SMBNegotiateConstants.sha512)
        case "smb311-aes256-ccm-encrypted":
            XCTAssertEqual(result.dialect, SMBNegotiateConstants.dialect311)
            XCTAssertTrue(result.signingRequired)
            XCTAssertEqual(result.signingAlgorithm, SMBNegotiateConstants.aesCMAC)
            XCTAssertEqual(result.cipher, SMBNegotiateConstants.aes256CCM)
            XCTAssertEqual(result.preauthHashAlgorithm, SMBNegotiateConstants.sha512)
        default:
            XCTFail("Unknown SMBEE_E2E_PROFILE")
        }
    }

    func testGuestAnonymousSmoke() async throws {
        let target = try requireE2E()
        let environment = ProcessInfo.processInfo.environment
        guard environment["SMBEE_E2E_PROFILE"] == "guest" else {
            throw XCTSkip("Guest smoke requires SMBEE_E2E_PROFILE=guest")
        }
        let host = target.host
        let port = target.port
        let share = target.share
        let probe = try await SMBProbe.probe(host: host, port: port)
        XCTAssertEqual(probe.dialect, SMBNegotiateConstants.dialect302)
        XCTAssertFalse(probe.signingRequired)
        XCTAssertNil(probe.cipher)

        let credential = SMBCredential.anonymous
        let session = try await SMBee.connect(host: host, port: port, credential: credential, share: share)
        let wireSession = await session.wireSessionForTesting()
        let validationCounts = await wireSession.validateNegotiateCountsForTesting()
        XCTAssertEqual(validationCounts.sent, 0)
        XCTAssertEqual(validationCounts.succeeded, 0)
        let suffix = UUID().uuidString
        let path = "guest-smoke-\(suffix).txt"
        let payload = Array("guest smoke \(suffix)\n".utf8)
        do {
            let entries = try await session.list()
            XCTAssertTrue(entries.contains { $0.name == "known.txt" && !$0.isDirectory })
            let known = try await session.read(path: "known.txt")
            XCTAssertEqual(String(bytes: known, encoding: .utf8), "hello from SMBee E2E\n")
            try await session.upload(path: path, data: payload)
            let roundTrip = try await session.read(path: path)
            XCTAssertEqual(roundTrip, payload)
            try await session.delete(path: path)
            await session.close()
        } catch {
            try? await session.delete(path: path)
            await session.close()
            throw error
        }
    }

    // swiftlint:disable:next function_body_length
    func testAuthenticatedTreeConnectAndListShowsKnownFile() async throws {
        let target = try requireE2E()

        let environment = ProcessInfo.processInfo.environment
        guard environment["SMBEE_E2E_PROFILE"] != "guest" else {
            throw XCTSkip("The guest profile is covered by the anonymous guest smoke")
        }
        let host = target.host
        let port = target.port
        let username = target.username
        let password = target.password
        let share = target.share

        let entries = try await SMBee.list(
            host: host,
            port: port,
            credential: SMBCredential(username: username, password: password),
            share: share
        )
        XCTAssertTrue(entries.contains { $0.name == "known.txt" && !$0.isDirectory })

        let credential = SMBCredential(username: username, password: password)
        let session = try await SMBee.connect(host: host, port: port, credential: credential, share: share)
        let wireSession = await session.wireSessionForTesting()
        let validationCounts = await wireSession.validateNegotiateCountsForTesting()
        switch environment["SMBEE_E2E_PROFILE"] ?? "smb302-encrypted-required" {
        case "smb302-encrypted-required", "smb302-signing-required", "smb302-max-trans-32k":
            XCTAssertGreaterThanOrEqual(validationCounts.sent, 1)
            XCTAssertGreaterThanOrEqual(validationCounts.succeeded, 1)
            let beforeIPCTree = await wireSession.validateNegotiateCountsForTesting()
            _ = try await session.listShares()
            let afterIPCTree = await wireSession.validateNegotiateCountsForTesting()
            XCTAssertGreaterThan(afterIPCTree.succeeded, beforeIPCTree.succeeded)
        case "smb311-signing-required", "smb311-encrypted-required",
             "smb311-cmac-signing", "smb311-ccm-encrypted", "smb311-aes256-encrypted",
             "smb311-aes256-ccm-encrypted":
            XCTAssertEqual(validationCounts.sent, 0)
            XCTAssertEqual(validationCounts.succeeded, 0)
        default:
            XCTFail("Unknown SMBEE_E2E_PROFILE")
        }
        let sessionEntries = try await session.list()
        await session.close()
        XCTAssertTrue(sessionEntries.contains { $0.name == "known.txt" && !$0.isDirectory })

        let streamedEntryNames = DirectoryNameAccumulator()
        try await SMBee.withDirectoryStream(
            host: host,
            port: port,
            credential: credential,
            share: share
        ) { entry in
            await streamedEntryNames.record(entry.name)
        }
        let streamContainsKnownFile = await streamedEntryNames.contains("known.txt")
        XCTAssertTrue(streamContainsKnownFile)

        let stat = try await SMBee.stat(
            host: host,
            port: port,
            credential: credential,
            share: share,
            path: "known.txt"
        )
        XCTAssertEqual(stat.size, 21)
        XCTAssertFalse(stat.isDirectory)

        let securityInfo = try await SMBee.securityInfo(
            host: host,
            port: port,
            credential: credential,
            share: share,
            path: "known.txt"
        )
        XCTAssertNotNil(securityInfo.ownerSID)
        XCTAssertGreaterThan(securityInfo.dacl?.count ?? 0, 0)
        if let originalDACL = securityInfo.dacl, originalDACL.allSatisfy({ $0.trusteeSID != nil }) {
            let addedACE = SMBAccessControlEntry(type: 0, flags: 0, accessMask: 0x0002_0000, trusteeSID: "S-1-1-0")
            let replacementDACL = originalDACL + [addedACE]
            do {
                try await SMBee.setSecurityInfo(
                    host: host,
                    port: port,
                    credential: credential,
                    share: share,
                    path: "known.txt",
                    dacl: replacementDACL
                )
                let updatedSecurityInfo = try await SMBee.securityInfo(
                    host: host,
                    port: port,
                    credential: credential,
                    share: share,
                    path: "known.txt"
                )
                // Samba is POSIX-ACL backed and normalizes the NT access mask on write
                // (observed: requested 0x00020000 stored as 0x00120089), so the round-trip is
                // not mask-exact. Assert the added trustee gained an ACCESS_ALLOWED (type 0) ACE.
                XCTAssertTrue(
                    updatedSecurityInfo.dacl?.contains { $0.trusteeSID == "S-1-1-0" && $0.type == 0 } == true,
                    "expected an ACCESS_ALLOWED ACE for the added trustee after SET_SECURITY"
                )
                try await SMBee.setSecurityInfo(
                    host: host,
                    port: port,
                    credential: credential,
                    share: share,
                    path: "known.txt",
                    dacl: originalDACL
                )
            } catch {
                try? await SMBee.setSecurityInfo(
                    host: host,
                    port: port,
                    credential: credential,
                    share: share,
                    path: "known.txt",
                    dacl: originalDACL
                )
                throw error
            }
        }

        // Owner/group write: setting the current owner/group back is the most portable
        // case, but POSIX-backed servers map owner changes to chown and deny them for
        // unprivileged users (Samba: NT_STATUS_ACCESS_DENIED even for the file's owner).
        // Treat accessDenied as a valid server policy; anything else is a real failure.
        if let ownerSID = securityInfo.ownerSID, let groupSID = securityInfo.groupSID {
            do {
                try await SMBee.setSecurityInfo(
                    host: host,
                    port: port,
                    share: share,
                    path: "known.txt",
                    ownerSID: ownerSID,
                    groupSID: groupSID,
                    dacl: nil,
                    credential: credential
                )
                let afterOwnerWrite = try await SMBee.securityInfo(
                    host: host,
                    port: port,
                    credential: credential,
                    share: share,
                    path: "known.txt"
                )
                XCTAssertEqual(afterOwnerWrite.ownerSID, ownerSID)
                XCTAssertEqual(afterOwnerWrite.groupSID, groupSID)
            } catch SMBError.accessDenied {
                // Server denies owner/group writes for this account (POSIX chown
                // semantics); the wire path is still covered by unit fixtures.
            }
        }

        // LSARPC SID name resolution: the file owner's SID should resolve to an account
        // name on a standalone Samba (local SAM). Unmapped is tolerated (server policy);
        // the call itself must succeed.
        if let ownerSID = securityInfo.ownerSID {
            let resolved = try await SMBee.lookupSIDs(
                host: host,
                port: port,
                credential: credential,
                sids: [ownerSID, "S-1-1-0"]
            )
            XCTAssertEqual(resolved.count, 2)
            if let ownerName = resolved[0] {
                XCTAssertFalse(ownerName.name.isEmpty)
            }
        }

        let volumeInfo = try await SMBee.volumeInfo(
            host: host,
            port: port,
            credential: credential,
            share: share
        )
        XCTAssertGreaterThan(volumeInfo.totalBytes, 0)
        XCTAssertGreaterThanOrEqual(volumeInfo.totalBytes, volumeInfo.availableBytes)
        XCTAssertFalse(volumeInfo.filesystemName.isEmpty)

        let data = try await SMBee.read(
            host: host,
            port: port,
            credential: credential,
            share: share,
            path: "known.txt"
        )
        XCTAssertEqual(String(bytes: data, encoding: .utf8), "hello from SMBee E2E\n")

        let rangeData = try await SMBee.read(
            host: host,
            port: port,
            credential: credential,
            share: share,
            path: "known.txt",
            range: SMBReadRange(offset: 6, length: 4)
        )
        XCTAssertEqual(String(bytes: rangeData, encoding: .utf8), "from")
    }

    /// Samba answers a share name it does not have with STATUS_BAD_NETWORK_NAME at TREE_CONNECT; smbcli reads that as
    /// "not found" (issue 223).
    func testMissingShareIsUnsupportedBadNetworkNameAndExitsNotFound() async throws {
        let environment = ProcessInfo.processInfo.environment
        let target = try requireE2E()
        guard environment["SMBEE_E2E_PROFILE"] != "guest" else {
            throw XCTSkip("Measured with an authenticated user (issue 223)")
        }
        let port = target.port
        do {
            _ = try await SMBee.list(
                host: target.host,
                port: port,
                credential: SMBCredential(
                    username: target.username,
                    password: target.password
                ),
                share: "smbee-no-such-share"
            )
            XCTFail("listing a share that does not exist succeeded")
        } catch let error as SMBError {
            guard case let .unsupported(status, _) = error else {
                return XCTFail("expected unsupported(STATUS_BAD_NETWORK_NAME), got \(error)")
            }
            XCTAssertEqual(status, 0xc000_00cc)
            XCTAssertEqual(SMBCLIExitCode.code(for: error), SMBCLIExitCode.notFound)
        }
    }

    /// More SIDs than one 4280-byte DCE/RPC fragment holds, which the bind offers as the most it sends (issue 181).
    func testLookupSIDsResolvesMoreSIDsThanOneFragmentHolds() async throws {
        let target = try requireE2E()
        guard ProcessInfo.processInfo.environment["SMBEE_E2E_PROFILE"] != "guest" else {
            throw XCTSkip("LSARPC needs an authenticated user")
        }
        let unknown = (0..<300).map { "S-1-5-21-1000-2000-3000-\(5000 + $0)" }
        let resolved = try await SMBee.lookupSIDs(
            host: target.host,
            port: target.port,
            credential: SMBCredential(username: target.username, password: target.password),
            sids: unknown + ["S-1-1-0"]
        )
        XCTAssertEqual(resolved.count, 301)
        XCTAssertEqual(resolved.prefix(300).compactMap { $0 }.count, 0)
        XCTAssertEqual(resolved.last??.name, "Everyone")
    }

    /// A server whose dialects all fall below `minimumDialect` refuses the NEGOTIATE (MS-SMB2 3.3.5.4); connect reports the
    /// policy it could not meet, not an unmapped status (issue 304).
    func testConnectRequiringSMB311FromAnSMB302ServerFailsTheSecurityPolicy() async throws {
        let target = try requireE2EProfile("smb302-encrypted-required")
        do {
            let session = try await SMBee.connect(
                host: target.host, port: target.port, credential: target.credential, share: target.share,
                securityPolicy: SMBSecurityPolicy(minimumDialect: .smb311)
            )
            await session.close()
            XCTFail("an SMB 3.0.2 server cannot meet a minimum of SMB 3.1.1")
        } catch SMBError.securityPolicyNotMet(let detail) {
            XCTAssertTrue(detail.contains("SMB 3.1.1"), detail)
        } catch {
            XCTFail("expected securityPolicyNotMet, got \(String(reflecting: error))")
        }
    }

    /// A session resolves SIDs over a scoped IPC$ tree and stays usable on its own share afterwards (issue 306).
    func testSessionLookupSIDsResolvesOverIPCAndKeepsTheSessionUsable() async throws {
        let target = try requireE2E()
        guard ProcessInfo.processInfo.environment["SMBEE_E2E_PROFILE"] != "guest" else {
            throw XCTSkip("LSARPC needs an authenticated user")
        }
        let session = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        let resolved = try await session.lookupSIDs(sids: ["S-1-5-21-1000-2000-3000-5000", "S-1-1-0"])
        XCTAssertEqual(resolved.count, 2)
        XCTAssertNil(resolved[0])
        XCTAssertEqual(resolved[1]?.name, "Everyone")
        let fromTree = try await session.withTree(share: "IPC$") { tree in
            try await tree.lookupSIDs(sids: ["S-1-1-0"])
        }
        XCTAssertEqual(fromTree.first??.name, "Everyone")
        let empty = try await session.lookupSIDs(sids: [])
        XCTAssertEqual(empty.count, 0)
        _ = try await session.list()
        await session.close()
    }

    /// While no CHANGE_NOTIFY is outstanding, Samba keeps the changes for the next one; when they do not fit its output
    /// buffer, it answers with STATUS_NOTIFY_ENUM_DIR, which becomes `.overflow` (issue 181, 記録 1).
    func testChangeNotifyOverflowingTheBufferReportsOverflow() async throws {
        let target = try requireE2E()
        let session = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        let directory = "smbee-notify-overflow-\(UUID().uuidString.prefix(8))"
        try await session.makeDirectory(path: directory)
        let recorder = NotifyOverflowRecorder()
        let gate = SMBAsyncCallbackSuspensionGate()
        let watcher = Task {
            try await session.withChangeNotifications(path: directory) { event in
                if await recorder.record(event) == 1 {
                    await gate.suspend()
                }
            }
        }
        try await Task.sleep(nanoseconds: 1_500_000_000) // sleep-ok: no signal that CHANGE_NOTIFY was registered
        try await session.upload(path: "\(directory)\\first.txt", data: [])
        for _ in 0..<40 {
            if await recorder.count > 0 { break }
            try await Task.sleep(nanoseconds: 250_000_000) // sleep-ok: poll interval
        }
        let firstCount = await recorder.count
        XCTAssertEqual(firstCount, 1, "the first change was not reported")
        // The callback holds the watch, so no CHANGE_NOTIFY is outstanding while these are created. 400 names of 100
        // characters take about 85 KiB of FILE_NOTIFY_INFORMATION, more than the 64 KiB the request asks for.
        for index in 0..<400 {
            try await session.upload(path: "\(directory)\\" + String(format: "%03d-", index) + String(repeating: "n", count: 96), data: [])
        }
        gate.release()
        for _ in 0..<40 {
            if await recorder.count >= 2 { break }
            try await Task.sleep(nanoseconds: 250_000_000) // sleep-ok: poll interval
        }
        watcher.cancel()
        if case .failure(let error) = await watcher.result, !(error is CancellationError) {
            XCTFail("the change watcher failed: \(error)")
        }
        let events = await recorder.events
        XCTAssertGreaterThanOrEqual(events.count, 2)
        if events.count >= 2 {
            XCTAssertEqual(events[1], .overflow, "second event: \(events[1])")
        }
        try await session.delete(path: directory, directory: true, recursive: true)
        await session.close()
    }

    func testShareDiscoveryListsPublicShare() async throws {
        let target = try requireE2E()

        let host = target.host
        let port = target.port
        let username = target.username
        let password = target.password

        let shares = try await SMBee.listShares(
            host: host,
            port: port,
            credential: SMBCredential(username: username, password: password)
        )

        XCTAssertTrue(shares.contains { $0.name == "public" })
    }

    func testAuthenticatedFastSmoke() async throws {
        let target = try requireE2E()

        let host = target.host
        let port = target.port
        let username = target.username
        let password = target.password
        let share = target.share
        let credential = SMBCredential(username: username, password: password)
        let suffix = UUID().uuidString
        let directory = "smbee-fast-\(suffix)"
        let file = "\(directory)\\roundtrip.txt"
        let payload = Array("fast smoke \(suffix)\n".utf8)

        try await SMBee.echo(host: host, port: port, credential: credential, share: share)
        try await SMBee.makeDirectory(host: host, port: port, credential: credential, share: share, path: directory)
        do {
            let rootEntries = try await SMBee.list(host: host, port: port, credential: credential, share: share)
            XCTAssertTrue(rootEntries.contains { $0.name == "known.txt" && !$0.isDirectory })

            let session = try await SMBee.connect(host: host, port: port, credential: credential, share: share)
            let scopedEntries = try await session.withTree(share: share) { tree in
                try await tree.list()
            }
            await session.close()
            XCTAssertTrue(scopedEntries.contains { $0.name == "known.txt" && !$0.isDirectory })

            try await SMBee.upload(host: host, port: port, credential: credential, share: share, path: file, data: payload)
            let stat = try await SMBee.stat(host: host, port: port, credential: credential, share: share, path: file)
            XCTAssertEqual(stat.size, UInt64(payload.count))
            let roundTrip = try await SMBee.read(host: host, port: port, credential: credential, share: share, path: file)
            XCTAssertEqual(roundTrip, payload)

            try await SMBee.delete(host: host, port: port, credential: credential, share: share, path: file)
            try await SMBee.delete(host: host, port: port, credential: credential, share: share, path: directory, directory: true)
        } catch {
            try? await SMBee.delete(
                host: host,
                port: port,
                credential: credential,
                share: share,
                path: directory,
                directory: true,
                recursive: true
            )
            throw error
        }
    }

    // swiftlint:disable:next function_body_length
    func testAuthenticatedWriteOperations() async throws {
        let target = try requireE2E()

        let host = target.host
        let port = target.port
        let username = target.username
        let password = target.password
        let share = target.share
        let credential = SMBCredential(username: username, password: password)
        let suffix = UUID().uuidString
        let directory = "smbee-e2e-\(suffix)"
        let original = "\(directory)\\upload.txt"
        let copied = "\(directory)\\copied.txt"
        let renamed = "\(directory)\\renamed.txt"
        let large = "\(directory)\\large.bin"
        let nested = "\(directory)\\nested"
        let nestedChild = "\(nested)\\child"
        let nestedFile = "\(nestedChild)\\delete-me.txt"
        let uploadedDirectory = "\(directory)\\uploaded-dir"
        let copiedDirectory = "\(directory)\\copied-dir"
        let payload = Array("hello write path \(suffix)\n".utf8)

        try await SMBee.makeDirectory(host: host, port: port, credential: credential, share: share, path: directory)
        var entries = try await SMBee.list(host: host, port: port, credential: credential, share: share)
        XCTAssertTrue(entries.contains { $0.name == directory && $0.isDirectory })

        // S0c: directory 自身を stat できる (openForMetadata が directory:false→true に
        // 自動 retry する。実 Samba は directory を directory:false の CREATE で拒否する)。
        let directoryStat = try await SMBee.stat(host: host, port: port, credential: credential, share: share, path: directory)
        XCTAssertTrue(directoryStat.isDirectory)

        try await SMBee.upload(host: host, port: port, credential: credential, share: share, path: original, data: payload)
        let data = try await SMBee.read(host: host, port: port, credential: credential, share: share, path: original)
        XCTAssertEqual(data, payload)
        let updatedModifiedTime = Date(timeIntervalSince1970: 1_704_067_200)
        try await SMBee.updateMetadata(
            host: host,
            port: port,
            credential: credential,
            share: share,
            path: original,
            update: SMBFileMetadataUpdate(modifiedTime: updatedModifiedTime)
        )
        let updatedStat = try await SMBee.stat(host: host, port: port, credential: credential, share: share, path: original)
        XCTAssertEqual(updatedStat.modifiedTime?.timeIntervalSince1970 ?? 0, updatedModifiedTime.timeIntervalSince1970, accuracy: 2)
        try await SMBee.copy(
            host: host,
            port: port,
            credential: credential,
            share: share,
            fromPath: original,
            toPath: copied
        )
        let copiedData = try await SMBee.read(host: host, port: port, credential: credential, share: share, path: copied)
        XCTAssertEqual(copiedData, payload)
        let localDownloadFile = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-e2e-download-\(suffix).txt")
        defer { try? FileManager.default.removeItem(at: localDownloadFile) }
        try await SMBee.download(
            host: host,
            port: port,
            credential: credential,
            share: share,
            path: original,
            localFile: localDownloadFile
        )
        XCTAssertEqual(try Data(contentsOf: localDownloadFile), Data(payload))

        let largePayload = (0..<(1024 * 1024)).map { UInt8($0 & 0xff) }
        let localLargeFile = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-e2e-\(suffix).bin")
        try Data(largePayload).write(to: localLargeFile)
        defer { try? FileManager.default.removeItem(at: localLargeFile) }
        try await SMBee.upload(
            host: host,
            port: port,
            credential: credential,
            share: share,
            path: large,
            localFile: localLargeFile
        )
        let largeData = try await SMBee.read(host: host, port: port, credential: credential, share: share, path: large)
        XCTAssertEqual(largeData, largePayload)

        try await SMBee.rename(
            host: host,
            port: port,
            credential: credential,
            share: share,
            fromPath: original,
            toPath: renamed
        )
        entries = try await SMBee.list(host: host, port: port, credential: credential, share: share, path: directory)
        XCTAssertFalse(entries.contains { $0.name == "upload.txt" })
        XCTAssertTrue(entries.contains { $0.name == "renamed.txt" })

        try await SMBee.delete(host: host, port: port, credential: credential, share: share, path: renamed)
        entries = try await SMBee.list(host: host, port: port, credential: credential, share: share, path: directory)
        XCTAssertFalse(entries.contains { $0.name == "renamed.txt" })
        try await SMBee.delete(host: host, port: port, credential: credential, share: share, path: copied)

        try await SMBee.makeDirectory(host: host, port: port, credential: credential, share: share, path: nested)
        try await SMBee.makeDirectory(host: host, port: port, credential: credential, share: share, path: nestedChild)
        try await SMBee.upload(host: host, port: port, credential: credential, share: share, path: nestedFile, data: payload)
        try await SMBee.delete(host: host, port: port, credential: credential, share: share, path: nested, directory: true, recursive: true)
        entries = try await SMBee.list(host: host, port: port, credential: credential, share: share, path: directory)
        XCTAssertFalse(entries.contains { $0.name == "nested" })

        let localUploadDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-e2e-upload-dir-\(suffix)")
        let localUploadChildDirectory = localUploadDirectory.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: localUploadChildDirectory, withIntermediateDirectories: true)
        try Data(payload).write(to: localUploadChildDirectory.appendingPathComponent("file.txt"))
        defer { try? FileManager.default.removeItem(at: localUploadDirectory) }
        try await SMBee.uploadDirectory(
            host: host,
            port: port,
            credential: credential,
            share: share,
            path: uploadedDirectory,
            localDirectory: localUploadDirectory
        )
        let uploadedPayload = try await SMBee.read(
            host: host,
            port: port,
            credential: credential,
            share: share,
            path: "\(uploadedDirectory)\\child\\file.txt"
        )
        XCTAssertEqual(uploadedPayload, payload)

        // A resumed directory upload keeps a remote file of another size when `overwrite` is false (issue 225).
        try Data(payload + payload).write(to: localUploadChildDirectory.appendingPathComponent("file.txt"))
        do {
            try await SMBee.uploadDirectory(
                host: host,
                port: port,
                credential: credential,
                share: share,
                path: uploadedDirectory,
                localDirectory: localUploadDirectory,
                overwrite: false,
                continueOnError: true,
                resume: true
            )
            XCTFail("expected recursiveOperationIncomplete")
        } catch let SMBError.recursiveOperationIncomplete(failures) {
            XCTAssertEqual(failures.map(\.path), ["\(uploadedDirectory)\\child\\file.txt"])
            if case .nameCollision? = failures.first?.error {} else {
                XCTFail("expected nameCollision, got \(failures)")
            }
        }
        let childEntries = try await SMBee.list(host: host, port: port, credential: credential, share: share, path: "\(uploadedDirectory)\\child")
        XCTAssertEqual(childEntries.map(\.name).filter { $0 != "." && $0 != ".." }, ["file.txt"])
        let keptPayload = try await SMBee.read(
            host: host,
            port: port,
            credential: credential,
            share: share,
            path: "\(uploadedDirectory)\\child\\file.txt"
        )
        XCTAssertEqual(keptPayload, payload)
        try Data(payload).write(to: localUploadChildDirectory.appendingPathComponent("file.txt"))

        let localDownloadDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-e2e-download-dir-\(suffix)")
        defer { try? FileManager.default.removeItem(at: localDownloadDirectory) }
        try await SMBee.downloadDirectory(
            host: host,
            port: port,
            credential: credential,
            share: share,
            path: uploadedDirectory,
            localDirectory: localDownloadDirectory
        )
        XCTAssertEqual(
            try Data(contentsOf: localDownloadDirectory.appendingPathComponent("child/file.txt")),
            Data(payload)
        )
        try await SMBee.copyDirectory(
            host: host,
            port: port,
            credential: credential,
            share: share,
            fromPath: uploadedDirectory,
            toPath: copiedDirectory
        )
        let copiedDirectoryPayload = try await SMBee.read(
            host: host,
            port: port,
            credential: credential,
            share: share,
            path: "\(copiedDirectory)\\child\\file.txt"
        )
        XCTAssertEqual(copiedDirectoryPayload, payload)
        try await SMBee.delete(host: host, port: port, credential: credential, share: share, path: copiedDirectory, directory: true, recursive: true)
        try await SMBee.delete(host: host, port: port, credential: credential, share: share, path: uploadedDirectory, directory: true, recursive: true)

        try await SMBee.delete(host: host, port: port, credential: credential, share: share, path: large)
        try await SMBee.delete(host: host, port: port, credential: credential, share: share, path: directory, directory: true)
    }

    // swiftlint:disable:next function_body_length
    func testAuthenticatedPrefixReadMatchesFullReadAndPreservesSession() async throws {
        let details = try requireE2E()
        let session = try await SMBee.connect(
            host: details.host,
            port: details.port,
            credential: details.credential,
            share: details.share
        )
        let suffix = UUID().uuidString
        let filePath = "smbee-prefix-\(suffix).bin"
        let emptyPath = "smbee-prefix-\(suffix)-empty.bin"
        let directoryPath = "smbee-prefix-\(suffix)-directory"
        let payload = (0..<2_097_153).map { UInt8($0 & 0xff) }

        do {
            try await session.upload(path: filePath, data: payload)
            try await session.upload(path: emptyPath, data: [])
            try await session.makeDirectory(path: directoryPath)

            let fullRead = try await session.read(path: filePath)
            XCTAssertEqual(fullRead.count, payload.count)

            let prefixLength = UInt64(1_500_000)
            let prefix = try await session.readPrefix(path: filePath, maxLength: prefixLength)
            XCTAssertEqual(prefix, Array(fullRead.prefix(Int(prefixLength))))

            // The prefix operation must leave the same persistent session usable.
            let followUpRead = try await session.read(path: filePath)
            XCTAssertEqual(followUpRead, fullRead)
            let fileStat = try await session.stat(path: filePath)
            XCTAssertEqual(fileStat.size, UInt64(fullRead.count))
            let entries = try await session.list()
            XCTAssertTrue(entries.contains { $0.name == filePath && !$0.isDirectory })

            let oversizedPrefix = try await session.readPrefix(
                path: filePath,
                maxLength: UInt64(fullRead.count + 1)
            )
            XCTAssertEqual(oversizedPrefix, fullRead)

            let emptyPrefix = try await session.readPrefix(path: emptyPath, maxLength: 1)
            XCTAssertEqual(emptyPrefix, [])

            let streamedPrefix = PrefixReadAccumulator()
            try await session.withPrefixReadStream(path: filePath, maxLength: prefixLength) { chunk in
                await streamedPrefix.append(chunk)
            }
            let streamedBytes = await streamedPrefix.bytes
            XCTAssertEqual(streamedBytes, prefix)

            do {
                _ = try await session.readPrefix(path: directoryPath, maxLength: 1)
                XCTFail("readPrefix should fail when the path is a directory")
            } catch {
                // The directory:false CREATE must reject the directory before READ.
            }

            try await session.delete(path: filePath)
            try await session.delete(path: emptyPath)
            try await session.delete(path: directoryPath, directory: true)
            await session.close()
        } catch {
            try? await session.delete(path: filePath)
            try? await session.delete(path: emptyPath)
            try? await session.delete(path: directoryPath, directory: true, recursive: true)
            await session.close()
            throw error
        }
    }

    /// This full-file test is not run in CI. Since issue 075 (Linux CCM via swift-crypto)
    /// it finishes in ~38 s on a local Linux arm64 client against the encrypted Samba
    /// container (2026-10-01); before that it extrapolated to ~3.8 hours. Restoring it as a
    /// CI job was left undecided (it adds a ~4.3 GB transfer to every run). PR/push E2E covers
    /// the boundary crossing with `testReadRangesAround4GiBBoundary`; set
    /// `SMBEE_E2E_LARGE=1` for an explicit full read.
    func testReadStreamCountsFileLargerThan4GiB() async throws {
        let environment = ProcessInfo.processInfo.environment
        let target = try requireE2E()
        guard environment["SMBEE_E2E_LARGE"] == "1" else {
            throw XCTSkip("Set SMBEE_E2E_LARGE=1 to run the >4GiB read-stream E2E test")
        }

        let host = target.host
        let port = target.port
        let username = target.username
        let password = target.password
        let share = target.share
        let path = environment["SMBEE_E2E_LARGE_PATH"] ?? "large-4gib-plus.bin"
        let credential = SMBCredential(username: username, password: password)

        // The sparse fixture (4296998912 bytes) is created automatically by
        // bin/e2e/container-samba.sh and test/e2e/start-samba-ci.sh; nothing is
        // stored in git and creating it writes almost no data (sparse). Note that
        // running this full read still makes the server read, encrypt, and send
        // ~4.3 GB, which is why it stays opt-in.
        //
        // This test validates that the streaming read path keeps offsets and
        // lengths on the UInt64 route while crossing the 4GiB boundary. It only
        // keeps a running byte count, never the full file contents in memory.
        let stat = try await SMBee.stat(host: host, port: port, credential: credential, share: share, path: path)
        XCTAssertFalse(stat.isDirectory)
        XCTAssertGreaterThan(stat.size, UInt64(UInt32.max))

        let accumulator = LargeReadAccumulator()
        try await SMBee.withReadStream(
            host: host,
            port: port,
            credential: credential,
            share: share,
            path: path
        ) { chunk in
            XCTAssertFalse(chunk.isEmpty)
            await accumulator.record(byteCount: chunk.count)
        }

        let total = await accumulator.total
        XCTAssertEqual(total, stat.size)
    }

    /// Uses a 2 MiB range instead of a full-file read so every PR/push run stays cheap (the
    /// full read moves ~4.3 GB). Starting 64 KiB before `UInt32.max` makes
    /// the stream cursor and later READ offsets cross it, and the non-zero sentinel placed
    /// after the boundary proves those offsets were not truncated to UInt32 (an offset wrap
    /// into the all-zero sparse region would otherwise return identical bytes).
    func testReadRangesAround4GiBBoundary() async throws {
        let environment = ProcessInfo.processInfo.environment
        let target = try requireE2E()

        let host = target.host
        let port = target.port
        let username = target.username
        let password = target.password
        let share = target.share
        let defaultLargePath = "large-4gib-plus.bin"
        let path = environment["SMBEE_E2E_LARGE_PATH"] ?? defaultLargePath
        let credential = SMBCredential(username: username, password: password)
        let boundary = UInt64(UInt32.max)
        // Keep these sentinel offsets and bytes in sync with test/e2e/container-init.sh.
        // Keep these Swift-side literals handwritten and independent from the producer so
        // the test retains an independent oracle; do not derive them from that script.
        // Both fixture sentinels share the same 4,096-byte length.
        // Fixture contract: the file must be all-zero sparse EXCEPT the two sentinel
        // windows below. A fixture supplied via SMBEE_E2E_LARGE_PATH must satisfy the
        // same contract (an all-zero file cannot prove READ offsets were not truncated).
        let sentinelOffset: UInt64 = 4_295_016_448
        let sentinelByte: UInt8 = 0xA5
        let sentinel2Offset: UInt64 = 4_295_954_432
        let sentinel2Byte: UInt8 = 0x5A
        let sentinelLength: UInt64 = 4_096
        let ranges = [
            SMBReadRange(offset: boundary - 64 * 1024, length: 64 * 1024),
            SMBReadRange(offset: boundary, length: 1),
            SMBReadRange(
                offset: boundary + 1,
                length: sentinelOffset - (boundary + 1)
            )
        ]

        let stat = try await SMBee.stat(
            host: host, port: port, credential: credential, share: share, path: path
        )
        // Exact size is only contractual for the fixture created by
        // test/e2e/container-init.sh; a caller-supplied fixture only has to satisfy
        // the sparse/sentinel contract documented above. Keyed on the resolved path,
        // not on SMBEE_E2E_LARGE_PATH being unset: passing the default name through
        // that variable must not opt out of the size check.
        if path == defaultLargePath {
            XCTAssertEqual(
                stat.size,
                4_296_998_912,
                "default fixture size drifted from test/e2e/container-init.sh (truncate -s)"
            )
        }
        XCTAssertGreaterThanOrEqual(stat.size, boundary + 1)
        for range in ranges {
            let data = try await SMBee.read(
                host: host, port: port, credential: credential, share: share,
                path: path, range: range
            )
            XCTAssertEqual(data.count, Int(range.length))
            XCTAssertTrue(data.allSatisfy { $0 == 0 }, "unwritten sparse range was not zero-filled")
        }

        let sentinel = try await SMBee.read(
            host: host, port: port, credential: credential, share: share,
            path: path, range: SMBReadRange(offset: sentinelOffset, length: sentinelLength)
        )
        XCTAssertEqual(sentinel.count, Int(sentinelLength))
        XCTAssertTrue(
            sentinel.allSatisfy { $0 == sentinelByte },
            "sentinel read did not return the fixture bytes after the 4GiB boundary"
        )

        let sentinel2 = try await SMBee.read(
            host: host, port: port, credential: credential, share: share,
            path: path, range: SMBReadRange(offset: sentinel2Offset, length: sentinelLength)
        )
        XCTAssertEqual(sentinel2.count, Int(sentinelLength))
        XCTAssertTrue(
            sentinel2.allSatisfy { $0 == sentinel2Byte },
            "second sentinel read did not return the fixture bytes after the 4GiB boundary"
        )

        let crossingRange = SMBReadRange(offset: boundary - 64 * 1024, length: 2 * 1024 * 1024)
        XCTAssertTrue(
            crossingRange.offset <= sentinelOffset
                && crossingRange.offset + crossingRange.length >= sentinelOffset + sentinelLength,
            "crossing range must contain the complete sentinel"
        )
        XCTAssertTrue(
            crossingRange.offset <= sentinel2Offset
                && crossingRange.offset + crossingRange.length >= sentinel2Offset + sentinelLength,
            "crossing range must contain the complete second sentinel"
        )
        XCTAssertGreaterThanOrEqual(stat.size, crossingRange.offset + crossingRange.length)
        let crossingRead = LargeReadAccumulator()
        try await SMBee.withReadStream(
            host: host,
            port: port,
            credential: credential,
            share: share,
            path: path,
            range: crossingRange
        ) { chunk in
            XCTAssertFalse(chunk.isEmpty)
            await crossingRead.record(chunk)
        }
        let crossingTotal = await crossingRead.total
        let crossingChunkCount = await crossingRead.chunkCount
        let crossingBytes = await crossingRead.bytes
        XCTAssertEqual(crossingTotal, crossingRange.length)
        XCTAssertGreaterThanOrEqual(crossingChunkCount, 2)
        // 約1MiB chunk 前提（local read cap）。READ length が 64KiB へ縮退する回帰は
        // 32 chunk になるため 16 で検出できる。credit 縮小や小さめの negotiated
        // maxReadSize（例: 256KiB → 9 chunk）による正常な分割は許容する上限。
        XCTAssertLessThanOrEqual(crossingChunkCount, 16)
        XCTAssertTrue(
            crossingBytes.enumerated().allSatisfy { index, byte in
                let offset = crossingRange.offset + UInt64(index)
                let isSentinel = offset >= sentinelOffset
                    && offset < sentinelOffset + sentinelLength
                let isSentinel2 = offset >= sentinel2Offset
                    && offset < sentinel2Offset + sentinelLength
                let expectedByte = isSentinel ? sentinelByte : (isSentinel2 ? sentinel2Byte : 0)
                return byte == expectedByte
            },
            "crossing read did not match the sparse zero regions and non-zero sentinels"
        )
    }

    func testChangeNotifyReceivesFileCreation() async throws {
        let target = try requireE2E()

        let host = target.host
        let port = target.port
        let username = target.username
        let password = target.password
        let share = target.share
        let credential = SMBCredential(username: username, password: password)
        let directory = "smbee-e2e-watch-\(UUID().uuidString)"
        let watchedFile = "created.txt"

        try await SMBee.makeDirectory(host: host, port: port, credential: credential, share: share, path: directory)

        let accumulator = DirectoryNameAccumulator()
        let watcher = Task {
            try await SMBee.withChangeNotifications(
                host: host,
                port: port,
                credential: credential,
                share: share,
                path: directory
            ) { event in
                if case .changes(let changes) = event {
                    for change in changes {
                        await accumulator.record(change.name)
                    }
                }
            }
        }

        // Let the watcher subscribe (CHANGE_NOTIFY must be registered before the create).
        try await Task.sleep(nanoseconds: 1_500_000_000)
        try await SMBee.upload(
            host: host,
            port: port,
            credential: credential,
            share: share,
            path: "\(directory)\\\(watchedFile)",
            data: Array("watch me\n".utf8)
        )

        // Bounded wait for the ADDED notification (do not block indefinitely).
        var observed = false
        for _ in 0..<40 {
            if await accumulator.contains(watchedFile) {
                observed = true
                break
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        watcher.cancel()

        // A watcher that failed (Samba refuses an oversized CHANGE_NOTIFY, issue 179) would otherwise only show up
        // as a missing notification.
        if !observed, case .failure(let error) = await watcher.result, !(error is CancellationError) {
            XCTFail("the change watcher failed: \(error)")
        }
        XCTAssertTrue(observed, "expected a CHANGE_NOTIFY notification for \(watchedFile)")
    }

    /// The recursive delete takes the target's kind from Samba, not from `directory` (issue 158). This also pins the
    /// statuses the unit scripts use: FILE_IS_A_DIRECTORY for a directory opened as a file and NOT_A_DIRECTORY for a file
    /// opened as a directory.
    func testRecursiveDeleteTakesTheTargetKindFromTheServer() async throws {
        let target = try requireE2EProfile("smb302-encrypted-required")
        let session = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        let root = "smbee-e2e-delete-kind-\(UUID().uuidString)"
        try await session.makeDirectory(path: root)
        try await session.makeDirectory(path: "\(root)\\dir")
        try await session.makeDirectory(path: "\(root)\\dir\\sub")
        try await session.upload(path: "\(root)\\dir\\sub\\child.txt", data: Array("child\n".utf8))
        try await session.upload(path: "\(root)\\file.txt", data: Array("file\n".utf8))

        do {
            _ = try await session.read(path: "\(root)\\dir")
            XCTFail("expected FILE_IS_A_DIRECTORY for a directory opened as a file")
        } catch SMBError.fileIsADirectory {}
        do {
            _ = try await session.list(path: "\(root)\\file.txt")
            XCTFail("expected NOT_A_DIRECTORY for a file opened as a directory")
        } catch SMBError.notADirectory {}

        let planned = RecursiveActionRecorder()
        try await session.delete(path: "\(root)\\dir", recursive: true, dryRun: true) { planned.append($0) }
        XCTAssertEqual(planned.actions.map(\.path), ["\(root)\\dir\\sub\\child.txt", "\(root)\\dir\\sub", "\(root)\\dir"])
        let untouched = try await session.stat(path: "\(root)\\dir\\sub\\child.txt")
        XCTAssertEqual(untouched.size, 6)
        do {
            try await session.delete(path: "\(root)\\missing", recursive: true, dryRun: true)
            XCTFail("expected the dry run's listing open to report a missing path")
        } catch SMBError.notFound {}

        try await session.delete(path: "\(root)\\dir", recursive: true)
        try await session.delete(path: "\(root)\\file.txt", directory: true, recursive: true)
        let remaining = try await session.list(path: root).map(\.name).filter { $0 != "." && $0 != ".." }
        XCTAssertEqual(remaining, [])

        try await session.delete(path: root, directory: true)
        await session.close()
    }

    /// Samba grants a delete-on-close open of a directory that is not empty and closes it with success without deleting it;
    /// the delete disposition is what reports DIRECTORY_NOT_EMPTY (issue 249).
    func testDeleteWithoutRecursionRefusesADirectoryThatIsNotEmpty() async throws {
        let target = try requireE2EProfile("smb302-encrypted-required", "smb311-signing-required")
        let session = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        let root = "smbee-e2e-delete-not-empty-\(UUID().uuidString)"
        try await session.makeDirectory(path: root)
        try await session.makeDirectory(path: "\(root)\\sub")
        try await session.upload(path: "\(root)\\sub\\child.txt", data: Array("child\n".utf8))
        try await session.makeDirectory(path: "\(root)\\empty")
        do {
            try await assertNonRecursiveDeleteRefusesNotEmpty(session, root: root)
        } catch {
            try? await session.delete(path: root, recursive: true)
            await session.close()
            throw error
        }
        try await session.delete(path: root, recursive: true)
        await session.close()
    }

    private func assertNonRecursiveDeleteRefusesNotEmpty(_ session: SMBClientSession, root: String) async throws {
        for (label, path, directory) in [("as a directory", root, true), ("as a file", root, false), ("a nested one", "\(root)\\sub", true)] {
            do {
                try await session.delete(path: path, directory: directory)
                XCTFail("expected directoryNotEmpty deleting \(label)")
            } catch SMBError.directoryNotEmpty {}
        }
        let kept = try await session.stat(path: "\(root)\\sub\\child.txt")
        XCTAssertEqual(kept.size, 6)

        try await session.delete(path: "\(root)\\empty", directory: true)
        do {
            _ = try await session.stat(path: "\(root)\\empty")
            XCTFail("expected the empty directory to be gone")
        } catch SMBError.notFound {}
    }

    /// The resume compares the bytes already on the server with pipelined READs (issue 204): a matching prefix resumes,
    /// and one changed byte refuses it, in the first chunk and in the last.
    func testUploadResumeComparesTheRemotePrefixAgainstRealServer() async throws {
        let target = try requireE2EProfile("smb302-encrypted-required")
        let session = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        let root = "smbee-e2e-resume-\(UUID().uuidString)"
        try await session.makeDirectory(path: root)
        let path = "\(root)\\file.bin"
        var state: UInt64 = 0x9e37_79b9_7f4a_7c15
        let full = (0..<(4 * 1_048_576 + 17)).map { _ -> UInt8 in
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return UInt8(truncatingIfNeeded: state)
        }
        let prefixLength = 3 * 1_048_576 + 5
        let localURL = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-e2e-resume-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: localURL) }
        try Data(full).write(to: localURL)

        try await session.upload(path: path, data: Array(full.prefix(prefixLength)))
        try await session.upload(path: path, fileURL: localURL, overwrite: false, resume: true)
        let resumed = try await session.read(path: path)
        XCTAssertEqual(resumed.count, full.count)
        XCTAssertTrue(resumed == full, "the resumed upload does not match the local file")

        for changedOffset in [1_000, prefixLength - 1] {
            var changed = full
            changed[changedOffset] ^= 0xff
            try await session.upload(path: path, data: Array(changed.prefix(prefixLength)))
            do {
                try await session.upload(path: path, fileURL: localURL, overwrite: false, resume: true)
                XCTFail("expected the byte changed at \(changedOffset) to refuse the resume")
            } catch SMBCodecError.invalidValue(let message) {
                XCTAssertEqual(message, "remote upload resume prefix does not match local source")
            }
        }

        try await session.delete(path: root, directory: true, recursive: true)
        await session.close()
    }

    /// The CREATE response carries the same sizes, times and attributes as a QUERY_INFO of the handle (issue 202). The
    /// last access time is printed rather than compared: a server may update it on the open.
    func testCreateResponseReportsTheSameStatAsQueryInfo() async throws {
        let target = try requireE2EProfile("smb302-encrypted-required", "smb311-signing-required")
        let session = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        let root = "smbee-e2e-create-stat-\(UUID().uuidString)"
        try await session.makeDirectory(path: root)
        let file = "\(root)\\file.bin"
        try await session.upload(path: file, data: Array(repeating: 0x5A, count: 70_001))
        let empty = "\(root)\\empty.bin"
        try await session.upload(path: empty, data: [])

        for (path, directory) in [(file, false), (empty, false), (root, true)] {
            let stats = try await session.createAndQueryInfoStatsForTesting(path: path, directory: directory)
            print("E2E-CREATE-STAT \(path) create=\(stats.create) queryInfo=\(stats.queryInfo)")
            var create = stats.create
            var queried = stats.queryInfo
            create.lastAccessTime = nil
            queried.lastAccessTime = nil
            XCTAssertEqual(create, queried, path)
        }

        try await session.delete(path: root, directory: true, recursive: true)
        await session.close()
    }

    /// The server copies the data itself: neither direction of the connection carries it (issue 320). The size takes more
    /// than one COPYCHUNK request (16 MiB each) and ends in a partial chunk.
    func testCopyRunsOnTheServer() async throws {
        let target = try requireE2EProfile("smb302-encrypted-required")
        let counter = TransportCounter()
        let session = try await SMBClient.connect(
            host: target.host, port: target.port, share: target.share, credential: target.credential,
            makeTransport: { CountingTransport(inner: POSIXSocketTransport(), counter: counter) }
        )
        let root = "smbee-e2e-copy-server-side-\(UUID().uuidString)"
        try await session.makeDirectory(path: root)
        let payload = (0..<(17 * 1_048_576 + 5)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ ($0 >> 12)) }
        try await session.upload(path: "\(root)\\source.bin", data: payload)

        let before = counter.snapshot()
        try await session.copy(fromPath: "\(root)\\source.bin", toPath: "\(root)\\copy.bin")
        let after = counter.snapshot()
        XCTAssertLessThan(after.sentBytes - before.sentBytes, 1_048_576, "bytes sent during the copy")
        XCTAssertLessThan(after.receivedBytes - before.receivedBytes, 1_048_576, "bytes received during the copy")
        let copied = try await session.read(path: "\(root)\\copy.bin")
        XCTAssertTrue(copied == payload, "the copy has the source's \(payload.count) bytes (got \(copied.count))")

        try await session.delete(path: root, directory: true, recursive: true)
        await session.close()
    }

    /// Before issue 159 an overwriting copy onto the same file (or onto a name that Samba matches case-insensitively)
    /// truncated the source to zero length and then failed with "short SMB copy".
    func testOverwritingCopyOntoTheSourceIsRefusedAndKeepsTheSource() async throws {
        let target = try requireE2EProfile("smb302-encrypted-required")
        let session = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        let root = "smbee-e2e-copy-self-\(UUID().uuidString)"
        let payload = Array("copy onto itself\n".utf8)
        try await session.makeDirectory(path: root)
        let sourcePath = "\(root)\\source.txt"
        try await session.upload(path: sourcePath, data: payload)

        for destination in [sourcePath, "\(root)\\SOURCE.TXT"] {
            do {
                try await session.copy(fromPath: sourcePath, toPath: destination, overwrite: true)
                XCTFail("expected the copy onto \(destination) to be refused")
            } catch SMBCodecError.invalidValue(let message) {
                XCTAssertEqual(message, "copy destination is the source file", destination)
            }
            let source = try await session.read(path: sourcePath)
            XCTAssertEqual(source, payload, "source after the copy onto \(destination)")
        }
        // Without overwrite the server's name collision stops the copy before anything is written.
        do {
            try await session.copy(fromPath: sourcePath, toPath: sourcePath, overwrite: false)
            XCTFail("expected a name collision without overwrite")
        } catch SMBError.nameCollision {}
        let source = try await session.read(path: sourcePath)
        XCTAssertEqual(source, payload, "source after the copy onto itself without overwrite")

        try await session.delete(path: root, directory: true, recursive: true)
        await session.close()
    }

    /// Before issue 250 copying `R\\b` into `R` with overwrite wrote `R\\b\\b\\*` over the unread `R\\b\\*` when the listing
    /// returned the inner `b` first (measured on Samba), and every outer file was lost.
    func testCopyIntoAnAncestorIsRefusedWhenTheSourceContainsItsOwnNameAndKeepsTheSource() async throws {
        let target = try requireE2EProfile("smb302-encrypted-required")
        let session = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        let root = "smbee-e2e-copy-ancestor-\(UUID().uuidString)"
        try await session.makeDirectory(path: root)
        try await session.makeDirectory(path: "\(root)\\b")
        try await session.makeDirectory(path: "\(root)\\b\\b")
        let files = [
            "\(root)\\b\\a.txt": "outer-a", "\(root)\\b\\z.txt": "outer-z",
            "\(root)\\b\\b\\a.txt": "inner-a", "\(root)\\b\\b\\z.txt": "inner-z"
        ]
        for (path, text) in files {
            try await session.upload(path: path, data: Array(text.utf8))
        }

        do {
            try await session.copyDirectory(fromPath: "\(root)\\b", toPath: root, overwrite: true)
            XCTFail("expected the copy into the ancestor to be refused")
        } catch SMBError.invalidRecursion {}
        for (path, text) in files {
            let contents = try await session.read(path: path)
            XCTAssertEqual(String(bytes: contents, encoding: .utf8), text, path)
        }
        let rootNames = try await session.list(path: root).map(\.name).filter { $0 != "." && $0 != ".." }
        XCTAssertEqual(rootNames, ["b"], "nothing was copied into the ancestor")

        // A source without its own name inside still flattens into the ancestor.
        try await session.delete(path: "\(root)\\b\\b", directory: true, recursive: true)
        try await session.copyDirectory(fromPath: "\(root)\\b", toPath: root, overwrite: true)
        let flattened = try await session.read(path: "\(root)\\a.txt")
        XCTAssertEqual(String(bytes: flattened, encoding: .utf8), "outer-a")
        let source = try await session.read(path: "\(root)\\b\\a.txt")
        XCTAssertEqual(String(bytes: source, encoding: .utf8), "outer-a")

        try await session.delete(path: root, directory: true, recursive: true)
        await session.close()
    }

    /// The server negotiates MaxTransactSize = 32 KiB (`smb2 max trans = 32768`). Samba refuses a larger output buffer
    /// with INVALID_PARAMETER, so listing, stat, the security query and a change watch all have to fit it (issue 179).
    func testOperationsFitASmallNegotiatedMaxTransactSize() async throws {
        let target = try requireE2EProfile("smb302-max-trans-32k")
        let session = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        let directory = "smbee-e2e-max-trans-\(UUID().uuidString)"
        try await session.makeDirectory(path: directory)
        try await session.upload(path: "\(directory)\\first.txt", data: Array("first\n".utf8))

        let names = try await session.list(path: directory).map(\.name).filter { $0 != "." && $0 != ".." }
        XCTAssertEqual(names, ["first.txt"])
        let stat = try await session.stat(path: "\(directory)\\first.txt")
        XCTAssertEqual(stat.size, 6)
        _ = try await session.securityInfo(path: "\(directory)\\first.txt")
        _ = try await session.volumeInfo()
        // IOCTL is not capped (`SMBSession.ioctl`): Samba answers a 64 KiB FSCTL_QUERY_ALLOCATED_RANGES under this limit.
        _ = try await session.allocatedRanges(path: "\(directory)\\first.txt", length: 6)

        // With 100-character names one 32 KiB QUERY_DIRECTORY page holds about 100 entries, so 250 files take several
        // pages and exercise the resume path with the smaller page size.
        let manyNames = (0..<250).map { String(format: "%03d-", $0) + String(repeating: "n", count: 96) }
        for name in manyNames {
            try await session.upload(path: "\(directory)\\\(name)", data: [])
        }
        let listed = try await session.list(path: directory).map(\.name).filter { $0 != "." && $0 != ".." }
        XCTAssertEqual(Set(listed), Set(manyNames + ["first.txt"]))
        XCTAssertEqual(listed.count, manyNames.count + 1)

        let accumulator = DirectoryNameAccumulator()
        let watcher = Task {
            try await session.withChangeNotifications(path: directory) { event in
                if case .changes(let changes) = event {
                    for change in changes {
                        await accumulator.record(change.name)
                    }
                }
            }
        }
        // Let the watcher subscribe (CHANGE_NOTIFY must be registered before the create).
        try await Task.sleep(nanoseconds: 1_500_000_000)
        try await session.upload(path: "\(directory)\\second.txt", data: Array("second\n".utf8))
        var observed = false
        for _ in 0..<40 {
            if await accumulator.contains("second.txt") {
                observed = true
                break
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        watcher.cancel()
        if !observed, case .failure(let error) = await watcher.result, !(error is CancellationError) {
            XCTFail("the change watcher failed: \(error)")
        }
        XCTAssertTrue(observed, "expected a CHANGE_NOTIFY notification for second.txt")

        try await session.delete(path: directory, directory: true, recursive: true)
        await session.close()
    }

    func testSparseFileZeroRangeAndAllocatedRanges() async throws {
        let target = try requireE2E()

        let host = target.host
        let port = target.port
        let username = target.username
        let password = target.password
        let share = target.share
        let credential = SMBCredential(username: username, password: password)
        let path = "smbee-e2e-sparse-\(UUID().uuidString).bin"

        // 256 KiB of non-zero data so a punched hole is observable in the allocated ranges.
        try await SMBee.upload(
            host: host, port: port, credential: credential, share: share,
            path: path, data: Array(repeating: 0xCD, count: 256 * 1024)
        )
        let session = try await SMBee.connect(host: host, port: port, credential: credential, share: share)
        do {
            // Sparse FSCTLs are filesystem-dependent: a backend without them answers STATUS_INVALID_DEVICE_REQUEST or
            // STATUS_NOT_SUPPORTED, which skips. Every other status fails: `SMBErrorMapper` maps any status it does not
            // know to `.unsupported`, so an FSCTL encoding the server rejects (STATUS_INVALID_PARAMETER) is not a skip (issue 199).
            do {
                try await session.setSparse(path: path)
                try await session.zeroRange(path: path, offset: 64 * 1024, length: 64 * 1024)
                let ranges = try await session.allocatedRanges(path: path, length: 256 * 1024)
                // The CI profile's backend reports the punched hole exactly (issue 199), so a zeroRange that zeroes
                // another range or nothing, or an allocatedRanges that misreads the ranges, changes this list.
                let expected: [[UInt64]] = [[0, 64 * 1024], [128 * 1024, 128 * 1024]]
                XCTAssertEqual(
                    ranges.map { [$0.offset, $0.length] },
                    expected,
                    "the punched region [64 KiB, 128 KiB) is a hole"
                )
            } catch let SMBError.unsupported(status, operation)
                where status == SMB2Status.invalidDeviceRequest || status == SMB2Status.notSupported {
                throw XCTSkip("server filesystem does not support sparse FSCTLs (\(operation) status 0x\(String(status, radix: 16)))")
            }
            await session.close()
        } catch {
            await session.close()
            try? await SMBee.delete(host: host, port: port, credential: credential, share: share, path: path)
            throw error
        }
        try await SMBee.delete(host: host, port: port, credential: credential, share: share, path: path)
    }

    /// More ranges than one 64 KiB answer holds (4096). Samba answers STATUS_BUFFER_TOO_SMALL for the whole file, which the
    /// query splits (issue 176); before, the caller got `unsupported`. Punching the 4200 holes takes about 13 seconds.
    func testAllocatedRangesReturnsEveryRangeOfAHeavilyFragmentedFile() async throws {
        let target = try requireE2EProfile("smb302-encrypted-required")
        let session = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        let path = "smbee-e2e-fragmented-\(UUID().uuidString).bin"
        let block: UInt64 = 4096
        let pairs: UInt64 = 4200
        try await session.upload(path: path, data: Array(repeating: 0xCD, count: Int(pairs * 2 * block)))
        try await session.setSparse(path: path)
        for index in 0..<pairs {
            try await session.zeroRange(path: path, offset: index * 2 * block + block, length: block)
        }

        let ranges = try await session.allocatedRanges(path: path, length: pairs * 2 * block)

        XCTAssertEqual(ranges.count, Int(pairs))
        XCTAssertEqual(ranges, (0..<pairs).map { SMBAllocatedRange(offset: $0 * 2 * block, length: block) })
        try await session.delete(path: path)
        await session.close()
    }

    /// The allocated-ranges query only reads, so it works where the caller cannot write (issue 177). The `[readonly]` share
    /// of the smb302-encrypted-required profile serves the same directory as `[public]` with `read only = yes`.
    func testAllocatedRangesWorksOnAReadOnlyShare() async throws {
        let environment = ProcessInfo.processInfo.environment
        let target = try requireE2E()
        guard (environment["SMBEE_E2E_PROFILE"] ?? "smb302-encrypted-required") == "smb302-encrypted-required" else {
            throw XCTSkip("Only the smb302-encrypted-required profile has the [readonly] share")
        }
        let host = target.host
        let port = target.port
        let credential = SMBCredential(
            username: target.username,
            password: target.password
        )
        let path = "smbee-e2e-readonly-ranges-\(UUID().uuidString).bin"
        try await SMBee.upload(
            host: host, port: port, credential: credential, share: "public",
            path: path, data: Array(repeating: 0xCD, count: 64 * 1024)
        )
        let session = try await SMBee.connect(host: host, port: port, credential: credential, share: "readonly")
        do {
            // The share really refuses write access: the write-access open of setSparse fails there.
            do {
                try await session.setSparse(path: path)
                XCTFail("setSparse on the [readonly] share unexpectedly succeeded")
            } catch SMBError.accessDenied {}
            do {
                let ranges = try await session.allocatedRanges(path: path, length: 64 * 1024)
                XCTAssertFalse(ranges.isEmpty, "a fully written file reports allocated data")
            } catch SMBError.unsupported {
                throw XCTSkip("server filesystem does not support FSCTL_QUERY_ALLOCATED_RANGES")
            }
            await session.close()
        } catch {
            await session.close()
            try? await SMBee.delete(host: host, port: port, credential: credential, share: "public", path: path)
            throw error
        }
        try await SMBee.delete(host: host, port: port, credential: credential, share: "public", path: path)
    }

    /// When the holder's session goes away inside a `withFileLock` body, the server drops the lock and the body's result is
    /// not returned (issue 209). Measured on Samba: after `close()` (TREE_DISCONNECT, LOGOFF) and after a dropped connection
    /// (the old transport closed with no TREE_DISCONNECT) another session takes the range within the polling bound.
    func testLockIsReleasedWhenTheHolderSessionGoesAwayInsideTheBody() async throws {
        let target = try requireE2EProfile("smb302-encrypted-required")
        let path = "smbee-e2e-lock-lost-\(UUID().uuidString).bin"
        try await SMBee.upload(host: target.host, port: target.port, credential: target.credential, share: target.share,
                               path: path, data: Array(repeating: 0xAB, count: 256))
        let contender = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)

        for dropsConnection in [false, true] {
            let label = dropsConnection ? "dropped connection" : "close()"
            let holder = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
            do {
                _ = try await holder.withFileLock(path: path, offset: 0, length: 128) { () async throws -> Bool in
                    do {
                        _ = try await contender.withFileLock(path: path, offset: 0, length: 128) { true }
                        XCTFail("\(label): the range must be locked before the holder goes away")
                    } catch SMBError.lockConflict {}
                    if dropsConnection {
                        try await holder.reconnectForTesting(onRequest: {})
                    } else {
                        await holder.close()
                    }
                    let start = ContinuousClock.now
                    var attempts = 0
                    while true {
                        attempts += 1
                        do {
                            _ = try await contender.withFileLock(path: path, offset: 0, length: 128) { true }
                            break
                        } catch SMBError.lockConflict where attempts < 100 {
                            try await Task.sleep(for: .milliseconds(100)) // sleep-ok: polling interval for the server's release
                        }
                    }
                    print("E2E-LOCK-RELEASE \(label): taken on attempt \(attempts) after \(ContinuousClock.now - start)")
                    return true
                }
                XCTFail("\(label): the body's result must not be returned once the lock may be lost")
            } catch SMBError.cleanupFailed {}
            await holder.close()
        }

        await contender.close()
        try await SMBee.delete(host: target.host, port: target.port, credential: target.credential, share: target.share, path: path)
    }

    func testByteRangeLockConflictAcrossSessions() async throws {
        let target = try requireE2E()

        let host = target.host
        let port = target.port
        let username = target.username
        let password = target.password
        let share = target.share
        let credential = SMBCredential(username: username, password: password)
        let path = "smbee-e2e-lock-\(UUID().uuidString).bin"

        try await SMBee.upload(
            host: host,
            port: port,
            credential: credential,
            share: share,
            path: path,
            data: Array(repeating: 0xAB, count: 256)
        )
        addTeardownBlock {
            try? await SMBee.delete(host: host, port: port, credential: credential, share: share, path: path)
        }

        let holder = try await SMBee.connect(host: host, port: port, credential: credential, share: share)
        let contender = try await SMBee.connect(host: host, port: port, credential: credential, share: share)
        do {
            try await holder.withFileLock(path: path, offset: 0, length: 128) {
                // Exclusive lock held: a second session must fail immediately on the same range.
                do {
                    _ = try await contender.withFileLock(path: path, offset: 0, length: 128) { true }
                    XCTFail("expected SMBError.lockConflict while the range is exclusively locked")
                } catch let error as SMBError {
                    guard case .lockConflict = error else {
                        XCTFail("expected lockConflict, got \(error)")
                        return
                    }
                }
                // A non-overlapping range must still be lockable.
                let disjoint = try await contender.withFileLock(path: path, offset: 128, length: 64) { true }
                XCTAssertTrue(disjoint)
            }
            // After release the same range must be lockable again.
            let relocked = try await contender.withFileLock(path: path, offset: 0, length: 128) { true }
            XCTAssertTrue(relocked)
        } catch {
            await holder.close()
            await contender.close()
            throw error
        }
        await holder.close()
        await contender.close()
        try await SMBee.delete(host: host, port: port, credential: credential, share: share, path: path)
    }

    func testCancelledChangeNotifyCompletesWithinDeadline() async throws {
        let details = try requireE2E()
        let (host, port, credential, share) = (details.host, details.port, details.credential, details.share)
        let session = try await awaitWithTimeout {
            try await SMBee.connect(host: host, port: port, credential: credential, share: share)
        }

        let watcher = Task {
            try await session.withChangeNotifications(path: "") { _ in }
        }
        // Give the server enough time to register the long-poll request.
        try await Task.sleep(for: .milliseconds(250))
        watcher.cancel()

        do {
            _ = try await awaitWithTimeout { try await watcher.value }
            XCTFail("cancelled CHANGE_NOTIFY unexpectedly completed successfully")
        } catch is SMBIssue102WaitTimeout {
            XCTFail("cancelled CHANGE_NOTIFY did not complete before the deadline")
        } catch {
            // CancellationError (or the transport's cancellation-equivalent) is expected.
        }

        do {
            _ = try await awaitWithTimeout { try await session.list() }
        } catch {
            XCTFail("session.list after cancelled CHANGE_NOTIFY failed: \(error)")
        }
        await session.close()
    }

    /// Issue 192: `atomicReplace` writes beside the destination and renames over it, and a failure never leaves a partly
    /// written file — neither the temporary file nor, without `atomicReplace`, a destination the upload created.
    func testAtomicReplaceAndFailedUploadCleanupAgainstRealServer() async throws {
        let target = try requireE2EProfile("smb302-encrypted-required")
        let session = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        let root = "smbee-e2e-atomic-\(UUID().uuidString)"
        try await session.makeDirectory(path: root)
        let scenario: Result<Void, Error>
        do {
            try await atomicReplaceScenario(session: session, target: target, root: root)
            scenario = .success(())
        } catch {
            scenario = .failure(error)
        }
        await session.close()
        // A fresh connection: the cancelled uploads may have closed the first one.
        let cleanup = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        try await cleanup.delete(path: root, directory: true, recursive: true)
        await cleanup.close()
        try scenario.get()
    }

    private func atomicReplaceScenario(session: SMBClientSession, target: SMBE2ETarget, root: String) async throws {
        let destination = "\(root)\\destination.txt"
        let original = Array("the original, longer contents\n".utf8)
        try await session.upload(path: destination, data: original)
        let names: @Sendable () async throws -> [String] = { try await Self.e2eNames(session, root) }

        let replacement = Array("replaced\n".utf8)
        try await session.upload(path: destination, data: replacement, atomicReplace: true)
        let observed1 = try await session.read(path: destination)
        XCTAssertEqual(observed1, replacement)
        let observed2 = try await names()
        XCTAssertEqual(observed2, ["destination.txt"], "the temporary file was renamed, not left beside it")

        do {
            try await session.upload(path: destination, data: original, overwrite: false, atomicReplace: true)
            XCTFail("expected a name collision without overwrite")
        } catch SMBError.nameCollision {}
        let observed3 = try await session.read(path: destination)
        XCTAssertEqual(observed3, replacement)
        let observed4 = try await names()
        XCTAssertEqual(observed4, ["destination.txt"], "the collision deleted the temporary file")

        struct SupplierFailed: Error {}
        let failingChunks: @Sendable (Int) async throws -> [UInt8] = { _ in throw SupplierFailed() }
        do {
            try await session.upload(path: destination, atomicReplace: true, totalBytes: 4, nextChunk: failingChunks)
            XCTFail("expected the supplier failure")
        } catch is SupplierFailed {}
        let observed5 = try await session.read(path: destination)
        XCTAssertEqual(observed5, replacement, "a failed atomic upload keeps the destination")
        let observed6 = try await names()
        XCTAssertEqual(observed6, ["destination.txt"])

        do {
            try await session.upload(path: "\(root)\\created.txt", totalBytes: 4, nextChunk: failingChunks)
            XCTFail("expected the supplier failure")
        } catch is SupplierFailed {}
        let observed7 = try await names()
        XCTAssertEqual(observed7, ["destination.txt"], "the destination the failed upload created was deleted again")

        let source = "\(root)\\source.txt"
        try await session.upload(path: source, data: original)
        try await session.copy(fromPath: source, toPath: destination, overwrite: true, atomicReplace: true)
        let observed8 = try await session.read(path: destination)
        XCTAssertEqual(observed8, original)
        let observed9 = try await names()
        XCTAssertEqual(observed9, ["destination.txt", "source.txt"])

        // FILE_OVERWRITE_IF on an existing file reports it overwritten, so the failure leaves the file in place.
        do {
            try await session.upload(path: destination, totalBytes: 4, nextChunk: failingChunks)
            XCTFail("expected the supplier failure")
        } catch is SupplierFailed {}
        let observed10 = try await names()
        XCTAssertEqual(observed10, ["destination.txt", "source.txt"], "a failed upload does not delete a file it overwrote")

        // Another client holds the destination open (sharing read, write and delete) while the rename replaces it. The
        // server may refuse the rename; either way the destination is whole and no temporary file is left.
        // Known contents first: the failed upload above left the destination empty, and a refused rename must keep these.
        try await session.upload(path: destination, data: original)
        let other = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
        let held = Array("written while another client had it open\n".utf8)
        let renameError: Error? = try await other.withFileLock(path: destination, offset: 0, length: 1, shared: true) {
            do {
                try await session.upload(path: destination, data: held, atomicReplace: true)
                return nil
            } catch {
                return error
            }
        }
        await other.close()
        print("E2E issue 192: atomic rename over a destination another client holds open: \(renameError.map { "\($0)" } ?? "succeeded")")
        let observed11 = try await session.read(path: destination)
        XCTAssertEqual(observed11, renameError == nil ? held : original, "the destination is either the new contents or untouched")
        let observed12 = try await names()
        XCTAssertEqual(observed12, ["destination.txt", "source.txt"])

        // A cancelled atomic upload deletes its temporary file. Cancelling can close the connection, which leaves the
        // cleanup nothing to send on: then a fresh connection records what was left and removes it for the next case.
        let large = Array(repeating: UInt8(0x5A), count: 8 * 1024 * 1024)
        let kept = ["destination.txt", "source.txt"]
        var current = session
        var opened: [SMBClientSession] = []
        for (name, atomic) in [("cancelled-atomic.bin", true), ("cancelled-created.bin", false)] {
            let uploader = current
            let upload = Task { try await uploader.upload(path: "\(root)\\\(name)", data: large, atomicReplace: atomic) }
            try await Task.sleep(for: .milliseconds(100))
            upload.cancel()
            switch try await awaitWithTimeout(operation: { await upload.result }) {
            case .success:
                print("E2E issue 192: upload \(name) finished before the cancellation reached it")
                try await uploader.delete(path: "\(root)\\\(name)")
                continue
            case .failure(let error):
                XCTAssertTrue(error is CancellationError || error.isSMBConnectionLoss, "cancelled \(name): \(error)")
            }
            do {
                let observed13 = try await awaitWithTimeout { try await Self.e2eNames(uploader, root) }
                print("E2E issue 192: cancelled upload \(name) cleaned up on the same connection")
                XCTAssertEqual(observed13, kept, "nothing left behind by the cancelled \(name)")
            } catch {
                let fresh = try await SMBee.connect(host: target.host, port: target.port, credential: target.credential, share: target.share)
                opened.append(fresh)
                current = fresh
                let left = try await Self.e2eNames(fresh, root).filter { !kept.contains($0) }
                print("E2E issue 192: cancelled upload \(name) closed the connection (\(error)); left behind: \(left)")
                for leftover in left {
                    try await fresh.delete(path: "\(root)\\\(leftover)")
                }
            }
        }
        for fresh in opened {
            await fresh.close()
        }
    }

    private static func e2eNames(_ session: SMBClientSession, _ root: String) async throws -> [String] {
        try await session.list(path: root).map(\.name).filter { $0 != "." && $0 != ".." }.sorted()
    }

    func testCancelledUploadAllowsSubsequentOperations() async throws {
        let details = try requireE2E()
        let (host, port, credential, share) = (details.host, details.port, details.credential, details.share)
        let session = try await awaitWithTimeout {
            try await SMBee.connect(host: host, port: port, credential: credential, share: share)
        }
        let suffix = UUID().uuidString
        let largePath = "smbee-e2e-cancel-upload-\(suffix).bin"
        let smallPath = "smbee-e2e-cancel-upload-\(suffix)-small.txt"
        addTeardownBlock {
            try? await SMBee.delete(host: host, port: port, credential: credential, share: share, path: largePath)
            try? await SMBee.delete(host: host, port: port, credential: credential, share: share, path: smallPath)
        }

        let upload = Task {
            try await session.upload(path: largePath, data: Array(repeating: UInt8(0x5A), count: 4 * 1024 * 1024))
        }
        try await Task.sleep(for: .milliseconds(100))
        upload.cancel()
        do {
            _ = try await awaitWithTimeout { try await upload.value }
        } catch is SMBIssue102WaitTimeout {
            XCTFail("cancelled upload did not complete before the deadline")
        } catch {
            // A cancellation or an interrupted write is expected here.
        }

        // Cancelling mid-frame can legitimately corrupt the TCP stream, in which case the
        // client closes the transport (connectionClosed). The acceptance criterion (issue 046)
        // is that a follow-up *connection* works — reuse the session when it survived,
        // otherwise verify recovery on a fresh connection.
        let followUpSession: SMBClientSession
        do {
            _ = try await awaitWithTimeout { try await session.list() }
            followUpSession = session
        } catch {
            followUpSession = try await awaitWithTimeout {
                try await SMBee.connect(host: host, port: port, credential: credential, share: share)
            }
            _ = try await awaitWithTimeout { try await followUpSession.list() }
        }
        try await awaitWithTimeout {
            try await followUpSession.upload(path: smallPath, data: Array("after cancel\n".utf8))
        }
        if followUpSession !== session {
            await followUpSession.close()
        }
        await session.close()
    }

    func testSessionCloseDuringKeepAliveAgainstRealServer() async throws {
        let details = try requireE2E()
        let (host, port, credential, share) = (details.host, details.port, details.credential, details.share)
        let session = try await awaitWithTimeout {
            try await SMBee.connect(host: host, port: port, credential: credential, share: share)
        }
        try await session.startKeepAlive(interval: .milliseconds(100))
        try await Task.sleep(for: .milliseconds(350))
        try await awaitWithTimeout { await session.close() }
    }
}

private func awaitWithTimeout<T: Sendable>(
    timeout: Duration = .seconds(10),
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    // Not a task group: the callers await `Task.value`, which a group cannot abandon (issue 013).
    try await smbIssue102AwaitWithTimeout("E2E operation", timeout: timeout, operation: operation)
}

private actor LargeReadAccumulator {
    private var byteCount: UInt64 = 0
    private var chunks: Int = 0
    private var collectedBytes: [UInt8] = []

    var total: UInt64 {
        byteCount
    }

    var chunkCount: Int {
        chunks
    }

    var bytes: [UInt8] {
        collectedBytes
    }

    func record(byteCount: Int) {
        self.byteCount += UInt64(byteCount)
        chunks += 1
    }

    func record(_ chunk: [UInt8]) {
        byteCount += UInt64(chunk.count)
        chunks += 1
        collectedBytes.append(contentsOf: chunk)
    }
}

private actor NotifyOverflowRecorder {
    private(set) var events: [SMBChangeNotifyEvent] = []

    var count: Int { events.count }

    /// Returns how many events there are with this one.
    func record(_ event: SMBChangeNotifyEvent) -> Int {
        events.append(event)
        return events.count
    }
}

private actor DirectoryNameAccumulator {
    private var names: [String] = []

    func record(_ name: String) {
        names.append(name)
    }

    func contains(_ name: String) -> Bool {
        names.contains(name)
    }
}

private actor PrefixReadAccumulator {
    private var storage: [UInt8] = []

    var bytes: [UInt8] {
        storage
    }

    func append(_ chunk: [UInt8]) {
        storage += chunk
    }
}
