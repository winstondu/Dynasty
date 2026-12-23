# Dynasty

**Runtime dylib loading for Swift.**

> Dynasty is based on [DyLibRuntimeLoader](https://github.com/duyquang91/DyLibRuntimeLoader) by Steve Dao ([@duyquang91](https://github.com/duyquang91)). See [Credits](#credits).

Type-safe plugins for Swift on iOS and macOS: ship feature code as embedded dynamic frameworks that are **linked by nobody and loaded on first use**, with three Swift macros generating every symbol, entry point, and loader call so that the compiler, not a string, checks the wiring.

![A binary being loaded dynamically from storage into memory](res/sc_5.jpeg)

**Platforms:** iOS 13+ · macOS 10.15+ · tvOS 13+ · visionOS 1+ · Swift 6 toolchain (`swift-tools-version: 6.0`)

```swift
@DyLibConnect(Animal.self, framework: "AnimalImplementation")
enum DogPlugin {}

print(DogPlugin.instance.speak())   // AnimalImplementation.framework is dlopen'd here, not at launch
```

## Contents

- [Why dynamic loading](#why-dynamic-loading)
- [The pattern: interface, plugin, connection](#the-pattern-interface-plugin-connection)
- [What the macros generate](#what-the-macros-generate)
- [Conformance: what makes a plugin valid](#conformance-what-makes-a-plugin-valid)
- [What happens on the first call](#what-happens-on-the-first-call)
- [The golden rule: one copy of every shared module](#the-golden-rule-one-copy-of-every-shared-module)
- [A modern take on Meta's FBiOS dylibs and plugins](#a-modern-take-on-metas-fbios-dylibs-and-plugins)
- [Usage patterns](#usage-patterns)
- [Setting up an iOS app](#setting-up-an-ios-app)
- [App Store review](#app-store-review)
- [Reference](#reference): errors, unloading, repository layout, development, differences from DyLibRuntimeLoader
- [Credits](#credits)

## Why dynamic loading

Apps can use another binary in three ways. **Static linking** copies the code into the executable. **Dynamic linking** records the framework as a load command, so dyld maps, rebases, and binds it *before `main()`* on every launch whether or not the session uses it. **Dynamic loading** asks for the image later with `dlopen`, only when a feature needs it.

![Static and dynamic linking both pay for a feature before main(), on every launch, whether or not the session uses it](docs/diagrams/the-problem.svg)

Dynasty builds on the third. The app links only small **interface modules** (protocols) and the runtime. Concrete implementations live in frameworks that are *embedded* in the bundle but *not linked*, and they are opened the first time someone calls into them.

![Linked vs. loaded: interfaces are linked at launch, implementations are embedded but loaded on first use](docs/diagrams/architecture.svg)

That buys you:

- **Launch time.** Feature code is off the pre-main path. A framework that is never used this session is never mapped.
- **Decoupling.** The app imports `AnimalInterface`, never `Dog`. Implementations can be internal types and change without rebuilding the host, which is the [interface-module](https://swiftrocks.com/reducing-ios-build-times-by-using-interface-targets) build-time win, applied at runtime.
- **Failure isolation.** A missing linked framework kills the process at launch. A missing plugin only produces a `DyLibError.failedToOpen` when (and if) it is requested.

## The pattern: interface, plugin, connection

Every plugin system built with this library has exactly three roles, each marked by one macro.

**1. Interface module** (a `.dynamic` library shared by host and plugins):

```swift
import Dynasty

@DyLibInterface
public protocol Animal {
    func speak() -> String
}
```

**2. Plugin** (a framework that implements the interface; nobody links it):

```swift
import AnimalInterface
import Dynasty

@DyLibExport(Animal.self)
public struct Dog: Animal {
    public init() {}
    public func speak() -> String { "Woof!" }
}
```

**3. Connection** (in the host app, or in another plugin):

```swift
import AnimalInterface
import Dynasty

@DyLibConnect(Animal.self, framework: "AnimalImplementation")
enum DogPlugin {}

let message = DogPlugin.instance.speak()
```

That is the whole surface for the common case. There is no registry to populate, no manager to activate, no identifier string, and no symbol name anywhere in user code.

## What the macros generate

![The three macros and the code each generates, meeting at one derived entry symbol](docs/diagrams/macros.svg)

| Macro | Attached to | Generates |
| --- | --- | --- |
| `@DyLibInterface(version: Int = 1, proxy: Bool = true)` | a top-level protocol `P` | `PPluginSpec`: the typed loader (`load(from:)`, `loadWithHandle(from:)`), the entry symbol name, and the interface fingerprint. `PLazyProxy: P`: a value that forwards every requirement through a lazy resolver. |
| `@DyLibExport(P.self, version: Int = 1)` | a top-level, non-generic type conforming to `P` | `@_cdecl("__dylib_entry_P") func __dylib_export_<Type>()`, which returns a boundary header: the entry ABI and interface fingerprint the plugin was compiled with, and a factory `{ Type() as any P }`. |
| `@DyLibConnect(P.self, framework:, dependencies: [], bundle: nil, logger: nil, fallback: nil)` | a namespace `enum` | `library`, `instance: any P` (a `PLazyProxy`), `loadIfNeeded()`, `preload()`, `isLoaded`, `withOverride(_:operation:)`, `overrideForPreviews(_:)`, and conformance to `DyLibPluginConnection`. |

The entry symbol is **derived, never typed**: `__dylib_entry_<Protocol>` for version 1 and `__dylib_entry_<Protocol>_v<N>` otherwise. Both sides compute it from the same protocol name and version, so the host's `dlsym` and the plugin's `@_cdecl` cannot drift apart through a typo. You can inspect any expansion in Xcode with **Editor ▸ Expand Macro**.

## Conformance: what makes a plugin valid

A plugin "conforms" at two levels: Swift conformance, which the compiler checks, and boundary conformance, which the loader checks before trusting anything in the image.

**Checked at compile time**

- The exported type conforms to the interface (`Dog() as any Animal` must type-check).
- It has an accessible zero-argument `init()`.
- It is a top-level, non-generic type, and `@DyLibInterface` is on a top-level protocol. Violations are named macro diagnostics, not linker errors.
- The connection's dependencies are *types* (`[TrickPlugin.self]`), so a misspelled dependency does not compile.

**Checked at load time, in this order**

Every entry point returns a pointer to a fixed, C-layout header. The host reads it with raw loads, so it never interprets an unknown pointer as a Swift object:

![The DyLibEntryHeader boundary contract and the host's validation ladder](docs/diagrams/entry-header.svg)

1. **Symbol present.** `dlsym` on the target image only (`RTLD_FIRST`) must find the derived entry symbol, or the load fails with `symbolNotFound`. This is how version bumps fail loudly.
2. **Magic.** The header's first field must be `0x44594C42` ("DYLB"), or the load fails with `invalidEntry`. The pointer is *not* freed, because the runtime did not allocate it.
3. **ABI version.** The header's second field is the entry ABI the plugin was compiled for. It must equal the host runtime's `DyLibABI.current` (now `2`), or the load fails with `abiMismatch`. For ABI 1, this runtime's own earlier layout (magic, ABI version, box), the host reads the box pointer, frees the header and releases the box, and reads nothing past it. A header for any other ABI is neither read further nor freed: its layout is unknown, so it is leaked rather than guessed at. A plugin built with a Dynasty from before ABI 2 fails here.
4. **Spec identity.** `ObjectIdentifier(entry.specType) == ObjectIdentifier(AnimalPluginSpec.self)`, or the load fails with `specTypeMismatch`. This catches a wrong-spec entry *and* a statically duplicated interface module (see [the golden rule](#the-golden-rule-one-copy-of-every-shared-module)).
5. **Interface fingerprint.** The header carries a hash of the protocol body the plugin was compiled against. It must equal `AnimalPluginSpec.interfaceFingerprint` in the loaded interface module, or the load fails with `interfaceMismatch` before any plugin instance is created.
6. **Cast.** The factory's value must cast to `any Animal`.

**Updating Dynasty means rebuilding everything that links it:** the host, every interface module, and every plugin, together. Only plugins are checked at load time. Nothing compares the Dynasty a host or interface module was built against with the `libDynasty` it runs with, and Dynasty is not built for library evolution, so swapping in a newer `libDynasty` under an older host can crash the host outright instead of failing a check.

Steps 3 and 5 compare values that are fixed in the plugin when it is compiled. `@DyLibExport` writes the ABI as a literal, and the fingerprint is `@_alwaysEmitIntoClient`, so each plugin holds its own copy. Neither is looked up in the runtime or the interface module at load time: host and plugin share one copy of those, so a looked-up value would always agree with the host.

**Evolving an interface.** A plugin built against an *older* body of the same, correctly shared interface module keeps the same metadata identity, so step 4 cannot see it, and calling it would go through a witness table laid out for the old protocol. Step 5 catches it with no bookkeeping. Change a requirement, forget to rebuild one plugin, and that plugin's load throws:

```text
Plugin at .../Frameworks/Dog.framework/Dog was compiled against a different definition of Animal
(fingerprint 0xfd48accb48eda2b9; the loaded interface has 0x2be930b1a1aebf80).
Rebuild the plugin against the current interface.
```

What the fingerprint covers, and what it cannot:

- **Covered:** the protocol's name, declaration modifiers such as `nonisolated`, its attributes (`@MainActor`, `@objc`, `@available`; not `@DyLibInterface` itself), its primary associated types (`protocol Store<Element>`), its inheritance clause, its `where` clause, and every member in declaration order with the member's own attributes. Comments and whitespace do not count. An edit to the covered source changes the fingerprint, including ones that happen to be ABI-compatible, such as renaming a parameter's internal name.
- **Not covered:** anything outside the protocol's own source. A macro cannot see the layout of a type that a requirement mentions or the requirements of an inherited protocol, so changing those still needs a rebuild that nothing enforces. Members inside an `#if` in the protocol body hash the same whichever branch compiles.
- **Compared:** the plugin against the interface module that is loaded. A host executable is not checked against the interface module it ships with; build those together.
- **Handwritten specs** that conform to `DyLibPluginSpec` directly report `0` on both sides unless they implement `interfaceFingerprint`.

`version:` is still there for a deliberate break: `@DyLibInterface(version: 2)` and `@DyLibExport(Animal.self, version: 2)` change the symbol to `__dylib_entry_Animal_v2`, so an older plugin fails at step 1 with `symbolNotFound`. Swift library evolution does not relax step 5: the fingerprint is compared whether or not the interface module is resilient, so an edit that library evolution would make ABI-compatible (a new requirement with a default implementation, say) still refuses plugins built before it, and a generated spec has no switch to turn the comparison off. To keep independently built plugins loading across such an edit, use a handwritten spec in place of `@DyLibInterface`; it reports `0` on both sides, so nothing is compared.

## What happens on the first call

![Sequence of the first DogPlugin.instance.speak() call](docs/diagrams/load-sequence.svg)

- `DogPlugin.instance` is a cheap, stateless `AnimalLazyProxy`. Creating it loads nothing.
- The first requirement call goes through `DyLibLazyPlugin.loadIfNeeded()`. Concurrent first calls collapse into one load, and later calls hit the cached instance.
- `DyLibLoader` computes a topological plan over `dependencies`, opens each image once in a process-wide, reference-counted registry keyed by canonical path, and never calls `dlopen` while holding its lock (image initializers may take locks of their own).
- **Failures are not cached.** If the framework is missing, the next call retries.
- **The first call pays for the load on its own thread.** To pay earlier and off the main thread, [preload](#preloading) the connection.
- **A load that depends on itself fails instead of hanging.** The first load runs the plugin's `init()`. If that `init()` uses its own connection, or two plugins' initializers use each other (on one thread or across two), the load throws `DyLibError.reentrantLoad` with the chain of interfaces, for example `Animal -> Trick -> Animal`. A plugin may freely use a *different* connection from its `init()`.
- **A plugin's `init()` must not block on another thread.** If it calls `DispatchQueue.main.sync` while the main thread is waiting for that same plugin, the two deadlock. The loader cannot see a wait inside GCD, so it cannot detect this one; a [load logger](#logging-lazy-loads) is told when the main thread has been waiting for several seconds.
- How a failure surfaces depends on the requirement. `throws` and `async throws` requirements rethrow the `DyLibError`. A non-throwing requirement has no way to report one, so the proxy traps with the interface name and the error text. So do `rethrows` and typed-throws (`throws(MyError)`) requirements, whose signatures cannot carry a `DyLibError`. When you need to handle a missing plugin gracefully, call `try DogPlugin.loadIfNeeded()` first.

## The golden rule: one copy of every shared module

Every interface module and `Dynasty` itself **must be a `.dynamic` library product, embedded once and shared by the host and every plugin. Never link them statically.**

![One shared interface copy passes the identity check; a statically duplicated copy produces specTypeMismatch](docs/diagrams/golden-rule.svg)

Swift type identity is *metadata* identity, not the spelling `AnimalInterface.Animal`. Two static copies of the same source produce two distinct protocol and spec metadata records, so a value crossing the boundary is not the type the host thinks it is. The spec identity check turns that silent corruption into an immediate `specTypeMismatch`. In `Package.swift`:

```swift
.library(name: "AnimalInterface", type: .dynamic, targets: ["AnimalInterface"])
```

## A modern take on Meta's FBiOS dylibs and plugins

Meta's [The evolution of Facebook's iOS app architecture](https://engineering.fb.com/2023/02/06/ios/facebook-ios-app-architecture/) describes the path this library follows:

- **2016.** Pre-main time had grown with every product, so FBiOS moved product code into lazily loaded dylibs. That caused new problems. `NSClassFromString` failed for classes in unloaded dylibs. Call sites had to wrap calls in a helper that took a hand-maintained dylib enum, and choosing the wrong one only failed at runtime.
- **2017–2018.** Using Buck's dependency graph, they generated a function-and-class-to-dylib map at build time, and on top of it a **plugin** system validated by the build, which hid dylibs from most engineers.
- **Costs they report.** Plugin errors that are hard to search for, a departure from idiomatic iOS development, and an extra layer of indirection in a generated registry that is hard to find.

Dynasty keeps the idea and replaces the infrastructure with language features every Swift developer already has:

![Mapping Meta's FBiOS approach to Dynasty](docs/diagrams/meta-comparison.svg)

| FBiOS | Dynasty |
| --- | --- |
| Product code in lazily loaded dylibs, off the pre-main path | Plugins are embedded, unlinked frameworks, opened with `dlopen` on first use |
| String lookups (`NSClassFromString`) fail across unloaded dylibs | No string lookup: macro-derived C entry symbols and typed `PluginSpec`s |
| Helper call with a hand-written dylib enum, wrong value fails at runtime | `@DyLibConnect` plus a generated lazy proxy: `DogPlugin.instance.speak()`, loading is invisible |
| Custom build system (Buck) plus codegen for the dylib map and plugin registry | Swift macros generate the glue inside stock SwiftPM and Xcode |
| Build-time plugin validation | Compiler-checked conformance, derived symbols, and typed dependencies, plus runtime magic, ABI, spec identity, and interface fingerprint checks |
| Non-idiomatic, generated registry hard to find | Plain Swift protocols, and generated code is one **Expand Macro** away |

Steve Dao's DyLibRuntimeLoader, which Dynasty is based on, mimicked the 2016 stage: handwritten `@_cdecl` strings and untyped casts. Dynasty is the 2018 stage, without the custom build system.

## Usage patterns

**Plugins for a global-actor interface.** The factory that `@DyLibExport` generates calls `init()` on whichever thread loads the plugin, outside any actor, so that initializer must be nonisolated. A type that conforms to a `@MainActor` interface in its declaration infers `@MainActor` for its members, `init()` included, and a plain `public init() {}` then fails to compile with "call to main actor-isolated initializer 'init()' in a synchronous nonisolated context", reported inside the expansion. The macro cannot see the interface's isolation, so it does not diagnose this itself; the two lines of the expansion that the compiler prints above that error say why and what to write. Declare the initializer `nonisolated public init()`. Actor-isolated requirements still run on the interface's actor.

```swift
@DyLibInterface
@MainActor
public protocol Screen { func title() -> String }

@DyLibExport(Screen.self)
public struct Home: Screen {
    nonisolated public init() {}
    public func title() -> String { "Home" }
}
```

**Plugins that load plugins.** A connection works anywhere, including inside a plugin. The demo's `Cat` and `Dog` each lazily load a `Trick` plugin only when they speak (`Mouse` uses none):

```swift
@DyLibConnect(Trick.self, framework: "TrickImplementation")
enum TrickPlugin {}

@DyLibExport(Animal.self)
public struct Dog: Animal {
    public init() {}
    public func speak() -> String { "Woof! (and does a \(TrickPlugin.instance.perform()))" }
}
```

**Declared dependencies.** When an image needs another image opened first, list its connections. They become `DyLibLibrary` dependencies and open in topological order. A cycle throws `dependencyCycle` with its path.

```swift
@DyLibConnect(Animal.self, framework: "AnimalImplementation", dependencies: [TrickPlugin.self])
enum DogPlugin {}
```

**Explicit paths, without a connection.** Load any image directly, for example in a macOS host or a test:

```swift
let cat = try AnimalPluginSpec.load(from: catPath)

let dog = try AnimalPluginSpec.load(from: DyLibLibrary(
    path: dogPath,
    dependencies: [DyLibLibrary(path: trickPath)]
))
```

**Graceful failure.** `try DogPlugin.loadIfNeeded()` returns the instance or throws, and `DogPlugin.isLoaded` reports whether it is cached. From async code, [`try await DogPlugin.preload()`](#preloading) does the same load without blocking the caller. To keep `instance` working when the plugin cannot be loaded, give the connection a [fallback](#fallbacks-and-overrides).

**What a proxy carries over.** Attributes on a requirement (`@MainActor`, `@available`, `@discardableResult`) are copied to the forwarding member, and `@available` on the protocol is copied to the generated spec and proxy. A `Sendable` interface gets a `Sendable` proxy, and a global-actor interface (`@MainActor public protocol`) gets a proxy that a connection can still create from any context. A `nonisolated` requirement of such an interface stays `nonisolated` on the proxy.

**What a proxy can forward.** Methods, get-only properties and get-only subscripts, with any mix of `async`, `throws`, typed throws and `rethrows`, and generics. Methods can also take parameter packs (`func count<each Item>(_ items: repeat each Item)`). Parameter packs in subscript indices require `proxy: false` because the Swift 6.4 beta compiler crashes when compiling a forwarding subscript expression. Subscript indices keep their labels. Parameters that cannot be passed on by name are handled too: `inout`, `@autoclosure` (still evaluated lazily, by the plugin), a parameter with no name (`_: Int`), and one whose only name is a reserved word (`for: Int`, `await: Int`).

**Proxy-less interfaces.** A lazy proxy cannot be generated for an interface that has any of these, and the macro names the one it found:

| Not forwarded | Why |
| --- | --- |
| Settable properties and subscripts, `mutating` methods and getters | The proxy forwards to a copy of a value-type plugin, so the write would be lost. |
| Class-constrained interfaces (`AnyObject`, `@objc`) and actor-constrained ones | A proxy would be a second object. `===`, `weak` references and `ObjectIdentifier` would see the proxy, not the plugin, and every `instance` would be a different one. Setters alone would work for a class; identity is what rules it out. |
| `Self` in a requirement's signature | It means the plugin's own type, which the proxy is not. |
| Initializer, static and associated-type requirements, variadic parameters | The proxy has no plugin type to forward them to, and a variadic argument list cannot be passed on. |
| Parameter packs in subscript indices | The Swift compiler cannot compile the forwarding expression. |
| An inherited protocol other than `Sendable`, in the inheritance clause or as `where Self:` | A macro cannot see the inherited requirements. |
| Requirements inside `#if`, or declared by another macro | A macro cannot see which requirements those produce. |

Mark such an interface `@DyLibInterface(proxy: false)` to silence the diagnostic. It keeps its spec, so load it with `PPluginSpec.load(from:)`, or keep a `DyLibLazyPlugin<PPluginSpec>` and call `loadIfNeeded()`, which gives you the plugin itself with its identity and setters intact. `@DyLibConnect` needs the proxy for `instance`, so connecting to a proxy-less interface is a compile error that says why the proxy is missing and names these two calls. The name `PLazyProxy` stays reserved for that message, so do not declare a type with that name yourself.

**Open flags.** `DyLibLibrary` defaults to `[.now, .local, .first]`. `RTLD_FIRST` confines symbol lookup to the requested image rather than its dependencies. The registry is keyed by canonical path, so the first open's flags win while the image stays resident.

### Logging lazy loads

To see when a plugin actually loads and how long the first call waited, give the connection a `DyLibLoadLogger` type. It is a type, not an instance, so it is a plain compile-time argument like the interface:

```swift
enum PluginLog: DyLibLoadLogger {
    static let log = Logger(subsystem: "com.example.app", category: "plugins")

    static func didLoad(_ event: DyLibLoadResult) {
        let outcome = event.error.map { "failed: \($0)" } ?? "ok"
        log.info("Loaded \(event.interface) from \(event.path) in \(event.duration)s: \(outcome)")
    }
}

@DyLibConnect(Animal.self, framework: "AnimalImplementation", logger: PluginLog.self)
enum DogPlugin {}
```

- One event per **real load**. Cache hits are silent, and because failures are not cached, each retry produces its own event.
- `didLoad` fires on success and on failure, so a load that is about to trap a non-throwing proxy requirement, or to be answered by the connection's fallback, is logged first. A thread that was waiting for the failed load gets the fallback once `didLoad` has returned, so `didLoad` must not wait for such a thread; one that does delays it for a few seconds. `willLoad` is optional and defaults to a no-op.
- `duration` is in seconds on the monotonic uptime clock, from the first call to a usable instance, covering `dlopen` of the image and its dependencies, the symbol lookup, header validation, and the factory call.
- Leave `logger:` out and nothing is logged; the connection expands exactly as before and reads no clock. There is no global logger, so two connections can log differently.
- No lock is held during a callback. In `willLoad` the connection is still loading, so using it throws `reentrantLoad`. In `didLoad` the outcome is already published: after a success, using the connection returns the loaded instance; after a failure, it throws that same failure rather than starting another load, and `instance` on a connection with a fallback gets the fallback (the next call made outside the logger retries).
- `didStall` is optional. It is called on the main thread, at most once per call to the connection, when that call has waited more than three seconds for a load another thread started, however many retries it waits through. That usually means the plugin's `init()` is blocked on the main thread, which is a deadlock. The wait continues after `didStall` returns, and a `didStall` that itself uses other connections is fine:

  ```swift
  static func didStall(_ event: DyLibLoadStall) {
      log.fault("Main thread stuck \(event.waited)s waiting for \(event.interface) at \(event.path)")
  }
  ```

### Preloading

A first call made on the main thread opens the image and runs the plugin's `init()` there. To have that done before the user gets to the feature, preload the connection:

```swift
// For example when the screen that leads to the feature appears.
Task { try? await DogPlugin.preload() }
```

- `preload()` is `async throws`. The load runs on a background queue while the caller is suspended, so awaiting it on the main actor does not block the main thread, and it does not occupy one of the concurrency pool's threads either. The queue has the priority of the calling task, and a first call that has to wait for the load lends it its own, so a preload started at a low priority does not hold back the main thread.
- It is the same load a first call performs. A call that arrives while it runs waits for it and shares the result, the plugin's `init()` runs once, and a [logger](#logging-lazy-loads) hears of it once. Preloading a plugin that is already loaded does nothing.
- It throws the `DyLibError` when the load fails, with or without a fallback, and tries again when called again. Preloads that are waiting for the same load when it fails all throw its error, and the plugin is not tried once for each of them. After a failed preload, the `instance` of a connection with a [fallback](#fallbacks-and-overrides) uses the fallback as it would after any failed load.
- Under an [override](#fallbacks-and-overrides) it loads nothing and returns at once, so code that preloads can run in a test or a preview that has no dylib. The overrides of other connections that are in effect for the caller are in effect for the load too: a plugin whose `init()` uses an overridden connection gets the override, as it would on a first call.
- A load cannot be abandoned halfway. Cancelling the task that awaits `preload()` does not stop it, and `preload()` returns when the load is over.
- The plugin's `init()` runs on a background thread. A plugin that must be created on the main thread should not be preloaded.

**Several at once.** `DyLibConnections.preload` loads the listed connections at the same time and returns when all of them are done:

```swift
try await DyLibConnections.preload(DogPlugin.self, TrickPlugin.self)
```

- One failure does not stop the others. Every connection is attempted, and then the error of the first one in the list that failed is thrown; `isLoaded` and the logger tell them apart.
- A connection with an active override is skipped, the others load.
- There is a form that takes an array, `preload([any DyLibPluginConnection.Type])`, for a list built at run time. The list is read on the caller's actor, so it can be one that an actor or a `@MainActor` type keeps.
- A connection's `dependencies` are opened by its own load, so they do not need to be listed.

**Without a connection.** `DyLibLazyPlugin` has `preload()` as a method. A type that conforms to `DyLibPluginConnection` by hand, without `@DyLibConnect`, gets a `preload()` that runs its `loadIfNeeded()` on a background queue, and can provide its own.

### Fallbacks and overrides

Two things can answer in a plugin's place: a fallback when the plugin cannot be loaded, and an override when a test or a preview should not load it at all. A connection that uses neither behaves as it always has.

**A fallback for a plugin that fails to load.** Without one, a non-throwing requirement has no way to report a failed load, so it traps. Name a type that implements the interface and has an `init()`, and `instance` uses it instead:

```swift
struct NoAnimal: Animal {
    func speak() -> String { "" }
}

@DyLibConnect(Animal.self, framework: "AnimalImplementation", logger: PluginLog.self, fallback: NoAnimal.self)
enum DogPlugin {}

DogPlugin.instance.speak()      // "" if the plugin is missing, no trap
try DogPlugin.loadIfNeeded()    // still throws the DyLibError
```

- The fallback replaces the plugin for everything `instance` forwards, throwing requirements included. To see the error, call `loadIfNeeded()` or give the connection a logger: the failed load reaches `didLoad` exactly as it does without a fallback.
- After a failed load, `instance` stays on the fallback and does not open the image again on every call. `loadIfNeeded()` always retries, and once it succeeds `instance` uses the plugin.
- The fallback is created the first time it is needed, never if the plugin loads, and the same value is used from then on. Its `init()` must be callable from any context (`nonisolated` on a global-actor type) and must not use its own connection.
- `isLoaded` is about the plugin, so it stays `false` while the fallback answers.
- A plugin `init()` that uses its own connection through `instance` gets the fallback rather than a trap. Through `loadIfNeeded()` it still throws `reentrantLoad`.

**An override for a test.** `withOverride` substitutes an implementation for the length of a closure. Nothing is loaded, so the test needs no dylib:

```swift
struct LoudDog: Animal {
    func speak() -> String { "WOOF" }
}

@Test func theKennelRepeatsWhatTheDogSays() {
    DogPlugin.withOverride(LoudDog()) {
        #expect(Kennel().announcement == "The dog says WOOF")
    }
}
```

- Inside the closure, `instance` and `loadIfNeeded()` both give the override, whether or not the plugin is loaded, loadable or has a fallback, and `preload()` loads nothing. `isLoaded` still reports the plugin.
- The override belongs to the current task. Tests that run concurrently and override the same connection each see their own, and a test without an override is not affected by one running beside it. Overrides nest, and the outer one is back when the inner closure returns.
- There is an `async` form, which runs its closure on the caller's actor: `await DogPlugin.withOverride(LoudDog()) { await model.refresh() }`.
- The override is a task-local value, and reaches what task-local values reach. A `Task` created inside the closure sees it, and keeps seeing it after the closure returns if it is still running then. A `Thread` or a block passed to `DispatchQueue.async` does not. A block passed to `DispatchQueue.sync` sees it when the block runs on the calling thread, which is usual but not guaranteed.
- If a connection first loads inside the closure and uses the override to choose its library or initialize its plugin, the outcome stays in that scope. This also covers a read from a `Task` created during the load, a failed load, and a fallback that uses the override. A `Task` that inherits the scope can keep using its outcomes after the closure returns. Callers outside that scope load independently.
- A plugin that did not use the override while it was created stays loaded as usual. Work its `init()` started in a `Task` gets the real connection from then on, not the override, so the plugin that everyone shares cannot keep using it.
- Only a first load is affected. A connection that is already loaded keeps its plugin inside the closure, and so does one that a caller outside the closure is loading when the closure asks for it: the closure waits for that load and gets the real plugin. Tests that rely on a dependent plugin being built from an override should not share that connection with tests that load it for real.

**An override for a SwiftUI preview.** A preview's views are evaluated after the `#Preview` closure has returned, where a scoped override no longer applies. `overrideForPreviews` lasts for the rest of the process instead, and only does anything in a process Xcode runs for previews (one with `XCODE_RUNNING_FOR_PREVIEWS=1`). In a test run or a shipped app it has no effect, so it cannot leak between tests.

```swift
#Preview {
    let _ = DogPlugin.overrideForPreviews(LoudDog())
    KennelView()
}
```

Pass `nil` to remove it. Inside a `withOverride` closure the scoped override wins. A preview override is not scoped: a plugin built from it stays loaded after it is removed.

**Without a connection.** `DyLibLazyPlugin` has the same three pieces: `init(logger:library:fallback:)` takes a closure that creates the fallback, `resolve()` is what `instance` calls, and `withOverride` and `overrideForPreviews` are methods on it.

## Setting up an iOS app

### How the app packages interfaces vs. implementations

Every framework ends up in the same place, `YourApp.app/Frameworks/`, signed with the app. What differs is whether the app binary *references* it. Embedding copies a framework into the bundle; linking adds an `LC_LOAD_DYLIB` load command that makes dyld open it before `main()`. The app links only what its own code uses. Everything else is embedded only, and loads when a plugin that needs it is opened.

| | Linked by the app | Plugin-only interfaces | Implementations (plugins) |
| --- | --- | --- | --- |
| Examples in the demo | `Dynasty`, `AnimalInterface`, `DemoLogging` | `TrickInterface` | `CatImplementation`, `MouseImplementation`, `DogImplementation`, `TrickImplementation` |
| How it enters the project | Swift package with a `.dynamic` library product, or a framework target in the app project (`DemoLogging`) | Swift package with a `.dynamic` library product | Framework target in the app project (or a prebuilt `.xcframework`) |
| Linked by the app | **Yes** | **No** (stripped with `-dead_strip_dylibs`, see below) | **No** |
| Linked by plugins | By the plugins that use it | By the plugins that use it (Cat, Dog, Trick) | Never; plugins reach each other only through connections |
| Embedded by the app (Code Sign On Copy) | Yes | Yes | Yes |
| `import`ed by app code | Yes, the app calls these types | No | **Never**, the app names it only as a string in `@DyLibConnect(framework:)` |
| Load command in the app binary | Yes | None | None (`otool -L` won't list it) |
| When it is mapped | By dyld at launch, before `main()` | By dyld, as a dependency of the first plugin that links it (Run Cat or Run Dog) | By `dlopen` on the first call through its connection |
| If it is missing from the bundle | The app cannot launch | The app launches; loading a plugin that needs it fails with `failedToOpen` | The app launches; that connection throws `failedToOpen` when used |
| Copies per process | Exactly one, shared by the app and every plugin | Exactly one, shared by every plugin that links it | One, opened once and reference-counted by `DyLibLoader` |

The middle column is any interface the app's own code never touches. Linking it from the app would only move its cost to launch. Leaving it embedded-only means a session that only taps **Run Mouse** never maps `TrickInterface` at all.

A few details make this work:

- **Embedding a package product without linking it.** Xcode passes every package product in a target's package dependencies to the linker, even if it isn't in *Link Binary With Libraries*, and the app has to keep the dependency so Embed Frameworks can copy it. So the app target sets `OTHER_LDFLAGS = -Wl,-dead_strip_dylibs`, which tells the linker to drop the load command of any dylib the binary uses no symbols from. Frameworks the app actually calls keep their load commands. `TrickInterface` loses its load command.
- **Build order without linking.** The app target lists each implementation as a *target dependency* so Xcode builds it before the Embed Frameworks phase copies it, but the link phase never mentions it.
- **Plugins link interfaces, never each other.** Each implementation links the interfaces it uses and the runtime, which is how it resolves `Animal`, `Trick`, and `DebugLogger` to the app's single copies through `@rpath` (`@executable_path/Frameworks`). Linking against a `.dynamic` product or a framework target records a load command but copies nothing, so the plugin doesn't carry its own interface copy. A plugin reaches another plugin only through a connection (`Dog` → `TrickImplementation`), never by linking it.
- **Only the app embeds.** Plugins don't embed their dependencies. The app embeds every framework exactly once, which is [the golden rule](#the-golden-rule-one-copy-of-every-shared-module) applied to packaging.

### Steps

The [demo](Demo/DynamicLoadingDemo) shows the full setup:

1. Add the runtime and each interface module as Swift packages (`AnimalInterface`, `TrickInterface`). They are `.dynamic` products. `Dynasty` and `AnimalInterface` are **linked and embedded** because the app uses them. `TrickInterface` is **embedded only**: the app's code never uses it, and `-dead_strip_dylibs` keeps it out of the app's load commands. The shared `DebugLogger` lives in `DemoLogging`, a **framework target** in the app project that is also **linked and embedded** by the app.
2. Add each implementation as a **framework target** (`CatImplementation`, `MouseImplementation`, `DogImplementation`, `TrickImplementation`) that depends on its interface. `Cat` and `Dog` also depend on `TrickInterface` and link `DemoLogging.framework` (without embedding it) because they declare their own `Trick` connection.
3. In the app target's **Embed Frameworks** build phase, add the implementation frameworks, but do **not** add them to *Link Binary With Libraries* and do not `import` them. This puts them in `YourApp.app/Frameworks/` with no load command in the app binary.
4. Declare `@DyLibConnect(Animal.self, framework: "CatImplementation", logger: DebugLogger.self)` (and likewise for `Mouse` and `Dog`) and call through `instance`. `DyLibLibrary.framework(_:)` resolves `Frameworks/<Name>.framework/<Name>`, including the macOS `Contents/Frameworks` layout.

The app's `Frameworks/` folder then contains `Dynasty`, `AnimalInterface`, and `DemoLogging` (linked by the app), `TrickInterface` (embedded, linked only by plugins), plus `CatImplementation`, `MouseImplementation`, `DogImplementation`, and `TrickImplementation` (not linked; `otool -L` on the app binary never lists them). At launch only the three linked frameworks are mapped. Tapping **Run Cat**, **Run Mouse**, or **Run Dog** performs that animal's first `dlopen`, and in Debug builds `DebugLogger` prints a line such as `[DyLib] Animal from CatImplementation in 12.06 ms (ok)`, followed by one for `Trick` when `Cat` or `Dog` speaks. `TrickInterface` is mapped then, as a dependency of the Cat or Dog image. A second tap is a cache hit and prints nothing.

To see the difference, delete `CatImplementation.framework` from a simulator build's `Frameworks/` folder and relaunch. The app starts normally and fails only when **Run Cat** is tapped. Delete `AnimalInterface.framework` and the app cannot launch at all.

## App Store review

Dynamic loading as this library does it uses only public, documented APIs (`dlopen`, `dlsym`, `dlclose` from `<dlfcn.h>`) on frameworks that are **built, signed, and embedded in the app you submit**. That is the same set of code App Review sees. The relevant rule is [App Store Review Guideline 2.5.2](https://developer.apple.com/app-store/review/guidelines/#software-requirements): apps must be self-contained in their bundles and may not download, install, or execute code that introduces or changes features or functionality.

So the line is clear:

| ✅ Compatible | ❌ Not allowed |
| --- | --- |
| Loading frameworks that ship inside the submitted `.app` bundle | Downloading a `.framework` or `.dylib` after install and loading it |
| Choosing *when* to load (lazily, on first use) | Replacing or patching shipped binaries to change behavior after review |
| Choosing *which* bundled plugin to load (feature flags, A/B tests among reviewed code) | Using plugins to hide functionality from review |

Notes for shipping:

- **Code signing is enforced on device.** Every embedded framework is signed with the app and checked by the kernel when mapped. On a device, a modified or swapped framework will not load. That differs from the simulator, which does not enforce signatures in the same way, so do not mistake simulator tampering for a deployment strategy.
- **Embed with "Code Sign On Copy"** (Xcode's default for Embed Frameworks), and include every plugin in the archive you submit.
- **`DyLibLibrary(path:)` is for development and tests** on macOS or the simulator. In a shipping iOS app, resolve plugins inside the bundle with `@DyLibConnect` or `DyLibLibrary.framework(_:)`.
- **Mind the launch-time trade-off.** Apple recommends keeping the number of embedded dynamic frameworks small, because each linked one costs launch time. Unlinked plugins don't add to launch, but each still adds bundle size and a `dlopen` on first use, so group related features into one plugin rather than shipping many tiny ones.

## Reference

### Errors

All loader failures are `DyLibError`:

| Case | When it fires |
| --- | --- |
| `failedToOpen(path:reason:)` | `dlopen` cannot open an image, for example because the path is missing or the binary is incompatible. |
| `symbolNotFound(symbol:path:)` | The image opened, but the derived entry symbol is absent (wrong interface, or a version mismatch). |
| `invalidEntry(symbol:path:)` | The entry returned a header with the wrong magic value. |
| `abiMismatch(expected:found:)` | The plugin was compiled for a different entry ABI than the host's runtime reads, usually because it was built with another Dynasty version. |
| `interfaceMismatch(interface:path:expected:found:)` | The plugin was compiled against a different body of the interface protocol than the loaded interface module declares. Rebuild the plugin. |
| `specTypeMismatch(expected:found:)` | The spec metadata is not identical to the host's, or the factory value cannot be cast to the interface. This catches wrong-spec entries and duplicated interface modules. |
| `dependencyCycle(path:)` | A `DyLibLibrary` dependency graph contains a cycle. |
| `notLoaded(path:)` | An operation received a closed, stale, or otherwise unregistered handle. |
| `reentrantLoad(chain:)` | A first load would have had to wait for itself: a plugin's `init()` or a `willLoad` logger used a connection that was still loading. `chain` names the interfaces involved. |

### Unloading

`load(from:)` follows a load-and-keep policy and discards its handle. When explicit release is required, use `loadWithHandle(from:)` and pass the handle to `DyLibLoader.shared.close(_:)` only after the instance and every other value, closure, and metadata reference from that image is gone. Unloading Swift code that is still referenced is undefined behavior.

### Repository layout

```text
.
├── Sources/
│   ├── Dynasty/                    Runtime, public macros, loader, deprecated DyLibRuntimeLoader adapters
│   └── DynastyMacros/              SwiftSyntax implementations of the three macros
├── Tests/                          Runtime and macro tests (enabled with DYLIB_DEV=1)
├── Examples/                       SwiftPM end-to-end example: two interfaces, three plugins, one host
│   └── run.sh                      Builds, assembles, runs, and verifies the output
├── Demo/                           iOS app: three animal plugins, a trick plugin, and a shared DebugLogger, loaded on tap
└── docs/diagrams/                  Diagrams used in this README
```

### Run the example

```sh
git clone https://github.com/winstondu/Dynasty.git
cd Dynasty
Examples/run.sh
```

```text
Cat: Meow
Dog: Woof! (and does a backflip)
Expected output verified.
```

The script builds each package independently, then places the host next to exactly one copy of every shared dynamic library in `Examples/.dist`. That is the golden rule, made concrete.

### Developing and testing

```sh
swift build
DYLIB_DEV=1 swift test
```

`DYLIB_DEV=1` adds test targets, test-only dependencies, and unsafe linker flags only for maintainers, keeping them out of consumers' dependency resolution.

Four harnesses check what `swift test` cannot hold. The boundary and logger harnesses build separate packages into real dylibs and run a host against them; the proxy and export harnesses build code that must not compile and check the compiler's errors:

```sh
Tests/BoundaryHarness/run.sh   # stale plugins (older members, older where clause) and a pre-ABI-2 plugin are refused, not called
                               # (pass `release` to build everything with -c release; the default is debug)
Tests/LoggerHarness/run.sh     # load logging across a host and its plugins
Tests/ProxyHarness/run.sh      # connecting to an interface without a proxy fails with an error that says why
Tests/ExportHarness/run.sh     # a plugin for a @MainActor interface with a plain init() fails, and the output names the fix
```

The example and harness scripts share one SwiftPM scratch directory, `.build/packages`, so each checkout compiles swift-syntax once for all of them. Scripts run at the same time wait for each other. Delete `.build` to reclaim all of a checkout's build output.

### Differences from DyLibRuntimeLoader

Steve Dao's [DyLibRuntimeLoader](https://github.com/duyquang91/DyLibRuntimeLoader) proved the core idea: put an implementation in a framework, open it with `dlopen`, and get an instance back through a C entry point. Dynasty keeps that idea and changes how each side of the boundary is written and checked:

| | DyLibRuntimeLoader | Dynasty |
| --- | --- | --- |
| Exporting an implementation | A handwritten `@_cdecl("symbol")` function that returns `dyLibCreator(factory:forType:)` | `@DyLibExport(Interface.self)` generates the entry point |
| Entry symbol | A string typed separately on each side, so a typo fails only at runtime | Derived from the protocol name and version on both sides |
| Loading | An explicit `dyLibLoad(withSymbol:fromFramework:forType:)` call before first use | `@DyLibConnect` gives a lazy `instance` that loads on its first call |
| Crossing the boundary | The host casts the raw pointer to the type it asked for, unchecked | A C-layout header checked for magic, ABI version, spec identity, and interface fingerprint before any cast |
| Wrong type or duplicated interface module | Undefined behavior | `specTypeMismatch` |
| Interface changes | No versioning | A fingerprint of the protocol body is compiled into each plugin, so a stale plugin fails with `interfaceMismatch`; `version:` marks deliberate breaks |
| Dependencies between images | Opened by hand, in the right order | Typed `dependencies:`, opened in topological order with cycle detection |
| Open flags | `RTLD_LAZY` | `RTLD_NOW \| RTLD_LOCAL \| RTLD_FIRST` by default |
| Image lifetime | `dlclose` right after creating the instance, even though its code still lives in the image | Kept loaded in one process-wide registry, keyed by canonical path and reference-counted; closed only through an explicit `close` |
| Errors | `DynamicFrameworkLoaderError`: `symbolNotFound`, `failedToOpenFile`, `unknown` | `DyLibError`, with a case for each failure (see [Errors](#errors)) |
| Observability | None | Optional per-connection `DyLibLoadLogger` |

The DyLibRuntimeLoader API still compiles as deprecated adapters routed through the Dynasty loader, so you can migrate one call site at a time:

| Deprecated DyLibRuntimeLoader API | Dynasty replacement |
| --- | --- |
| Handwritten `@_cdecl("symbol")` plus `dyLibCreator(factory:forType:)` | `@DyLibExport(Interface.self)` on the implementation |
| `dyLibLoad(withSymbol:fromPath:forType:)` | `InterfacePluginSpec.load(from: path)` |
| `dyLibLoad(withSymbol:fromFramework:forType:)` | `@DyLibConnect(Interface.self, framework:)`, or `InterfacePluginSpec.load(from: .framework(name))` |
| `dyLibLoad(fromPath:)` | `DyLibLoader.shared.open(DyLibLibrary(path: path))` |
| `dyLibLoad(fromFramework:)` | `DyLibLoader.shared.open(.framework(name))` |
| `FrameworkName` and `Directory` | `DyLibLibrary.framework(_:)` or `DyLibLibrary(path:dependencies:)` |
| `DynamicFrameworkLoaderError` | `DyLibError` |

## Credits

Dynasty is based on [DyLibRuntimeLoader](https://github.com/duyquang91/DyLibRuntimeLoader), created by Steve Dao ([@duyquang91](https://github.com/duyquang91)). DyLibRuntimeLoader established the approach this library builds on: shipping implementations as embedded frameworks, opening them with `dlopen`, and resolving a `@_cdecl` factory with `dlsym`. Its API is still available as deprecated adapters (see [Differences from DyLibRuntimeLoader](#differences-from-dylibruntimeloader)).

## License

Dynasty is available under the MIT License. See [LICENSE](LICENSE).
