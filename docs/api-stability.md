# API stability policy

SMBee is currently a pre-1.0 SwiftPM package (`0.0.1`). Consumers build it from source
together with their application. This document is the public API freeze note for 0.1.
No release has been tagged: "0.1" names this contract, not a published version. Consumers take
SMBee by revision (a SwiftPM branch pin or a submodule).

## 0.1 source contract

The supported high-level surface consists of:

- the `SMBee` facade;
- the public high-level static APIs on `SMBClient`;
- `SMBClientSession` and its scoped `SMBClientTreeSession`;
- credentials, transfer options, callbacks, and returned model values;
- `SMBError`, `SMBTransportError`, and `SMBCodecError`;
- `SMBTransport` for custom transport injection.

Ordinary named calls on this surface receive best-effort source compatibility throughout
the 0.x series. Public wire codecs, crypto helpers, constants, and raw SMB headers remain
provisional low-level APIs until 1.0; consumers that use them should pin an exact revision.

Existing nonescaping `SMBCredentialProvider` forwarding calls are compile-tested.
Deadline-enabled provider overloads require an explicit `operationTimeout` argument so
the legacy overload remains selectable. Adding a defaulted parameter does not guarantee
compatibility for references to overloaded methods as function values.

`SMBClient` is a supported high-level entry point alongside `SMBee`. Its public static
connection, session, share/tree/file, transfer, and DFS operations are covered by the 0.x
source-compatibility contract. The facade and the lower-level client do not expose identical
overloads. In particular, custom transports can be supplied only to `SMBClient` overloads
whose signatures include `makeTransport`; `SMBee` does not promise transport injection.
Every `makeTransport` is called for the first connection and again for each reconnect, and must
return a new instance each time (`Sources/SMBee/SMBee.docc/TransportRequirements.md`).
Credential and credential-provider overloads may differ in whether `makeTransport` is
optional, defaulted, or required. The declared signature of each overload is the contract;
do not infer that every overload accepts the same arguments.

| Public entry family | Example calls | Custom transport |
| --- | --- | --- |
| `SMBee` facade | `SMBee.connect`, `SMBee.upload`, `SMBee.download` | Not exposed by the facade |
| `SMBClient.connect` | Credential and credential-provider overloads | Both overloads accept optional `makeTransport` |
| `SMBClient` one-shot high-level operations | `list`, `withReadStream`, `download`, `upload`, `stat`, and other declared operations | Available only on overloads whose signature declares `makeTransport`; defaults vary by overload |
| `SMBClientSession` / `SMBClientTreeSession` | Operations on an established session or tree | Chosen when the session is connected; not replaced per operation |

`read`, `withReadStream`, `download`, `upload` (data, `fileURL`, and `localFile`), `delete`,
`copy`, `downloadDirectory`, `uploadDirectory`, and `copyDirectory` on `SMBClient` and `SMBee`: their
credential overloads accept an optional
`operationTimeout` (default `nil`); provider overloads with a deadline use a separate
overload that requires the `operationTimeout` argument, while the existing provider
overload remains available. On `SMBClient` these overloads also accept `makeTransport`, so a caller
that injects its transport can bound the whole operation. The directory operations also take
`perFileTimeout`, which bounds each file separately from the whole run. The same optional deadline is available on
`SMBClientSession.withReadStream` and `SMBClientSession.download`.

`operationTimeout` covers one complete cooperative operation. One-shot calls include
credential resolution, connection setup, transfer cleanup, and session teardown. Calls on
an existing `SMBClientSession` begin at the API call and include CREATE through CLOSE plus
download temporary-file cleanup or installation. A resumed download includes remote-prefix
validation and the subsequent append transfer. The deadline reports
`SMBTransportError.timedOut` after cancellation cleanup finishes; callbacks that ignore
cancellation and synchronous local file work can make the call return after the requested
duration. Work already appended to a resume destination is not rolled back.

## Concurrency and cancellation contract

- Public value models and errors crossing concurrency boundaries are `Sendable`.
- `SMBClientSession` and `SMBClientTreeSession` are actors. Actor isolation protects
  actor-isolated state, but an async call can suspend at `await`, allowing another call to
  the same actor to make progress before the first call returns. Multi-request high-level
  operations are not atomic and have no overall ordering guarantee; callers must coordinate
  competing operations such as writes to the same path. Callbacks accepted by the actors are
  `@Sendable` and may run away from the caller's executor.
- Repeated or concurrent `close()` calls on an SMB client session or scoped tree share one
  cleanup operation. Calls outside an active operation lease return after cleanup finishes; a
  scoped-tree `close()` from a callback holding that lease starts cleanup and returns, while the
  enclosing `withTree` joins the result. Session close releases reconnect waiters and closes an
  in-progress candidate without waiting for credential-provider code to return. A scoped-tree
  setup already in progress gets a bounded grace period; if it does not finish, the affected
  transport is closed to release it.
- Cancelling a task requests cooperative cancellation. An in-flight SMB request may send
  SMB2 CANCEL or drain its response to preserve session correlation before returning.
- `operationTimeout` is also cooperative. It reports `SMBTransportError.timedOut` only
  after the operation task finishes, so elapsed wall-clock time may exceed the duration.
- Cancellation and timeout do not roll back completed local or remote side effects, with one exception: a
  non-resume upload or copy that created its destination deletes that file again, and an `atomicReplace` upload
  or copy deletes its temporary file, both best effort (issue 192; `SMBee` "Existing destinations"). An existing destination stays partly written unless `atomicReplace` was used.
- A supplier-based `upload(…totalBytes:nextChunk:…)` whose stream supplies a byte count other than `totalBytes` throws
  `SMBCodecError.invalidValue`, with or without `atomicReplace` (issue 296). It fails like the cases above: a destination it
  created is deleted again; an existing one stays as far as it was written unless `atomicReplace` was used.
- WRITE pipelining can leave data at offsets after the failing WRITE when an earlier offset
  fails; the API does not roll back an existing remote file (a file the upload created is deleted, as above).
  `upload(data:)` progress counts only the
  contiguous prefix confirmed by successful WRITE responses. Supplier-based uploads report
  bytes supplied to the transfer, so that progress can include bytes whose WRITE has not yet
  been acknowledged when the operation fails.
- File and scoped Tree cleanup captures one soft deadline when cleanup intent is registered
  and a finite hard deadline at most 60 seconds later (shortened by `requestTimeout`). An
  uncommitted request is retired locally at the soft deadline without a MessageId. A fully
  sent request reports a soft timeout while its response drains until the fixed hard
  deadline. A request that is still being sent at the soft deadline makes the session
  terminal, and so does a drain that has not finished at the hard deadline. Explicit session
  close remains terminal teardown. A scoped cleanup failure does not by itself invalidate
  other Trees on the same session.
- `withTree` throws a scoped cleanup error after a successful body, and preserves a body
  error when both body and cleanup fail; the cleanup failure then goes to the warning handler
  (`tree_cleanup_failed`). `treeUnavailable` is a local Tree admission error,
  not a reconnect signal. A `close()` issued from a callback that currently holds an active
  operation lease starts cleanup and returns; calls outside those callbacks join cleanup.

## Error contract

- `SMBError` represents mapped SMB status, recursive-operation, and session-level errors.
- `SMBError.treeUnavailable(treeId:operation:)` identifies a closing or retired scoped Tree.
  `SMBError.cleanupFailed(resource:underlying:)` identifies a cleanup failure and its
  resource (`.tree` from `withTree`, `.file` from `withFileLock`'s UNLOCK; a failed CLOSE of a
  file handle is not reported this way); neither case is an automatic reconnect/retry signal.
- `SMBTransportError` represents connection failures and operation deadline expiry.
- `SMBCodecError` represents invalid arguments, malformed/truncated wire data, and local
  consistency checks. It is public so consumers can catch every documented error family.
- `CancellationError` represents cooperative Swift task cancellation. A server
  `STATUS_CANCELLED` is translated to `CancellationError`; it is not a timeout.

New cases may be added during 0.x. When switching over an error or a value enum, list the cases you
handle and end with `@unknown default:`. A new case then compiles with a warning that names it. A plain
`default:` takes the new case without a warning, and a switch with no fallback stops compiling. Do not
parse human-readable associated strings.

`SMBError`, `SMBTransportError`, and `SMBCodecError` conform to `LocalizedError` (issue 222): `errorDescription` (and
so `localizedDescription`) is a sentence for people, and keeps the associated values (`recursiveOperationIncomplete` gives the count), with the NT status as
`0xC0000034 STATUS_OBJECT_NAME_NOT_FOUND`. Its wording may change; do not parse it. `String(describing:)` stays the
case dump.

- `SMBTransportError.connectFailed(_:)` (issue 191) means the connection was never established, as opposed to an
  established connection lost (`connectionClosed`, `socketFailure`) and an operation deadline (`timedOut`). The
  one-shot calls throw it as it is: they neither retry it nor wrap it in `SMBError.connectionLost`. Its
  `SMBConnectFailure.Reason` may gain cases too. `SMBConnectFailure.Attempt.code` is a platform value (`errno`, or a
  `getaddrinfo` code), for diagnostics only. An unknown host stays `invalidAddress`.

The same applies to `SMBDialect`, `SMBSessionSigningAlgorithm`, and `SMBSessionEncryptionAlgorithm`
(new dialects and algorithms) and to the fields of `SMBNegotiatedSecurity`: read the values a
session returns rather than constructing `SMBNegotiatedSecurity` yourself.

## Network transport implementation note

`NWConnectionTransport` currently turns each nonempty segment into its own `Data`, then
enqueues the frame's segments in one Network.framework batch on the shared, non-final
default message context (a separate context per frame stalled the following frame on a real
TCP loopback). Frames are serialized by a FIFO gate. `NWConnection.send` also accepts
`DispatchData`; per-segment `Data` is used here because it keeps ownership and buffer lifetime explicit for Swift `[UInt8]` inputs without
adding discontiguous-storage conversion and retention machinery. The performance effect of
this implementation has not been measured. A send returns after all of its
`contentProcessed` callbacks complete; this indicates processing by Network.framework, not
an acknowledgement from the peer.

## Wire diagnostics

`SMBEE_DEBUG=1`, `SMBEE_TRACE_WIRE=1`, and `SMBEE_TRACE_WIRE_FULL=1` enable full SMB
packet hex in session diagnostics. When an SMB session has an encryption key, plaintext
packets are redacted to their label and byte count even in full-trace mode. This applies
to outbound packets before encryption, inbound packets after decryption, and the
VALIDATE_NEGOTIATE_INFO exception send path. Encrypted transform ciphertext may still be
shown in full. Sessions without an encryption key keep the existing trace behavior.

The diagnostic lines that `SMBEE_DEBUG=1` and `SMBEE_PERF=1` print (as opposed to the packet hex) name files by
FileId prefix, never by remote path. `[upload] cleanup_incomplete` (issue 192) names a temporary file by its
`.smbee-<UUID>.tmp` name only.

`SMBWarning` (issue 187) carries the same kind of line: `message` names the session by its diagnostic ID, files by
FileId prefix and trees by TreeId (`tree=0x…`), local items by the part SMBee generated (`item=smbee-<UUID>.tmp`,
`.part`, or `item=smbee-backup-<UUID>`), never by remote path, local path or credential. The local warnings of the one-shot `download` come after
its session is closed and name no session; `downloadDirectory` runs on one session (issue 126) and names it. `reason` is a stable identifier for filtering and counting
(`cleanup_close_failed`, `unlock_failed`, `disconnect_failed`, `keepalive_failed`, `cleanup_ledger_limit`,
`close_barrier_timeout`, `lsar_close_failed`, `upload_cleanup_incomplete`, `upload_cleanup_unexpected`,
`session_closed_on_fault`, `one_shot_connection_lost`, `tree_cleanup_failed`, `local_cleanup_failed`,
`local_restore_failed`, `local_permissions_failed`, `socket_option_failed`, `socket_close_failed`, `transport_invariant_broken`,
`dfs_fallback_unexpected_status`, `watch_reconnect_failed`, `entry_name_undecodable`, `server_side_copy_refused`,
`compounded_read_refused`); new reasons may be added in 0.x, and the wording of `message` may change. Under `SMBEE_DEBUG=1` each warning of a session is also
a `[warn]` line in the session diagnostics; those sessionless local warnings are `[warn]` lines under `SMBEE_PERF=1`
only.

## Deprecated names

The table below lists every deprecated name; the first came with issue 226. A renamed argument keeps its old name as
a deprecated overload that forwards to the new one, until 1.0. The old overload has no default for the renamed
argument, so a call that omits it resolves to the new overload; a reference to the method as a function value can
become ambiguous (see "Not currently guaranteed"). There are no release tags yet, so "Since" names the issue that made
the rename. A deprecated name with no replacement stays until 1.0 so that code naming it keeps compiling.

| Deprecated | Replacement | Since |
| --- | --- | --- |
| `SMBCleanupFailureResource.session` | None: SMBee never throws it. Drop the `case` from a `switch` | issue 193 |
| `rename(..., replaceIfExists:)` on `SMBee`, `SMBClient`, and `SMBClientSession` | `rename(..., overwrite:)` (same meaning) | issue 226 |

## Breaking changes

There are no release tags, so a change that a consumer may need to act on is listed here, newest first,
with the issue that made it and its date. The list covers the 0.1 source contract, changed behavior of
existing calls, and the keys and types of `smbcli --json` ([smbcli-json.md](smbcli-json.md)). A rename that
keeps a deprecated overload is listed under "Deprecated names" instead, and new enum cases are not listed
(see "Error contract"). The list starts with issue 249; earlier changes are only in the git log.

| Date | Issue | Change | What to do |
| --- | --- | --- | --- |
| 2026-12-28 | 067 | `SMBClientSession.readPrefix` and `withPrefixReadStream` with a `maxLength` of up to 64 KiB send CREATE and READ in one frame, and neither call waits any more for the answer to the CLOSE. The data comes after one round trip instead of three, and the server has the file open for about one round trip after the call has returned. What this session sends next goes out after the CLOSE, and `close()` waits for its answer. While the two are in one frame, `requestTimeout` counts for both from the moment the frame is sent, and a call whose task is cancelled throws `CancellationError` at once instead of after the answer to its READ; its CLOSE then goes out when both answers have come | Nothing in most cases. A file that another connection deletes right after the call can stay in the directory until the CLOSE arrives. A test server that takes one request from each frame has to follow `NextCommand` |
| 2026-12-28 | 0353 | A session with more than 64 operations at once keeps its connection. Each operation ends with a CLOSE, and the 65th CLOSE waiting for its answer used to close the connection (`cleanup_ledger_limit`), as did cancelling more than 64 requests that waited for theirs; the other operations failed with `SMBTransportError.connectionClosed`. Now only cleanups the server refused or left unanswered past their deadline count toward that limit, and cancelled requests have only their own deadline | None. A limit that kept a session under 64 operations for this reason can go |
| 2026-12-28 | 0346 | `smbcli setacl` takes one ACE per `--allow` or `--deny`, so the URL can follow an ACE, as in the usage line. `setacl --allow <ace> <url>` used to end with exit code 2 and "Missing expected argument '<url>'". More than one ACE after an option (`--allow <ace> <ace>`) used to be accepted and now ends with exit code 2, before it connects | Repeat the option for each ACE: `--allow <ace> --allow <ace>`. A script that passes a list after one option (`--allow "${aces[@]}"`) fails only when the list holds more than one ACE |
| 2026-12-28 | 0351 | `upload(fileURL:)` (`SMBClient`, `SMBClientSession`, `SMBee`) refuses, before it opens the destination, a source that cannot say how much it holds: a directory, a pipe, a terminal, a device other than `/dev/null`, and a file that reports 0 bytes but is not empty, as most under `/proc` do. It used to empty an existing destination and then fail, or to end as complete with an empty file. For a named pipe it used to wait until someone wrote to it. To tell, it reads one byte of a file that reports 0 bytes, and now waits when that read does, as for `/proc/kmsg`. `uploadDirectory` reads each local directory before it makes the remote one. One that is missing, cannot be read or holds a name with a backslash used to leave an empty remote directory and a `.mkdir` action, or to count as skipped (`.skip`) where `skipExisting` found the remote one; now it only fails. A file, or a symbolic link to a directory, given as the directory fails on Linux too, where it ended as complete, and no longer leaves an empty remote directory on either. On macOS an upload of `/dev/null` no longer fails when another process writes to the device meanwhile, and an upload of anything in `/dev` no longer ends the process where the device number of `/dev` is negative: each start of a Mac gives it a new one, of either sign. See `SMBee` ("Sources of an upload") | Save the output of a pipe to a file first. Pass the directory itself, not a link to it. In a tree, leave out what cannot be sent with `exclude` (for a name with a backslash, the directory that holds it), or pass `continueOnError`, which sends the rest and then fails with `SMBError.recursiveOperationIncomplete`. Neither helps with the directory you pass itself: make it readable, or rename what holds the backslash. After an upload that stopped on the way, run it again with `resume`: `skipExisting` alone skips a directory that is already there, also when not all of it was sent. Earlier runs may have emptied files that were already on the server, and left empty files and directories there |
| 2026-12-28 | 0351 | `smbcli put` without `--recursive` checks its source before it connects. One that is missing, cannot be read or cannot be sent ends with exit code 1 also where the connection would fail (it was 3, 4 or 5), and one that exists but cannot be read or sent also with `--skip-existing` and an existing destination (it was 0). A directory ends with 2 and, with `--json`, the `category` `usage` (it was 1 and `other`, or 3, 4 or 5 where the connection would fail). A named pipe ends with 1 at once, also inside the tree of a `put -r`; both used to wait for a writer, whatever `--operation-timeout` said. A `put -r` whose source and whose destination's parent are both missing ends with 1 (it was 4). With `--skip-existing` and an existing destination, `put -r` of a directory that is missing, cannot be read or holds a name with a backslash ends with 1 (it was 0); at the root of a share, where the directories inside are looked at one by one, so does one of these that cannot be read or holds such a name. `put -r` of a file, and `put -r` and `mput -r` of a symbolic link to a directory, end with 1 on Linux too (it was 0, with nothing sent). `put`, `put -r` and `mput` end with 1 at a file that reports 0 bytes but is not empty, and `put` and `put -r` at a device other than `/dev/null` and a terminal (it was 0, with an empty file sent). `mput`, and `put --create-dirs`, no longer make the remote parents of a file that cannot be sent | As in the row above; the options are `--exclude`, and for `put -r` also `--continue-on-error`, which still ends with 1, and `--resume`. A script that takes 3, 4 or 5 for a problem of the server, or 0 for a kept file, can now get 1 or 2 for its source |
| 2026-12-28 | 0350 | `smbcli get` refuses a local destination that begins with `smb:`, `file:` or another `scheme://` with exit code 2, before it connects. It used to take most of them for a relative path: the download went to a directory named after the URL, its password included, and ended with 0. Some macOS builds, depending on the SDK they link, dropped `file:` and saved to the path after it | Give a path: `/tmp/x` for `file:///tmp/x`. If the local name itself begins this way, put `./` in front of it. `cp` copies within a share. Remove what earlier runs left under such names: they can hold the password |
| 2026-12-27 | 0348 | A non-atomic recursive `downloadDirectory` with `skipExisting` (`SMBClient`, `SMBClientSession`, `SMBee`, `smbcli get -r --skip-existing`) treats a dangling symbolic link at a destination as an existing item before it transfers anything. For a file it used to download the contents and then report `.skip`, and a dry run reported `.download`. For a directory, without `resume`, it used to fail; it now reports `.skip` and does not download the subtree. As for any existing item, the skip is reported also for a file that `include` leaves out | Remove the dangling link if the item should be downloaded |
| 2026-12-26 | 0347 | `smbcli cp --skip-existing` without `--recursive` keeps an existing destination file and exits 0, printing `skip <path>` (with `--json`, the success object has `"action":"skip"`). It used to ignore the flag: replace the file with `--replace`, or fail without it. A destination that is a directory still fails, unless the server refuses to stat it and reports it as a name collision. A destination that is the source fails. `mget --skip-existing` counts as skipped, instead of failing, a file whose local name is a dangling symbolic link or was taken during the transfer | Drop `--skip-existing` from a single-file `cp` that should replace, or that should fail on an existing destination |
| 2026-12-23 | 324 | `smbcli get --skip-existing` and `put --skip-existing` without `--recursive` keep an existing destination file and exit 0, printing `skip <path>` (with `--json`, the success object has `"action":"skip"`). They used to ignore the flag and replace it, or fail with `--no-replace`. A destination that is a directory still fails, and `--resume` still continues the existing file | Drop `--skip-existing` from a single-file command that should replace |
| 2026-12-22 | 320 | `copy` and `copyDirectory` have the server copy the data (FSCTL_SRV_COPYCHUNK_WRITE). The request carried a wrong control code before, so every copy went through the client. A server that refuses the request is copied from with READ and WRITE as before, with the new `server_side_copy_refused` warning unless it has no server-side copy | A copy no longer moves the data over the connection, so do not measure its progress by the bytes received. Each request has the server copy up to 4 MiB before it answers: allow for that in `timeout` and `requestTimeout` |
| 2026-12-22 | 322 | A signed response without SMB2_FLAGS_SERVER_TO_REDIR, which MS-SMB2 requires on every response, fails the session with `SMBCodecError.invalidValue`. A request that someone on the path sent back to the client was accepted as its own response | None for a server that follows the specification |
| 2026-12-22 | 310 | An auto-reconnecting watch (`SMBClientSession.withChangeNotifications(autoReconnect: true)`, `smbcli watch --reconnect`) counts a resubscription that is lost within 10s of the server accepting its CHANGE_NOTIFY: it waits 2s, 4s, 8s and so on as after a failed reconnect, reports `watch_reconnect_failed` (with `stage=short_subscription`), and after `maxReconnectAttempts` such losses in a row throws the last error. It used to reconnect at once and forever. A resubscription that lasts 10s still starts a fresh count. The `watch_reconnect_failed` message now carries `stage=` (`reconnect`, `resubscribe` or `short_subscription`) before `attempt=` | A watch on a session whose receive timeout is under 10s (`timeout:`, `smbcli --timeout`) on a quiet directory is lost at every timeout and now ends after `maxReconnectAttempts` of them: watch with a longer timeout or `nil` |
| 2026-12-18 | 277 | An auto-reconnecting watch counts connection loss during directory open or before its own first CHANGE_NOTIFY is accepted against the same retry budget as a failed reconnect. A pending response or successful final response resets the budget. A reconnect still emits a gap overflow before resubscribing | A server that repeatedly reconnects but cannot establish the new watch now ends it with the last error instead of reconnecting indefinitely |
| 2026-12-18 | 303 | A download (`SMBClient`, `SMBClientSession`, `SMBee`, `smbcli get`) refused by its local destination throws the new `SMBCodecError.localDestination(_:)` with an `SMBLocalDestinationProblem` (`alreadyExists`, `isDirectory`, `resumeMismatch`) instead of `invalidValue("local destination already exists")` / `("local destination is a directory")` / `("local resume prefix does not match remote file")`; the sentence (`errorDescription`, smbcli) is the same, and `SMBRecursiveFailure.message` reads `localDestination(…)`. A resumed download whose local file is longer than the remote file now throws `resumeMismatch` too; when its first 64 KiB matched it threw `invalidValue("read range starts past end of file …")` | Match `SMBCodecError.localDestination(.alreadyExists)` and the other problems instead of the string. An exhaustive `switch` over `SMBCodecError` needs the new case |
| 2026-12-18 | 295 | `POSIXSocketTransport` throws `SMBTransportError.socketFailure("send failed: errno …")` / `("receive failed: errno …")` when the kernel ends an established connection with ETIMEDOUT, as `NWConnectionTransport` already did. It threw `timedOut`, so `SMBFailureKind` was `transportTimedOut` and is now `transportClosed`. A recv or send that reaches its own `timeout` still throws `timedOut` (EAGAIN), and a connect that times out still throws `connectFailed` with reason `timedOut` | Treat it as a lost connection, as on `NWConnectionTransport`; reconnecting is the same for both kinds |
| 2026-12-18 | 302 | The `operation` of three errors names the public call in upper snake case (see `SMBError`): the one-shot `copyDirectory` reports `connectionLost(operation: "COPY_DIRECTORY")` and the `one_shot_connection_lost` warning says `operation=COPY_DIRECTORY` (it said `COPY`, as `copy` does), the refusal of a resumed `uploadDirectory` without `overwrite` throws `nameCollision(…operation: "UPLOAD")` (it said `"resume upload size check"`), and `SMBClientSession.withTree` refuses with `treeUnavailable(…operation: "WITH_TREE")` (it said `"withTree"`) | Match the case, not the string; if you matched the old string, use the new one |
| 2026-12-18 | 304 | Connecting to a server that answers NEGOTIATE with STATUS_NOT_SUPPORTED because it shares none of the offered dialects throws `SMBError.securityPolicyNotMet` ("the server supports no dialect at or above the required minimum SMB 3.1.1") when `minimumDialect` is above SMB 3.0. It used to throw `SMBError.unsupported(status: 0xC00000BB, operation: "NEGOTIATE")`, which it still throws with a minimum of SMB 3.0. `connectFollowingDFS` and the other DFS calls no longer read that failure of a hop as "not in DFS" (with a `dfs_fallback_unexpected_status` warning and a second connect that failed the same way): it ends the call. `smbcli` still exits 1 | Catch `securityPolicyNotMet` for a server below the minimum you asked for, as for one that selects a lower dialect |
| 2026-12-18 | 308 | The progress of a resumed upload from a file (`upload(…fileURL:…resume: true…)` on `SMBClient`, `SMBClientSession` and `SMBee`, `smbcli put --resume`) counts this transfer: `totalBytes` is the bytes after what the server already has, `bytesTransferred` starts at 0, and `bytesPerSecond` counts from the first WRITE (after the prefix check). It used to count the whole file, starting at the size already on the server, so a percent went from that point to 100. A resumed download and a ranged read already counted this way | Add the size already at the destination yourself to show a position in the whole file |
| 2026-12-18 | 288 | A received SMB 3.1.1 message encrypted with AES-GCM whose tag does not verify fails with `SMBCodecError.invalidValue("AES-GCM authentication failed")`, the same type an AES-CCM tag failure already gave. It used to fail with swift-crypto's `CryptoKitError`, which `SMBFailureKind` did not classify. `SMBCrypto.aesGCMOpen` throws the same. The `securityPolicyNotMet` message for a dialect below `minimumDialect` now names the selected dialect and the minimum (for example "the server selected SMB 3.0, below the required minimum SMB 3.1.1"). | Catch `SMBCodecError` for a failed tag under either cipher. Do not parse the message. |
| 2026-12-18 | 294 | The one-shot `listShares` and `lookupSIDs` (`SMBClient` and `SMBee`) report a loss of the connection after it was established as `SMBError.connectionLost(operation: "LIST_SHARES")` / `"LOOKUP_SIDS"` with a `one_shot_connection_lost` warning, like the other one-shot calls. They used to let the `SMBTransportError` through: `connectionClosed`, `socketFailure`, and `timedOut` from the request timeout or from the socket `timeout` while the server does not answer the SMB handshake. A connection that was never established still throws `connectFailed` / `invalidAddress`. They still do not retry | Catch `connectionLost` where you caught those `SMBTransportError` cases from these two calls |
| 2026-12-18 | 281 | A non-atomic recursive `downloadDirectory` with `skipExisting` (`SMBClient`, `SMBClientSession`, `SMBee`, `smbcli get -r --skip-existing`) no longer replaces a local item that appears at a file's destination during the transfer: an item of any kind there (file, directory, symbolic link, even a dangling one) is reported as `.skip` and kept. It used to replace a regular file with `overwrite: true` and report `download` (with `overwrite: false` it failed), and to fail on a directory or a dangling link. A local failure while installing such a file is now a `POSIXError` (for example `EACCES`) where it used to be a `CocoaError`. On a volume with neither an exclusive rename nor hard links (exFAT on macOS) a file or symbolic link created between the check and the rename can still be replaced. `resume` with `overwrite: true` still replaces a file of another size | Catch `POSIXError` as well as `CocoaError` if a recursive skip-existing download's local errors are matched by type |
| 2026-12-17 | 289 | The periodic ECHO that `SMBClientSession.startKeepAlive` starts no longer inherits the calling task's task-local values: an operation deadline in scope where it was started no longer bounds the keepalive, and a `keepalive_failed` warning goes only to the handler the session was built with, not to one set with a task-local scope around `startKeepAlive`. The keepalive also no longer keeps such a handler (and what it captures) alive after the session is released | Pass the warning handler when building the session if keepalive warnings should reach it |
| 2026-12-17 | 288 | `SMBError.treeUnavailable(treeId:operation:)` names the operation the same way wherever a request was refused for its Tree: an ordinary request by its command without the ` response` suffix (`"CREATE"`, `"QUERY_INFO attribute tag"`), a READ or WRITE transfer by its command (`"READ"`, `"WRITE"`). A request refused after it waited for credit or in the send queue used to say `"CREATE response"`, and a transfer refused there `"READ transfer response"` | Compare `operation` with the command name, not with a `... response` label |
| 2026-12-17 | 280 | A file `download`, and each file of a recursive `downloadDirectory` (`SMBClient`, `SMBClientSession`, `SMBee`, `smbcli get`), throws `SMBCodecError.invalidValue("local destination is a directory")` when the local destination is a directory, also with `overwrite: true`; it used to replace the directory and its contents with the file. An atomic `downloadDirectory` still replaces a directory with the downloaded directory | Remove or rename the local directory first if it should be replaced |
| 2026-12-17 | 282 | An atomic `downloadDirectory` observes cancellation requested by the final `onAction` before installing the staged directory. It used to publish the completed tree and return success, even if cancellation was already requested. Once installation starts, it is not rolled back | Handle `CancellationError` as for cancellation earlier in the transfer |
| 2026-12-17 | 267 | When the credential provider of an `autoReconnect` watch (`SMBClientSession.withChangeNotifications`) throws while reconnecting, the watch ends at once with that error, as the 189 row says, also when the error is an `SMBTransportError` (`timedOut`, `connectionClosed`, …) or an `SMBError` for a lost connection; it used to treat those as the connection failing and retry them with the backoff up to `maxReconnectAttempts`. A provider that throws `CancellationError` still ends the watch as cancelled | A provider that wants a transient failure of its own (a keychain or vault lookup that timed out) retried should retry inside the provider |
| 2026-12-17 | 146 | `readlink` throws `SMBCodecError.invalidValue` for a symlink or mount point whose name has an odd UTF-16LE byte length; it used to return the name without its last byte. `uploadDirectory(skipExisting: true)` (`SMBClient`, `SMBClientSession`, `SMBee`) skips a local file whose remote name is a directory (Samba answers `STATUS_FILE_IS_A_DIRECTORY`) and reports `.skip`; it used to record a failure | Catch `invalidValue` from `readlink` if you read such links. Expect `.skip` instead of a failure for those files |
| 2026-12-17 | 265 | When `onEntry`, `onChange` or `onChunk` throws an `SMBTransportError` (`connectionClosed`, `timedOut`, `socketFailure`), that error comes back as thrown from the one-shot `withDirectoryStream`, `withChangeNotifications` and `withReadStream` (and their `SMBee` forms) and from `SMBClientSession.withReadStream` / `withPrefixReadStream`; it used to come back as `SMBError.connectionLost(operation:)`, with a `one_shot_connection_lost` warning from the one-shot calls. A real loss of the connection is still `connectionLost` | Catch the `SMBTransportError` your callback throws where you used to catch `connectionLost` for it |
| 2026-12-16 | 264 | After Ctrl-C, `smbcli` waits at most 1 second for its interrupt message or JSON error object when stdout or stderr is a pipe nobody reads, then ends by SIGINT without it; it used to wait for the write and could not end | Nothing, unless a wrapper relied on always getting the error object: the exit status (SIGINT, `$?` 130) is the signal |
| 2026-12-16 | 263 | The temporary file of a one-shot `download`, the staging directory of an atomic `downloadDirectory` and the Linux replacement backup are named `.smbee-<UUID>.tmp` / `.smbee-backup-<UUID>` without the destination's name when `.<name>.<generated part>` would pass 255 bytes; such a download used to fail with ENAMETOOLONG before it started | A tool that finds leftovers by the destination's name also looks for names starting with `.smbee-` |
| 2026-12-16 | 262 | An ordinary notification's `onChange` error does not trigger reconnect. It ends the watch with that error while the session is open; if `close()` has already ended the watch when the error is handled, the call returns normally. Previously, a connection error from another session's operation could cause this watch to reconnect and deliver `.overflow` | Catch the error around the watch, or handle it inside `onChange`, if the watch should go on |
| 2026-12-16 | 261 | With `skipExisting: true`, a recursive `uploadDirectory` without `resume` and `copyDirectory` skip what exists even when `overwrite` is true: an existing file is kept, and `copyDirectory` skips an existing directory with its whole subtree (it used to merge into it and replace its files). `smbcli put -r` / `cp -r` with `--skip-existing` behave the same, as their help says | To replace existing files, leave `skipExisting` false (`--skip-existing` off) |
| 2026-12-12 | 195 | `POSIXSocketTransport` reads again when a signal that the process catches interrupts a recv (EINTR); it used to throw `connectionClosed` and end the session. With a `timeout`, an EINTR that comes after the timeout has passed since the recv or send began throws `timedOut`, so a call that a signal interrupts can wait up to about twice the timeout (the socket timeout starts over at each retry); a send that ends this way also ends the connection, as a send timeout does | A process that installs signal handlers no longer loses the session to them. Code that treated `connectionClosed` during a signal as the end of the connection gets the read result or `timedOut` instead |
| 2026-12-11 | 195 | A listing leaves out entries whose names cannot be decoded as UTF-16 (an unpaired surrogate, which was listed as U+FFFD, or an odd length, whose last byte was dropped). A recursive delete, copy or download records them as a failure of their directory (its dry run included) instead of finishing as complete: under `continueOnError` it ends with `recursiveOperationIncomplete`, whose failure names the directory; without it, it throws `SMBCodecError.invalidValue` when it lists that directory. `smbcli mget` stops before transferring anything, naming the directory. A change notification that holds such a name is delivered as `SMBChangeNotifyEvent.overflow`. All report the `entry_name_undecodable` warning | Handle `.overflow` by rescanning, as for a server overflow; expect a recursive operation on such a directory to end with a failure |
| 2026-12-11 | 126 | The one-shot `SMBClient.downloadDirectory` / `uploadDirectory` (and `get -r` / `put -r`) run the whole tree on one connection instead of one per file. With `continueOnError: true`, a lost connection or a share the server dropped now ends the run with that error (`connectionLost(operation: "DOWNLOAD_DIRECTORY")` / `"UPLOAD_DIRECTORY"`, `smbcli` exit 5) instead of being recorded per file; a connection lost while connecting is not retried; an upload `dryRun` without `resume` connects once; the `local_cleanup_failed` warning for an atomic staging directory it could not remove names the session (`session=<id> item=...`). | Expect the connection error from a run that lost its connection, and rerun with `resume` to continue it. To run several trees on a session you hold, use the new `SMBClientSession.downloadDirectory` / `uploadDirectory`. |
| 2026-12-11 | 130 | `SMBURLParser.parseProbeURL(_:)` is removed. Nothing in SMBee or `smbcli` called it, and `SMBURLParser` is one of the types that follow `smbcli` (see "Not currently guaranteed") | Use `parseServerURL(_:)` and read its `host` and `port` |
| 2026-12-11 | 190 | `SMBRecursiveFailure` has a new stored property `underlying` (`(any Error)?`): the error of any type an item failed with, `nil` from `init(path:message:)`. `==` is written out and compares `path`, `message` and `error` as before, not `underlying`. smbcli prints the sentence of an `SMBTransportError` or `SMBCodecError` item (for example "The operation timed out") in the failure lines of `recursiveOperationIncomplete`, text and the `error` key of `--json`, where it printed the case (`timedOut`); other non-SMB items still print `message` | Read `underlying` to classify a failure that is not an `SMBError`. Do not rely on `==` to tell failures with different `underlying` apart |
| 2026-12-11 | 150 | `connectFollowingDFS`, `resolveDFS`, `listFollowingDFS` and `readFollowingDFS` throw the referral's `SMBError.unsupported` instead of treating the path as not in DFS when the status says the session is gone (STATUS_USER_SESSION_DELETED, STATUS_NETWORK_SESSION_EXPIRED), the account is refused, the share name is unknown (STATUS_BAD_NETWORK_NAME), or the referral list is larger than the 64 KiB asked for (STATUS_BUFFER_OVERFLOW). STATUS_NOT_FOUND and STATUS_FS_DRIVER_REQUIRED still mean not DFS; other statuses still fall back with `dfs_fallback_unexpected_status` | Catch the error where the operation after the fallback used to fail. A namespace with more than 64 KiB of referrals is not followed yet |
| 2026-12-11 | 181 | GUIDs go on the wire in the MS-DTYP 2.3.4.2 order (Data1, Data2 and Data3 little-endian). `SMBProbeResult.serverGuid` (and `smbcli probe`, text and `--json`) reads the server's GUID as Windows shows it; it used to have the first 8 bytes in another order. `SMBNegotiateCodec.encodeRequest(clientGuid:)` sends the given `UUID` in that order | Compare a `serverGuid` you stored before this change with the new value only after re-reading it |
| 2026-12-11 | 181 | `SMBCLIExitCode.code(for:)` returns `connection` (5) for `.unsupported` with STATUS_USER_SESSION_DELETED or STATUS_NETWORK_SESSION_EXPIRED, where it returned 1. `SMBClientSession.withChangeNotifications(autoReconnect: true)` reconnects on them instead of throwing, and retries a reconnect that fails with them, and `copyDirectory` and `deleteRecursively` with `continueOnError: true` throw them at once instead of recording them against each item. The `SMBError` value is unchanged | A consumer that compared these exit codes with 1 reads 5. Catch these where you catch `SMBError.connectionLost` from a recursive operation |
| 2026-12-11 | 225 | `downloadDirectory` / `uploadDirectory` with `resume: true` keep `overwrite: false`: a destination file of another size is skipped with `skipExisting`, and otherwise fails (`SMBCodecError.invalidValue` for a download, `SMBError.nameCollision` for an upload, before any data is sent). It used to be replaced whatever `overwrite` said. Single-file `resume` is unchanged | Pass `overwrite: true` (or leave it out) to replace files of another size as before |
| 2026-12-11 | 190 | Recursive operations with `continueOnError: true` throw a cancellation (`CancellationError`) at once instead of recording it as the failure of one item. `copyDirectory` and `deleteRecursively` (one session for every item) also throw a lost connection, a request timeout or a share the server dropped at once (`SMBTransportError`, `SMBError.connectionLost`, `.networkNameDeleted`, `.treeUnavailable`). `downloadDirectory` and `uploadDirectory` still record those against the file (until issue 126 below). `perFileTimeout` running out is still recorded, as `SMBTransportError.timedOut`. | Catch these errors where you caught `recursiveOperationIncomplete` and expected them inside its `failures`. |
| 2026-12-11 | 189 | `SMBClientSession.withChangeNotifications(autoReconnect: true)` waits between failed reconnects (2s, 4s, 8s, 16s, then 30s each; the first reconnect still starts at once), so the 5 attempts it makes when `maxReconnectAttempts` is not given span about 30s instead of ending within a second. A reconnect that fails for a reason other than the connection (a rejected logon, a share that does not exist, a credential provider that throws) throws at once instead of being tried until the attempts run out. `close()` ends a watch that is waiting. Each failed reconnect reports an `SMBWarning` with reason `watch_reconnect_failed` | Expect a watch to take up to about 30s longer to give up on a server that stays down. Catch the logon or share error where it used to come after the attempts ran out |
| 2026-12-11 | 144 | `SMBShareName` and `SMBPath` (`init`, `normalize`, `join`), and the operations that check their path with them, throw `SMBCodecError.invalidValue` for a name or component containing NUL (MS-FSCC 2.1.5.2 does not allow it in a file name). `SMBURLParser.parseReadURL` (and `smbcli`) throws for an empty component inside the path (`smb://host/share/a//b`); leading and trailing slashes are still dropped. `SMBClientSession.directoryEntry(matching:)` throws for an empty component, as `stat` does, instead of skipping it. | Remove NUL from names, and write each path component once. |
| 2026-12-10 | 180 | `connectFollowingDFS`, `resolveDFS`, `listFollowingDFS` and `readFollowingDFS` (on `SMBClient` and `SMBee`) ask the first DFS referral of the `host` argument, and, when the path is not in a DFS namespace, use `host` as the server (`resolveDFS` returns it; the others connect to it). They used to connect to the server named in the UNC path and ignore `host`. Samba answers `STATUS_NOT_FOUND` when the UNC names a server it does not take for itself, so with `host` an address and a UNC server name Samba does not know, a DFS path is treated as not DFS. A referral that fails with a status other than `STATUS_NOT_FOUND` or `STATUS_FS_DRIVER_REQUIRED` is still treated as not DFS, and reports an `SMBWarning` with reason `dfs_fallback_unexpected_status` (`resolveDFS`, `listFollowingDFS` and `readFollowingDFS` take no handler: an enclosing `withWarningHandler` gets it). | Pass the server to connect to as `host`, and name the server in the UNC path as the server knows itself. Code that passed the UNC server name as `host` is unchanged. |
| 2026-12-10 | 148 | `NWConnectionTransport` throws `SMBTransportError` instead of `NWError`: a connect that fails throws `connectFailed` (or `invalidAddress` for an unknown name), a send or receive on a lost connection throws `socketFailure`, and `close()` during a call throws `connectionClosed`. A connect to a refused port or an unknown name fails instead of waiting until cancelled; one waiting for a network or a Local Network permission still waits, without a bound. | Catch `SMBTransportError` where code caught `NWError`. A connect that still waits (an address that does not answer, no network, a permission prompt) waits until cancelled: cancel it or give it a deadline. |
| 2026-12-10 | 154 | `SMBRecursiveAction` has a new stored property `relativePath`, and the library fills it in every action it reports. Equality compares it, so a reported action no longer equals `SMBRecursiveAction(kind:path:)` (that initializer leaves `relativePath` empty). smbcli's recursive `--json` lines gain a `relativePath` key. | Build expected actions with `SMBRecursiveAction(kind:path:relativePath:)`, or compare `kind` and `path` only. Read `relativePath` instead of cutting the operation's root off `path`. |
| 2026-12-10 | 168 | `SMBNegotiateCodec.encodeRequest(clientGuid:messageId:salt:offeredDialects:)` no longer has a default `salt` (it was 32 zero bytes). A call that leaves it out does not compile. Every connect (`SMBClient.connect`, the `SMBee` calls) and `SMBProbe.probe` now sends a new random salt in its NEGOTIATE. | Pass `salt:` explicitly: 32 bytes from a cryptographically secure generator such as `SystemRandomNumberGenerator`, drawn anew for each NEGOTIATE (MS-SMB2 3.2.4.2.2.2). |
| 2026-12-10 | 201 | Connecting with an `SMBCredential` whose `isAnonymous` is true but which also has a username, password, NT hash, or domain throws `SMBCodecError.invalidValue` before anything is sent. It used to log on anonymously and ignore them. | Use `SMBCredential.anonymous` unchanged for anonymous access, or a credential with `isAnonymous` false to log on as the user. |
| 2026-12-10 | 201 | An SMB 3.1.1 connect with credentials fails with `SMBError.protocolError` when the final SESSION_SETUP response lacks SMB2_FLAGS_SIGNED, and with `SMBCodecError.invalidValue` when the server requires signing and that response's signature does not verify (not checked under an AES-256 cipher). Samba signs it in every profile tested. | Nothing for a server that follows MS-SMB2 §3.3.5.5.3. A connect that now fails is a server not signing that response, or a modified response. |
| 2026-12-09 | 209 | `SMBClientSession.withFileLock` throws `SMBError.cleanupFailed(resource: .file(...), underlying:)` instead of returning the body's result when the body returned and the UNLOCK then failed (also `smbcli lock`, exit code 5). The UNLOCK fails when the server dropped the open and its lock during the body: a `close()` of the session, a lost connection. It used to return the result and only warn `unlock_failed`. When the body throws, its error is still thrown and a failed UNLOCK still only warns | Treat the error as "the body may have run without the lock". A cancellation that stops the UNLOCK throws `CancellationError` instead of the result too |
| 2026-12-09 | 142 | A `timeout` below 1µs given to `POSIXSocketTransport` (and through it to `SMBClient.connect`, the one-shot calls, and `smbcli --timeout`), zero and negative too, now limits each recv and send to 1µs; it used to set no limit at all. Timeouts are also rounded up to whole microseconds instead of down. A negative `requestTimeout:` or `cleanupTimeout:` of `SMBClient.init` counts as zero; it used to trap when a cleanup started | Pass `nil` for no limit. A zero or negative timeout is not refused: a connect that has to wait fails with `timedOut` at once, and one that completes at once succeeds, after which each recv and send times out after 1µs. The cleanup deadlines it sets are already past |
| 2026-12-09 | 223 | `SMBCLIExitCode.code(for:)` returns `authentication` (3) for `.unsupported` with an account status (STATUS_ACCOUNT_DISABLED, STATUS_ACCOUNT_LOCKED_OUT, STATUS_ACCOUNT_EXPIRED, STATUS_PASSWORD_EXPIRED, STATUS_PASSWORD_MUST_CHANGE, STATUS_ACCOUNT_RESTRICTION) and `notFound` (4) for `.unsupported` with STATUS_BAD_NETWORK_NAME, where it returned 1. The `SMBError` value is unchanged | A consumer that compared these exit codes with 1 reads the new codes |
| 2026-12-09 | 222 | `SMBError`, `SMBTransportError`, and `SMBCodecError` conform to `LocalizedError`, so `localizedDescription` gives SMBee's sentence instead of Foundation's generic one. `smbcli` prints the same sentence in the text and in the `error` key of `--json` | A consumer that declared its own `LocalizedError` conformance for these types gets a redundant-conformance compile error: remove it |
| 2026-12-07 | 247 | `STATUS_CANCELLED` in the result of the LSA SID lookup (`lookupSIDs`) throws `CancellationError`, as a server `STATUS_CANCELLED` in an SMB2 reply does. It threw `SMBError.cancelled(status:operation:)`, which SMBee no longer produces | Handle `CancellationError` where you handled `SMBError.cancelled` |
| 2026-12-07 | 249 | `delete` reports a directory it could not delete because it is not empty. Without `recursive` it throws `SMBError.directoryNotEmpty(status:operation:)` and the directory stays; against Samba it used to return without an error, and the directory stayed. With `recursive`, a directory that is still not empty when its turn comes (another client added a child, or a child stays delete-pending) now fails like any other item: `directoryNotEmpty` is thrown, or with `continueOnError` it is listed in `recursiveOperationIncomplete` and `onAction` gets no `.delete` for it | Catch `directoryNotEmpty`, or pass `recursive` to delete the contents too |

## Credential migration

`SMBCredential.password` remains source-compatible in 0.1, but direct secret reads and
writes are not intended for the 1.0 API. The staged replacement and deprecation plan is
tracked in issue 063 (`issues/pending/`, deferred until just before 1.0).
No deprecation attribute will be added until a non-readable replacement credential API
exists. Continue supplying secrets through `SMBCredential(username:password:domain:)` or
an `SMBCredentialProvider`. `SMBClient.connect(..., credential:)` retains a reconnect closure that
captures the supplied credential for the session lifetime. Use the `credentialProvider:` overload
if you do not want a fixed credential captured; its provider closure is retained for the session and
called whenever credentials are needed, so it can return a fresh credential for each reconnect.

## Not currently guaranteed

- ABI or module stability for previously compiled clients.
- Compatibility of function-value references when overload signatures change.
- A stable binary framework or other binary release artifact. Artifact distribution is
  outside the scope of the current release backlog.
- The types that exist for `smbcli`: `SMBCLIOutput`, `SMBCLIExitCode`, `SMBTransferVerification`, and
  `SMBURLParser`. They are public because the CLI target uses them, and they follow the CLI: a change to
  its JSON output (docs/smbcli-json.md), its exit codes, or a new `SMBError` case can change them in any
  release. Do not build on them; they may move into the `smbcli` target later (issue 130).

Consumers should rebuild after updating the package, read "Breaking changes" for the range they
update over, and pin an exact revision when they need a frozen pre-1.0 API.
