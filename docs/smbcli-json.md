# smbcli JSON output

`smbcli` keeps stdout machine-readable when `--json` is supported. Diagnostics
and progress remain on stderr unless a command documents otherwise. With
`--json`, errors are emitted to stderr as a structured JSON object before the
process exits with the same non-zero exit code. A diagnostic line (a warning,
the JSON error object) always starts on a line of its own, even when it is
written while a `--progress` line is open.

While `lock --wait` / `--hold-seconds` waits, `watch` runs, or `--password-stdin` reads a password typed at a
terminal, `smbcli` says so on stderr (`Waiting for the lock on share/a.txt (offset 0, length 10)...`). These lines
appear only when stderr is a terminal, and `lock` and `watch` leave them out with `--json`: a script that reads stderr
through a pipe gets the same lines as before.

Names come from the server, so `smbcli` never writes a terminal control raw. In
the text output and on stderr, C0 (line breaks included), DEL, C1, U+2028 /
U+2029 and the bidi controls are written as `\uXXXX`; `\` itself is not
escaped, so the text `\u001b` and an ESC print alike. Read the names from
`--json` when a program needs them: JSON strings escape the same characters in
a form any JSON parser turns back into the original name. `cat` writes the
file's bytes as they are.
The library's own diagnostics (`--debug`, `--trace-wire`, `SMBEE_DEBUG`,
`SMBEE_PERF`) are written as they are.

An error can quote an argument that is in the wrong place. A password that smbcli
recognizes there, in an SMB URL or as a value given to `--password-stdin`, is
written as `***` on stderr, in the text and in the JSON error object
(`Unexpected argument 'smb://***@nas/share'`). It does not recognize every way a
URL can be mistyped, so keep the password out of the arguments where the output
is stored: give it in `SMB_PASSWORD` or on stdin. Nothing is hidden on stdout,
where `get -r` names the local files it wrote.

Commands with stable JSON output:

- `probe --json`
- `ls --json`
- `shares --json`
- `stat --json`
- `readlink --json`
- `df --json`
- `acl --json`
- `dfs --json`
- `watch --json`
- `sparse --query --json`
- `mget --json`
- `mput --json`

`stat --json` includes the server-reported `allocationSize` when available.

`watch --json` prints newline-delimited JSON. Each line is either a `changes`
event with file change entries or an `overflow` event with `rescanRequired`.
With `--reconnect`, the watch also emits `overflow` after reconnecting, before
it tries to subscribe again. Treat it as a reason to rescan, not a signal that
the new subscription is active. Changes can still be missed in that gap.

Mutating commands with stable success JSON output:

- `mkdir`
- `put`
- `get`
- `cp`
- `mv`
- `rm`
- `setacl`
- `lock`

`sparse --query --json` emits an array of `{offset,length}` ranges. `lock` emits
the standard success object after the lock is acquired and released.

Recursive runs (`get -r` / `put -r` / `cp -r` / `rm -r`) with `--json` print
each action as newline-delimited JSON on stdout, followed by the success
object (suppressed for `--dry-run`, where the NDJSON lines are the plan).
`path` is where the action happened: the local file for `get -r` (an absolute
path), the remote path from the share root for `put -r`, `cp -r` and `rm -r`.
`relativePath` names the same entry relative to the operation's root, with `\`
separators (`""` for the root itself). For `get -r smb://server/share/remote /tmp/out`:

```json
{"action":"download","path":"/tmp/out/dir/file.txt","relativePath":"dir\\file.txt"}
```

The line itself writes `/` as `\/` (`"\/tmp\/out\/dir\/file.txt"`); a JSON parser reads both as the same string.

Batch runs (`mget` / `mput`) with `--json` also print newline-delimited JSON:
one `{action,source,destination}` object for each downloaded, uploaded, planned,
or skipped item, followed by one summary object. The summary has
`command`, `action` (`planned`, `downloaded`, or `uploaded`), `count`,
`skipped`, `dryRun`, and `ok`. For example:

```json
{"action":"upload","source":"/tmp/in/a.txt","destination":"dir\\a.txt"}
{"command":"mput","action":"uploaded","count":1,"skipped":0,"dryRun":false,"ok":true}
```

A batch whose pattern matches no file prints the warning on stderr and only the summary (`count` 0), and exits 0.

`mget` and `mput` deliberately have no interactive confirmation prompt: this
keeps stdin usable in scripts. Use `--dry-run` to review the exact transfer
plan before running a mutating batch command; it emits the same action records
with a `planned` summary and makes no file changes.

Success output shape:

```json
{"command":"put","ok":true,"path":"dir\\file.txt"}
```

A single-file `get` / `put` / `cp` that `--skip-existing` left untransferred, because the destination file exists, exits 0 with one more key, `"action":"skip"`; a transfer has no `action`:

```json
{"action":"skip","command":"put","ok":true,"path":"dir\\file.txt"}
```

Error output shape:

```json
{"category":"smb","error":"The file or directory does not exist (CREATE: 0xC0000034 STATUS_OBJECT_NAME_NOT_FOUND)","exitCode":4,"ok":false}
```

A recursive transfer, copy or delete that failed on some items (`--continue-on-error`, or `--verify` finding
mismatches) also has `failures`, one object per item in the order they failed. `message` is the item's text in `error`
without its `path: ` prefix (it can hold several lines):

```json
{"category":"smb","error":"recursive operation incomplete\na: m","exitCode":1,"failures":[{"message":"m","path":"a"}],"ok":false}
```

`category` is `smb`, `usage`, `interrupted`, or `other`. `smb` covers every `SMBError` and
`SMBTransportError` (a connection that closed or timed out is `smb` with `exitCode` 5, whichever
command met it); `other` is any other error (see [smbcli-exit-codes.md](smbcli-exit-codes.md)). `exitCode` matches the process exit
status. For `interrupted` (Ctrl-C) the process ends by SIGINT, which a shell reports as
`$?` = 130, the same number as `exitCode`; the object is written on every way out (the
command stopping, the 5-second cleanup limit, a second Ctrl-C), unless stdout or stderr is a pipe nobody reads: then
`smbcli` waits at most 1 second for the write and ends by SIGINT without it.

## Compatibility and update policy

JSON and NDJSON described in this document are a source-level CLI contract for the
0.x series. There is no numeric `schemaVersion` field: record kinds already have stable
discriminators (`event`, `action`, or `command`), and adding a version field to every
existing object would itself change consumers' exact-shape expectations.

Within 0.x:

- existing keys, value types, and NDJSON record order are not removed or renamed;
- new optional keys or new discriminator values may be added;
- consumers should ignore unknown keys and handle unknown discriminator values;
- a required-key or type change needs a documented migration and a row in the "Breaking changes" table of
  [api-stability.md](api-stability.md);
- human-readable text in `error` is diagnostic and must not be parsed as a stable enum.

Every JSON output change updates these items in the same commit:

1. the encoder or CLI emission site;
2. an exact-shape unit regression in `SMBCLIOutputTests`, `SMBCLIHelperTests`, or
   `SMBCLIBatchTests`;
3. this document, including NDJSON ordering when applicable;
4. the relevant Samba CLI smoke assertion for externally visible command output.

This checklist is the schema-change gate until a separately versioned schema is needed.
