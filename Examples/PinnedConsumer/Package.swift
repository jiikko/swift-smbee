// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "PinnedConsumer",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/jiikko/swift-smbee.git",
                 revision: "049edc06d60c5fdb4eed8fc8b761ab26a5c0bd12"),
    ],
    targets: [
        .executableTarget(name: "Consumer",
                          dependencies: [.product(name: "SMBee", package: "swift-smbee")]),
    ]
)
