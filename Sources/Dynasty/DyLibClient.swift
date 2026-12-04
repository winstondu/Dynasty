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
///
/// When library selection or plugin initialization uses another connection's
/// scoped override, the load's outcome is kept within that override's scope.
public final class DyLibLazyPlugin<S: DyLibPluginSpec>: @unchecked Sendable {
    private enum State {
        case idle
        case loading(LoadAttempt)
        case loaded(S.Interface)
    }

    /// A waiter retains the attempt it joined while newer loads can start.
    /// Its scoped failure is visible only to callers in that same scope.
    private final class LoadAttempt {
        var scopedFailure: (scope: DyLibOverrides.Scope, error: any Error)?
        var isReportingFailure = false
    }

    /// What a caller does with the failure of an earlier load.
    private enum FailurePolicy {
        /// Loads again, also after waiting for a load that failed.
        case retry
        /// Loads again after a failure it finds, but takes the failure of a
        /// load it waited for as its own result.
        case retryUnlessWaited
        /// Rethrows the failure without loading, so that a connection living
        /// on its fallback does not reopen the image, and call the logger, on
        /// every use.
        case reuse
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
    /// How many loads have failed. A thread that waited for a load compares
    /// this with what it read on arrival to learn whether that load failed.
    private var failureCount = 0
    /// Threads whose logger is being told about a failed load, one entry per
    /// call in progress.
    private var failureReporters: [DyLibLoadTracker.ThreadID] = []
    /// The thread performing the load while the state is `.loading`.
    private var loaderThread: pthread_t?
    private var previewOverride: S.Interface?
    /// Whether `overrideForPreviews` has any effect in this process.
    internal var honorsPreviewOverride = DyLibOverrides.isRunningForPreviews
    private let interfaceName = String(describing: S.Interface.self)
    private let tracker = DyLibLoadTracker.shared
    /// Failures whose `didLoad` is running, by the thread reporting them.
    private var failuresBeingReported: [DyLibLoadTracker.ThreadID: DyLibError] = [:]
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
        let overrides = DyLibOverrides.visible
        if let override = activeOverride(in: overrides) {
            return override
        }
        return try loadPlugin(.retry, in: overrides.scope)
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
        let overrides = DyLibOverrides.visible
        if let override = activeOverride(in: overrides) {
            return override
        }
        guard let makeFallback else {
            return try loadPlugin(.retry, in: overrides.scope)
        }
        do {
            return try loadPlugin(.reuse, in: overrides.scope)
        } catch {
            return fallbackInstance(makeFallback, in: overrides.scope)
        }
    }

    /// Loads the plugin ahead of its first use without blocking the caller.
    ///
    /// The load runs on a background queue at the caller's priority while the
    /// calling task is suspended, so this is safe to await on the main actor.
    /// It is the same load a first use performs: a use that arrives while it
    /// runs waits for it and shares its result, and the logger hears about it
    /// once. Like `loadIfNeeded()` it throws when the load fails, fallback or
    /// not, and tries again when called after a failure. Preloads that are
    /// waiting for the same load when it fails all throw its error; none of
    /// them loads again.
    ///
    /// Under an override nothing is loaded and this returns at once. The
    /// overrides of other connections that are in effect for the caller are
    /// in effect for the load as well, so a plugin whose `init()` uses an
    /// overridden connection gets the override, as it would on a first use.
    /// A load cannot be abandoned halfway, so cancelling the calling task
    /// does not stop it; `preload()` returns when the load is over.
    public func preload() async throws {
        if activeOverride(in: DyLibOverrides.visible) != nil || isLoaded {
            return
        }
        try await DyLibPreload.run {
            _ = try self.loadPlugin(.retryUnlessWaited, in: DyLibOverrides.visible.scope)
        }
    }

    /// `scope` is the caller's override scope, if it is in one.
    private func loadPlugin(_ policy: FailurePolicy, in scope: DyLibOverrides.Scope?) throws -> S.Interface {
        // What an earlier load in this scope left behind comes first, so that
        // the scope keeps the plugin that was built from its overrides.
        var scopedFailure: (any Error)?
        if let scope, let outcome = scope.outcome(for: self) {
            switch outcome {
            case .success(let instance):
                // Whatever the caller is loading is built from it too.
                if DyLibOverrides.noteRead() {
                    return instance as! S.Interface
                }
            case .failure(let error):
                scopedFailure = error
            }
        }
        let connection = ObjectIdentifier(self)
        let thread = DyLibLoadTracker.currentThread
        var waitedForLoad = false
        var waitedForReport = false
        // A stall is reported at most once per call, timed from the start of
        // the call however many loads it waits through.
        var stall = logger != nil && Thread.isMainThread
            ? StallWatch(threshold: stallThreshold)
            : nil

        condition.lock()
        let failuresOnArrival = failureCount
        while true {
            switch state {
            case .loaded(let instance):
                condition.unlock()
                return instance

            case .idle:
                if waitedForLoad, case .success(let instance)? = scope?.outcome(for: self),
                   DyLibOverrides.noteRead() {
                    // The load this thread waited for was kept for the scope.
                    condition.unlock()
                    return instance as! S.Interface
                }
                // This thread is in `didLoad` reporting this connection's
                // failure. Another load here would report another failure to
                // the same logger, without end.
                if let failure = failuresBeingReported[thread] {
                    condition.unlock()
                    throw failure
                }
                if policy == .reuse, let scopedFailure, DyLibOverrides.noteRead() {
                    condition.unlock()
                    throw scopedFailure
                }
                let takesFailure = policy == .reuse
                    || (policy == .retryUnlessWaited && waitedForLoad && failureCount != failuresOnArrival)
                if takesFailure, let lastFailure {
                    // The logger hears of a failure before anyone acts on it.
                    if !waitedForReport, awaitFailureReport(on: thread) {
                        waitedForReport = true
                        continue
                    }
                    condition.unlock()
                    throw lastFailure
                }
                let attempt = LoadAttempt()
                state = .loading(attempt)
                loaderThread = pthread_self()
                tracker.beginLoading(connection, named: interfaceName, on: thread)
                condition.unlock()
                return try load(attempt, connection: connection, thread: thread, in: scope)

            case .loading(let attempt):
                // Another thread is loading: wait for its result, unless this
                // thread is (directly or through other waiting threads) the
                // one it depends on.
                if let cycle = tracker.beginWaiting(for: connection, on: thread) {
                    condition.unlock()
                    throw DyLibError.reentrantLoad(chain: cycle)
                }
                let stalled = waitForLoader(stall: &stall)
                // The wait is unregistered before a logger runs, so a logger
                // that waits on another connection cannot overwrite it. The
                // next pass of the loop registers it again, checking for a
                // cycle formed in the meantime.
                tracker.endWaiting(on: thread)
                waitedForLoad = true
                if policy != .retry, let failure = attempt.scopedFailure,
                   failure.scope === scope, DyLibOverrides.noteRead() {
                    waitForFailureReport { attempt.isReportingFailure }
                    condition.unlock()
                    throw failure.error
                }
                if let waited = stalled, let logger {
                    condition.unlock()
                    logger.didStall(DyLibLoadStall(
                        interface: interfaceName,
                        path: library().path,
                        waited: waited
                    ))
                    condition.lock()
                }
            }
        }
    }

    /// Runs one real load with the lock released, then publishes the outcome
    /// and wakes every waiter. After a failure the state is idle again, so the
    /// next caller retries.
    ///
    /// When library selection or plugin initialization reads a scoped
    /// override, directly or in a task it creates, the outcome stays in the
    /// override's scope.
    private func load(
        _ attempt: LoadAttempt,
        connection: DyLibLoadTracker.Connection,
        thread: DyLibLoadTracker.ThreadID,
        in scope: DyLibOverrides.Scope?
    ) throws -> S.Interface {
        let callerOverrides = DyLibOverrides.current
        var path = ""
        var start: UInt64 = 0
        let (result, readOverride) = DyLibOverrides.trackingReads {
            let library = library()
            path = library.path
            if let logger {
                DyLibOverrides.$current.withValue(callerOverrides) {
                    logger.willLoad(DyLibLoadStart(interface: interfaceName, path: library.path))
                }
                start = DispatchTime.now().uptimeNanoseconds
            }
            return try loadOperation(library)
        }
        let scope = readOverride ? scope : nil
        let failure: DyLibError?
        if case .failure(let error as DyLibError) = result {
            failure = error
        } else {
            failure = nil
        }
        // Errors that are not `DyLibError` come only from test seams and
        // are not reported.
        let reports: Bool
        switch result {
        case .success: reports = logger != nil
        case .failure: reports = logger != nil && failure != nil
        }

        var reportsFailure = false
        condition.lock()
        state = .idle
        loaderThread = nil
        if let scope {
            scope.keep(result.map { $0 as Any }, for: self)
            if case .failure(let error) = result {
                attempt.scopedFailure = (scope, error)
                attempt.isReportingFailure = reports
            }
        } else {
            switch result {
            case .success(let instance):
                state = .loaded(instance)
                lastFailure = nil
            case .failure(let error):
                lastFailure = error
                failureCount &+= 1
                if reports {
                    // Other threads wait for this report before acting on
                    // the failure.
                    failureReporters.append(thread)
                    reportsFailure = true
                }
            }
        }
        if reports, let failure {
            // This thread, while it reports the failure, gets the failure
            // back from the connection instead of loading again.
            failuresBeingReported[thread] = failure
        }
        tracker.endLoading(connection, on: thread)
        condition.broadcast()
        condition.unlock()

        if reports, let logger {
            logger.didLoad(DyLibLoadResult(
                interface: interfaceName,
                path: path,
                duration: Self.seconds(since: start),
                error: failure
            ))
        }
        if reports, failure != nil {
            condition.withLock {
                attempt.isReportingFailure = false
                failuresBeingReported[thread] = nil
                if reportsFailure, let index = failureReporters.lastIndex(of: thread) {
                    failureReporters.remove(at: index)
                }
                condition.broadcast()
            }
        }
        return try result.get()
    }

    /// Waits, with the lock held on entry and exit, while another thread's
    /// logger is being told about the failure this thread is about to act on.
    /// True if it waited, in which case the state may have changed.
    ///
    /// The wait is bounded by `stallThreshold`: a logger that is itself
    /// waiting for this thread delays it, and does not hang it.
    private func awaitFailureReport(on thread: DyLibLoadTracker.ThreadID) -> Bool {
        guard !failureReporters.isEmpty, !failureReporters.contains(thread) else {
            return false
        }
        waitForFailureReport { !failureReporters.isEmpty }
        return true
    }

    private func waitForFailureReport(while isReporting: () -> Bool) {
        guard isReporting() else { return }
        let deadline = Date().addingTimeInterval(stallThreshold)
        while isReporting() {
            if !condition.wait(until: deadline) { break }
        }
    }

    /// Waits, with the lock held on entry and exit, until woken. The loading
    /// thread runs at no less than this thread's quality of service
    /// meanwhile, so a preload started at a low priority does not hold back a
    /// first use on the main thread.
    ///
    /// When a main thread's wait in this call passes `stallThreshold` while
    /// the load is still running, returns the time waited so the caller can
    /// report it, once: the loader cannot tell a slow load from a plugin
    /// initializer that is itself blocked on the main thread.
    private func waitForLoader(stall: inout StallWatch?) -> TimeInterval? {
        let boost = loaderThread.flatMap { loader -> pthread_override_t? in
            let qos = qos_class_self()
            return qos == QOS_CLASS_UNSPECIFIED ? nil : pthread_override_qos_class_start_np(loader, qos, 0)
        }
        defer {
            if let boost { pthread_override_qos_class_end_np(boost) }
        }
        guard let watch = stall else {
            condition.wait()
            return nil
        }
        if condition.wait(until: watch.deadline) {
            return nil
        }
        guard case .loading = state else { return nil }
        stall = nil
        return Self.seconds(since: watch.start)
    }

    /// The stall deadline of one `loadIfNeeded` call on the main thread.
    private struct StallWatch {
        let start: UInt64
        let deadline: Date

        init(threshold: TimeInterval) {
            start = DispatchTime.now().uptimeNanoseconds
            deadline = Date().addingTimeInterval(threshold)
        }
    }

    private static func seconds(since start: UInt64) -> TimeInterval {
        let elapsed = DispatchTime.now().uptimeNanoseconds &- start
        return TimeInterval(elapsed) / 1_000_000_000
    }

    /// The one fallback value, created on first need with the lock released.
    /// Threads that race to create it all return the value stored first. A
    /// fallback whose `init()` read a scoped override is kept for that
    /// override's scope instead.
    private func fallbackInstance(_ make: () -> S.Interface, in scope: DyLibOverrides.Scope?) -> S.Interface {
        if let scoped = scope?.fallback(for: self), DyLibOverrides.noteRead() {
            return scoped as! S.Interface
        }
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

        let (result, readOverride) = DyLibOverrides.trackingReads(make)
        let made = try! result.get()
        let scope = readOverride ? scope : nil

        return condition.withLock {
            fallbackMakers.remove(thread)
            if let fallback {
                return fallback
            }
            if let scope {
                return scope.keepFallback(made, for: self) as! S.Interface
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
    /// override is a task-local value, so tests running concurrently each see
    /// only their own. It ends for the caller when `operation` returns; a
    /// task created inside keeps it for as long as that task runs, as it
    /// keeps any task-local value. A thread or an asynchronously dispatched
    /// block started inside does not see it.
    ///
    /// Another connection that is first loaded inside `operation`, and whose
    /// plugin uses this one while it is created, gets `implementation` too,
    /// also when the plugin's `init()` uses it from a task it creates. That
    /// plugin is kept for the rest of `operation` and then dropped: the other
    /// connection is not loaded as far as anyone outside is concerned, and its
    /// next use loads it again. A plugin that did not use this one while it
    /// was created stays loaded, and a task its `init()` started does not see
    /// `implementation` once the load is over. A connection that is already
    /// loaded, or that a caller outside the scope is loading, keeps the plugin
    /// it has.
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
        guard honorsPreviewOverride else { return }
        let previous = condition.withLock {
            let previous = previewOverride
            previewOverride = implementation
            return previous
        }
        // Releasing an implementation can run its deinitializer.
        withExtendedLifetime(previous) {}
    }

    private func overrides(adding implementation: S.Interface) -> DyLibOverrides {
        var overrides = DyLibOverrides.visible
        overrides.entries[ObjectIdentifier(self)] = (self, implementation)
        overrides.scope = DyLibOverrides.Scope()
        return overrides
    }

    private func activeOverride(in overrides: DyLibOverrides) -> S.Interface? {
        if let entry = overrides.entries[ObjectIdentifier(self)], DyLibOverrides.noteRead() {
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
    /// The innermost `withOverride` call in effect, `nil` outside any.
    var scope: Scope?

    static let isRunningForPreviews =
        ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"

    /// What one `withOverride` call keeps until it returns: the outcomes of
    /// loads, and the fallbacks, that were built from one of its overrides.
    /// Publishing those on their connections would let the override outlive
    /// its scope and reach tasks that never had it.
    final class Scope: @unchecked Sendable {
        private let lock = NSLock()
        private var outcomes: [ObjectIdentifier: (connection: AnyObject, outcome: Result<Any, any Error>)] = [:]
        private var fallbacks: [ObjectIdentifier: (connection: AnyObject, fallback: Any)] = [:]

        func outcome(for connection: AnyObject) -> Result<Any, any Error>? {
            lock.withLock { outcomes[ObjectIdentifier(connection)]?.outcome }
        }

        func keep(_ outcome: Result<Any, any Error>, for connection: AnyObject) {
            lock.withLock { outcomes[ObjectIdentifier(connection)] = (connection, outcome) }
        }

        func fallback(for connection: AnyObject) -> Any? {
            lock.withLock { fallbacks[ObjectIdentifier(connection)]?.fallback }
        }

        /// The fallback kept first wins, as it does on a connection.
        func keepFallback(_ fallback: Any, for connection: AnyObject) -> Any {
            lock.withLock {
                let key = ObjectIdentifier(connection)
                if let kept = fallbacks[key] {
                    return kept.fallback
                }
                fallbacks[key] = (connection, fallback)
                return fallback
            }
        }
    }

    // MARK: Reads

    /// The load, if any, whose plugin code the current task is running: the
    /// caller's own, or the one that created this task.
    var load: Load?

    /// Whether a load read a scoped override while its plugin code ran.
    ///
    /// It travels with the task-local overrides rather than with a thread,
    /// so that a task created by the plugin's `init()` counts toward the load
    /// as well. Once a load is over and its plugin published, it is sealed: a
    /// task it left running gets no scoped override from then on, so a
    /// published plugin cannot go on using one.
    final class Load: @unchecked Sendable {
        /// Guards `read` and `sealed` of every load.
        private static let lock = NSLock()
        /// The load whose plugin code started this one.
        private let enclosing: Load?
        private var read = false
        private var sealed = false

        init(enclosing: Load?) {
            self.enclosing = enclosing
        }

        /// Records a read for this load and the loads enclosing it. False,
        /// with nothing recorded, when one of them is sealed.
        func noteRead() -> Bool {
            Self.lock.withLock {
                if isSealed { return false }
                var load: Load? = self
                while let current = load {
                    current.read = true
                    load = current.enclosing
                }
                return true
            }
        }

        /// Whether this load, or one enclosing it, is sealed.
        var isOver: Bool {
            Self.lock.withLock { isSealed }
        }

        /// Ends the load. True if it read an override; otherwise it is sealed.
        func finish() -> Bool {
            Self.lock.withLock {
                if !read { sealed = true }
                return read
            }
        }

        /// Read with `lock` held.
        private var isSealed: Bool {
            var load: Load? = self
            while let current = load {
                if current.sealed { return true }
                load = current.enclosing
            }
            return false
        }
    }

    /// The overrides in effect for the caller: none in a task started by a
    /// plugin that was published without using them.
    static var visible: DyLibOverrides {
        let overrides = current
        if let load = overrides.load, load.isOver {
            return DyLibOverrides()
        }
        return overrides
    }

    /// Records that the caller is being given a scoped override, for the
    /// load it is part of. False when it must not be given one after all,
    /// because that load has been published in the meantime.
    static func noteRead() -> Bool {
        current.load?.noteRead() ?? true
    }

    /// Runs loading code or a fallback's initializer and reports whether it
    /// read a scoped override directly or in a task it created.
    static func trackingReads<T>(
        _ body: () throws -> T
    ) -> (result: Result<T, any Error>, readOverride: Bool) {
        var overrides = visible
        let load = Load(enclosing: overrides.load)
        overrides.load = load
        let result = $current.withValue(overrides) { Result { try body() } }
        return (result, load.finish())
    }
}

/// Runs a load for `preload()`.
enum DyLibPreload {
    /// Runs `load` on a background queue while the calling task is suspended.
    ///
    /// The queue's block does not run in the caller's task, so what the load
    /// needs from the task is read here and handed over: its priority, and
    /// its overrides, which plugin code reached by the load must see as it
    /// would on a first use.
    static func run(_ load: @escaping () throws -> Void) async throws {
        let load = Load(run: load)
        let overrides = DyLibOverrides.visible
        let queue = DispatchQueue.global(qos: qos(for: Task.currentPriority))
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async {
                continuation.resume(with: Result {
                    try DyLibOverrides.$current.withValue(overrides, operation: load.run)
                })
            }
        }
    }

    /// A load is made to be run by whichever thread gets to it first.
    private struct Load: @unchecked Sendable {
        let run: () throws -> Void
    }

    private static func qos(for priority: TaskPriority) -> DispatchQoS.QoSClass {
        if priority >= .userInitiated { return .userInitiated }
        if priority >= .medium { return .default }
        if priority >= .utility { return .utility }
        return .background
    }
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

public extension DyLibPluginConnection {
    /// What a conformance written by hand gets when it does not provide its
    /// own: `loadIfNeeded()` on a background queue. `@DyLibConnect` forwards
    /// to `DyLibLazyPlugin.preload()` instead, which also lets preloads that
    /// are waiting for the same failed load share its error.
    static func preload() async throws {
        if isLoaded {
            return
        }
        let connection = DyLibConnections.Connection(type: self)
        try await DyLibPreload.run {
            _ = try connection.type.loadIfNeeded()
        }
    }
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
    public static func preload(
        isolation: isolated (any Actor)? = #isolation,
        _ connections: any DyLibPluginConnection.Type...
    ) async throws {
        try await preload(connections, isolation: isolation)
    }

    /// Preloads every connection in `connections`.
    ///
    /// The list is only read on the caller's actor, so it can be one that an
    /// actor or a `@MainActor` type keeps.
    public static func preload(
        _ connections: [any DyLibPluginConnection.Type],
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        let connections = connections.map(Connection.init)
        let failures = await withTaskGroup(of: (Int, (any Error)?).self) { group in
            for (index, connection) in connections.enumerated() {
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
    struct Connection: @unchecked Sendable {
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
