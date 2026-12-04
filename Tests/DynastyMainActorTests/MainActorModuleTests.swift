// Regression tests for an interface and its connection declared in a module
// whose default isolation is the main actor.
//
// Everything in this target is main actor-isolated unless it says otherwise,
// the interface and what the macros generate for it included. The connection
// names a framework that does not exist, so no dylib is ever opened.

import Dynasty
import Testing

@DyLibInterface
public protocol Canvas {
    func draw() -> String
}

@DyLibConnect(Canvas.self, framework: "NoSuchCanvasPlugin")
enum CanvasPlugin {}

@DyLibConnect(Canvas.self, framework: "NoSuchCanvasPlugin", fallback: BlankCanvas.self)
enum CanvasWithFallback {}

@Suite struct MainActorModuleTests {
    @Test func aConnectionCanBePreloaded() async {
        await #expect(throws: DyLibError.self) { try await CanvasPlugin.preload() }
    }

    @Test func aConnectionCanBeOverriddenForASyncScope() {
        let drawn = CanvasPlugin.withOverride(Sketch()) { CanvasPlugin.instance.draw() }

        #expect(drawn == "sketch")
    }

    @Test func aConnectionCanBeOverriddenForAnAsyncScope() async {
        let drawn = await CanvasPlugin.withOverride(Sketch()) {
            await Task.yield()
            return CanvasPlugin.instance.draw()
        }

        #expect(drawn == "sketch")
    }

    @Test func aConnectionCanHaveAFallback() {
        #expect(CanvasWithFallback.instance.draw() == "blank")
    }

    @Test func severalConnectionsCanBePreloaded() async {
        await #expect(throws: DyLibError.self) {
            try await DyLibConnections.preload(CanvasPlugin.self, CanvasWithFallback.self)
        }
    }
}

struct BlankCanvas: Canvas {
    func draw() -> String { "blank" }
}

private struct Sketch: Canvas {
    func draw() -> String { "sketch" }
}
