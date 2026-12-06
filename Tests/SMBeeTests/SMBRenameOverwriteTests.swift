import Foundation
@testable import SMBee
@testable import smbcli
import XCTest

/// `overwrite:` and the deprecated `replaceIfExists:` of the public renames must reach the ReplaceIfExists byte of
/// FileRenameInformation (MS-FSCC 2.4.37.2), at offset 96 of the SET_INFO request.
final class SMBRenameOverwriteTests: SMBeeTestCase, SMBeeTestHelpers {
    private static let replaceIfExistsOffset = 96

    func testOneShotRenamesSendTheOverwriteChoice() async throws {
        for overwrite in [true, false] {
            let bytes = try await replaceIfExistsBytes(calls: 4) { _ in
                try await SMBee.rename(host: "server", credential: .anonymous, share: "share", fromPath: "a", toPath: "b", overwrite: overwrite)
                try await SMBee.rename(host: "server", credentialProvider: { .anonymous }, share: "share", fromPath: "a", toPath: "b", overwrite: overwrite)
                try await SMBClient.rename(host: "server", share: "share", fromPath: "a", toPath: "b", overwrite: overwrite, credential: .anonymous)
                try await SMBClient.rename(host: "server", share: "share", fromPath: "a", toPath: "b", overwrite: overwrite, credentialProvider: { .anonymous })
            }
            XCTAssertEqual(bytes, Array(repeating: overwrite ? 1 : 0, count: 4), "overwrite: \(overwrite)")
        }
    }

    func testOmittedOverwriteSendsReplaceIfExistsZero() async throws {
        let bytes = try await replaceIfExistsBytes(calls: 4) { _ in
            try await SMBee.rename(host: "server", credential: .anonymous, share: "share", fromPath: "a", toPath: "b")
            try await SMBee.rename(host: "server", credentialProvider: { .anonymous }, share: "share", fromPath: "a", toPath: "b")
            try await SMBClient.rename(host: "server", share: "share", fromPath: "a", toPath: "b", credential: .anonymous)
            try await SMBClient.rename(host: "server", share: "share", fromPath: "a", toPath: "b", credentialProvider: { .anonymous })
        }
        XCTAssertEqual(bytes, [0, 0, 0, 0])

        let transport = try renameTransport()
        let session = try await SMBClient.connect(host: "server", share: "share", credential: .anonymous, makeTransport: { transport })
        try await session.rename(fromPath: "a", toPath: "b")
        await session.close()
        XCTAssertEqual(try replaceIfExistsBytes(in: transport.outbound), [0])
    }

    func testDeprecatedSMBeeOverloadsForwardTheChoice() async throws {
        for replaceIfExists in [true, false] {
            let bytes = try await replaceIfExistsBytes(calls: 2) { _ in
                try await callDeprecatedSMBeeRenames(SMBee.self, replaceIfExists: replaceIfExists)
            }
            XCTAssertEqual(bytes, Array(repeating: replaceIfExists ? 1 : 0, count: 2), "replaceIfExists: \(replaceIfExists)")
        }
    }

    /// The transport goes in through `makeTransport:` only. The process-wide override serves other transports, so a
    /// forwarder that drops `makeTransport:` (and falls back to the override) leaves the passed factory unused.
    func testDeprecatedSMBClientOverloadsForwardTheChoiceAndTheTransport() async throws {
        for replaceIfExists in [true, false] {
            let fallback = TransportFactorySequence(try (0..<2).map { _ in try renameTransport() })
            SMBTransportTestOverride.factory = fallback.make
            defer { SMBTransportTestOverride.factory = nil }
            let bytes = try await replaceIfExistsBytes(calls: 2, installOverride: false) { makeTransport in
                try await callDeprecatedSMBClientRenames(SMBClient.self, replaceIfExists: replaceIfExists, makeTransport: makeTransport)
            }
            XCTAssertEqual(bytes, Array(repeating: replaceIfExists ? 1 : 0, count: 2), "replaceIfExists: \(replaceIfExists)")
            XCTAssertEqual(fallback.makeCount, 0, "a deprecated overload dropped makeTransport:")
        }
    }

    func testSessionRenameSendsTheOverwriteChoiceUnderBothNames() async throws {
        for (useDeprecatedName, overwrite) in [(false, true), (false, false), (true, true), (true, false)] {
            let transport = try renameTransport()
            let session = try await SMBClient.connect(host: "server", share: "share", credential: .anonymous, makeTransport: { transport })
            if useDeprecatedName {
                try await (session as any DeprecatedSessionRename).rename(fromPath: "a", toPath: "b", replaceIfExists: overwrite)
            } else {
                try await session.rename(fromPath: "a", toPath: "b", overwrite: overwrite)
            }
            await session.close()
            XCTAssertEqual(try replaceIfExistsBytes(in: transport.outbound), [overwrite ? 1 : 0], "deprecated name: \(useDeprecatedName)")
        }
    }

    /// `smbcli mv` fails on an existing destination unless `--replace` is given.
    func testSmbcliMvSendsTheReplaceChoice() async throws {
        guard ProcessInfo.processInfo.environment["SMB_PASSWORD"] == nil, ProcessInfo.processInfo.environment["SMB_NT_HASH"] == nil else {
            throw XCTSkip("SMB_PASSWORD / SMB_NT_HASH would supply a credential other than the URL's")
        }
        let cases: [([String], UInt8)] = [([], 0), (["--replace"], 1), (["--no-replace"], 0)]
        for (options, expected) in cases {
            let transport = try renameTransport(credential: SMBCredential(username: "user", password: "pass"))
            SMBTransportTestOverride.factory = { transport }
            defer { SMBTransportTestOverride.factory = nil }
            try await Move.parse(["smb://user:pass@server/share/a", "smb://user@server/share/b"] + options).run()
            XCTAssertEqual(try replaceIfExistsBytes(in: transport.outbound), [expected], "options: \(options)")
        }
    }

    private static let fileId: [UInt8] = Array(0..<16)

    /// Answers one rename: CREATE, SET_INFO, CLOSE, then the teardown of a one-shot call or of `SMBClientSession.close`.
    private func renameTransport(credential: SMBCredential = .anonymous) throws -> SMBValidateNegotiateScriptTransport {
        SMBValidateNegotiateScriptTransport(inbound: try framed(authenticatedTreeResponses(credential: credential) + [
            smb2CreateResponse(fileId: Self.fileId, messageId: 4, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.setInfo, messageId: 5, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.close, messageId: 6, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.treeDisconnect, messageId: 7, treeId: 0x3344),
            smb2StatusResponse(status: SMB2Status.success, command: SMB2Commands.logoff, messageId: 8, treeId: 0)
        ]), credential: credential)
    }

    /// Runs `body`, which makes `calls` renames, each on its own scripted transport, and returns the ReplaceIfExists
    /// byte that each rename sent. `body` gets the factory of those transports; with `installOverride` it is also the
    /// process-wide override, for the entries that take no `makeTransport:`.
    private func replaceIfExistsBytes(
        calls: Int,
        installOverride: Bool = true,
        _ body: (@escaping @Sendable () -> SMBTransport) async throws -> Void
    ) async throws -> [UInt8] {
        let transports = try (0..<calls).map { _ in try renameTransport() }
        let factory = TransportFactorySequence(transports)
        if installOverride {
            SMBTransportTestOverride.factory = factory.make
        }
        defer {
            if installOverride { SMBTransportTestOverride.factory = nil }
        }
        try await body(factory.make)
        XCTAssertEqual(factory.makeCount, calls)
        return try transports.flatMap { try replaceIfExistsBytes(in: $0.outbound) }
    }

    /// Also checks that each rename opened `a` and renamed it to `b`, the paths every call here passes.
    private func replaceIfExistsBytes(in outbound: [UInt8]) throws -> [UInt8] {
        let packets = try unframed(outbound)
        let creates = try packets.filter { try SMB2Header.decode($0).command == SMB2Commands.create }
        let setInfos = try packets.filter { try SMB2Header.decode($0).command == SMB2Commands.setInfo }
        XCTAssertEqual(creates.map(createName), Array(repeating: "a", count: creates.count), "CREATE opens fromPath")
        XCTAssertEqual(setInfos.map(renameTarget), Array(repeating: "b", count: setInfos.count), "SET_INFO renames to toPath")
        return setInfos.map { $0[Self.replaceIfExistsOffset] }
    }

    /// The Buffer named by NameOffset / NameLength of an SMB2 CREATE request (MS-SMB2 2.2.13).
    private func createName(_ request: [UInt8]) -> String? {
        let offset = Int(readUInt16LE(request, at: 108))
        let length = Int(readUInt16LE(request, at: 110))
        guard request.count >= offset + length else { return nil }
        let units = stride(from: offset, to: offset + length, by: 2).map { UInt16(request[$0]) | UInt16(request[$0 + 1]) << 8 }
        return String(decoding: units, as: UTF16.self)
    }
}

// The deprecated overloads are called through protocol requirements that they satisfy, so that the tests that run
// them do not need a deprecated context (calling them directly warns at each call).

private protocol DeprecatedSessionRename {
    func rename(fromPath: String, toPath: String, replaceIfExists: Bool) async throws
}

extension SMBClientSession: DeprecatedSessionRename {}

private protocol DeprecatedSMBeeRename {
    static func rename(
        host: String,
        port: UInt16,
        credential: SMBCredential,
        share: String,
        fromPath: String,
        toPath: String,
        replaceIfExists: Bool,
        timeout: Duration?
    ) async throws

    static func rename(
        host: String,
        port: UInt16,
        credentialProvider: SMBCredentialProvider,
        share: String,
        fromPath: String,
        toPath: String,
        replaceIfExists: Bool
    ) async throws
}

extension SMBee: DeprecatedSMBeeRename {}

private protocol DeprecatedSMBClientRename {
    static func rename(
        host: String,
        port: UInt16,
        share: String,
        fromPath: String,
        toPath: String,
        replaceIfExists: Bool,
        credential: SMBCredential,
        timeout: Duration?,
        makeTransport: (@Sendable () -> SMBTransport)?
    ) async throws

    static func rename(
        host: String,
        port: UInt16,
        share: String,
        fromPath: String,
        toPath: String,
        replaceIfExists: Bool,
        credentialProvider: SMBCredentialProvider,
        makeTransport: @Sendable @escaping () -> SMBTransport
    ) async throws
}

extension SMBClient: DeprecatedSMBClientRename {}

private func callDeprecatedSMBeeRenames<T: DeprecatedSMBeeRename>(_ type: T.Type, replaceIfExists: Bool) async throws {
    try await type.rename(
        host: "server", port: 445, credential: .anonymous, share: "share",
        fromPath: "a", toPath: "b", replaceIfExists: replaceIfExists, timeout: nil
    )
    try await type.rename(
        host: "server", port: 445, credentialProvider: { .anonymous }, share: "share",
        fromPath: "a", toPath: "b", replaceIfExists: replaceIfExists
    )
}

private func callDeprecatedSMBClientRenames<T: DeprecatedSMBClientRename>(
    _ type: T.Type,
    replaceIfExists: Bool,
    makeTransport: @escaping @Sendable () -> SMBTransport
) async throws {
    try await type.rename(
        host: "server", port: 445, share: "share", fromPath: "a", toPath: "b",
        replaceIfExists: replaceIfExists, credential: .anonymous, timeout: nil, makeTransport: makeTransport
    )
    try await type.rename(
        host: "server", port: 445, share: "share", fromPath: "a", toPath: "b",
        replaceIfExists: replaceIfExists, credentialProvider: { .anonymous }, makeTransport: makeTransport
    )
}

/// Code written against the old names, in the shapes callers use: arguments with a default left out, and a trailing
/// closure for `makeTransport`. It is compiled, never run; removing a default from a deprecated overload breaks the build.
/// Nothing references it: a reference from a test, which is not a deprecated context, would warn.
@available(*, deprecated)
// swiftlint:disable:next unused_declaration
private func deprecatedRenameCallsWithOmittedArguments(session: SMBClientSession) async throws {
    try await SMBee.rename(host: "server", credential: .anonymous, share: "share", fromPath: "a", toPath: "b", replaceIfExists: true)
    try await SMBee.rename(host: "server", credentialProvider: { .anonymous }, share: "share", fromPath: "a", toPath: "b", replaceIfExists: true)
    try await SMBClient.rename(host: "server", share: "share", fromPath: "a", toPath: "b", replaceIfExists: true, credential: .anonymous)
    try await SMBClient.rename(host: "server", share: "share", fromPath: "a", toPath: "b", replaceIfExists: true, credential: .anonymous) {
        POSIXSocketTransport()
    }
    try await SMBClient.rename(host: "server", share: "share", fromPath: "a", toPath: "b", replaceIfExists: true, credentialProvider: { .anonymous })
    try await SMBClient.rename(
        host: "server", share: "share", fromPath: "a", toPath: "b", replaceIfExists: true,
        credentialProvider: { .anonymous }, makeTransport: { POSIXSocketTransport() }
    )
    try await session.rename(fromPath: "a", toPath: "b", replaceIfExists: true)
}
