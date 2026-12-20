// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BouncerMac",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Bouncer", targets: ["BouncerMac"]),
    ],
    targets: [
        .executableTarget(
            name: "BouncerMac"
        ),
        .testTarget(
            name: "BouncerMacTests",
            dependencies: ["BouncerMac"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
