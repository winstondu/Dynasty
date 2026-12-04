// Regression tests for the lazy proxy that `@DyLibInterface` generates.
//
// Each case is one protocol requirement and the exact member the proxy must
// forward it with, so a failure names the requirement that regressed. To cover
// a new kind of requirement, add one row. The members are printed through
// swift-syntax's formatter, which is why a subscript reads `self._resolved() [index]`.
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
            self._resolved().ping()
        }
        """
    ),
    Forwarded(
        "a throwing method rethrows the load failure",
        requirement: "func fetch(_ id: Int) throws -> String",
        proxyMember: """
        public func fetch(_ id: Int) throws -> String {
            try (try self._resolve()).fetch(id)
        }
        """
    ),
    Forwarded(
        "an async throwing method rethrows the load failure",
        requirement: "func load() async throws -> Int",
        proxyMember: """
        public func load() async throws -> Int {
            try await (try self._resolve()).load()
        }
        """
    ),
    Forwarded(
        "rethrows cannot carry a load failure, so it traps and forwards the body's error",
        requirement: "func each(_ body: (Int) throws -> Void) rethrows",
        proxyMember: """
        public func each(_ body: (Int) throws -> Void) rethrows {
            try self._resolved().each(body)
        }
        """
    ),
    Forwarded(
        "typed throws cannot carry a load failure, so it traps and keeps its error type",
        requirement: "func typed() throws(ServiceError) -> Int",
        proxyMember: """
        public func typed() throws(ServiceError) -> Int {
            try self._resolved().typed()
        }
        """
    ),
    Forwarded(
        "throws(any Error) is ordinary throws",
        requirement: "func anyTyped() throws(any Error) -> Int",
        proxyMember: """
        public func anyTyped() throws(any Error) -> Int {
            try (try self._resolve()).anyTyped()
        }
        """
    ),
    Forwarded(
        "throws(Never) cannot throw at all",
        requirement: "func never() throws(Never) -> Int",
        proxyMember: """
        public func never() throws(Never) -> Int {
            self._resolved().never()
        }
        """
    ),
    Forwarded(
        "a global-actor attribute is kept",
        requirement: "@MainActor func render() -> String",
        proxyMember: """
        @MainActor
        public func render() -> String {
            self._resolved().render()
        }
        """
    ),
    Forwarded(
        "@discardableResult is kept",
        requirement: "@discardableResult func bump() -> Int",
        proxyMember: """
        @discardableResult
        public func bump() -> Int {
            self._resolved().bump()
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
            self._resolved().modern()
        }
        """
    ),
    Forwarded(
        "labels, defaults, inout and generics are forwarded",
        requirement: "func render<T>(_ value: T, count: Int = 1, into buffer: inout String) where T: Sendable",
        proxyMember: """
        public func render<T>(_ value: T, count: Int, into buffer: inout String) where T: Sendable {
            self._resolved().render(value, count: count, into: &buffer)
        }
        """
    ),
    Forwarded(
        "a get-only property",
        requirement: "var name: String { get }",
        proxyMember: """
        public var name: String {
            self._resolved().name
        }
        """
    ),
    Forwarded(
        "a property keeps its attributes",
        requirement: "@MainActor var title: String { get }",
        proxyMember: """
        @MainActor
        public var title: String {
            self._resolved().title
        }
        """
    ),
    Forwarded(
        "an async throwing getter rethrows the load failure",
        requirement: "var remoteName: String { get async throws }",
        proxyMember: """
        public var remoteName: String {
            get async throws {
                try await (try self._resolve()).remoteName
            }
        }
        """
    ),
    Forwarded(
        "nonisolated is kept, so the member can satisfy a requirement of an isolated interface",
        requirement: "nonisolated var label: String { get }",
        proxyMember: """
        nonisolated public var label: String {
            self._resolved().label
        }
        """
    ),
    Forwarded(
        "a typed-throws getter traps and keeps its error type",
        requirement: "var typedValue: Int { get throws(ServiceError) }",
        proxyMember: """
        public var typedValue: Int {
            get throws(ServiceError) {
                try self._resolved().typedValue
            }
        }
        """
    ),
    Forwarded(
        "a parameter whose only name is a reserved word is forwarded in backticks",
        requirement: "func value(for: Int) -> Int",
        proxyMember: """
        public func value(for: Int) -> Int {
            self._resolved().value(for: `for`)
        }
        """
    ),
    Forwarded(
        "a parameter named await is forwarded in backticks",
        requirement: "func value(await: Int) -> Int",
        proxyMember: """
        public func value(await: Int) -> Int {
            self._resolved().value(await: `await`)
        }
        """
    ),
    Forwarded(
        "a parameter named await is forwarded in backticks to an async requirement",
        requirement: "func settle(await: Bool) async throws -> Int",
        proxyMember: """
        public func settle(await: Bool) async throws -> Int {
            try await (try self._resolve()).settle(await: `await`)
        }
        """
    ),
    Forwarded(
        "a parameter with no name gets one, so it can be forwarded",
        requirement: "func difference(_: Int, minus _: Int) -> Int",
        proxyMember: """
        public func difference(_ _arg0: Int, minus _arg1: Int) -> Int {
            self._resolved().difference(_arg0, minus: _arg1)
        }
        """
    ),
    Forwarded(
        "a generated parameter name skips existing local names",
        requirement: "func combine(_: Int, _ `_arg0`: Int, _ _arg0_: Int) -> Int",
        proxyMember: """
        public func combine(_ _arg0__: Int, _ `_arg0`: Int, _ _arg0_: Int) -> Int {
            self._resolved().combine(_arg0__, `_arg0`, _arg0_)
        }
        """
    ),
    Forwarded(
        "an autoclosure is forwarded by calling it, which keeps it lazy",
        requirement: "func lazily(_ value: @autoclosure () throws -> Int) rethrows -> Int",
        proxyMember: """
        public func lazily(_ value: @autoclosure () throws -> Int) rethrows -> Int {
            try self._resolved().lazily(try value())
        }
        """
    ),
    Forwarded(
        "a parameter pack is expanded again",
        requirement: "func count<each Item>(_ items: repeat each Item) -> Int",
        proxyMember: """
        public func count<each Item>(_ items: repeat each Item) -> Int {
            self._resolved().count(repeat each items)
        }
        """
    ),
    Forwarded(
        "nonisolated is kept on a method",
        requirement: "nonisolated func anywhere() -> String",
        proxyMember: """
        nonisolated public func anywhere() -> String {
            self._resolved().anywhere()
        }
        """
    ),
    Forwarded(
        "a get-only subscript with an unlabelled index",
        requirement: "subscript(index: Int) -> String { get }",
        proxyMember: """
        public subscript(index: Int) -> String {
            self._resolved() [index]
        }
        """
    ),
    Forwarded(
        "a subscript labels only the indices that have two names",
        requirement: "subscript(row row: Int, column: Int, _ flag: Bool) -> Int { get }",
        proxyMember: """
        public subscript(row row: Int, column: Int, _ flag: Bool) -> Int {
            self._resolved() [row: row, column, flag]
        }
        """
    ),
    Forwarded(
        "a generic subscript keeps its parameters, where clause and attributes",
        requirement: "@MainActor subscript<Key>(key key: Key) -> Int where Key: Hashable { get }",
        proxyMember: """
        @MainActor
        public subscript <Key>(key key: Key) -> Int where Key: Hashable {
            self._resolved() [key: key]
        }
        """
    ),
    Forwarded(
        "a throwing subscript rethrows the load failure",
        requirement: "subscript(checked index: Int) -> String { get async throws }",
        proxyMember: """
        public subscript(checked index: Int) -> String {
            get async throws {
                try await (try self._resolve()) [checked: index]
            }
        }
        """
    ),
    Forwarded(
        "a typed-throws subscript traps and keeps its error type",
        requirement: "subscript(typed index: Int) -> Int { get throws(ServiceError) }",
        proxyMember: """
        public subscript(typed index: Int) -> Int {
            get throws(ServiceError) {
                try self._resolved() [typed: index]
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
        diagnostic: "requirement 'name': settable requirements are unsupported, "
            + "because a write through the proxy would be lost on a value-type plugin"
    ),
    Rejected(
        "mutating getters",
        protocolSource: "public protocol Service { var next: Int { mutating get } }",
        diagnostic: "requirement 'next': mutating getters are unsupported"
    ),
    Rejected(
        "initializers",
        protocolSource: "public protocol Service { init() }",
        diagnostic: "requirement 'init': initializer requirements are unsupported"
    ),
    Rejected(
        "settable subscripts",
        protocolSource: "public protocol Service { subscript(index: Int) -> Int { get set } }",
        diagnostic: "requirement 'subscript': settable requirements are unsupported, "
            + "because a write through the proxy would be lost on a value-type plugin"
    ),
    Rejected(
        "static subscripts",
        protocolSource: "public protocol Service { static subscript(index: Int) -> Int { get } }",
        diagnostic: "requirement 'subscript': static requirements are unsupported"
    ),
    Rejected(
        "variadic subscripts",
        protocolSource: "public protocol Service { subscript(indices: Int...) -> Int { get } }",
        diagnostic: "requirement 'subscript': variadic parameters cannot be forwarded"
    ),
    Rejected(
        "parameter-pack subscripts",
        protocolSource: "public protocol Service { subscript<each Item>(_ items: repeat each Item) -> Int { get } }",
        diagnostic: "requirement 'subscript': parameter packs in subscript indices cannot be forwarded"
    ),
    Rejected(
        "a method that returns Self",
        protocolSource: "public protocol Service { func copy() -> Self }",
        diagnostic: "requirement 'copy': 'Self' is the plugin's own type, which the proxy cannot produce or accept"
    ),
    Rejected(
        "a method that takes Self",
        protocolSource: "public protocol Service { func matches(_ other: Self) -> Bool }",
        diagnostic: "requirement 'matches': 'Self' is the plugin's own type, which the proxy cannot produce or accept"
    ),
    Rejected(
        "a property of type Self",
        protocolSource: "public protocol Service { var parent: Self? { get } }",
        diagnostic: "requirement 'parent': 'Self' is the plugin's own type, which the proxy cannot produce or accept"
    ),
    Rejected(
        "a subscript that returns Self",
        protocolSource: "public protocol Service { subscript(index: Int) -> Self { get } }",
        diagnostic: "requirement 'subscript': 'Self' is the plugin's own type, which the proxy cannot produce or accept"
    ),
    Rejected(
        "requirements inside #if, which a macro cannot evaluate",
        protocolSource: """
        public protocol Service {
            #if DEBUG
            func debug()
            #endif
        }
        """,
        diagnostic: "conditional block '#if': a macro cannot tell which requirements a conditional compilation block declares"
    ),
    Rejected(
        "requirements declared by another macro",
        protocolSource: "public protocol Service { #requirements() }",
        diagnostic: "macro '#requirements': a macro cannot see the requirements another macro declares"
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
        "an inherited protocol in a where clause",
        protocolSource: "public protocol Service where Self: Identifiable { func ping() }",
        diagnostic: "inherited protocol 'Identifiable': a macro cannot see the requirements of an inherited protocol"
    ),
    Rejected(
        "a class constraint, because a proxy object would not be the plugin object",
        protocolSource: "public protocol Service: AnyObject { func ping() }",
        diagnostic: "inherited constraint 'AnyObject': \(notThePluginObject)"
    ),
    Rejected(
        "a class constraint in a where clause",
        protocolSource: "public protocol Service where Self: AnyObject { func ping() }",
        diagnostic: "inherited constraint 'AnyObject': \(notThePluginObject)"
    ),
    Rejected(
        "a class-constrained interface with a settable property, for the class constraint first",
        protocolSource: "public protocol Service: AnyObject { var name: String { get set } }",
        diagnostics: [
            "inherited constraint 'AnyObject': \(notThePluginObject)",
            "requirement 'name': settable requirements are unsupported, "
                + "because a write through the proxy would be lost on a value-type plugin",
        ]
    ),
    Rejected(
        "an @objc protocol, which is class-constrained without saying so",
        protocolSource: "@objc public protocol Service { func ping() }",
        diagnostic: "attribute '@objc': \(notThePluginObject)"
    ),
    Rejected(
        "an actor constraint",
        protocolSource: "public protocol Service: Actor { func ping() }",
        diagnostic: "inherited constraint 'Actor': a proxy would be a different actor from the plugin, "
            + "with its own identity and isolation"
    ),
]

private let notThePluginObject = "a proxy would be a different object from the plugin, "
    + "so identity (===), weak references and ObjectIdentifier would not refer to it"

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
        #expect(expansion.diagnostics == example.diagnostics.map {
            "@DyLibInterface cannot generate a lazy proxy for \($0). "
                + "Mark the interface @DyLibInterface(proxy: false) to suppress proxy generation."
        })
        #expect(expansion.proxy == nil, "No proxy is generated, so the error is the only one the user sees")
        #expect(expansion.spec != nil, "The spec does not depend on the proxy")
    }

    // swift-syntax 604 parses a list of modifiers on an accessor, and its
    // deprecated `modifier` returns only the first, so `mutating` second in
    // line would be missed and the getter forwarded. Earlier swift-syntax
    // parses one modifier per accessor; the second one makes this not an
    // accessor block at all, and the requirement is still rejected, for that
    // reason. (`nonisolated` is not an accessor modifier in any version, so
    // `nonisolated mutating get` takes that second path everywhere.)
    @Test func aMutatingGetterIsRejectedWhenAnotherModifierComesFirst() throws {
        let expansion = try expandInterface(
            "@DyLibInterface public protocol Service { var next: Int { borrowing mutating get } }"
        )
        #if canImport(SwiftSyntax604)
        let reason = "requirement 'next': mutating getters are unsupported"
        #else
        let reason = "requirement 'next': only get-only requirements are supported"
        #endif
        #expect(expansion.diagnostics == [
            "@DyLibInterface cannot generate a lazy proxy for \(reason). "
                + "Mark the interface @DyLibInterface(proxy: false) to suppress proxy generation."
        ])
        #expect(expansion.proxy == nil)
    }

    @Test func proxyFalseSilencesEveryRejection() throws {
        for example in rejectedInterfaces {
            let expansion = try expandInterface("@DyLibInterface(proxy: false) \(example.protocolSource)")
            #expect(expansion.diagnostics == [], "\(example.name)")
            #expect(expansion.proxy == nil)
        }
    }

    // `@DyLibConnect` builds `instance` by calling `ServiceLazyProxy { ... }`.
    // When there is no proxy, an unavailable function of that name makes the
    // connection fail with the reason instead of "cannot find type".

    @Test func proxyFalseLeavesAnUnavailableStandInThatSaysWhatToCallInstead() throws {
        let expansion = try expandInterface("""
        @DyLibInterface(proxy: false)
        public protocol Service { mutating func update() }
        """)
        #expect(expansion.diagnostics == [])
        #expect(expansion.standIn == """
        @available(*, unavailable, message: "Service has no lazy proxy because it is declared @DyLibInterface(proxy: false). @DyLibConnect needs one to provide 'instance'. Load the plugin with ServicePluginSpec.load(from:), or keep a DyLibLazyPlugin<ServicePluginSpec> and call loadIfNeeded().")
        public func ServiceLazyProxy(_ resolve: () throws -> any Service) -> any Service {
            fatalError()
        }
        """)
    }

    @Test func rejectedInterfaceLeavesAStandInThatRepeatsTheFirstReason() throws {
        let expansion = try expandInterface("""
        @DyLibInterface
        public protocol Service {
            mutating func update()
            init()
        }
        """)
        #expect(try #require(expansion.standIn).contains(
            "message: \"Service has no lazy proxy because of requirement 'update': "
                + "mutating function requirements are unsupported (and 1 more). @DyLibConnect needs one"
        ))
    }

    @Test func standInIsAsAvailableAsTheInterface() throws {
        let expansion = try expandInterface("""
        @available(macOS 12, iOS 15, *)
        @DyLibInterface(proxy: false)
        public protocol Service { func ping() }
        """)
        #expect(try #require(expansion.standIn).hasPrefix("""
        @available(macOS 12, iOS 15, *)
        @available(*, unavailable, message:
        """))
    }

    @Test func supportedInterfaceHasNoStandIn() throws {
        let expansion = try expandInterface("""
        @DyLibInterface
        public protocol Service { func ping() }
        """)
        #expect(expansion.standIn == nil)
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

    @Test(arguments: ["Sendable", "Swift.Sendable", "Sendable & Copyable", "Sendable & ~Copyable"])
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
        nonisolated public enum ServicePluginSpec: DyLibPluginSpec {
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
    let diagnostics: [String]
    var testDescription: String { name }

    init(_ name: String, protocolSource: String, diagnostic: String) {
        self.init(name, protocolSource: protocolSource, diagnostics: [diagnostic])
    }

    init(_ name: String, protocolSource: String, diagnostics: [String]) {
        self.name = name
        self.protocolSource = protocolSource
        self.diagnostics = diagnostics
    }
}

/// What `@DyLibInterface` produced for one protocol, as printed source.
private struct InterfaceExpansion {
    let spec: String?
    let proxy: String?
    /// The unavailable function left in the proxy's place when there is none.
    let standIn: String?
    let diagnostics: [String]

    /// The proxy up to and including its initializer.
    func proxyHeader() throws -> String {
        let proxy = try #require(proxy)
        let end = try #require(proxy.range(of: "\n\n    nonisolated private func _resolved()"))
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
        standIn: peers.first { $0.contains("func ServiceLazyProxy(") },
        diagnostics: context.diagnostics.map(\.message)
    )
}
