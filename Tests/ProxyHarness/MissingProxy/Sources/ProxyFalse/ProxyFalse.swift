import Dynasty

@DyLibInterface(proxy: false)
public protocol Counter {
    mutating func increment()
}

// Must not compile: Counter opted out of its proxy.
@DyLibConnect(Counter.self, framework: "CounterPlugin")
enum CounterPlugin {}
