import Foundation
import XCTest
@testable import SMBee

final class SMBWireTraceRedactionTests: SMBeeTestCase, SMBeeTestHelpers {
    func testHexSummaryCapsLargeDebugPayloads() {
        let bytes = (0..<80).map(UInt8.init)

        XCTAssertEqual(
            SMBDebug.hexSummary(bytes),
            "000102030405060708090a0b0c0d0e0f" +
                "101112131415161718191a1b1c1d1e1f" +
                "202122232425262728292a2b2c2d2e2f" +
                "303132333435363738393a3b3c3d3e3f" +
                "... totalBytes=80"
        )
    }

    func testPacketSummaryRedactsUnlessWireTraceIsEnabled() {
        let bytes = (0..<4).map(UInt8.init)

        XCTAssertEqual(
            SMBDebug.packetSummary(
                bytes,
                traceWire: false,
                traceWireFull: true,
                provenance: .plaintext,
                encryptedSession: true
            ),
            "<redacted; set SMBEE_TRACE_WIRE=1 to dump raw packet hex>"
        )
        XCTAssertEqual(
            SMBDebug.packetSummary(
                bytes,
                traceWire: true,
                traceWireFull: true,
                provenance: .plaintext,
                encryptedSession: true
            ),
            "<redacted; encrypted session plaintext>"
        )
        XCTAssertEqual(
            SMBDebug.packetSummary(
                bytes,
                traceWire: true,
                traceWireFull: true,
                provenance: .ciphertext,
                encryptedSession: true
            ),
            "00010203"
        )
        XCTAssertEqual(
            SMBDebug.packetSummary(
                bytes,
                traceWire: true,
                traceWireFull: true,
                provenance: .plaintext,
                encryptedSession: false
            ),
            "00010203"
        )
    }

    // An NTLMv2 response lets its reader guess the password offline, and no encryption key exists yet to redact it.
    func testTheLogonIsNotWrittenToTheWireTrace() async throws {
        let transport = InMemoryTransport(inbound: try framed([
            SMBTestWire.negotiateResponse(messageId: 0),
            SMBTestWire.sessionSetupChallengeResponse(messageId: 1, sessionId: 0x1122_3344_5566_7788),
            smb2StatusResponse(status: SMB2Status.logonFailure, command: SMB2Commands.sessionSetup, messageId: 2, treeId: 0)
        ]))
        let capture = SMBTraceLogCapture()
        let session = SMBSession(
            host: "test",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            debugLogger: SMBSessionDebugLogger(
                configuration: SMBSessionDebugConfiguration(enabled: true, traceWire: true, traceWireFull: true),
                sink: { capture.append($0) }
            )
        )

        do {
            try await session.connect()
            XCTFail("expected the logon to be refused")
        } catch SMBError.logonFailure {
        }
        await session.closeTransport(cause: "logon_wire_trace_test")

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 3)
        let negotiate = try XCTUnwrap(requests.first)
        let logon = try XCTUnwrap(testNTLMAuthenticateMessage(sessionSetupRequest: try XCTUnwrap(requests.last)))
        let trace = capture.messages.joined(separator: "\n")
        XCTAssertTrue(trace.contains(SMBDebug.hex(negotiate)), "the trace must be on")
        XCTAssertFalse(trace.contains(SMBDebug.hex(logon)))
    }

    func testEncryptedSessionWireTraceRedactsWriteAndDecryptedReadPayloads() async throws {
        let sentinel = Array("SMBEE_TRACE_SECRET_SENTINEL_19".utf8)
        let sentinelHex = SMBDebug.hex(sentinel)
        let encryptionKey = Array(repeating: UInt8(0x5a), count: 16)
        let encryptedSessionId: UInt64 = 0x8877_6655_4433_2211
        let encryptedWriteResponse = try smb3CCMTransform(
            smb2WriteResponse(count: sentinel.count, messageId: 0, treeId: 0x3344, sessionId: encryptedSessionId),
            key: encryptionKey,
            nonce: (1...11).map(UInt8.init),
            sessionId: encryptedSessionId
        )
        let encryptedReadResponse = try smb3CCMTransform(
            smb2ReadResponse(sentinel, messageId: 1, treeId: 0x3344, sessionId: encryptedSessionId),
            key: encryptionKey,
            nonce: (12...22).map(UInt8.init),
            sessionId: encryptedSessionId
        )
        let encryptedTransport = InMemoryTransport(
            inbound: try framed([
                encryptedWriteResponse,
                encryptedReadResponse
            ]),
            mode: .sendGatedWaitUntilClosed,
            responseIdentityOverrides: [
                SMBWireRequestIdentity(messageId: 0, command: SMB2Commands.write),
                SMBWireRequestIdentity(messageId: 1, command: SMB2Commands.read)
            ],
            allowedUnansweredRequests: [],
            requestDecoder: smbEncryptedRequestDecoder(key: encryptionKey)
        )
        let encryptedCapture = SMBTraceLogCapture()
        let logger = SMBSessionDebugLogger(
            configuration: SMBSessionDebugConfiguration(enabled: true, traceWire: true, traceWireFull: true),
            sink: { encryptedCapture.append($0) }
        )
        let encryptedSession = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: encryptedTransport,
            debugLogger: logger
        )
        await encryptedSession.installEncryptionStateForTesting(
            encryptionKey: encryptionKey,
            decryptionKey: encryptionKey,
            sessionId: encryptedSessionId
        )
        let sessionFlags = await encryptedSession.sessionFlagsForTesting()
        XCTAssertEqual(sessionFlags, 0)

        try await encryptedSession.write(
            treeId: 0x3344,
            fileId: Array(repeating: 0x11, count: 16),
            data: sentinel
        )
        let decryptedRead = try await encryptedSession.readChunk(
            treeId: 0x3344,
            fileId: Array(repeating: 0x22, count: 16),
            offset: 0,
            length: UInt64(sentinel.count)
        )
        XCTAssertEqual(decryptedRead, sentinel)

        let encryptedMessages = encryptedCapture.messages
        XCTAssertTrue(encryptedMessages.contains {
            $0.hasPrefix("WRITE request") && $0.contains("<redacted; encrypted session plaintext>")
        })
        XCTAssertTrue(encryptedMessages.contains {
            $0.hasPrefix("decrypted ") && $0.contains("<redacted; encrypted session plaintext>")
        })
        XCTAssertTrue(encryptedMessages.contains {
            $0.hasPrefix("SMB response") && $0.contains(SMBDebug.hex(encryptedReadResponse))
        })
        XCTAssertFalse(encryptedMessages.joined(separator: "\n").contains(sentinelHex))

        let plaintextTransport = InMemoryTransport(inbound: try framed([
            smb2WriteResponse(count: sentinel.count, messageId: 0, treeId: 0x3344),
            smb2ReadResponse(sentinel, messageId: 1, treeId: 0x3344)
        ]))
        let plaintextCapture = SMBTraceLogCapture()
        let plaintextLogger = SMBSessionDebugLogger(
            configuration: SMBSessionDebugConfiguration(enabled: true, traceWire: true, traceWireFull: true),
            sink: { plaintextCapture.append($0) }
        )
        let plaintextSession = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: plaintextTransport,
            debugLogger: plaintextLogger
        )
        try await plaintextSession.write(
            treeId: 0x3344,
            fileId: Array(repeating: 0x11, count: 16),
            data: sentinel
        )
        let plaintextRead = try await plaintextSession.readChunk(
            treeId: 0x3344,
            fileId: Array(repeating: 0x22, count: 16),
            offset: 0,
            length: UInt64(sentinel.count)
        )
        XCTAssertEqual(plaintextRead, sentinel)
        XCTAssertTrue(plaintextCapture.messages.joined(separator: "\n").contains(sentinelHex))

        let untransformedReadResponse = try smb2ReadResponse(sentinel, messageId: 0, treeId: 0x3344)
        let untransformedTransport = InMemoryTransport(
            inbound: try framed([untransformedReadResponse]),
            mode: .sendGatedWaitUntilClosed,
            responseIdentityOverrides: nil,
            allowedUnansweredRequests: [],
            requestDecoder: smbEncryptedRequestDecoder(key: encryptionKey)
        )
        let untransformedCapture = SMBTraceLogCapture()
        let untransformedLogger = SMBSessionDebugLogger(
            configuration: SMBSessionDebugConfiguration(enabled: true, traceWire: true, traceWireFull: true),
            sink: { untransformedCapture.append($0) }
        )
        let untransformedSession = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: untransformedTransport,
            debugLogger: untransformedLogger
        )
        await untransformedSession.installEncryptionStateForTesting(
            encryptionKey: encryptionKey,
            decryptionKey: encryptionKey,
            sessionId: encryptedSessionId
        )
        let untransformedSessionFlags = await untransformedSession.sessionFlagsForTesting()
        XCTAssertEqual(untransformedSessionFlags, 0)
        do {
            _ = try await untransformedSession.readChunk(
                treeId: 0x3344,
                fileId: Array(repeating: 0x33, count: 16),
                offset: 0,
                length: UInt64(sentinel.count)
            )
            XCTFail("a plaintext response to an encrypted READ must be rejected")
        } catch {
            XCTAssertTrue(String(describing: error).contains("plaintext SMB response to an encrypted request"))
        }

        let untransformedMessages = untransformedCapture.messages
        XCTAssertTrue(untransformedMessages.contains {
            $0.hasPrefix("SMB response") && $0.contains("<redacted; encrypted session plaintext>")
        })
        XCTAssertFalse(untransformedMessages.joined(separator: "\n").contains(SMBDebug.hex(untransformedReadResponse)))
        XCTAssertFalse(untransformedMessages.joined(separator: "\n").contains(sentinelHex))

        await encryptedSession.closeTransport(cause: "wire_trace_redaction_test")
        await plaintextSession.closeTransport(cause: "wire_trace_positive_control_test")
        await untransformedSession.closeTransport(cause: "wire_trace_untransformed_response_test")
    }

    func testEncryptedInvalidResponseDoesNotLeakDecryptedBytesThroughDiagnostics() async throws {
        let sentinel = Array("DECRYPTED_ERROR_SENTINEL_10219".utf8)
        let sentinelHex = SMBDebug.hex(sentinel)
        let encryptionKey = Array(repeating: UInt8(0x6b), count: 16)
        let encryptedSessionId: UInt64 = 0x8877_6655_4433_2211
        let invalidPlaintext = sentinel + Array(repeating: UInt8(0x00), count: 80 - sentinel.count)
        let encryptedResponse = try smb3CCMTransform(
            invalidPlaintext,
            key: encryptionKey,
            nonce: (31...41).map(UInt8.init),
            sessionId: encryptedSessionId
        )
        let transport = InMemoryTransport(
            inbound: try framed([encryptedResponse]),
            mode: .sendGatedWaitUntilClosed,
            responseIdentityOverrides: [SMBWireRequestIdentity(messageId: 0, command: SMB2Commands.read)],
            allowedUnansweredRequests: [],
            requestDecoder: smbEncryptedRequestDecoder(key: encryptionKey)
        )
        let debugCapture = SMBTraceLogCapture()
        let debugLogger = SMBSessionDebugLogger(
            configuration: SMBSessionDebugConfiguration(enabled: true, traceWire: true, traceWireFull: true),
            sink: { debugCapture.append($0) }
        )
        let perfCapture = SMBTraceLogCapture()
        SMBPerfLog.enabledOverride = true
        SMBPerfLog.testSink = { perfCapture.append($0) }
        defer {
            SMBPerfLog.testSink = nil
            SMBPerfLog.enabledOverride = nil
        }

        let session = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: transport,
            debugLogger: debugLogger
        )
        await session.installEncryptionStateForTesting(
            encryptionKey: encryptionKey,
            decryptionKey: encryptionKey,
            sessionId: encryptedSessionId
        )

        var returnedErrorDescription: String?
        var returnedReadableDescription: String?
        do {
            _ = try await awaitWithTimeout("invalid encrypted response fails read") {
                try await session.readChunk(
                    treeId: 0x3344,
                    fileId: Array(repeating: 0x44, count: 16),
                    offset: 0,
                    length: 1
                )
            }
            XCTFail("expected invalid decrypted SMB2 header to fail dispatch")
        } catch let error as SMBCodecError {
            guard case .invalidValue(let message) = error else {
                return XCTFail("expected SMBCodecError.invalidValue, got \(error)")
            }
            XCTAssertEqual(message, "invalid SMB2 protocol id: length=80")
            returnedErrorDescription = String(describing: error)
            returnedReadableDescription = error.errorDescription
        }
        await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 1)

        let debugOutput = debugCapture.messages.joined(separator: "\n")
        let perfOutput = perfCapture.messages.joined(separator: "\n")
        XCTAssertTrue(debugCapture.messages.contains {
            $0.hasPrefix("decrypted ") && $0.contains("<redacted; encrypted session plaintext>")
        })
        XCTAssertTrue(perfCapture.messages.contains { $0.contains("[wire] first_fault") })
        XCTAssertFalse(debugOutput.contains(sentinelHex))
        XCTAssertFalse(perfOutput.contains(sentinelHex))
        XCTAssertFalse(returnedErrorDescription?.contains(sentinelHex) ?? true)
        // The readable description (issue 222) must keep the redaction too.
        XCTAssertEqual(returnedReadableDescription, "invalid SMB2 protocol id: length=80")
        await session.closeTransport(cause: "invalid_encrypted_response_redaction_test")
    }

    func testDefaultEnvironmentTraceUsesRealStderrAndKeepsFullTracePositiveControls() async throws {
        let childFlag = "SMBEE_TRACE_STDERR_PROBE_CHILD"
        if ProcessInfo.processInfo.environment[childFlag] == "1" {
            try await runDefaultEnvironmentTraceProbe()
            return
        }
        #if os(macOS)
        // On macOS a sanitizer-instrumented bundle aborts (exit 6) when re-launched by a plain
        // `xcrun xctest` host that does not load the sanitizer runtime, so the macOS TSan job skips
        // this probe. Linux re-launches the same test executable, which links the runtime itself.
        // The handle is Darwin's RTLD_DEFAULT; glibc's RTLD_DEFAULT is NULL, and passing this value
        // there crashes ld.so (SIGSEGV in the Linux and ASan jobs).
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2)
        if dlsym(defaultHandle, "__tsan_init") != nil || dlsym(defaultHandle, "__asan_init") != nil {
            throw XCTSkip("subprocess trace probe cannot re-launch a sanitizer-instrumented test bundle")
        }
        #endif

        let process = try defaultEnvironmentTraceProbeProcess(childFlag: childFlag)
        // stdout is discarded instead of piped: reading two pipes sequentially deadlocks once the
        // unread one fills its buffer while the child is still writing.
        let stderr = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderr
        try process.run()
        let childStderr = try XCTUnwrap(
            String(bytes: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
        )
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "trace probe child exited with status \(process.terminationStatus)")

        let fixtures = try defaultEnvironmentTraceProbeFixtures()
        let outputLines = childStderr.split(separator: "\n").map(String.init)
        let encryptedHex = SMBDebug.hex(fixtures.encryptedResponse)
        let plaintextHex = SMBDebug.hex(fixtures.plaintextResponse)
        let encryptedSentinelHex = SMBDebug.hex(fixtures.encryptedSentinel)
        XCTAssertTrue(outputLines.contains { $0.contains("SMB response (") && $0.contains(encryptedHex) })
        XCTAssertTrue(outputLines.contains { $0.contains("SMB response (") && $0.contains(plaintextHex) })
        XCTAssertTrue(outputLines.contains {
            $0.contains("direct-TCP header") && $0.hasSuffix(" (4 bytes): \(fixtures.encryptedFrameHeaderHex)")
        })
        XCTAssertTrue(outputLines.contains {
            $0.contains("direct-TCP header") && $0.hasSuffix(" (4 bytes): \(fixtures.plaintextFrameHeaderHex)")
        })
        XCTAssertTrue(childStderr.contains("<redacted; encrypted session plaintext>"))
        XCTAssertFalse(childStderr.contains(encryptedSentinelHex))
    }

    private func defaultEnvironmentTraceProbeProcess(childFlag: String) throws -> Process {
        let process = Process()
        var environment = ProcessInfo.processInfo.environment
        environment[childFlag] = "1"
        environment["SMBEE_DEBUG"] = "1"
        environment["SMBEE_TRACE_WIRE"] = "1"
        environment["SMBEE_TRACE_WIRE_FULL"] = "1"
        environment["SMBEE_PERF"] = "0"
        process.environment = environment

        #if os(macOS)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = [
            "xctest",
            "-XCTest",
            "SMBWireTraceRedactionTests/testDefaultEnvironmentTraceUsesRealStderrAndKeepsFullTracePositiveControls",
            Bundle(for: SMBWireTraceRedactionTests.self).bundleURL.path
        ]
        #else
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        // swift-corelibs-xctest takes the selected test as a positional `Module.Class/method` argument.
        process.arguments = [
            "SMBeeTests.SMBWireTraceRedactionTests/testDefaultEnvironmentTraceUsesRealStderrAndKeepsFullTracePositiveControls"
        ]
        #endif
        return process
    }

    private func runDefaultEnvironmentTraceProbe() async throws {
        let fixtures = try defaultEnvironmentTraceProbeFixtures()
        let encryptedTransport = InMemoryTransport(
            inbound: try framed([fixtures.encryptedResponse]),
            mode: .sendGatedWaitUntilClosed,
            responseIdentityOverrides: [SMBWireRequestIdentity(messageId: 0, command: SMB2Commands.read)],
            allowedUnansweredRequests: [],
            requestDecoder: smbEncryptedRequestDecoder(key: fixtures.encryptionKey)
        )
        let encryptedSession = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: encryptedTransport
        )
        await encryptedSession.installEncryptionStateForTesting(
            encryptionKey: fixtures.encryptionKey,
            decryptionKey: fixtures.encryptionKey,
            sessionId: fixtures.sessionId
        )
        let sessionFlags = await encryptedSession.sessionFlagsForTesting()
        XCTAssertEqual(sessionFlags, 0)
        let encryptedRead = try await encryptedSession.readChunk(
            treeId: 0x3344,
            fileId: Array(repeating: 0x55, count: 16),
            offset: 0,
            length: UInt64(fixtures.encryptedSentinel.count)
        )
        XCTAssertEqual(encryptedRead, fixtures.encryptedSentinel)
        await encryptedSession.closeTransport(cause: "stderr_trace_probe_encrypted_done")

        let plaintextTransport = InMemoryTransport(inbound: try framed([fixtures.plaintextResponse]))
        let plaintextSession = SMBSession(
            host: "test",
            port: 445,
            credential: .anonymous,
            transport: plaintextTransport
        )
        let plaintextRead = try await plaintextSession.readChunk(
            treeId: 0x3344,
            fileId: Array(repeating: 0x66, count: 16),
            offset: 0,
            length: UInt64(fixtures.plaintextSentinel.count)
        )
        XCTAssertEqual(plaintextRead, fixtures.plaintextSentinel)
        await plaintextSession.closeTransport(cause: "stderr_trace_probe_plaintext_done")
    }

    private func defaultEnvironmentTraceProbeFixtures() throws -> (
        encryptionKey: [UInt8],
        sessionId: UInt64,
        encryptedSentinel: [UInt8],
        encryptedResponse: [UInt8],
        encryptedFrameHeaderHex: String,
        plaintextSentinel: [UInt8],
        plaintextResponse: [UInt8],
        plaintextFrameHeaderHex: String
    ) {
        let encryptionKey = Array(repeating: UInt8(0x73), count: 16)
        let sessionId: UInt64 = 0x8877_6655_4433_2211
        let encryptedSentinel = Array("ENCRYPTED_STDERR_SENTINEL_10219".utf8)
        let encryptedReadResponse = try smb2ReadResponse(
            encryptedSentinel,
            messageId: 0,
            treeId: 0x3344,
            sessionId: sessionId
        )
        let encryptedResponse = try smb3CCMTransform(
            encryptedReadResponse,
            key: encryptionKey,
            nonce: (51...61).map(UInt8.init),
            sessionId: sessionId
        )
        let plaintextSentinel = Array("PLAIN_STDERR_FULL_TRACE_10219".utf8)
        let plaintextResponse = try smb2ReadResponse(plaintextSentinel, messageId: 0, treeId: 0x3344)
        return (
            encryptionKey,
            sessionId,
            encryptedSentinel,
            encryptedResponse,
            SMBDebug.hex(Array(try DirectTCPFraming.frame(encryptedResponse).prefix(4))),
            plaintextSentinel,
            plaintextResponse,
            SMBDebug.hex(Array(try DirectTCPFraming.frame(plaintextResponse).prefix(4)))
        )
    }
}
