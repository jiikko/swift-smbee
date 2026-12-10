// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SMBee",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SMBee", targets: ["SMBee"]),
        .executable(name: "smbcli", targets: ["smbcli"]),
    ],
    dependencies: [
        // 暗号プリミティブ (AES-GCM / HMAC / SHA) は自作せず swift-crypto に委ねる。
        // SMB protocol / framing は SMBee 自身で実装する。
        .package(url: "https://github.com/apple/swift-crypto.git", "4.0.0"..<"6.0.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.3.0"),
        .package(url: "https://github.com/SimplyDanny/SwiftLintPlugins", from: "0.63.0"),
    ],
    targets: [
        .target(
            name: "SMBee",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto"),
                // CommonCrypto provides the CMAC backend on Apple platforms.
                // CryptoExtras supplies the BoringSSL-backed implementation on Linux only,
                // avoiding an otherwise duplicate BoringSSL link in macOS products.
                .product(
                    name: "CryptoExtras",
                    package: "swift-crypto",
                    condition: .when(platforms: [.linux])
                ),
            ],
            // Whether this plugin also runs in a package that depends on SMBee (and asks Xcode's "Trust & Enable") is not
            // measured. If it does and a dependent app reports the prompt or the build time, move the lint to `make lint`
            // and CI only, and check the CI lint gate still runs.
            plugins: [.plugin(name: "SwiftLintBuildToolPlugin", package: "SwiftLintPlugins")]
        ),
        .executableTarget(
            name: "smbcli",
            dependencies: [
                "SMBee",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            plugins: [.plugin(name: "SwiftLintBuildToolPlugin", package: "SwiftLintPlugins")]
        ),
        .testTarget(
            name: "SMBeeTests",
            dependencies: [
                "SMBee",
                "smbcli",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            plugins: [.plugin(name: "SwiftLintBuildToolPlugin", package: "SwiftLintPlugins")]
        ),
    ]
)
