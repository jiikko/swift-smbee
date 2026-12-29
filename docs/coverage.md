# SMBee Coverage Matrix

This document is the compact source for what SMBee implements, how it is tested,
and what remains unsupported or underverified. It complements `todo2.md`, which is
the compact current-state backlog.

Status labels:

- `covered`: implemented with unit and/or E2E evidence.
- `underverified`: implemented, but missing one or more real-server smoke paths.
- `partial`: usable subset exists, with explicit limitations.
- `unsupported`: intentionally not implemented yet.

## Protocol Surface

| Feature | Spec | Implementation | Unit | Samba E2E | macOS SMBX | Windows/NAS | Status | Limitations |
|---|---|---|---|---|---|---|---|---|
| Direct TCP framing | MS-SMB2 2.1 | `DirectTCPFraming.swift`, `SMBTransport.swift` | yes | yes | smoke | no | covered | Port 445 only. NetBIOS port 139 is out of scope. |
| NEGOTIATE probe | MS-SMB2 3.2.4.2 | `SMBNegotiate.swift`, `SMBProbe.swift` | yes | yes | smoke | no | covered | Probe advertises SMB 2.0.2/2.1/3.x, but authenticated connect is SMB 3.x only. |
| Authenticated dialect policy | MS-SMB2 3.2.4.2 | `SMBNegotiateCodec.authenticatedDialects` | yes | yes | smoke | no | covered | SMB 3.x only. SMB 2.0.2/2.1 are probe-only and authenticated connect returns a diagnostic `protocolError`. |
| SMB 3.0.2 signing/encryption | MS-SMB2, RFC4493, SP800-38C | `SMBSessionCrypto.swift`, `SMBResponseValidator.swift`, `AESCMAC.swift`, `AESCCM.swift` | yes | yes | smoke | no | covered | Uses AES-CMAC signing and AES-128-CCM encryption. |
| SMB 3.1.1 signing/encryption | MS-SMB2 3.1.4.1, 3.1.4.2 | `SMBSessionCrypto.swift`, `SMBResponseValidator.swift`, `SMB3TransformHeader.swift`, `SMBCrypto.swift` | yes | yes | no | no | underverified | Samba is covered; Windows/NAS SMB 3.1.1 smoke is still missing. |
| NTLMv2 + SPNEGO | MS-NLMP, MS-SPNG | `NTLM.swift`, `SMBSessionHandshake.swift` | yes | yes | smoke | no | covered | Kerberos/GSS is unsupported. |
| Anonymous/guest NTLM | MS-NLMP | `NTLM.swift`, `SMBSessionHandshake.swift`, `smbcli` | yes | yes | no | no | underverified | Samba guest path covered only. |
| SESSION_SETUP / TREE_CONNECT | MS-SMB2 3.2.4.3, 3.2.4.4 | `SMBSessionHandshake.swift`, `SMBClient.swift`, `SMBClientSession.withTree` | yes | yes | smoke | no | covered | Primary `SMBClientSession` remains one-tree oriented, with scoped additional tree access via `withTree`. Full server/tree session split is future work. |
| ECHO | MS-SMB2 3.2.4.25 | `SMB2ReadCodecs.swift`, `SMBClient.echo`, `SMBClientSession.startKeepAlive`, `smbcli ping` | yes | yes | no | no | underverified | Manual authenticated ECHO and session-close-during-keepalive have Samba coverage. Keepalive is opt-in. A non-cancellation ECHO failure closes the wire, not the session handle; a cancelled ECHO ends the loop without closing the wire. ECHOs resume after an auto-reconnecting watch on the same session reconnects. Ordinary operations do not reconnect or replay handles. |
| TREE_DISCONNECT / LOGOFF | MS-SMB2 3.2.4.23, 3.2.4.24 | `SMBSession+Commands.swift`, `SMBClient.swift` | yes | yes | no | no | covered | Best-effort on clean close. |

## File Operations

| Feature | Spec | Implementation | Unit | Samba E2E | macOS SMBX | Windows/NAS | Status | Limitations |
|---|---|---|---|---|---|---|---|---|
| CREATE / CLOSE / FLUSH | MS-SMB2 3.2.4.5, 3.2.4.17, 3.2.4.7 | `SMBSession+Commands.swift`, `SMB2ReadCodecs.swift` | yes | yes | smoke | no | covered | Durable handles, leases, and oplocks are unsupported by policy: CREATE always requests oplock level NONE, and unsolicited server break notifications are dropped by the response demux. |
| QUERY_DIRECTORY streaming | MS-SMB2 3.2.4.18 | `SMBSession+Commands.swift`, `SMBee.withDirectoryStream` | yes | yes | smoke | no | covered | Existing `list` collector remains for compatibility. |
| stat (CREATE response, QUERY_INFO for the reparse tag) | MS-SMB2 2.2.14, MS-FSCC | `SMB2ReadCodecs.swift`, `SMBSession+Commands.swift` | yes | yes | smoke | no | covered | Size, attributes and times come from the CREATE response (issue 202); only a reparse point sends a QUERY_INFO, for its tag. Target data is read separately through `readlink`. |
| READ full/range/streaming | MS-SMB2 3.2.4.6 | `SMBClient.swift`, `SMBTransferRequest.swift`, `SMBClientSession.swift`, `SMBee.withReadStream` | yes | yes | smoke | no | covered | CLI size verification exists for single-file and recursive get. PR/push covers 4GiB-boundary range reads including a 2MiB streaming read crossing UInt32.max. A full 4GiB+ read stream with EOF verification is not automated (it moves ~4.3 GB; since issue 075 it takes ~38 s on a local Linux client, restoring it in CI is undecided); `testReadStreamCountsFileLargerThan4GiB` remains behind `SMBEE_E2E_LARGE=1`. |
| CREATE and READ in one frame (compounded related requests) | MS-SMB2 3.2.4.1.4 | `SMB2Compound.swift`, `SMBWireRequest.swift`, `SMBCompoundedReadSupport.swift`, `SMBClient.swift`, `SMBClientSession.readPrefix` / `withPrefixReadStream` | yes | yes | no | no | covered | Only the prefix reads of up to 64 KiB send it. A server that refuses the frame gets CREATE and READ separately, with one `compounded_read_refused` warning for each connection. No other requests are compounded. |
| WRITE upload/streaming | MS-SMB2 3.2.4.8 | `SMBClient.swift`, `SMBTransferRequest.swift`, `SMBClientSession.swift`, `SMBUploadTarget.swift`, `SMBLocalFileUpload.swift` | yes | yes | smoke | no | covered | Single-file upload byte-level resume and CLI size verification are implemented. SHA-256 verification is available via `--verify hash` (full content read-back). Sparse file preservation is unsupported. |
| CreditCharge / CreditRequest | MS-SMB2 3.2.4.1 | `SMB2Credit`, `SMB2CreditWindow`, `SMB2Read`, `SMB2Write`, `SMBSession`, `SMBTransferLimits` | yes | yes | no | no | covered | READ/WRITE charge, response grant tracking, credit-capped chunk planning, credit-window blocking reserve/grant, and messageId-based multi-flight response demux are implemented. Push CI covers encrypted 2MiB+ READ/WRITE, multi-credit WRITE, and a 2MiB streaming read crossing the 4GiB boundary. Full 4GiB+ read-stream automation is not in CI (see the READ row). |
| byte-range lock | MS-SMB2 LOCK 2.2.26, 3.2.4.19 | `SMB2Lock`, `SMBClientSession.withFileLock`, `smbcli lock` | yes | yes | no | no | covered | Scoped lock/unlock on a dedicated open handle. Lock sequence tracking (resilient/durable reconnect) is unsupported. |
| sparse file | MS-FSCC FSCTL_SET_SPARSE / SET_ZERO_DATA / QUERY_ALLOCATED_RANGES | `SMB2SparseFile`, `SMBClientSession.setSparse/zeroRange/allocatedRanges`, `smbcli sparse`, `SMBFileStat.allocationSize` | yes | yes | no | no | covered | Filesystem-dependent; servers may return STATUS_INVALID_DEVICE_REQUEST. Transfer hole preservation is unsupported. |
| mkdir / rename / delete | MS-SMB2 CREATE, SET_INFO | `SMBSession+Commands.swift`, `SMBSession+Operations.swift` | yes | yes | smoke | no | covered | Mutation retry is intentionally conservative. |
| recursive get/put/cp/rm | MS-SMB2 composed operations | `SMBRecursiveOperation.swift`, `SMBSession+Operations.swift`, `SMBDirectoryTransfer.swift` | yes | yes | no | no | covered | `get -r` / `put -r` / `cp -r` support include/exclude globs and per-file timeout. Remote reparse entries are never followed: download/copy skip them (so does `smbcli mget`, with or without `-r`) and delete opens the reparse point itself. A symlink the server follows on its own (not reported as a reparse point) is deleted as its target, because the CREATE answer does not tell the two apart. Single-file `put` supports `--create-dirs`; single-file `get` always creates the local parents (its `--create-dirs` is kept for scripts). No true transactional directory atomicity; directory resume is size-based skip; `--verify hash` performs SHA-256 read-back per transferred file. |
| server-side copychunk | MS-SMB2 FSCTL_SRV_COPYCHUNK_WRITE | `SMBSession+Operations.swift` | yes | yes | no | no | partial | Samba 4.19 copies 17 MiB + 5 bytes by itself (`testCopyRunsOnTheServer`, issue 320). The READ / WRITE fallback is covered by unit tests only: no server that takes it is known. |
| change notify | MS-SMB2 CHANGE_NOTIFY | `SMBClient.swift`, `SMBee.withChangeNotifications`, `SMBClientSession.withChangeNotifications(autoReconnect:)`, `smbcli watch --json --reconnect` | yes | yes | no | no | covered | After reconnect, overflow precedes resubscription. Samba E2E simulates a dropped connection and a refused first reconnect with a proxy (issue 189), not a server process restart. |
| cancel | MS-SMB2 CANCEL | `SMB2Cancel`, signed transaction cancellation | yes | yes | no | real NAS smoke | underverified | CHANGE_NOTIFY and regular signed transactions (including READ/IOCTL paths) send SMB2 CANCEL without closing the transport. `STATUS_CANCELLED` maps to cancellation. CI exercises cancel then follow-up READ on the same session; Windows and additional NAS verification remain. |

## Metadata And Admin Operations

| Feature | Spec | Implementation | Unit | Samba E2E | macOS SMBX | Windows/NAS | Status | Limitations |
|---|---|---|---|---|---|---|---|---|
| share discovery | MS-SRVS, MS-RPCE | `DCERPC.swift`, `SMBClient.listShares` | yes | yes | no | no | covered | Guest/anonymous share discovery policy is limited. |
| filesystem/volume info | MS-FSCC FileFs*Information | `SMB2ReadCodecs.swift`, `SMBClient.volumeInfo` | yes | yes | no | no | underverified | macOS SMBX, Windows, and NAS smoke missing. |
| attributes/timestamps read/write | MS-FSCC FileBasicInformation | `SMB2ReadCodecs.swift`, `SMBClient.updateMetadata` | yes | yes | no | no | covered | chmod/POSIX mode mapping is not provided. |
| security descriptor read | MS-SMB2 QUERY_INFO security, MS-DTYP | `SMB2ReadCodecs.swift`, `SMBClient.securityInfo` | yes | yes | no | no | covered | Unknown/object ACEs are preserved at mask level only. |
| security descriptor write | MS-SMB2 SET_INFO security, MS-DTYP | `SMBClient.setSecurityInfo` (owner/group/DACL components) | yes | yes | no | no | partial | DACL, owner, and group writes are supported (`smbcli setacl --owner/--group`). POSIX-backed servers (Samba) may deny owner/group changes for unprivileged users (chown semantics); arbitrary owners need server-side privilege. SACL write is unsupported (requires SeSecurityPrivilege). Samba may normalize masks. |
| SID name resolution | MS-DTYP well-known SIDs, MS-LSAT LsarLookupSids | `SMBWellKnownSID`, `LSARPC.swift`, `SMBee.lookupSIDs`, `smbcli acl --resolve-sids` | yes | yes | no | no | covered | Well-known table plus LSARPC lookup over IPC$/lsarpc; unresolved SIDs degrade to plain SIDs. AD domain-controller smoke is missing. |
| DFS referral metadata / auto-follow | MS-DFSC, MS-FSCC FSCTL_DFS_GET_REFERRALS | `SMB2DfsReferral.swift`, `SMBDfsResolver.swift`, `SMBClient.dfsReferral/resolveDFS/connectFollowingDFS/listFollowingDFS/readFollowingDFS` | yes | yes | no | no | covered | Multi-hop resolution, loop detection, credential-scoped bounded TTL cache, suffix rewrite, the first referral asked of `host`, and the non-DFS fallback warning are covered by unit tests (`SMBDfsResolverTests`); the Samba msdfs chain by E2E. Windows DFS remains pending. |
| reparse point metadata / target | MS-FSCC FileAttributeTagInformation, FSCTL_GET_REPARSE_POINT | `SMB2ReadCodecs.swift`, `SMBFileStat`, `SMBee.readlink`, `smbcli readlink` | yes | yes | no | no | underverified | Samba 4.22 E2E creates an actual relative symlink reparse point over SMB, verifies stat/readlink, copy skip, link-only recursive delete, and target survival. Windows/macOS SMBX smoke remains. DFS/NFS reparse data stays opaque by specification. |

## CLI And Operational Coverage

| Feature | Spec | Implementation | Unit | Samba E2E | macOS SMBX | Windows/NAS | Status | Limitations |
|---|---|---|---|---|---|---|---|---|
| `smbcli` core commands | CLI | `Sources/smbcli` | yes | yes | smoke | no | covered | Interactive shell is out of scope. `mget -r` / `mput -r` preserve relative paths; `get -r` / `put -r` support per-file byte progress. Batch `mget` / `mput` per-file progress is future work. |
| JSON output | CLI | `SMBCLIOutput.swift`, `smbcli`, `docs/smbcli-json.md` | yes | yes | no | no | partial | Core inspection commands and `watch` have JSON smoke coverage. Mutating commands expose success JSON when `--json` is set. `--json` errors use a structured stderr object. |
| exit codes | CLI | `SMBCLI.swift`, `docs/smbcli-exit-codes.md` | yes | yes | no | no | covered | Keep exhaustive mapping as `SMBError` evolves. |
| debug redaction | operational | `SMBDebug.swift`, `smbcli --debug/--trace-wire` | yes | yes | no | no | covered | Raw wire trace remains explicitly opt-in. |
| timeout/progress/cancellation | operational | `SMBTransport.swift`, `SMBOperationDeadline.swift`, `SMBTransferProgress.swift`, `SMB2Cancel` | yes | yes | no | no | underverified | Socket-level timeout is broadly wired. `smbcli --operation-timeout` wraps all commands; credential and credential-provider overloads for read, upload, and recursive download/upload/copy/delete expose operation deadlines while legacy nonescaping provider calls remain source-compatible. Unit tests cover provider resolution and post-auth blocking receive deadlines, including single and recursive upload; Samba E2E covers successful recursive operations and deletion results. Deadline errors are `SMBTransportError.timedOut`. A deadline requests cooperative client-side cancellation and waits for the operation task to finish, so it may return after the configured duration; it does not roll back completed side effects, except that a non-resume upload or copy tries to delete a destination it created and an `atomicReplace` temporary file (best effort; issue 192). Windows/NAS cancellation smoke remains. |

## Release Blockers

- Add and run real-server smoke for Windows SMB Server and at least one NAS class target.
- Keep PR/push E2E gating on SMB 3.0.2 encrypted plus SMB 3.1.1 authenticated signing/encrypted smoke.
- Keep SMB 2.1 authenticated fallback explicitly unsupported unless a separately tested opt-in design is approved.
- Keep the 0.1 public API/error/concurrency contract and credential migration plan in `docs/api-stability.md`; the replacement non-readable credential representation is deferred until just before 1.0 (issue 063).
