// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GreeterPlugin",
    platforms: [.macOS(.v10_15)],
    products: [
        .library(name: "GreeterPlugin", type: .dynamic, targets: ["GreeterPlugin"]),
        .library(name: "PreABI2GreeterPlugin", type: .dynamic, targets: ["PreABI2GreeterPlugin"]),
    ],
    dependencies: [
        .package(path: "../GreeterInterface"),
        .package(name: "Dynasty", path: "../../.."),
    ],
    targets: [
        .target(name: "GreeterPlugin", dependencies: [
            .product(name: "GreeterInterface", package: "GreeterInterface"),
            .product(name: "Dynasty", package: "Dynasty"),
        ]),
        .target(name: "PreABI2GreeterPlugin", dependencies: [
            .product(name: "GreeterInterface", package: "GreeterInterface"),
            .product(name: "Dynasty", package: "Dynasty"),
        ]),
    ],
    swiftLanguageModes: [.v5]
)
