import Dynasty
import GreeterInterface

public struct English: Greeter {
    public init() {}

    public func greet() -> String { "Hello" }
    public func farewell() -> String { "Goodbye" }
}

// What `@DyLibExport(Greeter.self)` expanded to before entry ABI 2, written
// out by hand: a plugin compiled with that Dynasty calls this entry builder,
// which takes no ABI version and no fingerprint.
@available(*, deprecated)
@_cdecl("__dylib_entry_Greeter")
public func __dylib_export_English() -> UnsafeMutableRawPointer {
    dyLibMakeEntry(spec: GreeterPluginSpec.self, factory: { English() as any Greeter })
}
