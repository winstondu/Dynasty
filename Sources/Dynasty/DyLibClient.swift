import Foundation

/// A thread-safe, retryable lazy reference to a dynamically loaded plugin.
///
/// The first caller performs the load; callers on other threads wait for it
/// and share its result. The connection's lock is held only to read or change
/// its state, never while plugin code, a fallback's `init()` or a logger runs.
/// A load that would have to wait for itself throws `DyLibError.reentrantLoad`.
/// `preload()` starts that same load from async code without blocking.
///
/// Two things can answer in the plugin's place. An override, set with
/// `withOverride` or `overrideForPreviews`, answers before any load is tried.
/// A fallback answers `resolve()`, which is what a connection's `instance`
/// calls, once a load has failed.
public final class DyLibLazyPlugin<S: DyLibPluginSpec>: @unchecked Sendable {
    private enum State {
        case idle
        case loading
        case loaded(S.Interface)
    }

    private let condition = NSCondition()
    private var state = State.idle
    private let library: () -> DyLibLibrary
    private let loadOperation: (DyLibLibrary) throws -> S.Interface
    private let logger: (any DyLibLoadLogger.Type)?
    private let makeFallback: (() -> S.Interface)?
    private var fallback: S.Interface?
    /// Threads currently inside `makeFallback`.
    private var fallbackMakers: Set<DyLibLoadTracker.ThreadID> = []
    /// The error of the most recent load, cleared by a load that succeeds.
    private var lastFailure: (any Error)?
    private var previewOverride: S.Interface?
    /// Whether `overrideForPreviews` has any effect in this process.
    internal var honorsPreviewOverride = DyLibOverrides.isRunningForPreviews
    private let interfaceName = String(describing: S.Interface.self)
    private let tracker = DyLibLoadTracker.shared
    /// How long the main thread may wait for another thread's load before the
    /// logger's `didStall` is called.
    internal var stallThreshold: TimeInterval = 3

    /// `logger` receives one event per real load; cache hits are silent.
    /// `fallback` creates the value `resolve()` returns while the plugin
    /// cannot be loaded. It is not called until a load has failed, and the
    /// first value it produces is kept for the life of the connection.
    public init(
        logger: (any DyLibLoadLogger.Type)? = nil,
        loader: DyLibLoader = .shared,
        library: @escaping () -> DyLibLibrary,
        fallback: (() -> S.Interface)? = nil
    ) {
        self.library = library
        self.logger = logger
        self.makeFallback = fallback
        loadOperation = { try loader.load(S.self, from: $0) }
    }

    /// Test seam. `loadOperation` must throw `DyLibError`, as `DyLibLoader` does.
    internal init(
        logger: (any DyLibLoadLogger.Type)? = nil,
        path: String = "",
        fallback: (() -> S.Interface)? = nil,
        loadOperation: @escaping () throws -> S.Interface
    ) {
        self.library = { DyLibLibrary(path: path) }
        self.logger = logger
        self.makeFallback = fallback
        self.loadOperation = { _ in try loadOperation() }
    }

    /// The plugin, loading it first if needed. Every call after a failed load
    /// tries again, and a failure is always thrown, fallback or not. An
    /// override is returned as it is, without loading anything.
    public func loadIfNeeded() throws -> S.Interface {
        if let override = activeOverride {
            return override
        }
        return try loadPlugin(retryingFailure: true)
    }

    /// What a connection's `instance` forwards to: the override if one is
    /// active, otherwise the plugin, otherwise the fallback.
    ///
    /// Without a fallback this is `loadIfNeeded()`. With one it never throws:
    /// the first failed load is reported to the logger as usual, and from then
    /// on the fallback answers without another attempt until a call to
    /// `loadIfNeeded()` succeeds. A use that would have thrown
    /// `DyLibError.reentrantLoad` gets the fallback as well.
    public func resolve() throws -> S.Interface {
        if let override = activeOverride {
            return override
        }
        guard let makeFallback else {
            return try loadPlugin(retryingFailure: true)
        }
        do {
            return try loadPlugin(retryingFailure: false)
        } catch {
            return fallbackInstance(makeFallback)
        }
    }

    /// Loads the plugin ahead of its first use without blocking the caller.
    ///
    /// The load runs on a background queue at the caller's priority while the
    /// calling task is suspended, so this is safe to await on the main actor.
    /// It is the same load a first use performs: a use that arrives while it
    /// runs waits for it and shares its result, and the logger hears about it
    /// once. Like `loadIfNeeded()` it throws when the load fails, fallback or
    /// not, and tries again when called after a failure.
    ///
    /// Under an override nothing is loaded and this returns at once. A load
    /// cannot be abandoned halfway, so cancelling the calling task does not
    /// stop it; `preload()` returns when the load is over.
    public func preload() async throws {
        if activeOverride != nil || isLoaded {
            return
        }
        // Read here: the queue's block does not run in this task.
        let queue = DispatchQueue.global(qos: Self.qos(for: Task.currentPriority))
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async {
                continuation.resume(with: Result { _ = try self.loadPlugin(retryingFailure: true) })
            }
        }
    }

    private static func qos(for priority: TaskPriority) -> DispatchQoS.QoSClass {
        if priority >= .userInitiated { return .userInitiated }
        if priority >= .medium { return .default }
        if priority >= .utility { return .utility }
        return .background
    }

    /// `retryingFailure: false` rethrows the last load's error instead of
    /// loading again, so that a connection living on its fallback does not
    /// reopen the image, and call the logger, on every use.
    private func loadPlugin(retryingFailure: Bool) throws -> S.Interface {
        let connection = ObjectIdentifier(self)
        let thread = DyLibLoadTracker.currentThread

        condition.lock()
        while true {
            switch state {
            case .loaded(let instance):
                condition.unlock()
                return instance

            case .idle:
                if !retryingFailure, let lastFailure {
                    condition.unlock()
                    throw lastFailure
                }
                state = .loading
                tracker.beginLoading(connection, named: interfaceName, on: thread)
                condition.unlock()
                return try load(connection: connection, thread: thread)

            case .loading:
                // Another thread is loading: wait for its result, unless this
                // thread is (directly or through other waiting threads) the
                // one it depends on.
                if let cycle = tracker.beginWaiting(for: connection, on: thread) {
                    condition.unlock()
                    throw DyLibError.reentrantLoad(chain: cycle)
                }
                waitForLoader()
                tracker.endWaiting(on: thread)
            }
        }
    }

    /// Runs one real load with the lock released, then publishes the outcome
    /// and wakes every waiter. After a failure the state is idle again, so the
    /// next caller (or one woken waiter) retries.
    private func load(connection: DyLibLoadTracker.Connection, thread: DyLibLoadTracker.ThreadID) throws -> S.Interface {
        let library = library()
        logger?.willLoad(DyLibLoadStart(interface: interfaceName, path: library.path))
        // The clock is read only when someone is listening.
        let start = logger == nil ? 0 : DispatchTime.now().uptimeNanoseconds

        let result = Result { try loadOperation(library) }

        condition.lock()
        switch result {
        case .success(let instance):
            state = .loaded(instance)
            lastFailure = nil
        case .failure(let error):
            state = .idle
            lastFailure = error
        }
        tracker.endLoading(connection, on: thread)
        condition.broadcast()
        condition.unlock()

        if let logger {
            switch result {
            case .success:
                logger.didLoad(DyLibLoadResult(
                    interface: interfaceName,
                    path: library.path,
                    duration: Self.seconds(since: start),
                    error: nil
                ))
            case .failure(let error as DyLibError):
                logger.didLoad(DyLibLoadResult(
                    interface: interfaceName,
                    path: library.path,
                    duration: Self.seconds(since: start),
                    error: error
                ))
            case .failure:
                break
            }
        }
        return try result.get()
    }

    /// Waits, with the lock held on entry and exit, until the loading thread
    /// publishes an outcome. A main thread that waits past `stallThreshold`
    /// is reported once: the loader cannot tell a slow load from a plugin
    /// initializer that is itself blocked on the main thread.
    private func waitForLoader() {
        guard let logger, Thread.isMainThread else {
            condition.wait()
            return
        }
        let start = DispatchTime.now().uptimeNanoseconds
        if condition.wait(until: Date().addingTimeInterval(stallThreshold)) {
            return
        }
        guard case .loading = state else { return }
        condition.unlock()
        logger.didStall(DyLibLoadStall(
            interface: interfaceName,
            path: library().path,
            waited: Self.seconds(since: start)
        ))
        condition.lock()
        if case .loading = state {
            condition.wait()
        }
    }

    private static func seconds(since start: UInt64) -> TimeInterval {
        let elapsed = DispatchTime.now().uptimeNanoseconds &- start
        return TimeInterval(elapsed) / 1_000_000_000
    }

    /// The one fallback value, created on first need with the lock released.
    /// Threads that race to create it all return the value stored first.
    private func fallbackInstance(_ make: () -> S.Interface) -> S.Interface {
        let thread = DyLibLoadTracker.currentThread
        condition.lock()
        if let fallback {
            condition.unlock()
            return fallback
        }
        guard fallbackMakers.insert(thread).inserted else {
            condition.unlock()
            // The fallback would be needed to finish creating itself.
            fatalError("The fallback for \(interfaceName) used its own connection in init()")
        }
        condition.unlock()

        let made = make()

        return condition.withLock {
            fallbackMakers.remove(thread)
            if let fallback {
                return fallback
            }
            fallback = made
            return made
        }
    }

    // MARK: Overrides

    /// Runs `operation` with `implementation` standing in for the plugin.
    ///
    /// Inside `operation`, and in tasks created there, `resolve()` and
    /// `loadIfNeeded()` return `implementation` and nothing is loaded. The
    /// override is bound to the current task, so tests running concurrently
    /// each see only their own, and it ends when `operation` returns. A thread
    /// or dispatch queue block started inside does not see it.
    public func withOverride<R>(
        _ implementation: S.Interface,
        operation: () throws -> R
    ) rethrows -> R {
        try DyLibOverrides.$current.withValue(overrides(adding: implementation), operation: operation)
    }

    /// Runs `operation` with `implementation` standing in for the plugin.
    public func withOverride<R>(
        _ implementation: S.Interface,
        isolation: isolated (any Actor)? = #isolation,
        operation: () async throws -> R
    ) async rethrows -> R {
        // `isolation` makes this function, and so the scope it opens, run on
        // the caller's actor.
        try await DyLibOverrides.$current.withValue(overrides(adding: implementation)) {
            try await operation()
        }
    }

    /// Makes `implementation` stand in for the plugin for the rest of the
    /// process, or stops doing so when passed `nil`.
    ///
    /// It only has an effect in a process Xcode runs to render previews, where
    /// views are evaluated outside any scope `withOverride` could cover. In a
    /// test run or a shipped app it does nothing, so it cannot leak there.
    public func overrideForPreviews(_ implementation: S.Interface?) {
        condition.withLock { previewOverride = implementation }
    }

    private func overrides(adding implementation: S.Interface) -> DyLibOverrides {
        var overrides = DyLibOverrides.current
        overrides.entries[ObjectIdentifier(self)] = (self, implementation)
        return overrides
    }

    private var activeOverride: S.Interface? {
        if let entry = DyLibOverrides.current.entries[ObjectIdentifier(self)] {
            return (entry.implementation as! S.Interface)
        }
        guard honorsPreviewOverride else { return nil }
        return condition.withLock { previewOverride }
    }

    /// Whether the plugin itself is loaded. Overrides and the fallback do not
    /// count.
    public var isLoaded: Bool {
        condition.withLock {
            if case .loaded = state { return true }
            return false
        }
    }
}

/// The overrides bound to the current task by `withOverride`.
struct DyLibOverrides: @unchecked Sendable {
    @TaskLocal static var current = DyLibOverrides()

    /// Keyed by connection. Each entry keeps its connection alive, so a key
    /// cannot come to mean a different connection while the entry exists.
    var entries: [ObjectIdentifier: (connection: AnyObject, implementation: Any)] = [:]

    static let isRunningForPreviews =
        ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
}

public protocol DyLibPluginConnection {
    associatedtype Interface

    static var library: DyLibLibrary { get }
    static func loadIfNeeded() throws -> Interface
    /// Loads the plugin ahead of its first use without blocking the caller.
    /// See `DyLibLazyPlugin.preload()`.
    static func preload() async throws
    static var isLoaded: Bool { get }
}

/// Operations on several `@DyLibConnect` connections at once.
public enum DyLibConnections {
    /// Preloads every connection listed, all at the same time, and returns
    /// when all of them are done.
    ///
    /// One failure does not stop the others: every connection is attempted,
    /// and then the error of the first one in the list that failed is thrown.
    /// Each connection's `isLoaded` and logger tell them apart. Connections
    /// with an active override are skipped, as they are by their own
    /// `preload()`.
    public static func preload(_ connections: any DyLibPluginConnection.Type...) async throws {
        try await preload(connections)
    }

    /// Preloads every connection in `connections`.
    public static func preload(_ connections: [any DyLibPluginConnection.Type]) async throws {
        let failures = await withTaskGroup(of: (Int, (any Error)?).self) { group in
            for (index, type) in connections.enumerated() {
                let connection = Connection(type: type)
                group.addTask {
                    do {
                        try await connection.type.preload()
                        return (index, nil)
                    } catch {
                        return (index, error)
                    }
                }
            }
            var failures: [Int: any Error] = [:]
            for await (index, error) in group {
                failures[index] = error
            }
            return failures
        }
        if let first = failures.keys.min(), let error = failures[first] {
            throw error
        }
    }

    /// A connection is an enum used as a namespace, and a reference to such a
    /// type is safe to hand to another task.
    private struct Connection: @unchecked Sendable {
        let type: any DyLibPluginConnection.Type
    }
}

public extension DyLibLibrary {
    static func framework(
        _ name: String,
        bundle: Bundle = .main,
        dependencies: [DyLibLibrary] = [],
        flags: DyLibOpenFlags = [.now, .local, .first]
    ) -> DyLibLibrary {
        let frameworksURL = bundle.privateFrameworksURL
            ?? bundle.bundleURL.appendingPathComponent("Frameworks", isDirectory: true)
        let executableURL = frameworksURL
            .appendingPathComponent("\(name).framework", isDirectory: true)
            .appendingPathComponent(name, isDirectory: false)
        return DyLibLibrary(
            path: executableURL.path,
            dependencies: dependencies,
            flags: flags
        )
    }
}
