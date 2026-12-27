import ArgumentParser
import SMBee

/// An SMB URL argument, with the form `run()` parses it in.
enum SMBCLIURLArgument {
    case server(String)
    case share(String)
}

/// A command that takes SMB URLs. Its `validate()` parses them while the command line is parsed, so a malformed URL ends as
/// an argument mistake with the command's usage (issue 224) rather than as a failure of `run()`. A command that writes its
/// own `validate()` calls `validateSMBURLs(_:)` from it; `SMBCLIURLValidationTests` sends a malformed URL to every subcommand.
protocol SMBCLIURLCommand: ParsableArguments {
    var smbURLArguments: [SMBCLIURLArgument] { get }
}

extension SMBCLIURLCommand {
    func validate() throws {
        try validateSMBURLs(smbURLArguments)
    }
}

/// The message keeps the parser's reason and leaves the URL out: its user info may hold a password.
func validateSMBURLs(_ arguments: [SMBCLIURLArgument]) throws {
    for argument in arguments {
        do {
            switch argument {
            case let .server(value):
                _ = try SMBURLParser.parseServerURL(value)
            case let .share(value):
                _ = try SMBURLParser.parseReadURL(value)
            }
        } catch let SMBCodecError.invalidValue(reason) {
            throw ValidationError("invalid SMB URL: \(reason)")
        } catch {
            throw ValidationError("invalid SMB URL")
        }
    }
}

/// `get` creates the directories of its destination, so a URL typed there would become a directory named after it, its
/// password included, and end as a success. `mget` has no such check: the directory it saves to must exist.
///
/// `file:` is refused with or without `//`: whether Foundation drops it from the path depends on the SDK the build links.
/// `SMBCLITypedPasswords` also takes `//nas/b` and `user:password@nas/b` for a URL, since hiding too much breaks no
/// command. Refusing them would break `"$dir/b"` where `dir` is `/`, and a local name like `db_10:00@host.sql`.
func validateLocalDestination(_ path: String) throws {
    guard path.starts(with: /(?i)[a-z][a-z0-9+.\-]*:\/\/|(?:smb|file):/) else { return }
    let copyHint = path.lowercased().hasPrefix("smb:") ? " To copy within a share, use cp." : ""
    throw ValidationError("Local destination must be a path, not a URL.\(copyHint) If the name itself begins this way, put ./ in front of it")
}

extension Probe: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.server(url)] }
}

extension Shares: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.server(url)] }
}

extension List: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(url)] }
}

extension Ping: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(url)] }
}

extension Watch: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(url)] }
}

extension Dfs: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(url)] }
}

extension Stat: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(url)] }
}

extension Readlink: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(url)] }
}

extension DiskFree: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(url)] }
}

extension Sparse: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(url)] }
}

extension ByteRangeLock: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(url)] }
}

extension ACL: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(url)] }
}

extension SetACL: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(url)] }
}

extension Cat: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(url)] }
}

extension MakeDirectory: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(url)] }
}

extension Remove: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(url)] }
}

extension Move: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(source), .share(destination)] }
}

extension Copy: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(source), .share(destination)] }
}

extension Get: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(source)] }
}

extension Put: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(destination)] }
}

extension MGet: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(remoteDirectory)] }
}

extension MPut: SMBCLIURLCommand {
    var smbURLArguments: [SMBCLIURLArgument] { [.share(remoteDirectory)] }
}
