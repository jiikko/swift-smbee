/// A received frame that holds one response, or one part of a compound.
struct SMBResponseSlice {
    let frame: SMBReceivedFrame
    let header: SMB2Header
}

/// What a valid response tells the session to do.
struct SMBValidatedResponseEffect {
    enum Kind {
        case ignored
        case interim(asyncId: UInt64, interimCount: Int)
        case final(
            interimCount: Int,
            frame: SMBReceivedFrame,
            status: UInt32,
            acceptedAt: ContinuousClock.Instant
        )
    }

    let messageId: UInt64
    let requestIdentity: SMBRequestIdentity?
    let credits: UInt16?
    let kind: Kind

    static func ignored(messageId: UInt64) -> SMBValidatedResponseEffect {
        SMBValidatedResponseEffect(messageId: messageId, requestIdentity: nil, credits: nil, kind: .ignored)
    }
}

/// How far the responses to a request have come.
struct SMBResponseProgress {
    var asyncId: UInt64?
    var interimCount: Int
    var finalSeen = false
}

/// What the session knows of the request that a response names.
struct SMBResponseExpectation {
    let identity: SMBRequestIdentity
    let command: UInt16
    let sessionId: UInt64
    let treeId: UInt32
    let isFileCleanup: Bool
    let isTreeCleanup: Bool
    let longPoll: Bool
    /// The request went out in one frame after another one, and works on what that one opened.
    let followsInFrame: Bool
    let protectionPolicy: SMBResponseProtectionPolicy
    /// The final response came in an earlier frame. One that came earlier in the same compound is in `SMBResponseProgress`.
    let hasFinalResponse: Bool
    let progress: SMBResponseProgress

    var isCleanup: Bool { isFileCleanup || isTreeCleanup }
}

/// Checks a response against the keys of the session and the request that it names. It gets copies of what it reads, so
/// a response that fails has changed nothing.
enum SMBResponseValidator {
    /// - Parameter onHeader: Gets the header of every part, also of the parts that come before a malformed one.
    static func split(
        _ frame: SMBReceivedFrame,
        firstHeader: SMB2Header,
        onHeader: (SMB2Header) -> Void
    ) throws -> [SMBResponseSlice] {
        var slices: [SMBResponseSlice] = []
        var offset = 0
        var header = firstHeader
        while true {
            let remaining = frame.bytes.count - offset
            onHeader(header)
            let end: Int
            if header.nextCommand == 0 {
                end = frame.bytes.count
            } else {
                let next = Int(header.nextCommand)
                guard next >= SMB2Header.encodedSize,
                      next.isMultiple(of: 8),
                      next <= remaining - SMB2Header.encodedSize else {
                    throw SMBCodecError.invalidValue(
                        "SMB2 compound response NextCommand is out of bounds or unaligned at offset \(offset)"
                    )
                }
                end = offset + next
            }
            let sliceFrame = SMBReceivedFrame(
                bytes: Array(frame.bytes[offset..<end]),
                transformSessionId: frame.transformSessionId,
                generation: frame.generation
            )
            slices.append(SMBResponseSlice(frame: sliceFrame, header: header))
            if header.nextCommand == 0 { return slices }
            offset = end
            let headerBytes = Array(frame.bytes[offset..<(offset + SMB2Header.encodedSize)])
            header = try SMB2Header.decode(headerBytes)
        }
    }

    /// - Parameter compoundProgress: What the earlier parts of the same compound changed for this request, or nil when none
    ///   named it. The session changes its own record after the whole compound is valid.
    static func validate(
        _ frame: SMBReceivedFrame,
        header: SMB2Header,
        expectation: SMBResponseExpectation?,
        compoundProgress: inout SMBResponseProgress?,
        security: SMBSessionSecurityContext,
        time: SMBSessionMonotonicTime
    ) throws -> SMBValidatedResponseEffect {
        if frame.decryptedFromTransform {
            try checkTransformSessionId(frame, header: header)
        }

        // MessageId-free notifications are discarded before signature verification, as
        // required by MS-SMB2 §3.2.5.1.3. Transform SessionId binding is checked above; they
        // have no request to authenticate or credit.
        if header.command == SMB2Commands.oplockBreak || header.messageId == UInt64.max {
            return .ignored(messageId: header.messageId)
        }

        if expectation?.hasFinalResponse == true {
            // A final accepted in an earlier frame is no longer wire-outstanding, so drop this
            // frame before its protection checks, including the encrypted-request policy below:
            // a later plaintext frame for a finished request must not fail the shared session.
            // A duplicate in the same compound still reaches the `finalSeen` guard below: the session
            // records a final after the whole compound is valid.
            return .ignored(messageId: header.messageId)
        }

        if !frame.decryptedFromTransform,
           let expectation,
           expectation.identity.generation == frame.generation,
           case .encryptedRequest = expectation.protectionPolicy {
            throw SMBCodecError.invalidValue(
                "plaintext SMB response to an encrypted request MessageId \(header.messageId) " +
                    "command=\(header.command) status=0x\(String(header.status, radix: 16))"
            )
        }

        let isInterim = try SMB2AsyncInterim.isInterim(header)
        let protection: SMBVerifiedResponseProtection = isInterim && !frame.decryptedFromTransform
            ? .unprotected
            : try security.verify(frame.bytes, header: header, decryptedFromTransform: frame.decryptedFromTransform)
        guard let expectation,
              expectation.identity.generation == frame.generation else {
            // A response that names no request is discarded without retaining a
            // MID-keyed replay candidate. A later request reusing this MID gets no frame.
            return .ignored(messageId: header.messageId)
        }

        // The CMAC of a message does not depend on its direction, so a request sent back to the client verifies, and its
        // status field reads as success. FLUSH, SET_INFO (rename, delete) and CLOSE look at nothing else, and the bodies of
        // ECHO, LOGOFF and TREE_DISCONNECT are the same both ways (issue 322). Unsigned frames are not checked: whoever can
        // send one back can also set the flag.
        if protection == .signature, (header.flags & SMB2Flags.serverToRedir) == 0 {
            throw SMBCodecError.invalidValue(
                "signed SMB message without SMB2_FLAGS_SERVER_TO_REDIR received as a response, MessageId \(header.messageId) " +
                    "command=\(header.command)"
            )
        }
        var progress = compoundProgress ?? expectation.progress
        try checkHeader(header, isInterim: isInterim, expectation: expectation, asyncId: progress.asyncId)
        guard !progress.finalSeen else {
            throw SMBCodecError.invalidValue("SMB duplicate or post-final response for MessageId \(header.messageId)")
        }

        // A signed request (its policy, issue 165) and a session the server declared
        // SIGNING_REQUIRED both need a signed or sealed final response. STATUS_PENDING interim
        // responses stay exempt, as before. Unsigned error finals get no exemption either, so an
        // unsigned STATUS_USER_SESSION_DELETED closes the connection with this codec error instead of
        // failing one request. Samba's client is said to accept a few error statuses unsigned
        // (not checked against its source). Revisit with a capture of a server sending an unsigned
        // error to a signed request on a session it still holds.
        let requestDemandsProtection: Bool
        if case .signatureOrAEADRequired = expectation.protectionPolicy {
            requestDemandsProtection = true
        } else {
            requestDemandsProtection = false
        }
        if !isInterim, requestDemandsProtection || (security.signingRequired && security.hasSigningKey) {
            guard protection == .signature || protection == .authenticatedEncryption else {
                throw SMBCodecError.invalidValue(
                    "SMB response missing required signature MessageId \(header.messageId) " +
                        "command=\(header.command) status=0x\(String(header.status, radix: 16))"
                )
            }
        }

        if isInterim {
            guard let interimAsyncId = header.asyncId, interimAsyncId != 0 else {
                throw SMBCodecError.invalidValue("SMB2 STATUS_PENDING interim carries a zero AsyncId")
            }
            if let storedAsyncId = progress.asyncId, storedAsyncId != interimAsyncId {
                throw SMBCodecError.invalidValue(
                    "SMB2 interim AsyncId mismatch \(interimAsyncId)/\(storedAsyncId)"
                )
            }
            // issue 106: cross-identity AsyncId uniqueness is not checked here; enforcing it
            // requires an AsyncId-to-identity index.
            progress.asyncId = interimAsyncId
            progress.interimCount += 1
            if !expectation.longPoll && progress.interimCount > SMB2AsyncInterim.maxPendingResponses {
                let label = expectation.isFileCleanup ? "SMB2 cleanup CLOSE" : "SMB2"
                throw SMBCodecError.invalidValue("too many \(label) STATUS_PENDING responses")
            }
            compoundProgress = progress
            return SMBValidatedResponseEffect(
                messageId: header.messageId,
                requestIdentity: expectation.identity,
                credits: header.credits,
                kind: .interim(asyncId: interimAsyncId, interimCount: progress.interimCount)
            )
        }

        progress.finalSeen = true
        compoundProgress = progress
        return SMBValidatedResponseEffect(
            messageId: header.messageId,
            requestIdentity: expectation.identity,
            credits: header.credits,
            kind: .final(
                interimCount: progress.interimCount,
                frame: frame,
                status: header.status,
                acceptedAt: time.now()
            )
        )
    }

    private static func checkHeader(
        _ header: SMB2Header,
        isInterim: Bool,
        expectation: SMBResponseExpectation,
        asyncId: UInt64?
    ) throws {
        guard header.command == expectation.command else {
            throw SMBCodecError.invalidValue(
                "SMB response correlation mismatch command=\(header.command)/\(expectation.command)"
            )
        }
        if expectation.isCleanup {
            guard header.sessionId == expectation.sessionId else {
                throw SMBCodecError.invalidValue(
                    "SMB cleanup response correlation mismatch session=\(header.sessionId)/\(expectation.sessionId)"
                )
            }
        } else {
            // SESSION_SETUP and legacy responses may carry zero before authentication.
            guard expectation.sessionId == 0 || header.sessionId == 0 || header.sessionId == expectation.sessionId else {
                throw SMBCodecError.invalidValue(
                    "SMB response correlation mismatch session=\(header.sessionId)/\(expectation.sessionId)"
                )
            }
        }
        if isInterim {
            return
        }
        if header.isAsync {
            // A server that makes a request asynchronous has to do the same with those after it in the frame, but the interim
            // response is due for that one request only (MS-SMB2 §3.3.5.2.7.2).
            guard asyncId.map({ header.asyncId == $0 }) ?? expectation.followsInFrame else {
                throw SMBCodecError.invalidValue(
                    "SMB2 async final AsyncId mismatch \(header.asyncId.map(String.init) ?? "nil")/\(asyncId.map(String.init) ?? "no interim")"
                )
            }
        } else {
            guard asyncId == nil else {
                throw SMBCodecError.invalidValue("SMB2 sync final response after async interim (message id \(header.messageId))")
            }
            if expectation.isCleanup {
                guard header.treeId == expectation.treeId else {
                    throw SMBCodecError.invalidValue(
                        "SMB cleanup response correlation mismatch tree=\(header.treeId)/\(expectation.treeId)"
                    )
                }
            } else {
                guard expectation.treeId == 0 || header.treeId == 0 || header.treeId == expectation.treeId else {
                    throw SMBCodecError.invalidValue(
                        "SMB response correlation mismatch tree=\(header.treeId)/\(expectation.treeId)"
                    )
                }
            }
        }
    }

    private static func checkTransformSessionId(_ frame: SMBReceivedFrame, header: SMB2Header) throws {
        guard header.sessionId == frame.transformSessionId else {
            throw SMBCodecError.invalidValue(
                "SMB3 transform inner session id mismatch \(header.sessionId)/\(frame.transformSessionId)"
            )
        }
    }
}
