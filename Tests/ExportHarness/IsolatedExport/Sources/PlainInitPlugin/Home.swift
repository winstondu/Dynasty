import Dynasty
import MainActorInterface

// Must not compile: conforming to a @MainActor interface makes this init()
// main-actor isolated, and the loader creates the plugin outside any actor.
@DyLibExport(Screen.self)
public struct Home: Screen {
    public init() {}
    public func title() -> String { "Home" }
}
