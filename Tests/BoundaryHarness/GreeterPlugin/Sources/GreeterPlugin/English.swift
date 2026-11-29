import Dynasty
import GreeterInterface

// Implements every requirement `Greeter` has had, so the same source builds
// against the interface as it is now and as it was last release.
@DyLibExport(Greeter.self)
public struct English: Greeter, CustomStringConvertible {
    public init() {}

    public var description: String { "English" }

    public func greet() -> String { "Hello" }
    public func farewell() -> String { "Goodbye" }
}
