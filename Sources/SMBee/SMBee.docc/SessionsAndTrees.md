# Sessions and Trees

Reuse authentication while keeping each share scoped and independently closed.

An ``SMBClientSession`` owns the authenticated SMB session and its primary tree.
Its ``SMBClientSession/withTree(share:operation:)`` method temporarily connects
another share on the same authentication session. The child tree lists, stats,
reads links, lists shares, resolves SIDs and asks for DFS referrals; to read or write files on
another share, connect a session to it. The child tree is disconnected
when the closure returns or throws, and closing the parent disconnects any tracked
child trees before logging off.

```swift
let session = try await SMBee.connect(
    host: "files.example.com",
    credential: credential,
    share: "public"
)

let publicEntries = try await session.list()
let privateEntries = try await session.withTree(share: "private") { tree in
    try await tree.list(path: "incoming")
}
let shares = try await session.listShares() // Uses a scoped IPC$ tree.

await session.close()
```

Call ``SMBClientSession/close()`` when you are done: it logs off and closes the connection. A session released
without `close()` does not log off: its keepalive ends at its next tick, and the connection closes once nothing else
(a child tree, an operation in flight) holds it. The keepalive started with
``SMBClientSession/startKeepAlive(interval:)`` follows a reconnect by an auto-reconnecting watch
on the same session. An ECHO failure other than `CancellationError` closes the underlying
connection, not the session handle. A cancelled ECHO ends keepalive without closing the connection.
Keepalive and ordinary session operations do not reconnect it themselves.
The periodic task does not inherit task-local values from the call that starts it, including that operation's
deadline. Warnings still use the handler the session was built with.

## Require encryption and read what was negotiated

Pass an ``SMBSecurityPolicy`` to `connect` to refuse connections that would send requests in
plaintext, or that negotiate a dialect below a minimum. A server without encryption, a guest or
null session, and anonymous credentials all fail with `SMBError.securityPolicyNotMet`.
Reconnects of the returned session are held to the same policy.

A connect with credentials also fails, with any policy, when the server maps them to a guest or
null session: such a session has no key, so nothing after authentication would be signed or
encrypted. The error is `SMBError.protocolError`, or `SMBError.securityPolicyNotMet` when the
policy requires encryption. For guest access pass `SMBCredential.anonymous`. Whether an anonymous
session can open a share depends on the server: Samba lets it open shares marked `guest ok`.

```swift
let session = try await SMBee.connect(
    host: "files.example.com",
    credential: credential,
    share: "public",
    securityPolicy: SMBSecurityPolicy(requireEncryption: true, minimumDialect: .smb311)
)
let security = try await session.negotiatedSecurity()
print(security.dialect, security.encryption as Any)
```

``SMBClientSession/negotiatedSecurity()`` describes the current connection, so read it again
after a reconnect. The one-shot static operations (`list`, `download`, `upload` and the like)
do not take a policy; use a session when the connection has to be encrypted.

These one-shot operations do not take a `requestTimeout` either (`dfsReferral` takes both).
Each request they send waits at most ``SMBClient/defaultRequestTimeout`` (60 seconds) for its
response, counted from the moment the request has been sent in full. Of the exclusions on a
session, the only one that applies to them is the CHANGE_NOTIFY of `withChangeNotifications`,
which waits without a limit. The RPC responses that `listShares` and `lookupSIDs` read from a
named pipe are bounded like any other request, so a server that needs longer than that to
list its shares or resolve the names fails the call. A STATUS_PENDING interim response does
not extend the limit.
The bound applies to each request, not to the whole operation. Against a server that stops
answering, an operation that retries once after a lost connection fails after about twice
that, plus the time to connect. A connect that fails is not retried
(``SMBTransportError/connectFailed(_:)``). A request whose single response takes longer, such as the
FLUSH that `upload` and `copy` send after the data when the server writes it to slow disks,
or the request with which `copy` has the server copy up to 4 MiB by itself,
fails with the operation even though the data may have been written; the failure then
deletes a destination the transfer created, and an `atomicReplace` transfer leaves the
destination as it was (``SMBee``, "Existing destinations"). A send that cannot
finish, because the server stops reading during a large write, is not bounded by
`requestTimeout`; pass `timeout` (the socket timeout of each send and receive) to bound it.

Actors serialize session and tree state. Closures and progress callbacks are
`@Sendable`; do not assume they run on the caller's executor. Callback placement,
blocking behavior, and the progress-queue exception are described in
``Callbacks``.

## Watch directories with CHANGE_NOTIFY

`withChangeNotifications` uses a long-poll request: the server may leave it pending
until a change occurs. A finite receive timeout on the default POSIX transport still
applies while SMBee waits for that response. If the connection receives no data before
the timeout (including no `STATUS_PENDING` interim response), the receive fails and
the session is closed. Other operations sharing that session fail with it. The
per-request `requestTimeout` does not bound CHANGE_NOTIFY; long-poll requests are
excluded from that timer.

The public `timeout:` argument configures the transport only when SMBee creates the
default transport. That default is `POSIXSocketTransport` on both macOS and Linux, and
its receive timeout uses the socket's `SO_RCVTIMEO`. If you pass `makeTransport`, that
factory takes precedence and `timeout:` is not passed to it. `NWConnectionTransport`
does not have a receive timeout, while a custom factory can create a POSIX transport
with a finite timeout even when the API's `timeout:` is `nil`.

Keep a watch on a dedicated session with `timeout: nil`, separate from the session used
for ordinary work. Ordinary requests on their own session remain bounded by the default
`requestTimeout` of 60 seconds unless you set it to `nil`.

```swift
let watchSession = try await SMBee.connect(
    host: "files.example.com",
    credential: credential,
    share: "public",
    timeout: nil
)
let workSession = try await SMBee.connect(
    host: "files.example.com",
    credential: credential,
    share: "public"
)

let watchTask = Task {
    try await watchSession.withChangeNotifications(path: "reports") { event in
        if event.requiresRescan {
            // Reconcile the directory contents.
        }
    }
}
let entries = try await workSession.list(path: "reports")
watchTask.cancel()
```

File and scoped Tree cleanup has a soft deadline and a finite hard deadline. The default
soft budget is five seconds; the hard grace is at most sixty seconds and is shortened by
`requestTimeout` when configured. If a cleanup request is still waiting for credit or a
send slot at the soft deadline, SMBee retires it without allocating a MessageId. If the
request was fully sent, the caller receives a timeout while SMBee drains its response
until the fixed hard deadline. A missing response before that hard deadline does not by
itself close the shared transport. A request that is still being sent at the soft
deadline does close the session, and so does reaching the hard deadline with an unfinished
wire drain. Explicit session close still performs terminal teardown.

`withTree` reports a scoped cleanup failure when its body succeeded. When both the body
and cleanup fail, it preserves the body error. A ``SMBError/treeUnavailable(treeId:operation:)``
means that the selected Tree is closing or retired; it does not invalidate other Trees on
the shared session and does not trigger automatic reconnect. If `close()` is called from
inside a callback that holds an active operation lease, it starts cleanup and returns
without waiting for that cleanup; calls outside such callbacks wait for the shared cleanup
to finish. A detached task counts as outside even when the callback awaits it, so do not
wait in the callback for a detached `close()` of the tree or the session
(see <doc:ErrorsAndCancellation>).

## Resolving canonical names on case-insensitive shares

Windows, macOS, and Samba shares are case-insensitive but case-preserving: opening
`report.txt` succeeds even when the stored entry is `Report.txt`. Neither
``SMBFileStat`` nor the SMB2 CREATE response carries the stored spelling, so a client
that echoes the requested path back to its callers ends up disagreeing with its own
directory listings.

``SMBClientSession/directoryEntry(matching:)`` recovers the stored spelling by listing the
parent directory and comparing the leaf with each name on the client. A QUERY_DIRECTORY search
pattern would avoid the full listing, but servers do not agree on what a pattern returns: a
macOS share answered `report.txt` with the requested spelling instead of the stored one. Each
call therefore costs a full listing of the parent; avoid calling it per file in a large
directory.

```swift
// The share stores "Report.txt"; the caller only knows "report.txt".
let entry = try await session.directoryEntry(matching: "docs/report.txt")
entry?.name // "Report.txt"

// A pattern that matches nothing returns nil rather than throwing.
let missing = try await session.directoryEntry(matching: "docs/absent.txt")
missing // nil
```

Wildcard metacharacters in the leaf (`*`, `?`) are compared as ordinary characters: only
an entry whose name matches the leaf exactly, by canonical equivalence, or
case-insensitively is returned. Paths containing `.` or `..` components are rejected.
