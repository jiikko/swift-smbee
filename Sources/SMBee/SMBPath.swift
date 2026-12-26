import Foundation

// `rawValue` here and on `SMBPath` is a `public var`, so a validated value can be changed by assignment. Removing the setter
// breaks the public API; decide it, and whether `SMBPath` (no public API takes it) stays public, together with
// `SMBReparsePoint.kind`'s setter when breaking changes are next taken (docs/api-stability.md "Breaking changes", issue 155).
public struct SMBShareName: Equatable, Sendable {
    public var rawValue: String

    public init(_ value: String) throws {
        switch SMBPath.componentProblem(value) {
        case .empty: throw SMBCodecError.invalidValue("SMB share name must not be empty")
        case .dotOrDotDot: throw SMBCodecError.invalidValue("SMB share name must not be . or ..")
        case .separator: throw SMBCodecError.invalidValue("SMB share name must not contain path separators")
        case .nul: throw SMBCodecError.invalidValue("SMB share name must not contain NUL")
        case nil: rawValue = value
        }
    }
}

package enum SMBPathComponentProblem: Equatable, Sendable {
    case empty
    case dotOrDotDot
    case separator
    case nul

    /// Completes "the name ..." in a refusal of a name the server sent (issue 302).
    package var reason: String {
        switch self {
        case .empty: "is empty"
        case .dotOrDotDot: "is . or .."
        case .separator: "holds a path separator"
        case .nul: "holds a NUL character"
        }
    }
}

public struct SMBPath: Equatable, Sendable {
    static let maxRecursionDepth = 64

    public var rawValue: String

    package static func splitSMBPathComponents(_ value: String) -> [String] {
        SMBPathSeparator.split(value, kind: .smb)
    }

    package static func replacingSMBPathSeparators(_ value: String, with replacement: String) -> String {
        SMBPathSeparator.replacingSeparators(value, kind: .smb, with: replacement)
    }

    public init(_ value: String) throws {
        rawValue = try Self.normalize(value)
    }

    public static func normalize(_ value: String) throws -> String {
        let trimmed = SMBPathSeparator.trimmingBoundarySeparators(value, kind: .smb)
        guard !trimmed.isEmpty else { return "" }
        let parts = SMBPathSeparator.split(trimmed, kind: .smb, omittingEmptySubsequences: false)
        var normalized: [String] = []
        normalized.reserveCapacity(parts.count)
        for component in parts {
            switch componentProblem(component) {
            case .empty: throw SMBCodecError.invalidValue("SMB path must not contain empty components")
            case .dotOrDotDot: throw SMBCodecError.invalidValue("SMB path must not contain . or .. components")
            case .separator: preconditionFailure("split(kind: .smb) leaves no separator in a component")
            case .nul: throw SMBCodecError.invalidValue("SMB path must not contain NUL")
            case nil: normalized.append(component)
            }
        }
        return normalized.joined(separator: "\\")
    }

    public static func join(_ parent: String, _ child: String) throws -> String {
        let normalizedParent = try normalize(parent)
        let normalizedChild = try normalize(child)
        guard !normalizedChild.isEmpty else { return normalizedParent }
        if normalizedParent.isEmpty { return normalizedChild }
        return "\(normalizedParent)\\\(normalizedChild)"
    }

    /// What makes `name` unusable as one component of an SMB path (a share name, a file name, a directory entry name),
    /// or nil. NUL is refused because MS-FSCC 2.1.5.2 does not allow it in a file name.
    package static func componentProblem(_ name: String) -> SMBPathComponentProblem? {
        if name.isEmpty { return .empty }
        if name == "." || name == ".." { return .dotOrDotDot }
        if SMBPathSeparator.contains(name, kind: .smb) { return .separator }
        if name.unicodeScalars.contains(where: { $0.value == 0 }) { return .nul }
        return nil
    }

    package static func validateDirectoryEntryName(_ name: String) throws {
        if let problem = componentProblem(name) {
            // debugDescription escapes C0 control characters and DEL, which a server-sent name may hold. It leaves
            // bidirectional controls (U+202E) as they are; smbcli escapes those when it prints (issue 167).
            throw SMBCodecError.invalidValue("invalid directory entry name \(name.debugDescription): it \(problem.reason)")
        }
    }

    static func validateDirectoryCopyTarget(fromPath: String, toPath: String) throws {
        let source = try normalize(fromPath)
        let destination = try normalize(toPath)
        guard !source.isEmpty else {
            throw SMBError.invalidRecursion("destination is inside source directory")
        }
        let foldedSource = canonicalComparisonComponents(source)
        let foldedDestination = canonicalComparisonComponents(destination)
        guard foldedDestination != foldedSource,
              !foldedDestination.starts(with: foldedSource) else {
            throw SMBError.invalidRecursion("destination is inside source directory")
        }
    }

    /// When a directory is copied into one of its ancestors (`a\b` into `a`), the copy of the child at the source's own
    /// relative path `r` (`b`) writes into the source itself, before the source's files are read: with `overwrite`, files
    /// the copy has not read yet are replaced (issue 250, measured on Samba). Returns `source\r`, the path whose existence
    /// decides it, or nil when the destination is not an ancestor. Folds case and Unicode normalization like the checks above.
    static func ancestorCopyOverlapPath(fromPath: String, toPath: String) throws -> String? {
        let source = try normalize(fromPath)
        let destination = try normalize(toPath)
        let foldedSource = canonicalComparisonComponents(source)
        let foldedDestination = canonicalComparisonComponents(destination)
        guard foldedSource.count > foldedDestination.count, foldedSource.starts(with: foldedDestination) else {
            return nil
        }
        let relative = SMBPathSeparator.split(source, kind: .backslash).dropFirst(foldedDestination.count)
        return try join(source, relative.joined(separator: "\\"))
    }

    /// With `overwrite` the destination CREATE uses OVERWRITE_IF and the source is opened with full share access, so copying a
    /// file onto itself truncates the source to zero length before it is read (issue 159, measured on Samba, also for a path
    /// that differs only in case). Without `overwrite` the destination CREATE fails with a name collision and nothing is lost.
    /// Names that differ but reach the same file (8.3 short names, hard links, symlinks the server follows, the `::$DATA`
    /// stream name on servers that accept it) are not detected: issue 159 accepted this instead of opening the source
    /// deny-write, which would refuse to copy a file another client is writing. The comparison folds case and Unicode
    /// normalization like the directory check, so it also refuses some pairs a case-sensitive server keeps apart.
    package static func validateFileCopyTarget(fromPath: String, toPath: String, overwrite: Bool) throws {
        guard overwrite else { return }
        guard canonicalComparisonComponents(try normalize(fromPath)) != canonicalComparisonComponents(try normalize(toPath)) else {
            throw SMBCodecError.invalidValue("copy destination is the source file")
        }
    }

    /// A recursive delete of the share root would empty the whole share: the shape of
    /// `smbcli rm -r smb://host/share` with a forgotten or empty path (issue 157).
    static func validateRecursiveDeleteTarget(_ path: String) throws {
        guard try !normalize(path).isEmpty else {
            throw SMBError.invalidRecursion("refusing to recursively delete the share root")
        }
    }

    private static func canonicalComparisonComponents(_ path: String) -> [String] {
        SMBPathSeparator.split(path, kind: .backslash).map {
            $0
                .precomposedStringWithCanonicalMapping
                .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .precomposedStringWithCanonicalMapping
        }
    }

    package static func validateRecursionDepth(_ depth: Int) throws {
        guard depth <= maxRecursionDepth else {
            throw SMBError.invalidRecursion("recursion depth exceeded \(maxRecursionDepth)")
        }
    }
}
