// Regression tests for the lazy proxy that `@DyLibInterface` generates.
//
// Each case is one protocol requirement and the exact member the proxy must
// forward it with, so a failure names the requirement that regressed. To cover
// a new kind of requirement, add one row.
//
// These check the generated text. `Tests/DynastyProxyTests` compiles the same
// shapes in Swift 6 mode and calls them, which is what proves they conform.

import SwiftDiagnostics
import SwiftParser
import SwiftSyntax
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacros
import Testing
@testable import DynastyMacros

// MARK: - Requirements the proxy forwards

private let forwardedRequirements: [Forwarded] = [
    Forwarded(
        "a plain method traps if the plugin cannot load",
        requirement: "func ping() -> String",
        proxyMember: """
        public func ping() -> String {
            _resolved().ping()
        }
        """
    ),
    Forwarded(
        "a throwing method rethrows the load failure",
        requirement: "func fetch(_ id: Int) throws -> String",
        proxyMember: """
        public func fetch(_ id: Int) throws -> String {
            try (try _resolve()).fetch(id)
        }
        """
    ),
    Forwarded(
        "an async throwing method rethrows the load failure",
        requirement: "func load() async throws -> Int",
        proxyMember: """
        public func load() async throws -> Int {
            try await (try _resolve()).load()
        }
        """
    ),
    Forwarded(
        "rethrows cannot carry a load failure, so it traps and forwards the body's error",
        requirement: "func each(_ body: (Int) throws -> Void) rethrows",
        proxyMember: """
        public func each(_ body: (Int) throws -> Void) rethrows {
            try _resolved().each(body)
        }
        """
    ),
    Forwarded(
        "typed throws cannot carry a load failure, so it traps and keeps its error type",
        requirement: "func typed() throws(ServiceError) -> Int",
        proxyMember: """
        public func typed() throws(ServiceError) -> Int {
            try _resolved().typed()
        }
        """
    ),
    Forwarded(
        "throws(any Error) is ordinary throws",
        requirement: "func anyTyped() throws(any Error) -> Int",
        proxyMember: """
        public func anyTyped() throws(any Error) -> Int {
            try (try _resolve()).anyTyped()
        }
        """
    ),
    Forwarded(
        "throws(Never) cannot throw at all",
        requirement: "func never() throws(Never) -> Int",
        proxyMember: """
        public func never() throws(Never) -> Int {
            _resolved().never()
        }
        """
    ),
    Forwarded(
        "a global-actor attribute is kept",
        requirement: "@MainActor func render() -> String",
        proxyMember: """
        @MainActor
        public func render() -> String {
            _resolved().render()
        }
        """
    ),
    Forwarded(
        "@discardableResult is kept",
        requirement: "@discardableResult func bump() -> Int",
        proxyMember: """
        @discardableResult
        public func bump() -> Int {
            _resolved().bump()
        }
        """
    ),
    Forwarded(
        "@available is kept, alongside other attributes",
        requirement: "@available(macOS 12, *) @MainActor func modern() -> String",
        proxyMember: """
        @available(macOS 12, *)
        @MainActor
        public func modern() -> String {
            _resolved().modern()
        }
        """
    ),
    Forwarded(
        "labels, defaults, inout and generics are forwarded",
        requirement: "func render<T>(_ value: T, count: Int = 1, into buffer: inout String) where T: Sendable",
        proxyMember: """
        public func render<T>(_ value: T, count: Int, into buffer: inout String) where T: Sendable {
            _resolved().render(value, count: count, into: &buffer)
        }
        """
    ),
    Forwarded(
        "a get-only property",
        requirement: "var name: String { get }",
        proxyMember: """
        public var name: String {
            _resolved().name
        }
        """
    ),
    Forwarded(
        "a property keeps its attributes",
        requirement: "@MainActor var title: String { get }",
        proxyMember: """
        @MainActor
        public var title: String {
            _resolved().title
        }
        """
    ),
    Forwarded(
        "an async throwing getter rethrows the load failure",
        requirement: "var remoteName: String { get async throws }",
        proxyMember: """
        public var remoteName: String {
            get async throws {
                try await (try _resolve()).remoteName
            }
        }
        """
    ),
    Forwarded(
        "a typed-throws getter traps and keeps its error type",
        requirement: "var typedValue: Int { get throws(ServiceError) }",
        proxyMember: """
        public var typedValue: Int {
            get throws(ServiceError) {
                try _resolved().typedValue
            }
        }
        """
    ),
]

// MARK: - Interfaces the proxy cannot represent

private let rejectedInterfaces: [Rejected] = [
    Rejected(
        "variadic parameters",
        protocolSource: "public protocol Service { func log(_ items: Any...) }",
        diagnostic: "requirement 'log': variadic parameters cannot be forwarded"
    ),
    Rejected(
        "mutating methods",
        protocolSource: "public protocol Service { mutating func update() }",
        diagnostic: "requirement 'update': mutating function requirements are unsupported"
    ),
    Rejected(
        "static methods",
        protocolSource: "public protocol Service { static func make() -> Self }",
        diagnostic: "requirement 'make': static requirements are unsupported"
    ),
    Rejected(
        "settable properties",
        protocolSource: "public protocol Service { var name: String { get set } }",
        diagnostic: "requirement 'name': settable property requirements are unsupported"
    ),
    Rejected(
        "initializers",
        protocolSource: "public protocol Service { init() }",
        diagnostic: "requirement 'init': initializer requirements are unsupported"
    ),
    Rejected(
        "subscripts",
        protocolSource: "public protocol Service { subscript(index: Int) -> Int { get } }",
        diagnostic: "requirement 'subscript': subscript requirements are unsupported"
    ),
    Rejected(
        "associated types",
        protocolSource: "public protocol Service { associatedtype Item }",
        diagnostic: "requirement 'Item': associated type requirements are unsupported"
    ),
    Rejected(
        "an inherited protocol, whose requirements a macro cannot see",
        protocolSource: "public protocol Service: Identifiable { func ping() }",
        diagnostic: "inherited protocol 'Identifiable': a macro cannot see the requirements of an inherited protocol"
    ),
    Rejected(
        "an inherited protocol inside a composition",
        protocolSource: "public protocol Service: Sendable & Swift.Equatable { func ping() }",
        diagnostic: "inherited protocol 'Equatable': a macro cannot see the requirements of an inherited protocol"
    ),
    Rejected(
        "a class constraint, because the proxy is a struct",
        protocolSource: "public protocol Service: AnyObject { func ping() }",
        diagnostic: "inherited constraint 'AnyObject': the proxy is a struct and cannot satisfy a class or actor constraint"
    ),
]

// MARK: - Tests

@Suite struct ProxyForwardingTests {
    @Test(arguments: forwardedRequirements)
    fileprivate func requirementIsForwarded(_ example: Forwarded) throws {
        let expansion = try expandInterface("""
        @DyLibInterface
        public protocol Service {
            \(example.requirement)
        }
        """)
        #expect(expansion.diagnostics == [])
        #expect(try expansion.forwardingMembers() == [example.proxyMember])
    }

    @Test(arguments: rejectedInterfaces)
    fileprivate func interfaceIsRejectedWithANamedDiagnostic(_ example: Rejected) throws {
        let expansion = try expandInterface("@DyLibInterface \(example.protocolSource)")
        #expect(expansion.diagnostics == [
            "@DyLibInterface cannot generate a lazy proxy for \(example.diagnostic). "
                + "Mark the interface @DyLibInterface(proxy: false) to suppress proxy generation.",
        ])
        #expect(expansion.proxy == nil, "No proxy is generated, so the error is the only one the user sees")
        #expect(expansion.spec != nil, "The spec does not depend on the proxy")
    }

    @Test func proxyFalseSilencesEveryRejection() throws {
        for example in rejectedInterfaces {
            let expansion = try expandInterface("@DyLibInterface(proxy: false) \(example.protocolSource)")
            #expect(expansion.diagnostics == [], "\(example.name)")
            #expect(expansion.proxy == nil)
        }
    }

    @Test func plainInterfaceStoresAResolverThatAnyContextCanSet() throws {
        let expansion = try expandInterface("""
        @DyLibInterface
        public protocol Service { func ping() }
        """)
        #expect(try expansion.proxyHeader() == """
        public struct ServiceLazyProxy: Service {
            nonisolated(unsafe) private let _resolve: () throws -> any Service

            nonisolated public init(_ resolve: @escaping () throws -> any Service) {
                self._resolve = resolve
            }
        """)
    }

    @Test(arguments: ["Sendable", "Swift.Sendable", "Sendable & Copyable"])
    func sendableInterfaceGetsASendableResolver(_ inherited: String) throws {
        let expansion = try expandInterface("""
        @DyLibInterface
        public protocol Service: \(inherited) { func ping() }
        """)
        #expect(expansion.diagnostics == [])
        #expect(try expansion.proxyHeader() == """
        public struct ServiceLazyProxy: Service {
            nonisolated private let _resolve: @Sendable () throws -> any Service

            nonisolated public init(_ resolve: @escaping @Sendable () throws -> any Service) {
                self._resolve = resolve
            }
        """)
    }

    @Test func availabilityOfTheInterfaceIsCopiedToTheSpecAndTheProxy() throws {
        let expansion = try expandInterface("""
        @available(macOS 12, iOS 15, *)
        @DyLibInterface
        public protocol Service { func ping() }
        """)
        #expect(try #require(expansion.spec).hasPrefix("""
        @available(macOS 12, iOS 15, *)
        public enum ServicePluginSpec: DyLibPluginSpec {
        """))
        #expect(try #require(expansion.proxy).hasPrefix("""
        @available(macOS 12, iOS 15, *)
        public struct ServiceLazyProxy: Service {
        """))
    }
}

// MARK: - Support

private struct Forwarded: CustomTestStringConvertible, Sendable {
    let testDescription: String
    let requirement: String
    let proxyMember: String

    init(_ name: String, requirement: String, proxyMember: String) {
        self.testDescription = name
        self.requirement = requirement
        self.proxyMember = proxyMember
    }
}

private struct Rejected: CustomTestStringConvertible, Sendable {
    let name: String
    let protocolSource: String
    let diagnostic: String
    var testDescription: String { name }

    init(_ name: String, protocolSource: String, diagnostic: String) {
        self.name = name
        self.protocolSource = protocolSource
        self.diagnostic = diagnostic
    }
}

/// What `@DyLibInterface` produced for one protocol, as printed source.
private struct InterfaceExpansion {
    let spec: String?
    let proxy: String?
    let diagnostics: [String]

    /// The proxy up to and including its initializer.
    func proxyHeader() throws -> String {
        let proxy = try #require(proxy)
        let end = try #require(proxy.range(of: "\n\n    private func _resolved()"))
        return String(proxy[..<end.lowerBound])
    }

    /// The members that forward protocol requirements: everything after the
    /// fixed `_resolved()` helper, each dedented to column zero.
    func forwardingMembers() throws -> [String] {
        let proxy = try #require(proxy)
        let helperEnd = try #require(proxy.range(of: "\n        }\n    }\n\n"))
        return proxy[helperEnd.upperBound...]
            .dropLast("\n}".count)
            .components(separatedBy: "\n\n")
            .map { member in
                member
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map { $0.hasPrefix("    ") ? $0.dropFirst(4) : $0 }
                    .joined(separator: "\n")
            }
    }
}

private func expandInterface(_ source: String) throws -> InterfaceExpansion {
    let file = Parser.parse(source: source)
    let declaration = try #require(file.statements.first?.item.as(ProtocolDeclSyntax.self))
    let attribute = try #require(declaration.attributes.lazy
        .compactMap { $0.as(AttributeSyntax.self) }
        .first { $0.attributeName.trimmedDescription == "DyLibInterface" })
    let context = BasicMacroExpansionContext()
    let peers = try DyLibInterfaceMacro
        .expansion(of: attribute, providingPeersOf: declaration, in: context)
        .map { $0.formatted().description }
    return InterfaceExpansion(
        spec: peers.first { $0.contains("PluginSpec: DyLibPluginSpec") },
        proxy: peers.first { $0.contains("LazyProxy: ") },
        diagnostics: context.diagnostics.map(\.message)
    )
}
