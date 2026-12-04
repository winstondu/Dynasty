// Regression tests for the fallback, the overrides and the preloading of real
// `@DyLibConnect` connections.
//
// Every connection here names a framework that does not exist, so each load
// fails the way a missing plugin does and no dylib is ever opened. The target
// is compiled in Swift 6 mode, so the generated members must also be callable
// from tests that are isolated, nonisolated, sync and async.

import Dynasty
import Testing

@DyLibInterface
public protocol Translator {
    func translate(_ word: String) -> String
    func translateOrThrow(_ word: String) throws -> String
}

@DyLibConnect(Translator.self, framework: "NoSuchTranslatorPlugin", fallback: Untranslated.self)
enum TranslatorWithFallback {}

@DyLibConnect(Translator.self, framework: "NoSuchTranslatorPlugin")
enum TranslatorWithoutFallback {}

@DyLibConnect(IsolatedService.self, framework: "NoSuchIsolatedPlugin", fallback: SilentIsolated.self)
enum IsolatedWithFallback {}

@Suite struct ConnectionFallbackTests {
    @Test func aNonThrowingRequirementIsAnsweredByTheFallbackWhenThePluginIsMissing() {
        #expect(TranslatorWithFallback.instance.translate("hello") == "hello")
    }

    @Test func aThrowingRequirementIsAnsweredByTheFallbackToo() throws {
        try #expect(TranslatorWithFallback.instance.translateOrThrow("hello") == "hello")
    }

    @Test func loadIfNeededOfAConnectionWithAFallbackStillThrows() {
        #expect(throws: DyLibError.self) { try TranslatorWithFallback.loadIfNeeded() }
        #expect(!TranslatorWithFallback.isLoaded)
    }

    @Test func aThrowingRequirementOfAConnectionWithoutAFallbackStillThrowsTheLoadFailure() {
        #expect(throws: DyLibError.self) {
            try TranslatorWithoutFallback.instance.translateOrThrow("hello")
        }
    }

    @Test func anIsolatedInterfaceCanHaveAFallback() async {
        #expect(await IsolatedWithFallback.instance.ping() == "silent")
    }
}

@Suite struct ConnectionOverrideTests {
    @Test func aTestSubstitutesAnImplementationForItsOwnScope() throws {
        TranslatorWithoutFallback.withOverride(Shouting()) {
            #expect(TranslatorWithoutFallback.instance.translate("hello") == "HELLO")
        }

        #expect(throws: DyLibError.self) {
            try TranslatorWithoutFallback.instance.translateOrThrow("hello")
        }
    }

    @Test func aProxyTakenBeforeTheScopeFollowsTheOverride() {
        let translator = TranslatorWithFallback.instance

        TranslatorWithFallback.withOverride(Shouting()) {
            #expect(translator.translate("hello") == "HELLO")
        }
        #expect(translator.translate("hello") == "hello")
    }

    @Test func loadIfNeededReturnsTheOverrideWithoutLoading() throws {
        let translated = try TranslatorWithoutFallback.withOverride(Shouting()) {
            try TranslatorWithoutFallback.loadIfNeeded().translate("hello")
        }

        #expect(translated == "HELLO")
        #expect(!TranslatorWithoutFallback.isLoaded)
    }

    @Test func anAsyncTestKeepsItsOverrideAcrossSuspensions() async {
        await TranslatorWithoutFallback.withOverride(Shouting()) {
            await Task.yield()
            #expect(TranslatorWithoutFallback.instance.translate("hello") == "HELLO")
        }
    }

    @Test @MainActor func aMainActorTestCanUseItsOwnStateInsideAnAsyncScope() async {
        let screen = Screen()

        await TranslatorWithoutFallback.withOverride(Shouting()) {
            await Task.yield()
            screen.title = TranslatorWithoutFallback.instance.translate("hello")
        }

        #expect(screen.title == "HELLO")
    }

    @Test func anIsolatedInterfaceCanBeOverridden() async {
        await IsolatedWithFallback.withOverride(LoudIsolated()) {
            #expect(await IsolatedWithFallback.instance.ping() == "loud")
        }
    }

    @Test func aPreviewOverrideDoesNothingInATestRun() {
        TranslatorWithFallback.overrideForPreviews(Shouting())
        defer { TranslatorWithFallback.overrideForPreviews(nil) }

        #expect(TranslatorWithFallback.instance.translate("hello") == "hello")
    }
}

@Suite struct ConnectionPreloadTests {
    @Test func preloadingAMissingPluginThrowsWithoutAFallback() async {
        await #expect(throws: DyLibError.self) { try await TranslatorWithoutFallback.preload() }
    }

    @Test func preloadingAMissingPluginThrowsWithAFallbackToo() async {
        await #expect(throws: DyLibError.self) { try await TranslatorWithFallback.preload() }

        #expect(TranslatorWithFallback.instance.translate("hello") == "hello")
    }

    @Test @MainActor func aMainActorCallerCanAwaitAPreload() async {
        let screen = Screen()

        do {
            try await TranslatorWithoutFallback.preload()
            screen.title = "ready"
        } catch {
            screen.title = "unavailable"
        }

        #expect(screen.title == "unavailable")
    }

    @Test func preloadingUnderAnOverrideLoadsNothing() async throws {
        try await TranslatorWithoutFallback.withOverride(Shouting()) {
            try await TranslatorWithoutFallback.preload()
        }

        #expect(!TranslatorWithoutFallback.isLoaded)
    }

    @Test func severalConnectionsArePreloadedTogether() async {
        await #expect(throws: DyLibError.self) {
            try await DyLibConnections.preload(TranslatorWithFallback.self, IsolatedWithFallback.self)
        }
    }

    @Test @MainActor func aListKeptOnTheMainActorCanBePreloaded() async {
        let warmer = MainActorWarmer()

        await #expect(throws: DyLibError.self) { try await warmer.warm() }
    }

    @Test func aListKeptOnAnActorCanBePreloaded() async {
        let warmer = ActorWarmer()

        await #expect(throws: DyLibError.self) { try await warmer.warm() }
    }

    @Test func aConnectionWrittenByHandNeedsNoPreloadOfItsOwn() async {
        await #expect(throws: DyLibError.self) { try await HandWrittenConnection.preload() }
    }

    @Test func overriddenConnectionsAreSkippedWhenPreloadingSeveral() async throws {
        try await TranslatorWithFallback.withOverride(Shouting()) {
            try await TranslatorWithoutFallback.withOverride(Shouting()) {
                try await DyLibConnections.preload(TranslatorWithFallback.self, TranslatorWithoutFallback.self)
            }
        }
    }
}

@Suite struct ConnectionNamingTests {
    @Test func anInterfaceWithAOneLetterNameCanBeConnectedAndOverridden() {
        let spoken = RPlugin.withOverride(Rolling()) { RPlugin.instance.speak() }

        #expect(spoken == "rrr")
    }
}

// MARK: - Fixtures

/// Named like the generic parameter a generated member might use.
@DyLibInterface
public protocol R {
    func speak() -> String
}

@DyLibConnect(R.self, framework: "NoSuchRPlugin")
enum RPlugin {}

private struct Rolling: R {
    func speak() -> String { "rrr" }
}

/// Lists of connections kept where a host keeps them.
@MainActor private final class MainActorWarmer {
    let warmAtLaunch: [any DyLibPluginConnection.Type] = [TranslatorWithoutFallback.self]

    func warm() async throws { try await DyLibConnections.preload(warmAtLaunch) }
}

private actor ActorWarmer {
    let warmAtLaunch: [any DyLibPluginConnection.Type] = [TranslatorWithoutFallback.self]

    func warm() async throws { try await DyLibConnections.preload(warmAtLaunch) }
}

/// A conformance from before `preload()` was a requirement.
private enum HandWrittenConnection: DyLibPluginConnection {
    static var library: DyLibLibrary { .framework("NoSuchTranslatorPlugin") }
    private static let lazy = DyLibLazyPlugin<TranslatorPluginSpec>(library: { library })
    static func loadIfNeeded() throws -> any Translator { try lazy.loadIfNeeded() }
    static var isLoaded: Bool { lazy.isLoaded }
}

/// The fallback: leaves every word as it is.
struct Untranslated: Translator {
    func translate(_ word: String) -> String { word }
    func translateOrThrow(_ word: String) throws -> String { word }
}

private struct Shouting: Translator {
    func translate(_ word: String) -> String { word.uppercased() }
    func translateOrThrow(_ word: String) throws -> String { word.uppercased() }
}

struct SilentIsolated: IsolatedService {
    nonisolated init() {}
    func ping() -> String { "silent" }
}

private struct LoudIsolated: IsolatedService {
    func ping() -> String { "loud" }
}

/// Not Sendable, so it can only be used from the actor that owns it.
@MainActor private final class Screen {
    var title = ""
}
