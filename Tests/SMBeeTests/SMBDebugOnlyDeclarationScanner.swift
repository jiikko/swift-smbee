import Foundation

/// Finds declarations that only debug builds (or only release builds) compile and that other code could call (issue 255).
///
/// `make test`, the Test workflow and E2E build debug only; Performance builds the whole test target with `-c release`. A test
/// that calls a declaration compiled only under `#if DEBUG` passes everywhere before the push and stops Performance after it
/// (done/106's 988bcba, 188's dece707). So no non-private declaration of `Sources` sits in a debug-only branch: the
/// declaration is in every build and only its body is under `#if DEBUG`. A release counterpart in `#else` does not excuse
/// it: matching the two by text missed differences in attributes, types and effects (issue 255's review).
///
/// It reads source text and resolves nothing. What it does not see is listed in issue 255 ("検出しないもの"). A shape it
/// cannot read (`DEBUG` combined with another condition, a directive after other code on its line, braces left open
/// across an `#if` branch or at the end of a file, an attribute or modifier that only some builds have, an `#if DEBUG`
/// inside braces it cannot tie to a declaration, a comment or string that does not end, a regex literal, a carriage return
/// without a line feed) is reported as `unsupported` instead of guessed. Swift does not compile an `#if` inside an
/// accessor block, so accessors are not read.
struct SMBDebugOnlyDeclarationScanner {
    struct SourceFile {
        let path: String
        let text: String
    }

    /// Which builds compile a line.
    enum Build: Equatable {
        case both
        case debugOnly
        case releaseOnly
        /// Inside `#if DEBUG` and `#if !DEBUG` at once: no build compiles it.
        case never
    }

    enum Kind: Equatable {
        /// `func`, `init` and `subscript`, with their argument labels (`nil` for `_`).
        case callable([String?])
        case variable
        case type
        case enumCase
        case typeAlias
        /// An extension that declares a conformance: it adds no name, but code can rely on the conformance.
        case conformance
        case operatorDeclaration
    }

    struct Declaration: CustomStringConvertible {
        let path: String
        let line: Int
        /// Dotted path of the enclosing type or extended type; empty at file scope.
        let typePath: String
        let name: String
        let kind: Kind
        let build: Build
        /// `private` / `fileprivate`, or a member of a private type or extension.
        let isPrivate: Bool

        var description: String {
            let owner = typePath.isEmpty ? "" : "\(typePath)."
            if case .callable(let labels) = kind {
                return "\(path):\(line) \(owner)\(name)(\(labels.map { "\($0 ?? "_"):" }.joined()))"
            }
            return "\(path):\(line) \(owner)\(name)"
        }
    }

    struct Report {
        var fileCount = 0
        var debugRegionCount = 0
        /// Declarations that only debug builds or only release builds compile.
        var buildOnlyDeclarations: [Declaration] = []
        /// The non-private ones among them.
        var violations: [Declaration] = []
        var unsupported: [String] = []

        var summary: String {
            "SMB_DEBUG_ONLY_DECLARATIONS files=\(fileCount) debug_regions=\(debugRegionCount) " +
                "build_only_declarations=\(buildOnlyDeclarations.count) violations=\(violations.count) unsupported=\(unsupported.count)"
        }
    }

    /// Every `.swift` file under `directory` (relative to `root`), subdirectories included, in path order.
    static func swiftFiles(under root: URL, directory: String) throws -> [SourceFile] {
        let base = root.appendingPathComponent(directory)
        guard let enumerator = FileManager.default.enumerator(atPath: base.path) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: base.path])
        }
        let paths = enumerator.compactMap { $0 as? String }.filter { $0.hasSuffix(".swift") }.sorted()
        return try paths.map { path in
            SourceFile(
                path: "\(directory)/\(path)",
                text: try String(contentsOf: base.appendingPathComponent(path), encoding: .utf8)
            )
        }
    }

    static func scan(_ files: [SourceFile]) -> Report {
        var report = Report()
        report.fileCount = files.count
        for file in files {
            let parsed = ParsedSwiftFile(file: file)
            report.debugRegionCount += parsed.debugRegionCount
            report.unsupported += parsed.unsupported
            for declaration in parsed.declarations where declaration.build == .debugOnly || declaration.build == .releaseOnly {
                report.buildOnlyDeclarations.append(declaration)
                if !declaration.isPrivate {
                    report.violations.append(declaration)
                }
            }
        }
        return report
    }
}

// MARK: - Reading one file

private final class ParsedSwiftFile {
    typealias Scanner = SMBDebugOnlyDeclarationScanner

    var debugRegionCount = 0
    var unsupported: [String] = []
    var declarations: [Scanner.Declaration] = []

    private let path: String
    private var code: [UInt8]
    private var lineBuild: [Scanner.Build] = []
    private var lineStart: [Int] = []
    private var tokens: [Token] = []
    private var checkedModifierKeywords: Set<Int> = []

    private enum TokenKind { case identifier, punctuation }

    private struct Token {
        let kind: TokenKind
        let line: Int
        let text: String
        /// Written in backticks: an identifier even when it reads like a keyword.
        let isEscaped: Bool
    }

    init(file: Scanner.SourceFile) {
        path = file.path
        let bytes = Array(file.text.utf8)
        let blanked = SMBSwiftCodeText.blankingCommentsAndStrings(bytes)
        code = blanked.code
        if let problem = blanked.problem {
            unsupported.append("\(path): \(problem)")
        }
        // Swift reads a lone carriage return as a line break; the readers here break lines at line feeds only.
        let carriageReturn = UInt8(ascii: "\r")
        let lineFeed = UInt8(ascii: "\n")
        if bytes.indices.contains(where: { bytes[$0] == carriageReturn && ($0 + 1 == bytes.count || bytes[$0 + 1] != lineFeed) }) {
            unsupported.append("\(path): carriage return without a line feed")
        }
        readDirectives()
        tokenize()
        readDeclarations()
    }

    // MARK: #if

    private enum DebugRole {
        /// `#if DEBUG`: the first branch is debug-only, `#else` release-only.
        case debug
        /// `#if !DEBUG`.
        case notDebug
        /// A condition without the identifier `DEBUG`; it does not change which build compiles a line.
        case other
    }

    private struct Conditional {
        let role: DebugRole
        var inElse: Bool
        let line: Int
        /// Brace depth when the `#if` began; every branch has to end at it.
        let braceDepth: Int
    }

    private func readDirectives() {
        let bytes = code
        let newline = UInt8(ascii: "\n")
        var stack: [Conditional] = []
        var braceDepth = 0
        var currentBuild = Scanner.Build.both
        var directiveLines: [Int] = []
        var start = 0
        while start <= bytes.count {
            var end = start
            var firstCode: Int?
            var braces = 0
            while end < bytes.count, bytes[end] != newline {
                let byte = bytes[end]
                if firstCode == nil, !SMBSwiftCodeText.isHorizontalSpace(bytes, at: end) {
                    firstCode = end
                }
                if byte == UInt8(ascii: "{") { braces += 1 }
                if byte == UInt8(ascii: "}") { braces -= 1 }
                end += 1
            }
            let line = lineStart.count
            lineStart.append(start)
            if let first = firstCode, let directive = midLineDirective(in: (first + 1)..<end) {
                unsupported.append("\(path):\(line + 1) `\(directive)` after other code on its line")
            }
            if let first = firstCode, bytes[first] == UInt8(ascii: "#"), first + 1 < end,
               bytes[first + 1] == UInt8(ascii: "i") || bytes[first + 1] == UInt8(ascii: "e") {
                let text = (String(bytes: bytes[first..<end], encoding: .utf8) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if text.hasPrefix("#if") || text.hasPrefix("#elseif") || text.hasPrefix("#else") || text.hasPrefix("#endif") {
                    handleDirective(text, line: line + 1, stack: &stack, braceDepth: braceDepth)
                    currentBuild = build(of: stack)
                    lineBuild.append(.never)
                    directiveLines.append(line)
                    start = end + 1
                    continue
                }
            }
            lineBuild.append(currentBuild)
            braceDepth += braces
            start = end + 1
        }
        if let open = stack.last {
            unsupported.append("\(path):\(open.line) #if without #endif")
        }
        for line in directiveLines {
            blankLine(line)
        }
    }

    private func handleDirective(_ text: String, line: Int, stack: inout [Conditional], braceDepth: Int) {
        let words = text.split(whereSeparator: { $0 == " " || $0 == "\t" })
        let keyword = words.first.map(String.init) ?? ""
        let condition = words.dropFirst().joined()
        let mentionsDebug = condition.range(of: #"(^|[^A-Za-z0-9_])DEBUG($|[^A-Za-z0-9_])"#, options: .regularExpression) != nil
        // A condition that goes on to the next line would be read as code there.
        let opens = condition.filter { $0 == "(" }.count
        let closes = condition.filter { $0 == ")" }.count
        if opens != closes || ["||", "&&", "!", "(", ","].contains(where: { condition.hasSuffix($0) }) {
            unsupported.append("\(path):\(line) #if condition that goes on to the next line: `\(text)`")
        }
        switch keyword {
        case "#if":
            let role: DebugRole
            if condition == "DEBUG" {
                role = .debug
                debugRegionCount += 1
            } else if condition == "!DEBUG" {
                role = .notDebug
                debugRegionCount += 1
            } else if mentionsDebug {
                unsupported.append("\(path):\(line) unsupported condition `\(text)`")
                role = .other
            } else {
                role = .other
            }
            stack.append(Conditional(role: role, inElse: false, line: line, braceDepth: braceDepth))
        case "#elseif", "#else":
            guard var top = stack.popLast() else {
                unsupported.append("\(path):\(line) \(keyword) without #if")
                return
            }
            if keyword == "#elseif", top.role != .other || mentionsDebug {
                unsupported.append("\(path):\(line) unsupported `\(text)`")
            }
            checkBraceDepth(top, braceDepth: braceDepth, line: line)
            top.inElse = true
            stack.append(top)
        case "#endif":
            guard let top = stack.popLast() else {
                unsupported.append("\(path):\(line) #endif without #if")
                return
            }
            checkBraceDepth(top, braceDepth: braceDepth, line: line)
        default:
            unsupported.append("\(path):\(line) unknown directive `\(text)`")
        }
    }

    /// `#if`, `#elseif`, `#else` or `#endif` in `range` of a line (Swift accepts `static let a = 1; #if DEBUG`). The
    /// readers here take a directive only as the first code of its line.
    private func midLineDirective(in range: Range<Int>) -> String? {
        for index in range where code[index] == UInt8(ascii: "#") {
            var end = index + 1
            while end < range.upperBound, SMBSwiftCodeText.isIdentifierBody(code[end]) { end += 1 }
            let word = String(bytes: code[(index + 1)..<end], encoding: .utf8) ?? ""
            if ["if", "elseif", "else", "endif"].contains(word) { return "#\(word)" }
        }
        return nil
    }

    /// A branch that leaves a brace open past `#else` or `#endif` would make every later scope a guess.
    private func checkBraceDepth(_ conditional: Conditional, braceDepth: Int, line: Int) {
        if conditional.braceDepth != braceDepth {
            unsupported.append("\(path):\(line) braces are not balanced inside the #if branch that starts at line \(conditional.line)")
        }
    }

    private func build(of stack: [Conditional]) -> Scanner.Build {
        var debug = false
        var release = false
        for conditional in stack {
            switch (conditional.role, conditional.inElse) {
            case (.debug, false), (.notDebug, true): debug = true
            case (.debug, true), (.notDebug, false): release = true
            case (.other, _): break
            }
        }
        switch (debug, release) {
        case (true, true): return .never
        case (true, false): return .debugOnly
        case (false, true): return .releaseOnly
        case (false, false): return .both
        }
    }

    private func blankLine(_ line: Int) {
        let lineEnd = line + 1 < lineStart.count ? lineStart[line + 1] : code.count
        for index in lineStart[line]..<lineEnd where code[index] != UInt8(ascii: "\n") {
            code[index] = UInt8(ascii: " ")
        }
    }

    // MARK: Tokens

    private func tokenize() {
        var line = 1
        var index = 0
        let count = code.count
        while index < count {
            let byte = code[index]
            if byte == UInt8(ascii: "\n") {
                line += 1
                index += 1
            } else if SMBSwiftCodeText.isHorizontalSpace(code, at: index) {
                index += byte == 0xC2 ? 2 : 1
            } else if byte == UInt8(ascii: "`") {
                var end = index + 1
                while end < count, code[end] != UInt8(ascii: "`"), code[end] != UInt8(ascii: "\n") { end += 1 }
                let text = String(bytes: code[(index + 1)..<end], encoding: .utf8) ?? ""
                tokens.append(Token(kind: .identifier, line: line, text: text, isEscaped: true))
                index = min(end + 1, count)
            } else if byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
                var end = index + 1
                while end < count, SMBSwiftCodeText.isIdentifierBody(code[end]) { end += 1 }
                tokens.append(Token(kind: .punctuation, line: line, text: "0", isEscaped: false))
                index = end
            } else if SMBSwiftCodeText.isIdentifierHead(byte) {
                var end = index + 1
                while end < count, SMBSwiftCodeText.isIdentifierBody(code[end]) { end += 1 }
                let text = String(bytes: code[index..<end], encoding: .utf8) ?? ""
                tokens.append(Token(kind: .identifier, line: line, text: text, isEscaped: false))
                index = end
            } else {
                tokens.append(Token(kind: .punctuation, line: line, text: String(UnicodeScalar(byte)), isEscaped: false))
                index += 1
            }
        }
    }

    private func isPunctuation(_ position: Int, _ text: String) -> Bool {
        position >= 0 && position < tokens.count && tokens[position].kind == .punctuation && tokens[position].text == text
    }

    private func isIdentifier(_ position: Int) -> Bool {
        position >= 0 && position < tokens.count && tokens[position].kind == .identifier
    }

    /// The identifier at `position` read as a keyword: not escaped, not a member name after `.`, and not an argument label
    /// (`FileKind(extension: "txt")`).
    private func keyword(at position: Int) -> String? {
        guard isIdentifier(position), !tokens[position].isEscaped, !isPunctuation(position - 1, "."),
              !isPunctuation(position + 1, ":") else { return nil }
        return tokens[position].text
    }

    /// The position after the bracket that closes the one at `open`.
    private func skipBracket(from open: Int) -> Int {
        let pairs: [String: String] = ["(": ")", "[": "]", "<": ">", "{": "}"]
        guard let close = pairs[tokens[open].text] else { return open + 1 }
        let opening = tokens[open].text
        var depth = 0
        var position = open
        while position < tokens.count {
            if tokens[position].kind == .punctuation {
                if tokens[position].text == opening { depth += 1 }
                if tokens[position].text == close {
                    // `->` inside a generic parameter clause does not close an angle bracket.
                    let isArrow = opening == "<" && position > 0 && tokens[position - 1].text == "-"
                    if !isArrow {
                        depth -= 1
                        if depth == 0 { return position + 1 }
                    }
                }
            }
            position += 1
        }
        return tokens.count
    }

    // MARK: Declarations

    private enum ScopeKind { case file, type, code }

    private struct Scope {
        let kind: ScopeKind
        /// Dotted path of the type or extended type (`type` scopes).
        let path: String
        /// Members are private: the type or extension is private.
        let membersArePrivate: Bool
        /// Members of a debug-only type: the type's declaration is what is checked.
        let membersAreSkipped: Bool
        /// A `{` in a type or file scope that no declaration it reads opened (a header shape it does not know), or a scope
        /// inside one. Its members are not read, so an `#if DEBUG` region in it is reported as unsupported.
        var isUnattributed = false
        var reportedUnattributed = false

        var isMemberScope: Bool { kind != .code }

        static func code(isUnattributed: Bool = false) -> Scope {
            Scope(kind: .code, path: "", membersArePrivate: false, membersAreSkipped: false, isUnattributed: isUnattributed)
        }
    }

    private struct PendingType {
        let path: String
        let membersArePrivate: Bool
        let membersAreSkipped: Bool
    }

    private static let typeKeywords: Set<String> = ["class", "struct", "enum", "actor", "protocol"]
    private static let modifierKeywords: Set<String> = [
        "private", "fileprivate", "internal", "public", "open", "package", "static", "class", "final", "override",
        "mutating", "nonmutating", "lazy", "weak", "unowned", "nonisolated", "isolated", "dynamic", "convenience",
        "required", "optional", "indirect", "consuming", "borrowing", "distributed", "infix", "prefix", "postfix"
    ]
    private static let keywordsAfterClassModifier: Set<String> = ["func", "var", "let", "subscript", "init", "deinit", "typealias"]
    private static let declarationKeywords: Set<String> = [
        "class", "struct", "enum", "actor", "protocol", "extension", "func", "init", "deinit", "subscript", "var", "let",
        "typealias", "associatedtype", "case", "precedencegroup", "operator"
    ]

    private func readDeclarations() {
        var scopes = [Scope(kind: .file, path: "", membersArePrivate: false, membersAreSkipped: false)]
        var pendingType: PendingType?
        /// A property or subscript was just declared: its `{` opens accessors.
        var pendingAccessors = false
        /// A function or initializer was just started: its `{` opens a body.
        var pendingBody = false
        /// An `=` was read and no `;` or declaration followed yet: every `{` up to there opens a closure of the expression
        /// (`static let a = b.map { … }.filter { … }`).
        var inExpression = false
        var position = 0
        while position < tokens.count {
            let token = tokens[position]
            if token.kind == .punctuation {
                switch token.text {
                case "{":
                    let inMemberScope = scopes.last?.isMemberScope == true
                    if let pending = pendingType, inMemberScope {
                        scopes.append(Scope(
                            kind: .type,
                            path: pending.path,
                            membersArePrivate: pending.membersArePrivate,
                            membersAreSkipped: pending.membersAreSkipped
                        ))
                        inExpression = false
                    } else {
                        let isUnattributed = inMemberScope
                            ? !(pendingAccessors || pendingBody || inExpression)
                            : scopes.last?.isUnattributed == true
                        scopes.append(.code(isUnattributed: isUnattributed))
                        // The body of `func f(x: Int = 0)` or `where T == U` ends the expression of its signature.
                        if inMemberScope, pendingBody { inExpression = false }
                    }
                    guard inMemberScope else { break }
                    pendingType = nil
                    pendingAccessors = false
                    pendingBody = false
                case "}":
                    if scopes.count > 1 {
                        scopes.removeLast()
                    } else {
                        unsupported.append("\(path):\(token.line) `}` that closes nothing")
                    }
                case ";" where scopes.last?.isMemberScope == true:
                    pendingType = nil
                    pendingAccessors = false
                    pendingBody = false
                    inExpression = false
                case "=" where scopes.last?.isMemberScope == true:
                    // A type header keeps reading past `==` in its `where` clause.
                    pendingAccessors = false
                    inExpression = true
                default:
                    break
                }
                position += 1
                continue
            }
            if lineBuild[token.line - 1] != .both, scopes.last?.isUnattributed == true,
               scopes.last?.reportedUnattributed == false {
                unsupported.append("\(path):\(token.line) #if region inside braces it cannot attribute to a declaration")
                scopes[scopes.count - 1].reportedUnattributed = true
            }
            guard let scope = scopes.last, scope.isMemberScope else {
                position += 1
                continue
            }
            guard let word = keyword(at: position) else {
                position += 1
                continue
            }
            let build = lineBuild[token.line - 1]
            let context = DeclarationContext(scope: scope, build: build, keyword: position)
            // `static let n = if case .a(let v) = e { v } else { 0 }`: the conditions of an `if` expression bind names
            // (`case`, `let`) that are not members. Its `{` opens a closure of the expression.
            if word == "if", inExpression {
                position += 1
                while position < tokens.count, !isPunctuation(position, "{"), !isPunctuation(position, ";") {
                    position = ["(", "["].contains(where: { isPunctuation(position, $0) }) ? skipBracket(from: position) : position + 1
                }
                continue
            }
            if Self.declarationKeywords.contains(word) {
                pendingBody = word == "func" || word == "init" || word == "deinit" || word == "precedencegroup"
                inExpression = false
            }
            switch word {
            case "class" where Self.keywordsAfterClassModifier.contains(keyword(at: position + 1) ?? "")
                || Self.modifierKeywords.contains(keyword(at: position + 1) ?? ""):
                position += 1
            case let typeKeyword where Self.typeKeywords.contains(typeKeyword) && isIdentifier(position + 1):
                let name = tokens[position + 1].text
                let isPrivate = record(name: name, kind: .type, context: context)
                pendingType = PendingType(
                    path: scope.path.isEmpty ? name : "\(scope.path).\(name)",
                    membersArePrivate: isPrivate,
                    membersAreSkipped: build == .debugOnly
                )
                pendingAccessors = false
                position += 2
                // `struct Buffer<let count: Int>`: a `let` in the generic parameters declares nothing in the type.
                if isPunctuation(position, "<") { position = skipBracket(from: position) }
            case "extension":
                var next = position + 1
                var extended = ""
                if isPunctuation(next, "[") {
                    // `extension [UInt8]` (SE-0361).
                    let close = skipBracket(from: next)
                    extended = tokens[next..<close].map(\.text).joined()
                    next = close
                } else if isIdentifier(next) {
                    extended = tokens[next].text
                    next += 1
                    while isPunctuation(next, "."), isIdentifier(next + 1) {
                        extended += "." + tokens[next + 1].text
                        next += 2
                    }
                } else {
                    unsupported.append("\(path):\(token.line) extension of a type it cannot read")
                    position += 1
                    continue
                }
                if isPunctuation(next, "<") { next = skipBracket(from: next) }
                if isPunctuation(next, "?") { next += 1 }
                checkModifierBuilds(before: position, build: build)
                let isPrivate = hasPrivateModifier(before: position)
                if isPunctuation(next, ":") {
                    record(name: extended, kind: .conformance, context: context)
                }
                pendingType = PendingType(path: extended, membersArePrivate: isPrivate, membersAreSkipped: false)
                pendingAccessors = false
                position = next
            case "func", "init", "subscript":
                var next = position + 1
                var name = word
                if word == "func" {
                    guard next < tokens.count else {
                        position = tokens.count
                        break
                    }
                    name = tokens[next].text
                    if tokens[next].kind == .punctuation {
                        // An operator (`static func << (lhs:rhs:)`): its name runs up to the parameter list.
                        next += 1
                        while next < tokens.count, tokens[next].kind == .punctuation, tokens[next].text != "(" {
                            name += tokens[next].text
                            next += 1
                        }
                    } else {
                        next += 1
                    }
                } else if isPunctuation(next, "?") || isPunctuation(next, "!") {
                    next += 1
                }
                if tokens.indices.contains(next), tokens[next].kind == .punctuation, tokens[next].text == "<",
                   tokens[next - 1].kind == .identifier {
                    next = skipBracket(from: next)
                }
                var labels: [String?] = []
                if isPunctuation(next, "(") {
                    let close = skipBracket(from: next)
                    labels = argumentLabels(open: next, close: close, isSubscript: word == "subscript")
                    next = close
                }
                record(name: name, kind: .callable(labels), context: context)
                pendingType = nil
                pendingAccessors = word == "subscript"
                position = next
            case "var", "let":
                for name in boundNames(after: position) {
                    record(name: name, kind: .variable, context: context)
                }
                pendingType = nil
                pendingAccessors = word == "var"
                position += 1
            case "typealias" where isIdentifier(position + 1), "associatedtype" where isIdentifier(position + 1):
                record(name: tokens[position + 1].text, kind: .typeAlias, context: context)
                position += 2
            case "precedencegroup" where isIdentifier(position + 1):
                record(name: tokens[position + 1].text, kind: .type, context: context)
                position += 2
            case "operator":
                var name = ""
                var next = position + 1
                while next < tokens.count, tokens[next].kind == .punctuation, tokens[next].line == token.line,
                      tokens[next].text != ":", tokens[next].text != ";" {
                    name += tokens[next].text
                    next += 1
                }
                record(name: name, kind: .operatorDeclaration, context: context)
                position = max(next, position + 1)
            case "case":
                var next = position + 1
                while isIdentifier(next) {
                    record(name: tokens[next].text, kind: .enumCase, context: context)
                    next += 1
                    if isPunctuation(next, "(") { next = skipBracket(from: next) }
                    if isPunctuation(next, "=") {
                        // A raw value is a literal: it ends at `,`, `;`, the line, or the braces of a one-line enum.
                        while next < tokens.count, tokens[next].line == token.line,
                              ![",", ";", "{", "}"].contains(where: { isPunctuation(next, $0) }) { next += 1 }
                    }
                    guard isPunctuation(next, ",") else { break }
                    next += 1
                }
                position = max(next, position + 1)
            default:
                position += 1
            }
        }
        if scopes.count > 1 {
            unsupported.append("\(path): braces still open at the end of the file")
        }
    }

    private struct DeclarationContext {
        let scope: Scope
        let build: Scanner.Build
        let keyword: Int
    }

    /// The names a `var` / `let` at `keyword` binds: `var a`, `var (a, b)` and `static var a = 0, b = 0`.
    private func boundNames(after keyword: Int) -> [String] {
        var names: [String] = []
        var position = keyword + 1
        let line = tokens[keyword].line
        var expectsName = true
        var depth = 0
        while position < tokens.count {
            let token = tokens[position]
            if depth == 0, token.line != line, !expectsName { break }
            if token.kind == .punctuation {
                switch token.text {
                case "(" where depth == 0 && expectsName:
                    let close = skipBracket(from: position)
                    names += ((position + 1)..<close).filter(isIdentifier).map { tokens[$0].text }
                    expectsName = false
                    position = close
                    continue
                case "(", "[": depth += 1
                case ")", "]": depth = max(depth - 1, 0)
                case "{" where depth == 0, ";" where depth == 0: return names
                case "," where depth == 0: expectsName = true
                default: break
                }
            } else if expectsName, depth == 0 {
                names.append(token.text)
                expectsName = false
            }
            position += 1
        }
        return names
    }

    /// Argument labels of a parameter list. A subscript parameter has no label unless it names one twice (`subscript(key key:)`).
    private func argumentLabels(open: Int, close: Int, isSubscript: Bool) -> [String?] {
        var labels: [String?] = []
        var segmentStart = open + 1
        var depth = 0
        func finishSegment(_ end: Int) {
            guard segmentStart < end, isIdentifier(segmentStart) else { return }
            let first = tokens[segmentStart].text
            let hasSecondName = isIdentifier(segmentStart + 1)
            if first == "_" || (isSubscript && !hasSecondName) {
                labels.append(nil)
            } else {
                labels.append(first)
            }
        }
        var position = open + 1
        while position < close - 1 {
            if tokens[position].kind == .punctuation {
                switch tokens[position].text {
                case "(", "[", "{", "<": depth += 1
                case ")", "]", "}": depth -= 1
                case ">" where !isPunctuation(position - 1, "-"): depth -= 1
                case "," where depth == 0:
                    finishSegment(position)
                    segmentStart = position + 1
                default: break
                }
            }
            position += 1
        }
        finishSegment(close - 1)
        return labels
    }

    private struct Modifier {
        /// The tokens it is written with: the word, or the `@` and dotted name of an attribute, and the `)` of its arguments.
        let positions: [Int]
        /// The modifier word (`private`), or the last part of the attribute name (`MainActor` of `@_Concurrency.MainActor`).
        let name: String
        let isAttribute: Bool
        let hasArguments: Bool
    }

    /// Attributes that change how a declaration is compiled, not what callers can do with it.
    private static let attributesThatKeepTheInterface: Set<String> = [
        "inline", "_optimize", "_effects", "discardableResult", "inlinable", "usableFromInline"
    ]

    /// The modifiers and attributes in front of a declaration keyword, nearest first. A modifier word at the end of a line
    /// counts only when nothing but modifiers and attributes come before it on that line (`case open` is not a modifier of
    /// the `case` on the next line; a `nonisolated(unsafe)` line is); an attribute can be on an earlier line.
    private func modifiers(before keyword: Int) -> [Modifier] {
        var modifiers: [Modifier] = []
        var position = keyword - 1
        while position >= 0 {
            var head = position
            var close: Int?
            if isPunctuation(position, ")"), let open = matchingOpen(of: position) {
                close = position
                head = open - 1
            }
            let arguments = close.map { [$0] } ?? []
            if let word = self.keyword(at: head), Self.modifierKeywords.contains(word),
               tokens[position].line == tokens[position + 1].line || startsModifierLine(head) {
                modifiers.append(Modifier(positions: [head] + arguments, name: word, isAttribute: false, hasArguments: close != nil))
                position = head - 1
            } else if isIdentifier(head) {
                var first = head
                while isPunctuation(first - 1, "."), isIdentifier(first - 2) { first -= 2 }
                guard isPunctuation(first - 1, "@") else { break }
                modifiers.append(Modifier(
                    positions: Array((first - 1)...head) + arguments,
                    name: tokens[head].text,
                    isAttribute: true,
                    hasArguments: close != nil
                ))
                position = first - 2
            } else {
                break
            }
        }
        return modifiers
    }

    /// Only modifiers and attributes come before `head` on its line: the token before it is on an earlier line and does not
    /// continue an expression or a list (`case idle,` / `open`, `"x" +` / `prefix`), or is a modifier word, an attribute
    /// name, or the `)` of their arguments.
    private func startsModifierLine(_ head: Int) -> Bool {
        var before = head - 1
        guard before >= 0, tokens[before].line == tokens[head].line else {
            let continuesExpression = before >= 0 && tokens[before].kind == .punctuation
                && ",=+-*/%&|^~<.:([".contains(tokens[before].text)
            return !continuesExpression
        }
        if isPunctuation(before, ")"), let open = matchingOpen(of: before) { before = open - 1 }
        if let word = keyword(at: before), Self.modifierKeywords.contains(word) { return true }
        var first = before
        while isPunctuation(first - 1, "."), isIdentifier(first - 2) { first -= 2 }
        return isIdentifier(before) && isPunctuation(first - 1, "@")
    }

    /// `private` / `fileprivate` among the modifiers in front of a declaration keyword (`private(set)` is not private).
    private func hasPrivateModifier(before keyword: Int) -> Bool {
        modifiers(before: keyword).contains {
            !$0.isAttribute && ($0.name == "private" || $0.name == "fileprivate") && !$0.hasArguments
        }
    }

    /// An attribute or modifier that only some builds compile (`#if !DEBUG` around `@available(*, unavailable)`) changes
    /// what callers can do with a declaration that every build has.
    private func checkModifierBuilds(before keyword: Int, build: Scanner.Build) {
        guard checkedModifierKeywords.insert(keyword).inserted else { return }
        let positions = modifiers(before: keyword)
            .filter { !($0.isAttribute && Self.attributesThatKeepTheInterface.contains($0.name)) }
            .flatMap(\.positions)
        if let position = positions.first(where: { lineBuild[tokens[$0].line - 1] != build }) {
            unsupported.append("\(path):\(tokens[position].line) attribute or modifier that only some builds compile")
        }
    }

    @discardableResult
    private func record(name: String, kind: Scanner.Kind, context: DeclarationContext) -> Bool {
        checkModifierBuilds(before: context.keyword, build: context.build)
        let isPrivate = context.scope.membersArePrivate || hasPrivateModifier(before: context.keyword)
        guard !context.scope.membersAreSkipped else { return isPrivate }
        declarations.append(.init(
            path: path,
            line: tokens[context.keyword].line,
            typePath: context.scope.path,
            name: name,
            kind: kind,
            build: context.build,
            isPrivate: isPrivate
        ))
        return isPrivate
    }

    private func matchingOpen(of close: Int) -> Int? {
        var depth = 0
        var position = close
        while position >= 0 {
            if tokens[position].kind == .punctuation {
                if tokens[position].text == ")" { depth += 1 }
                if tokens[position].text == "(" {
                    depth -= 1
                    if depth == 0 { return position }
                }
            }
            position -= 1
        }
        return nil
    }
}

// MARK: - Swift text

enum SMBSwiftCodeText {
    static func isIdentifierHead(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z")) || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
            || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "$") || byte >= 0x80
    }

    static func isIdentifierBody(_ byte: UInt8) -> Bool {
        isIdentifierHead(byte) || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
    }

    /// Space, tab, carriage return, vertical tab, form feed, or either byte of U+00A0 (no-break space).
    static func isHorizontalSpace(_ bytes: [UInt8], at index: Int) -> Bool {
        switch bytes[index] {
        case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\r"), 0x0B, 0x0C: return true
        case 0xC2: return index + 1 < bytes.count && bytes[index + 1] == 0xA0
        case 0xA0: return index > 0 && bytes[index - 1] == 0xC2
        default: return false
        }
    }

    private enum Context {
        case code(parenDepth: Int, isInterpolation: Bool)
        case string(multiline: Bool, hashes: Int)
        case blockComment(depth: Int)
    }

    /// The same bytes with comments and the text of string literals replaced by spaces (line breaks kept, so line numbers
    /// do not move). The code inside a string interpolation is kept. `problem` names what it could not read: a comment or
    /// string that does not end, or a regex literal (`#/…/#`; a bare `/…/` literal is not recognized).
    static func blankingCommentsAndStrings(_ source: [UInt8]) -> (code: [UInt8], problem: String?) {
        var output = source
        var problem: String?
        var stack: [Context] = [.code(parenDepth: 0, isInterpolation: false)]
        var index = 0
        let count = source.count
        func blank(_ range: Range<Int>) {
            for position in range where position < count && output[position] != UInt8(ascii: "\n") {
                output[position] = UInt8(ascii: " ")
            }
        }
        func hashes(from position: Int) -> Int {
            var end = position
            while end < count, source[end] == UInt8(ascii: "#") { end += 1 }
            return end - position
        }
        func matches(_ first: UInt8, _ second: UInt8, at position: Int) -> Bool {
            position + 1 < count && source[position] == first && source[position + 1] == second
        }
        let slash = UInt8(ascii: "/")
        let star = UInt8(ascii: "*")
        let quoteByte = UInt8(ascii: "\"")
        while index < count {
            switch stack[stack.count - 1] {
            case .blockComment(let depth):
                if matches(star, slash, at: index) {
                    blank(index..<(index + 2))
                    index += 2
                    if depth == 1 { stack.removeLast() } else { stack[stack.count - 1] = .blockComment(depth: depth - 1) }
                } else if matches(slash, star, at: index) {
                    blank(index..<(index + 2))
                    index += 2
                    stack[stack.count - 1] = .blockComment(depth: depth + 1)
                } else {
                    blank(index..<(index + 1))
                    index += 1
                }
            case .string(let multiline, let hashCount):
                let byte = source[index]
                if byte == UInt8(ascii: "\\"), hashes(from: index + 1) >= hashCount {
                    let afterHashes = index + 1 + hashCount
                    if afterHashes < count, source[afterHashes] == UInt8(ascii: "(") {
                        blank(index..<(afterHashes + 1))
                        stack.append(.code(parenDepth: 0, isInterpolation: true))
                        index = afterHashes + 1
                    } else {
                        blank(index..<min(afterHashes + 1, count))
                        index = afterHashes + 1
                    }
                } else if byte == quoteByte {
                    let quotes = multiline ? 3 : 1
                    let closes = (0..<quotes).allSatisfy { index + $0 < count && source[index + $0] == quoteByte }
                        && hashes(from: index + quotes) >= hashCount
                    if closes {
                        blank(index..<(index + quotes + hashCount))
                        index += quotes + hashCount
                        stack.removeLast()
                    } else {
                        blank(index..<(index + 1))
                        index += 1
                    }
                } else if !multiline, byte == UInt8(ascii: "\n") {
                    // Swift does not allow it; a bare regex literal such as `/"/` reads as a string opening here.
                    problem = problem ?? "single-line string literal that goes on to the next line (a bare regex literal?)"
                    index += 1
                } else {
                    blank(index..<(index + 1))
                    index += 1
                }
            case .code(let parenDepth, let isInterpolation):
                let byte = source[index]
                if matches(slash, slash, at: index) {
                    while index < count, source[index] != UInt8(ascii: "\n") {
                        blank(index..<(index + 1))
                        index += 1
                    }
                } else if matches(slash, star, at: index) {
                    blank(index..<(index + 2))
                    index += 2
                    stack.append(.blockComment(depth: 1))
                } else if byte == UInt8(ascii: "#") || byte == quoteByte {
                    let hashCount = byte == UInt8(ascii: "#") ? hashes(from: index) : 0
                    let quote = index + hashCount
                    if hashCount > 0, quote < count, source[quote] == slash {
                        problem = problem ?? "regex literal"
                    }
                    guard quote < count, source[quote] == quoteByte else {
                        index += max(hashCount, 1)
                        continue
                    }
                    let multiline = matches(quoteByte, quoteByte, at: quote) && quote + 2 < count && source[quote + 2] == quoteByte
                    let opening = quote + (multiline ? 3 : 1)
                    blank(index..<opening)
                    stack.append(.string(multiline: multiline, hashes: hashCount))
                    index = opening
                } else if byte == UInt8(ascii: "(") {
                    stack[stack.count - 1] = .code(parenDepth: parenDepth + 1, isInterpolation: isInterpolation)
                    index += 1
                } else if byte == UInt8(ascii: ")") {
                    if isInterpolation, parenDepth == 0 {
                        blank(index..<(index + 1))
                        stack.removeLast()
                    } else {
                        stack[stack.count - 1] = .code(parenDepth: max(parenDepth - 1, 0), isInterpolation: isInterpolation)
                    }
                    index += 1
                } else {
                    index += 1
                }
            }
        }
        if stack.count != 1 {
            problem = problem ?? "comment or string literal that does not end"
        }
        return (output, problem)
    }
}
