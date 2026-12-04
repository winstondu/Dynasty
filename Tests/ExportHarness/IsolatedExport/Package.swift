// swift-tools-version: 6.0
import PackageDescription

// Plugins for a @MainActor interface. PlainInitPlugin must FAIL to build, with
// the reason and the fix in what the compiler prints; NonisolatedInitPlugin,
// which applies that fix, must build. See ../run.sh.
let package = Package(
    name: "IsolatedExport",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(name: "Dynasty", path: "../../.."),
    ],
    targets: [
        .target(name: "MainActorInterface", dependencies: ["Dynasty"]),
        .target(name: "PlainInitPlugin", dependencies: ["MainActorInterface", "Dynasty"]),
        .target(name: "NonisolatedInitPlugin", dependencies: ["MainActorInterface", "Dynasty"]),
    ],
    swiftLanguageModes: [.v6]
)
