import Dynasty

@DyLibInterface
@MainActor
public protocol Screen {
    func title() -> String
}
