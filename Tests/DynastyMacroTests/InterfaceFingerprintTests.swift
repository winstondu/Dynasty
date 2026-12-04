// Regression tests for the interface fingerprint that `@DyLibInterface`
// generates and `@DyLibExport` compiles into a plugin.
//
// A plugin built against one body of a protocol must not be called through
// another, so every edit that changes what the protocol requires has to
// change the fingerprint. Each case is one such edit to the `baseline`
// protocol below. To cover a new kind of edit, add one row.
//
// These check the generated text. `Tests/DynastyTests/BoundarySafetyTests`
// checks what the loader does with the value, and `Tests/BoundaryHarness`
// does so with separately compiled dylibs.

import SwiftParser
import SwiftSyntax
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacros
import Testing
@testable import DynastyMacros

private let baseline = """
    @DyLibInterface
    public protocol Service {
        func ping() -> String
        func fetch(_ id: Int) -> String
        var name: String { get }
    }
    """

// MARK: - Edits a stale plugin would get wrong

private let editsThatNeedARebuild: [Edit] = [
    Edit("a requirement is added", """
        @DyLibInterface
        public protocol Service {
            func ping() -> String
            func fetch(_ id: Int) -> String
            var name: String { get }
            func close()
        }
        """),
    Edit("a requirement is removed", """
        @DyLibInterface
        public protocol Service {
            func ping() -> String
            var name: String { get }
        }
        """),
    Edit("two requirements swap places", """
        @DyLibInterface
        public protocol Service {
            func fetch(_ id: Int) -> String
            func ping() -> String
            var name: String { get }
        }
        """),
    Edit("a requirement is renamed", """
        @DyLibInterface
        public protocol Service {
            func pong() -> String
            func fetch(_ id: Int) -> String
            var name: String { get }
        }
        """),
    Edit("a parameter changes type", """
        @DyLibInterface
        public protocol Service {
            func ping() -> String
            func fetch(_ id: String) -> String
            var name: String { get }
        }
        """),
    Edit("a return type changes", """
        @DyLibInterface
        public protocol Service {
            func ping() -> Int
            func fetch(_ id: Int) -> String
            var name: String { get }
        }
        """),
    Edit("a method becomes throwing", """
        @DyLibInterface
        public protocol Service {
            func ping() throws -> String
            func fetch(_ id: Int) -> String
            var name: String { get }
        }
        """),
    Edit("a method becomes async", """
        @DyLibInterface
        public protocol Service {
            func ping() async -> String
            func fetch(_ id: Int) -> String
            var name: String { get }
        }
        """),
    Edit("a requirement gains a global actor", """
        @DyLibInterface
        public protocol Service {
            @MainActor func ping() -> String
            func fetch(_ id: Int) -> String
            var name: String { get }
        }
        """),
    Edit("a property changes type", """
        @DyLibInterface
        public protocol Service {
            func ping() -> String
            func fetch(_ id: Int) -> String
            var name: Substring { get }
        }
        """),
    Edit("the protocol gains an inherited constraint", """
        @DyLibInterface
        public protocol Service: Sendable {
            func ping() -> String
            func fetch(_ id: Int) -> String
            var name: String { get }
        }
        """),
    Edit("the protocol gains a constraint on Self in a where clause", """
        @DyLibInterface
        public protocol Service where Self: Sendable {
            func ping() -> String
            func fetch(_ id: Int) -> String
            var name: String { get }
        }
        """),
    Edit("the protocol becomes class-constrained in a where clause", """
        @DyLibInterface(proxy: false)
        public protocol Service where Self: AnyObject {
            func ping() -> String
            func fetch(_ id: Int) -> String
            var name: String { get }
        }
        """),
    Edit("the protocol gains a global actor", """
        @DyLibInterface
        @MainActor public protocol Service {
            func ping() -> String
            func fetch(_ id: Int) -> String
            var name: String { get }
        }
        """),
    Edit("the protocol gains a global actor ahead of the macro", """
        @MainActor
        @DyLibInterface
        public protocol Service {
            func ping() -> String
            func fetch(_ id: Int) -> String
            var name: String { get }
        }
        """),
    Edit("the protocol becomes @objc", """
        @DyLibInterface(proxy: false)
        @objc public protocol Service {
            func ping() -> String
            func fetch(_ id: Int) -> String
            var name: String { get }
        }
        """),
    Edit("the protocol gains a primary associated type", """
        @DyLibInterface(proxy: false)
        public protocol Service<Element> {
            func ping() -> String
            func fetch(_ id: Int) -> String
            var name: String { get }
        }
        """),
]

// MARK: - Edits that leave the plugin valid

private let editsThatNeedNoRebuild: [Edit] = [
    Edit("comments are added", """
        @DyLibInterface
        public protocol Service {
            /// Answers with a greeting.
            func ping() -> String
            func fetch(_ id: Int) -> String // by identifier
            var name: String { get }
        }
        """),
    Edit("the protocol is reformatted", """
        @DyLibInterface
        public protocol Service {

            func ping() -> String

            func fetch(
                _ id: Int
            ) -> String

            var name: String {get}
        }
        """),
    Edit("the macro is written with its module name", """
        @Dynasty.DyLibInterface
        public protocol Service {
            func ping() -> String
            func fetch(_ id: Int) -> String
            var name: String { get }
        }
        """),
    Edit("proxy generation is turned off", """
        @DyLibInterface(proxy: false)
        public protocol Service {
            func ping() -> String
            func fetch(_ id: Int) -> String
            var name: String { get }
        }
        """),
]

@Suite struct InterfaceFingerprintTests {
    @Test(arguments: editsThatNeedARebuild)
    private func theFingerprintChangesWhen(_ edit: Edit) throws {
        #expect(try fingerprint(of: edit.protocolSource) != fingerprint(of: baseline))
    }

    @Test(arguments: editsThatNeedNoRebuild)
    private func theFingerprintStaysTheSameWhen(_ edit: Edit) throws {
        #expect(try fingerprint(of: edit.protocolSource) == fingerprint(of: baseline))
    }

    @Test func theSameProtocolHashesTheSameInEveryBuild() throws {
        // A plugin and its host are compiled by different compiler processes,
        // so the value cannot depend on per-process hashing.
        #expect(try fingerprint(of: baseline) == "0xadcd3513f49c241e")
    }

    @Test func twoProtocolsWithTheSameBodyHaveDifferentFingerprints() throws {
        let renamed = baseline.replacingOccurrences(of: "protocol Service", with: "protocol Other")

        #expect(try fingerprint(of: renamed) != fingerprint(of: baseline))
    }

    @Test func twoWhereClausesHaveDifferentFingerprints() throws {
        // Each inherited protocol is a slot in the witness table.
        let named = baseline.replacingOccurrences(of: "Service {", with: "Service where Self: Named {")
        let aged = baseline.replacingOccurrences(of: "Service {", with: "Service where Self: Aged {")

        #expect(try fingerprint(of: named) != fingerprint(of: aged))
    }

    @Test func optingOutOfInheritedIsolationChangesTheFingerprint() throws {
        let isolated = """
        @DyLibInterface(proxy: false)
        public protocol Service: MainActorService {
            func ping()
        }
        """
        let nonisolated = isolated.replacingOccurrences(
            of: "public protocol", with: "public nonisolated protocol"
        )

        #expect(try fingerprint(of: isolated) != fingerprint(of: nonisolated))
    }

    @Test func theFingerprintIsCompiledIntoEveryModuleThatReadsIt() throws {
        // Without the attribute a plugin would ask the interface module it
        // meets at load time, which always agrees with the host.
        #expect(try expandedSpec(of: baseline).contains(
            "@_alwaysEmitIntoClient public static var interfaceFingerprint: UInt64 {"
        ))
    }

    @Test func anExportPassesItsOwnABIAndFingerprintToTheEntry() throws {
        let export = try expandedExport(of: """
        @DyLibExport(Service.self)
        public struct Local: Service {}
        """)

        // A literal, and a read of the spec from the plugin's own module.
        #expect(export.contains("abiVersion: 2,"))
        #expect(export.contains("interfaceFingerprint: ServicePluginSpec.interfaceFingerprint,"))
    }
}

// MARK: - Support

private struct Edit: CustomTestStringConvertible, Sendable {
    let testDescription: String
    let protocolSource: String

    init(_ name: String, _ protocolSource: String) {
        self.testDescription = name
        self.protocolSource = protocolSource
    }
}

private func expandedSpec(of source: String) throws -> String {
    let file = Parser.parse(source: source)
    let declaration = try #require(file.statements.first?.item.as(ProtocolDeclSyntax.self))
    let attribute = try #require(declaration.attributes.first?.as(AttributeSyntax.self))
    let peers = try DyLibInterfaceMacro.expansion(
        of: attribute,
        providingPeersOf: declaration,
        in: BasicMacroExpansionContext()
    )
    return try #require(peers.first).formatted().description
}

private func expandedExport(of source: String) throws -> String {
    let file = Parser.parse(source: source)
    let declaration = try #require(file.statements.first?.item.as(StructDeclSyntax.self))
    let attribute = try #require(declaration.attributes.first?.as(AttributeSyntax.self))
    let peers = try DyLibExportMacro.expansion(
        of: attribute,
        providingPeersOf: declaration,
        in: BasicMacroExpansionContext()
    )
    return try #require(peers.first).formatted().description
}

/// The literal the generated spec returns from `interfaceFingerprint`.
private func fingerprint(of protocolSource: String) throws -> String {
    let spec = try expandedSpec(of: protocolSource)
    let declaration = try #require(spec.range(of: "interfaceFingerprint: UInt64 {"))
    let body = spec[declaration.upperBound...]
    let end = try #require(body.firstIndex(of: "}"))
    return body[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
}
