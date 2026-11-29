import Dynasty

// One interface at two points in its history, under the same name and the
// same `version:`. `run.sh` builds the stale plugin with
// `-D INTERFACE_AS_OF_LAST_RELEASE` and everything else without it.

#if INTERFACE_AS_OF_LAST_RELEASE

@DyLibInterface
public protocol Greeter {
    func greet() -> String
}

#else

// `farewell()` now comes first, so a plugin built before this edit has
// `greet` in the witness table slot where the host expects `farewell`, and
// nothing in the slot where the host expects `greet`.
@DyLibInterface
public protocol Greeter {
    func farewell() -> String
    func greet() -> String
}

#endif
