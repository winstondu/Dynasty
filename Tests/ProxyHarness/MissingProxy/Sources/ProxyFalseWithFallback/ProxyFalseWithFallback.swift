import Dynasty

@DyLibInterface(proxy: false)
public protocol Counter {
    mutating func increment()
}

struct NoCounter: Counter {
    mutating func increment() {}
}

// Must not compile: a fallback does not stand in for the missing proxy.
@DyLibConnect(Counter.self, framework: "CounterPlugin", fallback: NoCounter.self)
enum CounterPlugin {}
