import XCTest

/// An `SMBClientSession` operation reads the actor's current session once, and its tree with it (issue 132): a reconnect
/// that finishes while the operation awaits replaces both, so a second read would send the old handle on the new
/// connection. The reads are counted by name, so the property is called `liveSession` and nothing else in the file is.
///
/// A lexical count, so it does not see: a `treeId` read apart from the session after an await, a read reached through
/// another member (each member is counted on its own; only a call of `performUpload` counts as the read it makes), or where
/// in the body the one read is. It stops the shape issue 132 found (one body reading the property again after an await); the
/// review of 6d4cac8 listed these gaps.
final class SMBClientSessionIncarnationShapeTests: SMBeeTestCase {
    /// Members that read it more than once on purpose.
    /// - `performReconnect`: reads the old session to close it and stores the new one.
    /// - `withChangeNotifications`: takes the session anew for each subscription, and after a reconnect reports the
    ///   failure and the overflow on the session it reconnected to.
    private static let readsMoreThanOnce: Set<String> = ["performReconnect", "withChangeNotifications"]

    func testEachOperationReadsTheLiveSessionOnce() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/SMBee/SMBClientSession.swift")
        let lines = try String(contentsOf: sourceURL, encoding: .utf8).components(separatedBy: "\n")
        let member = try NSRegularExpression(
            pattern: #"^    (?:@\w+(?:\(.*?\))? )*(?:(?:public|private|internal|package|fileprivate|nonisolated|nonisolated\(unsafe\)|static|final|override|convenience|private\(set\)) )*(?:func (\w+)|(init)\b|(deinit)\b|var (\w+)|(subscript)\b)"#
        )
        let stringLiteral = try NSRegularExpression(pattern: #""(?:[^"\\]|\\.)*""#)
        // An `upload` writes in a closure that `performUpload` gives the connection to, and that could still name the property.
        let read = try NSRegularExpression(pattern: #"\bliveSession\b|(?<!func )\bperformUpload\("#)
        // Keyed by the declaration's line: overloads (`upload`) are separate members.
        var counts: [Int: (name: String, reads: Int)] = [:]
        var current: (line: Int, name: String)?
        var counted = 0
        for (index, line) in lines.enumerated() {
            let range = NSRange(line.startIndex..., in: line)
            if let match = member.firstMatch(in: line, range: range),
               let name = (1...5).compactMap({ group -> String? in
                   let groupRange = match.range(at: group)
                   return groupRange.location == NSNotFound ? nil : (line as NSString).substring(with: groupRange)
               }).first {
                current = (index + 1, name)
            }
            // Strings first, so `"smb://…"` does not hide the rest of the line as a comment.
            let withoutStrings = stringLiteral.stringByReplacingMatches(
                in: line, range: NSRange(line.startIndex..., in: line), withTemplate: "\"\""
            )
            let code = withoutStrings.components(separatedBy: "//").first ?? withoutStrings
            let reads = read.numberOfMatches(in: code, range: NSRange(code.startIndex..., in: code))
            guard reads > 0, let current else { continue }
            counts[current.line, default: (current.name, 0)].reads += reads
            counted += reads
        }
        XCTAssertGreaterThan(counted, 20, "the scan found the reads (it counts by the property's name)")
        XCTAssertEqual(counts.values.filter { $0.name == "liveSession" }.map(\.reads), [1], "the declaration itself")
        XCTAssertEqual(counts.values.filter { $0.name == "upload" }.map(\.reads), [1, 1, 1], "each upload calls `performUpload`")
        let offenders = counts.filter { $0.value.reads > 1 && !Self.readsMoreThanOnce.contains($0.value.name) }
            .map { "\($0.value.name) (line \($0.key))" }.sorted()
        XCTAssertEqual(offenders, [], "read `liveSession` once into a local (with `treeId`), as `delete` does")
        for name in Self.readsMoreThanOnce {
            XCTAssertTrue(counts.values.contains { $0.name == name && $0.reads > 1 }, "\(name) no longer needs its exception")
        }
    }
}
