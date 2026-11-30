// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GreeterInterface",
    platforms: [.macOS(.v10_15)],
    products: [.library(name: "GreeterInterface", type: .dynamic, targets: ["GreeterInterface"])],
    dependencies: [.package(name: "Dynasty", path: "../../..")],
    targets: [
        .target(
            name: "GreeterInterface",
            dependencies: [.product(name: "Dynasty", package: "Dynasty")]
        ),
    ],
    swiftLanguageModes: [.v5]
)
