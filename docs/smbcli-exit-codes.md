# smbcli exit codes

| Code | Meaning | SMBError mapping |
| ---: | --- | --- |
| 0 | Success | Command completed successfully |
| 1 | Other failure | `sharingViolation`, `nameCollision`, `directoryNotEmpty`, `fileIsADirectory`, `notADirectory`, `diskFull`, `objectNameInvalid`, `endOfFile`, `unsupported`, `protocolError`, `invalidRecursion`, and uncategorized non-usage errors |
| 2 | Usage or arguments | ArgumentParser validation and parse failures, including `ValidationError` |
| 3 | Authentication or authorization | `logonFailure`, `accessDenied` |
| 4 | Not found | `notFound` |
| 5 | Connection or transport | `connectionLost`, `transport`, `networkNameDeleted` |
| 130 | Interrupted (Ctrl-C) | Any end after the first Ctrl-C, whatever the cancelled operation threw or returned. `watch`, which Ctrl-C is the way to stop, exits 0 |

ⓥ `networkNameDeleted` is classified as connection/transport because SMB servers commonly return it when a tree connection or network share disappears mid-operation.

ⓘ Ctrl-C cancels the running command so its cleanup runs: a download removes its temporary file at once, and the connection is closed. `smbcli` ends when the command stops, after at most 5 seconds, or at once on a second Ctrl-C. It ends by SIGINT itself, so a shell reads `$?` as 130 and stops a loop such as `for f in *; do smbcli get …; done`; a parent that calls `waitpid` sees a SIGINT termination, not exit status 130. A process started with SIGINT ignored (a background job of a non-interactive script) keeps ignoring Ctrl-C.
