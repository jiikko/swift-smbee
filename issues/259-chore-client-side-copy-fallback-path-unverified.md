# 259 (chore): client-side copy の fallback を実サーバが通るかの記述が食い違い、credit で切る枝にテストが無い

起票日: 2026-12-11

- 食い違い: `SMBSession+Operations.swift` の `copyFileClientSide` の上のコメントは「試したサーバは server-side copy を断らない」、`docs/coverage.md` の server-side copychunk の行は「Samba の test FS は unsupported を返し fallback を通る」。E2E の copy は結果の bytes だけを比べる。CI の E2E の log には wire の trace が無い (run 48766052560)。確かめ方: `SMBEE_DEBUG=1` の E2E で FSCTL_SRV_COPYCHUNK の応答の status と後の WRITE を数え、外れた方を直す
- テストの穴: `writeChunk` が WRITE の credit の上限 (`min(maximumLength, payloadLimit)`) で range をさらに切る枝を通る wire のテストが無い (MaxWriteSize 131072・READ 131073 byte・WRITE の予約が 1 credit ずつで offset 0・65536・131072)。185 の codex のレビュー (2026-12-11) で出た

## 進捗

- [x] テストの穴 (2026-12-16): `SMBSessionCopyTests.testClientSideCopyCutsAWriteToTheCreditsItReserved`。宛先の CREATE の応答で 3 credit を与えて READ が 131073 byte を 1 本で読み、READ の応答で 1 credit だけ与えるので、WRITE は MaxWriteSize 131072 でなく credit の 64 KiB で切られ、offset 0・65536・131072 の 3 本になる。変異 (Linux): `writeChunk` の `payloadLength` を `maximumLength` にする (credit で切らない) → 赤
- [x] 食い違い (2026-12-17): Apple container の Samba 4.19 (Ubuntu 24.04、smb311-signing-required の設定) に、Linux の container の `smbcli cp --replace` を `SMBEE_DEBUG=1` で当てた (300000 byte)。FSCTL_SRV_REQUEST_RESUME_KEY は成功 (144 byte の応答)、FSCTL_SRV_COPYCHUNK_WRITE は error の形の応答 (73 byte)、その後に READ 1 本と WRITE 1 本 (300112 byte) が出て、読み戻した中身は元と同じだった。docs/coverage.md の「Samba の test FS は unsupported を返し fallback を通る」が正しく、`copyFileClientSide` の上のコメント (「試したサーバは断らない」) が誤りだったので直した。error の status の値は `SMBEE_TRACE_WIRE=1` を付けていないので見ていない (fallback に入ったので、`SMBServerSideCopyFallback.allowedStatuses` か error の形の応答のどちらか)
