import XCTest
@testable import SMBee

final class SMBeeFacadeTests: SMBeeTestCase, SMBeeTestHelpers {
    func testCredentialProviderIsResolvedOnceWhenConnectingPersistentSession() async throws {
        let providerCredential = SMBCredential(
            username: "provider-user", password: "provider-pass", domain: "provider-domain"
        )
        let inbound = try framed([
            SMBTestWire.negotiateResponse(messageId: 0),
            SMBTestWire.sessionSetupChallengeResponse(messageId: 1, sessionId: 0x1122_3344_5566_7788),
            try SMBTestWire.sessionSetupSuccessResponse(messageId: 2),
            SMBTestWire.smb2TreeConnectResponse(treeId: 0x3344, shareType: 1, shareFlags: 0, capabilities: 0, maximalAccess: 0x001f_01ff),
            try SMBValidateNegotiateScript.responseTemplate(),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 4, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 5, treeId: 0)
        ])
        let transport = SMBValidateNegotiateScriptTransport(inbound: inbound, credential: providerCredential)
        let providerCalls = LockedCounter()

        let session = try await SMBClient.connect(
            host: "server",
            share: "share",
            credentialProvider: {
                providerCalls.increment()
                return providerCredential
            },
            makeTransport: { transport }
        )
        let retainsCredential = await session.retainsAuthenticationCredentialForTesting()
        XCTAssertFalse(retainsCredential)
        await session.close()

        XCTAssertEqual(providerCalls.value, 1)
        let requests = try unframed(transport.outbound)
        XCTAssertGreaterThanOrEqual(requests.count, 3)
        let type1 = try SPNEGO.unwrapNTLMToken(Array(requests[1][88..<requests[1].count]))
        XCTAssertEqual(String(bytes: try readSecurityBuffer(type1, at: 16), encoding: .utf8), "PROVIDER-DOMAIN")
    }

    func testCredentialProviderIsResolvedOnceForOneShotStat() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let providerCredential = SMBCredential(
            username: "one-shot-user", password: "one-shot-pass", domain: "one-shot-domain"
        )
        let inbound = try framed([
            SMBTestWire.negotiateResponse(messageId: 0),
            SMBTestWire.sessionSetupChallengeResponse(messageId: 1, sessionId: 0x1122_3344_5566_7788),
            try SMBTestWire.sessionSetupSuccessResponse(messageId: 2),
            SMBTestWire.smb2TreeConnectResponse(treeId: 0x3344, shareType: 1, shareFlags: 0, capabilities: 0, maximalAccess: 0x001f_01ff),
            try SMBValidateNegotiateScript.responseTemplate(),
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344, size: 7),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 7, treeId: 0)
        ])
        let transport = SMBValidateNegotiateScriptTransport(inbound: inbound, credential: providerCredential)
        let providerCalls = LockedCounter()

        let stat = try await SMBClient.stat(
            host: "server",
            share: "share",
            path: "known.txt",
            credentialProvider: {
                providerCalls.increment()
                return providerCredential
            },
            makeTransport: { transport }
        )

        XCTAssertEqual(stat.size, 7)
        XCTAssertEqual(providerCalls.value, 1)
        let requests = try unframed(transport.outbound)
        XCTAssertGreaterThanOrEqual(requests.count, 3)
        let type1 = try SPNEGO.unwrapNTLMToken(Array(requests[1][88..<requests[1].count]))
        XCTAssertEqual(String(bytes: try readSecurityBuffer(type1, at: 16), encoding: .utf8), "ONE-SHOT-DOMAIN")
    }

    func testSMBeeFacadeStatUsesTransportOverride() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344, size: 7),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 7, treeId: 0)
        ]))
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }

        let stat = try await SMBee.stat(
            host: "server",
            credential: SMBCredential(username: "user", password: "pass"),
            share: "share",
            path: "known.txt"
        )

        XCTAssertEqual(stat.size, 7)
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 9)
    }

    func testSMBeeFacadeCredentialProviderReadUsesTransportOverride() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let providerCredential = SMBCredential(username: "provider-user", password: "provider-pass")
        let transport = SMBValidateNegotiateScriptTransport(
            inbound: try framed(authenticatedTreeResponses(credential: providerCredential) + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344, size: 5),
            smb2ReadResponse(Array("hello".utf8), messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
            ]),
            credential: providerCredential
        )
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }
        let providerCalls = LockedCounter()

        let data = try await SMBee.read(
            host: "server",
            credentialProvider: {
                providerCalls.increment()
                return providerCredential
            },
            share: "share",
            path: "hello.txt"
        )

        XCTAssertEqual(data, Array("hello".utf8))
        XCTAssertEqual(providerCalls.value, 1)
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 10)
    }

    func testSMBeeFacadeListStreamsDirectoryEntriesUsingTransportOverride() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "a.txt", isDirectory: false, fileSize: 1, nextOffset: 0)
            ], messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]))
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }

        let entries = try await SMBee.list(
            host: "server",
            credential: SMBCredential(username: "user", password: "pass"),
            share: "share",
            path: ""
        )

        XCTAssertEqual(entries, [SMBDirectoryEntry(name: "a.txt", fileSize: 1, isDirectory: false, attributes: 0x80)])
    }

    func testWatchAutoReconnectResubscribesAfterReconnectableFailureAndEmitsOverflow() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        // Transport #1: auth + tree + CREATE for the watch, then the CHANGE_NOTIFY receives
        // STATUS_NETWORK_NAME_DELETED, triggering reconnect through a deterministic server error.
        // Transport #2: fresh auth + tree + CREATE + a real ADDED notification.
        // Transport #2 parks after delivering the notification (rather than draining) so the
        // resubscribed watch stays blocked on its next long-poll until the test cancels,
        // instead of looping into another reconnect.
        let secondTransport = ControlledReceiveTransport()
        secondTransport.enqueueInbound(try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
            smb2ChangeNotifyResponse(
                entries: [makeFileNotifyEntry(action: 1, name: "created.txt", nextOffset: 0)],
                messageId: 5,
                treeId: 0x3344
            )
        ]))
        let factory = TransportFactorySequence([
            SMBValidateNegotiateScriptTransport(
                inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
                    smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
                    smb2StatusResponse(
                        status: SMB2Status.networkNameDeleted,
                        command: SMB2Commands.changeNotify,
                        messageId: 5,
                        treeId: 0x3344
                    ),
                    smb2StatusResponse(
                        status: SMB2Status.success,
                        command: SMB2Commands.close,
                        messageId: 6,
                        treeId: 0x3344
                    )
                ]),
                blockWhenDrained: false
            ),
            secondTransport
        ])
        SMBTransportTestOverride.factory = factory.make
        defer { SMBTransportTestOverride.factory = nil }

        let session = try await SMBee.connect(host: "server", credential: .anonymous, share: "share")
        let events = ChangeNotifyEventAccumulator()
        let changeReceived = SMBContinuationCountBarrier()
        let changeReceivedClock = ManualSMBSleeper()
        let overflowReceived = SMBContinuationCountBarrier()
        let overflowReceivedClock = ManualSMBSleeper()
        let watcher = Task {
            try await session.withChangeNotifications(path: "dir", autoReconnect: true) { event in
                await events.record(event)
                switch event {
                case .overflow:
                    // Reconnected, but not yet watching: this is a rescan request, not a readiness signal (issue 275).
                    let sent = try SMBTestWire.commands(secondTransport.outbound)
                    XCTAssertTrue(sent.contains(SMB2Commands.treeConnect))
                    XCTAssertFalse(sent.contains(SMB2Commands.create))
                    XCTAssertFalse(sent.contains(SMB2Commands.changeNotify))
                    overflowReceived.signal()
                case .changes(let changes) where changes.contains(where: { $0.name == "created.txt" }):
                    changeReceived.signal()
                default:
                    break
                }
            }
        }

        try await smbIssue102AwaitWithTimeout("watch reconnect overflow event") {
            try await overflowReceived.waitForCount(
                1,
                timeout: .seconds(1),
                sleeper: { try await overflowReceivedClock.sleep(for: $0) }
            )
        }
        try await smbIssue102AwaitWithTimeout("watch reconnect change event") {
            try await changeReceived.waitForCount(
                1,
                timeout: .seconds(1),
                sleeper: { try await changeReceivedClock.sleep(for: $0) }
            )
        }
        watcher.cancel()
        let wireSession = await session.wireSessionForTesting()
        await wireSession.closeTransportAndWait(cause: "test_watch_reconnect_cancel")
        do {
            try await smbIssue102AwaitWithTimeout("watcher cancellation completes") { try await watcher.value }
        } catch is CancellationError {
            // Cancelling the watch must release its blocked transport receive.
        }

        let sawAdded = await events.containsChange(named: "created.txt")
        XCTAssertTrue(sawAdded, "expected the ADDED notification after reconnect")
        // Reconnect built a second transport, and an overflow was emitted before resubscribe.
        XCTAssertEqual(factory.makeCount, 2)
        let sawOverflow = await events.sawOverflow
        XCTAssertTrue(sawOverflow, "expected an overflow (full rescan) signal after reconnect")
    }

    func testWatchAutoReconnectResubscribesAfterTransportDisconnect() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let firstTransport = ControlledReceiveTransport()
        firstTransport.enqueueInbound(try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344)
        ]))
        let secondTransport = ControlledReceiveTransport()
        secondTransport.enqueueInbound(try framed(authenticatedTreeResponses(credential: .anonymous) + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
            smb2ChangeNotifyResponse(
                entries: [makeFileNotifyEntry(action: 1, name: "after-disconnect.txt", nextOffset: 0)],
                messageId: 5,
                treeId: 0x3344
            )
        ]))
        let factory = TransportFactorySequence([firstTransport, secondTransport])
        SMBTransportTestOverride.factory = factory.make
        defer { SMBTransportTestOverride.factory = nil }

        let session = try await SMBee.connect(host: "server", credential: .anonymous, share: "share")
        let events = ChangeNotifyEventAccumulator()
        let changeReceived = SMBContinuationCountBarrier()
        let changeReceivedClock = ManualSMBSleeper()
        let overflowReceived = SMBContinuationCountBarrier()
        let overflowReceivedClock = ManualSMBSleeper()
        let watcher = Task {
            try await session.withChangeNotifications(path: "dir", autoReconnect: true) { event in
                await events.record(event)
                switch event {
                case .overflow:
                    overflowReceived.signal()
                case .changes(let changes) where changes.contains(where: { $0.name == "after-disconnect.txt" }):
                    changeReceived.signal()
                default:
                    break
                }
            }
        }

        try await smbIssue102AwaitWithTimeout("first watch sends CHANGE_NOTIFY") {
            try await firstTransport.waitForOutboundFrameCount(
                atLeast: 6,
                timeout: .seconds(60),
                sleeper: { try await Task.sleep(for: $0) }
            )
        }
        try await smbIssue102AwaitWithTimeout("first CHANGE_NOTIFY receive is blocked") {
            try await firstTransport.waitUntilReceiveIsBlocked(
                timeout: .seconds(60),
                sleeper: { try await Task.sleep(for: $0) }
            )
        }
        firstTransport.finishInput()

        try await smbIssue102AwaitWithTimeout("watch emits overflow after transport reconnect and before resubscription") {
            try await overflowReceived.waitForCount(
                1,
                timeout: .seconds(60),
                sleeper: { try await overflowReceivedClock.sleep(for: $0) }
            )
        }
        try await smbIssue102AwaitWithTimeout("watch receives a real change after transport reconnect") {
            try await changeReceived.waitForCount(
                1,
                timeout: .seconds(60),
                sleeper: { try await changeReceivedClock.sleep(for: $0) }
            )
        }

        watcher.cancel()
        let wireSession = await session.wireSessionForTesting()
        await wireSession.closeTransportAndWait(cause: "test_watch_transport_disconnect_reconnect_cancel")
        do {
            try await smbIssue102AwaitWithTimeout("transport-disconnected watcher cancellation completes") {
                try await watcher.value
            }
        } catch is CancellationError {
            // Cancelling the watch releases its blocked receive on the replacement transport.
        }

        XCTAssertEqual(factory.makeCount, 2, "transport EOF must construct one replacement transport")
        try await smbIssue102AwaitWithTimeout("replacement transport sends its CHANGE_NOTIFY request") {
            try await secondTransport.waitForOutboundFrameCount(
                atLeast: 6,
                timeout: .seconds(60),
                sleeper: { try await Task.sleep(for: $0) }
            )
        }
        let sawAdded = await events.containsChange(named: "after-disconnect.txt")
        XCTAssertTrue(sawAdded, "expected the ADDED notification after the transport reconnect")
        let sawOverflow = await events.sawOverflow
        XCTAssertTrue(sawOverflow, "expected a full-rescan overflow event after transport EOF")
    }

    func testSMBeeFacadeMutatingOperationsUseTransportOverride() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let factory = TransportFactorySequence([
            SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
                smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 5, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 6, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 7, treeId: 0)
            ])),
            SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
                smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
                smb2WriteResponse(count: 3, messageId: 5, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.flush, messageId: 6, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
            ])),
            SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
                smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.setInfo, messageId: 5, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
            ])),
            SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
                smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 5, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 6, treeId: 0x3344),
                smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 7, treeId: 0)
            ]))
        ])
        SMBTransportTestOverride.factory = factory.make
        defer { SMBTransportTestOverride.factory = nil }

        try await SMBee.makeDirectory(host: "server", credential: .anonymous, share: "share", path: "new")
        try await SMBee.upload(host: "server", credential: .anonymous, share: "share", path: "file.txt", data: Array("hey".utf8))
        try await SMBee.rename(host: "server", credentialProvider: { .anonymous }, share: "share", fromPath: "old.txt", toPath: "new.txt")
        try await SMBee.delete(host: "server", credentialProvider: { .anonymous }, share: "share", path: "new.txt")

        XCTAssertEqual(factory.makeCount, 4)
    }

    func testSMBeeFacadeConnectUsesTransportOverrideAndTeardown() async throws {
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 4, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 5, treeId: 0)
        ]))
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }

        let session = try await SMBee.connect(
            host: "server",
            credential: SMBCredential(username: "user", password: "pass"),
            share: "share"
        )
        await session.close()

        // Handshake + VALIDATE_NEGOTIATE_INFO + best-effort teardown.
        XCTAssertEqual(try unframed(transport.outbound).count, 7)
    }

    func testSMBeeFacadeEchoUsesTransportOverrideAndTeardown() async throws {
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2EchoResponse(messageId: 4),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 6, treeId: 0)
        ]))
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }

        try await SMBee.echo(
            host: "server",
            credential: SMBCredential(username: "user", password: "pass"),
            share: "share"
        )

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 8)
        // Post-auth requests are signed in this plaintext SMB 3.0.2 fixture.
    }

    func testSMBeeFacadeReadlinkUsesTransportOverrideAndTeardown() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
            smb2IoctlResponse(
                output: reparseSymlinkBuffer(substituteName: "\\??\\C:\\target.txt", printName: "target.txt"),
                status: SMB2Status.success,
                messageId: 5,
                treeId: 0x3344,
                fileId: fileId,
                ctlCode: SMB2Ioctl.fsctlGetReparsePoint
            ),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]))
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }

        let reparsePoint = try await SMBee.readlink(
            host: "server",
            credential: SMBCredential(username: "user", password: "pass"),
            share: "share",
            path: "link"
        )

        XCTAssertEqual(reparsePoint.kind, .symlink)
        XCTAssertEqual(reparsePoint.substituteName, "\\??\\C:\\target.txt")
        XCTAssertEqual(reparsePoint.printName, "target.txt")
        XCTAssertEqual(try unframed(transport.outbound).count, 10)
    }

    func testSMBeeFacadeWithDirectoryStreamUsesTransportOverride() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
            smb2QueryDirectoryResponse(entries: [
                SMBTestWire.makeDirectoryEntry(name: "a.txt", isDirectory: false, fileSize: 1, nextOffset: 0)
            ], messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]))
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }

        let collector = TestDirectoryEntryCollector()
        try await SMBee.withDirectoryStream(
            host: "server",
            credential: SMBCredential(username: "user", password: "pass"),
            share: "share",
            path: ""
        ) { entry in
            collector.append(entry)
        }

        XCTAssertEqual(collector.entries.map(\.name), ["a.txt"])
    }

    func testSMBeeFacadeVolumeInfoUsesTransportOverride() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")

        var fullSize = SMBByteWriter()
        fullSize.writeUInt64LE(1000)  // TotalAllocationUnits
        fullSize.writeUInt64LE(400)   // CallerAvailableAllocationUnits
        fullSize.writeUInt64LE(400)   // ActualAvailableAllocationUnits
        fullSize.writeUInt32LE(2)     // SectorsPerAllocationUnit
        fullSize.writeUInt32LE(512)   // BytesPerSector

        var attribute = SMBByteWriter()
        attribute.writeUInt32LE(0)    // FileSystemAttributes
        attribute.writeUInt32LE(255)  // MaximumComponentNameLength
        let fsName = NTLM.utf16le("NTFS")
        attribute.writeUInt32LE(UInt32(fsName.count))
        attribute.writeBytes(fsName)

        var volume = SMBByteWriter()
        volume.writeUInt64LE(0)             // VolumeCreationTime
        volume.writeUInt32LE(0x1234_5678)   // VolumeSerialNumber
        let label = NTLM.utf16le("VOL")
        volume.writeUInt32LE(UInt32(label.count))
        volume.writeUInt8(0)                // SupportsObjects
        volume.writeUInt8(0)                // Reserved
        volume.writeBytes(label)

        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
            smb2QueryInfoResponse(payload: fullSize.bytes, messageId: 5),
            smb2QueryInfoResponse(payload: attribute.bytes, messageId: 6),
            smb2QueryInfoResponse(payload: volume.bytes, messageId: 7),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 9, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 10, treeId: 0)
        ]))
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }

        let info = try await SMBee.volumeInfo(
            host: "server",
            credential: SMBCredential(username: "user", password: "pass"),
            share: "share"
        )

        XCTAssertEqual(info.totalBytes, 1000 * 2 * 512)
        XCTAssertEqual(info.availableBytes, 400 * 2 * 512)
        XCTAssertEqual(info.filesystemName, "NTFS")
        XCTAssertEqual(info.volumeLabel, "VOL")
    }

    func testSMBeeFacadeUpdateMetadataUsesTransportOverride() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.setInfo, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]))
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }

        try await SMBee.updateMetadata(
            host: "server",
            credential: SMBCredential(username: "user", password: "pass"),
            share: "share",
            path: "file.txt",
            update: SMBFileMetadataUpdate(attributes: 0x20)
        )

        // NEGOTIATE + SESSION_SETUP x2 + TREE_CONNECT + VNI + CREATE + SET_INFO + CLOSE + teardown x2.
        // The count also covers the signed VNI request in this SMB 3.0.2 fixture.
        XCTAssertEqual(try unframed(transport.outbound).count, 10)
    }

    func testSMBeeFacadeSecurityInfoUsesTransportOverride() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let owner = sidBytes(authority: 5, subAuthorities: [32, 544])
        let group = sidBytes(authority: 5, subAuthorities: [32, 545])
        let everyone = sidBytes(authority: 1, subAuthorities: [0])
        let ace = aceBytes(type: 0, flags: 0, accessMask: 0x001f_01ff, sid: everyone)
        var acl = Array(repeating: UInt8(0), count: 8)
        acl[0] = 2  // AclRevision
    writeUInt16LE(UInt16(8 + ace.count), to: &acl, at: 2)  // AclSize
        writeUInt16LE(1, to: &acl, at: 4)  // AceCount
        acl.append(contentsOf: ace)

        let ownerOffset = 20  // self-relative SECURITY_DESCRIPTOR header size
        let groupOffset = ownerOffset + owner.count
        let daclOffset = groupOffset + group.count
        var sd = SMBByteWriter()
        sd.writeUInt8(1)          // Revision
        sd.writeUInt8(0)          // Sbz1
        sd.writeUInt16LE(0x8004)  // Control: SELF_RELATIVE | DACL_PRESENT
        sd.writeUInt32LE(UInt32(ownerOffset))
        sd.writeUInt32LE(UInt32(groupOffset))
        sd.writeUInt32LE(0)       // OffsetSacl
        sd.writeUInt32LE(UInt32(daclOffset))
        sd.writeBytes(owner)
        sd.writeBytes(group)
        sd.writeBytes(acl)

        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
            smb2QueryInfoResponse(payload: sd.bytes, messageId: 5),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]))
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }

        let info = try await SMBee.securityInfo(
            host: "server",
            credential: SMBCredential(username: "user", password: "pass"),
            share: "share",
            path: "file.txt"
        )

        XCTAssertEqual(info.ownerSID, "S-1-5-32-544")
        XCTAssertEqual(info.groupSID, "S-1-5-32-545")
        XCTAssertEqual(info.dacl?.count, 1)
    }
}
