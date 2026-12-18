import ArgumentParser
import Foundation
import SMBee

struct AuthOptions: ParsableArguments {
    @Option(help: "NTLM domain/workgroup")
    var domain: String = ""

    @Option(help: "NT hash as 32 hexadecimal characters")
    var ntHash: String?

    @Flag(help: "Read password from standard input")
    var passwordStdin = false

    @Flag(help: "Authenticate anonymously. A URL without a user also connects anonymously, with a warning on stderr")
    var anonymous = false

    @Flag(help: "Alias for --anonymous")
    var guest = false

    var usesAnonymousAuthentication: Bool {
        anonymous || guest
    }
}

func makeReadEndpointAndCredential(url: String, auth: AuthOptions) throws -> (SMBURLParser.ReadURL, SMBCredential) {
    try makeEndpointAndCredential(url: url, auth: auth)
}

func makeEndpointAndCredential(url: String, auth: AuthOptions) throws -> (SMBURLParser.ReadURL, SMBCredential) {
    let endpoint = try SMBURLParser.parseReadURL(url)
    return (endpoint, try makeCredential(username: endpoint.username, password: endpoint.password, auth: auth))
}

/// The server-URL counterpart of `makeEndpointAndCredential`, for subcommands that take `smb://user[:pass]@host` without a share.
func makeServerEndpointAndCredential(url: String, auth: AuthOptions) throws -> (SMBURLParser.ServerURL, SMBCredential) {
    let endpoint = try SMBURLParser.parseServerURL(url)
    return (endpoint, try makeCredential(username: endpoint.username, password: endpoint.password, auth: auth))
}

/// `environment` and `warn` stay injectable so tests never need a real user environment or terminal.
func makeCredential(
    username: String?,
    password urlPassword: String?,
    auth: AuthOptions,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    warn: (String) -> Void = { writeStandardErrorLine("Warning: \($0)") }
) throws -> SMBCredential {
    switch try selectCredential(username: username, urlPassword: urlPassword, auth: auth, environment: environment) {
    case let .ready(credential):
        return credential
    case .implicitAnonymous:
        warn("the SMB URL has no username, so smbcli connects anonymously (pass --anonymous to say so)")
        return .anonymous
    case let .readPassword(username, input):
        guard let password = try readPassword(from: input) else {
            throw ValidationError("Set SMB_PASSWORD, SMB_NT_HASH, pass --password-stdin/--nt-hash, or include a password in the SMB URL")
        }
        return SMBCredential(username: username, password: password, domain: auth.domain)
    }
}

enum CredentialSelection {
    case ready(SMBCredential)
    case implicitAnonymous
    case readPassword(username: String, input: PasswordInput)
}

enum PasswordInput: Equatable {
    case standardInput
    case terminalIfAvailable
}

/// Selection alone never checks whether stdin is a terminal, prints a notice, or reads a password. Keep the order
/// from issues 161 and 228: validate the hash before checking its conflicts, and use URL password > stdin > env > tty.
func selectCredential(
    username: String?,
    urlPassword: String?,
    auth: AuthOptions,
    environment: [String: String]
) throws -> CredentialSelection {
    let givesSecret = urlPassword != nil || auth.ntHash != nil || auth.passwordStdin
        || environment["SMB_PASSWORD"] != nil || environment["SMB_NT_HASH"] != nil
    if auth.usesAnonymousAuthentication {
        guard username?.isEmpty != false, !givesSecret else {
            throw ValidationError("--anonymous cannot be combined with a username, password, or NT hash")
        }
        return .ready(.anonymous)
    }
    guard let username, !username.isEmpty else {
        // A URL without a user connects anonymously (done/044 keeps that for scripts), and says so: a forgotten user
        // otherwise shows only as the server's refusal, or as an anonymous session the user did not mean (issue 228).
        guard !givesSecret else {
            throw ValidationError("A password or NT hash was given, but the SMB URL has no username (smb://user@host/share)")
        }
        return .implicitAnonymous
    }
    if let value = auth.ntHash ?? environment["SMB_NT_HASH"] {
        let ntHash = try parseNTHash(value)
        guard urlPassword == nil, !auth.passwordStdin, environment["SMB_PASSWORD"] == nil else {
            throw ValidationError("Use either an NT hash or a password, not both")
        }
        return try .ready(SMBCredential(username: username, ntHash: ntHash, domain: auth.domain))
    }
    if let urlPassword {
        return .ready(SMBCredential(username: username, password: urlPassword, domain: auth.domain))
    }
    if auth.passwordStdin {
        return .readPassword(username: username, input: .standardInput)
    }
    if let password = environment["SMB_PASSWORD"] {
        return .ready(SMBCredential(username: username, password: password, domain: auth.domain))
    }
    return .readPassword(username: username, input: .terminalIfAvailable)
}

private func readPassword(from input: PasswordInput) throws -> String? {
    switch input {
    case .standardInput:
        // Only when a person types it: a password piped in arrives without being asked for.
        if isatty(STDIN_FILENO) != 0 {
            writeWaitingNotice("Reading the password from stdin; finish with Ctrl-D.")
        }
        return try standardInputPassword(FileHandle.standardInput.readDataToEndOfFile())
    case .terminalIfAvailable:
        // A piped command without an explicit input source still reports the missing password instead of prompting.
        return isatty(STDIN_FILENO) != 0 ? try promptPasswordInteractively() : nil
    }
}

/// Line breaks at either end (the one a shell's `echo` or a file adds) are not part of the password; other whitespace is.
func standardInputPassword(_ data: Data) throws -> String {
    guard let password = String(data: data, encoding: .utf8) else {
        throw ValidationError("Password from stdin must be valid UTF-8")
    }
    return password.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
}

private func promptPasswordInteractively() throws -> String {
    // getpass は /dev/tty から echo 無効で読み、末尾改行を含めない。
    // Glibc/Darwin 双方で利用可能。
    guard let raw = getpass("SMB password: ") else {
        throw ValidationError("Failed to read password from the terminal")
    }
    return String(cString: raw)
}

func parseNTHash(_ value: String) throws -> [UInt8] {
    let hex = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard hex.count == 32 else {
        throw ValidationError("NT hash must be 32 hexadecimal characters")
    }
    var bytes: [UInt8] = []
    bytes.reserveCapacity(16)
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        guard let byte = UInt8(hex[index..<next], radix: 16) else {
            throw ValidationError("NT hash must contain only hexadecimal characters")
        }
        bytes.append(byte)
        index = next
    }
    return bytes
}
