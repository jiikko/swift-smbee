import Crypto
import Foundation
import XCTest
@testable import SMBee

#if os(Linux)
import Glibc
#else
import Darwin
#endif

#if canImport(Network)
import Network
#endif

// swiftlint:disable:next type_body_length
final class SMBeeTests: XCTestCase, SMBeeTestHelpers {
    func testRecursiveFailureCollectorPreservesTypedSMBError() throws {
        let error = SMBError.accessDenied(status: SMB2Status.accessDenied, operation: "CREATE")
        let collector = SMBRecursiveFailureCollector()
        collector.record(path: "root", error: error)
        XCTAssertThrowsError(try collector.throwIfNeeded()) { thrown in
            guard case let SMBError.recursiveOperationIncomplete(failures) = thrown else {
                return XCTFail("expected recursiveOperationIncomplete, got \(thrown)")
            }
            XCTAssertEqual(failures.count, 1)
            XCTAssertEqual(failures.first?.error, error)
            XCTAssertEqual(failures.first?.message, String(describing: error))
            XCTAssertEqual(failures.first?.path, "root")
        }
    }

    func testRecursiveFailureRetainsUnknownAndLegacyMessages() {
        let collector = SMBRecursiveFailureCollector()
        collector.record(path: "child", error: CancellationError())
        XCTAssertNil(collector.failures.first?.error)
        XCTAssertEqual(collector.failures.first?.message, String(describing: CancellationError()))
        let legacy = SMBRecursiveFailure(path: "root", message: "accessDenied")
        XCTAssertNil(legacy.error)
        XCTAssertEqual(legacy.message, "accessDenied")
        let typed = SMBRecursiveFailure(path: "root", error: SMBError.transport("failed"))
        XCTAssertEqual(typed, SMBRecursiveFailure(path: "root", error: SMBError.transport("failed")))
        XCTAssertNotEqual(typed, SMBRecursiveFailure(path: "root", message: typed.message))
    }

    func testVersionIsNotEmpty() {
        XCTAssertFalse(SMBee.version.isEmpty)
    }

#if canImport(Network)
    func testNWConnectionTransportConnectSendReceiveOverLoopback() async throws {
        let server = try LoopbackNWServer(echo: true)
        try await awaitWithTimeout("start loopback NWListener") {
            try await server.start()
        }
        defer { server.stop() }

        let transport = NWConnectionTransport()
        try await awaitWithTimeout("connect NWConnectionTransport") {
            try await transport.connect(host: "127.0.0.1", port: server.port)
        }
        defer { transport.close() }

        let payload: [UInt8] = [0x01, 0x02, 0x03, 0x04]
        try await awaitWithTimeout("send loopback payload") {
            try await transport.send(payload)
        }
        let received = try await awaitWithTimeout("receive loopback payload") {
            try await transport.receive(maxLength: payload.count)
        }

        XCTAssertEqual(received, payload)
    }

    func testNWConnectionTransportConnectCancellationDoesNotCrash() async throws {
        let transport = NWConnectionTransport()
        let task = Task {
            try await transport.connect(host: "192.0.2.1", port: 445)
        }
        task.cancel()

        do {
            try await awaitWithTimeout("cancel NWConnectionTransport connect") {
                try await task.value
            }
            XCTFail("expected CancellationError")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
    }

    func testNWConnectionTransportReceiveCloseDoesNotCrash() async throws {
        let server = try LoopbackNWServer(echo: false)
        try await awaitWithTimeout("start loopback NWListener") {
            try await server.start()
        }
        defer { server.stop() }

        let transport = NWConnectionTransport()
        try await awaitWithTimeout("connect NWConnectionTransport") {
            try await transport.connect(host: "127.0.0.1", port: server.port)
        }
        _ = await server.waitForConnection()

        let task = Task {
            try await transport.receive(maxLength: 1)
        }
        transport.close()

        do {
            _ = try await awaitWithTimeout("receive after close") {
                try await task.value
            }
            XCTFail("expected receive to end after close")
        } catch {
            XCTAssertTrue(error is CancellationError || error is SMBTransportError || error is NWError)
        }
    }
#endif

    func testProbeRetriesConnectionLossOnceAndSucceedsWithNewTransport() async throws {
        let first = FailingReceiveTransport(failure: SMBTransportError.connectionClosed)
        let second = InMemoryTransport(inbound: try framed([negotiateResponse(messageId: 0)]))
        let factory = TransportFactorySequence([first, second])

        let result = try await SMBProbe.probe(host: "server", makeTransport: factory.make)

        XCTAssertEqual(result.dialect, SMBNegotiateConstants.dialect302)
        XCTAssertEqual(factory.makeCount, 2)
    }

    func testDeleteDoesNotRetryConnectionLossAndThrowsConnectionLost() async {
        let factory = TransportFactorySequence([
            FailingConnectTransport(failure: SMBTransportError.connectionClosed)
        ])

        do {
            try await SMBClient.delete(
                host: "server",
                share: "share",
                path: "dead.txt",
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: factory.make
            )
            XCTFail("expected connectionLost")
        } catch SMBError.connectionLost(operation: "DELETE") {
            XCTAssertEqual(factory.makeCount, 1)
        } catch {
            XCTFail("expected connectionLost, got \(error)")
        }
    }

    func testSessionSetupLogonFailureDoesNotRetry() async throws {
        let inbound = try framed([
            negotiateResponse(messageId: 0),
            smb2StatusResponse(status: SMB2Status.logonFailure, command: SMB2Commands.sessionSetup, messageId: 1, treeId: 0)
        ])
        let factory = TransportFactorySequence([InMemoryTransport(inbound: inbound)])

        do {
            _ = try await SMBClient.list(
                host: "server",
                share: "share",
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: factory.make
            )
            XCTFail("expected logonFailure")
        } catch SMBError.logonFailure(status: SMB2Status.logonFailure, operation: "SESSION_SETUP#1") {
            XCTAssertEqual(factory.makeCount, 1)
        } catch {
            XCTFail("expected logonFailure, got \(error)")
        }
    }

    func testAuthenticatedConnectRejectsSMB21OnlyServerWithDiagnostic() async throws {
        let inbound = try framed([
            negotiateResponse(messageId: 0, dialect: SMBNegotiateConstants.dialect210)
        ])
        let transport = InMemoryTransport(inbound: inbound)

        do {
            _ = try await SMBClient.connect(
                host: "server",
                share: "share",
                credential: SMBCredential(username: "user", password: "pass"),
                makeTransport: { transport }
            )
            XCTFail("expected SMB 2.1 authenticated connection to be rejected")
        } catch SMBError.protocolError(let message) {
            XCTAssertEqual(message, SMBNegotiateCodec.authenticatedUnsupportedMessage)
            let requests = try unframed(transport.outbound)
            XCTAssertEqual(requests.count, 1)
            let header = try SMB2Header.decode(requests[0])
            XCTAssertEqual(header.command, SMBNegotiateConstants.commandNegotiate)
        } catch {
            XCTFail("expected protocolError, got \(error)")
        }
    }

    // Issue 098: an SMB 3.0.x server without SMB2_GLOBAL_CAP_ENCRYPTION (Samba `smb encrypt = disabled`)
    // disconnects on TRANSFORM frames, so post-auth requests must go out as signed plaintext.
    func testSMB302WithoutServerEncryptionCapabilitySignsTreeConnectInsteadOfEncrypting() async throws {
        let requests = try await connectOutboundRequests(capabilities: 0, sessionFlags: 0)
        XCTAssertGreaterThanOrEqual(requests.count, 4)
        let treeConnect = requests[3]
        XCTAssertEqual(Array(treeConnect[0..<4]), [0xfe, 0x53, 0x4d, 0x42])
        let header = try SMB2Header.decode(treeConnect)
        XCTAssertEqual(header.command, SMB2Commands.treeConnect)
        XCTAssertNotEqual(header.flags & SMB2Flags.signed, 0)
        XCTAssertNotEqual(Array(treeConnect[48..<64]), Array(repeating: UInt8(0), count: 16))
    }

    func testSMB302WithServerEncryptionCapabilityEncryptsTreeConnect() async throws {
        let requests = try await connectOutboundRequests(
            capabilities: SMBNegotiateConstants.globalCapEncryption, sessionFlags: 0)
        XCTAssertGreaterThanOrEqual(requests.count, 4)
        XCTAssertEqual(Array(requests[3][0..<4]), SMB3TransformHeader.protocolId)
    }

    func testSessionSetupEncryptDataWithoutEncryptionCapabilityFailsClosed() async throws {
        try await assertSessionSetupEncryptDataFailsClosed(credential: SMBCredential(username: "user", password: "pass"))
    }

    // Anonymous NTLM yields no key material, so an ENCRYPT_DATA session must also fail closed rather than
    // continue in plaintext.
    func testAnonymousSessionSetupEncryptDataFailsClosed() async throws {
        try await assertSessionSetupEncryptDataFailsClosed(credential: .anonymous)
    }

    private func assertSessionSetupEncryptDataFailsClosed(credential: SMBCredential) async throws {
        let inbound = try framed([
            negotiateResponse(messageId: 0, capabilities: 0),
            sessionSetupChallengeResponse(messageId: 1, sessionId: 0x1122_3344_5566_7788),
            try sessionSetupSuccessResponse(messageId: 2, sessionFlags: SMB2SessionSetup.sessionFlagEncryptData)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        do {
            let session = try await SMBClient.connect(
                host: "server", share: "share",
                credential: credential,
                makeTransport: { transport }
            )
            await session.close()
            XCTFail("expected SESSION_SETUP encryption requirement to fail closed")
        } catch let SMBError.protocolError(message) {
            XCTAssertTrue(message.contains("SESSION_SETUP requires encryption"), message)
        }
        let requests = try unframed(transport.outbound)
        XCTAssertFalse(requests.contains { (try? SMB2Header.decode($0).command) == SMB2Commands.treeConnect })
        XCTAssertFalse(requests.contains { Array($0[0..<4]) == SMB3TransformHeader.protocolId })
    }

    /// Connects over a synthetic 3.0.2 exchange and returns every request the client framed.
    /// The script supplies the required signed VALIDATE_NEGOTIATE_INFO response so connect can
    /// finish before this wire-shape assertion closes the transport directly.
    private func connectOutboundRequests(capabilities: UInt32, sessionFlags: UInt16) async throws -> [[UInt8]] {
        let inbound = try framed([
            negotiateResponse(messageId: 0, capabilities: capabilities),
            sessionSetupChallengeResponse(messageId: 1, sessionId: 0x1122_3344_5566_7788),
            try sessionSetupSuccessResponse(
                messageId: 2,
                sessionFlags: sessionFlags,
                sessionId: 0x1122_3344_5566_7788
            ),
            smb2TreeConnectResponse(treeId: 0x3344, shareType: 1, shareFlags: 0, capabilities: 0, maximalAccess: 0x001f_01ff),
            try SMBValidateNegotiateScript.responseTemplate(capabilities: capabilities)
        ])
        let credential = SMBCredential(username: "user", password: "pass")
        let transport = SMBValidateNegotiateScriptTransport(inbound: inbound, credential: credential)
        let session = try await SMBClient.connect(
            host: "server", share: "share",
            credential: credential,
            makeTransport: { transport }
        )
        let wireSession = await session.wireSessionForTesting()
        await wireSession.closeTransportAndWait(cause: "wire_shape_test_complete")
        return try unframed(transport.outbound)
    }

    func testSparseSessionOperationsDriveFsctlsOverTransport() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        var allocated = SMBByteWriter()
        allocated.writeUInt64LE(0)
        allocated.writeUInt64LE(64 * 1024)
        let transport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous) + [
            // setSparse: create, ioctl(SET_SPARSE), close
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
            smb2IoctlResponse(output: [], status: SMB2Status.success, messageId: 5, treeId: 0x3344, fileId: fileId, ctlCode: SMB2Ioctl.fsctlSetSparse),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            // zeroRange: create, ioctl(SET_ZERO_DATA), close
            smb2CreateResponse(fileId: fileId, messageId: 7, treeId: 0x3344),
            smb2IoctlResponse(output: [], status: SMB2Status.success, messageId: 8, treeId: 0x3344, fileId: fileId, ctlCode: SMB2Ioctl.fsctlSetZeroData),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 9, treeId: 0x3344),
            // allocatedRanges: create, ioctl(QUERY_ALLOCATED_RANGES), close
            smb2CreateResponse(fileId: fileId, messageId: 10, treeId: 0x3344),
            smb2IoctlResponse(output: allocated.bytes, status: SMB2Status.success, messageId: 11, treeId: 0x3344, fileId: fileId, ctlCode: SMB2Ioctl.fsctlQueryAllocatedRanges),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 12, treeId: 0x3344)
        ]))
        SMBTransportTestOverride.factory = { transport }
        defer { SMBTransportTestOverride.factory = nil }

        let session = try await SMBee.connect(host: "server", credential: .anonymous, share: "share")
        try await session.setSparse(path: "vm.img")
        try await session.zeroRange(path: "vm.img", offset: 64 * 1024, length: 64 * 1024)
        let ranges = try await session.allocatedRanges(path: "vm.img", length: 256 * 1024)
        XCTAssertEqual(ranges, [SMBAllocatedRange(offset: 0, length: 64 * 1024)])

        let requests = try unframed(transport.outbound)
        let ioctlCodes = requests.compactMap { request -> UInt32? in
            guard (try? SMB2Header.decode(request))?.command == SMB2Commands.ioctl else { return nil }
            return readUInt32LE(request, at: 68)
        }
        XCTAssertEqual(ioctlCodes, [
            SMB2Ioctl.fsctlSetSparse,
            SMB2Ioctl.fsctlSetZeroData,
            SMB2Ioctl.fsctlQueryAllocatedRanges
        ])
    }

    func testTransferVerificationLocalSHA256MatchesEmptyAndKnownVectors() throws {
        let dir = FileManager.default.temporaryDirectory
        let empty = dir.appendingPathComponent("smbee-empty-\(UUID().uuidString)")
        try Data().write(to: empty)
        defer { try? FileManager.default.removeItem(at: empty) }
        // SHA-256("") NIST vector.
        XCTAssertEqual(
            try SMBTransferVerification.localSHA256Hex(fileURL: empty),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )

        // Multi-MiB file to exercise the streaming read loop (>1 chunk).
        let big = dir.appendingPathComponent("smbee-big-\(UUID().uuidString)")
        try Data(repeating: 0x5a, count: 3 * 1024 * 1024 + 7).write(to: big)
        defer { try? FileManager.default.removeItem(at: big) }
        XCTAssertEqual(try SMBTransferVerification.localSHA256Hex(fileURL: big).count, 64)
    }

    func testSMB302KeyDerivationLabelAndContextBytes() {
        XCTAssertEqual(hex(SMBCrypto.smb3SigningLabel), "534d4232414553434d414300")
        XCTAssertEqual(hex(SMBCrypto.smb3SigningContext), "536d625369676e00")
        XCTAssertEqual(hex(SMBCrypto.smb302EncryptionLabel), "534d423241455343434d00")
        XCTAssertEqual(hex(SMBCrypto.smb302EncryptionContext), "536572766572496e2000")
        XCTAssertEqual(hex(SMBCrypto.smb302DecryptionContext), "5365727665724f757400")
    }

    func testSMB302EncryptionKeyDerivationLabels() {
        let sessionKey = hexBytes("00112233445566778899aabbccddeeff")
        let encryptionKey = SMBCrypto.smb302EncryptionKey(sessionKey: sessionKey)
        let decryptionKey = SMBCrypto.smb302DecryptionKey(sessionKey: sessionKey)
        XCTAssertEqual(encryptionKey.count, 16)
        XCTAssertEqual(decryptionKey.count, 16)
        XCTAssertNotEqual(encryptionKey, decryptionKey)
        XCTAssertEqual(
            encryptionKey,
            SMBCrypto.sp800108CounterModeHMACSHA256(
                key: sessionKey,
                label: SMBCrypto.smb302EncryptionLabel,
                context: SMBCrypto.smb302EncryptionContext,
                length: 16
            )
        )
        XCTAssertEqual(
            decryptionKey,
            SMBCrypto.sp800108CounterModeHMACSHA256(
                key: sessionKey,
                label: SMBCrypto.smb302EncryptionLabel,
                context: SMBCrypto.smb302DecryptionContext,
                length: 16
            )
        )
        XCTAssertNotEqual(
            decryptionKey,
            SMBCrypto.sp800108CounterModeHMACSHA256(
                key: sessionKey,
                label: SMBCrypto.smb302EncryptionLabel,
                context: Array("ServerOut ".utf8) + [0],
                length: 16
            )
        )
    }

    func testAnonymousCredentialHasEmptyIdentityAndNoSecretMaterial() {
        let credential = SMBCredential.anonymous

        XCTAssertTrue(credential.isAnonymous)
        XCTAssertEqual(credential.username, "")
        XCTAssertEqual(credential.password, "")
        XCTAssertNil(credential.ntHash)
        XCTAssertEqual(credential.domain, "")
    }

    func testMSNLMPSection424NTLMv2SessionKeyExchangeRegressionVector() throws {
        // Regression vector for this implementation's fixed inputs. This is not the
        // literal MS-NLMP 4.2.4 published vector: timestamp and client challenge differ.
        let targetInfo = hexBytes(
            "02000c0044004f004d00410049004e00" +
            "01000c00530045005200560045005200" +
            "0000000000000000"
        )
        let challenge = NTLMChallenge(
            targetName: NTLM.utf16le("Server"),
            flags: NTLM.negotiateFlags,
            serverChallenge: hexBytes("0123456789abcdef"),
            targetInfo: targetInfo
        )
        let authenticate = try NTLM.makeType3(
            credential: SMBCredential(username: "User", password: "Password", domain: "Domain"),
            challenge: challenge,
            timestamp: 0x01c334b736d39000,
            clientChallenge: hexBytes("ffffff0011223344"),
            exportedSessionKey: hexBytes("55555555555555555555555555555555")
        )

        XCTAssertEqual(hex(NTLM.ntowfv2(password: "Password", username: "User", domain: "Domain")), "0c868a403bfd7a93a3001ef22ef02e3f")
        let ntChallengeResponseOffset = Int(readUInt32LE(authenticate.message, at: 24))
        XCTAssertEqual(
            hex(Array(authenticate.message[ntChallengeResponseOffset..<ntChallengeResponseOffset + 16])),
            "11a818b18b5ecd85485ae35d27f6a3df"
        )
        XCTAssertEqual(hex(authenticate.sessionBaseKey), "6e03ecfd4e8b43789dcd872557efa026")
        XCTAssertEqual(readUInt32LE(authenticate.message, at: 60) & NTLM.negotiateKeyExchange, NTLM.negotiateKeyExchange)
        XCTAssertEqual(readUInt16LE(authenticate.message, at: 52), 16)
        XCTAssertEqual(hex(readSecurityBuffer(authenticate.message, at: 52)), "531734fe4e46f82f46a28fadaaaf0e49")
        XCTAssertEqual(authenticate.exportedSessionKey, hexBytes("55555555555555555555555555555555"))
    }

    func testAnonymousNTLMType3UsesAnonymousFlagAndEmptyIdentityResponses() throws {
        let challenge = NTLMChallenge(
            targetName: NTLM.utf16le("Server"),
            flags: NTLM.negotiateFlags,
            serverChallenge: hexBytes("0123456789abcdef"),
            targetInfo: hexBytes("02000c0044004f004d00410049004e0000000000")
        )

        let authenticate = try NTLM.makeType3(credential: .anonymous, challenge: challenge)
        let message = authenticate.message

        XCTAssertEqual(Array(message[0..<8]), Array("NTLMSSP\0".utf8))
        XCTAssertEqual(readUInt32LE(message, at: 8), 3)
        XCTAssertEqual(readSecurityBuffer(message, at: 12), [0x00])
        XCTAssertEqual(readSecurityBuffer(message, at: 20), [])
        XCTAssertEqual(readSecurityBuffer(message, at: 28), [])
        XCTAssertEqual(readSecurityBuffer(message, at: 36), [])
        XCTAssertEqual(readSecurityBuffer(message, at: 44), [])
        XCTAssertEqual(readSecurityBuffer(message, at: 52), [])
        XCTAssertEqual(readUInt32LE(message, at: 60) & NTLM.negotiateAnonymous, NTLM.negotiateAnonymous)
        XCTAssertEqual(readUInt32LE(message, at: 60) & NTLM.negotiateKeyExchange, 0)
        XCTAssertEqual(readUInt32LE(message, at: 60) & NTLM.negotiateSign, 0)
        XCTAssertEqual(readUInt32LE(message, at: 60) & NTLM.negotiateSeal, 0)
        XCTAssertEqual(message.count, 73)
        XCTAssertEqual(authenticate.sessionBaseKey, [])
        XCTAssertEqual(authenticate.exportedSessionKey, [])
    }

    func testDeleteNonRecursiveRetriesAsDirectoryWhenCreateReportsFileIsADirectory() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2StatusResponse(status: SMB2Status.fileIsADirectory, command: SMB2Commands.create, messageId: 0, treeId: 0x3344),
            try smb2CreateResponse(fileId: fileId, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: Array(repeating: UInt8(0x11), count: 16)
        )

        try await session.deleteNonRecursive(treeId: 0x3344, path: "dir", directory: false)

        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(try SMB2Header.decode(requests[0]).command, SMB2Commands.create)
        XCTAssertEqual(readUInt32LE(requests[0], at: 104), 0x0000_1040)
        XCTAssertEqual(try SMB2Header.decode(requests[1]).command, SMB2Commands.create)
        XCTAssertEqual(readUInt32LE(requests[1], at: 104), 0x0000_1001)
        XCTAssertEqual(try SMB2Header.decode(requests[2]).command, SMB2Commands.close)
        XCTAssertEqual(Array(requests[2][72..<88]), fileId)
    }

    func testCreateForMetadataRetriesAsDirectoryWhenFileIsADirectory() async throws {
        // stat 用の handle open。file 想定 (directory:false) の CREATE が
        // STATUS_FILE_IS_A_DIRECTORY を返したら directory:true で 1 回 retry して
        // handle を返す (S0c。deleteNonRecursive の自動判定と同型)。
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2StatusResponse(status: SMB2Status.fileIsADirectory, command: SMB2Commands.create, messageId: 0, treeId: 0x3344),
            smb2CreateResponse(fileId: fileId, messageId: 1, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: Array(repeating: UInt8(0x11), count: 16)
        )

        let returned = try await session.createForMetadata(treeId: 0x3344, path: "folder")

        XCTAssertEqual(returned, fileId)
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(try SMB2Header.decode(requests[0]).command, SMB2Commands.create)
        XCTAssertEqual(try SMB2Header.decode(requests[1]).command, SMB2Commands.create)
        // 1 回目は non-directory bit (FILE_NON_DIRECTORY_FILE 0x40)、2 回目は
        // directory bit (FILE_DIRECTORY_FILE 0x1) を CreateOptions (offset 104) に持つ。
        XCTAssertEqual(readUInt32LE(requests[0], at: 104) & 0x40, 0x40)
        XCTAssertEqual(readUInt32LE(requests[1], at: 104) & 0x1, 0x1)
        XCTAssertEqual(readUInt32LE(requests[0], at: 104) & 0x0020_0000, 0x0020_0000)
        XCTAssertEqual(readUInt32LE(requests[1], at: 104) & 0x0020_0000, 0x0020_0000)
    }

    func testReadCancellationSendsSMB2Cancel() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: Array(repeating: UInt8(0x11), count: 16)
        )

        let task = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 1024)
        }

        try await waitForOutboundFrameCount(1, transport: transport)
        task.cancel()
        try await waitForOutboundFrameCount(2, transport: transport)

        let requests = try unframed(transport.outbound)
        let readHeader = try SMB2Header.decode(requests[0])
        let cancelHeader = try SMB2Header.decode(requests[1])
        XCTAssertEqual(readHeader.command, SMB2Commands.read)
        XCTAssertEqual(cancelHeader.command, SMB2Commands.cancel)
        XCTAssertEqual(cancelHeader.messageId, readHeader.messageId)
        // Pre-interim cancellation uses the sync CANCEL form with TreeId 0 (MS-SMB2 §2.2.1.2).
        XCTAssertEqual(cancelHeader.treeId, 0)
        XCTAssertNil(cancelHeader.asyncId)

        transport.enqueueInbound(try framed([
            try smb2StatusResponse(
                status: SMB2Status.cancelled,
                command: SMB2Commands.read,
                messageId: readHeader.messageId,
                treeId: readHeader.treeId
            )
        ]))

        do {
            _ = try await awaitWithTimeout("cancel READ") {
                try await task.value
            }
            XCTFail("cancelled READ unexpectedly completed")
        } catch is CancellationError {
        }
    }

    func testCancelledEchoResponseReturnsCreditForNextRequest() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            initialCredits: 1
        )

        let first = Task { try await session.echo() }
        try await waitForOutboundFrameCount(1, transport: transport)
        let firstHeader = try SMB2Header.decode(try unframed(transport.outbound)[0])
        XCTAssertEqual(firstHeader.messageId, 0)
        first.cancel()
        try await waitForOutboundFrameCount(2, transport: transport)
        let cancelHeader = try SMB2Header.decode(try unframed(transport.outbound)[1])
        XCTAssertEqual(cancelHeader.command, SMB2Commands.cancel)
        XCTAssertEqual(cancelHeader.messageId, firstHeader.messageId, "CANCEL reuses the target MID")
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: firstHeader.messageId)]))

        do {
            try await awaitWithTimeout("cancelled ECHO") { try await first.value }
            XCTFail("cancelled ECHO unexpectedly completed")
        } catch is CancellationError {
        }

        let second = Task { try await session.echo() }
        try await waitForOutboundFrameCount(3, transport: transport)
        let secondHeader = try SMB2Header.decode(try unframed(transport.outbound)[2])
        XCTAssertEqual(secondHeader.messageId, firstHeader.messageId + 1)
        transport.enqueueInbound(try framed([smb2EchoResponse(messageId: secondHeader.messageId)]))
        try await awaitWithTimeout("ECHO after cancelled ECHO") { try await second.value }
    }

    func testEncryptedEchoRejectsPlaintextStatusPendingBeforeCorrelationOrGrant() async throws {
        let transport = ControlledReceiveTransport()
        let encryptionKey = [UInt8](repeating: 0x6D, count: 16)
        let sessionId: UInt64 = 0x8877_6655_4433_2211
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 2
        )
        await session.installEncryptionStateForTesting(
            encryptionKey: encryptionKey,
            decryptionKey: encryptionKey,
            sessionId: sessionId
        )

        let echo = Task { try await session.echo() }
        try await awaitWithTimeout("encrypted ECHO is sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let request = try XCTUnwrap(try unframed(transport.outbound).first)
        XCTAssertTrue(request.starts(with: SMB3TransformHeader.protocolId), "ECHO must be sent inside SMB3 transform")
        let messageId: UInt64 = 0
        let creditsBefore = await session.creditBalanceForTesting()
        let grantsBefore = await session.creditGrantReceiptCountForTesting()
        for innerSessionId in [sessionId, UInt64(0)] {
            let plainInterim = try smb2AsyncPendingResponse(
                command: SMB2Commands.echo,
                messageId: messageId,
                asyncId: 0x1234_5678,
                sessionId: innerSessionId,
                credits: UInt16.max
            )
            do {
                _ = try await session.processRawFrameForTesting(plainInterim, generation: 1)
                XCTFail("a plaintext STATUS_PENDING cannot answer an encrypted request")
            } catch SMBCodecError.invalidValue(let message) {
                XCTAssertTrue(message.contains("plaintext SMB response to an encrypted request"), message)
            }

            let asyncIdAfter = await session.pendingAsyncIdForTesting(messageId: messageId)
            let interimCountAfter = await session.pendingInterimCountForTesting(messageId: messageId)
            let pendingCountAfter = await session.pendingCountForTesting()
            let creditsAfter = await session.creditBalanceForTesting()
            let grantsAfter = await session.creditGrantReceiptCountForTesting()
            XCTAssertNil(asyncIdAfter)
            XCTAssertEqual(interimCountAfter, 0)
            XCTAssertEqual(pendingCountAfter, 1)
            XCTAssertEqual(creditsAfter, creditsBefore)
            XCTAssertEqual(grantsAfter, grantsBefore)
        }
        XCTAssertEqual(grantsBefore, 0)

        await session.closeTransportAndWait(cause: "test_encrypted_request_rejects_plaintext_interim")
        do {
            try await awaitWithTimeout("encrypted ECHO teardown") { try await echo.value }
            XCTFail("the rejected plaintext interim must not complete ECHO")
        } catch {
        }
    }

    func testEncryptedEarlyFinalDiscardsPlaintextFinalUntilSendCompletes() async throws {
        try await assertEncryptedEarlyFinalDiscardsPlaintextPostFinalFrame(isInterim: false)
    }

    func testEncryptedEarlyFinalDiscardsPlaintextStatusPendingUntilSendCompletes() async throws {
        try await assertEncryptedEarlyFinalDiscardsPlaintextPostFinalFrame(isInterim: true)
    }

    private func assertEncryptedEarlyFinalDiscardsPlaintextPostFinalFrame(isInterim: Bool) async throws {
        let transport = ControlledReceiveTransport()
        let encryptionKey = [UInt8](repeating: 0x6D, count: 16)
        let sessionId: UInt64 = 0x8877_6655_4433_2211
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: .anonymous,
            transport: transport,
            initialCredits: 4
        )
        await session.installEncryptionStateForTesting(
            encryptionKey: encryptionKey,
            decryptionKey: encryptionKey,
            sessionId: sessionId
        )
        var sessionJoined = false
        defer {
            if !sessionJoined {
                transport.releaseBlockedSend()
                Task { await session.closeTransportAndWait(cause: "encrypted_early_final_test_cleanup") }
            }
        }

        // R keeps the single reader alive while X is still inside transport.send.
        let unrelatedRequest = Task { try await session.echo() }
        try await awaitWithTimeout("unrelated encrypted ECHO sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let unrelatedRequestBytes = try XCTUnwrap(try unframed(transport.outbound).first)
        XCTAssertTrue(unrelatedRequestBytes.starts(with: SMB3TransformHeader.protocolId))
        let readerClock = ManualSMBSleeper()
        try await awaitWithTimeout("reader waits for R response") {
            try await transport.waitForReceiveCount(
                atLeast: 1,
                timeout: .seconds(1),
                sleeper: { try await readerClock.sleep(for: $0) }
            )
        }
        let readerRunningForR = await session.receiveLoopRunningForTesting()
        XCTAssertTrue(readerRunningForR)

        transport.blockNextSend()
        let earlyFinalRequest = Task { try await session.echo() }
        let sendClock = ManualSMBSleeper()
        try await awaitWithTimeout("encrypted X send is held") {
            try await transport.waitForBlockedSendCount(
                // The attempt counter is signalled before the blocked bytes are stored.
                atLeast: 1,
                timeout: .seconds(1),
                sleeper: { try await sendClock.sleep(for: $0) }
            )
        }
        let blockedSendBytes = try XCTUnwrap(transport.firstBlockedSendBytes)
        let blockedSendLength = try DirectTCPFraming.length(from: Array(blockedSendBytes.prefix(4)))
        XCTAssertEqual(
            Array(blockedSendBytes[4..<(4 + blockedSendLength)].prefix(4)),
            SMB3TransformHeader.protocolId,
            "X must be an encrypted request while its send completion is held"
        )
        let pendingRequests = await session.pendingCountForTesting()
        XCTAssertEqual(pendingRequests, 2)

        // The fresh session assigns R MID 0 and X MID 1. X's transform is authenticated,
        // with matching command, MID, and inner/outer SessionId.
        let xMessageId: UInt64 = 1
        let earlyFinal = try SMB2Header(
            command: SMB2Commands.echo,
            credits: 1,
            messageId: xMessageId,
            sessionId: sessionId
        ).encode() + [4, 0, 0, 0]
        let encryptedEarlyFinal = try smb3CCMTransform(
            earlyFinal,
            key: encryptionKey,
            nonce: Array(repeating: 0x41, count: 11),
            sessionId: sessionId
        )
        transport.enqueueInbound(try framed([encryptedEarlyFinal]))
        try await awaitWithTimeout("encrypted early final accepted for X") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 1)
        }
        let finalSeenBeforeSend = await session.pendingFinalSeenForTesting(messageId: xMessageId)
        let callerResumedBeforeSend = await session.pendingContinuationResumedForTesting(messageId: xMessageId)
        XCTAssertTrue(finalSeenBeforeSend)
        XCTAssertFalse(callerResumedBeforeSend)
        let sessionOpenAfterEarlyFinal = !(await session.isTransportClosedForTesting())
        XCTAssertTrue(sessionOpenAfterEarlyFinal)

        let plaintextPostFinal: [UInt8]
        if isInterim {
            plaintextPostFinal = try smb2AsyncPendingResponse(
                command: SMB2Commands.echo,
                messageId: xMessageId,
                asyncId: 0x1234_5678,
                sessionId: sessionId,
                credits: UInt16.max
            )
        } else {
            plaintextPostFinal = try SMB2Header(
                command: SMB2Commands.echo,
                credits: UInt16.max,
                messageId: xMessageId,
                sessionId: sessionId
            ).encode() + [4, 0, 0, 0]
        }
        let dispatchCountAfterEarlyFinal = await session.receivedPacketDispatchCountForTesting()
        transport.enqueueInbound(try framed([plaintextPostFinal]))
        try await awaitWithTimeout("plaintext post-final frame discarded while X send is held") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: dispatchCountAfterEarlyFinal + 1)
        }
        let sessionOpenWhileXSendHeld = !(await session.isTransportClosedForTesting())
        XCTAssertTrue(sessionOpenWhileXSendHeld)
        let readerRunningWhileXSendHeld = await session.receiveLoopRunningForTesting()
        XCTAssertTrue(readerRunningWhileXSendHeld)
        let finalStillSeenBeforeSend = await session.pendingFinalSeenForTesting(messageId: xMessageId)
        let callerStillBlocked = await session.pendingContinuationResumedForTesting(messageId: xMessageId)
        XCTAssertTrue(finalStillSeenBeforeSend)
        XCTAssertFalse(callerStillBlocked)

        let grantsBeforeSendRelease = await session.creditGrantReceiptCountForTesting()
        XCTAssertEqual(grantsBeforeSendRelease, 1, "the discarded plaintext frame grants no credits")
        transport.releaseBlockedSend()
        try await awaitWithTimeout("X succeeds after its full send") { try await earlyFinalRequest.value }
        let pendingAfterXCompletes = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterXCompletes, 1, "R remains outstanding after X completes")

        // Once X is retired, the same late plaintext frame is unknown and must also leave
        // the shared session and R's reader untouched.
        let dispatchCountAfterXCompletes = await session.receivedPacketDispatchCountForTesting()
        transport.enqueueInbound(try framed([plaintextPostFinal]))
        try await awaitWithTimeout("same plaintext frame discarded after X send completes") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: dispatchCountAfterXCompletes + 1)
        }
        let sessionOpenAfterPostSendDuplicate = !(await session.isTransportClosedForTesting())
        XCTAssertTrue(sessionOpenAfterPostSendDuplicate)

        let unrelatedFinal = try SMB2Header(
            command: SMB2Commands.echo,
            credits: 1,
            messageId: 0,
            sessionId: sessionId
        ).encode() + [4, 0, 0, 0]
        let encryptedUnrelatedFinal = try smb3CCMTransform(
            unrelatedFinal,
            key: encryptionKey,
            nonce: Array(repeating: 0x42, count: 11),
            sessionId: sessionId
        )
        transport.enqueueInbound(try framed([encryptedUnrelatedFinal]))
        try await awaitWithTimeout("R succeeds after X") { try await unrelatedRequest.value }
        let sessionOpenAfterBothRequests = !(await session.isTransportClosedForTesting())
        XCTAssertTrue(sessionOpenAfterBothRequests)
        XCTAssertEqual(transport.closeCount, 0)

        await session.closeTransportAndWait(cause: "encrypted_early_final_plaintext_post_final")
        sessionJoined = true
    }

    func testCancelledParkedEchoDoesNotSendStaleFrameAfterCreditGrant() async throws {
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport, signingKey: Array(repeating: UInt8(0x11), count: 16),
            initialCredits: 1
        )

        let first = Task { try await session.echo() }
        try await waitForOutboundFrameCount(1, transport: transport)
        let firstHeader = try SMB2Header.decode(try unframed(transport.outbound)[0])
        let second = Task { try await session.echo() }
        try await awaitWithTimeout("second ECHO parks on the credit waiter") {
            await session.waitForCreditWaiterCountForTesting(atLeast: 1)
        }
        XCTAssertEqual(try unframed(transport.outbound).count, 1, "second ECHO should be parked on credits")
        second.cancel()
        do {
            _ = try await awaitWithTimeout("cancel parked ECHO") { try await second.value }
            XCTFail("cancelled parked ECHO unexpectedly completed")
        } catch is CancellationError {
        }

        transport.enqueueInbound(try framed([
            smb2EchoResponse(messageId: firstHeader.messageId, credits: 1)
        ]))
        try await awaitWithTimeout("first ECHO") { try await first.value }
        try await awaitWithTimeout("grant frame is fully dispatched after cancellation") {
            await session.waitForReceivedPacketDispatchCountForTesting(atLeast: 1)
        }
        // Cancellation legitimately emits an SMB2 CANCEL frame; the regression under test
        // is a stale ECHO being replayed once the grant arrives, so count ECHO frames only.
        let echoFrames = try unframed(transport.outbound).filter {
            (try? SMB2Header.decode($0).command) == SMB2Commands.echo
        }
        XCTAssertEqual(echoFrames.count, 1)
    }

    func testDownloadTemporaryFilesAreUniqueAndCleanable() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try makeSMBDownloadTemporaryFile(in: directory)
        let second = try makeSMBDownloadTemporaryFile(in: directory)
        XCTAssertNotEqual(first.url, second.url)
        try first.handle.close()
        try second.handle.close()
        try FileManager.default.removeItem(at: first.url)
        try FileManager.default.removeItem(at: second.url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.url.path))
    }

    func testDownloadTemporaryFileHonorsUmaskLikeFileManagerCreateFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let previousMask = umask(0o022)
        defer { umask(previousMask) }

        let temporary = try makeSMBDownloadTemporaryFile(in: directory)
        try temporary.handle.close()
        let reference = directory.appendingPathComponent("reference")
        XCTAssertTrue(FileManager.default.createFile(atPath: reference.path, contents: nil))

        let mode = { (url: URL) throws -> Int in
            let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]
            return try XCTUnwrap(permissions as? Int)
        }
        XCTAssertEqual(try mode(temporary.url), 0o644)
        XCTAssertEqual(try mode(temporary.url), try mode(reference))
    }

    func testSessionReadChunkReadsOneResponseAtRequestedOffset() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2ReadResponse(Array("hel".utf8), messageId: 0, treeId: 0x3344),
            try smb2ReadResponse(Array("lo".utf8), messageId: 1, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: Array(repeating: UInt8(0x11), count: 16)
        )

        let first = try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 10, length: 5)
        let second = try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 13, length: 2)

        XCTAssertEqual(first, Array("hel".utf8))
        XCTAssertEqual(second, Array("lo".utf8))
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(try SMB2Header.decode(requests[0]).command, SMB2Commands.read)
        XCTAssertEqual(readUInt64LE(requests[0], at: 72), 10)
        XCTAssertEqual(readUInt32LE(requests[0], at: 68), 5)
        XCTAssertEqual(try SMB2Header.decode(requests[1]).command, SMB2Commands.read)
        XCTAssertEqual(readUInt64LE(requests[1], at: 72), 13)
        XCTAssertEqual(readUInt32LE(requests[1], at: 68), 2)
    }

    func testSessionReadChunkUsesGMACSigningWithoutEncryption() async throws {
        let key = hexBytes("000102030405060708090a0b0c0d0e0f")
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let response = try signedTestPacket(
            try smb2ReadResponse(Array("ok".utf8), messageId: 0, treeId: 0x3344),
            algorithm: .aesGMAC,
            key: key,
            sender: .server
        )
        let transport = InMemoryTransport(inbound: try framed([response]))
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: key,
            signingAlgorithm: .aesGMAC
        )

        let data = try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 2)

        XCTAssertEqual(data, Array("ok".utf8))
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 1)
        let requestHeader = try SMB2Header.decode(requests[0])
        XCTAssertEqual(requestHeader.command, SMB2Commands.read)
        XCTAssertEqual(requestHeader.flags & SMB2Flags.signed, SMB2Flags.signed)
        XCTAssertEqual(
            requestHeader.signature,
            try SMBSessionSigning.signature(algorithm: .aesGMAC, key: key, packet: requests[0], sender: .client)
        )
    }

    func testSessionRejectsUnsignedResponseWhenSigningIsRequired() async throws {
        let key = Array(repeating: UInt8(0x11), count: 16)
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = InMemoryTransport(inbound: try framed([
            try smb2ReadResponse(Array("ok".utf8), messageId: 0, treeId: 0x3344)
        ]))
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport, signingKey: key, signingRequired: true
        )
        do {
            _ = try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 2)
            XCTFail("unsigned response unexpectedly accepted")
        } catch {
            XCTAssertTrue(String(describing: error).contains("signature"))
        }
    }

    func testSessionReadChunkDoesNotReplayPreviousChunkAfterConnectionLoss() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: Array(repeating: UInt8(0x11), count: 16)
        )
        let firstRead = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 5)
        }
        try await awaitWithTimeout("first read request sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let firstRequest = try XCTUnwrap(try unframed(transport.outbound).first)
        let firstRequestHeader = try SMB2Header.decode(firstRequest)
        transport.enqueueInbound(try DirectTCPFraming.frame(
            smb2ReadResponse(Array("hel".utf8), messageId: firstRequestHeader.messageId, treeId: 0x3344)
        ))
        let first = try await awaitWithTimeout("first read response") { try await firstRead.value }
        XCTAssertEqual(first, Array("hel".utf8))

        let secondRead = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 3, length: 2)
        }
        try await awaitWithTimeout("second read request sent") {
            await session.waitForRequestSentCountForTesting(atLeast: 2)
        }
        await session.closeTransport(cause: "test_connection_loss_after_partial_read")

        do {
            _ = try await awaitWithTimeout("second read fails after connection loss") { try await secondRead.value }
            XCTFail("expected connectionClosed")
        } catch SMBTransportError.connectionClosed {
            let requests = try unframed(transport.outbound)
            XCTAssertEqual(requests.count, 2)
            XCTAssertEqual(readUInt64LE(requests[1], at: 72), 3)
        } catch {
            XCTFail("expected connectionClosed, got \(error)")
        }
    }

    func testRequestAfterReceiveLoopFailureFailsWithoutCreditWait() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: Array(repeating: UInt8(0x11), count: 16)
        )

        let firstRead = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 3)
        }
        try await awaitWithTimeout("first read before peer EOF") {
            await session.waitForRequestSentCountForTesting(atLeast: 1)
        }
        let firstRequest = try XCTUnwrap(try unframed(transport.outbound).first)
        let firstRequestHeader = try SMB2Header.decode(firstRequest)
        transport.enqueueInbound(try DirectTCPFraming.frame(
            smb2ReadResponse(Array("hel".utf8), messageId: firstRequestHeader.messageId, treeId: 0x3344)
        ))
        _ = try await awaitWithTimeout("first read response before peer EOF") { try await firstRead.value }
        transport.finishInput()
        do {
            _ = try await awaitWithTimeout("request after receive failure") {
                try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 3, length: 2)
            }
            XCTFail("expected connectionClosed")
        } catch SMBTransportError.connectionClosed {
            // Expected: the second request must not park on the exhausted credit window.
        } catch {
            XCTFail("expected connectionClosed, got \(error)")
        }
    }

    func testOperationsAfterClosedTransportFailWithExistingWireFailureWithoutPendingResponse() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: InMemoryTransport(),
            signingKey: Array(repeating: UInt8(0x11), count: 16)
        )

        await session.failWireForTesting(error: SMBTransportError.timedOut)
        await session.closeTransport(cause: "unit_test")

        do {
            try await awaitWithTimeout("ECHO after closed transport") {
                try await session.echo()
            }
            XCTFail("ECHO unexpectedly completed after transport close")
        } catch SMBTransportError.timedOut {
            // The first wire failure remains the terminal session error.
        } catch {
            XCTFail("expected timedOut, got \(error)")
        }
        let pendingAfterEcho = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterEcho, 0)

        do {
            _ = try await awaitWithTimeout("READ after closed transport") {
                try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 1)
            }
            XCTFail("READ unexpectedly completed after transport close")
        } catch SMBTransportError.timedOut {
            // The operation must fail before installing a pending continuation.
        } catch {
            XCTFail("expected timedOut, got \(error)")
        }
        let pendingAfterRead = await session.pendingCountForTesting()
        XCTAssertEqual(pendingAfterRead, 0)
    }

    func testConcurrentReadChunksDemuxOutOfOrderResponses() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: Array(repeating: UInt8(0x11), count: 16),
            initialCredits: 2
        )

        let first = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 3)
        }
        let second = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 3, length: 2)
        }

        try await waitForOutboundFrameCount(2, transport: transport)
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 2)
        // messageId assignment follows actor arrival order, which is scheduler dependent:
        // do NOT assume `first` got messageId 0 (issues/010 — the old assumption made the
        // Linux global executor hang the suite when `second` arrived first). Map each
        // request's messageId by its read offset instead, and answer out of order.
        let headersByOffset = Dictionary(uniqueKeysWithValues: try requests.map { request in
            (readUInt64LE(request, at: 72), try SMB2Header.decode(request))
        })
        guard let firstHeader = headersByOffset[0], let secondHeader = headersByOffset[3] else {
            XCTFail("expected READ requests for offsets 0 and 3, got \(headersByOffset.keys.sorted())")
            return
        }

        transport.enqueueInbound(try framed([smb2ReadResponse(Array("lo".utf8), messageId: secondHeader.messageId, treeId: 0x3344)]))
        let secondData = try await awaitWithTimeout("second.readChunk") { try await second.value }
        XCTAssertEqual(secondData, Array("lo".utf8))

        transport.enqueueInbound(try framed([smb2ReadResponse(Array("hel".utf8), messageId: firstHeader.messageId, treeId: 0x3344)]))
        let firstData = try await awaitWithTimeout("first.readChunk") { try await first.value }
        XCTAssertEqual(firstData, Array("hel".utf8))
    }

    func testUnsolicitedOplockBreakNotificationIsIgnoredByDemux() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let transport = ControlledReceiveTransport()
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: Array(repeating: UInt8(0x11), count: 16)
        )

        let read = Task {
            try await session.readChunk(treeId: 0x3344, fileId: fileId, offset: 0, length: 5)
        }
        try await waitForOutboundFrameCount(1, transport: transport)

        // Server-initiated break notification: MessageId = 0xFFFF... / command = OPLOCK_BREAK.
        // It must be dropped, not queued as an orphan or delivered to the pending read.
        let breakNotification = try smb2StatusResponse(
            status: SMB2Status.success,
            command: SMB2Commands.oplockBreak,
            messageId: UInt64.max,
            treeId: 0x3344
        )
        transport.enqueueInbound(try framed([breakNotification]))
        transport.enqueueInbound(try framed([smb2ReadResponse(Array("hello".utf8), messageId: 0, treeId: 0x3344)]))

        let data = try await awaitWithTimeout("read.readChunk") { try await read.value }
        XCTAssertEqual(data, Array("hello".utf8))
    }

    func testRecursiveDeleteEmptyDirectoryPreservesAccessDeniedWithoutActions() async throws {
        let rootFileId = hexBytes("00000000000000000000000000000043")
        let inbound = try framed([
            try smb2CreateResponse(fileId: rootFileId, messageId: 0, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 1, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 2, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.accessDenied, command: SMB2Commands.create, messageId: 3, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport, signingKey: Array(repeating: UInt8(0x11), count: 16)
        )
        let recorder = RecursiveActionRecorder()
        do {
            try await session.deleteRecursively(
                treeId: 0x3344, path: "root", directory: true, continueOnError: true
            ) { recorder.append($0) }
            XCTFail("expected recursiveOperationIncomplete")
        } catch let SMBError.recursiveOperationIncomplete(failures) {
            XCTAssertEqual(failures.count, 1)
            XCTAssertEqual(failures.first?.path, "root")
            XCTAssertEqual(failures.first?.error, .accessDenied(status: SMB2Status.accessDenied, operation: "CREATE"))
        }
        XCTAssertTrue(recorder.actions.isEmpty)
        XCTAssertEqual(try unframed(transport.outbound).count, 4)
    }

    func testSessionRecursiveDeleteRemovesReparsePointWithoutFollowingTarget() async throws {
        let rootFileId = hexBytes("00000000000000000000000000000043")
        let linkFileId = hexBytes("00000000000000000000000000000044")
        let deleteRootFileId = hexBytes("00000000000000000000000000000045")
        let inbound = try framed([
            try smb2CreateResponse(fileId: rootFileId, messageId: 0, treeId: 0x3344),
            try smb2QueryDirectoryResponse(
                entries: [
                    makeDirectoryEntry(
                        name: "linked-directory",
                        isDirectory: true,
                        nextOffset: 0,
                        attributes: SMBFileAttributes.directory | SMBFileAttributes.reparsePoint
                    )
                ],
                messageId: 1,
                treeId: 0x3344
            ),
            try smb2CreateResponse(fileId: linkFileId, messageId: 2, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 3, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.noMoreFiles, command: SMB2Commands.queryDirectory, messageId: 4, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 5, treeId: 0x3344),
            try smb2CreateResponse(fileId: deleteRootFileId, messageId: 6, treeId: 0x3344),
            try smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            signingKey: Array(repeating: UInt8(0x11), count: 16)
        )
        let recorder = RecursiveActionRecorder()

        try await session.deleteRecursively(
            treeId: 0x3344,
            path: "root",
            directory: true
        ) { action in
            recorder.append(action)
        }

        XCTAssertEqual(recorder.actions, [
            SMBRecursiveAction(kind: .delete, path: "root\\linked-directory"),
            SMBRecursiveAction(kind: .delete, path: "root")
        ])
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(try SMB2Header.decode(requests[2]).command, SMB2Commands.create)
        XCTAssertEqual(readUInt32LE(requests[2], at: 104), 0x0020_1001)
        XCTAssertEqual(Array(requests[3][72..<88]), linkFileId)
    }

    func testSessionWriteWithOneCreditSplitsMultiCreditPayload() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let inbound = try framed([
            try smb2WriteResponse(count: 65_536, messageId: 0, treeId: 0x3344),
            try smb2WriteResponse(count: 65_536, messageId: 1, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server", port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: transport,
            initialCredits: 1
        )

        try await session.write(
            treeId: 0x3344,
            fileId: fileId,
            data: Array(repeating: 0x41, count: 128 * 1024)
        )

        let writes = try unframed(transport.outbound).filter {
            try SMB2Header.decode($0).command == SMB2Commands.write
        }
        XCTAssertEqual(try writes.map { try writePayload(from: $0).count }, [65_536, 65_536])
    }

    func testDownloadRejectsExistingDestinationWhenOverwriteIsFalse() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = directory.appendingPathComponent("download.txt")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("existing".utf8).write(to: destination)
        defer { try? FileManager.default.removeItem(at: directory) }

        do {
            try await SMBClient.download(
                host: "server",
                share: "share",
                path: "remote.txt",
                localFile: destination,
                overwrite: false,
                credential: SMBCredential(username: "user", password: "pass")
            )
            XCTFail("expected local destination error")
        } catch SMBCodecError.invalidValue("local destination already exists") {
            XCTAssertEqual(try Data(contentsOf: destination), Data("existing".utf8))
        } catch {
            XCTFail("expected local destination error, got \(error)")
        }
    }

    func testDownloadResumeAppendsFromExistingLocalSize() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-unit-\(UUID().uuidString)")
        let destination = directory.appendingPathComponent("download.txt")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("hello ".utf8).write(to: destination)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let prefixTransport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
            smb2QueryInfoResponse(size: 11, messageId: 5, treeId: 0x3344),
            smb2ReadResponse(Array("hello ".utf8), messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]))
        let resumeTransport = SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses() + [
            smb2CreateResponse(fileId: fileId, messageId: 4, treeId: 0x3344),
            smb2QueryInfoResponse(size: 11, messageId: 5, treeId: 0x3344),
            smb2ReadResponse(Array("world".utf8), messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 8, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 9, treeId: 0)
        ]))
        let factory = TransportFactorySequence([prefixTransport, resumeTransport])
        SMBTransportTestOverride.factory = { factory.make() }
        defer { SMBTransportTestOverride.factory = nil }

        try await SMBee.download(
            host: "server",
            credential: SMBCredential(username: "user", password: "pass"),
            share: "share",
            path: "remote.txt",
            localFile: destination,
            overwrite: false,
            resume: true
        )

        XCTAssertEqual(try Data(contentsOf: destination), Data("hello world".utf8))
    }

}
