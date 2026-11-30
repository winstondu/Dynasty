// Regression tests for warming a plugin ahead of its first use.
//
// `preload()` starts the load a first use would perform, from async code and
// without blocking the caller. `DyLibConnections.preload` does that for
// several connections at once.
//
// Each test builds a connection with `connection(fallback:load:)`, where
// `load` stands in for opening the plugin: it returns `Plugin()` or throws.
// A load that has to be caught in the act waits at a `Gate`, which gives up
// after a few seconds so a regression fails instead of stalling the suite.

import Foundation
import Testing
@testable import Dynasty

@Suite struct PreloadTests {
    // MARK: Warming a plugin

    @Test func aPreloadedPluginIsNotLoadedAgainByItsFirstUse() async throws {
        let attempts = Counter()
        let greeter = connection {
            _ = attempts.increment()
            return Plugin()
        }

        try await greeter.preload()

        #expect(greeter.isLoaded)
        try #expect(greeter.loadIfNeeded().greet() == "plugin")
        #expect(attempts.current == 1)
    }

    @Test @MainActor func aPreloadAwaitedOnTheMainActorLoadsOnAnotherThread() async throws {
        let loadedOnMain = Collected<Bool>()
        let greeter = connection {
            loadedOnMain.append(Thread.isMainThread)
            return Plugin()
        }

        try await greeter.preload()

        #expect(loadedOnMain.all == [false])
    }

    @Test @MainActor func theMainThreadKeepsRunningWhileItAwaitsAPreload() async throws {
        // The load only finishes once the main thread has run something else.
        let mainRan = Gate()
        let sawMainRun = Collected<Bool>()
        let greeter = connection {
            DispatchQueue.main.async { mainRan.open() }
            sawMainRun.append(mainRan.wait())
            return Plugin()
        }

        try await greeter.preload()

        #expect(sawMainRun.all == [true])
    }

    @Test func theLoadDoesNotOccupyAThreadOfTheConcurrencyPool() async throws {
        // Those threads are few and are meant for work that does not block.
        let loadedInsideATask = Collected<Bool>()
        let greeter = connection {
            loadedInsideATask.append(withUnsafeCurrentTask { $0 != nil })
            return Plugin()
        }

        try await greeter.preload()

        #expect(loadedInsideATask.all == [false])
    }

    @Test func preloadingAPluginThatIsAlreadyLoadedDoesNothing() async throws {
        let attempts = Counter()
        let greeter = connection {
            _ = attempts.increment()
            return Plugin()
        }
        _ = try greeter.loadIfNeeded()

        try await greeter.preload()

        #expect(attempts.current == 1)
    }

    @Test func theLoggerHearsOfAPreloadOnce() async throws {
        let greeter = DyLibLazyPlugin<GreeterSpec>(
            logger: RecordsLoads.self,
            path: "preloaded-once",
            loadOperation: { Plugin() }
        )

        try await greeter.preload()
        try await greeter.preload()
        _ = try greeter.loadIfNeeded()

        #expect(RecordsLoads.errors(at: "preloaded-once") == [nil])
    }

    @Test func aPreloadWhoseTaskIsCancelledStillFinishesTheLoad() async throws {
        let entered = Gate()
        let release = Gate()
        let greeter = connection {
            entered.open()
            _ = release.wait()
            return Plugin()
        }

        let warming = Task { try await greeter.preload() }
        #expect(await entered.opens())
        warming.cancel()
        release.open()
        try await warming.value

        #expect(greeter.isLoaded)
    }

    // MARK: Sharing the load

    @Test func aFirstUseThatArrivesDuringAPreloadSharesItsLoad() async throws {
        let attempts = Counter()
        let entered = Gate()
        let release = Gate()
        let greeter = connection {
            _ = attempts.increment()
            entered.open()
            _ = release.wait()
            return Plugin()
        }

        async let warming: Void = greeter.preload()
        #expect(await entered.opens())
        let used = Collected<String>()
        let user = Gate()
        Thread.detachNewThread {
            used.append((try? greeter.loadIfNeeded().greet()) ?? "failed")
            user.open()
        }
        release.open()
        try await warming

        #expect(await user.opens())
        #expect(used.all == ["plugin"])
        #expect(attempts.current == 1)
    }

    @Test func aPreloadThatArrivesDuringAFirstUseSharesItsLoad() async throws {
        let attempts = Counter()
        let entered = Gate()
        let release = Gate()
        let greeter = connection {
            _ = attempts.increment()
            entered.open()
            _ = release.wait()
            return Plugin()
        }

        Thread.detachNewThread { _ = try? greeter.loadIfNeeded() }
        #expect(await entered.opens())
        async let warming: Void = greeter.preload()
        release.open()
        try await warming

        #expect(greeter.isLoaded)
        #expect(attempts.current == 1)
    }

    @Test func preloadsStartedTogetherLoadThePluginOnce() async throws {
        let attempts = Counter()
        let greeter = connection {
            _ = attempts.increment()
            Thread.sleep(forTimeInterval: 0.05)
            return Plugin()
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 1...8 {
                group.addTask { try await greeter.preload() }
            }
            try await group.waitForAll()
        }

        #expect(attempts.current == 1)
    }

    // MARK: When the plugin cannot be loaded

    @Test func aFailedPreloadThrowsTheLoadError() async {
        let greeter = connection { throw missing }

        await #expect(throws: missing) { try await greeter.preload() }
        #expect(!greeter.isLoaded)
    }

    @Test func aFailedPreloadThrowsEvenWhenThereIsAFallback() async {
        let greeter = connection(fallback: { Standby() }) { throw missing }

        await #expect(throws: missing) { try await greeter.preload() }
    }

    @Test func aFailedPreloadReachesTheLogger() async {
        let greeter = DyLibLazyPlugin<GreeterSpec>(
            logger: RecordsLoads.self,
            path: "failed-preload",
            loadOperation: { throw missing }
        )

        try? await greeter.preload()

        #expect(RecordsLoads.errors(at: "failed-preload") == [missing])
    }

    @Test func afterAFailedPreloadTheFallbackAnswersWithoutLoadingAgain() async throws {
        let attempts = Counter()
        let greeter = connection(fallback: { Standby() }) {
            _ = attempts.increment()
            throw missing
        }
        try? await greeter.preload()

        try #expect(greeter.resolve().greet() == "standby")

        #expect(attempts.current == 1)
    }

    @Test func preloadingAgainAfterAFailureTriesAgain() async throws {
        let attempts = Counter()
        let greeter = connection(fallback: { Standby() }) {
            if attempts.increment() == 1 { throw missing }
            return Plugin()
        }
        try? await greeter.preload()

        try await greeter.preload()

        try #expect(greeter.resolve().greet() == "plugin")
    }

    // MARK: Under an override

    @Test func preloadingUnderAnOverrideLoadsNothing() async throws {
        let attempts = Counter()
        let greeter = connection {
            _ = attempts.increment()
            return Plugin()
        }

        try await greeter.withOverride(Fake()) {
            try await greeter.preload()
        }

        #expect(attempts.current == 0)
        #expect(!greeter.isLoaded)
    }

    @Test func preloadingAMissingPluginUnderAnOverrideDoesNotThrow() async throws {
        let greeter = connection { throw missing }

        try await greeter.withOverride(Fake()) {
            try await greeter.preload()
        }
    }

    @Test func preloadingUnderAPreviewOverrideLoadsNothing() async throws {
        let attempts = Counter()
        let greeter = connection {
            _ = attempts.increment()
            return Plugin()
        }
        greeter.honorsPreviewOverride = true
        greeter.overrideForPreviews(Fake())

        try await greeter.preload()

        #expect(attempts.current == 0)
    }

    @Test func aPreloadAfterTheOverrideEndsLoadsThePlugin() async throws {
        let greeter = connection { Plugin() }
        try await greeter.withOverride(Fake()) {
            try await greeter.preload()
        }

        try await greeter.preload()

        #expect(greeter.isLoaded)
    }
}

/// Each test has its own connections: a connection is a type, and its plugin
/// stays loaded for the rest of the run.
@Suite struct PreloadSeveralConnectionsTests {
    @Test func everyConnectionListedIsLoaded() async throws {
        enum Dog: TestConnection { static let lazy = connection { Plugin() } }
        enum Cat: TestConnection { static let lazy = connection { Plugin() } }

        try await DyLibConnections.preload(Dog.self, Cat.self)

        #expect(Dog.isLoaded && Cat.isLoaded)
    }

    @Test func aListBuiltAtRunTimeCanBePreloaded() async throws {
        enum Dog: TestConnection { static let lazy = connection { Plugin() } }
        let warmAtLaunch: [any DyLibPluginConnection.Type] = [Dog.self]

        try await DyLibConnections.preload(warmAtLaunch)

        #expect(Dog.isLoaded)
    }

    @Test func anEmptyListIsNotAnError() async throws {
        try await DyLibConnections.preload([])
    }

    @Test func theConnectionsLoadAtTheSameTime() async throws {
        // Each load waits until the other one has started as well.
        enum Both { static let started = Meeting(parties: 2) }
        enum Met { static let results = Collected<Bool>() }
        enum Dog: TestConnection {
            static let lazy = connection {
                Met.results.append(Both.started.arrive())
                return Plugin()
            }
        }
        enum Cat: TestConnection {
            static let lazy = connection {
                Met.results.append(Both.started.arrive())
                return Plugin()
            }
        }

        try await DyLibConnections.preload(Dog.self, Cat.self)

        #expect(Met.results.all == [true, true])
    }

    @Test func oneFailureDoesNotStopTheOthers() async {
        enum Dog: TestConnection { static let lazy = connection { throw missing } }
        enum Cat: TestConnection { static let lazy = connection { Plugin() } }

        await #expect(throws: missing) {
            try await DyLibConnections.preload(Dog.self, Cat.self)
        }

        #expect(!Dog.isLoaded)
        #expect(Cat.isLoaded)
    }

    @Test func theErrorThrownIsTheOneOfTheFirstListedConnectionThatFailed() async {
        // The first listed connection fails last.
        enum Second { static let failed = Gate() }
        enum Dog: TestConnection {
            static let lazy = connection {
                _ = Second.failed.wait()
                throw DyLibError.notLoaded(path: "dog")
            }
        }
        enum Cat: TestConnection {
            static let lazy = connection {
                Second.failed.open()
                throw DyLibError.notLoaded(path: "cat")
            }
        }
        enum Bird: TestConnection { static let lazy = connection { Plugin() } }

        await #expect(throws: DyLibError.notLoaded(path: "dog")) {
            try await DyLibConnections.preload(Bird.self, Dog.self, Cat.self)
        }
    }

    @Test func anOverriddenConnectionIsSkippedWhileTheOthersLoad() async throws {
        enum Dog: TestConnection { static let lazy = connection { throw missing } }
        enum Cat: TestConnection { static let lazy = connection { Plugin() } }

        try await Dog.lazy.withOverride(Fake()) {
            try await DyLibConnections.preload(Dog.self, Cat.self)
        }

        #expect(!Dog.isLoaded)
        #expect(Cat.isLoaded)
    }
}

// MARK: - Fixtures

private protocol Greeter: AnyObject, Sendable {
    func greet() -> String
}

private final class Plugin: Greeter {
    func greet() -> String { "plugin" }
}

private final class Standby: Greeter {
    func greet() -> String { "standby" }
}

private final class Fake: Greeter {
    func greet() -> String { "fake" }
}

private enum GreeterSpec: DyLibPluginSpec {
    typealias Interface = any Greeter
    static let symbolName = "unused"
}

/// What a load throws when the plugin is not there.
private let missing = DyLibError.notLoaded(path: "missing")

/// A connection whose load runs `load` in place of opening a plugin.
private func connection(
    fallback: (() -> any Greeter)? = nil,
    load: @escaping () throws -> any Greeter
) -> DyLibLazyPlugin<GreeterSpec> {
    DyLibLazyPlugin<GreeterSpec>(fallback: fallback, loadOperation: load)
}

/// What `@DyLibConnect` generates, reduced to the members preloading needs,
/// around a connection built with `connection(fallback:load:)`.
private protocol TestConnection: DyLibPluginConnection where Interface == any Greeter {
    static var lazy: DyLibLazyPlugin<GreeterSpec> { get }
}

extension TestConnection {
    static var library: DyLibLibrary { DyLibLibrary(path: "") }
    static func loadIfNeeded() throws -> any Greeter { try lazy.loadIfNeeded() }
    static func preload() async throws { try await lazy.preload() }
    static var isLoaded: Bool { lazy.isLoaded }
}

/// Records every load result. Tests tell their events apart by path.
private enum RecordsLoads: DyLibLoadLogger {
    private static let results = Collected<DyLibLoadResult>()

    static func didLoad(_ event: DyLibLoadResult) { results.append(event) }

    static func errors(at path: String) -> [DyLibError?] {
        results.all.filter { $0.path == path }.map(\.error)
    }
}

/// How long anything here waits before giving up and failing its test.
private let patience: TimeInterval = 10

/// Closed until someone opens it.
private final class Gate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = false

    func open() {
        condition.withLock {
            isOpen = true
            condition.broadcast()
        }
    }

    /// Blocks the thread until the gate opens. False if it never did.
    func wait() -> Bool {
        let deadline = Date().addingTimeInterval(patience)
        return condition.withLock {
            while !isOpen {
                if !condition.wait(until: deadline) { return isOpen }
            }
            return true
        }
    }

    /// Suspends the task, leaving its thread free, until the gate opens.
    func opens() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: self.wait()) }
        }
    }
}

/// Blocks each arriving thread until `parties` threads have arrived. False if
/// the others never came.
private final class Meeting: @unchecked Sendable {
    private let condition = NSCondition()
    private let parties: Int
    private var arrived = 0

    init(parties: Int) { self.parties = parties }

    func arrive() -> Bool {
        let deadline = Date().addingTimeInterval(patience)
        return condition.withLock {
            arrived += 1
            condition.broadcast()
            while arrived < parties {
                if !condition.wait(until: deadline) { return arrived >= parties }
            }
            return true
        }
    }
}

private final class Collected<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var elements: [Element] = []

    func append(_ element: Element) { lock.withLock { elements.append(element) } }
    var all: [Element] { lock.withLock { elements } }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() -> Int { lock.withLock { value += 1; return value } }
    var current: Int { lock.withLock { value } }
}
