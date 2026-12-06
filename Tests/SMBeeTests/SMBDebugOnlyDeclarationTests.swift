import Foundation
import XCTest

/// Performance builds the tests with `-c release`; `make test` and the Test workflow build debug only (issue 255).
final class SMBDebugOnlyDeclarationTests: SMBeeTestCase {
    private let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    func testSourcesDeclareNothingThatOnlyDebugBuildsCompile() throws {
        let sources = root.appendingPathComponent("Sources")
        let directories = try FileManager.default.contentsOfDirectory(
            at: sources,
            includingPropertiesForKeys: [.isDirectoryKey]
        )
        .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        .map { "Sources/\($0.lastPathComponent)" }
        .sorted()
        XCTAssertTrue(directories.contains("Sources/SMBee"), "\(directories)")
        var files: [SMBDebugOnlyDeclarationScanner.SourceFile] = []
        for directory in directories {
            let found = try SMBDebugOnlyDeclarationScanner.swiftFiles(under: root, directory: directory)
            XCTAssertFalse(found.isEmpty, "no Swift file under \(directory)")
            files += found
        }
        let report = SMBDebugOnlyDeclarationScanner.scan(files)
        // Sources keeps debug-only storage (hooks, counts) under #if DEBUG. If none is left, drop these two floors.
        XCTAssertGreaterThan(report.debugRegionCount, 0, "no #if DEBUG region was read: \(report.summary)")
        XCTAssertGreaterThan(report.buildOnlyDeclarations.count, 0, "no declaration was read in a #if DEBUG region: \(report.summary)")
        XCTAssertEqual(report.unsupported, [], report.summary)
        XCTAssertEqual(
            report.violations.map(\.description),
            [],
            """
            \(report.summary)
            Keep these declarations in every build and put only their bodies under #if DEBUG (#else preconditionFailure), or \
            make them private. A test that calls one builds in debug and stops the Performance workflow, which builds the \
            tests with -c release.
            """
        )
    }

}

/// The scanner on synthetic sources. `make test` skips this class (`make test-self` runs it); the Test workflow runs it.
final class SMBDebugOnlyDeclarationScannerSelfTests: SMBeeTestCase {
    /// Fixture lines start with `|`: line-based checks of this repository (`scripts/check-test-discovery.sh`, SwiftLint
    /// rules) read a `#if` or a test class at the start of a line inside a string literal as code.
    private func scan(_ fixture: String) -> SMBDebugOnlyDeclarationScanner.Report {
        let text = fixture.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.hasPrefix("|") ? String($0.dropFirst()) : String($0) }
            .joined(separator: "\n")
        return SMBDebugOnlyDeclarationScanner.scan([.init(path: "Fixture.swift", text: text)])
    }

    private func violations(_ fixture: String) -> [String] {
        let report = scan(fixture)
        XCTAssertEqual(report.unsupported, [], report.summary)
        return report.violations.map { "\($0.typePath).\($0.name)" }
    }

    func testReportsNonPrivateDeclarationsThatOnlyDebugBuildsCompile() {
        let report = scan("""
        |struct Box {
        |    var kept = 0
        |#if DEBUG
        |    func peekForTesting(_ index: Int) -> Int { index }
        |    var countForTesting: Int { 0 }
        |    private(set) var hookForTesting: Int = 0
        |    static let shared = 0
        |    typealias Snapshot = Int
        |    init(debugLabel: String) {}
        |    subscript(index: Int) -> Int { index }
        |#endif
        |}
        |#if DEBUG
        |func freeFunctionForTesting() {}
        |enum DebugOnlyKind { case a }
        |extension Box: CustomDebugStringConvertible {
        |    var debugDescription: String { "" }
        |}
        |#endif
        """)
        XCTAssertEqual(report.debugRegionCount, 2, report.summary)
        XCTAssertEqual(report.violations.map { "\($0.typePath).\($0.name)" }, [
            "Box.peekForTesting", "Box.countForTesting", "Box.hookForTesting", "Box.shared", "Box.Snapshot", "Box.init",
            "Box.subscript", ".freeFunctionForTesting", ".DebugOnlyKind", ".Box", "Box.debugDescription"
        ])
        XCTAssertEqual(report.unsupported, [])
    }

    func testReportsEveryNameAndTheDeclarationAfterAnOperator() {
        XCTAssertEqual(violations("""
        |struct Box {
        |#if DEBUG
        |    static var first = 0, second = 0
        |    static func << (lhs: Box, rhs: Int) -> Box { lhs }
        |    func afterOperator() {}
        |#endif
        |}
        |#if DEBUG
        |extension [UInt8] {
        |    var hexForTesting: String { "" }
        |}
        |#endif
        """), ["Box.first", "Box.second", "Box.<<", "Box.afterOperator", "[UInt8].hexForTesting"])
    }

    func testReadsMembersOfTypesWithWhereClausesAndValueGenerics() {
        XCTAssertEqual(violations("""
        |#if DEBUG
        |extension Array where Element == UInt8 {
        |    var hexForTesting: String { "" }
        |}
        |#endif
        |extension Collection where Element == UInt8 {
        |#if DEBUG
        |    func peekForTesting() -> Int { 0 }
        |#endif
        |}
        |struct Buffer<let count: Int> {
        |#if DEBUG
        |    func bytesForTesting() {}
        |#endif
        |}
        """), ["Array.hexForTesting", "Collection.peekForTesting", "Buffer.bytesForTesting"])
    }

    /// A test fake that conforms in debug does not conform in release.
    func testReportsDeclarationsThatOnlyReleaseBuildsCompile() {
        XCTAssertEqual(violations("""
        |protocol Transport {
        |    func send()
        |#if !DEBUG
        |    func flush()
        |#endif
        |}
        """), ["Transport.flush"])
    }

    /// A counterpart in the other branch does not excuse the debug declaration: matching the two by text missed
    /// differences in attributes, types and effects.
    func testReportsDebugDeclarationsThatHaveAReleaseCounterpart() {
        XCTAssertEqual(violations("""
        |final class Recorder {
        |#if DEBUG
        |    func record(_ value: Int) {}
        |#else
        |    @inline(__always)
        |    func record(_ value: Int) {}
        |#endif
        |#if !DEBUG
        |    func finish() {}
        |#else
        |    func finish() {}
        |#endif
        |}
        """), ["Recorder.record", "Recorder.record", "Recorder.finish", "Recorder.finish"])
    }

    func testAcceptsPrivateDeclarationsAndDeclarationsInsideBodies() {
        let report = scan("""
        |struct Box {
        |#if DEBUG
        |    private var storage = 0
        |    fileprivate func helper() {}
        |    @MainActor private static func isolated() {}
        |#endif
        |    func body() {
        |#if DEBUG
        |        let local = 1
        |        func nested() {}
        |        print(local)
        |#endif
        |    }
        |}
        |#if DEBUG
        |private extension Box {
        |    func inPrivateExtension() {}
        |}
        |private struct DebugHelper {
        |    func member() {}
        |}
        |#endif
        |final class Holder {
        |    deinit {
        |#if DEBUG
        |        print("bye")
        |#endif
        |    }
        |    static let limit: Int = {
        |#if DEBUG
        |        return 1
        |#else
        |        return 2
        |#endif
        |    }()
        |}
        """)
        XCTAssertEqual(report.violations.map(\.description), [], report.summary)
        XCTAssertEqual(report.unsupported, [])
        XCTAssertGreaterThan(report.buildOnlyDeclarations.count, 0, report.summary)
    }

    /// Shapes that look like an unattributed brace, a modifier of the next line's declaration, or an accessor, and are not.
    func testReadsClosuresCasesAndCompilerOnlyAttributesWithoutGuessing() {
        XCTAssertEqual(violations("""
        |struct Box {
        |    static let table = [1, 2].map { value in
        |        value + 1
        |    }.filter { value in
        |#if DEBUG
        |        print(value)
        |#endif
        |        return value > 0
        |    }
        |#if DEBUG
        |    @inline(never)
        |#else
        |    @inline(__always)
        |#endif
        |    func record() {}
        |    var count: Int {
        |#if DEBUG
        |        set(1)
        |#endif
        |        return 0
        |    }
        |    func set(_ value: Int) {}
        |}
        |enum Phase {
        |    case idle,
        |         open
        |#if DEBUG
        |    private static func dump() {}
        |#endif
        |}
        |enum State {
        |    case open
        |#if DEBUG
        |    case traced
        |#endif
        |    case final(Int)
        |#if DEBUG
        |    case logged
        |#endif
        |}
        """), ["State.traced", "State.logged"])
    }

    /// A one-line enum with raw values, a declaration keyword as an argument label, and an `if` expression with bindings.
    func testReadsOneLineEnumsLabelsAndIfExpressions() {
        XCTAssertEqual(violations("""
        |struct Box {
        |    private enum Mode: UInt8 { case off = 0, on = 1 }
        |    static let text = FileKind(extension: "txt")
        |    static let wrapped = Wrapper(class: 1) {
        |#if DEBUG
        |        print("traced")
        |#endif
        |    }
        |#if DEBUG
        |    private static let picked = if case let .some(value) = optional, let other = optional { value + other } else { 0 }
        |    func dbg() {}
        |#endif
        |}
        """), ["Box.dbg"])
    }

    /// A keyword read as a value, a member name or an escaped name (`.private`, `Box.init()`, `` `init` ``) is neither a
    /// modifier of the next declaration nor a declaration.
    func testReadsPrivateOnlyAsAModifier() {
        XCTAssertEqual(violations("""
        |struct Box {
        |#if DEBUG
        |    let level: Level = .private
        |    func afterMember() {}
        |    let raw = `private`
        |    func afterEscaped() {}
        |    private static let made = Box.init()
        |    private static let `init` = 0
        |#endif
        |}
        """), ["Box.level", "Box.afterMember", "Box.raw", "Box.afterEscaped"])
    }

    func testReadsDebugNestedInOtherConditionsAndIgnoresOtherConditions() {
        XCTAssertEqual(violations("""
        |struct Box {
        |#if os(Linux)
        |#if DEBUG
        |    func linuxDebugOnly() {}
        |#endif
        |#endif
        |#if !SMBEE_LEGACY_TRANSPORT_API
        |    func modern() {}
        |#else
        |    func legacy() {}
        |#endif
        |#if SMBEE_DEBUG
        |    func customFlag() {}
        |#endif
        |    class var limit: Int { 1 }
        |}
        """), ["Box.linuxDebugOnly"])
    }

    /// Not through `scan(_:)`: a `Character` holds `\r\n` whole, so splitting the fixture at `\n` keeps these lines together.
    func testReadsDirectivesOnLinesThatEndInCarriageReturns() {
        let report = SMBDebugOnlyDeclarationScanner.scan([
            .init(path: "Fixture.swift", text: "#if DEBUG\r\nfunc debugOnly() {}\r\n#endif\r\n")
        ])
        XCTAssertEqual(report.unsupported, [], report.summary)
        XCTAssertEqual(report.violations.map { "\($0.typePath).\($0.name)" }, [".debugOnly"])
    }

    func testIgnoresDirectivesAndDeclarationsInsideCommentsAndStrings() {
        let report = scan(#"""
        |struct Box {
        |    let text = "\("#if DEBUG")\(1 + ("x".count))"
        |    let raw = #"a "\(quoted)" #if DEBUG"#
        |    let multi = """
        |        func notADeclaration() {}
        |        """
        |    /* outer /* inner #if DEBUG */ func alsoNot() {} */
        |    // #if DEBUG
        |}
        """#)
        XCTAssertEqual(report.debugRegionCount, 0, report.summary)
        XCTAssertEqual(report.unsupported, [])
        XCTAssertEqual(report.violations.map(\.description), [])
    }

    func testReportsShapesItCannotRead() {
        let shapes = [
            "|#if DEBUG && os(Linux)\n|func a() {}\n|#endif",
            "|#if DEBUG\n|func a() {}\n|#elseif os(Linux)\n|func b() {}\n|#endif",
            "|#if os(Linux)\n|func a() {}\n|#elseif DEBUG\n|func b() {}\n|#endif",
            "|#if os(Linux) ||\n|    DEBUG\n|func a() {}\n|#endif",
            "|#if DEBUG\n|struct A {\n|#endif\n|}",
            "|struct A {\n|#if DEBUG\n|    func a() {\n|#else\n|    func a() {}\n|#endif\n|    }\n|}",
            "|#if DEBUG\n|func a() {}",
            "|struct A {\n|#if !DEBUG\n|    @available(*, unavailable)\n|#endif\n|    func a() {}\n|}",
            "|struct A {\n|#if !DEBUG\n|    @_Concurrency.MainActor\n|#endif\n|    func a() {}\n|}",
            "|struct A {\n|#if !DEBUG\n|    @available(*, unavailable)\n|#endif\n|    nonisolated(unsafe)\n|    static var a = 0\n|}",
            "|struct A {\n|    static let a = 1; #if DEBUG\n|    func a() {} #endif\n|}",
            "|struct A {\n|    static let opener = /\\{/\n|#if DEBUG\n|    func a() {}\n|#endif\n|}",
            "|let open = /\"/\n|#if DEBUG\n|func a() {}\n|#endif\n|let close = /\"/",
            "|unknownHeader name {\n|#if DEBUG\n|    func a() {}\n|#endif\n|}",
            "|struct A {\n|    func f<T>(_ x: T) where T == Int {}\n|    unknownHeader name {\n|#if DEBUG\n|        func a() {}\n|#endif\n|    }\n|}",
            "|func a() {}\n|#endif",
            "|let pattern = #/a+/#\n|#if DEBUG\n|func a() {}\n|#endif",
            "|/* never closed\n|#if DEBUG\n|func a() {}\n|#endif"
        ]
        for shape in shapes {
            XCTAssertFalse(scan(shape).unsupported.isEmpty, shape)
        }
        let loneCarriageReturn = SMBDebugOnlyDeclarationScanner.scan([
            .init(path: "Fixture.swift", text: "#if DEBUG\n// note\rfunc a() {}\n#endif\n")
        ])
        XCTAssertFalse(loneCarriageReturn.unsupported.isEmpty, loneCarriageReturn.summary)
    }
}
