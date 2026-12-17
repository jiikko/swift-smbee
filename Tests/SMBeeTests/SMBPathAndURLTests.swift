import XCTest
@testable import SMBee

final class SMBPathAndURLTests: SMBeeTestCase, SMBeeTestHelpers {
    func testReadURLParserKeepsUserInfoPassword() throws {
        let endpoint = try SMBURLParser.parseReadURL("smb://user:pass@server:1445/share/path/to/file.txt")

        XCTAssertEqual(endpoint.username, "user")
        XCTAssertEqual(endpoint.password, "pass")
        XCTAssertEqual(endpoint.host, "server")
        XCTAssertEqual(endpoint.port, 1445)
        XCTAssertEqual(endpoint.share, "share")
        XCTAssertEqual(endpoint.path, "path\\to\\file.txt")
    }

    func testReadURLParserDecodesPercentEncodedComponents() throws {
        let endpoint = try SMBURLParser.parseReadURL("smb://user%40domain:p%40ss@server/share%20name/dir%20one/file%23.txt")

        XCTAssertEqual(endpoint.username, "user@domain")
        XCTAssertEqual(endpoint.password, "p@ss")
        XCTAssertEqual(endpoint.share, "share name")
        XCTAssertEqual(endpoint.path, "dir one\\file#.txt")
    }

    /// A name the server sent is refused with the name and the reason, and its control characters are escaped, so the
    /// text cannot drive a terminal that prints it (issue 302).
    func testARefusedDirectoryEntryNameIsNamedWithItsReasonAndEscaped() {
        XCTAssertThrowsError(try SMBPath.validateDirectoryEntryName("a\u{0}\u{1B}[31mb")) { error in
            XCTAssertEqual(
                error as? SMBCodecError,
                .invalidValue(#"invalid directory entry name "a\0\u{1B}[31mb": it holds a NUL character"#)
            )
        }
        XCTAssertThrowsError(try SMBPath.validateDirectoryEntryName("..")) { error in
            XCTAssertEqual(error as? SMBCodecError, .invalidValue(#"invalid directory entry name "..": it is . or .."#))
        }
    }

    func testReadURLParserRejectsDotDotAndSeparatorComponents() {
        XCTAssertThrowsError(try SMBURLParser.parseReadURL("smb://user@server/share/../file.txt"))
        XCTAssertThrowsError(try SMBURLParser.parseReadURL("smb://user@server/share/dir%2Ffile.txt"))
        XCTAssertThrowsError(try SMBURLParser.parseReadURL("smb://user@server/share/dir%5Cfile.txt"))
    }

    func testEveryNameEntryRefusesTheSameBadComponents() {
        // (label, raw component, the same component written in a URL)
        let badComponents: [(String, String, String)] = [
            ("empty", "", ""),
            ("dot", ".", "."),
            ("dot dot", "..", ".."),
            ("separator", "a\\b", "a%5Cb"),
            ("NUL", "a\u{0}b", "a%00b")
        ]
        // Each entry refuses with its own message, so a row cannot pass on another entry's check.
        func assertRefused(_ message: String, _ label: String, _ body: () throws -> Void) {
            XCTAssertThrowsError(try body(), label) { error in
                guard case SMBCodecError.invalidValue(let reason) = error else {
                    return XCTFail("\(label): \(error)")
                }
                XCTAssertTrue(reason.hasPrefix(message), "\(label): \(reason)")
            }
        }
        for (label, raw, inURL) in badComponents {
            assertRefused("SMB share name", "share name: \(label)") { _ = try SMBShareName(raw) }
            assertRefused("invalid directory entry name", "directory entry name: \(label)") {
                try SMBPath.validateDirectoryEntryName(raw)
            }
            assertRefused("SMB URL path", "URL path: \(label)") {
                _ = try SMBURLParser.parseReadURL("smb://server/share/dir/\(inURL)/file")
            }
            if label != "separator" {
                assertRefused("SMB path", "path: \(label)") { _ = try SMBPath.normalize("dir\\\(raw)\\file") }
            }
        }
        assertRefused("SMB URL path", "URL share: NUL") { _ = try SMBURLParser.parseReadURL("smb://server/a%00b/file") }
    }

    func testReadURLParserDropsBoundarySlashesButRefusesAnEmptyInnerComponent() throws {
        XCTAssertEqual(try SMBURLParser.parseReadURL("smb://server/share/dir/").path, "dir")
        XCTAssertEqual(try SMBURLParser.parseReadURL("smb://server/share/").path, "")
        XCTAssertThrowsError(try SMBURLParser.parseReadURL("smb://server/share/a//b"))
        XCTAssertThrowsError(try SMBURLParser.parseReadURL("smb://server/"))
    }

    func testServerURLParserDecodesUserInfoWithoutShare() throws {
        let endpoint = try SMBURLParser.parseServerURL("smb://user%40domain:p%40ss@server:1445")

        XCTAssertEqual(endpoint.username, "user@domain")
        XCTAssertEqual(endpoint.password, "p@ss")
        XCTAssertEqual(endpoint.host, "server")
        XCTAssertEqual(endpoint.port, 1445)
        XCTAssertThrowsError(try SMBURLParser.parseServerURL("smb://user@server/share"))
    }

    func testSMBPathNormalizesPublicAPIPaths() throws {
        XCTAssertEqual(try SMBPath.normalize("\\dir/child\\"), "dir\\child")
        XCTAssertEqual(try SMBPath.normalize(""), "")
        XCTAssertEqual(try SMBPath.join("\\dir", "/child"), "dir\\child")
        XCTAssertThrowsError(try SMBPath.normalize("dir//child"))
        XCTAssertThrowsError(try SMBPath.normalize("dir/./child"))
        XCTAssertThrowsError(try SMBPath.normalize("dir/../child"))
    }

    func testSMBPathRejectsUnsafeDirectoryEntryNames() {
        for name in ["..", "../outside", "a/b", "a\\b", "/absolute", ""] {
            XCTAssertThrowsError(try SMBPath.validateDirectoryEntryName(name))
        }
        XCTAssertNoThrow(try SMBPath.validateDirectoryEntryName("日本語.txt"))
    }

    func testSMBPathRejectsRecursiveDirectoryCopyTargets() throws {
        XCTAssertThrowsError(try SMBPath.validateDirectoryCopyTarget(fromPath: "a", toPath: "a")) { error in
            XCTAssertEqual(error as? SMBError, .invalidRecursion("destination is inside source directory"))
        }
        XCTAssertThrowsError(try SMBPath.validateDirectoryCopyTarget(fromPath: "\\a", toPath: "/a/sub")) { error in
            XCTAssertEqual(error as? SMBError, .invalidRecursion("destination is inside source directory"))
        }
        XCTAssertThrowsError(try SMBPath.validateDirectoryCopyTarget(fromPath: "A/Mixed", toPath: "a/mixed/Child")) { error in
            XCTAssertEqual(error as? SMBError, .invalidRecursion("destination is inside source directory"))
        }
        XCTAssertThrowsError(try SMBPath.validateDirectoryCopyTarget(fromPath: "café", toPath: "cafe\u{301}/child")) { error in
            XCTAssertEqual(error as? SMBError, .invalidRecursion("destination is inside source directory"))
        }
        XCTAssertThrowsError(try SMBPath.validateDirectoryCopyTarget(fromPath: "Straße", toPath: "STRASSE/child")) { error in
            XCTAssertEqual(error as? SMBError, .invalidRecursion("destination is inside source directory"))
        }
    }

    func testSMBPathAllowsNonRecursiveDirectoryCopyTargets() throws {
        XCTAssertNoThrow(try SMBPath.validateDirectoryCopyTarget(fromPath: "a\\sub", toPath: "a"))
        XCTAssertNoThrow(try SMBPath.validateDirectoryCopyTarget(fromPath: "a", toPath: "ab"))
        XCTAssertNoThrow(try SMBPath.validateDirectoryCopyTarget(fromPath: "a", toPath: "b\\a"))
    }

    /// The copy into an ancestor writes into the source exactly when the source contains its own relative path (issue 250).
    func testAncestorCopyOverlapPathIsTheSourceJoinedWithItsRelativePath() throws {
        XCTAssertEqual(try SMBPath.ancestorCopyOverlapPath(fromPath: "a\\b", toPath: "a"), "a\\b\\b")
        XCTAssertEqual(try SMBPath.ancestorCopyOverlapPath(fromPath: "a\\b\\c", toPath: "a"), "a\\b\\c\\b\\c")
        XCTAssertEqual(try SMBPath.ancestorCopyOverlapPath(fromPath: "b", toPath: ""), "b\\b", "the share root is every path's ancestor")
        XCTAssertEqual(try SMBPath.ancestorCopyOverlapPath(fromPath: "A\\B", toPath: "a"), "A\\B\\B", "compared folded, spelled as the source")
        XCTAssertNil(try SMBPath.ancestorCopyOverlapPath(fromPath: "a", toPath: "ab"))
        XCTAssertNil(try SMBPath.ancestorCopyOverlapPath(fromPath: "a", toPath: "b\\a"))
        XCTAssertNil(try SMBPath.ancestorCopyOverlapPath(fromPath: "ab\\c", toPath: "a"), "a component prefix, not a string prefix")
        XCTAssertNil(try SMBPath.ancestorCopyOverlapPath(fromPath: "a", toPath: "a\\b"))
    }

    func testSMBPathRecursionDepthCap() throws {
        XCTAssertNoThrow(try SMBPath.validateRecursionDepth(0))
        XCTAssertNoThrow(try SMBPath.validateRecursionDepth(SMBPath.maxRecursionDepth))
        XCTAssertThrowsError(try SMBPath.validateRecursionDepth(SMBPath.maxRecursionDepth + 1)) { error in
            XCTAssertEqual(error as? SMBError, .invalidRecursion("recursion depth exceeded 64"))
        }
    }

    func testSMBShareNameRejectsPathSeparators() {
        XCTAssertThrowsError(try SMBShareName(""))
        XCTAssertThrowsError(try SMBShareName("a/b"))
        XCTAssertThrowsError(try SMBShareName("a\\b"))
        XCTAssertThrowsError(try SMBShareName(".."))
    }

    func testSMBErrorMapperMapsRepresentativeNTSTATUSValues() {
        XCTAssertEqual(
            SMBErrorMapper.map(status: SMB2Status.objectNameNotFound, operation: "CREATE"),
            .notFound(status: SMB2Status.objectNameNotFound, operation: "CREATE")
        )
        XCTAssertEqual(
            SMBErrorMapper.map(status: SMB2Status.objectPathNotFound, operation: "CREATE"),
            .notFound(status: SMB2Status.objectPathNotFound, operation: "CREATE")
        )
        XCTAssertEqual(
            SMBErrorMapper.map(status: SMB2Status.accessDenied, operation: "READ"),
            .accessDenied(status: SMB2Status.accessDenied, operation: "READ")
        )
        XCTAssertEqual(
            SMBErrorMapper.map(status: SMB2Status.sharingViolation, operation: "CREATE"),
            .sharingViolation(status: SMB2Status.sharingViolation, operation: "CREATE")
        )
        XCTAssertEqual(
            SMBErrorMapper.map(status: SMB2Status.objectNameCollision, operation: "CREATE"),
            .nameCollision(status: SMB2Status.objectNameCollision, operation: "CREATE")
        )
        XCTAssertEqual(
            SMBErrorMapper.map(status: SMB2Status.directoryNotEmpty, operation: "CLOSE"),
            .directoryNotEmpty(status: SMB2Status.directoryNotEmpty, operation: "CLOSE")
        )
        XCTAssertEqual(
            SMBErrorMapper.map(status: SMB2Status.fileIsADirectory, operation: "READ"),
            .fileIsADirectory(status: SMB2Status.fileIsADirectory, operation: "READ")
        )
        XCTAssertEqual(
            SMBErrorMapper.map(status: SMB2Status.notADirectory, operation: "QUERY_DIRECTORY"),
            .notADirectory(status: SMB2Status.notADirectory, operation: "QUERY_DIRECTORY")
        )
        XCTAssertEqual(
            SMBErrorMapper.map(status: SMB2Status.diskFull, operation: "WRITE"),
            .diskFull(status: SMB2Status.diskFull, operation: "WRITE")
        )
        XCTAssertEqual(
            SMBErrorMapper.map(status: SMB2Status.networkNameDeleted, operation: "TREE_CONNECT"),
            .networkNameDeleted(status: SMB2Status.networkNameDeleted, operation: "TREE_CONNECT")
        )
        XCTAssertEqual(
            SMBErrorMapper.map(status: SMB2Status.logonFailure, operation: "SESSION_SETUP"),
            .logonFailure(status: SMB2Status.logonFailure, operation: "SESSION_SETUP")
        )
        XCTAssertEqual(
            SMBErrorMapper.map(status: SMB2Status.objectNameInvalid, operation: "CREATE"),
            .objectNameInvalid(status: SMB2Status.objectNameInvalid, operation: "CREATE")
        )
        XCTAssertEqual(
            SMBErrorMapper.map(status: SMB2Status.endOfFile, operation: "READ"),
            .endOfFile(status: SMB2Status.endOfFile, operation: "READ")
        )
        XCTAssertEqual(
            SMBErrorMapper.map(status: SMB2Status.cancelled, operation: "CHANGE_NOTIFY"),
            .cancelled(status: SMB2Status.cancelled, operation: "CHANGE_NOTIFY")
        )
        XCTAssertThrowsError(try SMBErrorMapper.throwIfFailure(status: SMB2Status.cancelled, operation: "CHANGE_NOTIFY")) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(
            SMBErrorMapper.map(status: 0xc000_000d, operation: "QUERY_INFO"),
            .unsupported(status: 0xc000_000d, operation: "QUERY_INFO")
        )
    }
}
