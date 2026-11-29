import Dynasty
import Testing

// These interfaces compile only if the generated lazy proxies conform, so the
// target building at all is the main assertion. It is compiled in Swift 6 mode.

@DyLibInterface
public protocol SendableService: Sendable {
    func ping() -> String
}

@DyLibInterface
public protocol AttributedService {
    @MainActor func render() -> String
    @discardableResult func bump() -> Int
    @available(macOS 12, iOS 15, *) func modern() -> String
    @MainActor var title: String { get }
}

@DyLibInterface
@MainActor public protocol IsolatedService {
    func ping() -> String
}

public enum ServiceError: Error, Equatable {
    case failed
}

@DyLibInterface
public protocol EffectfulService {
    func each(_ body: (Int) throws -> Void) rethrows
    func typed() throws(ServiceError) -> Int
    var typedValue: Int { get throws(ServiceError) }
}

@available(macOS 12, iOS 15, *)
@DyLibInterface
public protocol ModernService {
    func ping() -> String
}

private struct TestSendable: SendableService {
    func ping() -> String { "sendable" }
}

private struct TestAttributed: AttributedService {
    func render() -> String { "rendered" }
    func bump() -> Int { 1 }
    func modern() -> String { "modern" }
    var title: String { "title" }
}

private struct TestIsolated: IsolatedService {
    func ping() -> String { "isolated" }
}

private struct TestEffectful: EffectfulService {
    func each(_ body: (Int) throws -> Void) rethrows { try body(7) }
    func typed() throws(ServiceError) -> Int { throw .failed }
    var typedValue: Int { get throws(ServiceError) { throw .failed } }
}

private struct TestModern: ModernService {
    func ping() -> String { "modern" }
}

private struct BodyError: Error {}

@Suite struct ProxyConformanceTests {
    @Test func sendableProxyCrossesIsolation() async {
        let proxy: any SendableService = SendableServiceLazyProxy { TestSendable() }
        let value = await Task.detached { proxy.ping() }.value
        #expect(value == "sendable")
    }

    @Test @MainActor func requirementAttributesAreForwarded() {
        let proxy = AttributedServiceLazyProxy { TestAttributed() }
        #expect(proxy.render() == "rendered")
        proxy.bump()
        #expect(proxy.modern() == "modern")
        #expect(proxy.title == "title")
    }

    @Test func isolatedProxyIsCreatedOffTheActor() async {
        let proxy = IsolatedServiceLazyProxy { TestIsolated() }
        #expect(await proxy.ping() == "isolated")
    }

    @Test func rethrowsForwardsTheBodyError() {
        let proxy = EffectfulServiceLazyProxy { TestEffectful() }
        var seen = 0
        proxy.each { seen = $0 }
        #expect(seen == 7)
        #expect(throws: BodyError.self) {
            try proxy.each { _ in throw BodyError() }
        }
    }

    @Test func typedThrowsKeepItsErrorType() {
        let proxy = EffectfulServiceLazyProxy { TestEffectful() }
        #expect(throws: ServiceError.failed) { try proxy.typed() }
        #expect(throws: ServiceError.failed) { try proxy.typedValue }
    }

    @Test func availabilityIsCopiedToGeneratedTypes() {
        let proxy = ModernServiceLazyProxy { TestModern() }
        #expect(proxy.ping() == "modern")
        #expect(ModernServicePluginSpec.symbolName == "__dylib_entry_ModernService")
    }
}

// Connections build their proxy from a nonisolated static property, so these
// compile only if the proxy can be created outside the interface's isolation.

@DyLibConnect(IsolatedService.self, framework: "NoSuchIsolatedPlugin")
enum IsolatedPlugin {}

@DyLibConnect(SendableService.self, framework: "NoSuchSendablePlugin")
enum SendablePlugin {}

@Suite struct ProxyConnectionTests {
    @Test func creatingAnInstanceLoadsNothing() {
        _ = IsolatedPlugin.instance
        _ = SendablePlugin.instance
        #expect(!IsolatedPlugin.isLoaded)
        #expect(!SendablePlugin.isLoaded)
    }

    @Test func sendableInstanceCanBeSentToAnotherTask() async {
        let instance = SendablePlugin.instance
        let loaded = await Task.detached {
            _ = instance
            return SendablePlugin.isLoaded
        }.value
        #expect(!loaded)
    }
}
