import Dynasty

// One interface at three points in its history, under the same name and the
// same `version:`. `run.sh` builds one stale plugin with
// `-D INTERFACE_AS_OF_LAST_RELEASE`, another with
// `-D INTERFACE_BEFORE_CONSTRAINT_WAS_DROPPED`, and everything else with
// neither.

#if INTERFACE_AS_OF_LAST_RELEASE

@DyLibInterface
public protocol Greeter {
    func greet() -> String
}

#elseif INTERFACE_BEFORE_CONSTRAINT_WAS_DROPPED

// The members match the current protocol and only the `where` clause
// differs. A plugin built against this body has a witness table that starts
// with its `CustomStringConvertible` conformance, where the host expects
// `farewell`.
@DyLibInterface(proxy: false)
public protocol Greeter where Self: CustomStringConvertible {
    func farewell() -> String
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
