import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxMacros

private struct MacroDiagnostic: DiagnosticMessage {
    let message: String
    let diagnosticID: MessageID
    let severity: DiagnosticSeverity = .error

    init(_ id: String, _ message: String) {
        self.message = message
        self.diagnosticID = MessageID(domain: "DynastyMacros", id: id)
    }
}

private enum PluginNaming {
    static func specName(for protocolName: String) -> String {
        "\(protocolName)PluginSpec"
    }

    static func symbolName(for protocolName: String, version: Int) -> String {
        let base = "__dylib_entry_\(protocolName)"
        return version == 1 ? base : "\(base)_v\(version)"
    }

    static func proxyName(for protocolName: String) -> String {
        "\(protocolName)LazyProxy"
    }

    static func qualifiedSpecName(for interfaceName: String) -> String {
        var components = interfaceName.split(separator: ".").map(String.init)
        guard let protocolName = components.popLast() else { return interfaceName }
        components.append(specName(for: protocolName))
        return components.joined(separator: ".")
    }

    static func qualifiedProxyName(for interfaceName: String) -> String {
        var components = interfaceName.split(separator: ".").map(String.init)
        guard let protocolName = components.popLast() else { return interfaceName }
        components.append(proxyName(for: protocolName))
        return components.joined(separator: ".")
    }

    static func exportFunctionName(for concreteName: String) -> String {
        "__dylib_export_\(concreteName)"
    }

    /// The entry header ABI that `@DyLibExport` compiles into a plugin. It is
    /// a literal in the expansion on purpose: the plugin must report what it
    /// was built with, not what the runtime it meets at load time says.
    /// Keep in step with `DyLibABI.current` in Dynasty.
    static let entryABI = 2
}

/// A stable hash of what a protocol requires, so that a plugin compiled
/// against one body of the protocol can be told apart from another.
private enum InterfaceFingerprint {
    /// Covers the protocol's name, declaration modifiers, primary associated
    /// types, inheritance and `where` clauses, attributes, and all members in
    /// declaration order (the order fixes the witness table layout).
    /// Whitespace and comments do not count; anything else does, so a change
    /// that happens to be ABI-compatible still asks for a plugin rebuild.
    static func literal(for declaration: ProtocolDeclSyntax) -> String {
        var parts = [declaration.name.text]
        // Every supported declaration is public. Other modifiers can change
        // its requirements, for example by opting out of inherited isolation.
        parts += declaration.modifiers
            .filter { $0.name.text != "public" }
            .map { tokens(of: $0) }
        if let primaryAssociatedTypes = declaration.primaryAssociatedTypeClause {
            parts.append(tokens(of: primaryAssociatedTypes))
        }
        if let inheritance = declaration.inheritanceClause {
            parts.append(tokens(of: inheritance))
        }
        // `where Self: Named` is inheritance by another spelling: it adds a
        // slot to the witness table, and `Self: AnyObject` changes the layout
        // of `any P` itself.
        if let whereClause = declaration.genericWhereClause {
            parts.append(tokens(of: whereClause))
        }
        // `@MainActor` isolates every requirement and `@objc` changes how
        // `any P` is represented. `@DyLibInterface` itself is left out: its
        // arguments say what to generate, not what the protocol requires.
        parts += declaration.attributes
            .filter { attribute in
                let name = attribute.as(AttributeSyntax.self)?.attributeName.trimmedDescription
                return name?.split(separator: ".").last != "DyLibInterface"
            }
            .map { tokens(of: $0) }
        parts += declaration.memberBlock.members.map { tokens(of: $0.decl) }

        // FNV-1a, 64-bit: the same input must hash the same in every compiler
        // run, which rules out `Hasher`.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in parts.joined(separator: "\n").utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        // Zero means "no fingerprint" on a handwritten spec.
        return "0x" + String(max(hash, 1), radix: 16)
    }

    private static func tokens(of node: some SyntaxProtocol) -> String {
        node.tokens(viewMode: .sourceAccurate).map(\.text).joined(separator: " ")
    }
}

private enum MacroArguments {
    static func list(from attribute: AttributeSyntax) -> LabeledExprListSyntax? {
        guard case .argumentList(let arguments) = attribute.arguments else { return nil }
        return arguments
    }

    static func version(
        from attribute: AttributeSyntax,
        in context: some MacroExpansionContext
    ) -> Int? {
        guard let argument = list(from: attribute)?.first(where: { $0.label?.text == "version" }) else {
            return 1
        }
        guard
            let literal = argument.expression.as(IntegerLiteralExprSyntax.self),
            let value = Int(literal.literal.text),
            value >= 1
        else {
            context.diagnose(Diagnostic(
                node: Syntax(argument.expression),
                message: MacroDiagnostic("version.invalid", "version must be an integer literal greater than or equal to 1")
            ))
            return nil
        }
        return value
    }

    static func proxyEnabled(
        from attribute: AttributeSyntax,
        in context: some MacroExpansionContext
    ) -> Bool? {
        guard let argument = list(from: attribute)?.first(where: { $0.label?.text == "proxy" }) else {
            return true
        }
        guard let literal = argument.expression.as(BooleanLiteralExprSyntax.self) else {
            context.diagnose(Diagnostic(
                node: Syntax(argument.expression),
                message: MacroDiagnostic("proxy.invalid", "proxy must be a boolean literal")
            ))
            return nil
        }
        return literal.literal.tokenKind == .keyword(.true)
    }
}

private func isNested(in context: some MacroExpansionContext) -> Bool {
    context.lexicalContext.contains { syntax in
        syntax.is(StructDeclSyntax.self)
            || syntax.is(ClassDeclSyntax.self)
            || syntax.is(EnumDeclSyntax.self)
            || syntax.is(ActorDeclSyntax.self)
            || syntax.is(ProtocolDeclSyntax.self)
            || syntax.is(ExtensionDeclSyntax.self)
    }
}

public struct DyLibInterfaceMacro: PeerMacro {
    private struct ProxyMember {
        let declaration: String
    }

    private struct UnsupportedRequirement: Error {
        var kind = "requirement"
        let name: String
        let reason: String
        let node: Syntax
    }

    /// How a forwarding body reaches the plugin and which effect keywords it needs.
    private struct Forwarding {
        /// `(try self._resolve())` rethrows a load failure; `self._resolved()` traps on it.
        let resolve: String
        let effectPrefix: String

        init(isAsync: Bool, throwsClause: ThrowsClauseSyntax?) {
            let thrownType = throwsClause?.type?.trimmedDescription
            let canThrow = throwsClause != nil && thrownType != "Never"
            // Only an untyped `throws` can carry a DyLibError. `rethrows` and
            // typed throws have no room for one, so a load failure traps there.
            let propagatesLoadFailure = canThrow
                && throwsClause?.throwsSpecifier.tokenKind == .keyword(.throws)
                && (thrownType == nil || ["any Error", "any Swift.Error"].contains(thrownType))
            resolve = propagatesLoadFailure ? "(try self._resolve())" : "self._resolved()"
            effectPrefix = (canThrow ? "try " : "") + (isAsync ? "await " : "")
        }
    }

    /// What the protocol's inherited constraints mean for its proxy. They come
    /// from the inheritance clause and from `where Self: ...`.
    private struct Inheritance {
        var isSendable = false
        var unsupported: [UnsupportedRequirement] = []

        init(_ protocolDeclaration: ProtocolDeclSyntax) {
            var constraints = protocolDeclaration.inheritanceClause?.inheritedTypes.map(\.type) ?? []
            for requirement in protocolDeclaration.genericWhereClause?.requirements ?? [] {
                if case .conformanceRequirement(let conformance) = requirement.requirement,
                   conformance.leftType.trimmedDescription == "Self" {
                    constraints.append(conformance.rightType)
                }
            }
            for constraint in constraints {
                for name in constraint.trimmedDescription.split(separator: "&") {
                    var name = name.filter { !$0.isWhitespace }
                    if name.hasPrefix("Swift.") { name.removeFirst("Swift.".count) }
                    switch name {
                    case "Sendable":
                        isSendable = true
                    case "Copyable", "~Copyable", "Escapable", "SendableMetatype":
                        break
                    case "AnyObject", "class":
                        unsupported.append(UnsupportedRequirement(
                            kind: "inherited constraint",
                            name: name,
                            reason: Self.classConstraintReason,
                            node: Syntax(constraint)
                        ))
                    case "Actor", "AnyActor":
                        unsupported.append(UnsupportedRequirement(
                            kind: "inherited constraint",
                            name: name,
                            reason: "a proxy would be a different actor from the plugin, with its own identity and isolation",
                            node: Syntax(constraint)
                        ))
                    default:
                        unsupported.append(UnsupportedRequirement(
                            kind: "inherited protocol",
                            name: name,
                            reason: "a macro cannot see the requirements of an inherited protocol",
                            node: Syntax(constraint)
                        ))
                    }
                }
            }
            // `@objc` makes a protocol class-constrained without saying so.
            for attribute in protocolDeclaration.attributes {
                if let attribute = attribute.as(AttributeSyntax.self),
                   attribute.attributeName.trimmedDescription == "objc" {
                    unsupported.append(UnsupportedRequirement(
                        kind: "attribute",
                        name: "@objc",
                        reason: Self.classConstraintReason,
                        node: Syntax(attribute)
                    ))
                }
            }
        }

        /// A class proxy could forward setters, but every `instance` would be
        /// a new object that is not the plugin, so there is no coherent proxy.
        private static let classConstraintReason =
            "a proxy would be a different object from the plugin, so identity (===), weak references and ObjectIdentifier would not refer to it"
    }

    /// A parameter clause rewritten so every parameter has a usable name, and
    /// the argument list that forwards those parameters.
    private struct ForwardedParameters {
        let clause: FunctionParameterClauseSyntax
        let arguments: String

        /// A function labels an argument with a parameter's only name; a
        /// subscript labels it only when the parameter has two names.
        init(_ originalClause: FunctionParameterClauseSyntax, isSubscript: Bool) {
            var localNames = Set(originalClause.parameters.map { parameter in
                (parameter.secondName ?? parameter.firstName).text.filter { $0 != "`" }
            })
            var arguments: [String] = []
            var parameters: [FunctionParameterSyntax] = []
            for (index, original) in originalClause.parameters.enumerated() {
                var parameter = original
                if parameter.defaultValue != nil {
                    parameter = parameter
                        .with(\.type, parameter.type.trimmed)
                        .with(\.defaultValue, nil)
                }

                let localToken = parameter.secondName ?? parameter.firstName
                var local = localToken.trimmedDescription
                if local == "_" {
                    // `_: Int` and `label _: Int` name nothing to forward.
                    local = "_arg\(index)"
                    while !localNames.insert(local).inserted {
                        local += "_"
                    }
                    parameter = parameter
                        .with(\.firstName, parameter.firstName.with(\.trailingTrivia, .space))
                        .with(\.secondName, .identifier(local))
                } else if Self.reservedWords.contains(local) {
                    // `for: Int` is a legal parameter, but its name needs
                    // backticks to be used as a value.
                    local = "`\(local)`"
                }

                var value = local
                let type = parameter.type
                if type.trimmedDescription.hasPrefix("inout ") {
                    value = "&\(local)"
                } else if type.is(PackExpansionTypeSyntax.self) {
                    value = "repeat each \(local)"
                } else if let attributed = type.as(AttributedTypeSyntax.self),
                          attributed.attributes.contains(where: {
                              $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "autoclosure"
                          }) {
                    // An autoclosure parameter is forwarded by calling it
                    // inside the new autoclosure the callee builds.
                    let effects = attributed.baseType.as(FunctionTypeSyntax.self)?.effectSpecifiers
                    value = (effects?.throwsClause != nil ? "try " : "")
                        + (effects?.asyncSpecifier != nil ? "await " : "")
                        + "\(local)()"
                }

                let hasLabel = parameter.firstName.text != "_"
                    && (!isSubscript || original.secondName != nil)
                arguments.append(hasLabel ? "\(parameter.firstName.trimmedDescription): \(value)" : value)
                parameters.append(parameter)
            }
            self.clause = originalClause.with(\.parameters, FunctionParameterListSyntax(parameters))
            self.arguments = arguments.joined(separator: ", ")
        }

        /// Words that are legal as a parameter's only name but not as an
        /// expression. The parser reports them as plain identifiers there.
        /// `await` is a contextual keyword, and it starts an expression.
        private static let reservedWords: Set<String> = [
            "Any", "Self", "as", "associatedtype", "await", "break", "case", "catch", "class", "continue",
            "default", "defer", "deinit", "do", "else", "enum", "extension", "fallthrough", "false",
            "fileprivate", "for", "func", "guard", "if", "import", "in", "init", "inout", "internal",
            "is", "let", "nil", "operator", "precedencegroup", "private", "protocol", "public",
            "repeat", "rethrows", "return", "self", "static", "struct", "subscript", "super",
            "switch", "throw", "throws", "true", "try", "typealias", "var", "where", "while",
        ]
    }

    /// The accessors of a property or subscript requirement, if the proxy can
    /// forward them.
    private enum ForwardedGetter {
        case getter(AccessorDeclSyntax)
        case unsupported(String)

        init(_ accessorBlock: AccessorBlockSyntax?) {
            guard
                let accessorBlock,
                case .accessors(let accessors) = accessorBlock.accessors,
                let getter = accessors.first(where: { $0.accessorSpecifier.text == "get" })
            else {
                self = .unsupported("only get-only requirements are supported")
                return
            }
            if accessors.contains(where: { $0.accessorSpecifier.text == "set" }) {
                self = .unsupported(
                    "settable requirements are unsupported, because a write through the proxy would be lost on a value-type plugin"
                )
            } else if Self.isMutating(getter) {
                self = .unsupported("mutating getters are unsupported")
            } else {
                self = .getter(getter)
            }
        }

        /// swift-syntax 604 keeps every modifier of an accessor in `modifiers`
        /// and deprecates `modifier`, which returns only the first, so
        /// `borrowing mutating get` would read as not mutating. Earlier
        /// versions have only `modifier`.
        private static func isMutating(_ accessor: AccessorDeclSyntax) -> Bool {
            #if canImport(SwiftSyntax604)
            accessor.modifiers.contains { $0.name.text == "mutating" }
            #else
            accessor.modifier?.name.text == "mutating"
            #endif
        }
    }

    /// `Self` in a requirement is the plugin's own type. The proxy is a
    /// different type, so it can neither produce nor accept one.
    private static func mentionsSelf(_ requirement: some SyntaxProtocol) -> Bool {
        requirement.tokens(viewMode: .sourceAccurate).contains { $0.tokenKind == .keyword(.Self) }
    }

    private static let selfReason = "'Self' is the plugin's own type, which the proxy cannot produce or accept"

    /// Modifiers a forwarding member must repeat to satisfy the requirement.
    private static func modifierPrefix(_ modifiers: DeclModifierListSyntax) -> String {
        modifiers
            .filter { $0.name.text == "nonisolated" }
            .map { "\($0.trimmedDescription) " }
            .joined()
    }

    /// Stands in for the proxy that was not generated. `@DyLibConnect` builds
    /// its `instance` by calling `<Interface>LazyProxy { ... }`, so this turns
    /// "cannot find type" into an error that says why and what to use instead.
    /// It also takes the name, so a hand-written `<Interface>LazyProxy` collides.
    private static func unavailableProxy(
        protocolName: String,
        availability: String,
        because why: String
    ) -> DeclSyntax {
        let specName = PluginNaming.specName(for: protocolName)
        let message = (
            "\(protocolName) has no lazy proxy because \(why). "
                + "@DyLibConnect needs one to provide 'instance'. Load the plugin with "
                + "\(specName).load(from:), or keep a DyLibLazyPlugin<\(specName)> and call loadIfNeeded()."
        ).filter { $0 != "\"" && $0 != "\\" && !$0.isNewline }
        return DeclSyntax(stringLiteral: """
        \(availability)@available(*, unavailable, message: "\(message)")
        public func \(PluginNaming.proxyName(for: protocolName))(_ resolve: () throws -> any \(protocolName)) -> any \(protocolName) {
            fatalError()
        }
        """)
    }

    /// Attributes copied onto a forwarding member, each on its own line.
    private static func attributePrefix(_ attributes: AttributeListSyntax) -> String {
        attributes
            .map { "\($0.trimmedDescription)\n" }
            .joined()
    }

    /// `@available` attributes of the protocol; every generated peer needs
    /// them, because each one names the protocol.
    /// A spec is a namespace of constants and loader calls. In a module whose
    /// default isolation is the main actor it would otherwise become main
    /// actor-isolated, and its conformance could then not be used by the
    /// connection's `preload()` and `withOverride`, which run off that actor.
    #if compiler(>=6.1)
    private static let nonisolated = "nonisolated "
    #else
    private static let nonisolated = ""
    #endif

    private static func availabilityPrefix(_ attributes: AttributeListSyntax) -> String {
        attributes
            .filter { $0.as(AttributeSyntax.self)?.attributeName.trimmedDescription == "available" }
            .map { "\($0.trimmedDescription)\n" }
            .joined()
    }

    public static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard let protocolDeclaration = declaration.as(ProtocolDeclSyntax.self) else {
            context.diagnose(Diagnostic(
                node: Syntax(declaration),
                message: MacroDiagnostic("interface.notProtocol", "@DyLibInterface can only be attached to a protocol")
            ))
            return []
        }
        guard !isNested(in: context) else {
            context.diagnose(Diagnostic(
                node: Syntax(protocolDeclaration.name),
                message: MacroDiagnostic("interface.notTopLevel", "@DyLibInterface must be applied to a top-level protocol")
            ))
            return []
        }
        guard protocolDeclaration.modifiers.contains(where: { $0.name.text == "public" }) else {
            context.diagnose(Diagnostic(
                node: Syntax(protocolDeclaration.name),
                message: MacroDiagnostic("interface.notPublic", "@DyLibInterface requires a public protocol")
            ))
            return []
        }

        guard
            let version = MacroArguments.version(from: node, in: context),
            let proxyEnabled = MacroArguments.proxyEnabled(from: node, in: context)
        else {
            return []
        }
        let protocolName = protocolDeclaration.name.text
        let specName = PluginNaming.specName(for: protocolName)
        let proxyName = PluginNaming.proxyName(for: protocolName)
        let symbol = PluginNaming.symbolName(for: protocolName, version: version)
        let availability = availabilityPrefix(protocolDeclaration.attributes)
        // Emitted into every module that reads it, so a plugin's entry holds
        // the fingerprint of the interface the plugin was compiled against.
        let fingerprint = InterfaceFingerprint.literal(for: protocolDeclaration)
        let spec = DeclSyntax(stringLiteral: """
        \(availability)\(Self.nonisolated)public enum \(specName): DyLibPluginSpec {
            public typealias Interface = any \(protocolName)
            public static var symbolName: String { "\(symbol)" }
            @_alwaysEmitIntoClient public static var interfaceFingerprint: UInt64 { \(fingerprint) }
            public static func load(from path: String) throws -> any \(protocolName) {
                try DyLibLoader.shared.load(\(specName).self, from: path)
            }
            public static func load(from library: DyLibLibrary) throws -> any \(protocolName) {
                try DyLibLoader.shared.load(\(specName).self, from: library)
            }
            public static func loadWithHandle(from path: String) throws -> (instance: any \(protocolName), handle: DyLibHandle) {
                try DyLibLoader.shared.loadWithHandle(\(specName).self, from: DyLibLibrary(path: path))
            }
            public static func loadWithHandle(from library: DyLibLibrary) throws -> (instance: any \(protocolName), handle: DyLibHandle) {
                try DyLibLoader.shared.loadWithHandle(\(specName).self, from: library)
            }
        }
        """)
        guard proxyEnabled else {
            return [spec, unavailableProxy(
                protocolName: protocolName,
                availability: availability,
                because: "it is declared @DyLibInterface(proxy: false)"
            )]
        }

        let inheritance = Inheritance(protocolDeclaration)
        var proxyMembers: [ProxyMember] = []
        var unsupportedRequirements = inheritance.unsupported
        for member in protocolDeclaration.memberBlock.members {
            if let function = member.decl.as(FunctionDeclSyntax.self) {
                if let unsupported = unsupportedFunction(function) {
                    unsupportedRequirements.append(unsupported)
                } else {
                    proxyMembers.append(forwardingFunction(function))
                }
            } else if let variable = member.decl.as(VariableDeclSyntax.self) {
                let result = forwardingProperties(variable)
                proxyMembers.append(contentsOf: result.members)
                unsupportedRequirements.append(contentsOf: result.unsupported)
            } else if let initializer = member.decl.as(InitializerDeclSyntax.self) {
                unsupportedRequirements.append(UnsupportedRequirement(
                    name: "init",
                    reason: "initializer requirements are unsupported",
                    node: Syntax(initializer.initKeyword)
                ))
            } else if let subscriptDeclaration = member.decl.as(SubscriptDeclSyntax.self) {
                switch forwardingSubscript(subscriptDeclaration) {
                case .success(let member): proxyMembers.append(member)
                case .failure(let unsupported): unsupportedRequirements.append(unsupported)
                }
            } else if let conditional = member.decl.as(IfConfigDeclSyntax.self) {
                unsupportedRequirements.append(UnsupportedRequirement(
                    kind: "conditional block",
                    name: "#if",
                    reason: "a macro cannot tell which requirements a conditional compilation block declares",
                    node: Syntax(conditional)
                ))
            } else if let macro = member.decl.as(MacroExpansionDeclSyntax.self) {
                unsupportedRequirements.append(UnsupportedRequirement(
                    kind: "macro",
                    name: "#\(macro.macroName.text)",
                    reason: "a macro cannot see the requirements another macro declares",
                    node: Syntax(macro)
                ))
            } else if let associatedType = member.decl.as(AssociatedTypeDeclSyntax.self) {
                unsupportedRequirements.append(UnsupportedRequirement(
                    name: associatedType.name.text,
                    reason: "associated type requirements are unsupported",
                    node: Syntax(associatedType.name)
                ))
            }
        }

        if !unsupportedRequirements.isEmpty {
            for requirement in unsupportedRequirements {
                context.diagnose(Diagnostic(
                    node: requirement.node,
                    message: MacroDiagnostic(
                        "interface.unsupportedProxyRequirement",
                        "@DyLibInterface cannot generate a lazy proxy for \(requirement.kind) '\(requirement.name)': \(requirement.reason). Mark the interface @DyLibInterface(proxy: false) to suppress proxy generation."
                    )
                ))
            }
            let first = unsupportedRequirements[0]
            let others = unsupportedRequirements.count - 1
            return [spec, unavailableProxy(
                protocolName: protocolName,
                availability: availability,
                because: "of \(first.kind) '\(first.name)': \(first.reason)"
                    + (others > 0 ? " (and \(others) more)" : "")
            )]
        }

        let forwardedDeclarations = proxyMembers
            .map(\.declaration)
            .joined(separator: "\n\n")
        let forwardedSection = forwardedDeclarations.isEmpty
            ? ""
            : "\n\n\(forwardedDeclarations)"
        // A Sendable interface needs a Sendable proxy, so its resolver must be too.
        let resolver = "\(inheritance.isSendable ? "@Sendable " : "")() throws -> any \(protocolName)"
        // A global-actor protocol makes its proxy infer that isolation, which the
        // macro cannot see. Keeping the resolver and the initializer nonisolated
        // lets a connection build the proxy from any context either way; the
        // resolver is only ever called from the proxy's own members.
        let storage = inheritance.isSendable ? "nonisolated" : "nonisolated(unsafe)"
        let proxy = DeclSyntax(stringLiteral: """
        \(availability)public struct \(proxyName): \(protocolName) {
            \(storage) private let _resolve: \(resolver)

            nonisolated public init(_ resolve: @escaping \(resolver)) {
                self._resolve = resolve
            }

            nonisolated private func _resolved() -> any \(protocolName) {
                do {
                    return try _resolve()
                } catch {
                    fatalError("DyLib plugin for \(protocolName) failed to load: \\(error.localizedDescription)")
                }
            }\(forwardedSection)
        }
        """)
        return [spec, proxy]
    }

    private static func unsupportedFunction(_ function: FunctionDeclSyntax) -> UnsupportedRequirement? {
        if function.modifiers.contains(where: { ["static", "class"].contains($0.name.text) }) {
            return UnsupportedRequirement(
                name: function.name.text,
                reason: "static requirements are unsupported",
                node: Syntax(function.name)
            )
        }
        if function.modifiers.contains(where: { $0.name.text == "mutating" }) {
            return UnsupportedRequirement(
                name: function.name.text,
                reason: "mutating function requirements are unsupported",
                node: Syntax(function.name)
            )
        }
        if function.signature.parameterClause.parameters.contains(where: { $0.ellipsis != nil }) {
            return UnsupportedRequirement(
                name: function.name.text,
                reason: "variadic parameters cannot be forwarded",
                node: Syntax(function.name)
            )
        }
        if mentionsSelf(function) {
            return UnsupportedRequirement(
                name: function.name.text,
                reason: selfReason,
                node: Syntax(function.name)
            )
        }
        return nil
    }

    private static func forwardingFunction(_ function: FunctionDeclSyntax) -> ProxyMember {
        let parameters = ForwardedParameters(function.signature.parameterClause, isSubscript: false)
        let signature = function.signature.with(\.parameterClause, parameters.clause)
        let arguments = parameters.arguments

        let effects = function.signature.effectSpecifiers
        let forwarding = Forwarding(
            isAsync: effects?.asyncSpecifier != nil,
            throwsClause: effects?.throwsClause
        )

        let genericParameters = function.genericParameterClause?.trimmedDescription ?? ""
        let whereClause = function.genericWhereClause.map { " \($0.trimmedDescription)" } ?? ""
        return ProxyMember(declaration: """
            \(attributePrefix(function.attributes))\(modifierPrefix(function.modifiers))public func \(function.name.trimmedDescription)\(genericParameters)\(signature.trimmedDescription)\(whereClause) {
                \(forwarding.effectPrefix)\(forwarding.resolve).\(function.name.trimmedDescription)(\(arguments))
            }
            """)
    }

    private static func forwardingProperties(
        _ variable: VariableDeclSyntax
    ) -> (members: [ProxyMember], unsupported: [UnsupportedRequirement]) {
        var members: [ProxyMember] = []
        var unsupported: [UnsupportedRequirement] = []
        let isStatic = variable.modifiers.contains(where: { ["static", "class"].contains($0.name.text) })

        for binding in variable.bindings {
            let identifier = binding.pattern.as(IdentifierPatternSyntax.self)
            let name = identifier?.identifier.text ?? binding.pattern.trimmedDescription
            let diagnosticNode = identifier.map { Syntax($0.identifier) } ?? Syntax(binding.pattern)
            guard !isStatic else {
                unsupported.append(UnsupportedRequirement(
                    name: name,
                    reason: "static requirements are unsupported",
                    node: diagnosticNode
                ))
                continue
            }
            guard let type = binding.typeAnnotation?.type.trimmedDescription else {
                unsupported.append(UnsupportedRequirement(
                    name: name,
                    reason: "only get-only requirements are supported",
                    node: diagnosticNode
                ))
                continue
            }
            let getter: AccessorDeclSyntax
            switch ForwardedGetter(binding.accessorBlock) {
            case .getter(let accessor):
                getter = accessor
            case .unsupported(let reason):
                unsupported.append(UnsupportedRequirement(name: name, reason: reason, node: diagnosticNode))
                continue
            }
            guard !mentionsSelf(binding) else {
                unsupported.append(UnsupportedRequirement(name: name, reason: selfReason, node: diagnosticNode))
                continue
            }

            let forwarding = Forwarding(
                isAsync: getter.effectSpecifiers?.asyncSpecifier != nil,
                throwsClause: getter.effectSpecifiers?.throwsClause
            )
            let attributes = attributePrefix(variable.attributes) + modifierPrefix(variable.modifiers)
            let getterEffects = getter.effectSpecifiers.map { " \($0.trimmedDescription)" } ?? ""
            if getterEffects.isEmpty {
                members.append(ProxyMember(declaration: """
                    \(attributes)public var \(name): \(type) {
                        \(forwarding.effectPrefix)\(forwarding.resolve).\(name)
                    }
                    """))
            } else {
                members.append(ProxyMember(declaration: """
                    \(attributes)public var \(name): \(type) {
                        get\(getterEffects) {
                            \(forwarding.effectPrefix)\(forwarding.resolve).\(name)
                        }
                    }
                    """))
            }
        }
        return (members, unsupported)
    }

    private static func forwardingSubscript(
        _ declaration: SubscriptDeclSyntax
    ) -> Result<ProxyMember, UnsupportedRequirement> {
        func unsupported(_ reason: String) -> Result<ProxyMember, UnsupportedRequirement> {
            .failure(UnsupportedRequirement(
                name: "subscript",
                reason: reason,
                node: Syntax(declaration.subscriptKeyword)
            ))
        }
        if declaration.modifiers.contains(where: { ["static", "class"].contains($0.name.text) }) {
            return unsupported("static requirements are unsupported")
        }
        let getter: AccessorDeclSyntax
        switch ForwardedGetter(declaration.accessorBlock) {
        case .getter(let accessor): getter = accessor
        case .unsupported(let reason): return unsupported(reason)
        }
        if declaration.parameterClause.parameters.contains(where: { $0.ellipsis != nil }) {
            return unsupported("variadic parameters cannot be forwarded")
        }
        if declaration.parameterClause.parameters.contains(where: { $0.type.is(PackExpansionTypeSyntax.self) }) {
            // The compiler cannot compile the forwarding subscript expression.
            return unsupported("parameter packs in subscript indices cannot be forwarded")
        }
        if mentionsSelf(declaration) {
            return unsupported(selfReason)
        }

        let parameters = ForwardedParameters(declaration.parameterClause, isSubscript: true)
        let forwarding = Forwarding(
            isAsync: getter.effectSpecifiers?.asyncSpecifier != nil,
            throwsClause: getter.effectSpecifiers?.throwsClause
        )
        let genericParameters = declaration.genericParameterClause?.trimmedDescription ?? ""
        let whereClause = declaration.genericWhereClause.map { " \($0.trimmedDescription)" } ?? ""
        let head = attributePrefix(declaration.attributes) + modifierPrefix(declaration.modifiers)
            + "public subscript\(genericParameters)\(parameters.clause.trimmedDescription) "
            + "\(declaration.returnClause.trimmedDescription)\(whereClause)"
        let body = "\(forwarding.effectPrefix)\(forwarding.resolve)[\(parameters.arguments)]"
        guard let getterEffects = getter.effectSpecifiers else {
            return .success(ProxyMember(declaration: """
                \(head) {
                    \(body)
                }
                """))
        }
        return .success(ProxyMember(declaration: """
            \(head) {
                get \(getterEffects.trimmedDescription) {
                    \(body)
                }
            }
            """))
    }
}

public struct DyLibExportMacro: PeerMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard !isNested(in: context) else {
            context.diagnose(Diagnostic(
                node: Syntax(declaration),
                message: MacroDiagnostic("export.notTopLevel", "@DyLibExport must be applied to a top-level type")
            ))
            return []
        }
        guard
            let first = MacroArguments.list(from: node)?.first,
            first.label == nil,
            let metatype = first.expression.as(MemberAccessExprSyntax.self),
            metatype.declName.baseName.text == "self",
            let base = metatype.base
        else {
            context.diagnose(Diagnostic(
                node: Syntax(node),
                message: MacroDiagnostic("export.invalidMetatype", "@DyLibExport requires an interface metatype expression such as Animal.self")
            ))
            return []
        }
        guard let concreteName = concreteTypeName(from: declaration) else {
            context.diagnose(Diagnostic(
                node: Syntax(declaration),
                message: MacroDiagnostic("export.invalidDeclaration", "@DyLibExport can only be attached to a concrete type")
            ))
            return []
        }
        guard !isGeneric(declaration) else {
            context.diagnose(Diagnostic(
                node: Syntax(declaration),
                message: MacroDiagnostic("export.generic", "@DyLibExport cannot be applied to a generic type")
            ))
            return []
        }
        guard let version = MacroArguments.version(from: node, in: context) else { return [] }

        let interfaceName = base.trimmedDescription
        let protocolName = interfaceName.split(separator: ".").last.map(String.init) ?? interfaceName
        let specName = PluginNaming.qualifiedSpecName(for: interfaceName)
        let symbol = PluginNaming.symbolName(for: protocolName, version: version)
        let functionName = PluginNaming.exportFunctionName(for: concreteName)
        // The loader calls the factory synchronously on whichever thread loads
        // the plugin, so `init()` must be callable outside any actor. A type
        // conforming to a global-actor interface infers that actor for its
        // `init()`, and the compiler then reports the call below with no word
        // about why it is nonisolated. The macro cannot see the interface's
        // isolation, so the reason and the fix travel in the expansion, in the
        // two lines above the call that the compiler prints with that error.
        return [DeclSyntax(stringLiteral: """
        @_cdecl("\(symbol)")
        public func \(functionName)() -> UnsafeMutableRawPointer {
            dyLibMakeEntry(
                spec: \(specName).self,
                abiVersion: \(PluginNaming.entryABI),
                interfaceFingerprint: \(specName).interfaceFingerprint,
                factory: {
                    // @DyLibExport creates \(concreteName) on the thread that loads it, outside any actor.
                    // If this init() is actor-isolated, declare it `nonisolated public init()`.
                    \(concreteName)() as any \(interfaceName)
                }
            )
        }
        """)]
    }

    private static func concreteTypeName(from declaration: some DeclSyntaxProtocol) -> String? {
        if let value = declaration.as(StructDeclSyntax.self) { return value.name.text }
        if let value = declaration.as(ClassDeclSyntax.self) { return value.name.text }
        if let value = declaration.as(EnumDeclSyntax.self) { return value.name.text }
        if let value = declaration.as(ActorDeclSyntax.self) { return value.name.text }
        return nil
    }

    private static func isGeneric(_ declaration: some DeclSyntaxProtocol) -> Bool {
        if let value = declaration.as(StructDeclSyntax.self) { return value.genericParameterClause != nil }
        if let value = declaration.as(ClassDeclSyntax.self) { return value.genericParameterClause != nil }
        if let value = declaration.as(EnumDeclSyntax.self) { return value.genericParameterClause != nil }
        if let value = declaration.as(ActorDeclSyntax.self) { return value.genericParameterClause != nil }
        return false
    }
}

public struct DyLibConnectMacro: MemberMacro, ExtensionMacro {
    private struct Arguments {
        let interfaceName: String
        let frameworkLiteral: String
        let dependencies: [String]
        let bundleExpression: String?
        let loggerName: String?
        let fallbackName: String?
    }

    public static func expansion(
        of node: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard let arguments = parseArguments(
            from: node,
            attachedTo: declaration,
            in: context,
            diagnose: true
        ) else {
            return []
        }

        let specName = PluginNaming.qualifiedSpecName(for: arguments.interfaceName)
        let proxyName = PluginNaming.qualifiedProxyName(for: arguments.interfaceName)
        let dependencies = arguments.dependencies
            .map { "\($0).library" }
            .joined(separator: ", ")
        let bundleArgument = arguments.bundleExpression.map { ", bundle: \($0)" } ?? ""
        let loggerArgument = arguments.loggerName.map { "logger: \($0).self, " } ?? ""
        let fallbackArgument = arguments.fallbackName.map { ", fallback: { \($0)() }" } ?? ""
        let interface = "any \(arguments.interfaceName)"
        // Only a connection with a fallback has anything to resolve to besides
        // the plugin; the others keep the expansion they always had.
        let resolve = arguments.fallbackName == nil ? "loadIfNeeded" : "resolve"
        // Named so that it cannot hide an interface, which a short name such
        // as `R` would do to a protocol called `R`.
        let result = "_DyLibOverrideResult"

        return [
            DeclSyntax(stringLiteral: """
            public static var library: DyLibLibrary {
                .framework(\(arguments.frameworkLiteral)\(bundleArgument), dependencies: [\(dependencies)])
            }
            """),
            DeclSyntax(stringLiteral: """
            private static let _dylibLazy = DyLibLazyPlugin<\(specName)>(\(loggerArgument)library: { library }\(fallbackArgument))
            """),
            DeclSyntax(stringLiteral: """
            public static var instance: any \(arguments.interfaceName) {
                \(proxyName) { try _dylibLazy.\(resolve)() }
            }
            """),
            DeclSyntax(stringLiteral: """
            public static func loadIfNeeded() throws -> any \(arguments.interfaceName) {
                try _dylibLazy.loadIfNeeded()
            }
            """),
            DeclSyntax(stringLiteral: """
            public static func preload() async throws {
                try await _dylibLazy.preload()
            }
            """),
            DeclSyntax(stringLiteral: """
            public static var isLoaded: Bool {
                _dylibLazy.isLoaded
            }
            """),
            DeclSyntax(stringLiteral: """
            public static func withOverride<\(result)>(_ implementation: \(interface), operation: () throws -> \(result)) rethrows -> \(result) {
                try _dylibLazy.withOverride(implementation, operation: operation)
            }
            """),
            DeclSyntax(stringLiteral: """
            public static func withOverride<\(result)>(
                _ implementation: \(interface),
                isolation: isolated (any Actor)? = #isolation,
                operation: () async throws -> \(result)
            ) async rethrows -> \(result) {
                try await _dylibLazy.withOverride(implementation, isolation: isolation, operation: operation)
            }
            """),
            DeclSyntax(stringLiteral: """
            public static func overrideForPreviews(_ implementation: (\(interface))?) {
                _dylibLazy.overrideForPreviews(implementation)
            }
            """),
        ]
    }

    public static func expansion(
        of node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        guard let arguments = parseArguments(
            from: node,
            attachedTo: declaration,
            in: context,
            diagnose: false
        ) else {
            return []
        }

        let extensionDeclaration = DeclSyntax(stringLiteral: """
        extension \(type.trimmedDescription): DyLibPluginConnection {
            public typealias Interface = any \(arguments.interfaceName)
        }
        """)
        guard let result = extensionDeclaration.as(ExtensionDeclSyntax.self) else {
            return []
        }
        return [result]
    }

    private static func parseArguments(
        from node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        in context: some MacroExpansionContext,
        diagnose: Bool
    ) -> Arguments? {
        guard declaration.is(EnumDeclSyntax.self) else {
            if diagnose {
                context.diagnose(Diagnostic(
                    node: Syntax(node),
                    message: MacroDiagnostic("connect.notEnum", "@DyLibConnect must be attached to an enum")
                ))
            }
            return nil
        }
        guard context.lexicalContext.isEmpty else {
            if diagnose {
                context.diagnose(Diagnostic(
                    node: Syntax(node),
                    message: MacroDiagnostic("connect.notTopLevel", "@DyLibConnect must be attached to a top-level enum")
                ))
            }
            return nil
        }
        guard let argumentList = MacroArguments.list(from: node) else {
            return nil
        }
        guard
            let interfaceArgument = argumentList.first,
            interfaceArgument.label == nil,
            let interfaceName = metatypeBaseName(from: interfaceArgument.expression)
        else {
            if diagnose {
                context.diagnose(Diagnostic(
                    node: Syntax(node),
                    message: MacroDiagnostic(
                        "connect.invalidMetatype",
                        "@DyLibConnect requires an interface metatype expression such as Animal.self"
                    )
                ))
            }
            return nil
        }
        guard
            let frameworkArgument = argumentList.first(where: { $0.label?.text == "framework" }),
            let frameworkLiteral = simpleStringLiteral(frameworkArgument.expression)
        else {
            if diagnose {
                let diagnosticNode = argumentList
                    .first(where: { $0.label?.text == "framework" })
                    .map { Syntax($0.expression) } ?? Syntax(node)
                context.diagnose(Diagnostic(
                    node: diagnosticNode,
                    message: MacroDiagnostic("connect.invalidFramework", "framework must be a simple string literal")
                ))
            }
            return nil
        }

        var dependencyNames: [String] = []
        if let dependencyArgument = argumentList.first(where: { $0.label?.text == "dependencies" }) {
            guard let array = dependencyArgument.expression.as(ArrayExprSyntax.self) else {
                if diagnose {
                    diagnoseInvalidDependencies(dependencyArgument.expression, in: context)
                }
                return nil
            }
            for element in array.elements {
                guard let name = metatypeBaseName(from: element.expression) else {
                    if diagnose {
                        diagnoseInvalidDependencies(element.expression, in: context)
                    }
                    return nil
                }
                dependencyNames.append(name)
            }
        }

        let bundleExpression = argumentList
            .first(where: { $0.label?.text == "bundle" })
            .map(\.expression.trimmedDescription)
            .flatMap { $0 == "nil" ? nil : $0 }

        var loggerName: String?
        if let loggerArgument = argumentList.first(where: { $0.label?.text == "logger" }),
           loggerArgument.expression.as(NilLiteralExprSyntax.self) == nil {
            guard let name = metatypeBaseName(from: loggerArgument.expression) else {
                if diagnose {
                    context.diagnose(Diagnostic(
                        node: Syntax(loggerArgument.expression),
                        message: MacroDiagnostic(
                            "connect.invalidLogger",
                            "logger must be a metatype expression of a DyLibLoadLogger type such as PluginLog.self"
                        )
                    ))
                }
                return nil
            }
            loggerName = name
        }

        var fallbackName: String?
        if let fallbackArgument = argumentList.first(where: { $0.label?.text == "fallback" }),
           fallbackArgument.expression.as(NilLiteralExprSyntax.self) == nil {
            guard let name = metatypeBaseName(from: fallbackArgument.expression) else {
                if diagnose {
                    context.diagnose(Diagnostic(
                        node: Syntax(fallbackArgument.expression),
                        message: MacroDiagnostic(
                            "connect.invalidFallback",
                            "fallback must be a metatype expression of a type that implements the interface "
                                + "and has an init(), such as NoAnimal.self"
                        )
                    ))
                }
                return nil
            }
            fallbackName = name
        }

        return Arguments(
            interfaceName: interfaceName,
            frameworkLiteral: frameworkLiteral,
            dependencies: dependencyNames,
            bundleExpression: bundleExpression,
            loggerName: loggerName,
            fallbackName: fallbackName
        )
    }

    private static func metatypeBaseName(from expression: ExprSyntax) -> String? {
        guard
            let memberAccess = expression.as(MemberAccessExprSyntax.self),
            memberAccess.declName.baseName.text == "self",
            let base = memberAccess.base
        else {
            return nil
        }
        return base.trimmedDescription
    }

    private static func simpleStringLiteral(_ expression: ExprSyntax) -> String? {
        guard
            let literal = expression.as(StringLiteralExprSyntax.self),
            literal.segments.count == 1,
            literal.segments.first?.is(StringSegmentSyntax.self) == true
        else {
            return nil
        }
        return literal.trimmedDescription
    }

    private static func diagnoseInvalidDependencies(
        _ expression: ExprSyntax,
        in context: some MacroExpansionContext
    ) {
        context.diagnose(Diagnostic(
            node: Syntax(expression),
            message: MacroDiagnostic(
                "connect.invalidDependencies",
                "dependencies must be metatype literals of @DyLibConnect types"
            )
        ))
    }
}
