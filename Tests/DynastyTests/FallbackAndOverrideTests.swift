// Regression tests for the two things that can answer in a plugin's place.
//
// A fallback answers `resolve()`, which is what a connection's `instance`
// calls, when the plugin cannot be loaded. An override answers everything, for
// the length of a scope, without the plugin being loaded at all.
//
// Each test builds a connection with `connection(fallback:load:)`, where
// `load` stands in for opening the plugin: it returns `Plugin()` or throws.
// `Standby` is the fallback and `Fake` is what a test substitutes.

import Foundation
import Testing
@testable import Dynasty

@Suite struct FallbackTests {
    // MARK: When the plugin cannot be loaded

    @Test func resolveReturnsTheFallbackWhenTheLoadFails() throws {
        let greeter = connection(fallback: { Standby() }) { throw missing }

        try #expect(greeter.resolve().greet() == "standby")
    }

    @Test func loadIfNeededStillThrowsWhenThereIsAFallback() {
        let greeter = connection(fallback: { Standby() }) { throw missing }

        #expect(throws: missing) { try greeter.loadIfNeeded() }
        _ = try? greeter.resolve()
        #expect(throws: missing) { try greeter.loadIfNeeded() }
    }

    @Test func theFailureBehindAFallbackStillReachesTheLogger() throws {
        let greeter = DyLibLazyPlugin<GreeterSpec>(
            logger: RecordsLoads.self,
            path: "reaches-the-logger",
            fallback: { Standby() },
            loadOperation: { throw missing }
        )

        _ = try greeter.resolve()

        #expect(RecordsLoads.errors(at: "reaches-the-logger") == [missing])
    }

    @Test func aConnectionLivingOnItsFallbackDoesNotLoadAgainOnEveryUse() throws {
        let attempts = Counter()
        let greeter = DyLibLazyPlugin<GreeterSpec>(
            logger: RecordsLoads.self,
            path: "lives-on-its-fallback",
            fallback: { Standby() },
            loadOperation: {
                _ = attempts.increment()
                throw missing
            }
        )

        for _ in 1...3 {
            try #expect(greeter.resolve().greet() == "standby")
        }

        #expect(attempts.current == 1)
        #expect(RecordsLoads.errors(at: "lives-on-its-fallback") == [missing])
    }

    @Test func anExplicitLoadThatSucceedsReplacesTheFallback() throws {
        let attempts = Counter()
        let greeter = connection(fallback: { Standby() }) {
            if attempts.increment() == 1 { throw missing }
            return Plugin()
        }
        try #expect(greeter.resolve().greet() == "standby")

        try #expect(greeter.loadIfNeeded().greet() == "plugin")

        try #expect(greeter.resolve().greet() == "plugin")
        #expect(greeter.isLoaded)
    }

    @Test func aConnectionOnItsFallbackIsNotLoaded() throws {
        let greeter = connection(fallback: { Standby() }) { throw missing }

        _ = try greeter.resolve()

        #expect(!greeter.isLoaded)
    }

    // MARK: The fallback value

    @Test func theFallbackIsNotCreatedWhenThePluginLoads() throws {
        let created = Counter()
        let greeter = connection(fallback: {
            _ = created.increment()
            return Standby()
        }) { Plugin() }

        try #expect(greeter.resolve().greet() == "plugin")
        #expect(created.current == 0)
    }

    @Test func everyUseGetsTheSameFallbackValue() throws {
        let greeter = connection(fallback: { Standby() }) { throw missing }

        let first = try greeter.resolve()
        let second = try greeter.resolve()

        #expect(first === second)
    }

    @Test func threadsThatNeedTheFallbackAtOnceShareOneValue() throws {
        let greeter = connection(fallback: { Standby() }) { throw missing }
        _ = try? greeter.loadIfNeeded()
        let together = Barrier(parties: 4)

        let seen = Collected<any Greeter>()
        let finished = finishes(within: 10, threads: Array(repeating: {
            together.arrive()
            seen.append(try! greeter.resolve())
        }, count: 4))

        #expect(finished)
        #expect(seen.all.count == 4 && seen.all.allSatisfy { $0 === seen.all[0] })
    }

    @Test func theFallbackIsCreatedWithTheConnectionUnlocked() {
        // Asking the connection anything while it held its lock would hang.
        let this = Late<DyLibLazyPlugin<GreeterSpec>>()
        let greeter = connection(fallback: {
            _ = this.value.isLoaded
            return Standby()
        }) { throw missing }
        this.value = greeter

        let finished = finishes(within: 10, threads: [{ _ = try? greeter.resolve() }])

        #expect(finished, "creating the fallback deadlocked on the connection")
    }

    // MARK: Without a fallback

    @Test func withoutAFallbackResolveThrowsTheLoadFailure() {
        let greeter = connection(fallback: nil) { throw missing }

        #expect(throws: missing) { try greeter.resolve() }
    }

    @Test func withoutAFallbackEveryResolveLoadsAgain() {
        let attempts = Counter()
        let greeter = connection(fallback: nil) {
            _ = attempts.increment()
            throw missing
        }

        _ = try? greeter.resolve()
        _ = try? greeter.resolve()

        #expect(attempts.current == 2)
    }

    // MARK: Loads that are in flight

    @Test func aThreadWaitingOnALoadThatFailsGetsTheFallbackWithoutLoadingAgain() {
        let insideLoad = DispatchSemaphore(value: 0)
        let letLoadFail = DispatchSemaphore(value: 0)
        let attempts = Counter()
        let greeter = connection(fallback: { Standby() }) {
            _ = attempts.increment()
            insideLoad.signal()
            letLoadFail.wait()
            // Give the other caller time to block, without relying on a global queue timer.
            Thread.sleep(forTimeInterval: 0.1)
            throw missing
        }

        let greetings = Collected<String>()
        let finished = finishes(within: 10, threads: [
            { greetings.append(try! greeter.resolve().greet()) },
            {
                insideLoad.wait()
                letLoadFail.signal()
                greetings.append(try! greeter.resolve().greet())
            },
        ])

        #expect(finished, "the waiter was never woken")
        #expect(greetings.all == ["standby", "standby"])
        #expect(attempts.current == 1)
    }

    @Test func aThreadWaitingOnALoadThatFailsGetsTheFallbackAfterTheLoggerHasHeard() {
        let insideLoad = DispatchSemaphore(value: 0)
        let letLoadFail = DispatchSemaphore(value: 0)
        let greeter = DyLibLazyPlugin<GreeterSpec>(
            logger: RecordsLoadsSlowly.self,
            path: "waiter-hears-after-the-logger",
            fallback: { Standby() },
            loadOperation: {
                insideLoad.signal()
                letLoadFail.wait()
                // Give the other caller time to block, without relying on a global queue timer.
                Thread.sleep(forTimeInterval: 0.1)
                throw missing
            }
        )

        let loggedBeforeTheFallbackAnswered = Collected<Bool>()
        let finished = finishes(within: 10, threads: [
            { _ = try? greeter.resolve() },
            {
                insideLoad.wait()
                letLoadFail.signal()
                _ = try? greeter.resolve()
                loggedBeforeTheFallbackAnswered.append(
                    RecordsLoadsSlowly.paths.all.contains("waiter-hears-after-the-logger")
                )
            },
        ])

        #expect(finished)
        #expect(loggedBeforeTheFallbackAnswered.all == [true])
    }

    @Test func aLoggerThatWaitsForAThreadWaitingOnItsReportDelaysItWithoutHanging() {
        // The logger does not return until the waiting thread has its answer.
        let insideLoad = DispatchSemaphore(value: 0)
        let letLoadFail = DispatchSemaphore(value: 0)
        let greeter = DyLibLazyPlugin<GreeterSpec>(
            logger: WaitsForTheOtherThread.self,
            path: "",
            fallback: { Standby() },
            loadOperation: {
                insideLoad.signal()
                letLoadFail.wait()
                // Give the other caller time to block, without relying on a global queue timer.
                Thread.sleep(forTimeInterval: 0.1)
                throw missing
            }
        )
        greeter.stallThreshold = 0.2

        let greetings = Collected<String>()
        let finished = finishes(within: 10, threads: [
            { greetings.append((try? greeter.resolve().greet()) ?? "failed") },
            {
                insideLoad.wait()
                letLoadFail.signal()
                greetings.append((try? greeter.resolve().greet()) ?? "failed")
                WaitsForTheOtherThread.answered.signal()
            },
        ])

        #expect(finished)
        #expect(greetings.all == ["standby", "standby"])
    }

    @Test func aPluginInitUsingItsOwnConnectionGetsTheFallbackInsteadOfHanging() throws {
        let this = Late<DyLibLazyPlugin<GreeterSpec>>()
        let heardDuringInit = Collected<String>()
        let greeter = connection(fallback: { Standby() }) {
            heardDuringInit.append(try this.value.resolve().greet())
            return Plugin()
        }
        this.value = greeter

        try #expect(greeter.resolve().greet() == "plugin")
        #expect(heardDuringInit.all == ["standby"])
    }

    @Test func aPluginInitLoadingItsOwnConnectionStillThrowsWhenThereIsAFallback() {
        let this = Late<DyLibLazyPlugin<GreeterSpec>>()
        let greeter = connection(fallback: { Standby() }) {
            _ = try this.value.loadIfNeeded()
            return Plugin()
        }
        this.value = greeter

        #expect(throws: DyLibError.reentrantLoad(chain: ["Greeter", "Greeter"])) {
            try greeter.loadIfNeeded()
        }
    }

    @Test func aLoggerUsingTheConnectionAfterAFailedLoadGetsTheFallbackWithoutAnotherLoad() throws {
        let attempts = Counter()
        let greeter = DyLibLazyPlugin<GreeterSpec>(
            logger: ResolvesInDidLoad.self,
            path: "resolves-in-did-load",
            fallback: { Standby() },
            loadOperation: {
                _ = attempts.increment()
                throw missing
            }
        )
        ResolvesInDidLoad.connection.value = greeter

        #expect(throws: missing) { try greeter.loadIfNeeded() }

        #expect(attempts.current == 1, "the logger's use started another load")
        #expect(ResolvesInDidLoad.greetings.all == ["standby"])
        #expect(ResolvesInDidLoad.failures.all == [missing])
    }
}

@Suite struct OverrideTests {
    // MARK: Inside the scope

    @Test func anOverrideAnswersWithoutAnythingBeingLoaded() throws {
        let attempts = Counter()
        let greeter = connection(fallback: nil) {
            _ = attempts.increment()
            return Plugin()
        }

        try greeter.withOverride(Fake("fake")) {
            try #expect(greeter.resolve().greet() == "fake")
            try #expect(greeter.loadIfNeeded().greet() == "fake")
        }

        #expect(attempts.current == 0)
        #expect(!greeter.isLoaded)
    }

    @Test func anOverrideAnswersForAPluginThatCannotBeLoaded() throws {
        let greeter = connection(fallback: nil) { throw missing }

        try greeter.withOverride(Fake("fake")) {
            try #expect(greeter.loadIfNeeded().greet() == "fake")
        }
    }

    @Test func anOverrideAnswersInsteadOfAPluginThatIsAlreadyLoaded() throws {
        let greeter = connection(fallback: nil) { Plugin() }
        _ = try greeter.loadIfNeeded()

        try greeter.withOverride(Fake("fake")) {
            try #expect(greeter.resolve().greet() == "fake")
        }
    }

    @Test func anOverrideAnswersInsteadOfTheFallback() throws {
        let greeter = connection(fallback: { Standby() }) { throw missing }
        _ = try greeter.resolve()

        try greeter.withOverride(Fake("fake")) {
            try #expect(greeter.resolve().greet() == "fake")
        }
    }

    @Test func theScopeReturnsWhatItsBodyReturnsAndRethrowsWhatItThrows() throws {
        let greeter = connection(fallback: nil) { Plugin() }

        let greeting = try greeter.withOverride(Fake("fake")) { try greeter.resolve().greet() }
        #expect(greeting == "fake")
        #expect(throws: missing) {
            try greeter.withOverride(Fake("fake")) { throw missing }
        }
    }

    // MARK: Where the scope ends

    @Test func theOverrideEndsWithItsScope() throws {
        let greeter = connection(fallback: nil) { Plugin() }

        greeter.withOverride(Fake("fake")) {}

        try #expect(greeter.resolve().greet() == "plugin")
    }

    @Test func theOverrideEndsWhenItsScopeThrows() throws {
        let greeter = connection(fallback: nil) { Plugin() }

        try? greeter.withOverride(Fake("fake")) { throw missing }

        try #expect(greeter.resolve().greet() == "plugin")
    }

    @Test func anInnerOverrideWinsAndTheOuterOneReturnsAfterIt() throws {
        let greeter = connection(fallback: nil) { Plugin() }

        try greeter.withOverride(Fake("outer")) {
            try greeter.withOverride(Fake("inner")) {
                try #expect(greeter.resolve().greet() == "inner")
            }
            try #expect(greeter.resolve().greet() == "outer")
        }
    }

    @Test func anOverrideOfOneConnectionLeavesAnotherAlone() throws {
        let overridden = connection(fallback: nil) { Plugin() }
        let other = connection(fallback: nil) { Plugin() }

        try overridden.withOverride(Fake("fake")) {
            try #expect(other.resolve().greet() == "plugin")
            try other.withOverride(Fake("other fake")) {
                try #expect(overridden.resolve().greet() == "fake")
                try #expect(other.resolve().greet() == "other fake")
            }
        }
    }

    // MARK: Plugins created inside a scope

    @Test func aPluginBuiltFromAnOverrideIsNotKeptAfterTheScope() throws {
        // The relay's plugin uses the greeter while it is created.
        let greeter = connection(fallback: nil) { Plugin() }
        let relay = connection(fallback: nil) { Relay(of: try greeter.resolve()) }

        try greeter.withOverride(Fake("fake")) {
            try #expect(relay.resolve().greet() == "relayed fake")
        }

        #expect(!relay.isLoaded)
        try #expect(relay.resolve().greet() == "relayed plugin")
        #expect(relay.isLoaded)
    }

    @Test func aPluginBuiltFromAnOverrideIsCreatedOnceForItsScope() throws {
        let greeter = connection(fallback: nil) { Plugin() }
        let attempts = Counter()
        let relay = connection(fallback: nil) {
            _ = attempts.increment()
            return Relay(of: try greeter.resolve())
        }

        try greeter.withOverride(Fake("fake")) {
            let first = try relay.resolve()
            let second = try relay.loadIfNeeded()
            #expect(first === second)
        }

        #expect(attempts.current == 1)
    }

    @Test func aPluginBuiltFromAnOverrideIsNotGivenToAThreadOutsideTheScope() throws {
        let greeter = connection(fallback: nil) { Plugin() }
        let relay = connection(fallback: nil) { Relay(of: try greeter.resolve()) }
        let outside = Collected<String>()

        try greeter.withOverride(Fake("fake")) {
            try #expect(relay.resolve().greet() == "relayed fake")
            let finished = finishes(within: 10, threads: [
                { outside.append((try? relay.resolve().greet()) ?? "failed") },
            ])
            #expect(finished)
            // The plugin loaded outside does not replace the scope's own.
            try #expect(relay.resolve().greet() == "relayed fake")
        }

        #expect(outside.all == ["relayed plugin"])
    }

    @Test func aThreadWaitingOutsideTheScopeLoadsItsOwnPlugin() {
        let greeter = connection(fallback: nil) { Plugin() }
        let insideFirstLoad = DispatchSemaphore(value: 0)
        let letFirstLoadFinish = DispatchSemaphore(value: 0)
        let attempts = Counter()
        let relay = connection(fallback: nil) {
            let other = try greeter.resolve()
            if attempts.increment() == 1 {
                insideFirstLoad.signal()
                letFirstLoadFinish.wait()
                // Give the other caller time to block, without relying on a global queue timer.
                Thread.sleep(forTimeInterval: 0.1)
            }
            return Relay(of: other)
        }

        let inside = Collected<String>()
        let outside = Collected<String>()
        let finished = finishes(within: 10, threads: [
            {
                greeter.withOverride(Fake("fake")) {
                    inside.append((try? relay.resolve().greet()) ?? "failed")
                }
            },
            {
                insideFirstLoad.wait()
                letFirstLoadFinish.signal()
                outside.append((try? relay.resolve().greet()) ?? "failed")
            },
        ])

        #expect(finished)
        #expect(inside.all == ["relayed fake"])
        #expect(outside.all == ["relayed plugin"])
    }

    @Test func aPluginBuiltFromAPluginBuiltFromAnOverrideIsNotKeptEither() throws {
        let greeter = connection(fallback: nil) { Plugin() }
        let relay = connection(fallback: nil) { Relay(of: try greeter.resolve()) }
        let outer = connection(fallback: nil) { Relay(of: try relay.resolve()) }

        try greeter.withOverride(Fake("fake")) {
            _ = try relay.resolve()
            // The relay is no longer loaded here: the scope hands it over.
            try #expect(outer.resolve().greet() == "relayed relayed fake")
        }

        try #expect(outer.resolve().greet() == "relayed relayed plugin")
    }

    @Test func aPluginThatDoesNotUseTheOverrideStaysLoadedAfterTheScope() throws {
        let greeter = connection(fallback: nil) { Plugin() }
        let attempts = Counter()
        let other = connection(fallback: nil) {
            _ = attempts.increment()
            return Plugin()
        }

        try greeter.withOverride(Fake("fake")) {
            _ = try other.resolve()
        }

        #expect(other.isLoaded)
        _ = try other.resolve()
        #expect(attempts.current == 1)
    }

    @Test func aPluginWhoseInitUsesTheOverrideFromATaskIsNotKeptAfterTheScope() throws {
        let greeter = connection(fallback: nil) { Plugin() }
        let relay = connection(fallback: nil) { Relay(of: try resolvedInATask(greeter)) }
        let inside = Collected<String>()

        let finished = finishes(within: 10, threads: [
            {
                greeter.withOverride(Fake("fake")) {
                    inside.append((try? relay.resolve().greet()) ?? "failed")
                }
            },
        ])

        #expect(finished)
        #expect(inside.all == ["relayed fake"])
        #expect(!relay.isLoaded)
        try #expect(relay.resolve().greet() == "relayed plugin")
    }

    @Test func aTaskStartedByAPluginThatStaysLoadedDoesNotSeeTheOverride() {
        let greeter = connection(fallback: nil) { Plugin() }
        let loadIsOver = Gate()
        let asked = DispatchSemaphore(value: 0)
        let heard = Collected<String>()
        // The plugin starts work that uses the greeter after its init returns.
        let starter = connection(fallback: nil) {
            Task {
                await loadIsOver.wait()
                heard.append((try? greeter.resolve().greet()) ?? "failed")
                asked.signal()
            }
            return Plugin()
        }

        let finished = finishes(within: 10, threads: [
            {
                greeter.withOverride(Fake("fake")) {
                    _ = try? starter.resolve()
                    // Still inside the scope, but the load is over.
                    loadIsOver.open()
                    asked.wait()
                }
            },
        ])

        #expect(finished)
        #expect(starter.isLoaded)
        #expect(heard.all == ["plugin"])
    }

    @Test func aPluginLoadedByATaskThatOutlivesTheScopeIsNotKept() async throws {
        let greeter = connection(fallback: nil) { Plugin() }
        let relay = connection(fallback: nil) { Relay(of: try greeter.resolve()) }
        let scopeIsOver = Gate()

        let late = greeter.withOverride(Fake("fake")) {
            Task { () -> String in
                await scopeIsOver.wait()
                return (try? relay.resolve().greet()) ?? "failed"
            }
        }
        scopeIsOver.open()

        // The task keeps the override, as it keeps any task-local value.
        #expect(await late.value == "relayed fake")
        #expect(!relay.isLoaded)
        try #expect(relay.resolve().greet() == "relayed plugin")
    }

    @Test func aConnectionLoadedBeforeTheScopeKeepsItsPlugin() throws {
        let greeter = connection(fallback: nil) { Plugin() }
        let relay = connection(fallback: nil) { Relay(of: try greeter.resolve()) }
        _ = try relay.resolve()

        try greeter.withOverride(Fake("fake")) {
            try #expect(relay.resolve().greet() == "relayed plugin")
        }
    }

    @Test func aFailureCausedByAnOverrideIsForgottenAfterTheScope() throws {
        let greeter = connection(fallback: nil) { Plugin() }
        let attempts = Counter()
        let picky = connection(fallback: { Standby() }) {
            _ = attempts.increment()
            guard try greeter.resolve().greet() == "plugin" else { throw missing }
            return Plugin()
        }

        try greeter.withOverride(Fake("fake")) {
            try #expect(picky.resolve().greet() == "standby")
            try #expect(picky.resolve().greet() == "standby")
        }
        #expect(attempts.current == 1)

        try #expect(picky.resolve().greet() == "plugin")
    }

    @Test func aLibraryChosenUsingAnOverrideDoesNotCacheFailureOutsideTheScope() throws {
        let selector = connection(fallback: nil) { Plugin() }
        let paths = Collected<String>()
        let prefix = NSTemporaryDirectory() + UUID().uuidString
        let greeter = DyLibLazyPlugin<GreeterSpec>(
            library: {
                let selection = try! selector.loadIfNeeded().greet()
                paths.append(selection)
                return DyLibLibrary(path: prefix + "-" + selection)
            },
            fallback: { Standby() }
        )

        try selector.withOverride(Fake("scoped")) {
            try #expect(greeter.resolve().greet() == "standby")
        }
        try #expect(greeter.resolve().greet() == "standby")
        #expect(paths.all == ["scoped", "plugin"])
    }

    @Test func aFallbackBuiltFromAnOverrideIsNotKeptAfterTheScope() throws {
        let greeter = connection(fallback: nil) { Plugin() }
        let made = Counter()
        let relay = connection(fallback: {
            _ = made.increment()
            return Relay(of: try! greeter.resolve())
        }) { throw missing }

        try greeter.withOverride(Fake("fake")) {
            try #expect(relay.resolve().greet() == "relayed fake")
            try #expect(relay.resolve().greet() == "relayed fake")
        }
        #expect(made.current == 1)

        try #expect(relay.resolve().greet() == "relayed plugin")
    }

    // MARK: Concurrency

    @Test func twoTasksOverridingTheSameConnectionAtOnceEachSeeTheirOwn() async {
        let greeter = connection(fallback: nil) { Plugin() }
        let bothOverridden = Rendezvous(parties: 2)

        let heard = await withTaskGroup(of: [String].self) { group in
            for name in ["first", "second"] {
                group.addTask {
                    await greeter.withOverride(Fake(name)) {
                        await bothOverridden.arrive()
                        return [name, try! greeter.resolve().greet()]
                    }
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }

        #expect(heard.sorted { $0[0] < $1[0] } == [["first", "first"], ["second", "second"]])
    }

    @Test func aTaskWithoutAnOverrideIsNotAffectedByOneRunningBesideIt() async {
        let greeter = connection(fallback: nil) { Plugin() }
        let bothRunning = Rendezvous(parties: 2)

        let beside = Task {
            await bothRunning.arrive()
            return try! greeter.resolve().greet()
        }
        await greeter.withOverride(Fake("fake")) {
            await bothRunning.arrive()
            _ = await beside.value
        }

        #expect(await beside.value == "plugin")
    }

    @Test func aTaskStartedInsideTheScopeSeesTheOverride() async {
        let greeter = connection(fallback: nil) { Plugin() }

        let heard = await greeter.withOverride(Fake("fake")) {
            await Task { try! greeter.resolve().greet() }.value
        }

        #expect(heard == "fake")
    }

    @Test func theOverrideSurvivesASuspensionInsideTheScope() async throws {
        let greeter = connection(fallback: nil) { Plugin() }

        try await greeter.withOverride(Fake("fake")) {
            await Task.yield()
            try #expect(greeter.resolve().greet() == "fake")
        }
        try #expect(greeter.resolve().greet() == "plugin")
    }

    // MARK: Previews

    @Test func aPreviewOverrideAnswersInAPreviewProcess() throws {
        let attempts = Counter()
        let greeter = connection(fallback: nil) {
            _ = attempts.increment()
            return Plugin()
        }
        greeter.honorsPreviewOverride = true

        greeter.overrideForPreviews(Fake("preview"))

        try #expect(greeter.resolve().greet() == "preview")
        try #expect(greeter.loadIfNeeded().greet() == "preview")
        #expect(attempts.current == 0)
    }

    @Test func aPreviewOverrideDoesNothingOutsideAPreviewProcess() throws {
        // This test run is not a preview, which is the default being checked.
        let greeter = connection(fallback: nil) { Plugin() }
        weak var retained: Fake?

        do {
            let implementation = Fake("preview")
            retained = implementation
            greeter.overrideForPreviews(implementation)
        }

        #expect(retained == nil)
        try #expect(greeter.resolve().greet() == "plugin")
    }

    @Test func aPreviewOverrideIsRemovedByPassingNil() throws {
        let greeter = connection(fallback: nil) { Plugin() }
        greeter.honorsPreviewOverride = true
        greeter.overrideForPreviews(Fake("preview"))

        greeter.overrideForPreviews(nil)

        try #expect(greeter.resolve().greet() == "plugin")
    }

    @Test func removingAPreviewOverrideReleasesItWithTheConnectionUnlocked() {
        let greeter = connection(fallback: nil) { Plugin() }
        greeter.honorsPreviewOverride = true
        let deinitializations = Counter()

        greeter.overrideForPreviews(Fake("preview", onDeinit: {
            _ = greeter.isLoaded
            _ = deinitializations.increment()
        }))

        #expect(finishes(within: 2, threads: [{ greeter.overrideForPreviews(nil) }]))
        #expect(deinitializations.current == 1)
    }

    @Test func aScopedOverrideWinsOverAPreviewOverride() throws {
        let greeter = connection(fallback: nil) { Plugin() }
        greeter.honorsPreviewOverride = true
        greeter.overrideForPreviews(Fake("preview"))

        try greeter.withOverride(Fake("scoped")) {
            try #expect(greeter.resolve().greet() == "scoped")
        }
        try #expect(greeter.resolve().greet() == "preview")
    }
}

// MARK: - Fixtures

private protocol Greeter: AnyObject, Sendable {
    func greet() -> String
}

private final class Plugin: Greeter {
    func greet() -> String { "plugin" }
}

private final class Standby: Greeter {
    func greet() -> String { "standby" }
}

private final class Fake: Greeter {
    private let greeting: String
    private let onDeinit: (@Sendable () -> Void)?

    init(_ greeting: String, onDeinit: (@Sendable () -> Void)? = nil) {
        self.greeting = greeting
        self.onDeinit = onDeinit
    }

    deinit { onDeinit?() }

    func greet() -> String { greeting }
}

private enum GreeterSpec: DyLibPluginSpec {
    typealias Interface = any Greeter
    static let symbolName = "unused"
}

/// What a load throws when the plugin is not there.
private let missing = DyLibError.notLoaded(path: "missing")

/// A connection whose load runs `load` in place of opening a plugin.
private func connection(
    fallback: (() -> any Greeter)?,
    load: @escaping () throws -> any Greeter
) -> DyLibLazyPlugin<GreeterSpec> {
    DyLibLazyPlugin<GreeterSpec>(fallback: fallback, loadOperation: load)
}

/// Records every load result. Tests tell their events apart by path.
private enum RecordsLoads: DyLibLoadLogger {
    private static let results = Collected<DyLibLoadResult>()

    static func didLoad(_ event: DyLibLoadResult) { results.append(event) }

    static func errors(at path: String) -> [DyLibError?] {
        results.all.filter { $0.path == path }.map(\.error)
    }
}

/// Records the path of every load result, after taking its time over it.
private enum RecordsLoadsSlowly: DyLibLoadLogger {
    static let paths = Collected<String>()

    static func didLoad(_ event: DyLibLoadResult) {
        Thread.sleep(forTimeInterval: 0.3)
        paths.append(event.path)
    }
}

private enum WaitsForTheOtherThread: DyLibLoadLogger {
    static let answered = DispatchSemaphore(value: 0)

    static func didLoad(_ event: DyLibLoadResult) {
        _ = answered.wait(timeout: .now() + 10)
    }
}

/// Uses its connection's `resolve()` from `didLoad`, as `instance` would.
private enum ResolvesInDidLoad: DyLibLoadLogger {
    static let connection = Late<DyLibLazyPlugin<GreeterSpec>>()
    static let greetings = Collected<String>()
    static let failures = Collected<DyLibError>()

    static func didLoad(_ event: DyLibLoadResult) {
        if let error = event.error { failures.append(error) }
        if let greeter = try? connection.value.resolve() {
            greetings.append(greeter.greet())
        }
    }
}

/// A plugin that asked another connection for its greeting when it was created.
private final class Relay: Greeter {
    private let greeting: String
    init(of other: any Greeter) { greeting = "relayed \(other.greet())" }
    func greet() -> String { greeting }
}

/// What `connection` resolves to in a task the caller creates and waits for,
/// as a plugin's `init()` might.
private func resolvedInATask(_ connection: DyLibLazyPlugin<GreeterSpec>) throws -> any Greeter {
    let answer = Late<Result<any Greeter, any Error>>()
    let answered = DispatchSemaphore(value: 0)
    Task {
        answer.value = Result { try connection.resolve() }
        answered.signal()
    }
    answered.wait()
    return try answer.value.get()
}

/// Runs each closure on its own thread and reports whether all returned in time.
private func finishes(within seconds: TimeInterval, threads: [@Sendable () -> Void]) -> Bool {
    let group = DispatchGroup()
    for body in threads {
        group.enter()
        Thread.detachNewThread {
            body()
            group.leave()
        }
    }
    return group.wait(timeout: .now() + seconds) == .success
}

/// A value assigned after the closures that use it are created.
private final class Late<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?

    var value: Value {
        get { lock.withLock { stored! } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class Collected<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var elements: [Element] = []

    func append(_ element: Element) { lock.withLock { elements.append(element) } }
    var all: [Element] { lock.withLock { elements } }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() -> Int { lock.withLock { value += 1; return value } }
    var current: Int { lock.withLock { value } }
}

/// Blocks each arriving thread until `parties` threads have arrived.
private final class Barrier: @unchecked Sendable {
    private let condition = NSCondition()
    private let parties: Int
    private var arrived = 0

    init(parties: Int) { self.parties = parties }

    func arrive() {
        condition.withLock {
            arrived += 1
            condition.broadcast()
            while arrived < parties { condition.wait() }
        }
    }
}

/// Suspends waiting tasks until any thread opens it.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func open() {
        let woken = lock.withLock {
            isOpen = true
            defer { waiting = [] }
            return waiting
        }
        woken.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyOpen = lock.withLock {
                if !isOpen { waiting.append(continuation) }
                return isOpen
            }
            if alreadyOpen { continuation.resume() }
        }
    }
}

/// Suspends each arriving task until `parties` tasks have arrived.
private actor Rendezvous {
    private let parties: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(parties: Int) { self.parties = parties }

    func arrive() async {
        if waiting.count + 1 == parties {
            waiting.forEach { $0.resume() }
            waiting = []
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
    }
}
