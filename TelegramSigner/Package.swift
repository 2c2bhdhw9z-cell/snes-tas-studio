// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TelegramSigner",
    platforms: [.macOS(.v13)],
    dependencies: [.package(path: "../Packages/SignKit")],
    targets: [
        .executableTarget(name: "TelegramSigner", dependencies: ["SignKit"]),
        .testTarget(name: "TelegramSignerTests", dependencies: ["TelegramSigner", "SignKit"])
    ]
)
