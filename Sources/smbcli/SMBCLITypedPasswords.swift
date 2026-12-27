import Foundation
import SMBee

/// The passwords typed on smbcli's command line, to keep them off stderr (issue 349): ArgumentParser quotes an argument it
/// could not place as it was typed, and a URL typed where a local path belongs comes back in the error or the warning
/// about that path.
///
/// It hides what looks like a password where it was typed: `user:password` in a URL, and a value of `--password-stdin`.
/// Issue 349 lists the forms it cannot tell from another argument.
struct SMBCLITypedPasswords: Sendable {
    static let ofThisProcess = SMBCLITypedPasswords(in: CommandLine.arguments)

    /// The longest first: a user info that begins another one would cut it and leave the rest of its password.
    private let masks: [(typed: String, shown: String)]

    init(in arguments: [String]) {
        var shown: [String: String] = [:]
        for userInfo in arguments.flatMap(Self.userInfos) {
            for form in Self.writtenForms(of: String(userInfo)) {
                shown[form] = userInfo.hasSuffix("@") ? "***@" : "***"
            }
        }
        for value in Self.valuesOfPasswordStdin(in: arguments) {
            // With its quotes: a short value would be found inside other words.
            for form in Self.writtenForms(of: "'\(value)'") {
                shown[form] = "'***'"
            }
        }
        masks = shown.map { (typed: $0.key, shown: $0.value) }.sorted { $0.typed.utf8.count > $1.typed.utf8.count }
    }

    /// `text` as it is about to reach stderr, its terminal controls escaped already.
    func hidden(in text: String) -> String {
        masks.reduce(text) { $0.replacingOccurrences(of: $1.typed, with: $1.shown) }
    }

    /// The parts of a URL (`smb://user:password@host`) that can hold a password.
    ///
    /// It does not ask `SMBURLParser`: a password typed without percent-encoding can hold `@`, `/`, `#` or `?`, which end
    /// it early for the parser or make it refuse the URL. So everything up to the last `@` goes, a path that holds an
    /// `@` included, and a URL without an `@` keeps nothing after its `//` but a host and a port.
    private static func userInfos(in argument: String) -> [Substring] {
        // `--option=value`: ArgumentParser quotes the value alone.
        let value = argument.trimmingPrefix(/-[^=]*=/)
        let scheme = endOfScheme(in: value)
        // `/backup/10:00@nas.sql` is a local file, `user:password@host` a URL without its scheme.
        guard scheme != nil || !saysItIsALocalPath(value) else { return [] }
        let rest = value[(scheme ?? value.startIndex)...]
        let whole: Substring
        if let at = rest.lastIndex(of: "@") {
            whole = rest[...at]
        } else if scheme != nil, let host = components(of: rest).first, !isHost(host) {
            whole = rest
        } else {
            return []
        }
        guard !isHost(whole) else { return [] }
        return [whole] + componentsToHideAlone(in: rest)
    }

    /// Foundation names a single component of a path and `watch` drops the first one, so the component where the password
    /// begins and the ones that end with an `@` also go alone: `user:S3` and `CRET@` of `user:S3/CRET@host`. One in the
    /// middle can be a single letter, and hiding it would hide that letter in every other word.
    private static func componentsToHideAlone(in rest: Substring) -> [Substring] {
        var hidden: [Substring] = []
        for component in components(of: rest).drop(while: isHost) {
            let end = userInfoInFrontOfAHost(in: component)
            let part = end ?? component
            if hidden.isEmpty || part.hasSuffix("@") { hidden.append(part) }
            if end != nil { break }
        }
        // `user:S3CRET/@host` ends with an `@` alone, which is in every other URL too.
        return hidden.filter { $0 != "@" }
    }

    /// `CRET@` of `CRET@host`. The `@` of `user@corp.example:S3` is in the user name and the one of `S3@` in the password:
    /// no host follows them.
    private static func userInfoInFrontOfAHost(in component: Substring) -> Substring? {
        guard let at = component.lastIndex(of: "@") else { return nil }
        let host = component[at...].dropFirst()
        return !host.isEmpty && isHost(host) ? component[...at] : nil
    }

    /// `--password-stdin` takes no value, so a password typed as one is quoted as unexpected, or taken for an argument
    /// that is missing. In a correct command the next argument follows it too: a URL and a `./path` stay readable.
    private static func valuesOfPasswordStdin(in arguments: [String]) -> [Substring] {
        let option = "--password-stdin"
        let joined = arguments.filter { $0.hasPrefix(option + "=") }.map { $0.dropFirst(option.count + 1) }
        let following = zip(arguments, arguments.dropFirst())
            .filter { $0 == option && !$1.hasPrefix("-") }
            .map { $1[...] }
            .filter { endOfScheme(in: $0) == nil && !saysItIsALocalPath($0) }
        return joined + following
    }

    /// Where the scheme of a URL ends. `smb//`, `smb:/` and `//` are the scheme mistyped.
    private static func endOfScheme(in value: Substring) -> Substring.Index? {
        value.prefixMatch(of: /(?i)(?:[a-z][a-z0-9+.\-]*:|smb)?\/\/|smb:\//)?.range.upperBound
    }

    private static func saysItIsALocalPath(_ value: Substring) -> Bool {
        value.starts(with: /\.{0,2}(?:\/|$)/)
    }

    /// Whether `text` is a host, with or without a port. More than digits after a `:` can be a password.
    private static func isHost(_ text: Substring) -> Bool {
        text.wholeMatch(of: /(?:\[[^\]]*\]|[^:]*)(?::[0-9]*)?/) != nil
    }

    private static func components(of path: Substring) -> [Substring] {
        path.utf8.split(separator: UInt8(ascii: "/")).map { Substring($0) }
    }

    /// `text` as it was typed, as a share or a path of the URL is named (percent-decoded), and as Foundation writes it in the
    /// error of a local file: the name of the file, on Darwin with `/` for `:`, and its URL, where a relative path has the
    /// `:` of its first component encoded too. Each of them as a line, as a part of a text of several lines, and inside a
    /// string of the JSON error object.
    private static func writtenForms(of text: String) -> [String] {
        let decoded = text.removingPercentEncoding ?? text
        let relativeURL = URL(fileURLWithPath: text, isDirectory: false).relativeString
        let absoluteURL = URL(fileURLWithPath: "/" + text, isDirectory: false).relativeString.dropFirst("file:///".count)
        return [text, decoded, text.replacingOccurrences(of: ":", with: "/"), relativeURL, String(absoluteURL)].flatMap {
            [SMBCLIOutput.terminalSafeLine($0), SMBCLIOutput.terminalSafeText($0), SMBCLIOutput.terminalSafeText(jsonEscaped($0))]
        }
    }

    private static func jsonEscaped(_ text: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [text]), let array = String(data: data, encoding: .utf8) else {
            return text
        }
        return String(array.dropFirst(2).dropLast(2))
    }
}
