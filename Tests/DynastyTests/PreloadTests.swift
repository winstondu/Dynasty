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

    @Test func aFirstUseWaitingOnALowPriorityPreloadLendsItItsPriority() async throws {
        // The load reports whether its thread's priority rose once a first
        // use at a higher quality of service was waiting for it.
        let entered = Gate()
        let boosted = Collected<Bool>()
        let greeter = connection {
            let before = currentSchedulingPriority()
            entered.open()
            let deadline = Date().addingTimeInterval(patience)
            while currentSchedulingPriority() <= before, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
            boosted.append(currentSchedulingPriority() > before)
            return Plugin()
        }

        let warming = Task(priority: .background) { try await greeter.preload() }
        #expect(await entered.opens())
        let user = Gate()
        DispatchQueue.global(qos: .userInitiated).async {
            _ = try? greeter.loadIfNeeded()
            user.open()
        }
        try await warming.value

        #expect(await user.opens())
        #expect(boosted.all == [true])
    }

    // MARK: When the plugin cannot be loaded

    @Test(arguments: [false, true])
    func preloadsWaitingOnALoadThatFailsShareItsFailure(readsScopedOverride: Bool) async {
        // Every preload has arrived by the time the one load fails.
        let attempts = Counter()
        let selector = connection { Plugin() }
        let greeter = connection(fallback: { Standby() }) {
            _ = attempts.increment()
            if readsScopedOverride { _ = try selector.loadIfNeeded() }
            Thread.sleep(forTimeInterval: 0.3)
            throw missing
        }

        await selector.withOverride(Fake()) {
            let failures = await withTaskGroup(of: Bool.self) { group in
                for _ in 1...8 {
                    group.addTask {
                        do {
                            try await greeter.preload()
                            return false
                        } catch {
                            return error as? DyLibError == missing
                        }
                    }
                }
                return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
            }

            #expect(failures == 8)
            #expect(attempts.current == 1)
            #expect(throws: missing) { try greeter.loadIfNeeded() }
            #expect(attempts.current == 2)
        }
    }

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

    @Test func aPluginCreatedByAPreloadSeesTheCallersOverrides() async throws {
        // The relay's plugin uses the greeter while it is created.
        let realLoads = Counter()
        let greeter = connection {
            _ = realLoads.increment()
            return Plugin()
        }
        let relay = connection { Relay(of: try greeter.resolve()) }

        let relayed = try await greeter.withOverride(Fake()) {
            try await relay.preload()
            return try relay.resolve().greet()
        }

        #expect(relayed == "relayed fake")
        #expect(realLoads.current == 0)
    }

    @Test func aPluginCreatedWhilePreloadingSeveralSeesTheCallersOverrides() async throws {
        enum Real { static let loads = Counter() }
        enum Dog: TestConnection {
            static let lazy = connection {
                _ = Real.loads.increment()
                return Plugin()
            }
        }
        enum Walker: TestConnection {
            static let lazy = connection { Relay(of: try Dog.lazy.resolve()) }
        }

        let relayed = try await Dog.lazy.withOverride(Fake()) {
            try await DyLibConnections.preload(Dog.self, Walker.self)
            return try Walker.lazy.resolve().greet()
        }

        #expect(relayed == "relayed fake")
        #expect(Real.loads.current == 0)
    }

    @Test func theLoggerOfAPreloadSeesTheCallersOverrides() async throws {
        let greeter = connection { Plugin() }
        HearsGreeter.greeter.value = greeter
        let logged = DyLibLazyPlugin<GreeterSpec>(
            logger: HearsGreeter.self,
            path: "logger-sees-overrides",
            loadOperation: { Plugin() }
        )

        try await greeter.withOverride(Fake()) {
            try await logged.preload()
        }

        #expect(HearsGreeter.heard.all == ["fake"])
        #expect(!greeter.isLoaded)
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

    @Test @MainActor func aListKeptOnTheMainActorCanBePreloaded() async throws {
        enum Dog: TestConnection { static let lazy = connection { Plugin() } }
        let warmer = Warmer(warmAtLaunch: [Dog.self])

        try await warmer.warm()

        #expect(Dog.isLoaded)
    }

    @Test func aConnectionWrittenByHandGetsPreloadFromTheProtocol() async throws {
        enum Loaded { static let onMain = Collected<Bool>() }
        enum Manual: DyLibPluginConnection {
            static let lazy = connection {
                Loaded.onMain.append(Thread.isMainThread)
                return Plugin()
            }
            static var library: DyLibLibrary { DyLibLibrary(path: "") }
            static func loadIfNeeded() throws -> any Greeter { try lazy.loadIfNeeded() }
            static var isLoaded: Bool { lazy.isLoaded }
        }

        try await Manual.preload()
        try await DyLibConnections.preload(Manual.self)

        #expect(Manual.isLoaded)
        #expect(Loaded.onMain.all == [false])
    }

    @Test func thePreloadFromTheProtocolLoadsNothingUnderAnOverride() async throws {
        enum Manual: DyLibPluginConnection {
            static let lazy = connection { throw missing }
            static var library: DyLibLibrary { DyLibLibrary(path: "") }
            static func loadIfNeeded() throws -> any Greeter { try lazy.loadIfNeeded() }
            static var isLoaded: Bool { lazy.isLoaded }
        }

        try await Manual.lazy.withOverride(Fake()) {
            try await Manual.preload()
        }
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

/// A plugin that asked another connection for its greeting when it was created.
private final class Relay: Greeter {
    private let greeting: String
    init(of other: any Greeter) { greeting = "relayed \(other.greet())" }
    func greet() -> String { greeting }
}

/// A logger that uses a connection, as one that reads its configuration from
/// a plugin would.
private enum HearsGreeter: DyLibLoadLogger {
    static let greeter = Late<DyLibLazyPlugin<GreeterSpec>>()
    static let heard = Collected<String>()

    static func didLoad(_ event: DyLibLoadResult) {
        heard.append((try? greeter.value.resolve().greet()) ?? "failed")
    }
}

/// Keeps the list of connections to warm where an app would: on the main actor.
@MainActor private final class Warmer {
    let warmAtLaunch: [any DyLibPluginConnection.Type]

    init(warmAtLaunch: [any DyLibPluginConnection.Type]) { self.warmAtLaunch = warmAtLaunch }

    func warm() async throws { try await DyLibConnections.preload(warmAtLaunch) }
}

/// A value assigned after the closures that use it are created.
private final class Late<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?

    var value: Value {
        get { lock.withLock { stored! } }
        set { lock.withLock { stored = newValue } }
    }
}

/// The priority the scheduler is running the current thread at, which rises
/// while a thread at a higher quality of service lends it its own.
private func currentSchedulingPriority() -> Int32 {
    var info = thread_extended_info()
    var count = mach_msg_type_number_t(MemoryLayout<thread_extended_info>.size / MemoryLayout<natural_t>.size)
    let thread = mach_thread_self()
    defer { mach_port_deallocate(mach_task_self_, thread) }
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            thread_info(thread, thread_flavor_t(THREAD_EXTENDED_INFO), $0, &count)
        }
    }
    return info.pth_curpri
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
