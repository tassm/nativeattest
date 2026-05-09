// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "nativeattest",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "NativeAttestDaemon", targets: ["NativeAttestDaemon"]),
        .executable(name: "nativeattest", targets: ["NativeAttestCLI"]),
        .library(name: "NativeAttestCore", targets: ["NativeAttestCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.3.0"),
    ],
    targets: [
        // Shared library: Secure Enclave key management, JWT signing, STS client
        .target(
            name: "NativeAttestCore",
            dependencies: []
        ),

        // Background daemon: runs as a LaunchDaemon, handles JWT issuance
        .executableTarget(
            name: "NativeAttestDaemon",
            dependencies: ["NativeAttestCore"]
        ),

        // CLI: device onboarding and STS registration
        .executableTarget(
            name: "NativeAttestCLI",
            dependencies: [
                "NativeAttestCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),

        .testTarget(
            name: "NativeAttestCoreTests",
            dependencies: ["NativeAttestCore"]
        ),
    ]
)
