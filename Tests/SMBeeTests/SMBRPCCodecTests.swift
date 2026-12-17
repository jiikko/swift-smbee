import XCTest
@testable import SMBee

final class SMBRPCCodecTests: SMBeeTestCase, SMBeeTestHelpers {
    /// A lookup request goes as one fragment, which must fit the 4280 bytes the bind offers (issue 181).
    func testLookupSidsBatchOfLongestSIDsFitsOneOfferedFragment() throws {
        let longest = "S-1-5" + String(repeating: "-4294967295", count: 15)
        let request = try DCERPC.encodeRequest(
            callId: 3,
            opnum: LSARPC.opnumLookupSids,
            stub: LSARPC.encodeLookupSidsRequest(
                handle: Array(repeating: 1, count: 20),
                sids: Array(repeating: longest, count: LSARPC.lookupSidsPerRequest)
            )
        )
        XCTAssertLessThanOrEqual(request.count, 4_280)
    }

    func testLSARPCLookupSidsRequestShape() throws {
        let handle = Array(repeating: UInt8(0x11), count: 20)
        let stub = try LSARPC.encodeLookupSidsRequest(handle: handle, sids: ["S-1-1-0"])
        XCTAssertEqual(Array(stub[0..<20]), handle)
        XCTAssertEqual(readUInt32LE(stub, at: 20), 1) // Entries
        XCTAssertNotEqual(readUInt32LE(stub, at: 24), 0) // SidInfo pointer
        XCTAssertEqual(readUInt32LE(stub, at: 28), 1) // conformant count
        XCTAssertNotEqual(readUInt32LE(stub, at: 32), 0) // per-SID pointer
        XCTAssertEqual(readUInt32LE(stub, at: 36), 1) // SID conformant count = sub-authority count
        XCTAssertEqual(Array(stub[40..<52]), try SMB2SetInfo.encodeSID("S-1-1-0"))
        // trailer: TranslatedNames {0, NULL}, LookupLevel=1 (+pad), MappedCount=0
        XCTAssertEqual(readUInt32LE(stub, at: 52), 0)
        XCTAssertEqual(readUInt32LE(stub, at: 56), 0)
        XCTAssertEqual(readUInt16LE(stub, at: 60), 1)
        XCTAssertEqual(readUInt32LE(stub, at: 64), 0)
        XCTAssertEqual(stub.count, 68)
    }

    func testLSARPCLookupSidsResponseDecode() throws {
        // Handcrafted MS-LSAT response: one referenced domain ("WORKGROUP"),
        // two translated names: mapped user "alice" (use=1) and unmapped (use=8).
        var writer = NDRWriter()
        writer.writeUInt32(0x0002_0000) // ReferencedDomains pointer
        writer.writeUInt32(1) // Entries
        writer.writeUInt32(0x0002_0004) // Domains array pointer
        writer.writeUInt32(32) // MaxEntries
        writer.writeUInt32(1) // conformant count
        let domain = Array("WORKGROUP".utf16)
        writer.writeUInt16(UInt16(domain.count * 2)) // Name.Length
        writer.writeUInt16(UInt16(domain.count * 2)) // Name.MaximumLength
        writer.writeUInt32(0x0002_0008) // Name.Buffer pointer
        writer.writeUInt32(0x0002_000c) // Sid pointer
        // deferred: domain name buffer
        writer.writeUInt32(UInt32(domain.count))
        writer.writeUInt32(0)
        writer.writeUInt32(UInt32(domain.count))
        for unit in domain { writer.writeUInt16(unit) }
        if domain.count % 2 != 0 { writer.writeUInt16(0) } // align to 4
        // deferred: domain SID S-1-5-21-1-2-3 (3 sub-authorities... use 4 to stay aligned)
        let domainSid = try SMB2SetInfo.encodeSID("S-1-5-21-1-2-3")
        writer.writeUInt32(UInt32(domainSid[1]))
        writer.writeBytes(domainSid)
        // TranslatedNames
        writer.writeUInt32(2) // Entries
        writer.writeUInt32(0x0002_0010) // Names pointer
        writer.writeUInt32(2) // conformant count
        let alice = Array("alice".utf16)
        writer.writeUInt16(1) // Use = SidTypeUser
        writer.writeUInt16(0) // struct padding
        writer.writeUInt16(UInt16(alice.count * 2))
        writer.writeUInt16(UInt16(alice.count * 2))
        writer.writeUInt32(0x0002_0014)
        writer.writeUInt32(0) // DomainIndex
        writer.writeUInt16(8) // Use = SidTypeUnknown
        writer.writeUInt16(0)
        writer.writeUInt16(0)
        writer.writeUInt16(0)
        writer.writeUInt32(0) // Name.Buffer NULL
        writer.writeUInt32(0xffff_ffff) // DomainIndex -1
        // deferred: alice buffer
        writer.writeUInt32(UInt32(alice.count))
        writer.writeUInt32(0)
        writer.writeUInt32(UInt32(alice.count))
        for unit in alice { writer.writeUInt16(unit) }
        if alice.count % 2 != 0 { writer.writeUInt16(0) }
        writer.writeUInt32(1) // MappedCount
        writer.writeUInt32(LSARPC.statusSomeNotMapped)

        let names = try LSARPC.decodeLookupSidsResponse(writer.bytes)
        XCTAssertEqual(names.count, 2)
        XCTAssertEqual(names[0], SMBResolvedSIDName(use: 1, domain: "WORKGROUP", name: "alice"))
        XCTAssertEqual(names[0]?.qualifiedName, "WORKGROUP\\alice")
        XCTAssertNil(names[1])
    }

    func testLSARPCOpenPolicyAndCloseCodecs() throws {
        let stub = LSARPC.encodeOpenPolicy2Request()
        XCTAssertEqual(stub.count, 32)
        XCTAssertEqual(readUInt32LE(stub, at: 0), 0) // SystemName NULL
        XCTAssertEqual(readUInt32LE(stub, at: 4), 24) // ObjectAttributes.Length
        XCTAssertEqual(readUInt32LE(stub, at: 28), LSARPC.policyLookupNames)

        let handle = Array(repeating: UInt8(0x22), count: 20)
        var response = handle
        response.append(contentsOf: [0, 0, 0, 0]) // status success
        XCTAssertEqual(try LSARPC.decodePolicyHandleResponse(response, operation: "LsarOpenPolicy2"), handle)

        var denied = handle
        denied.append(contentsOf: [0x22, 0x00, 0x00, 0xc0]) // STATUS_ACCESS_DENIED
        XCTAssertThrowsError(try LSARPC.decodePolicyHandleResponse(denied, operation: "LsarOpenPolicy2")) { error in
            guard case SMBError.accessDenied = error else {
                return XCTFail("expected accessDenied, got \(error)")
            }
        }

        XCTAssertEqual(try LSARPC.encodeCloseRequest(handle: handle), handle)
        XCTAssertThrowsError(try LSARPC.encodeCloseRequest(handle: [1, 2, 3]))
        XCTAssertThrowsError(try LSARPC.encodeLookupSidsRequest(handle: handle, sids: []))
    }

    func testLSARPCLookupSidsResponseWithoutDomainsDecodesUnmapped() throws {
        // STATUS_NONE_MAPPED with NULL domains and NULL names array.
        var writer = NDRWriter()
        writer.writeUInt32(0) // ReferencedDomains NULL
        writer.writeUInt32(0) // TranslatedNames.Entries
        writer.writeUInt32(0) // TranslatedNames.Names NULL
        writer.writeUInt32(0) // MappedCount
        writer.writeUInt32(LSARPC.statusNoneMapped)
        let names = try LSARPC.decodeLookupSidsResponse(writer.bytes)
        XCTAssertTrue(names.isEmpty)

        var failed = NDRWriter()
        failed.writeUInt32(0)
        failed.writeUInt32(0)
        failed.writeUInt32(0)
        failed.writeUInt32(0)
        failed.writeUInt32(0xc000_0022) // STATUS_ACCESS_DENIED
        XCTAssertThrowsError(try LSARPC.decodeLookupSidsResponse(failed.bytes)) { error in
            guard case SMBError.accessDenied = error else {
                return XCTFail("expected accessDenied, got \(error)")
            }
        }
    }

    func testLSARPCStatusCancelledInEitherReplyIsCancellationError() {
        var policy = Array(repeating: UInt8(0x22), count: 20)
        policy.append(contentsOf: [0x20, 0x01, 0x00, 0xc0]) // STATUS_CANCELLED
        XCTAssertThrowsError(try LSARPC.decodePolicyHandleResponse(policy, operation: "LsarOpenPolicy2")) { error in
            XCTAssertTrue(error is CancellationError, "expected CancellationError, got \(error)")
        }

        var lookup = NDRWriter()
        lookup.writeUInt32(0)
        lookup.writeUInt32(0)
        lookup.writeUInt32(0)
        lookup.writeUInt32(0)
        lookup.writeUInt32(SMB2Status.cancelled)
        XCTAssertThrowsError(try LSARPC.decodeLookupSidsResponse(lookup.bytes)) { error in
            XCTAssertTrue(error is CancellationError, "expected CancellationError, got \(error)")
        }
    }

    func testResolvedSIDNameQualifiedNameFallsBackWithoutDomain() {
        XCTAssertEqual(SMBResolvedSIDName(use: 1, domain: nil, name: "alice").qualifiedName, "alice")
        XCTAssertEqual(SMBResolvedSIDName(use: 1, domain: "", name: "alice").qualifiedName, "alice")
    }

    func testLookupSIDsEmptyInputShortCircuits() async throws {
        // No SIDs must not open a connection; returns [] without touching the transport.
        let empty = try await SMBee.lookupSIDs(
            host: "unused",
            credential: SMBCredential(username: "u", password: "p"),
            sids: []
        )
        XCTAssertTrue(empty.isEmpty)
    }

    func testRC4KnownVectors() {
        XCTAssertEqual(hex(RC4.crypt(key: Array("Key".utf8), message: Array("Plaintext".utf8))), "bbf316e8d940af0ad3")
        XCTAssertEqual(hex(RC4.crypt(key: Array("Wiki".utf8), message: Array("pedia".utf8))), "1021bf0420")
    }

    func testDCERPCBindEncodesSrvsvcPresentationContext() throws {
        let bind = try DCERPC.encodeBind(callId: 1, abstractSyntax: SRVSVC.interfaceUUID, abstractVersion: SRVSVC.interfaceVersion)

        XCTAssertEqual(bind[0], 5)
        XCTAssertEqual(bind[2], DCERPC.pduTypeBind)
        XCTAssertEqual(readUInt16LE(bind, at: 8), UInt16(bind.count))
        XCTAssertEqual(readUInt32LE(bind, at: 12), 1)
        XCTAssertEqual(readUInt16LE(bind, at: 16), 4_280)
        XCTAssertEqual(readUInt16LE(bind, at: 18), 4_280)
        XCTAssertEqual(bind[24], 1)
        XCTAssertEqual(hex(Array(bind[32..<48])), "c84f324b7016d30112785a47bf6ee188")
        XCTAssertEqual(readUInt32LE(bind, at: 48), 3)
        XCTAssertEqual(hex(Array(bind[52..<68])), "045d888aeb1cc9119fe808002b104860")
        XCTAssertEqual(readUInt32LE(bind, at: 68), 2)
    }

    func testDCERPCBindAckAcceptsAcceptedContext() throws {
        XCTAssertNoThrow(try DCERPC.decodeBindAck(dcerpcBindAck()))
    }

    /// A server can return the pipe name as the secondary address (`\PIPE\srvsvc` and a NUL, 13 bytes),
    /// so the presentation context result follows a 1-byte pad instead of the 2-byte pad of an empty address.
    func testDCERPCBindAckSkipsOddLengthSecondaryAddress() throws {
        let address = Array("\\PIPE\\srvsvc".utf8) + [0]
        XCTAssertNoThrow(try DCERPC.decodeBindAck(dcerpcBindAck(secondaryAddress: address)))
        XCTAssertThrowsError(try DCERPC.decodeBindAck(dcerpcBindAck(secondaryAddress: address, result: 2))) { error in
            guard case SMBCodecError.invalidValue(let message) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("result 2"), message)
        }
    }

    func testDCERPCBindAckRejectsAMissingPresentationContextResult() {
        XCTAssertThrowsError(try DCERPC.decodeBindAck(dcerpcBindAck(resultCount: 0))) { error in
            XCTAssertEqual(error as? SMBCodecError, .truncated)
        }
    }

    /// Issue 138: a bind_ack of 24 or 25 bytes used to read past the end and trap. Every prefix of a
    /// valid bind_ack, with frag_length rewritten to the prefix length, must throw a codec error.
    func testDCERPCBindAckRejectsEveryTruncatedPrefixWithoutTrapping() throws {
        for ack in [dcerpcBindAck(), dcerpcBindAck(secondaryAddress: Array("\\PIPE\\srvsvc".utf8) + [0])] {
            for length in 0..<ack.count {
                var prefix = Array(ack[0..<length])
                if length >= 10 {
                    writeUInt16LE(UInt16(length), to: &prefix, at: 8)
                }
                XCTAssertThrowsError(try DCERPC.decodeBindAck(prefix), "length \(length) of \(ack.count)") { error in
                    XCTAssertEqual(error as? SMBCodecError, .truncated, "length \(length) of \(ack.count)")
                }
            }
        }
    }

    func testDCERPCResponseStubUsesFragmentLengthWhenAllocHintIsLarger() throws {
        var response: [UInt8] = [
            0x05, 0x00, DCERPC.pduTypeResponse, 0x03,
            0x10, 0x00, 0x00, 0x00,
            0x1c, 0x00, 0x00, 0x00,
            0x02, 0x00, 0x00, 0x00
        ]
        appendUInt32LE(64, to: &response)
        appendUInt16LE(0, to: &response)
        appendUInt16LE(0, to: &response)
        response.append(contentsOf: [0xaa, 0xbb, 0xcc, 0xdd])

        XCTAssertEqual(try DCERPC.decodeResponseStub(response), [0xaa, 0xbb, 0xcc, 0xdd])
    }

    func testDCERPCResponseStubReassemblesMultipleFragments() throws {
        let stub = makeShareEnumStub([
            ("public", 0, "Public share"),
            ("IPC$", 0x8000_0000, "Remote IPC"),
            ("media", 0, "Media share")
        ])
        let split = stub.count / 2
        let response = try dcerpcResponsePDU(stub: Array(stub[..<split]), flags: DCERPC.pfcFirstFrag)
            + dcerpcResponsePDU(stub: Array(stub[split...]), flags: DCERPC.pfcLastFrag)

        let shares = try SRVSVC.decodeNetrShareEnumResponse(try DCERPC.decodeResponseStub(response))

        XCTAssertEqual(shares.map(\.name), ["public", "IPC$", "media"])
    }

    func testSRVSVCNetrShareEnumRequestUsesLevel1() {
        let request = SRVSVC.encodeNetrShareEnumRequest()

        XCTAssertEqual(request.count, 32)
        XCTAssertEqual(readUInt32LE(request, at: 0), 0) // ServerName ptr NULL
        XCTAssertEqual(readUInt32LE(request, at: 4), 1) // Level
        XCTAssertEqual(readUInt32LE(request, at: 8), 1) // union discriminant
        XCTAssertNotEqual(readUInt32LE(request, at: 12), 0) // container referent (non-NULL, さもないと WERR 87)
        XCTAssertEqual(readUInt32LE(request, at: 16), 0) // EntriesRead
        XCTAssertEqual(readUInt32LE(request, at: 20), 0) // Buffer ptr NULL
        XCTAssertEqual(readUInt32LE(request, at: 24), 0xffff_ffff) // PreferMaximumLength
        XCTAssertEqual(readUInt32LE(request, at: 28), 0) // ResumeHandle ptr NULL
    }

    func testSRVSVCNetrShareEnumResponseDecodesShareInfo1() throws {
        var stub: [UInt8] = []
        appendUInt32LE(1, to: &stub) // level
        appendUInt32LE(1, to: &stub) // discriminant
        appendUInt32LE(0x0002_0000, to: &stub) // SHARE_INFO_1_CONTAINER referent
        appendUInt32LE(2, to: &stub) // entries read
        appendUInt32LE(0x0002_0001, to: &stub) // buffer referent
        appendUInt32LE(2, to: &stub) // conformant array count
        appendUInt32LE(0x0002_0002, to: &stub)
        appendUInt32LE(0, to: &stub)
        appendUInt32LE(0x0002_0003, to: &stub)
        appendUInt32LE(0x0002_0004, to: &stub)
        appendUInt32LE(0x8000_0000, to: &stub)
        appendUInt32LE(0x0002_0005, to: &stub)
        appendNDRString("public", to: &stub)
        appendNDRString("Public share", to: &stub)
        appendNDRString("IPC$", to: &stub)
        appendNDRString("Remote IPC", to: &stub)
        appendUInt32LE(2, to: &stub) // total entries
        appendUInt32LE(0, to: &stub) // resume handle null
        appendUInt32LE(0, to: &stub) // status

        let shares = try SRVSVC.decodeNetrShareEnumResponse(stub)

        XCTAssertEqual(shares, [
            SMBShareInfo(name: "public", type: 0, comment: "Public share"),
            SMBShareInfo(name: "IPC$", type: 0x8000_0000, comment: "Remote IPC")
        ])
    }

    func testPipeTransceiveContinuesAfterBufferOverflowUntilLastDCEFragment() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        let stub = makeShareEnumStub([
            ("public", 0, "Public share"),
            ("IPC$", 0x8000_0000, "Remote IPC"),
            ("media", 0, "Media share")
        ])
        let split = stub.count / 2
        let firstFragment = try dcerpcResponsePDU(stub: Array(stub[..<split]), flags: DCERPC.pfcFirstFrag)
        let lastFragment = try dcerpcResponsePDU(stub: Array(stub[split...]), flags: DCERPC.pfcLastFrag)
        let inbound = try framed([
            try smb2IoctlResponse(output: firstFragment, status: SMB2Status.bufferOverflow, messageId: 0, treeId: 0x3344, fileId: fileId),
            try smb2ReadResponse(lastFragment, messageId: 1, treeId: 0x3344)
        ])
        let transport = InMemoryTransport(inbound: inbound)
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        let response = try await session.pipeTransceive(treeId: 0x3344, fileId: fileId, input: try DCERPC.encodeRequest(callId: 2, opnum: 15, stub: []), maxOutputResponse: 16)
        let shares = try SRVSVC.decodeNetrShareEnumResponse(try DCERPC.decodeResponseStub(response))

        XCTAssertEqual(shares.map(\.name), ["public", "IPC$", "media"])
        let requests = try unframed(transport.outbound)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(try SMB2Header.decode(requests[0]).command, SMB2Commands.ioctl)
        XCTAssertEqual(try SMB2Header.decode(requests[1]).command, SMB2Commands.read)
    }

    func testPipeTransceiveRejectsAnInputWithoutADCERPCHeaderBeforeSending() async throws {
        let transport = InMemoryTransport(inbound: [])
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        do {
            _ = try await session.pipeTransceive(treeId: 0x3344, fileId: [UInt8](repeating: 0, count: 16), input: [0xaa])
            XCTFail("expected SMBCodecError.truncated")
        } catch SMBCodecError.truncated {
        }
        XCTAssertTrue(transport.outbound.isEmpty)
    }

    /// A server that answers the request with a fault PDU: the caller gets the fault's status, read from offset 24
    /// (C706 §12.6.4.7), and the pipe is not read further.
    func testPipeTransceiveReportsTheStatusOfAFaultPDU() async throws {
        let fileId = hexBytes("00112233445566778899aabbccddeeff")
        var fault: [UInt8] = [
            0x05, 0x00, DCERPC.pduTypeFault, DCERPC.pfcFirstFrag | DCERPC.pfcLastFrag,
            0x10, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x02, 0x00, 0x00, 0x00
        ]
        appendUInt32LE(0, to: &fault)
        appendUInt16LE(0x0102, to: &fault)
        fault += [0x03, 0x04]
        appendUInt32LE(0x1c01_0002, to: &fault)
        appendUInt32LE(0, to: &fault)
        writeUInt16LE(UInt16(fault.count), to: &fault, at: 8)
        let transport = InMemoryTransport(inbound: try framed([
            try smb2IoctlResponse(output: fault, status: SMB2Status.success, messageId: 0, treeId: 0x3344, fileId: fileId)
        ]))
        let session = SMBSession(
            host: "server",
            port: 445,
            credential: SMBCredential(username: "user", password: "pass"),
            transport: SMBResponseSigningTransport(transport),
            signingKey: testSessionSigningKey
        )

        do {
            _ = try await session.pipeTransceive(
                treeId: 0x3344, fileId: fileId, input: try DCERPC.encodeRequest(callId: 2, opnum: 15, stub: [])
            )
            XCTFail("expected the fault")
        } catch SMBCodecError.invalidValue(let message) {
            XCTAssertEqual(message, "DCE/RPC fault status 0x1c010002")
        }
        XCTAssertEqual(try unframed(transport.outbound).count, 1)
        XCTAssertThrowsError(try DCERPC.decodeResponseStub(fault)) { error in
            XCTAssertEqual(error as? SMBCodecError, .invalidValue("DCE/RPC fault status 0x1c010002"))
        }
    }

    func testDCERPCResponseFragmentValidationRejectsWrongCallID() throws {
        var response = try DCERPC.encodeRequest(callId: 99, opnum: 1, stub: [])
        response[2] = 2
        response[3] = 3
        XCTAssertThrowsError(try DCERPC.validateResponseFragments(response, expectedCallId: 1))
    }
}
