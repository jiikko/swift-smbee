import Foundation
import XCTest
@testable import SMBee

/// `operationTimeout` on the one-shot `SMBClient` entries: a caller that injects its transport reaches only these,
/// so every operation must apply the deadline here, not only in the `SMBee` facade (issue 128).
final class SMBClientOperationTimeoutTests: SMBeeTestCase, SMBeeTestHelpers {
    private struct Operation {
        let name: String
        let withCredential: @Sendable (_ makeTransport: @escaping @Sendable () -> SMBTransport, _ timeout: Duration) async throws -> Void
        let withProvider: @Sendable (_ provider: @escaping SMBCredentialProvider, _ timeout: Duration) async throws -> Void
    }

    func testEveryOneShotOperationTimesOutWhileTheServerDoesNotAnswer() async throws {
        let fixture = try LocalFixture()
        defer { fixture.remove() }
        for operation in operations(fixture) {
            let transport = ScriptedBlockingReceiveTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous)))
            do {
                // The deadline fires once the server stops answering, so the outcome does not depend on wall-clock time.
                // The hang guard turns an entry that ignores the deadline into a failure instead of a stuck suite.
                try await awaitWithTimeout(seconds: 10, operation.name) {
                    try await SMBOperationDeadline.$sleeperForTesting.withValue({ _ in
                        await transport.waitUntilBlockedAfterScript()
                    }, operation: {
                        try await operation.withCredential({ transport }, .seconds(60))
                    })
                }
                XCTFail("\(operation.name) unexpectedly completed")
            } catch SMBTransportError.timedOut {
            } catch {
                XCTFail("\(operation.name): expected timedOut, got \(error)")
            }
            XCTAssertTrue(transport.didBlockAfterScript, operation.name)
        }
    }

    func testEveryOneShotOperationCountsCredentialResolutionInTheDeadline() async throws {
        let fixture = try LocalFixture()
        defer { fixture.remove() }
        for operation in operations(fixture) {
            let provider: SMBCredentialProvider = {
                try await Task.sleep(for: .seconds(3600))
                return .anonymous
            }
            do {
                try await awaitWithTimeout(seconds: 10, operation.name) {
                    try await SMBOperationDeadline.$sleeperForTesting.withValue({ _ in }, operation: {
                        try await operation.withProvider(provider, .seconds(60))
                    })
                }
                XCTFail("\(operation.name) unexpectedly completed")
            } catch SMBTransportError.timedOut {
            } catch {
                XCTFail("\(operation.name): expected timedOut, got \(error)")
            }
        }
    }

    private struct LocalFixture {
        let root: URL
        var uploadSource: URL { root.appendingPathComponent("upload") }
        var downloadDestination: URL { root.appendingPathComponent("download") }
        var file: URL { uploadSource.appendingPathComponent("file.txt") }

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("smbee-client-deadline-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root.appendingPathComponent("upload"), withIntermediateDirectories: true)
            try Data([1, 2, 3]).write(to: root.appendingPathComponent("upload/file.txt"))
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    // swiftlint:disable:next function_body_length
    private func operations(_ fixture: LocalFixture) -> [Operation] {
        let file = fixture.file
        let uploadSource = fixture.uploadSource
        let downloadDestination = fixture.downloadDestination
        return [
            Operation(
                name: "read",
                withCredential: { makeTransport, timeout in
                    _ = try await SMBClient.read(
                        host: "server", share: "share", path: "a.txt", credential: .anonymous,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                withProvider: { provider, timeout in
                    _ = try await SMBClient.read(host: "server", share: "share", path: "a.txt", credentialProvider: provider, operationTimeout: timeout)
                }
            ),
            Operation(
                name: "upload(data:)",
                withCredential: { makeTransport, timeout in
                    try await SMBClient.upload(
                        host: "server", share: "share", path: "a.txt", data: [1], credential: .anonymous,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                withProvider: { provider, timeout in
                    try await SMBClient.upload(
                        host: "server", share: "share", path: "a.txt", data: [1], credentialProvider: provider, operationTimeout: timeout
                    )
                }
            ),
            Operation(
                name: "upload(fileURL:)",
                withCredential: { makeTransport, timeout in
                    try await SMBClient.upload(
                        host: "server", share: "share", path: "a.txt", fileURL: file, credential: .anonymous,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                withProvider: { provider, timeout in
                    try await SMBClient.upload(
                        host: "server", share: "share", path: "a.txt", fileURL: file, credentialProvider: provider, operationTimeout: timeout
                    )
                }
            ),
            Operation(
                name: "upload(localFile:)",
                withCredential: { makeTransport, timeout in
                    try await SMBClient.upload(
                        host: "server", share: "share", path: "a.txt", localFile: file, credential: .anonymous,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                withProvider: { provider, timeout in
                    try await SMBClient.upload(
                        host: "server", share: "share", path: "a.txt", localFile: file, credentialProvider: provider, operationTimeout: timeout
                    )
                }
            ),
            Operation(
                name: "delete",
                withCredential: { makeTransport, timeout in
                    try await SMBClient.delete(
                        host: "server", share: "share", path: "dir", directory: true, recursive: true, credential: .anonymous,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                withProvider: { provider, timeout in
                    try await SMBClient.delete(
                        host: "server", share: "share", path: "dir", directory: true, recursive: true,
                        credentialProvider: provider, operationTimeout: timeout
                    )
                }
            ),
            Operation(
                name: "downloadDirectory",
                withCredential: { makeTransport, timeout in
                    try await SMBClient.downloadDirectory(
                        host: "server", share: "share", path: "remote", localDirectory: downloadDestination, credential: .anonymous,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                withProvider: { provider, timeout in
                    try await SMBClient.downloadDirectory(
                        host: "server", share: "share", path: "remote", localDirectory: downloadDestination,
                        credentialProvider: provider, operationTimeout: timeout
                    )
                }
            ),
            Operation(
                name: "uploadDirectory",
                withCredential: { makeTransport, timeout in
                    try await SMBClient.uploadDirectory(
                        host: "server", share: "share", path: "", localDirectory: uploadSource, credential: .anonymous,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                withProvider: { provider, timeout in
                    try await SMBClient.uploadDirectory(
                        host: "server", share: "share", path: "", localDirectory: uploadSource,
                        credentialProvider: provider, operationTimeout: timeout
                    )
                }
            ),
            Operation(
                name: "copyDirectory",
                withCredential: { makeTransport, timeout in
                    try await SMBClient.copyDirectory(
                        host: "server", share: "share", fromPath: "source", toPath: "destination", credential: .anonymous,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                withProvider: { provider, timeout in
                    try await SMBClient.copyDirectory(
                        host: "server", share: "share", fromPath: "source", toPath: "destination",
                        credentialProvider: provider, operationTimeout: timeout
                    )
                }
            ),
            Operation(
                name: "copy",
                withCredential: { makeTransport, timeout in
                    try await SMBClient.copy(
                        host: "server", share: "share", fromPath: "a.txt", toPath: "b.txt", credential: .anonymous,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                withProvider: { provider, timeout in
                    try await SMBClient.copy(
                        host: "server", share: "share", fromPath: "a.txt", toPath: "b.txt", credentialProvider: provider, operationTimeout: timeout
                    )
                }
            )
        ]
    }
}
