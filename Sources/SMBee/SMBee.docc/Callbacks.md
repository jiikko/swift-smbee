# Callback execution

SMBee invokes READ `onChunk`, WRITE `nextChunk` suppliers, directory `onEntry`, change
notification and watch `onChange`, and direct per-chunk progress callbacks on the session's
serial executor (S). Recursive download and upload are an exception: their `onAction` callbacks
run in order on a serial executor owned by that transfer, separate from the wire session.
A one-shot recursive download or upload opens a single wire connection for the tree; the
callback executor does not create a connection per file.

Each operation awaits these callbacks before advancing. An error thrown by `onEntry`, `onChange`,
or `onChunk` is not treated as a connection failure, even if its type is
`SMBTransportError.timedOut`. A persistent watch returns an ordinary notification's callback error
as thrown while the session is open. If `close()` has already ended the watch when that error
is handled, the watch returns normally. A throw from the separate `.overflow` callback after
reconnect still propagates.

Keep these callbacks short. Move CPU-heavy work, blocking I/O, and long waits to a Task or
actor that your application owns. A synchronous callback occupies its executor until it
returns. On S, this can hold up session jobs such as cancellation and close; for recursive
download and upload, it holds up that transfer's progression. An async callback that
suspends lets other work use its executor, but the operation still awaits the callback's
return. Work before the first suspension has the same blocking effect as synchronous work.

SMBee does not promise a particular thread. Callback code can hop to an actor required by
its own isolation.

`SMBTransferProgressEmitter` callbacks remain on their dedicated coalescing queue. They are
delivered independently from S, and transfer completion continues to await the final progress
delivery. A transfer that fails also waits for the progress already queued before it throws, so
no progress callback runs after the error. A progress callback that blocks therefore holds back the
error and cancellation of its transfer as well. SMBee also keeps local file reads and writes on independent I/O queues.
