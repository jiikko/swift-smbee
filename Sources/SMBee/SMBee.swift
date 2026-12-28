import Foundation

/// SMBee 🐝 — a pure-Swift SMB2/3 client.
///
/// SMBee implements the SMB protocol, its framing, the NTLMv2 exchange, and SMB3 signing and encryption itself; the
/// cryptographic primitives come from CommonCrypto or swift-crypto. It talks to SMB 3.x servers (macOS, Windows, Samba).
///
/// ## Existing destinations
///
/// When the destination already exists, the operations go different ways if the argument is omitted (issue 226):
/// download and upload write over it (`overwrite: true`), while copy and rename (`overwrite: false`) fail. Pass the
/// argument to choose. Copy with `overwrite: true` refuses a `toPath` that is the same path as `fromPath`, ignoring
/// letter case; rename does not, whatever `overwrite` says, and the server decides. A directory is written over file by file and keeps the
/// files that only the destination has, except an `atomic` directory download, which replaces the whole local directory.
/// When installing a downloaded file, an existing directory at its destination is a conflict even with `overwrite: true`,
/// unless `skipExisting` skips it.
/// Outside `atomic`, a single-file `resume` continues an existing file whatever `overwrite` says, and `skipExisting`
/// skips an existing item. A directory `resume` enters existing directories and skips the files of the same size; a
/// file of another size is replaced when `overwrite` is true, even with `skipExisting`, and otherwise skipped with
/// `skipExisting` or failed (issue 225). `smbcli` names the same choice `--replace` / `--no-replace` in `get`, `put`,
/// `cp`, and `mv`.
/// When `skipExisting` takes precedence in a non-atomic recursive download, whatever holds a destination's name is kept
/// and reported as `.skip`: a file, a directory, or a symbolic link, also a dangling one, which is not followed. An item
/// that was there before is skipped without a transfer, and one created during the transfer when the file is installed.
/// With `resume`, a directory is entered even with `skipExisting`, so a dangling link at its name fails. Where the volume has neither an exclusive rename nor hard links (exFAT on macOS), the name
/// is checked just before an ordinary rename, so a file or symbolic link created in between can still be replaced there.
///
/// An upload or a copy writes into its destination as it goes, so a failure leaves an existing destination partly
/// written (issue 192). A destination that the failed transfer created is deleted again when the server numbers its files
/// (FileInternalInformation) and the path still names that file, so a later `resume: true` starts from the first byte.
/// A single-file `resume` upload keeps what it wrote, for the next resume to continue.
///
/// `atomicReplace: true` writes to a temporary `.smbee-<UUID>.tmp` beside the destination and renames it over the
/// destination once complete, so a failure leaves the destination as it was. The single-file uploads and `copy` of
/// ``SMBClientSession`` and the one-shot ones take it; both `copyDirectory` and `uploadDirectory` do not. The result is a new file: the old file's ID, creation time, ACL, and alternate data streams
/// are not kept, other hard links keep the old contents, and CHANGE_NOTIFY watchers see the temporary file created and
/// written, then renamed, instead of a write to the destination. It needs permission to
/// create and rename in the destination's directory and room for a second copy, it finds a directory at the destination
/// or an `overwrite: false` collision only after the transfer, and the rename can fail while another client holds the
/// destination open (Samba let it through an open that shares delete access). `resume` and `atomicReplace` cannot be
/// combined. A directory upload with `resume` uploads each file with `atomicReplace`, so it needs the same permissions.
///
/// The cleanup after a failure is best effort. At the session's cleanup timeout it stops sending requests, and the
/// failed call returns once the request already sent gets its response, or after 60 seconds, when SMBee gives up on that
/// response and ends the connection. When the cleanup does not finish, a `.smbee-<UUID>.tmp` or a partly written new
/// file can remain, and the connection's warning handler (`upload_cleanup_incomplete`) and the
/// debug and perf logs (`[upload] cleanup_incomplete`) report it. A cancellation while the opening CREATE waits
/// for its response can also leave an empty new file or temporary file, with no log line. When the rename's response is
/// lost, the call can fail after the destination already holds the complete new contents.
///
/// A download that writes over an existing local file, or an `atomic` directory download that replaces an existing local
/// directory, keeps that item's read, write, and execute permissions on Linux when both are files or both are
/// directories (issue 243). Setuid, setgid, and sticky, the owner, extended attributes, and ACLs are not kept, and an
/// item of another kind keeps the downloaded item's own mode. A permission that cannot be read or set is reported as
/// `local_permissions_failed` and the download still succeeds. On Darwin the replacement goes through
/// `FileManager.replaceItemAt`, whose handling of the previous item's metadata is not part of this contract.
///
/// ## Sources of an upload
///
/// An upload of a `fileURL` sends a regular file, or `/dev/null` as an empty one, and needs the size before it starts. It
/// refuses a directory, a pipe, a terminal, another device, and a file that reports 0 bytes but is not empty, as most
/// under `/proc` do. These, and a file that cannot be opened, fail the call before it changes the server. A file that
/// changes during the upload, or ends before the size it reported, as those under `/sys` do on Linux, fails it later.
///
/// `uploadDirectory` takes a directory and refuses a symbolic link to one, as it skips the links inside it. It reads each
/// local directory before it makes the remote one. One that cannot be read, or holds a name with a backslash, is not made
/// on the server, and fails also when `skipExisting` is about to skip it because the remote one is there. The directories
/// inside a skipped one are not read. What was sent before such a failure stays. A dry run opens no file, so it also
/// reports the upload of one that would be refused.
public enum SMBee {
    /// The library version. It is not yet tied to a release tag.
    public static let version = "0.0.1"

    /// - Parameters:
    ///   - timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall
    ///     operation deadline. On the default POSIX transport, it also applies to long-poll
    ///     CHANGE_NOTIFY receives on the returned session. See <doc:SessionsAndTrees>.
    ///   - requestTimeout: Per-request response timeout that starts only after the complete SMB
    ///     request is sent. This is independent of the socket-level `timeout`. Defaults to
    ///     `SMBClient.defaultRequestTimeout`; pass `nil` explicitly to keep response waits unbounded.
    ///   - securityPolicy: Requirements the connection must meet, such as encryption. Reconnects of the
    ///     returned session are held to it. The default accepts what the server negotiates.
    ///   - warningHandler: Receives the failures that the session absorbs (``SMBWarning``). When omitted, the session takes
    ///     the handler of an enclosing ``SMBClient/withWarningHandler(_:isolation:operation:)`` and, without one, reports
    ///     nothing. The session keeps it for its lifetime, reconnects included.
    public static func connect(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        timeout: Duration? = nil,
        requestTimeout: Duration? = SMBClient.defaultRequestTimeout,
        securityPolicy: SMBSecurityPolicy = SMBSecurityPolicy(),
        warningHandler: SMBWarningHandler? = nil
    ) async throws -> SMBClientSession {
        try await SMBClient.connect(
            host: host,
            port: port,
            share: share,
            credential: credential,
            timeout: timeout,
            requestTimeout: requestTimeout,
            securityPolicy: securityPolicy,
            warningHandler: warningHandler
        )
    }

    /// - Parameters:
    ///   - timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall
    ///     operation deadline. On the default POSIX transport, it also applies to long-poll
    ///     CHANGE_NOTIFY receives on the returned session. See <doc:SessionsAndTrees>.
    ///   - requestTimeout: Per-request response timeout that starts only after the complete SMB
    ///     request is sent. This is independent of the socket-level `timeout`. Defaults to
    ///     `SMBClient.defaultRequestTimeout`; pass `nil` explicitly to keep response waits unbounded.
    ///   - securityPolicy: Requirements the connection must meet, such as encryption. Reconnects of the
    ///     returned session are held to it. The default accepts what the server negotiates.
    ///   - warningHandler: Receives the failures that the session absorbs (``SMBWarning``). When omitted, the session takes
    ///     the handler of an enclosing ``SMBClient/withWarningHandler(_:isolation:operation:)`` and, without one, reports
    ///     nothing. The session keeps it for its lifetime, reconnects included.
    public static func connect(
        host: String,
        port: UInt16 = 445,
        credentialProvider: @escaping SMBCredentialProvider,
        share: String,
        timeout: Duration? = nil,
        requestTimeout: Duration? = SMBClient.defaultRequestTimeout,
        securityPolicy: SMBSecurityPolicy = SMBSecurityPolicy(),
        warningHandler: SMBWarningHandler? = nil
    ) async throws -> SMBClientSession {
        try await SMBClient.connect(
            host: host,
            port: port,
            share: share,
            credentialProvider: credentialProvider,
            timeout: timeout,
            requestTimeout: requestTimeout,
            securityPolicy: securityPolicy,
            warningHandler: warningHandler
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func listShares(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        timeout: Duration? = nil
    ) async throws -> [SMBShareInfo] {
        try await SMBClient.listShares(host: host, port: port, credential: credential, timeout: timeout)
    }

    public static func listShares(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider
    ) async throws -> [SMBShareInfo] {
        try await SMBClient.listShares(host: host, port: port, credentialProvider: credentialProvider)
    }

    /// Resolve SIDs to account names over `IPC$` + `lsarpc` (MS-LSAT LsarLookupSids).
    /// The result matches `sids` positionally; unmapped SIDs are nil.
    public static func lookupSIDs(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        sids: [String],
        timeout: Duration? = nil
    ) async throws -> [SMBResolvedSIDName?] {
        try await SMBClient.lookupSIDs(host: host, port: port, sids: sids, credential: credential, timeout: timeout)
    }

    public static func lookupSIDs(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        sids: [String]
    ) async throws -> [SMBResolvedSIDName?] {
        try await SMBClient.lookupSIDs(host: host, port: port, sids: sids, credentialProvider: credentialProvider)
    }

    /// Send an authenticated SMB2 ECHO and return when the server replies.
    ///
    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func echo(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        timeout: Duration? = nil
    ) async throws {
        try await SMBClient.echo(host: host, port: port, share: share, credential: credential, timeout: timeout)
    }

    /// Send an authenticated SMB2 ECHO and return when the server replies.
    public static func echo(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String
    ) async throws {
        try await SMBClient.echo(host: host, port: port, share: share, credentialProvider: credentialProvider)
    }

    /// Resolve a DFS namespace path to referral targets. This returns referral
    /// metadata only; reconnecting to a target and rewriting paths is left to callers.
    ///
    /// - Parameter path: DFS path in `\\host\dfsroot\link` form.
    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func dfsReferral(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        path: String,
        timeout: Duration? = nil
    ) async throws -> SMBDfsReferralResult {
        try await SMBClient.dfsReferral(host: host, port: port, credential: credential, path: path, timeout: timeout)
    }

    /// Resolve a DFS path through referrals and connect with the same credential.
    /// Use the returned relative path with the returned session to retain a DFS suffix.
    /// The first referral is asked of `host`, and so is the connection when `path` is not in a DFS namespace; later
    /// referrals and the final connection go to the server each referral names.
    /// Samba answers `STATUS_NOT_FOUND`, which reads as not DFS, when the server named in `path` is not one it takes
    /// for itself: with `host` an address, name the server in `path` as the server knows itself.
    /// - Parameters:
    ///   - timeout: Socket-level timeout for connect and each recv/send I/O.
    ///   - requestTimeout: Per-request response timeout propagated to every referral-hop
    ///     connection and the returned target session. Defaults to
    ///     `SMBClient.defaultRequestTimeout`; pass `nil` explicitly to keep response waits unbounded.
    ///   - warningHandler: Receives the failures that each session absorbs (``SMBWarning``). When omitted, each session takes
    ///     the handler of an enclosing ``SMBClient/withWarningHandler(_:isolation:operation:)`` and, without one, reports
    ///     nothing. Each session keeps it for its lifetime, reconnects included.
    public static func connectFollowingDFS(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        path: String,
        timeout: Duration? = nil,
        requestTimeout: Duration? = SMBClient.defaultRequestTimeout,
        securityPolicy: SMBSecurityPolicy = SMBSecurityPolicy(),
        warningHandler: SMBWarningHandler? = nil
    ) async throws -> SMBDfsConnection {
        try await SMBClient.connectFollowingDFS(
            host: host, port: port, credential: credential, path: path,
            timeout: timeout, requestTimeout: requestTimeout, securityPolicy: securityPolicy,
            warningHandler: warningHandler
        )
    }

    /// Resolves a DFS path (`\\server\share[\path]`) to the server, share and path it leads to, without connecting
    /// to them. See ``SMBClient/resolveDFS(host:port:credential:path:timeout:maxHops:makeTransport:)``.
    public static func resolveDFS(
        host: String, port: UInt16 = 445, credential: SMBCredential, path: String,
        timeout: Duration? = nil, maxHops: Int = 8
    ) async throws -> SMBDfsResolvedPath {
        try await SMBClient.resolveDFS(
            host: host, port: port, credential: credential, path: path,
            timeout: timeout, maxHops: maxHops
        )
    }

    /// Resolves a DFS path as ``resolveDFS(host:port:credential:path:timeout:maxHops:)`` does and lists the directory.
    public static func listFollowingDFS(
        host: String, port: UInt16 = 445, credential: SMBCredential, path: String,
        timeout: Duration? = nil, maxHops: Int = 8
    ) async throws -> [SMBDirectoryEntry] {
        try await SMBClient.listFollowingDFS(
            host: host, port: port, credential: credential, path: path,
            timeout: timeout, maxHops: maxHops
        )
    }

    /// Resolves a DFS path as ``resolveDFS(host:port:credential:path:timeout:maxHops:)`` does and reads the file.
    public static func readFollowingDFS(
        host: String, port: UInt16 = 445, credential: SMBCredential, path: String,
        range: SMBReadRange? = nil, timeout: Duration? = nil, maxHops: Int = 8
    ) async throws -> [UInt8] {
        try await SMBClient.readFollowingDFS(
            host: host, port: port, credential: credential, path: path,
            range: range, timeout: timeout, maxHops: maxHops
        )
    }

    /// Resolve a DFS namespace path to referral targets. This returns referral
    /// metadata only; reconnecting to a target and rewriting paths is left to callers.
    public static func dfsReferral(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        path: String
    ) async throws -> SMBDfsReferralResult {
        try await SMBClient.dfsReferral(host: host, port: port, credentialProvider: credentialProvider, path: path)
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func list(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        path: String = "",
        timeout: Duration? = nil
    ) async throws -> [SMBDirectoryEntry] {
        try await SMBClient.list(host: host, port: port, share: share, path: path, credential: credential, timeout: timeout)
    }

    public static func list(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        path: String = ""
    ) async throws -> [SMBDirectoryEntry] {
        try await SMBClient.list(host: host, port: port, share: share, path: path, credentialProvider: credentialProvider)
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onEntry: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func withDirectoryStream(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        path: String = "",
        timeout: Duration? = nil,
        onEntry: @escaping @Sendable (SMBDirectoryEntry) async throws -> Void
    ) async throws {
        try await SMBClient.withDirectoryStream(
            host: host,
            port: port,
            share: share,
            path: path,
            credential: credential,
            timeout: timeout,
            onEntry: onEntry
        )
    }

    /// - Parameter onEntry: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func withDirectoryStream(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        path: String = "",
        onEntry: @escaping @Sendable (SMBDirectoryEntry) async throws -> Void
    ) async throws {
        try await SMBClient.withDirectoryStream(
            host: host,
            port: port,
            share: share,
            path: path,
            credentialProvider: credentialProvider,
            onEntry: onEntry
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an
    ///   overall watch deadline. On the default POSIX transport it also applies while waiting for
    ///   a long-poll CHANGE_NOTIFY response; a quiet receive can close the session. Use a dedicated
    ///   watch session with `timeout: nil` and a separate session for ordinary requests. See
    ///   <doc:SessionsAndTrees>.
    /// - Parameter onChange: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func withChangeNotifications(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        path: String = "",
        filter: SMBChangeNotifyFilter = .default,
        watchTree: Bool = false,
        timeout: Duration? = nil,
        onChange: @escaping @Sendable (SMBChangeNotifyEvent) async throws -> Void
    ) async throws {
        try await SMBClient.withChangeNotifications(
            host: host,
            port: port,
            share: share,
            path: path,
            filter: filter,
            watchTree: watchTree,
            credential: credential,
            timeout: timeout,
            onChange: onChange
        )
    }

    /// - Parameter onChange: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func withChangeNotifications(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        path: String = "",
        filter: SMBChangeNotifyFilter = .default,
        watchTree: Bool = false,
        onChange: @escaping @Sendable (SMBChangeNotifyEvent) async throws -> Void
    ) async throws {
        try await SMBClient.withChangeNotifications(
            host: host,
            port: port,
            share: share,
            path: path,
            filter: filter,
            watchTree: watchTree,
            credentialProvider: credentialProvider,
            onChange: onChange
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func stat(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        path: String,
        timeout: Duration? = nil
    ) async throws -> SMBFileStat {
        try await SMBClient.stat(host: host, port: port, share: share, path: path, credential: credential, timeout: timeout)
    }

    public static func stat(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        path: String
    ) async throws -> SMBFileStat {
        try await SMBClient.stat(host: host, port: port, share: share, path: path, credentialProvider: credentialProvider)
    }

    /// Read reparse point target data without following the target.
    ///
    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func readlink(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        path: String,
        timeout: Duration? = nil
    ) async throws -> SMBReparsePoint {
        try await SMBClient.readlink(host: host, port: port, share: share, path: path, credential: credential, timeout: timeout)
    }

    /// Read reparse point target data without following the target.
    public static func readlink(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        path: String
    ) async throws -> SMBReparsePoint {
        try await SMBClient.readlink(host: host, port: port, share: share, path: path, credentialProvider: credentialProvider)
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func securityInfo(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        path: String,
        timeout: Duration? = nil
    ) async throws -> SMBSecurityInfo {
        try await SMBClient.securityInfo(host: host, port: port, share: share, path: path, credential: credential, timeout: timeout)
    }

    public static func securityInfo(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        path: String,
        timeout: Duration? = nil
    ) async throws -> SMBSecurityInfo {
        try await SMBClient.securityInfo(host: host, port: port, share: share, path: path, credentialProvider: credentialProvider, timeout: timeout)
    }

    /// Writes the file's DACL. Only the DACL is sent: the request does not carry the owner or group, and the server keeps them. A structural
    /// lockout guard rejects an empty or deny-only DACL unless `force` is set.
    ///
    /// The ACEs are written in the order given, and Windows stops at the first ACEs that grant the
    /// requested rights: pass the DACL through ``SMBAccessControlEntry/canonicallyOrdered(_:)`` to put
    /// explicit denies first.
    ///
    /// - Note: The server may normalize the requested access masks. Samba (POSIX-ACL backed)
    ///   maps NT masks to its canonical representation (e.g. a requested `0x00020000` reads back
    ///   as `0x00120089`), so the round-trip is not guaranteed to be mask-exact. Without an ACL
    ///   xattr module it also stores no ACCESS_DENIED ACE: the write succeeds, and the next read
    ///   lacks the deny (observed with `test/e2e/smb/smb302-encrypted-required.conf`, issue 175).
    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func setSecurityInfo(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        path: String,
        dacl: [SMBAccessControlEntry],
        force: Bool = false,
        timeout: Duration? = nil
    ) async throws {
        try await SMBClient.setSecurityInfo(host: host, port: port, share: share, path: path, dacl: dacl, force: force, credential: credential, timeout: timeout)
    }

    /// Write the provided security descriptor components: non-nil owner/group/DACL are set,
    /// nil components are left untouched. Owner/group writes require WRITE_OWNER access;
    /// setting the caller's own SID is the portable case (arbitrary owners need privilege).
    public static func setSecurityInfo(
        host: String,
        port: UInt16 = 445,
        share: String,
        path: String,
        ownerSID: String?,
        groupSID: String?,
        dacl: [SMBAccessControlEntry]?,
        force: Bool = false,
        credential: SMBCredential,
        timeout: Duration? = nil
    ) async throws {
        try await SMBClient.setSecurityInfo(
            host: host,
            port: port,
            share: share,
            path: path,
            ownerSID: ownerSID,
            groupSID: groupSID,
            dacl: dacl,
            force: force,
            credential: credential,
            timeout: timeout
        )
    }

    public static func setSecurityInfo(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        path: String,
        dacl: [SMBAccessControlEntry],
        force: Bool = false,
        timeout: Duration? = nil
    ) async throws {
        try await SMBClient.setSecurityInfo(host: host, port: port, share: share, path: path, dacl: dacl, force: force, credentialProvider: credentialProvider, timeout: timeout)
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func volumeInfo(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        timeout: Duration? = nil
    ) async throws -> SMBVolumeInfo {
        try await SMBClient.volumeInfo(host: host, port: port, share: share, credential: credential, timeout: timeout)
    }

    public static func volumeInfo(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String
    ) async throws -> SMBVolumeInfo {
        try await SMBClient.volumeInfo(host: host, port: port, share: share, credentialProvider: credentialProvider)
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func updateMetadata(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        path: String,
        update: SMBFileMetadataUpdate,
        directory: Bool = false,
        timeout: Duration? = nil
    ) async throws {
        try await SMBClient.updateMetadata(
            host: host,
            port: port,
            share: share,
            path: path,
            update: update,
            directory: directory,
            credential: credential,
            timeout: timeout
        )
    }

    public static func updateMetadata(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        path: String,
        update: SMBFileMetadataUpdate,
        directory: Bool = false
    ) async throws {
        try await SMBClient.updateMetadata(
            host: host,
            port: port,
            share: share,
            path: path,
            update: update,
            directory: directory,
            credentialProvider: credentialProvider
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func read(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        path: String,
        range: SMBReadRange? = nil,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws -> [UInt8] {
        try await SMBClient.read(host: host, port: port, share: share, path: path, range: range, credential: credential, timeout: timeout, operationTimeout: operationTimeout, onProgress: onProgress)
    }

    public static func read(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        path: String,
        range: SMBReadRange? = nil
    ) async throws -> [UInt8] {
        try await SMBClient.read(
            host: host,
            port: port,
            share: share,
            path: path,
            range: range,
            credentialProvider: credentialProvider
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter operationTimeout: Deadline for credential resolution, connection, and the complete read.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func read(
        host: String,
        port: UInt16 = 445,
        credentialProvider: @escaping SMBCredentialProvider,
        share: String,
        path: String,
        range: SMBReadRange? = nil,
        timeout: Duration? = nil,
        operationTimeout: Duration?,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws -> [UInt8] {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await SMBClient.read(
                host: host,
                port: port,
                share: share,
                path: path,
                range: range,
                credential: try await credentialProvider(),
                timeout: timeout,
                onProgress: onProgress
            )
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onChunk: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func withReadStream(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        path: String,
        range: SMBReadRange? = nil,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil,
        onChunk: @escaping @Sendable ([UInt8]) async throws -> Void
    ) async throws {
        try await SMBClient.withReadStream(
            host: host,
            port: port,
            share: share,
            path: path,
            range: range,
            credential: credential,
            timeout: timeout,
            operationTimeout: operationTimeout,
            onProgress: onProgress,
            onChunk: onChunk
        )
    }

    /// - Parameter onChunk: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func withReadStream(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        path: String,
        range: SMBReadRange? = nil,
        onChunk: @escaping @Sendable ([UInt8]) async throws -> Void
    ) async throws {
        try await SMBClient.withReadStream(
            host: host,
            port: port,
            share: share,
            path: path,
            range: range,
            credentialProvider: credentialProvider,
            onChunk: onChunk
        )
    }

    /// - Parameter operationTimeout: Deadline for credential resolution, connection, the complete stream, CLOSE, and teardown.
    /// - Parameter onChunk: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    public static func withReadStream(
        host: String,
        port: UInt16 = 445,
        credentialProvider: @escaping SMBCredentialProvider,
        share: String,
        path: String,
        range: SMBReadRange? = nil,
        operationTimeout: Duration?,
        onChunk: @escaping @Sendable ([UInt8]) async throws -> Void
    ) async throws {
        try await SMBClient.withReadStream(
            host: host,
            port: port,
            share: share,
            path: path,
            range: range,
            credentialProvider: credentialProvider,
            operationTimeout: operationTimeout,
            onChunk: onChunk
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func download(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBClient.download(
            host: host,
            port: port,
            share: share,
            path: path,
            localFile: localFile,
            overwrite: overwrite,
            resume: resume,
            credential: credential,
            timeout: timeout,
            operationTimeout: operationTimeout,
            onProgress: onProgress
        )
    }

    public static func download(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        resume: Bool = false
    ) async throws {
        try await SMBClient.download(
            host: host,
            port: port,
            share: share,
            path: path,
            localFile: localFile,
            overwrite: overwrite,
            resume: resume,
            credentialProvider: credentialProvider
        )
    }

    /// - Parameter operationTimeout: Deadline for credential resolution, connection, resume validation,
    ///   transfer, local file work, and destination installation.
    public static func download(
        host: String,
        port: UInt16 = 445,
        credentialProvider: @escaping SMBCredentialProvider,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        operationTimeout: Duration?
    ) async throws {
        try await SMBClient.download(
            host: host,
            port: port,
            share: share,
            path: path,
            localFile: localFile,
            overwrite: overwrite,
            resume: resume,
            credentialProvider: credentialProvider,
            operationTimeout: operationTimeout
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter operationTimeout: Deadline for the complete recursive download, including connection and traversal.
    /// - Parameter atomic: When true, downloads into a hidden sibling staging directory and moves/replaces the
    ///   final destination after the full tree succeeds. This is best-effort local atomicity only: the final
    ///   move/replace is not transactional across filesystems or crashes. `dryRun` creates no staging directory,
    ///   and `skipExisting` and `resume` are ignored because atomic downloads always build a fresh staged tree.
    /// - Parameter resume: When true and `atomic` is false, skips files whose local destination size already
    ///   matches the source size and downloads the missing ones. A file of another size is replaced when
    ///   `overwrite` is true, even with `skipExisting` (`resume` takes precedence). With `overwrite: false` it is
    ///   skipped with `skipExisting` or fails with ``SMBCodecError/localDestination(_:)``; pass `continueOnError` to
    ///   collect those failures. Existing directories are entered either way. This is size-based skip only, not
    ///   byte-level partial-file resume.
    /// - Parameter onAction: Runs on this transfer's serial callback executor, separate from the wire session.
    ///   Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func downloadDirectory(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        path: String,
        localDirectory: URL,
        overwrite: Bool = true,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        resume: Bool = false,
        dryRun: Bool = false,
        atomic: Bool = false,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBClient.downloadDirectory(
            host: host,
            port: port,
            share: share,
            path: path,
            localDirectory: localDirectory,
            overwrite: overwrite,
            continueOnError: continueOnError,
            skipExisting: skipExisting,
            resume: resume,
            dryRun: dryRun,
            atomic: atomic,
            include: include,
            exclude: exclude,
            perFileTimeout: perFileTimeout,
            credential: credential,
            timeout: timeout,
            operationTimeout: operationTimeout,
            onAction: onAction,
            onProgress: onProgress
        )
    }

    /// - Parameter atomic: When true, downloads into a hidden sibling staging directory and moves/replaces the
    ///   final destination after the full tree succeeds. This is best-effort local atomicity only: the final
    ///   move/replace is not transactional across filesystems or crashes. `dryRun` creates no staging directory,
    ///   and `skipExisting` and `resume` are ignored because atomic downloads always build a fresh staged tree.
    /// - Parameter resume: When true and `atomic` is false, skips files whose local destination size already
    ///   matches the source size and downloads the missing ones. A file of another size is replaced when
    ///   `overwrite` is true, even with `skipExisting` (`resume` takes precedence). With `overwrite: false` it is
    ///   skipped with `skipExisting` or fails with ``SMBCodecError/localDestination(_:)``; pass `continueOnError` to
    ///   collect those failures. Existing directories are entered either way. This is size-based skip only, not
    ///   byte-level partial-file resume.
    /// - Parameter onAction: Runs on this transfer's serial callback executor, separate from the wire session.
    ///   Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func downloadDirectory(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        path: String,
        localDirectory: URL,
        overwrite: Bool = true,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        resume: Bool = false,
        dryRun: Bool = false,
        atomic: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBClient.downloadDirectory(
            host: host,
            port: port,
            share: share,
            path: path,
            localDirectory: localDirectory,
            overwrite: overwrite,
            continueOnError: continueOnError,
            skipExisting: skipExisting,
            resume: resume,
            dryRun: dryRun,
            atomic: atomic,
            include: include,
            exclude: exclude,
            perFileTimeout: perFileTimeout,
            credentialProvider: credentialProvider,
            onAction: onAction,
            onProgress: onProgress
        )
    }

    /// - Parameter onAction: Runs on this transfer's serial callback executor, separate from the wire session.
    ///   Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func downloadDirectory(
        host: String,
        port: UInt16 = 445,
        credentialProvider: @escaping SMBCredentialProvider,
        share: String,
        path: String,
        localDirectory: URL,
        overwrite: Bool = true,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        resume: Bool = false,
        dryRun: Bool = false,
        atomic: Bool = false,
        operationTimeout: Duration?,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await SMBClient.downloadDirectory(
                host: host,
                port: port,
                share: share,
                path: path,
                localDirectory: localDirectory,
                overwrite: overwrite,
                continueOnError: continueOnError,
                skipExisting: skipExisting,
                resume: resume,
                dryRun: dryRun,
                atomic: atomic,
                include: include,
                exclude: exclude,
                perFileTimeout: perFileTimeout,
                credentialProvider: credentialProvider,
                onAction: onAction,
                onProgress: onProgress
            )
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func makeDirectory(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        path: String,
        timeout: Duration? = nil
    ) async throws {
        try await SMBClient.makeDirectory(host: host, port: port, share: share, path: path, credential: credential, timeout: timeout)
    }

    public static func makeDirectory(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        path: String
    ) async throws {
        try await SMBClient.makeDirectory(host: host, port: port, share: share, path: path, credentialProvider: credentialProvider)
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func upload(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        path: String,
        data: [UInt8],
        overwrite: Bool = true,
        atomicReplace: Bool = false,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBClient.upload(
            host: host, port: port, share: share, path: path, data: data,
            overwrite: overwrite, atomicReplace: atomicReplace, credential: credential, timeout: timeout, operationTimeout: operationTimeout, onProgress: onProgress
        )
    }

    public static func upload(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        path: String,
        data: [UInt8],
        overwrite: Bool = true,
        atomicReplace: Bool = false
    ) async throws {
        try await SMBClient.upload(
            host: host,
            port: port,
            share: share,
            path: path,
            data: data,
            overwrite: overwrite,
            atomicReplace: atomicReplace,
            credentialProvider: credentialProvider
        )
    }

    public static func upload(
        host: String,
        port: UInt16 = 445,
        credentialProvider: @escaping SMBCredentialProvider,
        share: String,
        path: String,
        data: [UInt8],
        overwrite: Bool = true,
        atomicReplace: Bool = false,
        operationTimeout: Duration?
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await SMBClient.upload(
                host: host,
                port: port,
                share: share,
                path: path,
                data: data,
                overwrite: overwrite,
                atomicReplace: atomicReplace,
                credentialProvider: credentialProvider
            )
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func upload(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        path: String,
        fileURL: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        atomicReplace: Bool = false,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBClient.upload(
            host: host, port: port, share: share, path: path, fileURL: fileURL,
            overwrite: overwrite, resume: resume, atomicReplace: atomicReplace, credential: credential, timeout: timeout, operationTimeout: operationTimeout, onProgress: onProgress
        )
    }

    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func upload(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        path: String,
        fileURL: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        atomicReplace: Bool = false,
        timeout: Duration? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBClient.upload(
            host: host,
            port: port,
            share: share,
            path: path,
            fileURL: fileURL,
            overwrite: overwrite,
            resume: resume,
            atomicReplace: atomicReplace,
            credential: try await credentialProvider(),
            timeout: timeout,
            onProgress: onProgress
        )
    }

    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func upload(
        host: String,
        port: UInt16 = 445,
        credentialProvider: @escaping SMBCredentialProvider,
        share: String,
        path: String,
        fileURL: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        atomicReplace: Bool = false,
        timeout: Duration? = nil,
        operationTimeout: Duration?,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await SMBClient.upload(
                host: host,
                port: port,
                share: share,
                path: path,
                fileURL: fileURL,
                overwrite: overwrite,
                resume: resume,
                atomicReplace: atomicReplace,
                credential: try await credentialProvider(),
                timeout: timeout,
                onProgress: onProgress
            )
        }
    }

    /// - Parameter resume: When true, skips files whose remote destination size already matches the local source
    ///   size and uploads the missing ones. A file of another size is replaced when `overwrite` is true, even with
    ///   `skipExisting` (`resume` takes precedence). With `overwrite: false` it is skipped with `skipExisting` or
    ///   fails with ``SMBError/nameCollision(status:operation:)``: before any data is sent when the size check finds
    ///   it, or at the final rename when it appears during the upload. Pass `continueOnError` to collect those
    ///   failures. Each file is written to a temporary file and renamed over its destination (`atomicReplace`), so
    ///   a failed upload does not leave a destination whose size matches. This is size-based skip only, not
    ///   byte-level partial-file resume.
    ///   An interrupted run can leave `.smbee-<UUID>.tmp` files behind. See ``SMBee`` ("Existing destinations") for the
    ///   permissions this needs.
    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter onAction: Runs on this transfer's serial callback executor, separate from the wire session.
    ///   Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func uploadDirectory(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        path: String,
        localDirectory: URL,
        overwrite: Bool = true,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        resume: Bool = false,
        dryRun: Bool = false,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBClient.uploadDirectory(
            host: host,
            port: port,
            share: share,
            path: path,
            localDirectory: localDirectory,
            overwrite: overwrite,
            continueOnError: continueOnError,
            skipExisting: skipExisting,
            resume: resume,
            dryRun: dryRun,
            include: include,
            exclude: exclude,
            perFileTimeout: perFileTimeout,
            credential: credential,
            timeout: timeout,
            operationTimeout: operationTimeout,
            onAction: onAction,
            onProgress: onProgress
        )
    }

    /// - Parameter resume: When true, skips files whose remote destination size already matches the local source
    ///   size and uploads the missing ones. A file of another size is replaced when `overwrite` is true, even with
    ///   `skipExisting` (`resume` takes precedence). With `overwrite: false` it is skipped with `skipExisting` or
    ///   fails with ``SMBError/nameCollision(status:operation:)``: before any data is sent when the size check finds
    ///   it, or at the final rename when it appears during the upload. Pass `continueOnError` to collect those
    ///   failures. Each file is written to a temporary file and renamed over its destination (`atomicReplace`), so
    ///   a failed upload does not leave a destination whose size matches. This is size-based skip only, not
    ///   byte-level partial-file resume.
    ///   An interrupted run can leave `.smbee-<UUID>.tmp` files behind. See ``SMBee`` ("Existing destinations") for the
    ///   permissions this needs.
    /// - Parameter onAction: Runs on this transfer's serial callback executor, separate from the wire session.
    ///   Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func uploadDirectory(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        path: String,
        localDirectory: URL,
        overwrite: Bool = true,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        resume: Bool = false,
        dryRun: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBClient.uploadDirectory(
            host: host,
            port: port,
            share: share,
            path: path,
            localDirectory: localDirectory,
            overwrite: overwrite,
            continueOnError: continueOnError,
            skipExisting: skipExisting,
            resume: resume,
            dryRun: dryRun,
            include: include,
            exclude: exclude,
            perFileTimeout: perFileTimeout,
            credentialProvider: credentialProvider,
            onAction: onAction,
            onProgress: onProgress
        )
    }

    /// - Parameter onAction: Runs on this transfer's serial callback executor, separate from the wire session.
    ///   Keep it short; see ``Callbacks``.
    /// - Parameter onProgress: Coalesced updates use the progress queue; direct per-chunk updates use S. See ``Callbacks``.
    public static func uploadDirectory(
        host: String,
        port: UInt16 = 445,
        credentialProvider: @escaping SMBCredentialProvider,
        share: String,
        path: String,
        localDirectory: URL,
        overwrite: Bool = true,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        resume: Bool = false,
        dryRun: Bool = false,
        operationTimeout: Duration?,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await SMBClient.uploadDirectory(
                host: host,
                port: port,
                share: share,
                path: path,
                localDirectory: localDirectory,
                overwrite: overwrite,
                continueOnError: continueOnError,
                skipExisting: skipExisting,
                resume: resume,
                dryRun: dryRun,
                include: include,
                exclude: exclude,
                perFileTimeout: perFileTimeout,
                credentialProvider: credentialProvider,
                onAction: onAction,
                onProgress: onProgress
            )
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    public static func upload(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        atomicReplace: Bool = false,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil
    ) async throws {
        try await SMBClient.upload(
            host: host,
            port: port,
            share: share,
            path: path,
            localFile: localFile,
            overwrite: overwrite,
            resume: resume,
            atomicReplace: atomicReplace,
            credential: credential,
            timeout: timeout,
            operationTimeout: operationTimeout
        )
    }

    public static func upload(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        atomicReplace: Bool = false
    ) async throws {
        try await SMBClient.upload(
            host: host,
            port: port,
            share: share,
            path: path,
            localFile: localFile,
            overwrite: overwrite,
            resume: resume,
            atomicReplace: atomicReplace,
            credentialProvider: credentialProvider
        )
    }

    public static func upload(
        host: String,
        port: UInt16 = 445,
        credentialProvider: @escaping SMBCredentialProvider,
        share: String,
        path: String,
        localFile: URL,
        overwrite: Bool = true,
        resume: Bool = false,
        atomicReplace: Bool = false,
        operationTimeout: Duration?
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await SMBClient.upload(
                host: host,
                port: port,
                share: share,
                path: path,
                localFile: localFile,
                overwrite: overwrite,
                resume: resume,
                atomicReplace: atomicReplace,
                credentialProvider: credentialProvider
            )
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter operationTimeout: Deadline for connection and the complete copy. See ``SMBOperationDeadline``.
    /// - Throws: ``SMBCodecError/invalidValue(_:)`` when `overwrite` is true and `toPath` names `fromPath` (compared ignoring case and Unicode normalization),
    ///   before the source is opened: the overwriting open would truncate the source before it is read.
    public static func copy(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        atomicReplace: Bool = false,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil
    ) async throws {
        try await SMBClient.copy(
            host: host,
            port: port,
            share: share,
            fromPath: fromPath,
            toPath: toPath,
            overwrite: overwrite,
            atomicReplace: atomicReplace,
            credential: credential,
            timeout: timeout,
            operationTimeout: operationTimeout
        )
    }

    /// - Throws: ``SMBCodecError/invalidValue(_:)`` when `overwrite` is true and `toPath` names `fromPath` (compared ignoring case and Unicode normalization),
    ///   before the source is opened: the overwriting open would truncate the source before it is read.
    public static func copy(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        atomicReplace: Bool = false
    ) async throws {
        try await SMBClient.copy(
            host: host,
            port: port,
            share: share,
            fromPath: fromPath,
            toPath: toPath,
            overwrite: overwrite,
            atomicReplace: atomicReplace,
            credentialProvider: credentialProvider
        )
    }

    /// - Parameter operationTimeout: Deadline for credential resolution, connection, and the complete copy. See ``SMBOperationDeadline``.
    /// - Throws: ``SMBCodecError/invalidValue(_:)`` when `overwrite` is true and `toPath` names `fromPath` (compared ignoring case and Unicode normalization),
    ///   before the source is opened: the overwriting open would truncate the source before it is read.
    public static func copy(
        host: String,
        port: UInt16 = 445,
        credentialProvider: @escaping SMBCredentialProvider,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        atomicReplace: Bool = false,
        operationTimeout: Duration?
    ) async throws {
        try await SMBClient.copy(
            host: host,
            port: port,
            share: share,
            fromPath: fromPath,
            toPath: toPath,
            overwrite: overwrite,
            atomicReplace: atomicReplace,
            credentialProvider: credentialProvider,
            operationTimeout: operationTimeout
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter operationTimeout: Deadline for the complete recursive server-side copy.
    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Throws: ``SMBError/invalidRecursion(_:)`` when `toPath` is `fromPath` or inside it, and, when `overwrite` is true and `skipExisting` is false, if it is an
    ///   ancestor of `fromPath` that `fromPath` contains again (copying `a\b` into `a` while `a\b\b` exists), before anything is
    ///   written: that copy would overwrite source files before reading them (issue 250).
    public static func copyDirectory(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        dryRun: Bool = false,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try await SMBClient.copyDirectory(
            host: host,
            port: port,
            share: share,
            fromPath: fromPath,
            toPath: toPath,
            overwrite: overwrite,
            continueOnError: continueOnError,
            skipExisting: skipExisting,
            dryRun: dryRun,
            include: include,
            exclude: exclude,
            perFileTimeout: perFileTimeout,
            credential: credential,
            timeout: timeout,
            operationTimeout: operationTimeout,
            onAction: onAction
        )
    }

    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Throws: ``SMBError/invalidRecursion(_:)`` when `toPath` is `fromPath` or inside it, and, when `overwrite` is true and `skipExisting` is false, if it is an
    ///   ancestor of `fromPath` that `fromPath` contains again (copying `a\b` into `a` while `a\b\b` exists), before anything is
    ///   written: that copy would overwrite source files before reading them (issue 250).
    public static func copyDirectory(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        dryRun: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try await SMBClient.copyDirectory(
            host: host,
            port: port,
            share: share,
            fromPath: fromPath,
            toPath: toPath,
            overwrite: overwrite,
            continueOnError: continueOnError,
            skipExisting: skipExisting,
            dryRun: dryRun,
            include: include,
            exclude: exclude,
            perFileTimeout: perFileTimeout,
            credentialProvider: credentialProvider,
            onAction: onAction
        )
    }

    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Throws: ``SMBError/invalidRecursion(_:)`` when `toPath` is `fromPath` or inside it, and, when `overwrite` is true and `skipExisting` is false, if it is an
    ///   ancestor of `fromPath` that `fromPath` contains again (copying `a\b` into `a` while `a\b\b` exists), before anything is
    ///   written: that copy would overwrite source files before reading them (issue 250).
    public static func copyDirectory(
        host: String,
        port: UInt16 = 445,
        credentialProvider: @escaping SMBCredentialProvider,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        dryRun: Bool = false,
        operationTimeout: Duration?,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await SMBClient.copyDirectory(
                host: host,
                port: port,
                share: share,
                fromPath: fromPath,
                toPath: toPath,
                overwrite: overwrite,
                continueOnError: continueOnError,
                skipExisting: skipExisting,
                dryRun: dryRun,
                include: include,
                exclude: exclude,
                perFileTimeout: perFileTimeout,
                credentialProvider: credentialProvider,
                onAction: onAction
            )
        }
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter overwrite: Replace an existing file at `toPath`. When false, an existing `toPath` fails the call. A
    ///   `toPath` that names the file being renamed (a change of letter case) is left to the server. See ``SMBee``
    ///   ("Existing destinations").
    public static func rename(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false,
        timeout: Duration? = nil
    ) async throws {
        try await SMBClient.rename(
            host: host,
            port: port,
            share: share,
            fromPath: fromPath,
            toPath: toPath,
            overwrite: overwrite,
            credential: credential,
            timeout: timeout
        )
    }

    /// - Parameter overwrite: Replace an existing file at `toPath`. When false, an existing `toPath` fails the call. A
    ///   `toPath` that names the file being renamed (a change of letter case) is left to the server. See ``SMBee``
    ///   ("Existing destinations").
    public static func rename(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        fromPath: String,
        toPath: String,
        overwrite: Bool = false
    ) async throws {
        try await SMBClient.rename(
            host: host,
            port: port,
            share: share,
            fromPath: fromPath,
            toPath: toPath,
            overwrite: overwrite,
            credentialProvider: credentialProvider
        )
    }

    @available(
        *, deprecated,
        renamed: "rename(host:port:credential:share:fromPath:toPath:overwrite:timeout:)",
        message: "Use overwrite: (same meaning)."
    )
    public static func rename(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        fromPath: String,
        toPath: String,
        replaceIfExists: Bool,
        timeout: Duration? = nil
    ) async throws {
        try await rename(
            host: host,
            port: port,
            credential: credential,
            share: share,
            fromPath: fromPath,
            toPath: toPath,
            overwrite: replaceIfExists,
            timeout: timeout
        )
    }

    @available(
        *, deprecated,
        renamed: "rename(host:port:credentialProvider:share:fromPath:toPath:overwrite:)",
        message: "Use overwrite: (same meaning)."
    )
    public static func rename(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        fromPath: String,
        toPath: String,
        replaceIfExists: Bool
    ) async throws {
        try await rename(
            host: host,
            port: port,
            credentialProvider: credentialProvider,
            share: share,
            fromPath: fromPath,
            toPath: toPath,
            overwrite: replaceIfExists
        )
    }

    /// - Parameter timeout: Socket-level timeout for connect and each recv/send I/O. This is not an overall operation deadline.
    /// - Parameter operationTimeout: Deadline for the complete delete, including recursive traversal when requested.
    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Throws: ``SMBError/invalidRecursion(_:)`` when `recursive` is true and `path` names the share root (`""`, `/` or `\`), dry runs included.
    ///   With `recursive` true, the server decides whether `path` is a file or a directory; `directory` only saves a round trip.
    ///   A dry run opens `path` read-only to plan its contents, so it throws ``SMBError/notFound(status:operation:)`` for a missing
    ///   path, and it can throw an open error such as ``SMBError/accessDenied(status:operation:)``. A symbolic link at `path`
    ///   that the server follows is deleted as what it points to.
    ///   Without `recursive`, a directory that is not empty throws ``SMBError/directoryNotEmpty(status:operation:)`` and stays
    ///   as it was. A dry run without `recursive` sends nothing, so it reports such a directory as deleted.
    public static func delete(
        host: String,
        port: UInt16 = 445,
        credential: SMBCredential,
        share: String,
        path: String,
        directory: Bool = false,
        recursive: Bool = false,
        continueOnError: Bool = false,
        dryRun: Bool = false,
        timeout: Duration? = nil,
        operationTimeout: Duration? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try await SMBClient.delete(
            host: host,
            port: port,
            share: share,
            path: path,
            directory: directory,
            recursive: recursive,
            continueOnError: continueOnError,
            dryRun: dryRun,
            credential: credential,
            timeout: timeout,
            operationTimeout: operationTimeout,
            onAction: onAction
        )
    }

    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Throws: ``SMBError/invalidRecursion(_:)`` when `recursive` is true and `path` names the share root (`""`, `/` or `\`), dry runs included.
    ///   With `recursive` true, the server decides whether `path` is a file or a directory; `directory` only saves a round trip.
    ///   A dry run opens `path` read-only to plan its contents, so it throws ``SMBError/notFound(status:operation:)`` for a missing
    ///   path, and it can throw an open error such as ``SMBError/accessDenied(status:operation:)``. A symbolic link at `path`
    ///   that the server follows is deleted as what it points to.
    ///   Without `recursive`, a directory that is not empty throws ``SMBError/directoryNotEmpty(status:operation:)`` and stays
    ///   as it was. A dry run without `recursive` sends nothing, so it reports such a directory as deleted.
    public static func delete(
        host: String,
        port: UInt16 = 445,
        credentialProvider: SMBCredentialProvider,
        share: String,
        path: String,
        directory: Bool = false,
        recursive: Bool = false,
        continueOnError: Bool = false,
        dryRun: Bool = false,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try await SMBClient.delete(
            host: host,
            port: port,
            share: share,
            path: path,
            directory: directory,
            recursive: recursive,
            continueOnError: continueOnError,
            dryRun: dryRun,
            credentialProvider: credentialProvider,
            onAction: onAction
        )
    }

    /// - Parameter onAction: Runs on the session's serial executor (S). Keep it short; see ``Callbacks``.
    /// - Throws: ``SMBError/invalidRecursion(_:)`` when `recursive` is true and `path` names the share root (`""`, `/` or `\`), dry runs included.
    ///   With `recursive` true, the server decides whether `path` is a file or a directory; `directory` only saves a round trip.
    ///   A dry run opens `path` read-only to plan its contents, so it throws ``SMBError/notFound(status:operation:)`` for a missing
    ///   path, and it can throw an open error such as ``SMBError/accessDenied(status:operation:)``. A symbolic link at `path`
    ///   that the server follows is deleted as what it points to.
    ///   Without `recursive`, a directory that is not empty throws ``SMBError/directoryNotEmpty(status:operation:)`` and stays
    ///   as it was. A dry run without `recursive` sends nothing, so it reports such a directory as deleted.
    public static func delete(
        host: String,
        port: UInt16 = 445,
        credentialProvider: @escaping SMBCredentialProvider,
        share: String,
        path: String,
        directory: Bool = false,
        recursive: Bool = false,
        continueOnError: Bool = false,
        dryRun: Bool = false,
        operationTimeout: Duration?,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil
    ) async throws {
        try await SMBOperationDeadline.run(timeout: operationTimeout) {
            try await SMBClient.delete(
                host: host,
                port: port,
                share: share,
                path: path,
                directory: directory,
                recursive: recursive,
                continueOnError: continueOnError,
                dryRun: dryRun,
                credentialProvider: credentialProvider,
                onAction: onAction
            )
        }
    }
}
