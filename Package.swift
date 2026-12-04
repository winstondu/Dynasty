// swift-tools-version: 6.0

import CompilerPluginSupport
import Foundation
import PackageDescription

var dependencies: [Package.Dependency] = [
    // 600 is the oldest major the macros compile against (509 and 510 lack
    // lexicalContext and throwsClause); 600 through 604 pass the test suite.
    .package(url: "https://github.com/swiftlang/swift-syntax.git", "600.0.0"..<"605.0.0"),
]

var targets: [Target] = [
    .macro(
        name: "DynastyMacros",
        dependencies: [
            .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
            .product(name: "SwiftDiagnostics", package: "swift-syntax"),
            .product(name: "SwiftSyntax", package: "swift-syntax"),
            .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
            .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
        ]
    ),
    .target(
        name: "Dynasty",
        dependencies: ["DynastyMacros"]
    ),
]

if ProcessInfo.processInfo.environment["DYLIB_DEV"] == "1" {
    #if arch(arm64)
    let architecture = "arm64"
    #elseif arch(x86_64)
    let architecture = "x86_64"
    #else
    #error("DYLIB_DEV tests support arm64 and x86_64 macOS hosts")
    #endif

    let testLinkerSettings: [LinkerSetting] = [
        .unsafeFlags([
            "-target", "\(architecture)-apple-macosx14.0",
        ]),
    ]

    dependencies.append(.package(
        url: "https://github.com/swiftlang/swift-testing.git",
        revision: "48d727cc1cf4eda667c858c501495f1018f69d21"
    ))
    targets += [
        .testTarget(
            name: "DynastyMacroTests",
            dependencies: [
                "DynastyMacros",
                .product(name: "SwiftSyntaxMacroExpansion", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacrosGenericTestSupport", package: "swift-syntax"),
                .product(name: "Testing", package: "swift-testing"),
            ]
        ),
        .testTarget(
            name: "DynastyTests",
            dependencies: [
                "Dynasty",
                .product(name: "Testing", package: "swift-testing"),
            ],
            linkerSettings: testLinkerSettings
        ),
        // Swift 6 mode, so isolation and Sendable mistakes in generated
        // proxies are errors here instead of warnings.
        .testTarget(
            name: "DynastyProxyTests",
            dependencies: [
                "Dynasty",
                .product(name: "Testing", package: "swift-testing"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)],
            linkerSettings: testLinkerSettings
        ),
        // Swift 6 mode with the main actor as the module's default isolation,
        // which is what Xcode gives a new app target. An interface and its
        // connection declared in such a module must still compile.
        .testTarget(
            name: "DynastyMainActorTests",
            dependencies: [
                "Dynasty",
                .product(name: "Testing", package: "swift-testing"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .unsafeFlags(["-default-isolation", "MainActor"]),
            ],
            linkerSettings: testLinkerSettings
        ),
    ]
}

let package = Package(
    name: "Dynasty",
    platforms: [
        .macOS(.v10_15),
        .iOS(.v13),
        .tvOS(.v13),
        .visionOS(.v1),
    ],
    products: [
        .library(
            name: "Dynasty",
            type: .dynamic,
            targets: ["Dynasty"]
        ),
    ],
    dependencies: dependencies,
    targets: targets,
    swiftLanguageModes: [.v6]
)
