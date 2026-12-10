// Fixture for bin/ci/test-swiftlint-custom-rules (issue 239). Not compiled: no target includes this directory.
// The Sources-only rules must not report the same forms here.

import XCTest
@testable import SMBee // clean: no_testable_import_in_public_contract_tests

final class DirectSubclassFixtureTests: XCTestCase {} // expect: no_direct_xctestcase_subclass

final class InheritedFixtureTests: SMBeeTestCase { // clean: no_direct_xctestcase_subclass
    func testSleeperFixtures() async throws {
        try await ManualSMBSleeper().sleep(for: .seconds(1)) // expect: no_unfired_manual_sleeper_timeout
        try await sleeper.sleep(for: .seconds(1)) // clean: no_unfired_manual_sleeper_timeout
    }

    func testCancellableCloseFixtures() async {
        try? await close(treeId: treeId, fileId: fileId) // expect: no_cancellable_cleanup_close
        try? await self.close(treeId: treeId, fileId: fileId) // expect: no_cancellable_cleanup_close
        try? await closeCreatedHandle(treeId: treeId, fileId: fileId) // expect: no_cancellable_cleanup_close
        try? await session?.close(treeId: treeId, fileId: fileId) // expect: no_cancellable_cleanup_close
        // expect-next: no_cancellable_cleanup_close
        try? await session
            .close(treeId: treeId, fileId: fileId)
        try await close(treeId: treeId, fileId: fileId) // clean: no_cancellable_cleanup_close
        await bestEffortClose(treeId: treeId, fileId: fileId) // clean: no_cancellable_cleanup_close
        try? await handle.close() // clean: no_cancellable_cleanup_close
    }

    func testSourcesOnlyRulesDoNotApply(_ writer: inout ByteWriter, path: String) {
        let session = SMBSession(transport: transport) // clean: no_direct_smb_session_init
        _ = path.split(separator: "/") // clean: no_character_based_smb_path_separator
        writer.writeUInt16LE(UInt16(path.count)) // clean: no_trapping_uint16_length_cast
        try? work() // clean: unused_try_optional
        do { try work() } catch {} // clean: empty_catch_all
        FileHandle.standardError.write(Data()) // clean: smbcli_stderr_through_shared_writer
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: url) // clean: no_direct_replace_item_at
        defer { gate.release() }; addTeardownBlock { await session.closeTransport(cause: "fixture") } // clean: no_fire_and_forget_session_close
        _ = session
    }

    func testDebugFixtures() {
#if DEBUG // expect: no_debug_only_tests
#endif
#if !DEBUG // expect: no_debug_only_tests
#endif
#if SMBEE_DEBUG // clean: no_debug_only_tests
#endif
    }
}

private func unframed(_ bytes: [UInt8]) throws -> [[UInt8]] { [] } // expect: no_copied_test_wire_frame_builders
private static func makeNTLMChallengeMessage (targetInfo: [UInt8]) -> [UInt8] { [] } // expect: no_copied_test_wire_frame_builders
private func unframe(_ bytes: [UInt8]) throws -> [[UInt8]] { [] } // clean: no_copied_test_wire_frame_builders
let wireFrames = try SMBTestWire.framed([]) // clean: no_copied_test_wire_frame_builders
func framed<S: Sequence>(_ messages: S) -> [UInt8] { [] } // expect: no_copied_test_wire_frame_builders
func `unframed`(_ bytes: [UInt8]) -> [[UInt8]] { [] } // expect: no_copied_test_wire_frame_builders
// func framed(_ messages: [[UInt8]]) in a comment is not flagged. // clean: no_copied_test_wire_frame_builders
let wireNote = "func unframed(" // clean: no_copied_test_wire_frame_builders
