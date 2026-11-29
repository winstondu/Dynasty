import Dynasty

// Must not compile: a class-constrained interface has no proxy.
@DyLibInterface
public protocol SharedState: AnyObject {
    var name: String { get set }
}

@DyLibConnect(SharedState.self, framework: "SharedStatePlugin")
enum SharedStatePlugin {}
