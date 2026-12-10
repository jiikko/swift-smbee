import Foundation
import XCTest
@testable import SMBee

/// `operationTimeout` on every one-shot entry of each operation: `SMBClient` with a credential or a provider (the only
/// entries that take `makeTransport`), and the `SMBee` facade, which passes the deadline on to `SMBClient` (issue 128).
final class SMBClientOperationTimeoutTests: SMBeeTestCase, SMBeeTestHelpers {
    private typealias MakeTransport = @Sendable () -> SMBTransport

    private struct Operation {
        let name: String
        let clientCredential: @Sendable (_ makeTransport: @escaping MakeTransport, _ timeout: Duration) async throws -> Void
        let clientProvider: @Sendable (
            _ provider: @escaping SMBCredentialProvider, _ makeTransport: @escaping MakeTransport, _ timeout: Duration
        ) async throws -> Void
        let facadeCredential: @Sendable (_ timeout: Duration) async throws -> Void
        let facadeProvider: @Sendable (_ provider: @escaping SMBCredentialProvider, _ timeout: Duration) async throws -> Void
    }

    private enum Entry: CaseIterable {
        case clientCredential, clientProvider, facadeCredential, facadeProvider

        var usesProvider: Bool { self == .clientProvider || self == .facadeProvider }

        func call(
            _ operation: Operation,
            provider: @escaping SMBCredentialProvider,
            makeTransport: @escaping MakeTransport,
            timeout: Duration
        ) async throws {
            switch self {
            case .clientCredential: try await operation.clientCredential(makeTransport, timeout)
            case .clientProvider: try await operation.clientProvider(provider, makeTransport, timeout)
            case .facadeCredential: try await operation.facadeCredential(timeout)
            case .facadeProvider: try await operation.facadeProvider(provider, timeout)
            }
        }
    }

    func testEveryOneShotEntryTimesOutWhileTheServerDoesNotAnswer() async throws {
        let fixture = try LocalFixture()
        defer { fixture.remove() }
        for operation in operations(fixture) {
            for entry in Entry.allCases {
                let label = "\(operation.name) \(entry)"
                let transport = ScriptedBlockingReceiveTransport(inbound: try framed(authenticatedTreeResponses(credential: .anonymous)))
                // The facade has no makeTransport; it reaches the same transport through the test override.
                SMBTransportTestOverride.factory = { transport }
                defer { SMBTransportTestOverride.factory = nil }
                do {
                    // The deadline fires once the server stops answering, so the outcome does not depend on wall-clock time.
                    // The hang guard turns an entry that ignores the deadline into a failure instead of a stuck suite.
                    try await awaitWithTimeout(seconds: 10, label) {
                        try await SMBOperationDeadline.$sleeperForTesting.withValue({ _ in
                            await transport.waitUntilBlockedAfterScript()
                        }, operation: {
                            try await entry.call(operation, provider: { .anonymous }, makeTransport: { transport }, timeout: .seconds(60))
                        })
                    }
                    XCTFail("\(label) unexpectedly completed")
                } catch SMBTransportError.timedOut {
                } catch {
                    XCTFail("\(label): expected timedOut, got \(error)")
                }
                XCTAssertTrue(transport.didBlockAfterScript, label)
            }
        }
    }

    func testEveryProviderEntryCountsCredentialResolutionInTheDeadline() async throws {
        let fixture = try LocalFixture()
        defer { fixture.remove() }
        let provider: SMBCredentialProvider = {
            try await Task.sleep(for: .seconds(3600))
            return .anonymous
        }
        for operation in operations(fixture) {
            for entry in Entry.allCases where entry.usesProvider {
                let label = "\(operation.name) \(entry)"
                do {
                    try await awaitWithTimeout(seconds: 10, label) {
                        try await SMBOperationDeadline.$sleeperForTesting.withValue({ _ in }, operation: {
                            try await entry.call(
                                operation,
                                provider: provider,
                                makeTransport: { InMemoryTransport(inbound: []) },
                                timeout: .seconds(60)
                            )
                        })
                    }
                    XCTFail("\(label) unexpectedly completed")
                } catch SMBTransportError.timedOut {
                } catch {
                    XCTFail("\(label): expected timedOut, got \(error)")
                }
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
                clientCredential: { makeTransport, timeout in
                    _ = try await SMBClient.read(
                        host: "server", share: "share", path: "a.txt", credential: .anonymous, operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                clientProvider: { provider, makeTransport, timeout in
                    _ = try await SMBClient.read(
                        host: "server", share: "share", path: "a.txt", credentialProvider: provider, operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                facadeCredential: { timeout in
                    _ = try await SMBee.read(host: "server", credential: .anonymous, share: "share", path: "a.txt", operationTimeout: timeout)
                },
                facadeProvider: { provider, timeout in
                    _ = try await SMBee.read(host: "server", credentialProvider: provider, share: "share", path: "a.txt", operationTimeout: timeout)
                }
            ),
            Operation(
                name: "upload(data:)",
                clientCredential: { makeTransport, timeout in
                    try await SMBClient.upload(
                        host: "server", share: "share", path: "a.txt", data: [1], credential: .anonymous,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                clientProvider: { provider, makeTransport, timeout in
                    try await SMBClient.upload(
                        host: "server", share: "share", path: "a.txt", data: [1], credentialProvider: provider,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                facadeCredential: { timeout in
                    try await SMBee.upload(host: "server", credential: .anonymous, share: "share", path: "a.txt", data: [1], operationTimeout: timeout)
                },
                facadeProvider: { provider, timeout in
                    try await SMBee.upload(
                        host: "server", credentialProvider: provider, share: "share", path: "a.txt", data: [1], operationTimeout: timeout
                    )
                }
            ),
            Operation(
                name: "upload(fileURL:)",
                clientCredential: { makeTransport, timeout in
                    try await SMBClient.upload(
                        host: "server", share: "share", path: "a.txt", fileURL: file, credential: .anonymous,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                clientProvider: { provider, makeTransport, timeout in
                    try await SMBClient.upload(
                        host: "server", share: "share", path: "a.txt", fileURL: file, credentialProvider: provider,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                facadeCredential: { timeout in
                    try await SMBee.upload(host: "server", credential: .anonymous, share: "share", path: "a.txt", fileURL: file, operationTimeout: timeout)
                },
                facadeProvider: { provider, timeout in
                    try await SMBee.upload(
                        host: "server", credentialProvider: provider, share: "share", path: "a.txt", fileURL: file, operationTimeout: timeout
                    )
                }
            ),
            Operation(
                name: "upload(localFile:)",
                clientCredential: { makeTransport, timeout in
                    try await SMBClient.upload(
                        host: "server", share: "share", path: "a.txt", localFile: file, credential: .anonymous,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                clientProvider: { provider, makeTransport, timeout in
                    try await SMBClient.upload(
                        host: "server", share: "share", path: "a.txt", localFile: file, credentialProvider: provider,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                facadeCredential: { timeout in
                    try await SMBee.upload(
                        host: "server", credential: .anonymous, share: "share", path: "a.txt", localFile: file, operationTimeout: timeout
                    )
                },
                facadeProvider: { provider, timeout in
                    try await SMBee.upload(
                        host: "server", credentialProvider: provider, share: "share", path: "a.txt", localFile: file, operationTimeout: timeout
                    )
                }
            ),
            Operation(
                name: "delete",
                clientCredential: { makeTransport, timeout in
                    try await SMBClient.delete(
                        host: "server", share: "share", path: "dir", directory: true, recursive: true, credential: .anonymous,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                clientProvider: { provider, makeTransport, timeout in
                    try await SMBClient.delete(
                        host: "server", share: "share", path: "dir", directory: true, recursive: true,
                        credentialProvider: provider, operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                facadeCredential: { timeout in
                    try await SMBee.delete(
                        host: "server", credential: .anonymous, share: "share", path: "dir", directory: true, recursive: true,
                        operationTimeout: timeout
                    )
                },
                facadeProvider: { provider, timeout in
                    try await SMBee.delete(
                        host: "server", credentialProvider: provider, share: "share", path: "dir", directory: true, recursive: true,
                        operationTimeout: timeout
                    )
                }
            ),
            Operation(
                name: "downloadDirectory",
                clientCredential: { makeTransport, timeout in
                    try await SMBClient.downloadDirectory(
                        host: "server", share: "share", path: "remote", localDirectory: downloadDestination, credential: .anonymous,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                clientProvider: { provider, makeTransport, timeout in
                    try await SMBClient.downloadDirectory(
                        host: "server", share: "share", path: "remote", localDirectory: downloadDestination,
                        credentialProvider: provider, operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                facadeCredential: { timeout in
                    try await SMBee.downloadDirectory(
                        host: "server", credential: .anonymous, share: "share", path: "remote", localDirectory: downloadDestination,
                        operationTimeout: timeout
                    )
                },
                facadeProvider: { provider, timeout in
                    try await SMBee.downloadDirectory(
                        host: "server", credentialProvider: provider, share: "share", path: "remote", localDirectory: downloadDestination,
                        operationTimeout: timeout
                    )
                }
            ),
            Operation(
                name: "uploadDirectory",
                clientCredential: { makeTransport, timeout in
                    try await SMBClient.uploadDirectory(
                        host: "server", share: "share", path: "", localDirectory: uploadSource, credential: .anonymous,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                clientProvider: { provider, makeTransport, timeout in
                    try await SMBClient.uploadDirectory(
                        host: "server", share: "share", path: "", localDirectory: uploadSource,
                        credentialProvider: provider, operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                facadeCredential: { timeout in
                    try await SMBee.uploadDirectory(
                        host: "server", credential: .anonymous, share: "share", path: "", localDirectory: uploadSource, operationTimeout: timeout
                    )
                },
                facadeProvider: { provider, timeout in
                    try await SMBee.uploadDirectory(
                        host: "server", credentialProvider: provider, share: "share", path: "", localDirectory: uploadSource,
                        operationTimeout: timeout
                    )
                }
            ),
            Operation(
                name: "copyDirectory",
                clientCredential: { makeTransport, timeout in
                    try await SMBClient.copyDirectory(
                        host: "server", share: "share", fromPath: "source", toPath: "destination", credential: .anonymous,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                clientProvider: { provider, makeTransport, timeout in
                    try await SMBClient.copyDirectory(
                        host: "server", share: "share", fromPath: "source", toPath: "destination",
                        credentialProvider: provider, operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                facadeCredential: { timeout in
                    try await SMBee.copyDirectory(
                        host: "server", credential: .anonymous, share: "share", fromPath: "source", toPath: "destination", operationTimeout: timeout
                    )
                },
                facadeProvider: { provider, timeout in
                    try await SMBee.copyDirectory(
                        host: "server", credentialProvider: provider, share: "share", fromPath: "source", toPath: "destination",
                        operationTimeout: timeout
                    )
                }
            ),
            Operation(
                name: "copy",
                clientCredential: { makeTransport, timeout in
                    try await SMBClient.copy(
                        host: "server", share: "share", fromPath: "a.txt", toPath: "b.txt", credential: .anonymous,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                clientProvider: { provider, makeTransport, timeout in
                    try await SMBClient.copy(
                        host: "server", share: "share", fromPath: "a.txt", toPath: "b.txt", credentialProvider: provider,
                        operationTimeout: timeout, makeTransport: makeTransport
                    )
                },
                facadeCredential: { timeout in
                    try await SMBee.copy(
                        host: "server", credential: .anonymous, share: "share", fromPath: "a.txt", toPath: "b.txt", operationTimeout: timeout
                    )
                },
                facadeProvider: { provider, timeout in
                    try await SMBee.copy(
                        host: "server", credentialProvider: provider, share: "share", fromPath: "a.txt", toPath: "b.txt", operationTimeout: timeout
                    )
                }
            )
        ]
    }
}
