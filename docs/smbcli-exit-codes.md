# smbcli exit codes

| Code | Meaning | Error mapping |
| ---: | --- | --- |
| 0 | Success | Command completed successfully |
| 1 | Other failure | `SMBError` `sharingViolation`, `nameCollision`, `directoryNotEmpty`, `fileIsADirectory`, `notADirectory`, `diskFull`, `objectNameInvalid`, `endOfFile`, `lockConflict`, `unsupported`, `protocolError`, `invalidRecursion`, `recursiveOperationIncomplete`, `securityPolicyNotMet`, a `--verify` mismatch (the message names the path; with `--recursive --continue-on-error` every file is checked and the mismatches end as `recursiveOperationIncomplete`), and any other error that is not a usage error: one from outside SMBee, an `SMBCodecError` (a reply SMBee could not parse), or a `CancellationError` without Ctrl-C (most calls report a server's STATUS_CANCELLED this way) |
| 2 | Usage or arguments | ArgumentParser validation and parse failures, including `ValidationError` and a malformed SMB URL (`invalid SMB URL: …`, checked while the command line is parsed, so the command's usage follows) |
| 3 | Authentication or authorization | `logonFailure`, `accessDenied` |
| 4 | Not found | `notFound` |
| 5 | Connection or transport | `SMBError` `connectionLost`, `transport`, `networkNameDeleted`, `cancelled`, `treeUnavailable`, `cleanupFailed`, and every `SMBTransportError`: the connection closed or reset, a time limit ran out (`timedOut`, including `--operation-timeout`), the connection was never established (`connectFailed`: refused, unreachable, the connect timeout, or a resolver that could not answer), or the host name did not resolve (`invalidAddress`). The same loss gives 5 whether the command's library call reported it as `connectionLost` or let the `SMBTransportError` through (`shares`, `mget`, `mput`, `lock`, `sparse`, `watch --reconnect`) |
| 130 | Interrupted (Ctrl-C) | Any end after the first Ctrl-C, whatever the cancelled operation threw or returned. `watch`, which Ctrl-C is the way to stop, exits 0 |

ⓘ `get -r` and `put -r` with `--continue-on-error` use a connection per file, collect a connection loss on one file with the other failures, and end with `recursiveOperationIncomplete`, so they exit 1, not 5. `cp -r` and `rm -r` run in one session: a loss there stops the run with 5.

ⓥ `networkNameDeleted` is classified as connection/transport because SMB servers commonly return it when a tree connection or network share disappears mid-operation.

ⓘ Ctrl-C cancels the running command so its cleanup runs: a download removes its temporary file at once (an `--atomic-replace` upload or copy removes its `.smbee-<UUID>.tmp`, best effort), and the connection is closed. `smbcli` ends when the command stops, after at most 5 seconds, or at once on a second Ctrl-C. It ends by SIGINT itself, so a shell reads `$?` as 130 and stops a loop such as `for f in *; do smbcli get …; done`; a parent that calls `waitpid` sees a SIGINT termination, not exit status 130. A process started with SIGINT ignored (a background job of a non-interactive script) keeps ignoring Ctrl-C.
