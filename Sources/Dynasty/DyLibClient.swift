import Foundation

/// A thread-safe, retryable lazy reference to a dynamically loaded plugin.
///
/// The first caller performs the load; callers on other threads wait for it
/// and share its result. The connection's lock is held only to read or change
/// its state, never while plugin code or a logger runs. A load that would have
/// to wait for itself throws `DyLibError.reentrantLoad`.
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
    private let interfaceName = String(describing: S.Interface.self)
    private let tracker = DyLibLoadTracker.shared
    /// Failures whose `didLoad` is running, by the thread reporting them.
    private var failuresBeingReported: [DyLibLoadTracker.ThreadID: DyLibError] = [:]
    /// How long the main thread may wait for another thread's load before the
    /// logger's `didStall` is called.
    internal var stallThreshold: TimeInterval = 3

    /// `logger` receives one event per real load; cache hits are silent.
    public init(
        logger: (any DyLibLoadLogger.Type)? = nil,
        loader: DyLibLoader = .shared,
        library: @escaping () -> DyLibLibrary
    ) {
        self.library = library
        self.logger = logger
        loadOperation = { try loader.load(S.self, from: $0) }
    }

    internal init(loadOperation: @escaping () throws -> S.Interface) {
        self.library = { DyLibLibrary(path: "") }
        self.logger = nil
        self.loadOperation = { _ in try loadOperation() }
    }

    /// Test seam. `loadOperation` must throw `DyLibError`, as `DyLibLoader` does.
    internal init(
        logger: (any DyLibLoadLogger.Type)?,
        path: String,
        loadOperation: @escaping () throws -> S.Interface
    ) {
        self.library = { DyLibLibrary(path: path) }
        self.logger = logger
        self.loadOperation = { _ in try loadOperation() }
    }

    public func loadIfNeeded() throws -> S.Interface {
        let connection = ObjectIdentifier(self)
        let thread = DyLibLoadTracker.currentThread
        // A stall is reported at most once per call, timed from the start of
        // the call however many loads it waits through.
        var stall = logger != nil && Thread.isMainThread
            ? StallWatch(threshold: stallThreshold)
            : nil

        condition.lock()
        while true {
            switch state {
            case .loaded(let instance):
                condition.unlock()
                return instance

            case .idle:
                // This thread is in `didLoad` reporting this connection's
                // failure. Another load here would report another failure to
                // the same logger, without end.
                if let failure = failuresBeingReported[thread] {
                    condition.unlock()
                    throw failure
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
                let stalled = waitForLoader(stall: &stall)
                // The wait is unregistered before a logger runs, so a logger
                // that waits on another connection cannot overwrite it. The
                // next pass of the loop registers it again, checking for a
                // cycle formed in the meantime.
                tracker.endWaiting(on: thread)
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
    /// next caller (or one woken waiter) retries.
    private func load(connection: DyLibLoadTracker.Connection, thread: DyLibLoadTracker.ThreadID) throws -> S.Interface {
        let library = library()
        logger?.willLoad(DyLibLoadStart(interface: interfaceName, path: library.path))
        // The clock is read only when someone is listening.
        let start = logger == nil ? 0 : DispatchTime.now().uptimeNanoseconds

        let result = Result { try loadOperation(library) }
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

        condition.lock()
        if case .success(let instance) = result {
            state = .loaded(instance)
        } else {
            state = .idle
        }
        if reports, let failure {
            failuresBeingReported[thread] = failure
        }
        tracker.endLoading(connection, on: thread)
        condition.broadcast()
        condition.unlock()

        if reports, let logger {
            logger.didLoad(DyLibLoadResult(
                interface: interfaceName,
                path: library.path,
                duration: Self.seconds(since: start),
                error: failure
            ))
            if failure != nil {
                condition.withLock { failuresBeingReported[thread] = nil }
            }
        }
        return try result.get()
    }

    /// Waits, with the lock held on entry and exit, until woken. When a main
    /// thread's wait in this call passes `stallThreshold` while the load is
    /// still running, returns the time waited so the caller can report it,
    /// once: the loader cannot tell a slow load from a plugin initializer
    /// that is itself blocked on the main thread.
    private func waitForLoader(stall: inout StallWatch?) -> TimeInterval? {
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

    public var isLoaded: Bool {
        condition.withLock {
            if case .loaded = state { return true }
            return false
        }
    }
}

public protocol DyLibPluginConnection {
    associatedtype Interface

    static var library: DyLibLibrary { get }
    static func loadIfNeeded() throws -> Interface
    static var isLoaded: Bool { get }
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
