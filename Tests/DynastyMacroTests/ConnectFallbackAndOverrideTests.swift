// Regression tests for what `@DyLibConnect` generates for a fallback, for
// overrides and for preloading.
//
// Each case names one thing a connection declaration must turn into. They
// check the generated text; `Tests/DynastyProxyTests/ConnectionSeamTests.swift`
// compiles real connections and calls them, and
// `Tests/DynastyTests/FallbackAndOverrideTests.swift` covers the runtime.

import SwiftDiagnostics
import SwiftParser
import SwiftSyntax
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacros
import Testing
@testable import DynastyMacros

@Suite struct ConnectFallbackTests {
    @Test func aFallbackIsCreatedByTheConnectionOnlyWhenAsked() throws {
        let dog = try connection(#"@DyLibConnect(Animal.self, framework: "Dog", fallback: NoAnimal.self)"#)

        #expect(dog.member("_dylibLazy") == """
        private static let _dylibLazy = DyLibLazyPlugin<AnimalPluginSpec>(library: {
                library
            }, fallback: {
                NoAnimal()
            })
        """)
    }

    @Test func instanceOfAConnectionWithAFallbackResolvesInsteadOfLoading() throws {
        let dog = try connection(#"@DyLibConnect(Animal.self, framework: "Dog", fallback: NoAnimal.self)"#)

        #expect(dog.member("instance") == """
        public static var instance: any Animal {
            AnimalLazyProxy {
                try _dylibLazy.resolve()
            }
        }
        """)
    }

    @Test func loadIfNeededOfAConnectionWithAFallbackStillLoadsAndThrows() throws {
        let dog = try connection(#"@DyLibConnect(Animal.self, framework: "Dog", fallback: NoAnimal.self)"#)

        #expect(dog.member("loadIfNeeded") == """
        public static func loadIfNeeded() throws -> any Animal {
            try _dylibLazy.loadIfNeeded()
        }
        """)
    }

    @Test func aFallbackAndALoggerAreBothPassedOn() throws {
        let dog = try connection(
            #"@DyLibConnect(Animal.self, framework: "Dog", logger: PluginLog.self, fallback: App.NoAnimal.self)"#
        )

        let lazy = try #require(dog.member("_dylibLazy"))
        #expect(lazy.contains("logger: PluginLog.self, library: {"))
        #expect(lazy.contains("App.NoAnimal()"))
    }

    @Test func withoutAFallbackTheConnectionIsBuiltAsItAlwaysWas() throws {
        let omitted = try connection(#"@DyLibConnect(Animal.self, framework: "Dog")"#)
        let explicitNil = try connection(#"@DyLibConnect(Animal.self, framework: "Dog", fallback: nil)"#)

        #expect(omitted.member("_dylibLazy") == """
        private static let _dylibLazy = DyLibLazyPlugin<AnimalPluginSpec>(library: {
                library
            })
        """)
        #expect(omitted.member("instance") == """
        public static var instance: any Animal {
            AnimalLazyProxy {
                try _dylibLazy.loadIfNeeded()
            }
        }
        """)
        #expect(explicitNil.members == omitted.members)
    }

    @Test(arguments: [
        "NoAnimal",      // a type, not a metatype
        "NoAnimal()",    // an instance
        "makeAnimal",    // a function
        "\"NoAnimal\"",  // a string
    ])
    func aFallbackThatIsNotAMetatypeIsRejected(_ expression: String) throws {
        let dog = try connection(#"@DyLibConnect(Animal.self, framework: "Dog", fallback: \#(expression))"#)

        #expect(dog.errors == [
            "fallback must be a metatype expression of a type that implements the interface "
                + "and has an init(), such as NoAnimal.self",
        ])
        #expect(dog.members.isEmpty)
    }
}

@Suite struct ConnectOverrideTests {
    @Test func everyConnectionGetsAScopedOverride() throws {
        let dog = try connection(#"@DyLibConnect(Animal.self, framework: "Dog")"#)

        #expect(dog.members.contains("""
        public static func withOverride<_DyLibOverrideResult>(_ implementation: any Animal, operation: () throws -> _DyLibOverrideResult) rethrows -> _DyLibOverrideResult {
            try _dylibLazy.withOverride(implementation, operation: operation)
        }
        """))
    }

    @Test func theAsyncOverrideStaysOnTheCallersActor() throws {
        let dog = try connection(#"@DyLibConnect(Animal.self, framework: "Dog")"#)

        #expect(dog.members.contains("""
        public static func withOverride<_DyLibOverrideResult>(
            _ implementation: any Animal,
            isolation: isolated (any Actor)? = #isolation,
            operation: () async throws -> _DyLibOverrideResult
        ) async rethrows -> _DyLibOverrideResult {
            try await _dylibLazy.withOverride(implementation, isolation: isolation, operation: operation)
        }
        """))
    }

    @Test func everyConnectionGetsAPreviewOverride() throws {
        let dog = try connection(#"@DyLibConnect(NS.Animal.self, framework: "Dog")"#)

        #expect(dog.member("overrideForPreviews") == """
        public static func overrideForPreviews(_ implementation: (any NS.Animal)?) {
            _dylibLazy.overrideForPreviews(implementation)
        }
        """)
    }

    // The stand-in for a skipped proxy is unavailable, and it is `instance`
    // that names it. That call has to stay in the expansion for the
    // connection to fail with the stand-in's explanation.
    @Test(arguments: [
        #"@DyLibConnect(Animal.self, framework: "Dog")"#,
        #"@DyLibConnect(Animal.self, framework: "Dog", fallback: NoAnimal.self)"#,
    ])
    func instanceStillGoesThroughTheLazyProxy(_ attribute: String) throws {
        let dog = try connection(attribute)

        #expect(dog.member("instance")?.contains("AnimalLazyProxy {") == true)
    }
}

@Suite struct ConnectPreloadTests {
    @Test(arguments: [
        #"@DyLibConnect(Animal.self, framework: "Dog")"#,
        #"@DyLibConnect(Animal.self, framework: "Dog", fallback: NoAnimal.self)"#,
    ])
    func everyConnectionCanBePreloaded(_ attribute: String) throws {
        let dog = try connection(attribute)

        #expect(dog.member("preload") == """
        public static func preload() async throws {
            try await _dylibLazy.preload()
        }
        """)
    }
}

// MARK: - Fixtures

private struct ExpandedConnection {
    let members: [String]
    let errors: [String]

    /// The generated member that declares `name`.
    func member(_ name: String) -> String? {
        members.first {
            $0.contains(" \(name):") || $0.contains(" \(name) =") || $0.contains(" \(name)(")
        }
    }
}

/// Expands `attribute` on an empty top-level enum.
private func connection(_ attribute: String) throws -> ExpandedConnection {
    let file = Parser.parse(source: "\(attribute)\nenum DogPlugin {}")
    let declaration = try #require(file.statements.first?.item.as(EnumDeclSyntax.self))
    let node = try #require(declaration.attributes.first?.as(AttributeSyntax.self))
    let context = BasicMacroExpansionContext()
    let members = try DyLibConnectMacro.expansion(
        of: node, providingMembersOf: declaration, conformingTo: [], in: context
    )
    return ExpandedConnection(
        members: members.map { $0.formatted().description },
        errors: context.diagnostics.map(\.message)
    )
}
