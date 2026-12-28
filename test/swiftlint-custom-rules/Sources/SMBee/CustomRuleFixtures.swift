// Fixture for bin/ci/test-swiftlint-custom-rules (issue 239). Not compiled: no target includes this directory.
// `// expect: <rule>` marks a line the rule must report; `// clean: <rule>` marks a nearby form it must not report.

func pathSeparatorFixtures(_ path: String) {
    _ = path.split(separator: "/") // expect: no_character_based_smb_path_separator
    _ = path.contains("\\") // expect: no_character_based_smb_path_separator
    _ = path.firstIndex(of: "/") // expect: no_character_based_smb_path_separator
    _ = path.components(separatedBy: "/") // expect: no_character_based_smb_path_separator
    _ = path.split { $0 == "\\" } // expect: no_character_based_smb_path_separator
    _ = path.hasPrefix("/") // expect: no_character_based_smb_path_separator
    _ = path.replacingOccurrences(of: "\\", with: "/") // expect: no_character_based_smb_path_separator
    _ = path.split(separator: ",") // clean: no_character_based_smb_path_separator
    _ = path.contains("a") // clean: no_character_based_smb_path_separator
}

func uint16LengthFixtures(_ writer: inout ByteWriter, name: [UInt8], bufferSize: Int) throws {
    writer.writeUInt16LE(UInt16(name.count)) // expect: no_trapping_uint16_length_cast
    writer.writeUInt16LE(UInt16(bufferSize)) // expect: no_trapping_uint16_length_cast
    try writer.writeUInt16LE(count: name.count, of: "name") // clean: no_trapping_uint16_length_cast
    writer.writeUInt16LE(UInt16(42)) // clean: no_trapping_uint16_length_cast
}

func sessionInitFixtures() async throws {
    let first = SMBSession(transport: transport) // expect: no_direct_smb_session_init
    let second = SMBSession.init(transport: transport) // expect: no_direct_smb_session_init
    let third: SMBSession = .init(transport: transport) // expect: no_direct_smb_session_init
    let fourth = try await SMBClient.makeSession(host: host) // clean: no_direct_smb_session_init
    let factory = SMBSessionFactory(host: host) // clean: no_direct_smb_session_init
    _ = (first, second, third, fourth, factory)
}

func fireAndForgetFixtures(_ session: SMBSession) async {
    defer { Task { await session.close() } } // expect: no_fire_and_forget_session_close
    defer { Task.detached { await session.closeTransport(cause: "x") } } // expect: no_fire_and_forget_session_close
    defer { Task(priority: .utility) { await session.close() } } // expect: no_fire_and_forget_session_close
    defer { Task<Void, Never> { await session.close() } } // expect: no_fire_and_forget_session_close
    defer { // expect: no_fire_and_forget_session_close
        gate.release()
        Task {
            try? await SMBee.delete(path: path) // expect: unused_try_optional
        }
    }
    await session.close() // clean: no_fire_and_forget_session_close
    let detached = Task { await session.close() } // clean: no_fire_and_forget_session_close
    defer { gate.release() }; let later = Task { await session.close() } // clean: no_fire_and_forget_session_close
    _ = (detached, later)
}

func unusedTryOptionalFixtures(_ handle: FileHandle) throws {
    try? work() // expect: unused_try_optional
    _ = try? work() // expect: unused_try_optional
    defer { try? handle.close() } // expect: unused_try_optional
    let kept = try? work() // clean: unused_try_optional
    let text = "try? work()" // clean: unused_try_optional
    // A comment that mentions try? work() // clean: unused_try_optional
    _ = (kept, text)
}

func fileHandleFixtures(_ url: URL) throws {
    let closedLater = try FileHandle(forReadingFrom: url) // expect: file_handle_closed_by_defer
    _ = try closedLater.read(upToCount: 1)
    try closedLater.close()
    let writing = try FileHandle(forWritingTo: url) // expect: file_handle_closed_by_defer

    defer { smbCloseLater(writing) }
    let reading = try FileHandle(forReadingFrom: url) // clean: file_handle_closed_by_defer
    defer { smbCloseIgnoringFailure(reading) }
    // FileHandle(forReadingFrom: url) is only named in this comment.
}

func emptyCatchFixtures() {
    do { try work() } catch {} // expect: empty_catch_all
    do { try work() } catch let failure {} // expect: empty_catch_all
    do { try work() } catch _ {} // expect: empty_catch_all
    do { try work() } catch SMBError.nameCollision {} // clean: empty_catch_all
    do { try work() } catch { report(error) } // clean: empty_catch_all
}

func replaceItemFixtures(_ fileManager: FileManager, destination: URL, source: URL) throws {
    _ = try fileManager.replaceItemAt(destination, withItemAt: source) // expect: no_direct_replace_item_at
    try smbReplaceItem(at: destination, with: source, fileManager: fileManager, cleanup: cleanup) // clean: no_direct_replace_item_at
    // fileManager.replaceItemAt(destination, withItemAt: source) is only named in this comment.
}

func unscopedCreateFixtures(_ session: SMBSession, treeId: UInt32) async throws {
    let fileId = try await session.create(treeId: treeId, request: .sparse(path: "a")) // expect: no_unscoped_smb_create
    _ = try await create(treeId: treeId, path: "a", directory: true) // expect: no_unscoped_smb_create
    _ = try await session.createOpenedFile(treeId: treeId, request: .sparse(path: "a")) // expect: no_unscoped_smb_create
    _ = try await self.openHandle(treeId: treeId, request: .sparse(path: "a")) // expect: no_unscoped_smb_create
    _ = try await openForMetadata(treeId: treeId, path: "a") // expect: no_unscoped_smb_create
    _ = try await session.openReadingStart(treeId: treeId, path: "a", length: 1) // expect: no_unscoped_smb_create
    _ = try await session.openUploadTarget(treeId: treeId, path: "a", opening) // clean: no_unscoped_smb_create
    // expect-next: no_unscoped_smb_create
    _ = try await session.create(
        treeId: treeId,
        request: .sparse(path: "a")
    )
    try await withOpenedHandle(on: session, treeId: treeId, request: .sparse(path: "a")) { _ in } // clean: no_unscoped_smb_create
    _ = try await session.createDirectory(treeId: treeId) // clean: no_unscoped_smb_create
    _ = "create(treeId: 1)" // clean: no_unscoped_smb_create
    // session.create(treeId: treeId, request: request) is only named in this comment.
    _ = fileId
}

func create(treeId: UInt32, path: String, directory: Bool) async throws -> [UInt8] { [] } // clean: no_unscoped_smb_create

func commandTransactionFixtures(_ session: SMBSession) async throws {
    _ = try await session.commandTransaction("CLOSE") { _, _ in [] } // expect: no_command_transaction_outside_commands
    _ = try await commandTransaction("CREATE", cleanupFileId: nil) { _, _ in [] } // expect: no_command_transaction_outside_commands
    _ = "commandTransaction(" // clean: no_command_transaction_outside_commands
    // session.commandTransaction("CLOSE") is only named in this comment.
}

func commandTransaction(_ name: String) {} // clean: no_command_transaction_outside_commands

func continuationFixtures() async throws {
    await withCheckedContinuation { continuation in // expect: continuation_closure_without_resume
        waiters.append(continuation)
    }
    let value = try await withCheckedThrowingContinuation { continuation in // expect: continuation_closure_without_resume
        if isPending {
            waiters.append(continuation)
        }
    }
    _ = await withUnsafeContinuation { (continuation: UnsafeContinuation<Void, Never>) in // expect: continuation_closure_without_resume
        waiters.append(continuation)
    }
    await withCheckedContinuation { continuation in // clean: continuation_closure_without_resume
        if isPending {
            waiters.append(continuation)
        } else {
            continuation.resume()
        }
    }
    await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in // clean: continuation_closure_without_resume
            guard isPending else { return continuation.resume() }
            waiters.append(continuation)
        }
    } onCancel: {
        cancelWaiters()
    }
    // withCheckedContinuation { continuation in // clean: continuation_closure_without_resume
    // }
    waiters.first?.resume()
    _ = value
}
