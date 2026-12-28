// SMBSession の高レベル操作のうち、private な stored property に触らず、create / ioctl / close などの
// 下位の操作 (SMBSession+Commands.swift) を組み合わせるだけのもの (issue 119 Phase 2b)。
// private な stored property に触る操作は SMBClient.swift に置く。
extension SMBSession {
    /// stat / metadata 取得用に handle を開く。まず file を想定して
    /// `directory: false` で CREATE し、対象が directory で
    /// `STATUS_FILE_IS_A_DIRECTORY` を返したら `directory: true` で 1 回だけ
    /// retry する (`deleteNonRecursive` の自動判定と同型)。これにより file /
    /// directory どちらの path でも stat が通る (実 Samba / macOS SMB server は
    /// directory を directory:false の CREATE で拒否する)。常に directory:true で
    /// 開かないのは、そうすると file の open が壊れるサーバがあり得るため。
    func openForMetadata(treeId: UInt32, path: String) async throws -> SMBOpenedHandle {
        do {
            // Returns the open handle to the caller.
            // swiftlint:disable:next no_unscoped_smb_create
            return try await openHandle(treeId: treeId, request: .readMetadata(path: path, directory: false))
        } catch SMBError.fileIsADirectory {
            // Returns the open handle to the caller.
            // swiftlint:disable:next no_unscoped_smb_create
            return try await openHandle(treeId: treeId, request: .readMetadata(path: path, directory: true))
        }
    }

    /// The stat of `path`, from the CREATE response; a reparse point costs one QUERY_INFO for its tag.
    func stat(treeId: UInt32, path: String) async throws -> SMBFileStat {
        try await withOpenedHandle(on: self, treeId: treeId, metadataOf: path) { opened in
            try await completedStat(treeId: treeId, fileId: opened.fileId, created: opened.stat)
        }
    }

    // The bodies below are shared by the one-shot `SMBClient` call and the `SMBClientSession` (and tree) method of the same
    // operation; each entry keeps only its own wrapper (connect and retry, `ensureOpen`, the tree lease). Issue 125.

    func enumerateDirectory(
        treeId: UInt32,
        path: String,
        onUndecodableNames: @escaping SMBUndecodableNames.Handler,
        onEntry: SMBDelivery<SMBDirectoryEntry>
    ) async throws {
        let onEntry = onEntry.callable
        try await withOpenedHandle(on: self, treeId: treeId, request: .read(path: path, directory: true)) { opened in
            try await queryDirectory(treeId: treeId, fileId: opened.fileId, onUndecodableNames: onUndecodableNames, onEntry: onEntry)
        }
    }

    /// The bytes of `range` in the file at `path`, or of the whole file.
    ///
    /// - Parameter knownSize: The file size to clamp the range to instead of the CREATE response's (issue 202). A size
    ///   larger than the file makes the READs come back short, which throws. A smaller size reads only that far, and a
    ///   range past it throws (`SMBReadRange.bounds(of:size:sizeIsCallerProvided:)`): neither truncates silently.
    func readFile(
        treeId: UInt32,
        path: String,
        range: SMBReadRange?,
        knownSize: UInt64? = nil,
        progress: SMBReadStreamProgress,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)?
    ) async throws -> [UInt8] {
        try await withOpenedHandle(on: self, treeId: treeId, request: .read(path: path, directory: false)) { opened in
            let (start, requested) = try SMBReadRange.bounds(
                of: range, size: knownSize ?? opened.stat.size, sizeIsCallerProvided: knownSize != nil
            )
            let data = try await SMBClient.readAll(
                session: self,
                treeId: treeId,
                fileId: opened.fileId,
                offset: start,
                length: requested,
                progress: progress,
                onProgress: onProgress
            )
            guard UInt64(data.count) == requested else {
                throw SMBCodecError.invalidValue("short SMB read: expected \(requested) bytes, got \(data.count)")
            }
            return data
        }
    }

    /// `readFile`'s bytes, handed to `onChunk` as they arrive. `knownSize` is the same as `readFile`'s.
    func streamFile(
        treeId: UInt32,
        path: String,
        range: SMBReadRange?,
        knownSize: UInt64? = nil,
        progress: SMBReadStreamProgress,
        onProgress: (@Sendable (SMBTransferProgress) -> Void)?,
        onChunk: SMBDelivery<[UInt8]>
    ) async throws {
        try await withOpenedHandle(on: self, treeId: treeId, request: .read(path: path, directory: false)) { opened in
            let (start, requested) = try SMBReadRange.bounds(
                of: range, size: knownSize ?? opened.stat.size, sizeIsCallerProvided: knownSize != nil
            )
            try await SMBClient.streamRead(
                session: self,
                treeId: treeId,
                fileId: opened.fileId,
                offset: start,
                length: requested,
                progress: progress,
                onProgress: onProgress,
                onChunk: onChunk
            )
        }
    }

    func readlink(treeId: UInt32, path: String) async throws -> SMBReparsePoint {
        try await withOpenedHandle(on: self, treeId: treeId, request: .reparsePoint(path: path)) { opened in
            try await reparsePoint(treeId: treeId, fileId: opened.fileId)
        }
    }

    func securityInfo(treeId: UInt32, path: String) async throws -> SMBSecurityInfo {
        try await withOpenedHandle(on: self, treeId: treeId, request: .querySecurity(path: path)) { opened in
            try await querySecurityInfo(treeId: treeId, fileId: opened.fileId)
        }
    }

    func setSecurityInfo(
        treeId: UInt32,
        path: String,
        ownerSID: String?,
        groupSID: String?,
        dacl: [SMBAccessControlEntry]?,
        force: Bool
    ) async throws {
        if let dacl {
            try SMB2SetInfo.validateWritableDACL(dacl, force: force)
        }
        let additionalInformation = try SMB2SetInfo.securityAdditionalInformation(
            ownerSID: ownerSID,
            groupSID: groupSID,
            dacl: dacl
        )
        try await withOpenedHandle(
            on: self,
            treeId: treeId,
            request: .setSecurity(path: path, additionalInformation: additionalInformation)
        ) { opened in
            try await setSecurityInfo(
                treeId: treeId,
                fileId: opened.fileId,
                ownerSID: ownerSID,
                groupSID: groupSID,
                dacl: dacl,
                force: force
            )
        }
    }

    func volumeInfo(treeId: UInt32) async throws -> SMBVolumeInfo {
        try await withOpenedHandle(on: self, treeId: treeId, request: .read(path: "", directory: true)) { opened in
            try await volumeInfo(treeId: treeId, fileId: opened.fileId)
        }
    }

    func makeDirectory(treeId: UInt32, path: String) async throws {
        try await withOpenedHandle(on: self, treeId: treeId, request: .makeDirectory(path: path), closing: .reportingFailure) { _ in }
    }

    func updateMetadata(treeId: UInt32, path: String, directory: Bool, update: SMBFileMetadataUpdate) async throws {
        try await withOpenedHandle(on: self, treeId: treeId, request: .metadata(path: path, directory: directory)) { opened in
            try await setBasicInfo(treeId: treeId, fileId: opened.fileId, update: update)
        }
    }

    func openHandle(treeId: UInt32, request: SMB2CreateRequest) async throws -> SMBOpenedHandle {
        // openHandle itself.
        // swiftlint:disable:next no_unscoped_smb_create
        let opened = try await createOpenedFile(treeId: treeId, request: request)
        return SMBOpenedHandle(fileId: opened.fileId, stat: opened.stat)
    }

    /// The delete that the one-shot and the session entries both run.
    func delete(
        treeId: UInt32,
        path: String,
        directory: Bool,
        recursive: Bool,
        continueOnError: Bool,
        dryRun: Bool,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)?
    ) async throws {
        if recursive {
            try await deleteRecursively(
                treeId: treeId,
                path: path,
                directory: directory,
                continueOnError: continueOnError,
                dryRun: dryRun,
                onAction: onAction
            )
            return
        }
        if dryRun {
            if let onAction {
                await invokeSyncUserCallback(label: "recursive.onAction") {
                    onAction(SMBRecursiveAction(kind: .delete, path: path, relativePath: ""))
                }
            }
            return
        }
        try await deleteNonRecursive(treeId: treeId, path: path, directory: directory)
    }

    func deleteNonRecursive(treeId: UInt32, path: String, directory: Bool) async throws {
        do {
            try await deleteOnClose(treeId: treeId, path: path, directory: directory)
        } catch SMBError.fileIsADirectory where !directory {
            try await deleteOnClose(treeId: treeId, path: path, directory: true)
        }
    }

    /// A directory also gets the delete disposition before the close: Samba grants a delete-on-close open of a non-empty
    /// directory and closes it with success without deleting, while the disposition answers `STATUS_DIRECTORY_NOT_EMPTY`
    /// (issue 249, measured on Ubuntu 24.04's Samba with SMB 3.0.2 and 3.1.1). A file needs no disposition, so its delete
    /// stays at CREATE and CLOSE.
    func deleteOnClose(treeId: UInt32, path: String, directory: Bool) async throws {
        try await withOpenedHandle(on: self, treeId: treeId, request: .delete(path: path, directory: directory), closing: .reportingFailure) { opened in
            if directory {
                try await setDeletePending(treeId: treeId, fileId: opened.fileId)
            }
        }
    }

    /// The body both watch entries share (issue 125): `shouldContinue` is asked before each CHANGE_NOTIFY, the first
    /// included, so a session closed while the CREATE was in flight sends none.
    func watchChanges(
        treeId: UInt32,
        path: String,
        filter: SMBChangeNotifyFilter,
        watchTree: Bool,
        acceptance: SMBWatchSubscriptionAcceptance? = nil,
        shouldContinue: @escaping @Sendable () async -> Bool = { true },
        onChange: SMBDelivery<SMBChangeNotifyEvent>
    ) async throws {
        let onChange = onChange.callable
        try await withOpenedHandle(on: self, treeId: treeId, request: .changeNotify(path: path)) { opened in
            try await changeNotify(
                treeId: treeId, fileId: opened.fileId, filter: filter, watchTree: watchTree, acceptance: acceptance,
                shouldContinue: shouldContinue, onChange: onChange
            )
        }
    }

    func renamePath(treeId: UInt32, fromPath: String, toPath: String, overwrite: Bool) async throws {
        try await withOpenedHandle(on: self, treeId: treeId, request: .rename(path: fromPath)) { opened in
            try await rename(treeId: treeId, fileId: opened.fileId, newPath: toPath, replaceIfExists: overwrite)
        }
    }

    func copyFile(treeId: UInt32, fromPath: String, toPath: String, overwrite: Bool, atomicReplace: Bool) async throws {
        try SMBPath.validateFileCopyTarget(fromPath: fromPath, toPath: toPath, overwrite: overwrite)
        try await withOpenedHandle(on: self, treeId: treeId, request: .read(path: fromPath, directory: false)) { source in
            let sourceFileId = source.fileId
            let stat = source.stat
            try await withUploadTarget(
                on: self,
                treeId: treeId,
                path: toPath,
                .whole(overwrite: overwrite, atomicReplace: atomicReplace)
            ) { destination in
                let destinationFileId = destination.fileId
                if stat.size > 0 {
                    do {
                        try await copyFileServerSide(treeId: treeId, sourceFileId: sourceFileId, destinationFileId: destinationFileId, size: stat.size)
                    } catch let fallback as SMBServerSideCopyFallback {
                        reportServerSideCopyRefusal(fallback, destinationFileId: destinationFileId)
                        try await copyFileClientSide(treeId: treeId, sourceFileId: sourceFileId, destinationFileId: destinationFileId, size: stat.size)
                        if fallback.unexpectedRefusal != nil {
                            // The server may have written past the end, which the WRITEs do not cut off.
                            let copied = try await queryInfo(treeId: treeId, fileId: destinationFileId).size
                            guard copied == stat.size else {
                                throw SMBCodecError.invalidValue("SMB copy size mismatch: expected \(stat.size), got \(copied)")
                            }
                        }
                    }
                }
                try await flush(treeId: treeId, fileId: destinationFileId)
            }
        }
    }

    /// Once per session: a recursive copy from a server that refuses would otherwise warn for every file.
    private func reportServerSideCopyRefusal(_ fallback: SMBServerSideCopyFallback, destinationFileId: [UInt8]) {
        guard let refusal = fallback.unexpectedRefusal else { return }
        let detail = "file=\(SMBSessionDiagnostics.fileIdPrefix(destinationFileId)) reason=\(refusal)"
        guard !serverSideCopyRefusalReported else {
            diagnostics.debugLogger.line("server-side copy refused again: \(detail) error=\(fallback.error.map(SMBSessionDiagnostics.describe) ?? "none")")
            return
        }
        serverSideCopyRefusalReported = true
        diagnostics.warn(.serverSideCopyRefused, detail, error: fallback.error)
    }

    // One READ and one WRITE at a time, unlike the read and upload windows. Not moved onto them (issue 204): this runs
    // only when the server refuses the server-side copy (`SMBServerSideCopyFallback`), and a READ window and a WRITE
    // window would compete for the same credits, which has to be shown not to stall at one credit first. No server that
    // takes this path is known (the Samba of the E2E copies by itself, issue 320): reconsider with the name of one and a
    // measured transfer rate of a copy that matters on it.
    // It always starts at offset 0, so what a server-side copy that stopped halfway wrote is written again.
    private func copyFileClientSide(treeId: UInt32, sourceFileId: [UInt8], destinationFileId: [UInt8], size: UInt64) async throws {
        var offset: UInt64 = 0
        var remaining = size
        while remaining > 0 {
            try Task.checkCancellation()
            let chunk = try await readChunk(treeId: treeId, fileId: sourceFileId, offset: offset, length: remaining)
            if chunk.isEmpty { break }
            let advanced = try SMBChunkedTransfer.advancedReadPosition(
                cursor: offset,
                remaining: remaining,
                receivedCount: chunk.count
            )
            try await writeChunk(treeId: treeId, fileId: destinationFileId, offset: offset, data: chunk)
            offset = advanced.cursor
            remaining = advanced.remaining
        }
        guard remaining == 0 else {
            throw SMBCodecError.invalidValue("short SMB copy: \(remaining) bytes remaining")
        }
    }

    private func copyFileServerSide(treeId: UInt32, sourceFileId: [UInt8], destinationFileId: [UInt8], size: UInt64) async throws {
        let resumeKey = try await requestResumeKey(treeId: treeId, sourceFileId: sourceFileId)
        var limits = SMB2CopyChunkLimits()
        var offset: UInt64 = 0
        var limitResponsesWithoutProgress = 0
        while offset < size {
            try Task.checkCancellation()
            let chunks = try makeCopyChunks(offset: offset, remaining: size - offset, limits: limits)
            do {
                let written = try await writeCopyChunks(treeId: treeId, destinationFileId: destinationFileId, resumeKey: resumeKey, chunks: chunks)
                // More than was asked would move `offset` over bytes that nothing wrote.
                let requested = chunks.reduce(UInt64(0)) { $0 + UInt64($1.length) }
                guard written > 0, written <= requested else {
                    throw SMBServerSideCopyFallback(unexpectedRefusal: "bytes_written written=\(written) requested=\(requested)")
                }
                offset += written
                limitResponsesWithoutProgress = 0
            } catch let limitError as SMBCopyChunkLimitError {
                // The limit status asks to retry within the server's limits. A server that answers it again for a request
                // those limits already allow, or keeps lowering them, would loop without moving `offset` (issue 178).
                limitResponsesWithoutProgress += 1
                let retried = try makeCopyChunks(offset: offset, remaining: size - offset, limits: limitError.limits)
                guard retried != chunks, limitResponsesWithoutProgress <= SMB2CopyChunk.limitRetriesWithoutProgress else {
                    throw SMBServerSideCopyFallback(unexpectedRefusal: "limits_without_progress")
                }
                limits = limitError.limits
            } catch let fallback as SMBServerSideCopyFallback where fallback.unexpectedRefusal == nil && offset > 0 {
                // The server did copy a part, so it does have a server-side copy.
                throw SMBServerSideCopyFallback(unexpectedRefusal: "stopped_after_progress")
            }
        }

        let copied = try await queryInfo(treeId: treeId, fileId: destinationFileId).size
        guard copied == size else {
            throw SMBServerSideCopyFallback(unexpectedRefusal: "size_mismatch expected=\(size) got=\(copied)")
        }
    }

    private func requestResumeKey(treeId: UInt32, sourceFileId: [UInt8]) async throws -> [UInt8] {
        let response = try await serverSideCopyIoctl(
            treeId: treeId,
            fileId: sourceFileId,
            ctlCode: SMB2Ioctl.fsctlSrvRequestResumeKey,
            input: [],
            maxOutputResponse: SMB2CopyChunk.resumeKeyResponseMaxSize
        )
        do {
            return try SMB2CopyChunk.decodeResumeKeyResponse(response.output)
        } catch {
            throw SMBServerSideCopyFallback(unexpectedRefusal: "malformed_response", error: error)
        }
    }

    private func writeCopyChunks(
        treeId: UInt32,
        destinationFileId: [UInt8],
        resumeKey: [UInt8],
        chunks: [SMB2CopyChunkRange]
    ) async throws -> UInt64 {
        let input = try SMB2CopyChunk.encodeCopyChunkRequest(resumeKey: resumeKey, chunks: chunks)
        // Destination upload handles request FILE_WRITE_DATA without FILE_READ_DATA, so use COPYCHUNK_WRITE.
        let response = try await serverSideCopyIoctl(
            treeId: treeId,
            fileId: destinationFileId,
            ctlCode: SMB2Ioctl.fsctlSrvCopychunkWrite,
            input: input,
            maxOutputResponse: 12,
            allowedStatuses: [SMB2Status.invalidParameter]
        )
        if response.status == SMB2Status.invalidParameter {
            // The limits come in the output. An error response without them (StructureSize 9) says nothing to retry with.
            guard let limits = SMB2CopyChunkLimits(output: response.output) else {
                throw SMBServerSideCopyFallback(unexpectedRefusal: "no_usable_limits")
            }
            throw SMBCopyChunkLimitError(limits: limits)
        }
        do {
            return UInt64(try SMB2CopyChunk.decodeCopyChunkResponse(response.output).totalBytesWritten)
        } catch {
            throw SMBServerSideCopyFallback(unexpectedRefusal: "malformed_response", error: error)
        }
    }

    /// An IOCTL of the server-side copy. A refusal that READ and WRITE may get past throws `SMBServerSideCopyFallback`.
    private func serverSideCopyIoctl(
        treeId: UInt32,
        fileId: [UInt8],
        ctlCode: UInt32,
        input: [UInt8],
        maxOutputResponse: UInt32,
        allowedStatuses: Set<UInt32> = []
    ) async throws -> SMB2IoctlResponse {
        let response: SMB2IoctlResponse
        do {
            response = try await ioctl(
                treeId: treeId, fileId: fileId, ctlCode: ctlCode, input: input, maxOutputResponse: maxOutputResponse,
                allowedStatuses: allowedStatuses.union(SMBServerSideCopyFallback.notImplementedStatuses)
            )
        } catch let error as SMBError where SMBServerSideCopyFallback.mayGetPast(error) {
            throw SMBServerSideCopyFallback(unexpectedRefusal: "status", error: error)
        }
        guard !SMBServerSideCopyFallback.notImplementedStatuses.contains(response.status) else {
            throw SMBServerSideCopyFallback(unexpectedRefusal: nil)
        }
        return response
    }

    func setSparse(treeId: UInt32, fileId: [UInt8], sparse: Bool) async throws {
        _ = try await ioctl(
            treeId: treeId,
            fileId: fileId,
            ctlCode: SMB2Ioctl.fsctlSetSparse,
            input: SMB2SparseFile.encodeSetSparseInput(sparse),
            maxOutputResponse: 0,
            allowedStatuses: []
        )
    }

    func setZeroData(treeId: UInt32, fileId: [UInt8], offset: UInt64, length: UInt64) async throws {
        _ = try await ioctl(
            treeId: treeId,
            fileId: fileId,
            ctlCode: SMB2Ioctl.fsctlSetZeroData,
            input: try SMB2SparseFile.encodeSetZeroDataInput(offset: offset, length: length),
            maxOutputResponse: 0,
            allowedStatuses: []
        )
    }

    func queryAllocatedRanges(
        treeId: UInt32,
        fileId: [UInt8],
        offset: UInt64,
        length: UInt64,
        maxQueries: Int = SMBSession.maxAllocatedRangeQueries
    ) async throws -> [SMBAllocatedRange] {
        // The public contract is the complete list, so a list larger than one 64 KiB answer (4096 ranges) is fetched in
        // pieces (issue 176). STATUS_BUFFER_OVERFLOW returns a valid prefix: continue after its last range.
        // Samba answers STATUS_BUFFER_TOO_SMALL with no prefix instead (measured 2026-12-06): query the two halves.
        let (requestedEnd, overflows) = offset.addingReportingOverflow(length)
        var windows: [Range<UInt64>] = [offset..<(overflows ? UInt64.max : requestedEnd)]
        var ranges = SMBAllocatedRangeList()
        var queries = 0
        while let window = windows.popLast() {
            queries += 1
            guard queries <= maxQueries else {
                throw SMBError.protocolError("allocated-range query did not finish within \(maxQueries) requests")
            }
            let response = try await ioctl(
                treeId: treeId,
                fileId: fileId,
                ctlCode: SMB2Ioctl.fsctlQueryAllocatedRanges,
                input: SMB2SparseFile.encodeQueryAllocatedRangesInput(offset: window.lowerBound, length: window.upperBound - window.lowerBound),
                maxOutputResponse: 64 * 1024,
                allowedStatuses: [SMB2Status.bufferOverflow, SMB2Status.bufferTooSmall]
            )
            switch response.status {
            case SMB2Status.bufferTooSmall:
                guard window.upperBound - window.lowerBound > 1 else {
                    // A server that cannot answer even one byte does not support the query in a usable way: keep the
                    // error the single query threw before issue 176, which callers read as unsupported.
                    throw SMBErrorMapper.map(status: SMB2Status.bufferTooSmall, operation: "IOCTL")
                }
                let middle = window.lowerBound + (window.upperBound - window.lowerBound) / 2
                windows.append(middle..<window.upperBound)
                windows.append(window.lowerBound..<middle)
            case SMB2Status.bufferOverflow:
                let prefix = try SMB2SparseFile.decodeAllocatedRanges(response.output)
                guard let last = prefix.last else {
                    throw SMBError.protocolError("server reported STATUS_BUFFER_OVERFLOW without any allocated range")
                }
                let (next, pastEnd) = last.offset.addingReportingOverflow(last.length)
                guard !pastEnd, next > window.lowerBound else {
                    throw SMBError.protocolError("allocated-range continuation does not advance past offset \(window.lowerBound)")
                }
                ranges.append(prefix)
                if next < window.upperBound {
                    windows.append(next..<window.upperBound)
                }
            default:
                ranges.append(try SMB2SparseFile.decodeAllocatedRanges(response.output))
            }
        }
        return ranges.ranges
    }

    /// Bounds a server that keeps answering without finishing (one range per BUFFER_OVERFLOW answer, or BUFFER_TOO_SMALL
    /// down to one byte). With ranges spread evenly, halving costs one request per 1024 to 2048 ranges (about 67 to 134
    /// million ranges in all); clusters far apart cost extra requests for the empty windows between them. A file that needs
    /// more requests fails with `protocolError` at the cap.
    static let maxAllocatedRangeQueries = 65_536

    private func makeCopyChunks(offset: UInt64, remaining: UInt64, limits: SMB2CopyChunkLimits) throws -> [SMB2CopyChunkRange] {
        var chunks: [SMB2CopyChunkRange] = []
        var chunkOffset = offset
        var requestRemaining = min(remaining, UInt64(limits.maxTotalSize))
        while requestRemaining > 0 && chunks.count < Int(limits.maxChunks) {
            let length64 = min(requestRemaining, UInt64(limits.maxChunkSize), UInt64(UInt32.max))
            guard length64 > 0 else { break }
            let length = UInt32(length64)
            chunks.append(SMB2CopyChunkRange(sourceOffset: chunkOffset, targetOffset: chunkOffset, length: length))
            chunkOffset += UInt64(length)
            requestRemaining -= UInt64(length)
        }
        guard !chunks.isEmpty else {
            throw SMBCodecError.invalidValue("SMB copychunk limits produced no chunks")
        }
        return chunks
    }

    /// Refuses a copy into an ancestor of the source when the source contains its own relative path (issue 250): that copy
    /// writes into the source before reading it. Only the root call checks: every write target inside the source starts with
    /// that path, so a source without it never overlaps. Another client creating it during the copy is not covered.
    private func refuseCopyThatOverwritesTheSource(treeId: UInt32, fromPath: String, toPath: String) async throws {
        guard let overlap = try SMBPath.ancestorCopyOverlapPath(fromPath: fromPath, toPath: toPath) else { return }
        do {
            try await withOpenedHandle(on: self, treeId: treeId, metadataOf: overlap) { _ in }
        } catch SMBError.notFound {
            return
        }
        throw SMBError.invalidRecursion("destination is an ancestor of the source and the source contains \(overlap): the copy would overwrite source files before reading them")
    }

    func copyDirectory(
        treeId: UInt32,
        fromPath: String,
        toPath: String,
        overwrite: Bool,
        continueOnError: Bool = false,
        skipExisting: Bool = false,
        dryRun: Bool = false,
        include: [String] = [],
        exclude: [String] = [],
        perFileTimeout: Duration? = nil,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        depth: Int = 0,
        relativePath: String = "",
        failures: SMBRecursiveFailureCollector? = nil
    ) async throws {
        let collector = failures ?? SMBRecursiveFailureCollector()
        let replacesExisting = overwrite && !skipExisting
        try Task.checkCancellation()
        try SMBPath.validateRecursionDepth(depth)
        try SMBPath.validateDirectoryCopyTarget(fromPath: fromPath, toPath: toPath)
        if depth == 0, replacesExisting {
            try await refuseCopyThatOverwritesTheSource(treeId: treeId, fromPath: fromPath, toPath: toPath)
        }
        // Closed after the children are copied, past the mkdir step and its name-collision branches.
        // swiftlint:disable:next no_unscoped_smb_create
        let sourceFileId = try await create(treeId: treeId, path: fromPath, directory: true)
        do {
            if dryRun {
                await invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .mkdir, path: toPath, relativePath: relativePath))
            } else {
                try await makeDirectory(treeId: treeId, path: toPath)
                await invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .mkdir, path: toPath, relativePath: relativePath))
            }
        } catch SMBError.nameCollision where replacesExisting {
            // Existing destination directories are reused only when overwrite is explicit.
        } catch SMBError.nameCollision where skipExisting {
            await invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .skip, path: toPath, relativePath: relativePath))
            await bestEffortClose(treeId: treeId, fileId: sourceFileId)
            if failures == nil {
                try collector.throwIfNeeded()
            }
            return
        } catch {
            await bestEffortClose(treeId: treeId, fileId: sourceFileId)
            throw error
        }

        do {
            try await queryDirectory(
                treeId: treeId,
                fileId: sourceFileId,
                onUndecodableNames: SMBUndecodableNames.recordFailure(in: collector, directory: fromPath, continueOnError: continueOnError)
            ) { entry in
                try Task.checkCancellation()
                try SMBPath.validateDirectoryEntryName(entry.name)
                let sourceChild = SMBPathSeparator.joiningSMBChild(entry.name, to: fromPath)
                let destinationChild = SMBPathSeparator.joiningSMBChild(entry.name, to: toPath)
                let relativeChild = SMBPathSeparator.joiningSMBChild(entry.name, to: relativePath)
                if recursiveEntryIsExcluded(name: entry.name, relativePath: relativeChild, exclude: exclude) {
                    return
                }
                if entry.isReparsePoint {
                    await self.invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .skip, path: destinationChild, relativePath: relativeChild))
                    return
                }
                if entry.isDirectory {
                    do {
                        try await self.copyDirectory(
                            treeId: treeId,
                            fromPath: sourceChild,
                            toPath: destinationChild,
                            overwrite: overwrite,
                            continueOnError: continueOnError,
                            skipExisting: skipExisting,
                            dryRun: dryRun,
                            include: include,
                            exclude: exclude,
                            perFileTimeout: perFileTimeout,
                            onAction: onAction,
                            depth: depth + 1,
                            relativePath: relativeChild,
                            failures: collector
                        )
                    } catch {
                        try collector.recordItemFailure(error, path: sourceChild, continueOnError: continueOnError)
                    }
                } else {
                    guard recursiveEntryIsIncluded(name: entry.name, relativePath: relativeChild, include: include) else {
                        return
                    }
                    do {
                        if dryRun {
                            await self.invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .copy, path: destinationChild, relativePath: relativeChild))
                        } else {
                            try await SMBOperationDeadline.runRecursiveItem(timeout: perFileTimeout) {
                                try await self.copyFile(treeId: treeId, fromPath: sourceChild, toPath: destinationChild, overwrite: replacesExisting, atomicReplace: false)
                            }
                            await self.invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .copy, path: destinationChild, relativePath: relativeChild))
                        }
                    // Not `isTakenNameOnFileCreate`: `copyFile` opens the source first, so a `fileIsADirectory` here may be about
                    // the source (changed into a directory after the listing), and a directory at the destination still fails.
                    // Telling them apart needs the destination's stat; add it if a copy onto a same-named directory is reported (issue 146).
                    } catch SMBError.nameCollision where skipExisting {
                        await self.invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .skip, path: destinationChild, relativePath: relativeChild))
                    } catch {
                        try collector.recordItemFailure(error, path: sourceChild, continueOnError: continueOnError)
                    }
                }
            }
            await bestEffortClose(treeId: treeId, fileId: sourceFileId)
        } catch {
            await bestEffortClose(treeId: treeId, fileId: sourceFileId)
            throw error
        }
        if failures == nil {
            try collector.throwIfNeeded()
        }
    }

    func deleteRecursively(
        treeId: UInt32,
        path: String,
        directory: Bool,
        continueOnError: Bool = false,
        dryRun: Bool = false,
        onAction: (@Sendable (SMBRecursiveAction) -> Void)? = nil,
        depth: Int = 0,
        relativePath: String = "",
        failures: SMBRecursiveFailureCollector? = nil
    ) async throws {
        let collector = failures ?? SMBRecursiveFailureCollector()
        try Task.checkCancellation()
        try SMBPath.validateRecursionDepth(depth)
        try SMBPath.validateRecursiveDeleteTarget(path)

        func deleteTarget(asDirectory: Bool) async throws {
            if dryRun {
                await invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .delete, path: path, relativePath: relativePath))
            } else {
                try await deleteOnClose(treeId: treeId, path: path, directory: asDirectory)
                await invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .delete, path: path, relativePath: relativePath))
            }
        }
        func deleteTargetRecordingFailure(asDirectory: Bool) async throws {
            do {
                try await deleteTarget(asDirectory: asDirectory)
            } catch {
                try collector.recordItemFailure(error, path: path, continueOnError: continueOnError)
            }
        }
        func deleteChildren(listing fileId: [UInt8]) async throws {
            do {
                try await queryDirectory(
                    treeId: treeId,
                    fileId: fileId,
                    onUndecodableNames: SMBUndecodableNames.recordFailure(in: collector, directory: path, continueOnError: continueOnError)
                ) { entry in
                    try Task.checkCancellation()
                    try SMBPath.validateDirectoryEntryName(entry.name)
                    let childPath = SMBPathSeparator.joiningSMBChild(entry.name, to: path)
                    if entry.isReparsePoint {
                        do {
                            if dryRun {
                                await self.invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .delete, path: childPath, relativePath: SMBPathSeparator.joiningSMBChild(entry.name, to: relativePath)))
                            } else {
                                try await withOpenedHandle(
                                    on: self,
                                    treeId: treeId,
                                    request: .deleteReparsePoint(path: childPath, directory: entry.isDirectory),
                                    closing: .reportingFailure
                                ) { _ in }
                                await self.invokeSyncUserCallback(label: "recursive.onAction", callback: onAction, with: SMBRecursiveAction(kind: .delete, path: childPath, relativePath: SMBPathSeparator.joiningSMBChild(entry.name, to: relativePath)))
                            }
                        } catch {
                            try collector.recordItemFailure(error, path: childPath, continueOnError: continueOnError)
                        }
                        return
                    }
                    do {
                        try await self.deleteRecursively(
                            treeId: treeId,
                            path: childPath,
                            directory: entry.isDirectory,
                            continueOnError: continueOnError,
                            dryRun: dryRun,
                            onAction: onAction,
                            depth: depth + 1,
                            relativePath: SMBPathSeparator.joiningSMBChild(entry.name, to: relativePath),
                            failures: collector
                        )
                    } catch {
                        try collector.recordItemFailure(error, path: childPath, continueOnError: continueOnError)
                    }
                }
                await bestEffortClose(treeId: treeId, fileId: fileId)
            } catch {
                await bestEffortClose(treeId: treeId, fileId: fileId)
                throw error
            }
        }
        func deleteDirectory(listing fileId: [UInt8]) async throws {
            try await deleteChildren(listing: fileId)
            try await deleteTargetRecordingFailure(asDirectory: true)
        }

        // Children take their kind from the listing. At depth 0 the caller's `directory` is only a hint that saves a round
        // trip: the server's answer decides, so a directory declared as a file is still emptied and a file declared as a
        // directory is still deleted (issue 158). Failing to open the target for listing throws instead of being recorded
        // under `continueOnError`, as it does when `directory` is declared true. A symlink the server follows is treated as what it
        // points to; the CREATE answer does not tell the two apart.
        if depth == 0, directory || dryRun {
            // The listing open only reads, so a dry run can use it to learn the kind.
            let listing: [UInt8]?
            do {
                // deleteChildren closes the listing before the directory itself is deleted.
                // swiftlint:disable:next no_unscoped_smb_create
                listing = try await create(treeId: treeId, path: path, directory: true)
            } catch SMBError.notADirectory {
                listing = nil
            }
            if let listing {
                try await deleteDirectory(listing: listing)
            } else {
                try await deleteTargetRecordingFailure(asDirectory: false)
            }
        } else if directory {
            // deleteChildren closes the listing before the directory itself is deleted.
            // swiftlint:disable:next no_unscoped_smb_create
            try await deleteDirectory(listing: try await create(treeId: treeId, path: path, directory: true))
        } else if depth == 0 {
            do {
                try await deleteTarget(asDirectory: false)
            } catch SMBError.fileIsADirectory {
                // deleteChildren closes the listing before the directory itself is deleted.
                // swiftlint:disable:next no_unscoped_smb_create
                try await deleteDirectory(listing: try await create(treeId: treeId, path: path, directory: true))
            } catch {
                try collector.recordItemFailure(error, path: path, continueOnError: continueOnError)
            }
        } else {
            try await deleteTargetRecordingFailure(asDirectory: false)
        }
        if failures == nil {
            try collector.throwIfNeeded()
        }
    }

    // `listShares` and `lookupSIDs` each open the named pipe, bind and transceive. Fold the steps when a third RPC (counted by
    // high-level methods) is added, in the shape of `withOpenedHandle` (issues 146, 151).
    func listShares(treeId: UInt32) async throws -> [SMBShareInfo] {
        return try await withOpenedHandle(on: self, treeId: treeId, request: .namedPipe(path: "srvsvc")) { opened in
            let bind = try DCERPC.encodeBind(callId: 1, abstractSyntax: SRVSVC.interfaceUUID, abstractVersion: SRVSVC.interfaceVersion)
            try await write(treeId: treeId, fileId: opened.fileId, data: bind)
            let bindAck = try await readNamedPipeChunk(treeId: treeId, fileId: opened.fileId, length: 4_280)
            try DCERPC.decodeBindAck(bindAck)

            let request = try DCERPC.encodeRequest(
                callId: 2,
                opnum: SRVSVC.netrShareEnumOpnum,
                stub: SRVSVC.encodeNetrShareEnumRequest()
            )
            let response = try await pipeTransceive(treeId: treeId, fileId: opened.fileId, input: request)
            let shares = try SRVSVC.decodeNetrShareEnumResponse(try DCERPC.decodeResponseStub(response))
            return shares
        }
    }

    /// Resolve SIDs to account names via the `lsarpc` pipe (MS-LSAT LsarLookupSids).
    /// Returned array matches `sids` positionally; unmapped SIDs are nil.
    func lookupSIDs(treeId: UInt32, sids: [String]) async throws -> [SMBResolvedSIDName?] {
        guard !sids.isEmpty else { return [] }
        return try await withOpenedHandle(on: self, treeId: treeId, request: .namedPipe(path: "lsarpc")) { opened in
            let bind = try DCERPC.encodeBind(callId: 1, abstractSyntax: LSARPC.interfaceUUID, abstractVersion: LSARPC.interfaceVersion)
            try await write(treeId: treeId, fileId: opened.fileId, data: bind)
            let bindAck = try await readNamedPipeChunk(treeId: treeId, fileId: opened.fileId, length: 4_280)
            try DCERPC.decodeBindAck(bindAck)

            let openRequest = try DCERPC.encodeRequest(
                callId: 2,
                opnum: LSARPC.opnumOpenPolicy2,
                stub: LSARPC.encodeOpenPolicy2Request()
            )
            let openResponse = try await pipeTransceive(treeId: treeId, fileId: opened.fileId, input: openRequest)
            let handle = try LSARPC.decodePolicyHandleResponse(
                try DCERPC.decodeResponseStub(openResponse),
                operation: "LsarOpenPolicy2"
            )

            var names: [SMBResolvedSIDName?] = []
            var callId: UInt32 = 3
            for start in stride(from: 0, to: sids.count, by: LSARPC.lookupSidsPerRequest) {
                let batch = Array(sids[start..<min(start + LSARPC.lookupSidsPerRequest, sids.count)])
                let lookupRequest = try DCERPC.encodeRequest(
                    callId: callId,
                    opnum: LSARPC.opnumLookupSids,
                    stub: try LSARPC.encodeLookupSidsRequest(handle: handle, sids: batch)
                )
                callId += 1
                let lookupResponse = try await pipeTransceive(treeId: treeId, fileId: opened.fileId, input: lookupRequest)
                let batchNames = try LSARPC.decodeLookupSidsResponse(try DCERPC.decodeResponseStub(lookupResponse))
                // Positional guarantee: pad if the server returned fewer entries than requested.
                names += batchNames.prefix(batch.count)
                names += Array(repeating: nil, count: max(0, batch.count - batchNames.count))
            }

            let closeRequest = try DCERPC.encodeRequest(
                callId: callId,
                opnum: LSARPC.opnumClose,
                stub: try LSARPC.encodeCloseRequest(handle: handle)
            )
            let wireWasLive = isWireLive
            do {
                _ = try await pipeTransceive(treeId: treeId, fileId: opened.fileId, input: closeRequest)
            } catch {
                // The names are already decoded. The server runs the policy handle down when the
                // pipe (the RPC association) closes below, so the lookup still returns them.
                warnRequestFailure(.lsarCloseFailed, error: error, wireWasLive: wireWasLive)
            }
            return names
        }
    }

    func dfsReferral(treeId: UInt32, path: String) async throws -> SMBDfsReferralResult {
        let input = SMB2DfsReferral.encodeRequestInput(path: path)
        let response = try await ioctl(
            treeId: treeId,
            fileId: Array(repeating: 0xff, count: 16),
            ctlCode: SMB2Ioctl.fsctlDfsGetReferrals,
            input: input,
            maxOutputResponse: 65_536,
            allowedStatuses: []
        )
        return try SMB2DfsReferral.decodeResponse(response.output)
    }

    func reparsePoint(treeId: UInt32, fileId: [UInt8]) async throws -> SMBReparsePoint {
        let response = try await ioctl(
            treeId: treeId,
            fileId: fileId,
            ctlCode: SMB2Ioctl.fsctlGetReparsePoint,
            input: [],
            maxOutputResponse: 16 * 1024,
            allowedStatuses: []
        )
        return try SMB2ReparsePoint.decode(response.output)
    }

    /// Only `installSymbolicLinkReparsePointForTesting` reaches this (the E2E fixture; issue 186 記録 5).
    func setSymbolicLinkReparsePoint(treeId: UInt32, fileId: [UInt8], target: String) async throws {
        _ = try await ioctl(
            treeId: treeId,
            fileId: fileId,
            ctlCode: SMB2Ioctl.fsctlSetReparsePoint,
            input: try SMB2ReparsePoint.encodeSymbolicLink(
                substituteName: target,
                printName: target,
                relative: true
            ),
            maxOutputResponse: 0,
            allowedStatuses: []
        )
    }
}

/// The server did not do the copy, and READ and WRITE may (issue 320).
private struct SMBServerSideCopyFallback: Error {
    /// The answers of a server without a server-side copy.
    static let notImplementedStatuses: Set<UInt32> = [
        SMB2Status.notSupported,
        SMB2Status.invalidDeviceRequest
    ]

    /// What a server that has the server-side copy did instead, for the warning; nil for `notImplementedStatuses`.
    var unexpectedRefusal: String?
    var error: Error?

    /// NOT_FOUND is about the resume key and not the file (MS-SMB2 3.3.5.15.6), and a server may ask for more access than
    /// the WRITE_DATA the destination is opened with. A full disk or quota, a session or a share that is gone fail a WRITE too.
    static func mayGetPast(_ error: SMBError) -> Bool {
        switch error {
        case .notFound, .accessDenied, .sharingViolation, .lockConflict, .endOfFile: true
        case let .unsupported(status, _): status != SMB2Status.quotaExceeded && SMBFailureKind(error) == .operationFailed
        default: false
        }
    }
}

private struct SMBCopyChunkLimitError: Error {
    var limits: SMB2CopyChunkLimits
}

private struct SMB2CopyChunkLimits {
    var maxChunks: UInt32 = SMB2CopyChunk.defaultMaxChunks
    var maxChunkSize: UInt32 = SMB2CopyChunk.defaultMaxChunkSize
    var maxTotalSize: UInt32 = SMB2CopyChunk.defaultMaxTotalSize

    init() {}

    /// Capped at the defaults: the server's numbers size the chunk array, and 0xffffffff one-byte chunks would allocate it
    /// until the process dies (issue 320).
    init?(output: [UInt8]) {
        guard let response = try? SMB2CopyChunk.decodeCopyChunkResponse(output),
              response.chunksWritten > 0, response.chunkBytesWritten > 0, response.totalBytesWritten > 0
        else { return nil }
        maxChunks = min(response.chunksWritten, SMB2CopyChunk.defaultMaxChunks)
        maxChunkSize = min(response.chunkBytesWritten, SMB2CopyChunk.defaultMaxChunkSize)
        maxTotalSize = min(response.totalBytesWritten, SMB2CopyChunk.defaultMaxTotalSize)
    }
}

/// Opens `request`, runs `body` with the open handle in the caller's isolation, and closes the handle whether `body`
/// returns or throws (issue 170). With `.reportingFailure`, a CLOSE that fails after `body` returned is thrown: use
/// it where the CLOSE finishes the operation (a delete-on-close, a directory that must exist).
func withOpenedHandle<T>(
    on session: SMBSession,
    treeId: UInt32,
    request: SMB2CreateRequest,
    closing: SMBOpenedHandleClosing = .bestEffort,
    isolation: isolated (any Actor)? = #isolation,
    _ body: (SMBOpenedHandle) async throws -> T
) async throws -> T {
    try await withOpenedHandle(on: session, treeId: treeId, closing: closing, isolation: isolation, opening: {
        // withOpenedHandle itself.
        // swiftlint:disable:next no_unscoped_smb_create
        try await session.openHandle(treeId: treeId, request: request)
    }, body)
}

/// ``withOpenedHandle(on:treeId:request:closing:isolation:_:)`` for a handle opened as `SMBSession.openForMetadata`
/// opens it: a path that is a directory is opened again as one.
func withOpenedHandle<T>(
    on session: SMBSession,
    treeId: UInt32,
    metadataOf path: String,
    closing: SMBOpenedHandleClosing = .bestEffort,
    isolation: isolated (any Actor)? = #isolation,
    _ body: (SMBOpenedHandle) async throws -> T
) async throws -> T {
    try await withOpenedHandle(on: session, treeId: treeId, closing: closing, isolation: isolation, opening: {
        // withOpenedHandle itself.
        // swiftlint:disable:next no_unscoped_smb_create
        try await session.openForMetadata(treeId: treeId, path: path)
    }, body)
}

/// ``withOpenedHandle(on:treeId:request:closing:isolation:_:)`` for a file that `body` reads from the start. `body` also gets the result of
/// the first READ, if that has been sent already (`SMBSession.openReadingStart`), and the call does not wait for the answer to the CLOSE.
func withOpenedHandle<T>(
    on session: SMBSession,
    treeId: UInt32,
    readingStartOf path: String,
    length: UInt64,
    isolation: isolated (any Actor)? = #isolation,
    _ body: (SMBOpenedHandle, Result<(data: [UInt8], requestedLength: UInt32), any Error>?) async throws -> T
) async throws -> T {
    var start: Result<(data: [UInt8], requestedLength: UInt32), any Error>?
    return try await withOpenedHandle(on: session, treeId: treeId, closing: .withoutWaiting, isolation: isolation, opening: {
        // withOpenedHandle itself.
        // swiftlint:disable:next no_unscoped_smb_create
        let opened = try await session.openReadingStart(treeId: treeId, path: path, length: length)
        start = opened.start
        return opened.handle
    }, { opened in
        try await body(opened, start)
    })
}

// A session has no limit on the handles it holds open at once. A call that waited for another handle to close could wait for ever: a copy
// holds two, a callback can open one more, and a watch keeps its own open. A server that has reached its own limit fails the CREATE, and the
// caller gets that status. Reconsider when one is reported (issue 067 D).
private func withOpenedHandle<T>(
    on session: SMBSession,
    treeId: UInt32,
    closing: SMBOpenedHandleClosing,
    isolation: isolated (any Actor)?,
    opening: () async throws -> SMBOpenedHandle,
    _ body: (SMBOpenedHandle) async throws -> T
) async throws -> T {
    let opened = try await opening()
    let result: T
    do {
        result = try await body(opened)
    } catch {
        switch closing {
        case .bestEffort, .reportingFailure:
            await session.bestEffortClose(treeId: treeId, fileId: opened.fileId)
        case .withoutWaiting:
            await session.closeWithoutWaiting(treeId: treeId, fileId: opened.fileId)
        }
        throw error
    }
    switch closing {
    case .bestEffort:
        await session.bestEffortClose(treeId: treeId, fileId: opened.fileId)
    case .reportingFailure:
        try await session.closeCreatedHandle(treeId: treeId, fileId: opened.fileId)
    case .withoutWaiting:
        await session.closeWithoutWaiting(treeId: treeId, fileId: opened.fileId)
    }
    return result
}
