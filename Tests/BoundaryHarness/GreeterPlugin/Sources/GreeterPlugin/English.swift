import Dynasty
import GreeterInterface

// Implements every requirement `Greeter` has had, so the same source builds
// against the interface as it is now and as it was last release.
@DyLibExport(Greeter.self)
public struct English: Greeter {
    public init() {}

    public func greet() -> String { "Hello" }
    public func farewell() -> String { "Goodbye" }
}
