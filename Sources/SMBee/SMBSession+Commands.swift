import Foundation

// The commands of SMBSession that `commandTransaction` is enough for, each with the functions that only wrap it, such as the
// listing that asks for page after page (issue 0326). In this file a direct use of the private state of the actor does not
// compile, so SMBClient.swift keeps the requests that need more: READ, WRITE, CHANGE_NOTIFY, CANCEL, VALIDATE_NEGOTIATE_INFO
// and the TREE_DISCONNECT of a cleanup have a private way to send, and TREE_CONNECT uses the state of the connection. An
// operation made of different commands belongs to SMBSession+Operations.swift; the READs of `pipeTransceive` only fetch the
// rest of its answer.
extension SMBSession {
    func create(treeId: UInt32, path: String, directory: Bool) async throws -> [UInt8] {
        // A CREATE wrapper: returns the handle.
        // swiftlint:disable:next no_unscoped_smb_create
        try await create(treeId: treeId, request: .read(path: path, directory: directory))
    }

    func create(treeId: UInt32, request: SMB2CreateRequest) async throws -> [UInt8] {
        // A CREATE wrapper: returns the handle.
        // swiftlint:disable:next no_unscoped_smb_create
        try await createOpenedFile(treeId: treeId, request: request).fileId
    }

    func createOpenedFile(
        treeId: UInt32,
        request: SMB2CreateRequest
    ) async throws -> (fileId: [UInt8], createAction: UInt32, stat: SMBFileStat) {
        let response = try await commandTransaction("CREATE") { messageId, sessionId in
            try SMB2Create.encodeRequest(
                messageId: messageId,
                sessionId: sessionId,
                treeId: treeId,
                request: request
            )
        }
        let opened = try SMB2Create.decodeOpenedFile(response)
        diagnostics.debugLogger.line("CREATE response FileId: \(SMBDebug.hex(opened.fileId)) CreateAction: \(opened.createAction)")
        return opened
    }

    /// - Note: `searchPattern` は MS-SMB2 の正式な機能だが、**SMBee 内部に利用者はいない**
    ///   (既定の `"*"` のみ)。canonical name 解決 (`directoryEntry(matching:)`) は当初
    ///   leaf を pattern に渡していたが、macOS 共有が要求表記をそのまま返して canonical を
    ///   隠すため、全列挙 + client 側照合へ切り替えた (obaket issue 505、2026-08-19 実測)。
    ///   server の pattern マッチ意味論に依存する新しい呼び出しを足す前に、その実測を思い出すこと。
    /// Takes a raw closure and does not mark its errors: a public entry goes through `enumerateDirectory` / `watchChanges`,
    /// whose `SMBDelivery` marks a caller's closure (issue 271).
    func queryDirectory(
        treeId: UInt32,
        fileId: [UInt8],
        searchPattern: String = "*",
        onUndecodableNames: @escaping SMBUndecodableNames.Handler,
        onEntry: @escaping @Sendable (SMBDirectoryEntry) async throws -> Void
    ) async throws {
        var restartScan = true
        var pageFingerprints = Set<[UInt8]>()
        while true {
            let page = try await queryDirectoryPage(
                treeId: treeId,
                fileId: fileId,
                restartScan: restartScan,
                searchPattern: searchPattern
            )
            restartScan = false
            guard let page else { return }
            // A page whose every name was refused is not the end of the listing.
            guard !page.entries.isEmpty || !page.undecodableNames.isEmpty else { return }
            guard pageFingerprints.insert(SMBDirectoryPageFingerprint.make(page)).inserted else {
                throw SMBCodecError.invalidValue("QUERY_DIRECTORY response made no progress")
            }
            warnUndecodableNames(page.undecodableNames, operation: "QUERY_DIRECTORY", outcome: "not listed")
            if !page.undecodableNames.isEmpty {
                try await onUndecodableNames(page.undecodableNames.count)
            }
            for entry in page.entries {
                try Task.checkCancellation()
                try await invokeAsyncUserCallback(label: "directory.onEntry") {
                    try await onEntry(entry)
                }
            }
        }
    }

    private func queryDirectoryPage(
        treeId: UInt32,
        fileId: [UInt8],
        restartScan: Bool,
        searchPattern: String = "*"
    ) async throws -> SMB2DirectoryPage? {
        try Task.checkCancellation()
        // Cap the output buffer by the granted credit window: requesting 256KiB with only
        // 1 granted credit would either be rejected by the server (CreditCharge too low)
        // or deadlock waiting for grants that never come. A smaller buffer just pages more.
        // MaxTransactSize caps it first: Samba refuses a larger buffer with INVALID_PARAMETER (issue 179).
        let outputBufferLength = await creditCappedLength(transactOutputLength(SMB2QueryDirectory.outputBufferSize))
        let response = try await commandTransaction("QUERY_DIRECTORY") { messageId, sessionId in
            try SMB2QueryDirectory.encodeRequest(
                messageId: messageId,
                sessionId: sessionId,
                treeId: treeId,
                fileId: fileId,
                restartScan: restartScan,
                outputBufferLength: outputBufferLength,
                searchPattern: searchPattern
            )
        }
        let header = try SMB2Header.decode(response)
        if header.status == SMB2Status.noMoreFiles || header.status == SMB2Status.noSuchFile {
            // noSuchFile は search pattern が 1 件もマッチしなかったときの標準応答
            // (Windows / Samba)。列挙としては「空」であってエラーではない。
            //
            // ⚠️ 本関数は pattern 指定の有無に関わらず全 QUERY_DIRECTORY 経路が共有する。
            // つまり既定の "*" を使う `list(path:)` / `withDirectoryStream` にも効き、
            // 空 directory に noSuchFile を返す server 実装では throw でなく空配列になる
            // (テスト: testListReturnsEmptyWhenServerReportsNoSuchFile)。
            return nil
        }
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "QUERY_DIRECTORY")
        try Task.checkCancellation()
        return try SMB2QueryDirectory.decodeResponse(response)
    }

    // Not thinned: a file with a broken name that keeps changing warns on every CHANGE_NOTIFY response (re-reading is a
    // read, so it does not loop). Thin it if that is reported (issue 195).
    /// Gives the count only: warnings never carry a remote path (docs/api-stability.md).
    nonisolated func warnUndecodableNames(_ names: [[UInt8]], operation: String, outcome: String) {
        guard !names.isEmpty else { return }
        diagnostics.warn(
            .entryNameUndecodable,
            "\(operation): \(SMBUndecodableNames.leftOutMessage(count: names.count)) (an unpaired surrogate or an odd length); \(outcome)"
        )
    }

    func queryInfo(treeId: UInt32, fileId: [UInt8]) async throws -> SMBFileStat {
        let response = try await commandTransaction("QUERY_INFO") { messageId, sessionId in
            try SMB2QueryInfo.encodeRequest(
                messageId: messageId,
                sessionId: sessionId,
                treeId: treeId,
                fileId: fileId,
                outputBufferLength: transactOutputLength(SMB2QueryInfo.defaultOutputBufferLength)
            )
        }
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "QUERY_INFO")
        return try await completedStat(
            treeId: treeId, fileId: fileId, created: SMB2QueryInfo.decodeNetworkOpenInformation(response)
        )
    }

    /// FILE_NETWORK_OPEN_INFORMATION (in a QUERY_INFO or a CREATE response, issue 202) has no reparse tag: a reparse
    /// point's is read with FileAttributeTagInformation.
    func completedStat(treeId: UInt32, fileId: [UInt8], created: SMBFileStat) async throws -> SMBFileStat {
        guard created.isReparsePoint else { return created }
        var stat = created
        stat.reparseTag = try await queryAttributeTagInfo(treeId: treeId, fileId: fileId).reparseTag
        return stat
    }

    private func queryAttributeTagInfo(treeId: UInt32, fileId: [UInt8]) async throws -> (attributes: UInt32, reparseTag: UInt32) {
        let response = try await commandTransaction("QUERY_INFO attribute tag") { messageId, sessionId in
            try SMB2QueryInfo.encodeRequest(
                messageId: messageId,
                sessionId: sessionId,
                treeId: treeId,
                fileId: fileId,
                fileInfoClass: SMB2QueryInfo.fileAttributeTagInformation,
                outputBufferLength: 8
            )
        }
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "QUERY_INFO")
        return try SMB2QueryInfo.decodeAttributeTagInformation(response)
    }

    func queryInternalIndexNumber(treeId: UInt32, fileId: [UInt8]) async throws -> UInt64 {
        let response = try await commandTransaction("QUERY_INFO internal") { messageId, sessionId in
            try SMB2QueryInfo.encodeRequest(
                messageId: messageId,
                sessionId: sessionId,
                treeId: treeId,
                fileId: fileId,
                fileInfoClass: SMB2QueryInfo.fileInternalInformation,
                outputBufferLength: 8
            )
        }
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "QUERY_INFO")
        return try SMB2QueryInfo.decodeInternalInformation(response)
    }

    func querySecurityInfo(treeId: UInt32, fileId: [UInt8]) async throws -> SMBSecurityInfo {
        let response = try await commandTransaction("QUERY_INFO security") { messageId, sessionId in
            try SMB2QueryInfo.encodeRequest(
                messageId: messageId,
                sessionId: sessionId,
                treeId: treeId,
                fileId: fileId,
                infoType: SMB2SecurityInformation.infoType,
                fileInfoClass: 0,
                outputBufferLength: transactOutputLength(SMB2QueryInfo.defaultOutputBufferLength),
                additionalInformation: SMB2SecurityInformation.owner | SMB2SecurityInformation.group | SMB2SecurityInformation.dacl
            )
        }
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "QUERY_INFO")
        return try SMB2QueryInfo.decodeSecurityInfo(response)
    }

    func volumeInfo(treeId: UInt32, fileId: [UInt8]) async throws -> SMBVolumeInfo {
        let fullSize = try await queryFilesystemFullSizeInfo(treeId: treeId, fileId: fileId)
        let attributes = try await queryFilesystemAttributeInfo(treeId: treeId, fileId: fileId)
        let volume = try await queryFilesystemVolumeInfo(treeId: treeId, fileId: fileId)
        return SMBVolumeInfo(
            totalBytes: fullSize.totalBytes,
            availableBytes: fullSize.availableBytes,
            filesystemName: attributes.filesystemName,
            volumeLabel: volume.volumeLabel,
            maxComponentLength: attributes.maxComponentLength,
            filesystemAttributes: attributes.filesystemAttributes,
            volumeSerialNumber: volume.volumeSerialNumber
        )
    }

    private func queryFilesystemFullSizeInfo(treeId: UInt32, fileId: [UInt8]) async throws -> (totalBytes: UInt64, availableBytes: UInt64) {
        let response = try await queryFilesystemInfo(treeId: treeId, fileId: fileId, fileInfoClass: SMB2QueryInfo.fileFsFullSizeInformation)
        return try SMB2QueryInfo.decodeFullSizeInformation(response)
    }

    private func queryFilesystemAttributeInfo(treeId: UInt32, fileId: [UInt8]) async throws -> (filesystemName: String, maxComponentLength: UInt32, filesystemAttributes: UInt32) {
        let response = try await queryFilesystemInfo(treeId: treeId, fileId: fileId, fileInfoClass: SMB2QueryInfo.fileFsAttributeInformation)
        return try SMB2QueryInfo.decodeAttributeInformation(response)
    }

    private func queryFilesystemVolumeInfo(treeId: UInt32, fileId: [UInt8]) async throws -> (volumeLabel: String, volumeSerialNumber: UInt32) {
        let response = try await queryFilesystemInfo(treeId: treeId, fileId: fileId, fileInfoClass: SMB2QueryInfo.fileFsVolumeInformation)
        return try SMB2QueryInfo.decodeVolumeInformation(response)
    }

    private func queryFilesystemInfo(treeId: UInt32, fileId: [UInt8], fileInfoClass: UInt8) async throws -> [UInt8] {
        let response = try await commandTransaction("QUERY_INFO") { messageId, sessionId in
            try SMB2QueryInfo.encodeRequest(
                messageId: messageId,
                sessionId: sessionId,
                treeId: treeId,
                fileId: fileId,
                infoType: SMB2QueryInfo.infoTypeFilesystem,
                fileInfoClass: fileInfoClass,
                outputBufferLength: transactOutputLength(SMB2QueryInfo.defaultOutputBufferLength)
            )
        }
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "QUERY_INFO")
        return response
    }

    /// `maxOutputResponse` is not capped by MaxTransactSize the way `transactOutputLength` caps QUERY_INFO: Samba with
    /// `smb2 max trans = 32768` answers a 64 KiB FSCTL_QUERY_ALLOCATED_RANGES (measured 2026-12-05; the DFS referral and the
    /// srvsvc pipe transceive at that limit are not measured), and a smaller cap
    /// makes long answers fail: BUFFER_OVERFLOW, which `dfsReferral` does not accept, or Samba's BUFFER_TOO_SMALL, which
    /// `queryAllocatedRanges` answers with more requests (issue 176). Revisit when a server that refuses it is measured (MS-SMB2 3.3.5.15 lets the server refuse; issue 179).
    func ioctl(
        treeId: UInt32,
        fileId: [UInt8],
        ctlCode: UInt32,
        input: [UInt8],
        maxOutputResponse: UInt32,
        allowedStatuses: Set<UInt32>
    ) async throws -> SMB2IoctlResponse {
        let response = try await commandTransaction("IOCTL") { messageId, sessionId in
            try SMB2Ioctl.encodeRequest(
                messageId: messageId,
                sessionId: sessionId,
                treeId: treeId,
                fileId: fileId,
                ctlCode: ctlCode,
                input: input,
                maxOutputResponse: maxOutputResponse
            )
        }
        return try SMB2Ioctl.decodeResponseWithStatus(response, allowedStatuses: allowedStatuses.union([SMB2Status.success]))
    }

    // The SMB session knows where a DCE/RPC response ends (`DCERPC.validateResponseFragments`): the named pipe read has no
    // other end marker. Moving the fragment loop next to the RPC callers is left until a third RPC is added (counted by the
    // high-level methods, now `listShares` and `lookupSIDs`), when the pipe steps would be shared anyway (issues 146, 151).
    func pipeTransceive(treeId: UInt32, fileId: [UInt8], input: [UInt8], maxOutputResponse: UInt32 = 65_536) async throws -> [UInt8] {
        // The response fragments are matched to this call id; an input without a DCE/RPC header is a caller bug, not
        // a reason to skip the check (issue 195 記録 8).
        let expectedCallId = try DCERPC.callId(input)
        let response = try await commandTransaction("IOCTL FSCTL_PIPE_TRANSCEIVE") { messageId, sessionId in
            try SMB2Ioctl.encodeRequest(
                messageId: messageId,
                sessionId: sessionId,
                treeId: treeId,
                fileId: fileId,
                ctlCode: SMB2Ioctl.fsctlPipeTransceive,
                input: input,
                maxOutputResponse: maxOutputResponse
            )
        }
        let decoded = try SMB2Ioctl.decodeResponseWithStatus(
            response,
            allowedStatuses: [SMB2Status.success, SMB2Status.bufferOverflow]
        )
        guard decoded.status == SMB2Status.success || decoded.status == SMB2Status.bufferOverflow else {
            throw SMBErrorMapper.map(status: decoded.status, operation: "IOCTL")
        }
        var output = decoded.output
        var fragmentCount = 1
        while !(try DCERPC.validateResponseFragments(output, expectedCallId: expectedCallId)) {
            try Task.checkCancellation()
            let chunk = try await readNamedPipeChunk(
                treeId: treeId,
                fileId: fileId,
                length: UInt64(negotiatedReadChunkSize())
            )
            guard !chunk.isEmpty else {
                throw SMBCodecError.invalidValue("short DCE/RPC pipe response")
            }
            fragmentCount += 1
            guard fragmentCount <= 256, output.count + chunk.count <= 16 * 1024 * 1024 else {
                throw SMBCodecError.invalidValue("DCE/RPC pipe response exceeds size limit")
            }
            output.append(contentsOf: chunk)
        }
        return output
    }

    func lock(treeId: UInt32, fileId: [UInt8], elements: [SMB2LockElement]) async throws {
        let waitsForConflictingLock = elements.contains { element in
            (element.flags & SMB2LockElement.unlock) == 0 &&
                (element.flags & SMB2LockElement.failImmediately) == 0
        }
        let timeoutPolicy: SMBRequestTimeoutPolicy = waitsForConflictingLock
            ? .excluded(.blockingLock)
            : .eligible
        let response = try await commandTransaction("LOCK", requestTimeoutPolicy: timeoutPolicy) { messageId, sessionId in
            try SMB2Lock.encodeRequest(
                messageId: messageId,
                sessionId: sessionId,
                treeId: treeId,
                fileId: fileId,
                elements: elements
            )
        }
        try SMB2Lock.decodeResponse(response)
    }

    /// The UNLOCK after a lock's body threw. A failure does not replace the body's error, and the CLOSE that follows
    /// releases the range anyway; it is a warning because the range stays locked until that CLOSE gets through.
    func bestEffortUnlock(treeId: UInt32, fileId: [UInt8], offset: UInt64, length: UInt64) async {
        let wireWasLive = isWireLive
        if let error = await unlockFailure(treeId: treeId, fileId: fileId, offset: offset, length: length) {
            warnRequestFailure(.unlockFailed, "file=\(SMBSessionDiagnostics.fileIdPrefix(fileId))", error: error, wireWasLive: wireWasLive)
        }
    }

    /// The UNLOCK after a lock's body returned. Its failure is the result: the UNLOCK goes to the open the lock was taken
    /// on, so it fails when the server dropped that open and its locks during the body (a TREE_DISCONNECT or LOGOFF from
    /// a `close()`, or a lost connection), and the caller must not read the body as having run under the lock (issue
    /// 209). A cancelled UNLOCK does not tell whether the lock held either, so the cancellation is the result.
    func unlockAfterLockedBody(treeId: UInt32, fileId: [UInt8], offset: UInt64, length: UInt64) async -> Error? {
        guard let error = await unlockFailure(treeId: treeId, fileId: fileId, offset: offset, length: length) else { return nil }
        if error is CancellationError { return error }
        return SMBError.cleanupFailed(resource: .file(treeId: treeId, fileId: fileId), underlying: "UNLOCK: " + smbReadableDescription(of: error))
    }

    private func unlockFailure(treeId: UInt32, fileId: [UInt8], offset: UInt64, length: UInt64) async -> Error? {
        do {
            try await lock(treeId: treeId, fileId: fileId, elements: [.unlock(offset: offset, length: length)])
            return nil
        } catch {
            return error
        }
    }

    func flush(treeId: UInt32, fileId: [UInt8]) async throws {
        let response = try await commandTransaction("FLUSH") { messageId, sessionId in
            try SMB2Flush.encodeRequest(messageId: messageId, sessionId: sessionId, treeId: treeId, fileId: fileId)
        }
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "FLUSH")
    }

    func rename(treeId: UInt32, fileId: [UInt8], newPath: String, replaceIfExists: Bool) async throws {
        let response = try await commandTransaction("SET_INFO rename") { messageId, sessionId in
            try SMB2SetInfo.encodeRenameRequest(
                messageId: messageId,
                sessionId: sessionId,
                treeId: treeId,
                fileId: fileId,
                newPath: newPath,
                replaceIfExists: replaceIfExists
            )
        }
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "SET_INFO rename")
    }

    func setDeletePending(treeId: UInt32, fileId: [UInt8]) async throws {
        let response = try await commandTransaction("SET_INFO disposition") { messageId, sessionId in
            try SMB2SetInfo.encodeDeletePendingRequest(
                messageId: messageId,
                sessionId: sessionId,
                treeId: treeId,
                fileId: fileId
            )
        }
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "SET_INFO disposition")
    }

    func setBasicInfo(treeId: UInt32, fileId: [UInt8], update: SMBFileMetadataUpdate) async throws {
        let response = try await commandTransaction("SET_INFO basic") { messageId, sessionId in
            try SMB2SetInfo.encodeBasicInfoRequest(
                messageId: messageId,
                sessionId: sessionId,
                treeId: treeId,
                fileId: fileId,
                update: update
            )
        }
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "SET_INFO basic")
    }

    func setSecurityInfo(
        treeId: UInt32,
        fileId: [UInt8],
        ownerSID: String?,
        groupSID: String?,
        dacl: [SMBAccessControlEntry]?,
        force: Bool
    ) async throws {
        let response = try await commandTransaction("SET_INFO security") { messageId, sessionId in
            try SMB2SetInfo.encodeSecurityDescriptorRequest(
                messageId: messageId,
                sessionId: sessionId,
                treeId: treeId,
                fileId: fileId,
                ownerSID: ownerSID,
                groupSID: groupSID,
                dacl: dacl,
                force: force
            )
        }
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "SET_INFO security")
    }

    func close(treeId: UInt32, fileId: [UInt8], requestIdentity: SMBRequestIdentity? = nil) async throws {
        let response = try await commandTransaction("CLOSE", cleanupFileId: fileId, requestIdentity: requestIdentity) { messageId, sessionId in
            try SMB2Close.encodeRequest(messageId: messageId, sessionId: sessionId, treeId: treeId, fileId: fileId)
        }
        let header = try SMB2Header.decode(response)
        diagnostics.wire("close_status", "file=\(SMBSessionDiagnostics.fileIdPrefix(fileId)) status=0x\(String(format: "%08x", header.status))")
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "CLOSE")
    }

    func closeCreatedHandle(treeId: UInt32, fileId: [UInt8]) async throws {
        try await close(treeId: treeId, fileId: fileId)
    }

    /// Cleanup path: do not inherit caller cancellation while trying to release a handle.
    func bestEffortClose(treeId: UInt32, fileId: [UInt8]) async {
        let task = Task.detached(executorPreference: sessionExecutor) { [self] in
            await closeWarningOfFailure(treeId: treeId, fileId: fileId)
        }
        await task.value
    }

    /// For a task that nobody cancels: a cancelled CLOSE leaves the handle open on the server.
    func closeWarningOfFailure(treeId: UInt32, fileId: [UInt8], requestIdentity: SMBRequestIdentity? = nil) async {
        sessionExecutor.recordExecutionContextForTesting(.cleanupCloseTask)
        let wireWasLive = isWireLive
        let started = SMBPerfLog.effectiveIsEnabled ? ContinuousClock.now : nil
        do {
            try await close(treeId: treeId, fileId: fileId, requestIdentity: requestIdentity)
        } catch {
            warnRequestFailure(.cleanupCloseFailed, "file=\(SMBSessionDiagnostics.fileIdPrefix(fileId))", error: error, wireWasLive: wireWasLive)
            if let started {
                let elapsed = SMBPerfLog.milliseconds(ContinuousClock.now - started)
                let timedOut = error is SMBTransportError && (error as? SMBTransportError) == .timedOut
                diagnostics.wire("cleanup_close_failed", "file=\(SMBSessionDiagnostics.fileIdPrefix(fileId)) elapsed_ms=\(elapsed) error=\(SMBSessionDiagnostics.describe(error)) timeout=\(timedOut)")
            }
        }
    }

    func treeDisconnect(treeId: UInt32) async throws {
        let response = try await commandTransaction("TREE_DISCONNECT") { messageId, sessionId in
            try SMB2TreeDisconnect.encodeRequest(messageId: messageId, sessionId: sessionId, treeId: treeId)
        }
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "TREE_DISCONNECT")
    }

    func logoff() async throws {
        let response = try await commandTransaction("LOGOFF") { messageId, sessionId in
            try SMB2Logoff.encodeRequest(messageId: messageId, sessionId: sessionId)
        }
        let header = try SMB2Header.decode(response)
        try SMBErrorMapper.throwIfFailure(status: header.status, operation: "LOGOFF")
    }

    func echo() async throws {
        let response = try await commandTransaction("ECHO") { messageId, sessionId in
            try SMB2Echo.encodeRequest(messageId: messageId, sessionId: sessionId)
        }
        try SMB2Echo.decodeResponse(response)
    }
}
