// Regression tests for first loads that depend on themselves.
//
// A first load runs plugin code, and that code can use connections too. Each
// test builds that situation with `connection(_:load:)`, where the closure
// stands in for the plugin's `init()`, and states what the caller must see
// instead of a stack overflow or a hang.
//
// Every test that could hang runs its threads through `finishes(within:)`,
// so a regression fails with a message rather than stalling the suite.

import Foundation
import Testing
@testable import Dynasty

@Suite struct ReentrantLoadTests {
    // MARK: One thread

    @Test func pluginInitUsingItsOwnConnectionThrows() {
        let alpha = connection(AlphaSpec.self) { alpha in
            _ = try alpha.loadIfNeeded()
            return Alpha()
        }

        #expect(throws: DyLibError.reentrantLoad(chain: ["Alpha", "Alpha"])) {
            try alpha.loadIfNeeded()
        }
    }

    @Test func twoPluginsWhoseInitsUseEachOtherThrowWithTheWholeChain() {
        let beta = Late<DyLibLazyPlugin<BetaSpec>>()
        let alpha = connection(AlphaSpec.self) { _ in
            _ = try beta.value.loadIfNeeded()
            return Alpha()
        }
        beta.value = connection(BetaSpec.self) { _ in
            _ = try alpha.loadIfNeeded()
            return Beta()
        }

        #expect(throws: DyLibError.reentrantLoad(chain: ["Alpha", "Beta", "Alpha"])) {
            try alpha.loadIfNeeded()
        }
    }

    @Test func aRejectedLoadLeavesTheConnectionRetryable() throws {
        let attempts = Counter()
        let alpha = connection(AlphaSpec.self) { alpha in
            if attempts.increment() == 1 {
                _ = try alpha.loadIfNeeded()
            }
            return Alpha()
        }

        #expect(throws: DyLibError.self) { try alpha.loadIfNeeded() }
        #expect(!alpha.isLoaded)
        _ = try alpha.loadIfNeeded()
        #expect(alpha.isLoaded)
    }

    @Test func aPluginInitMayUseADifferentConnection() throws {
        let beta = connection(BetaSpec.self) { _ in Beta() }
        let alpha = connection(AlphaSpec.self) { _ in
            _ = try beta.loadIfNeeded()
            return Alpha()
        }

        _ = try alpha.loadIfNeeded()
        #expect(alpha.isLoaded && beta.isLoaded)
    }

    // MARK: Two threads

    @Test func twoThreadsLoadingPluginsThatUseEachOtherFailInsteadOfDeadlocking() {
        // Each thread is inside one plugin's init before either asks for the
        // other, which is the lock-order deadlock.
        let bothInsideInit = Barrier(parties: 2)
        let beta = Late<DyLibLazyPlugin<BetaSpec>>()
        let alpha = connection(AlphaSpec.self) { _ in
            bothInsideInit.arrive()
            _ = try beta.value.loadIfNeeded()
            return Alpha()
        }
        beta.value = connection(BetaSpec.self) { _ in
            bothInsideInit.arrive()
            _ = try alpha.loadIfNeeded()
            return Beta()
        }

        let errors = Collected<DyLibError>()
        let finished = finishes(within: 10, threads: [
            { errors.record { _ = try alpha.loadIfNeeded() } },
            { errors.record { _ = try beta.value.loadIfNeeded() } },
        ])

        #expect(finished, "the two loads deadlocked")
        #expect(errors.all.count == 2)
        #expect(errors.all.allSatisfy {
            if case .reentrantLoad = $0 { return true }
            return false
        })
    }

    @Test func aSecondThreadWaitsForTheFirstAndSharesItsInstance() {
        let insideInit = DispatchSemaphore(value: 0)
        let letInitFinish = DispatchSemaphore(value: 0)
        let loads = Counter()
        let alpha = connection(AlphaSpec.self) { _ in
            _ = loads.increment()
            insideInit.signal()
            letInitFinish.wait()
            return Alpha()
        }

        let instances = Collected<Alpha>()
        let finished = finishes(within: 10, threads: [
            { instances.append(try! alpha.loadIfNeeded()) },
            {
                insideInit.wait()
                // Released by this thread, which then has to wait for the result.
                letInitFinish.signal()
                instances.append(try! alpha.loadIfNeeded())
            },
        ])

        #expect(finished)
        #expect(loads.current == 1)
        #expect(instances.all.count == 2 && instances.all[0] === instances.all[1])
    }

    @Test func aFailedLoadWakesItsWaiterWhichThenRetries() {
        let insideFirstAttempt = DispatchSemaphore(value: 0)
        let letFirstAttemptFail = DispatchSemaphore(value: 0)
        let attempts = Counter()
        let alpha = connection(AlphaSpec.self) { _ in
            if attempts.increment() == 1 {
                insideFirstAttempt.signal()
                letFirstAttemptFail.wait()
                throw DyLibError.notLoaded(path: "first attempt")
            }
            return Alpha()
        }

        let outcomes = Collected<Bool>()
        let finished = finishes(within: 10, threads: [
            { outcomes.append((try? alpha.loadIfNeeded()) != nil) },
            {
                insideFirstAttempt.wait()
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { letFirstAttemptFail.signal() }
                outcomes.append((try? alpha.loadIfNeeded()) != nil)
            },
        ])

        #expect(finished, "the waiter was never woken")
        #expect(outcomes.all.sorted { !$0 && $1 } == [false, true])
        #expect(attempts.current == 2)
    }

    // MARK: Loggers

    @Test func aLoggerCanUseTheConnectionOnceItHasLoaded() throws {
        UsesConnectionInDidLoad.reset()
        let alpha = DyLibLazyPlugin<AlphaSpec>(logger: UsesConnectionInDidLoad.self, path: "alpha") { Alpha() }
        UsesConnectionInDidLoad.connection.value = alpha

        let instance = try alpha.loadIfNeeded()

        #expect(UsesConnectionInDidLoad.sawLoaded.all == [true])
        #expect(UsesConnectionInDidLoad.instances.all.first === instance)
    }

    @Test func aLoggerUsingTheConnectionBeforeItHasLoadedGetsAnError() throws {
        UsesConnectionInWillLoad.reset()
        let alpha = DyLibLazyPlugin<AlphaSpec>(logger: UsesConnectionInWillLoad.self, path: "alpha") { Alpha() }
        UsesConnectionInWillLoad.connection.value = alpha

        _ = try alpha.loadIfNeeded()

        #expect(UsesConnectionInWillLoad.errors.all == [.reentrantLoad(chain: ["Alpha", "Alpha"])])
    }
}

// MARK: - A deadlock the loader cannot see

/// Serialized because both tests share `ReportsStall`'s static state.
@Suite(.serialized) struct StalledLoadTests {
    /// A plugin init blocked on the main thread, while the main thread waits
    /// for that plugin, cannot be detected. The logger is told instead. Here
    /// the logger releases the init, which a real one could not do.
    @Test @MainActor func theMainThreadWaitingOnAStuckLoadIsReportedToTheLogger() throws {
        ReportsStall.reset()
        let insideInit = DispatchSemaphore(value: 0)
        let alpha = DyLibLazyPlugin<AlphaSpec>(logger: ReportsStall.self, path: "alpha") {
            insideInit.signal()
            ReportsStall.unblockInit.wait()
            return Alpha()
        }
        alpha.stallThreshold = 0.05
        Thread.detachNewThread { _ = try? alpha.loadIfNeeded() }
        insideInit.wait()

        _ = try alpha.loadIfNeeded()

        let stalls = ReportsStall.stalls.all
        #expect(stalls.map(\.interface) == ["Alpha"])
        #expect(stalls.map(\.path) == ["alpha"])
        #expect((stalls.first?.waited ?? 0) >= 0.05)
    }

    @Test func aBackgroundThreadWaitingIsNotReportedAsAStall() {
        ReportsStall.reset()
        let insideInit = DispatchSemaphore(value: 0)
        let alpha = DyLibLazyPlugin<AlphaSpec>(logger: ReportsStall.self, path: "alpha") {
            insideInit.signal()
            ReportsStall.unblockInit.wait()
            return Alpha()
        }
        alpha.stallThreshold = 0.05

        let finished = finishes(within: 10, threads: [
            { _ = try? alpha.loadIfNeeded() },
            {
                insideInit.wait()
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { ReportsStall.unblockInit.signal() }
                _ = try? alpha.loadIfNeeded()
            },
        ])

        #expect(finished)
        #expect(ReportsStall.stalls.all.isEmpty)
    }
}

// MARK: - Fixtures

private final class Alpha: Sendable {}
private final class Beta: Sendable {}

private enum AlphaSpec: DyLibPluginSpec {
    typealias Interface = Alpha
    static let symbolName = "unused"
}

private enum BetaSpec: DyLibPluginSpec {
    typealias Interface = Beta
    static let symbolName = "unused"
}

/// A connection whose load runs `load`, standing in for the plugin's `init()`.
/// The closure receives the connection itself so it can re-enter it.
private func connection<S: DyLibPluginSpec>(
    _ spec: S.Type,
    load: @escaping (DyLibLazyPlugin<S>) throws -> S.Interface
) -> DyLibLazyPlugin<S> {
    let this = Late<DyLibLazyPlugin<S>>()
    let plugin = DyLibLazyPlugin<S>(loadOperation: { try load(this.value) })
    this.value = plugin
    return plugin
}

/// Runs each closure on its own thread and reports whether all returned in time.
private func finishes(within seconds: TimeInterval, threads: [@Sendable () -> Void]) -> Bool {
    let group = DispatchGroup()
    for body in threads {
        group.enter()
        Thread.detachNewThread {
            body()
            group.leave()
        }
    }
    return group.wait(timeout: .now() + seconds) == .success
}

private enum UsesConnectionInDidLoad: DyLibLoadLogger {
    static let connection = Late<DyLibLazyPlugin<AlphaSpec>>()
    static let sawLoaded = Collected<Bool>()
    static let instances = Collected<Alpha>()

    static func reset() {
        sawLoaded.removeAll()
        instances.removeAll()
    }

    static func didLoad(_ event: DyLibLoadResult) {
        sawLoaded.append(connection.value.isLoaded)
        if let instance = try? connection.value.loadIfNeeded() {
            instances.append(instance)
        }
    }
}

private enum UsesConnectionInWillLoad: DyLibLoadLogger {
    static let connection = Late<DyLibLazyPlugin<AlphaSpec>>()
    static let errors = Collected<DyLibError>()

    static func reset() { errors.removeAll() }

    static func willLoad(_ event: DyLibLoadStart) {
        errors.record { _ = try connection.value.loadIfNeeded() }
    }

    static func didLoad(_ event: DyLibLoadResult) {}
}

private enum ReportsStall: DyLibLoadLogger {
    static let stalls = Collected<DyLibLoadStall>()
    nonisolated(unsafe) static var unblockInit = DispatchSemaphore(value: 0)

    static func reset() {
        stalls.removeAll()
        unblockInit = DispatchSemaphore(value: 0)
    }

    static func didLoad(_ event: DyLibLoadResult) {}

    static func didStall(_ event: DyLibLoadStall) {
        stalls.append(event)
        unblockInit.signal()
    }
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

private final class Collected<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var elements: [Element] = []

    func append(_ element: Element) { lock.withLock { elements.append(element) } }
    func removeAll() { lock.withLock { elements.removeAll() } }
    var all: [Element] { lock.withLock { elements } }
}

private extension Collected where Element == DyLibError {
    /// Runs `body` and keeps the `DyLibError` it throws, if any.
    func record(_ body: () throws -> Void) {
        do { try body() } catch let error as DyLibError { append(error) } catch {}
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() -> Int { lock.withLock { value += 1; return value } }
    var current: Int { lock.withLock { value } }
}

/// Blocks each arriving thread until `parties` threads have arrived.
private final class Barrier: @unchecked Sendable {
    private let condition = NSCondition()
    private let parties: Int
    private var arrived = 0

    init(parties: Int) { self.parties = parties }

    func arrive() {
        condition.withLock {
            arrived += 1
            condition.broadcast()
            while arrived < parties { condition.wait() }
        }
    }
}
