# Errors and Cancellation

Handle SMB status, transport, validation, and Swift cancellation separately.

SMBee exposes three error families:

- ``SMBError`` for mapped SMB status and session-level failures.
- ``SMBTransportError`` for connection failures and operation deadlines. A connection that was never established is
  ``SMBTransportError/connectFailed(_:)``, whose ``SMBConnectFailure`` says why (refused, unreachable, the connect
  timeout, a resolver that could not answer). The one-shot calls throw it as it is: they do not retry it or wrap it in
  `SMBError.connectionLost`, which stays for a connection lost after it was established. An unknown host is
  ``SMBTransportError/invalidAddress``.
- ``SMBCodecError`` for invalid input, malformed wire messages, and consistency checks.

Recursive operations with `continueOnError: true` report `SMBError.recursiveOperationIncomplete`.
A cancellation is thrown at once instead of being recorded. `perFileTimeout` running out is recorded as
``SMBTransportError/timedOut``. Every recursive operation (`copyDirectory`, `deleteRecursively`, `downloadDirectory`
and `uploadDirectory`, the one-shot ones included) runs its items on one session, so a lost connection, a request
timeout or a share the server dropped is thrown at once as well.
Each ``SMBRecursiveFailure`` retains its path and diagnostic message; its `error` is the
originating `SMBError`, or `nil` for non-SMB errors and values constructed with the
message-only initializer. Its `underlying` is the error the item failed with, of any type
(`SMBTransportError.timedOut` for an item that ran out of `perFileTimeout`, for example), and `nil`
for the message-only initializer. Equality includes the typed `error` but not `underlying`, so a typed
failure and a message-only failure need not compare equal even when their path and message match,
while two failures that differ only in `underlying` do.
Aggregated failures do not imply that no work completed; callers must also account for
successful actions before deciding how to present a failure or whether to retry.

Swift task cancellation is reported as `CancellationError`. An operation deadline
reports `SMBTransportError.timedOut`, but it is cooperative: the call waits for the
operation task to finish and may return later than the configured duration.

An atomic `downloadDirectory` checks for cancellation after traversing the tree and delivering the
last action, just before installing the staged directory. Cancellation observed there leaves an
existing destination untouched (or a missing destination absent). Cleanup attempts to remove the staging
directory on the error path and reports a failure to do so as described below. Cancellation does not roll
back an installation that has already begun, so cancellation requested after that check can still end the call with
an error while the destination has been replaced: an error alone does not mean the destination is unchanged.

`SMBError.securityPolicyNotMet(_:)` means the connection did not meet the
``SMBSecurityPolicy`` passed to `connect` and was closed before any share was used.

`SMBError.treeUnavailable(treeId:operation:)` means that one scoped Tree is closing or
retired and refused the request locally. It does not indicate a session failure and is
not an automatic reconnect or retry signal. `SMBError.cleanupFailed(resource:underlying:)`
is thrown only after a body returned, in two places: `withTree` throws it with `.tree` when
its temporary Tree was not disconnected (the TREE_DISCONNECT failed, was not sent, or was
still running), and `withFileLock` throws it with `.file` when the UNLOCK failed. If the
body throws, its error is preserved and the cleanup failure is only a warning. A failed
CLOSE of a file handle never throws this error: the operations that must know the CLOSE
went through (`makeDirectory`, `delete`, and the reparse-point deletes of a recursive
delete) throw the CLOSE's own error, and every other CLOSE is best effort and may report
the warning `cleanup_close_failed`. An enclosing
operation deadline or caller cancellation takes precedence over a saved body error.

File and scoped Tree cleanup use a five-second soft deadline and a finite hard deadline
of at most sixty seconds, shortened by `requestTimeout` when configured. Uncommitted
cleanup is retired without a MessageId at the soft deadline. A fully sent request reports
the soft timeout while its response drains until the fixed hard deadline. Missing a
response before the hard deadline does not by itself close the shared transport. A
request that is still being sent at the soft deadline makes the session terminal, and so
does a drain that has not finished at the hard deadline. Explicit session close still
closes the transport.

When `close()` is called inside a callback holding an active operation lease, it starts
cleanup and returns without waiting for completion. Calls from outside an active lease
join the shared cleanup and wait for its result to finish.

"Inside" means the task that calls `close()` runs in that callback's task context: the
callback itself, its structured child tasks, and `Task {}` created from it. Other tasks
are outside, for example a `Task.detached`, or a task created from a Dispatch block or an
earlier-created task fed through a stream. If the callback awaits such a task that calls
`close()` on the tree the callback works on, or on its session, the close waits for the
lease the callback holds, the callback waits for the close, and both stay stuck for five
seconds:

- A tree's cleanup then fails at its soft deadline without sending TREE_DISCONNECT.
- The session's close stops waiting, warns `close_barrier_timeout`, and drops the
  connection without TREE_DISCONNECT or LOGOFF.

Call `close()` directly in the callback, or do not wait for the detached task.

```swift
do {
    try await SMBee.upload(
        host: "files.example.com",
        credential: credential,
        share: "public",
        path: "incoming/report.txt",
        data: bytes,
        operationTimeout: .seconds(30)
    )
} catch SMBTransportError.connectFailed(let failure) {
    // The server was never reached (failure.reason), so nothing was written.
} catch SMBTransportError.timedOut {
    // Inspect remote state before retrying: an existing destination keeps the completed writes, while a
    // destination this upload created, or its atomicReplace temporary file, is deleted again when the best-effort
    // cleanup gets through (see SMBee, "Existing destinations").
} catch is CancellationError {
    // The surrounding Swift task was cancelled, or the server answered STATUS_CANCELLED.
    // Check Task.isCancelled to tell them apart.
} catch let error as SMBError {
    // Handle mapped server status.
} catch let error as SMBCodecError {
    // Handle validation or protocol consistency failure.
}
```

## Warnings

Some failures do not reach the caller as an error: the operation already has its own result, and the failure
happened while cleaning up behind it, or the session dropped its own connection. A CLOSE, the UNLOCK after a
`withFileLock` body that threw, or the TREE_DISCONNECT and LOGOFF that end a session, that the server refuses or that times out, an LSA policy handle that does not close, an upload's cleanup of
its remote temporary file or of the destination it created, a keepalive ECHO that fails, a session closed because 64 of its cleanups had failed (`cleanup_ledger_limit`), a graceful close that runs
out of time, or a session that closes its connection on a fault it found itself (`session_closed_on_fault`). A
one-shot call that loses its connection reports the loss with its error (`one_shot_connection_lost`, with `retry=true`
when the call starts again on a new connection), since the `SMBError.connectionLost` it may end with does not carry
the cause; it stays quiet when the session already reported the fault that ended the connection. These go to an
``SMBWarningHandler`` as ``SMBWarning`` values.

Pass the handler to `connect` (or `connectFollowingDFS`), or wrap one-shot calls in
``SMBClient/withWarningHandler(_:isolation:operation:)``:

```swift
try await SMBee.withWarningHandler({ warning in
    logger.warning("\(warning.message)")
}) {
    try await SMBee.rename(host: host, credential: credential, share: share, fromPath: "a", toPath: "b")
}
```

A session takes its handler when it is built and keeps it, reconnects included: a non-nil argument wins over an
enclosing `withWarningHandler` (passing `nil` does not opt out of it), and without either the session reports nothing. The handler is called synchronously, from
whatever thread notices the failure, possibly from several at once, from a task's cancellation handler, or from the
`deinit` of a session you let go (it closes its socket), so keep it short and thread-safe, and do not wait in it for an
SMBee call or a task, or take a lock you hold where you let a session go.

A cleanup request does not warn when the connection was already gone before it was sent, or when a cancellation or
the connection closing stopped it: the operation's own error already tells the caller. A cleanup request sent while
the connection was up that then fails with the connection's first fault (a receive timeout, a signature that does not
verify) still warns, so one lost connection can show up both as an error and as a warning. An upload's cleanup
reports each step that did not go as planned, whatever the error, because what it leaves stays on the server. A
keepalive ECHO reaches no caller's operation, so it warns on any failure but a cancellation, unless the connection was
already gone before the ECHO or the session reported the fault that ended it (below).

When the session closes its connection on a fault it found itself (a request that timed out, a send that failed, a
drain or cleanup deadline that passed, a receive that failed while a CLOSE was pending) and the operations waiting on
it get ``SMBTransportError/connectionClosed`` instead of the cause (only the request whose deadline it was gets
``SMBTransportError/timedOut``, unless it had already been cancelled), the cause is reported once as
`session_closed_on_fault`, with the error. Nothing is
reported when the waiters get the fault as their own error (an ordinary receive failure), or when the error is
``SMBTransportError/connectionClosed``, ``SMBTransportError/socketFailure(_:)`` or a cancellation. A keepalive ECHO
that failed on that fault does not warn again. A cleanup request that timed out itself also warns, with its own reason
and detail; one that was only waiting gets ``SMBTransportError/connectionClosed`` and stays quiet.

The tree that ``SMBClientSession/withTree(share:operation:)`` opens is disconnected on every exit. When the body
succeeds and the TREE_DISCONNECT fails, `withTree` throws ``SMBError/cleanupFailed(resource:underlying:)``. When
`withTree` throws something else instead (the body's error, a timeout, a cancellation), a failed TREE_DISCONNECT is
reported as `tree_cleanup_failed`, under the same rules as the other cleanup requests, and also not when the connection
is gone by the time `withTree` throws. ``SMBClientTreeSession/close()`` reports nothing itself: `withTree` reports the
same cleanup. When the session's `close()` starts after the tree is connected and before the body does, the body does
not run and `withTree` throws ``SMBError/connectionLost(operation:)`` (operation `SESSION`) without waiting: the
session's close disconnects the tree.

``SMBClientSession/withFileLock(path:offset:length:shared:failImmediately:_:)`` throws
``SMBError/cleanupFailed(resource:underlying:)`` for the file when its body returned and the UNLOCK failed: the server
drops the lock with its open when the session closes or the connection is lost, and the body is not told, so it may have
run without the lock. When the body throws, its error is kept and a failed UNLOCK is reported as `unlock_failed`.

A download that could not remove what it created beside the destination (its temporary file, the staging directory of
an atomic `downloadDirectory`, the backup of a replaced destination on Linux) reports `local_cleanup_failed` unless the
item is gone (also when SMBee cannot look it up). A removal at the moment of a cancellation that fails is tried again on
the download's error path, after its file is closed, and only that try warns: a process that exits before then (as
`smbcli` does 5 seconds after Ctrl-C) leaves the file without a warning. On Linux, a replacement moves the destination aside before moving the download in; when that move
fails and moving the previous contents back fails too, the download throws the first error and reports
`local_restore_failed`. The destination may then be missing or partly written, and the previous contents are in the
`.<name>.smbee-backup-<UUID>` file beside it (`.smbee-backup-<UUID>` when the name with that suffix would pass 255 bytes; temporary files and staging directories drop the name the same way). A Linux replacement that cannot give the download the replaced item's
permissions (``SMBee``, "Existing destinations") reports `local_permissions_failed` and keeps the download. These warnings name the item by the part SMBee generated
(`smbee-<UUID>.tmp`, `smbee-<UUID>.part`, `smbee-backup-<UUID>`) and the error by domain and code, never by path.
Those of the one-shot `download` come after its session is closed, so they name no session; the one-shot `downloadDirectory` cleans up before it closes its session, so its warnings name that session.

The socket transport that SMBee builds (``POSIXSocketTransport``) reports to its session: `socket_option_failed` when
setting `TCP_NODELAY` fails (the connection goes on without it; each connect candidate tries it; not for `EINVAL`, on
any platform: Darwin returns it for a socket that is shut down or that the peer reset),
`socket_close_failed` once per transport when `shutdown` or `close` finds the socket closed by someone else (`EBADF`,
or `ENOTSOCK` from `shutdown`; the errors a peer that went away causes are not reported), and
`transport_invariant_broken` once per transport when its descriptor bookkeeping finds a descriptor it does not know. A
transport that wraps it, a transport of another type, and one that no session took (as ``SMBProbe`` builds) report
nothing.

Following a DFS path reports `dfs_fallback_unexpected_status` when a referral request fails with an unsupported status
other than `STATUS_NOT_FOUND` or `STATUS_FS_DRIVER_REQUIRED`: the path is still treated as not in a DFS namespace, and the
warning names the status so that the set of statuses that mean "not DFS" can be checked against more servers. A status
that says the session is gone, the account is refused or the share name is unknown, and `STATUS_BUFFER_OVERFLOW` (more
referrals than the 64 KiB asked for), is not read as "not DFS": the operation throws the referral's error.

A copy reports `server_side_copy_refused` when a server that has a server-side copy refuses it or answers it in a way that
does not let the copy go on. SMBee then copies the file again from the start with READ and WRITE, and the copy returns the
result of that. A server that answers `STATUS_NOT_SUPPORTED` or `STATUS_INVALID_DEVICE_REQUEST` has no server-side copy, and
SMBee does the same without the warning. The warning comes once per session, also when a recursive copy meets the refusal
for every file. A full disk or quota, a lost session or a lost share is not retried: the copy throws it.

A prefix read (``SMBClientSession/readPrefix(path:maxLength:)``, ``SMBClientSession/withPrefixReadStream(path:maxLength:onChunk:)``)
reports `compounded_read_refused` when the server answers `STATUS_INVALID_PARAMETER` or `STATUS_NOT_SUPPORTED` to the CREATE or the READ
that came in one frame, and then takes the same request by itself. The read returns its result all the same. The warning comes once per
session, which sends the two separately from then on: each prefix read takes one more round trip. A session on which one prefix read has
gone through in one frame reports nothing and goes on sending the two together.

A listing reports `entry_name_undecodable` when the server returns names that cannot be decoded as UTF-16: an unpaired
surrogate (NTFS allows them) or an odd length. Such a name has no `String` that round-trips (an unpaired surrogate would
read as U+FFFD, an odd length would lose its last byte), so a delete or rename by it could reach another entry. Those
entries are left out of the listing; a recursive delete, copy or download also records them as a failure of their
directory (`SMBError.recursiveOperationIncomplete` under `continueOnError`; without it, the `SMBCodecError` itself,
which does not name the directory), its dry run included. A dry run cannot tell that the directory and its parents
will then fail to delete, as for any other failed child. `smbcli mget` stops before it transfers anything and names the
directory. A change notification that holds one is delivered as an overflow, so a watcher rescans. The warning gives
the count, not the names.

A watch with `autoReconnect` reports `watch_reconnect_failed` for each failed reconnect (`stage=reconnect`), each retryable
loss before the new subscription is accepted (`stage=resubscribe`), and each loss within 10s of the server accepting it
(`stage=short_subscription`), with the attempt count and whether it is tried again; the last one is followed by the
error the watch throws.

`smbcli` prints each warning to stderr as a `Warning:` line.
