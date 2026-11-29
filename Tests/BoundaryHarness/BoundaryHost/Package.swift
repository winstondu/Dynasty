// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BoundaryHost",
    platforms: [.macOS(.v10_15)],
    products: [.executable(name: "BoundaryHost", targets: ["BoundaryHost"])],
    dependencies: [
        .package(path: "../GreeterInterface"),
        .package(name: "Dynasty", path: "../../.."),
    ],
    targets: [
        .executableTarget(name: "BoundaryHost", dependencies: [
            .product(name: "GreeterInterface", package: "GreeterInterface"),
            .product(name: "Dynasty", package: "Dynasty"),
        ]),
    ],
    swiftLanguageModes: [.v5]
)
