import Foundation

/// Process-wide record of which thread is loading which connection and which
/// connection each blocked thread is waiting for.
///
/// A first load runs plugin code (image initializers, the plugin's `init()`),
/// and that code may use other connections. The tracker lets a connection see
/// a wait that could never end, such as two plugins whose initializers use
/// each other, and fail with `DyLibError.reentrantLoad` instead of hanging.
///
/// It can only see waits on connections. A plugin initializer that blocks on
/// anything else (`DispatchQueue.main.sync`, a lock, a semaphore) is invisible
/// here; see `DyLibLoadLogger.didStall`.
final class DyLibLoadTracker: @unchecked Sendable {
    static let shared = DyLibLoadTracker()

    typealias Connection = ObjectIdentifier
    typealias ThreadID = UInt

    static var currentThread: ThreadID {
        UInt(bitPattern: pthread_self())
    }

    private let lock = NSLock()
    private var names: [Connection: String] = [:]
    private var owners: [Connection: ThreadID] = [:]
    /// Connections each thread is loading, outermost first.
    private var loading: [ThreadID: [Connection]] = [:]
    /// The connection each thread is blocked on. A thread is registered only
    /// while it is blocked, never while a logger runs on it, so one entry per
    /// thread is enough and a nested wait cannot hide an outer one.
    private var waiting: [ThreadID: Connection] = [:]

    func beginLoading(_ connection: Connection, named name: String, on thread: ThreadID) {
        lock.withLock {
            names[connection] = name
            owners[connection] = thread
            loading[thread, default: []].append(connection)
        }
    }

    func endLoading(_ connection: Connection, on thread: ThreadID) {
        lock.withLock {
            owners[connection] = nil
            names[connection] = nil
            loading[thread]?.removeAll { $0 == connection }
            if loading[thread]?.isEmpty == true {
                loading[thread] = nil
            }
        }
    }

    /// Registers `thread` as waiting for `connection`, unless that wait could
    /// never end. In that case nothing is registered and the cycle is returned
    /// as interface names, starting and ending with the same one.
    func beginWaiting(for connection: Connection, on thread: ThreadID) -> [String]? {
        lock.withLock {
            if let cycle = cycle(closedBy: connection, on: thread) {
                return cycle
            }
            waiting[thread] = connection
            return nil
        }
    }

    func endWaiting(on thread: ThreadID) {
        lock.withLock { waiting[thread] = nil }
    }

    /// Follows "is loaded by a thread that is waiting for" links from
    /// `connection`. Reaching a connection that `thread` itself is loading
    /// means `thread` would be waiting on its own unfinished work.
    private func cycle(closedBy connection: Connection, on thread: ThreadID) -> [String]? {
        var path = [connection]
        var visited: Set<Connection> = [connection]
        var current = connection
        while let owner = owners[current] {
            if owner == thread {
                let mine = loading[thread] ?? []
                let start = mine.firstIndex(of: current) ?? mine.startIndex
                return (mine[start...] + path).map { names[$0] ?? "?" }
            }
            guard let next = waiting[owner], visited.insert(next).inserted else {
                return nil
            }
            path.append(next)
            current = next
        }
        return nil
    }
}
