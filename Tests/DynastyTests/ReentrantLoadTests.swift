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
        let waiterIsReady = DispatchSemaphore(value: 0)
        let attempts = Counter()
        let alpha = connection(AlphaSpec.self) { _ in
            if attempts.increment() == 1 {
                insideFirstAttempt.signal()
                waiterIsReady.wait()
                // Give the second caller time to block, without relying on a global queue timer.
                Thread.sleep(forTimeInterval: 0.1)
                throw DyLibError.notLoaded(path: "first attempt")
            }
            return Alpha()
        }

        let outcomes = Collected<Bool>()
        let finished = finishes(within: 10, threads: [
            { outcomes.append((try? alpha.loadIfNeeded()) != nil) },
            {
                insideFirstAttempt.wait()
                waiterIsReady.signal()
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

    @Test func aLoggerUsingTheConnectionAfterAFailedLoadGetsTheFailureInsteadOfAnotherLoad() {
        UsesConnectionInDidLoadOfAFailure.reset()
        let attempts = Counter()
        let alpha = DyLibLazyPlugin<AlphaSpec>(logger: UsesConnectionInDidLoadOfAFailure.self, path: "alpha") {
            _ = attempts.increment()
            throw DyLibError.notLoaded(path: "alpha")
        }
        UsesConnectionInDidLoadOfAFailure.connection.value = alpha

        #expect(throws: DyLibError.notLoaded(path: "alpha")) { try alpha.loadIfNeeded() }

        #expect(attempts.current == 1, "the logger's call started another load")
        #expect(UsesConnectionInDidLoadOfAFailure.errors.all == [.notLoaded(path: "alpha")])
        // Outside the logger, the next call still retries.
        _ = try? alpha.loadIfNeeded()
        #expect(attempts.current == 2)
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
        let waiterIsReady = DispatchSemaphore(value: 0)
        let alpha = DyLibLazyPlugin<AlphaSpec>(logger: ReportsStall.self, path: "alpha") {
            insideInit.signal()
            waiterIsReady.wait()
            Thread.sleep(forTimeInterval: 0.3)
            return Alpha()
        }
        alpha.stallThreshold = 0.05

        let finished = finishes(within: 10, threads: [
            { _ = try? alpha.loadIfNeeded() },
            {
                insideInit.wait()
                waiterIsReady.signal()
                _ = try? alpha.loadIfNeeded()
            },
        ])

        #expect(finished)
        #expect(ReportsStall.stalls.all.isEmpty)
    }

    /// The main thread waits through several failed loads, each retried by
    /// one of four background threads before it can take the retry itself.
    @Test @MainActor func theMainThreadIsToldOfAStallOncePerCallHoweverManyLoadsItWaitsThrough() throws {
        ReportsStall.reset()
        let firstAttemptStarted = DispatchSemaphore(value: 0)
        let attempts = Counter()
        let alpha = DyLibLazyPlugin<AlphaSpec>(logger: ReportsStall.self, path: "alpha") {
            if Thread.isMainThread { return Alpha() }
            let attempt = attempts.increment()
            if attempt == 1 { firstAttemptStarted.signal() }
            usleep(100_000)
            if attempt < 6 { throw DyLibError.notLoaded(path: "attempt \(attempt)") }
            return Alpha()
        }
        alpha.stallThreshold = 0.05
        let retriers = DispatchGroup()
        for _ in 0..<4 {
            retriers.enter()
            Thread.detachNewThread {
                while (try? alpha.loadIfNeeded()) == nil {}
                retriers.leave()
            }
        }
        firstAttemptStarted.wait()

        _ = try alpha.loadIfNeeded()

        #expect(retriers.wait(timeout: .now() + 10) == .success)
        #expect(ReportsStall.stalls.all.count == 1)
    }

    /// The main thread loads Beta, whose init waits for Alpha, which a second
    /// thread is loading. The main thread's `didStall` waits on a third
    /// connection; meanwhile Alpha's init uses Beta, closing the cycle
    /// Beta -> Alpha -> Beta. One side must get `reentrantLoad`.
    @Test @MainActor func aStallLoggerThatWaitsOnAnotherConnectionDoesNotHideACycle() {
        WaitsOnAnotherConnectionInDidStall.reset()
        let alphaInsideInit = DispatchSemaphore(value: 0)
        let beta = Late<DyLibLazyPlugin<BetaSpec>>()
        let errors = Collected<DyLibError>()
        let alpha = DyLibLazyPlugin<AlphaSpec>(logger: WaitsOnAnotherConnectionInDidStall.self, path: "alpha") {
            alphaInsideInit.signal()
            WaitsOnAnotherConnectionInDidStall.loggerIsWaiting.wait()
            errors.record { _ = try beta.value.loadIfNeeded() }
            return Alpha()
        }
        alpha.stallThreshold = 0.05
        beta.value = connection(BetaSpec.self) { _ in
            Thread.detachNewThread { _ = try? alpha.loadIfNeeded() }
            alphaInsideInit.wait()
            errors.record { _ = try alpha.loadIfNeeded() }
            return Beta()
        }
        let watchdog = Watchdog(after: 10, "Beta -> Alpha -> Beta through the main thread deadlocked")

        _ = try? beta.value.loadIfNeeded()

        watchdog.cancel()
        #expect(errors.all.count == 1)
        #expect(errors.all.allSatisfy {
            if case .reentrantLoad = $0 { return true }
            return false
        })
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

private enum UsesConnectionInDidLoadOfAFailure: DyLibLoadLogger {
    static let connection = Late<DyLibLazyPlugin<AlphaSpec>>()
    static let errors = Collected<DyLibError>()
    /// Caps nesting so a regression fails the test instead of overflowing the stack.
    nonisolated(unsafe) static var depth = 0

    static func reset() {
        errors.removeAll()
        depth = 0
    }

    static func didLoad(_ event: DyLibLoadResult) {
        guard event.error != nil, depth < 2 else { return }
        depth += 1
        defer { depth -= 1 }
        errors.record { _ = try connection.value.loadIfNeeded() }
    }
}

/// From `didStall`, waits for a connection that a third thread is loading,
/// and lets Alpha's init continue once it is waiting.
private enum WaitsOnAnotherConnectionInDidStall: DyLibLoadLogger {
    nonisolated(unsafe) static var other: DyLibLazyPlugin<BetaSpec>!
    nonisolated(unsafe) static var loggerIsWaiting = DispatchSemaphore(value: 0)

    static func reset() {
        let waiting = DispatchSemaphore(value: 0)
        loggerIsWaiting = waiting
        other = DyLibLazyPlugin<BetaSpec>(loadOperation: {
            // By now the main thread is waiting for this load.
            usleep(50_000)
            waiting.signal()
            usleep(200_000)
            return Beta()
        })
    }

    static func didLoad(_ event: DyLibLoadResult) {}

    static func didStall(_ event: DyLibLoadStall) {
        let otherInsideInit = DispatchSemaphore(value: 0)
        let other = other!
        Thread.detachNewThread {
            otherInsideInit.signal()
            _ = try? other.loadIfNeeded()
        }
        otherInsideInit.wait()
        usleep(10_000)
        _ = try? other.loadIfNeeded()
    }
}

/// For a test that blocks the main thread, where `finishes(within:)` cannot
/// help: ends the test process with `message` unless cancelled in time.
private final class Watchdog {
    private let item: DispatchWorkItem

    init(after seconds: TimeInterval, _ message: String) {
        item = DispatchWorkItem { fatalError(message) }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: item)
    }

    func cancel() { item.cancel() }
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
