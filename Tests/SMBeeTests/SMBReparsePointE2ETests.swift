import XCTest
@testable import SMBee

final class SMBReparsePointE2ETests: SMBeeTestCase {
    override static var hangWatchdogLimit: Duration { serverBackedHangWatchdogLimit }

    func testReadlinkAndRecursiveOperationsUseTheReparseEntry() async throws {
        let details = try requireE2EProfile("smb422-reparse")
        let root = "reparse-e2e-\(UUID().uuidString)"
        let targetPath = "reparse-target-\(UUID().uuidString).txt"
        let linkPath = "\(root)/target-link"
        let copiedRoot = "\(root)-copy"
        let payload = Array("reparse target remains intact\n".utf8)
        let session = try await SMBee.connect(
            host: details.host,
            port: details.port,
            credential: details.credential,
            share: details.share
        )

        do {
            try await session.upload(path: targetPath, data: payload)
            try await session.makeDirectory(path: root)
            try await session.upload(path: linkPath, data: [])
            try await session.installSymbolicLinkReparsePointForTesting(
                path: linkPath,
                target: "../\(targetPath)"
            )

            let stat = try await session.stat(path: linkPath)
            XCTAssertTrue(stat.isReparsePoint)
            XCTAssertEqual(stat.reparseTag, SMBReparseTags.symlink)
            XCTAssertEqual(stat.reparseKind, .symlink)

            let link = try await session.readlink(path: linkPath)
            XCTAssertEqual(link.kind, .symlink)
            XCTAssertEqual(link.substituteName, "../\(targetPath)")
            XCTAssertEqual(link.printName, "../\(targetPath)")
            XCTAssertEqual(link.flags, 1)

            let copiedActions = RecursiveActionRecorder()
            try await session.copyDirectory(
                fromPath: root,
                toPath: copiedRoot,
                onAction: { copiedActions.append($0) }
            )
            XCTAssertTrue(copiedActions.actions.contains {
                $0.kind == .skip && $0.path == "\(copiedRoot)\\target-link"
            })

            try await session.delete(path: root, directory: true, recursive: true)
            let targetAfterDeletingLink = try await session.read(path: targetPath)
            XCTAssertEqual(targetAfterDeletingLink, payload)
            try await session.delete(path: copiedRoot, directory: true, recursive: true)
            try await session.delete(path: targetPath)
            await session.close()
        } catch {
            try? await session.delete(path: root, directory: true, recursive: true)
            try? await session.delete(path: copiedRoot, directory: true, recursive: true)
            try? await session.delete(path: targetPath)
            await session.close()
            throw error
        }
    }

    /// The CREATE response of a reparse point carries the same stat as its QUERY_INFO, apart from the tag, which only
    /// QUERY_INFO reads (issue 202).
    func testCreateResponseOfAReparsePointReportsTheSameStatAsQueryInfo() async throws {
        let details = try requireE2EProfile("smb422-reparse")
        let targetPath = "reparse-stat-target-\(UUID().uuidString).txt"
        let root = "reparse-stat-\(UUID().uuidString)"
        let linkPath = "\(root)/link"
        let session = try await SMBee.connect(
            host: details.host,
            port: details.port,
            credential: details.credential,
            share: details.share
        )
        try await session.upload(path: targetPath, data: Array("target".utf8))
        try await session.makeDirectory(path: root)
        try await session.upload(path: linkPath, data: [])
        try await session.installSymbolicLinkReparsePointForTesting(path: linkPath, target: "../\(targetPath)")

        let stats = try await session.createAndQueryInfoStatsForTesting(path: linkPath, directory: false)
        print("E2E-CREATE-STAT \(linkPath) create=\(stats.create) queryInfo=\(stats.queryInfo)")
        XCTAssertTrue(stats.create.isReparsePoint)
        XCTAssertEqual(stats.queryInfo.reparseTag, SMBReparseTags.symlink)
        var create = stats.create
        var queried = stats.queryInfo
        create.lastAccessTime = nil
        queried.lastAccessTime = nil
        queried.reparseTag = nil
        XCTAssertEqual(create, queried)

        // A delete of the link itself answers STATUS_STOPPED_ON_SYMLINK; the recursive delete removes the entry.
        try await session.delete(path: root, directory: true, recursive: true)
        try await session.delete(path: targetPath)
        await session.close()
    }
}
