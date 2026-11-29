// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "TrickInterface",
    platforms: [.iOS(.v13), .macOS(.v10_15)],
    products: [
        .library(
            name: "TrickInterface",
            type: .dynamic,
            targets: ["TrickInterface"]),
    ],
    dependencies: [
        .package(name: "Dynasty", path: "../../.."),
    ],
    targets: [
        .target(
            name: "TrickInterface",
            dependencies: [
                .product(name: "Dynasty", package: "Dynasty"),
            ]),
    ],
    swiftLanguageModes: [.v5]
)
