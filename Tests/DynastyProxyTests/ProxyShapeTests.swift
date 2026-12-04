import Dynasty
import Testing

// Requirement shapes beyond plain methods and properties. As in
// ProxyConformanceTests, each interface compiles only if its generated proxy
// conforms in Swift 6 mode; the tests then call through the proxy to check
// that every argument reaches the plugin in the right place.

// MARK: - Subscripts

@DyLibInterface
public protocol LookupService {
    subscript(_resolved: Int) -> String { get }
    subscript(named name: String) -> Int { get }
    subscript(row row: Int, column: Int) -> Int { get }
    subscript<Key: Hashable>(hashOf key: Key) -> Int { get }
    subscript(_: Bool) -> Bool { get }
    subscript(await: Character) -> String { get }
    subscript(checked _resolve: Int) -> String { get throws }
    subscript(remote index: Int) -> String { get async throws }
    subscript(typed index: Int) -> Int { get throws(ServiceError) }
}

private struct TestLookup: LookupService {
    subscript(index: Int) -> String { "item \(index)" }
    subscript(named name: String) -> Int { name.count }
    subscript(row row: Int, column: Int) -> Int { row * 10 + column }
    subscript<Key: Hashable>(hashOf key: Key) -> Int { key.hashValue }
    subscript(_ flag: Bool) -> Bool { !flag }
    subscript(character: Character) -> String { "awaited \(character)" }
    subscript(checked index: Int) -> String {
        get throws {
            guard index >= 0 else { throw ServiceError.failed }
            return "checked \(index)"
        }
    }
    subscript(remote index: Int) -> String {
        get async throws { "remote \(index)" }
    }
    subscript(typed index: Int) -> Int {
        get throws(ServiceError) { throw .failed }
    }
}

// MARK: - Parameters that need more than their name to forward

@DyLibInterface
public protocol ParameterShapeService {
    func value(for: Int) -> Int
    func value(await: Int) -> Int
    func settle(await: Bool) async throws -> Int
    func difference(_: Int, minus _: Int) -> Int
    func combine(_: Int, _ _arg0: Int) -> Int
    func lazily(_ value: @autoclosure () -> Int, enabled: Bool) -> Int
    func lazilyThrowing(_ value: @autoclosure () throws -> Int) rethrows -> Int
    func count<each Item>(_ items: repeat each Item) -> Int
    func take(_ value: consuming String) -> String
    func measure(_ value: borrowing String) -> Int
    func relay(_ values: sending [Int]) -> sending [Int]
    consuming func finish() -> String
    func tick() async -> Int
    func wait() async throws -> Int
}

private struct TestParameterShapes: ParameterShapeService {
    func value(for input: Int) -> Int { input + 1 }
    func value(await input: Int) -> Int { input + 2 }
    func settle(await flag: Bool) async throws -> Int { flag ? 1 : 0 }
    func difference(_ left: Int, minus right: Int) -> Int { left - right }
    func combine(_ tens: Int, _ units: Int) -> Int { tens * 10 + units }
    func lazily(_ value: @autoclosure () -> Int, enabled: Bool) -> Int { enabled ? value() : -1 }
    func lazilyThrowing(_ value: @autoclosure () throws -> Int) rethrows -> Int { try value() }
    func count<each Item>(_ items: repeat each Item) -> Int {
        var count = 0
        for _ in repeat each items { count += 1 }
        return count
    }
    func take(_ value: consuming String) -> String { value + "!" }
    func measure(_ value: borrowing String) -> Int { value.count }
    func relay(_ values: sending [Int]) -> sending [Int] { values.reversed() }
    consuming func finish() -> String { "finished" }
    func tick() async -> Int { 1 }
    func wait() async throws -> Int { 2 }
}

// MARK: - Mixed isolation

@DyLibInterface
@MainActor public protocol MixedIsolationService {
    func onMain() -> String
    nonisolated func anywhere() -> String
    nonisolated var label: String { get }
    nonisolated subscript(index: Int) -> Int { get }
}

private struct TestMixedIsolation: MixedIsolationService {
    func onMain() -> String { "main" }
    nonisolated func anywhere() -> String { "anywhere" }
    nonisolated var label: String { "label" }
    nonisolated subscript(index: Int) -> Int { index * 2 }
}

// MARK: - Interfaces without a proxy

// The requirements below have no generated proxy. The stand-in the macro
// leaves in the proxy's place must compile next to the spec.

@DyLibInterface(proxy: false)
public protocol ObjectService: AnyObject {
    var name: String { get set }
}

@DyLibInterface(proxy: false)
@MainActor public protocol IsolatedObjectService: AnyObject, Sendable {
    var name: String { get set }
}

@available(macOS 12, iOS 15, *)
@DyLibInterface(proxy: false)
public protocol ModernCounterService {
    mutating func increment()
}

private final class TestObject: ObjectService {
    var name = "object"
}

@Suite struct ProxyShapeTests {
    @Test func subscriptArgumentsKeepTheirLabels() {
        let proxy = LookupServiceLazyProxy { TestLookup() }
        #expect(proxy[3] == "item 3")
        #expect(proxy[named: "four"] == 4)
        #expect(proxy[row: 2, 5] == 25)
        #expect(proxy[hashOf: "key"] == "key".hashValue)
        #expect(proxy[true] == false)
    }

    @Test func throwingSubscriptForwardsThePluginError() async throws {
        let proxy = LookupServiceLazyProxy { TestLookup() }
        #expect(try proxy[checked: 1] == "checked 1")
        #expect(throws: ServiceError.failed) { try proxy[checked: -1] }
        #expect(try await proxy[remote: 2] == "remote 2")
        #expect(throws: ServiceError.failed) { try proxy[typed: 0] }
    }

    @Test func throwingSubscriptRethrowsALoadFailure() {
        let proxy = LookupServiceLazyProxy { throw ServiceError.failed }
        #expect(throws: ServiceError.failed) { try proxy[checked: 1] }
    }

    @Test func parametersWithoutAUsableNameAreForwardedInOrder() {
        let proxy = ParameterShapeServiceLazyProxy { TestParameterShapes() }
        #expect(proxy.value(for: 4) == 5)
        #expect(proxy.difference(9, minus: 2) == 7)
        #expect(proxy.combine(4, 2) == 42)
    }

    @Test func parametersNamedAwaitAreForwarded() async throws {
        let proxy = ParameterShapeServiceLazyProxy { TestParameterShapes() }
        #expect(proxy.value(await: 4) == 6)
        #expect(try await proxy.settle(await: true) == 1)
        #expect(LookupServiceLazyProxy { TestLookup() }["x" as Character] == "awaited x")
    }

    @Test func autoclosureStaysLazy() {
        let proxy = ParameterShapeServiceLazyProxy { TestParameterShapes() }
        var evaluations = 0
        func counted() -> Int {
            evaluations += 1
            return 6
        }
        #expect(proxy.lazily(counted(), enabled: false) == -1)
        #expect(evaluations == 0)
        #expect(proxy.lazily(counted(), enabled: true) == 6)
        #expect(evaluations == 1)
        #expect(throws: ServiceError.failed) {
            try proxy.lazilyThrowing({ () throws -> Int in throw ServiceError.failed }())
        }
    }

    @Test func parameterPackIsForwardedWhole() {
        let proxy = ParameterShapeServiceLazyProxy { TestParameterShapes() }
        #expect(proxy.count() == 0)
        #expect(proxy.count(1, "two", 3.0) == 3)
    }

    @Test func ownershipModifiersAreForwarded() {
        let proxy = ParameterShapeServiceLazyProxy { TestParameterShapes() }
        #expect(proxy.take("taken") == "taken!")
        #expect(proxy.measure("four") == 4)
        #expect(proxy.relay([1, 2, 3]) == [3, 2, 1])
        #expect(proxy.finish() == "finished")
    }

    @Test func asyncRequirementsAreAwaited() async throws {
        let proxy = ParameterShapeServiceLazyProxy { TestParameterShapes() }
        #expect(await proxy.tick() == 1)
        #expect(try await proxy.wait() == 2)
    }

    @Test func nonisolatedRequirementsOfAnIsolatedInterfaceStayNonisolated() async {
        let proxy = MixedIsolationServiceLazyProxy { TestMixedIsolation() }
        #expect(proxy.anywhere() == "anywhere")
        #expect(proxy.label == "label")
        #expect(proxy[4] == 8)
        #expect(await proxy.onMain() == "main")
    }

    @Test func proxylessInterfaceStillHasItsSpec() {
        #expect(ObjectServicePluginSpec.symbolName == "__dylib_entry_ObjectService")
        #expect(IsolatedObjectServicePluginSpec.symbolName == "__dylib_entry_IsolatedObjectService")
        #expect(ModernCounterServicePluginSpec.symbolName == "__dylib_entry_ModernCounterService")
        let object: any ObjectService = TestObject()
        object.name = "renamed"
        #expect(object.name == "renamed")
    }

    @Test func interfaceThatAllowsNoncopyablePluginsStillGetsACopyableProxy() {
        let proxy = MaybeNoncopyableServiceLazyProxy { TestMaybeNoncopyable() }
        let copy = proxy
        #expect(proxy.ping() == "pong")
        #expect(copy.peek() == 3)
    }
}

// MARK: - Suppressed copyability

@DyLibInterface
public protocol MaybeNoncopyableService: ~Copyable {
    func ping() -> String
    borrowing func peek() -> Int
}

private struct TestMaybeNoncopyable: MaybeNoncopyableService {
    func ping() -> String { "pong" }
    borrowing func peek() -> Int { 3 }
}
