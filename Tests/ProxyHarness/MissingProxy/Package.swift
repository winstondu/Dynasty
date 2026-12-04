// swift-tools-version: 6.0
import PackageDescription

// Connections to interfaces that have no generated lazy proxy. Every target
// must FAIL to build, with an error that says why; see ../run.sh.
let package = Package(
    name: "MissingProxy",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(name: "Dynasty", path: "../../.."),
    ],
    targets: [
        .target(name: "ProxyFalse", dependencies: ["Dynasty"]),
        .target(name: "ProxyFalseWithFallback", dependencies: ["Dynasty"]),
        .target(name: "RejectedRequirement", dependencies: ["Dynasty"]),
    ],
    swiftLanguageModes: [.v6]
)
