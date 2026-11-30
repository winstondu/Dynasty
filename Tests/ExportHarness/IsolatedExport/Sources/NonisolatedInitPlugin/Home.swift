import Dynasty
import MainActorInterface

@DyLibExport(Screen.self)
public struct Home: Screen {
    nonisolated public init() {}
    public func title() -> String { "Home" }
}
