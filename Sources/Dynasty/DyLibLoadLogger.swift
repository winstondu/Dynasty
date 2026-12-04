import Foundation

/// Receives one event per real lazy load performed by a connection.
///
/// Pass a conforming type to `@DyLibConnect(..., logger: PluginLog.self)`.
/// Cache hits never produce events; a failed load produces one and the next
/// call retries, so every attempt is visible. No lock is held during a
/// callback. `willLoad` runs while the connection is still loading, so using
/// the connection from it throws `DyLibError.reentrantLoad`. By the time
/// `didLoad` runs the outcome is published: after a success the connection
/// returns the instance; after a failure it throws that failure instead of
/// starting another load.
public protocol DyLibLoadLogger {
    /// Called immediately before `dlopen` of the connection's image begins.
    static func willLoad(_ event: DyLibLoadStart)
    /// Called after the load finishes, on success and on failure. A failure is
    /// reported here before a non-throwing proxy requirement traps on it, or
    /// before the connection's fallback answers in the plugin's place, also
    /// for a thread that was waiting for the load. Such a thread waits for
    /// this call to return, for a few seconds at most, so it must not be
    /// waited for here.
    static func didLoad(_ event: DyLibLoadResult)
    /// Called on the main thread, at most once per call to the connection,
    /// when that call has waited several seconds for a load that another
    /// thread started (or for its retries). The usual cause is a plugin
    /// initializer that is blocked on the main thread (for example in
    /// `DispatchQueue.main.sync`), which is a deadlock the loader cannot
    /// detect or break. The wait continues after this call.
    static func didStall(_ event: DyLibLoadStall)
}

public extension DyLibLoadLogger {
    static func willLoad(_ event: DyLibLoadStart) {}
    static func didStall(_ event: DyLibLoadStall) {}
}

public struct DyLibLoadStart: Sendable {
    /// The interface name, for example `"Animal"`.
    public let interface: String
    /// The resolved path of the connection's framework executable.
    public let path: String

    public init(interface: String, path: String) {
        self.interface = interface
        self.path = path
    }
}

public struct DyLibLoadResult: Sendable {
    public let interface: String
    public let path: String
    /// Seconds from the first call to a usable instance, measured on the
    /// monotonic uptime clock. It covers `dlopen` of the image and its
    /// dependencies, the symbol lookup, header validation, and the factory call.
    public let duration: TimeInterval
    /// `nil` on success.
    public let error: DyLibError?

    public init(interface: String, path: String, duration: TimeInterval, error: DyLibError?) {
        self.interface = interface
        self.path = path
        self.duration = duration
        self.error = error
    }
}

public struct DyLibLoadStall: Sendable {
    /// The interface the main thread is waiting for.
    public let interface: String
    public let path: String
    /// Seconds the main thread had waited when the event was sent.
    public let waited: TimeInterval

    public init(interface: String, path: String, waited: TimeInterval) {
        self.interface = interface
        self.path = path
        self.waited = waited
    }
}
