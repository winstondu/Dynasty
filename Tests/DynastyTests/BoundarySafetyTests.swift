// Regression tests for what the loader checks before it trusts a plugin.
//
// A plugin's entry header says two things about how the plugin was compiled:
// the entry ABI it was built for and the fingerprint of the interface it was
// built against. Each test stands in for one kind of plugin with an entry
// point exported from this test binary, loads it through the real loader
// (`dlopen`, `dlsym`, header validation), and states what the host must see.
//
// `Tests/BoundaryHarness/run.sh` repeats the stale-plugin and old-ABI cases
// with separately compiled dylibs.

import Darwin
import Foundation
import Testing
@testable import Dynasty

@Suite struct BoundarySafetyTests {
    // MARK: Interface fingerprint

    @Test func aPluginCompiledAgainstTheCurrentInterfaceLoads() throws {
        let greeter = try DyLibLoader().load(CurrentPlugin.self, from: thisBinary)

        #expect(greeter.greet() == "hello")
    }

    @Test func aPluginCompiledAgainstAnOlderBodyOfTheInterfaceIsRejected() {
        #expect(throws: DyLibError.interfaceMismatch(
            interface: "Greeter",
            path: DyLibLoader.canonicalPath(thisBinary),
            expected: fingerprintToday,
            found: fingerprintLastRelease
        )) {
            try DyLibLoader().load(StalePlugin.self, from: thisBinary)
        }
    }

    @Test func aWrongSpecIsReportedEvenWhenItsFingerprintDiffers() {
        #expect(throws: DyLibError.specTypeMismatch(
            expected: String(describing: WrongSpecPlugin.self),
            found: String(describing: CurrentPlugin.self)
        )) {
            try DyLibLoader().load(WrongSpecPlugin.self, from: thisBinary)
        }
    }

    @Test func aStalePluginIsRejectedBeforeItsImplementationIsCreated() {
        staleFactoryCalls.reset()

        _ = try? DyLibLoader().load(StalePlugin.self, from: thisBinary)

        #expect(staleFactoryCalls.count == 0)
    }

    @Test func theErrorSaysWhichPluginToRebuildAndWhy() {
        let error = DyLibError.interfaceMismatch(
            interface: "Greeter",
            path: "/App/Frameworks/Greeter.framework/Greeter",
            expected: 0xB,
            found: 0xA
        )

        #expect(error.localizedDescription == """
        Plugin at /App/Frameworks/Greeter.framework/Greeter was compiled against a different \
        definition of Greeter (fingerprint 0xa; the loaded interface has 0xb). \
        Rebuild the plugin against the current interface.
        """)
    }

    // MARK: Entry ABI

    @Test func aPluginBuiltForANewerEntryABIIsRejected() {
        #expect(throws: DyLibError.abiMismatch(expected: DyLibABI.current, found: 99)) {
            try DyLibLoader().load(NewerABIPlugin.self, from: thisBinary)
        }
    }

    @Test func aPluginBuiltBeforeTheFingerprintExistedIsRejectedByItsABI() {
        // Such a plugin calls the entry builder that took no ABI version.
        #expect(throws: DyLibError.abiMismatch(expected: DyLibABI.current, found: 1)) {
            try DyLibLoader().load(PreFingerprintPlugin.self, from: thisBinary)
        }
    }

    @Test func aRejectedABI1EntryIsReleased() {
        // The entry's factory captures a marker that only the entry box keeps
        // alive, so the marker dies exactly when the loader releases the box.
        abi1Marker.reset()

        _ = try? DyLibLoader().load(ReleasedABI1Plugin.self, from: thisBinary)

        #expect(abi1Marker.wasCreated)
        #expect(abi1Marker.isAlive == false)
    }

    @Test func aRejectedNewerABIEntryIsLeftAlone() {
        // Its layout is unknown, so the loader must not release anything.
        abi99Marker.reset()

        _ = try? DyLibLoader().load(LeakedABI99Plugin.self, from: thisBinary)

        #expect(abi99Marker.wasCreated)
        #expect(abi99Marker.isAlive)
    }

    @Test func aHeaderInTheOldLayoutIsNotReadPastItsABIVersion() {
        // The ABI 1 header ends after its third field; the host reads it to
        // release the box and goes no further.
        #expect(throws: DyLibError.abiMismatch(expected: DyLibABI.current, found: 1)) {
            try DyLibLoader().load(OldLayoutPlugin.self, from: thisBinary)
        }
    }

    // MARK: What the macros compile in

    @Test func aPluginExportedWithTheMacroLoads() throws {
        // Fails if `@DyLibExport` and the runtime disagree about the entry ABI.
        let badge = try DyLibLoader().load(BadgePluginSpec.self, from: thisBinary)

        #expect(badge.label() == "exported")
    }

    @Test func theMacroExportCarriesTheInterfaceFingerprint() {
        let header = __dylib_export_ExportedBadge()
            .assumingMemoryBound(to: DyLibEntryHeader.self)
        defer {
            Unmanaged<DyLibPluginEntry>.fromOpaque(header.pointee.box).release()
            header.deallocate()
        }

        #expect(BadgePluginSpec.interfaceFingerprint != 0)
        #expect(header.pointee.interfaceFingerprint == BadgePluginSpec.interfaceFingerprint)
    }
}

// MARK: - Fixtures

private let fingerprintLastRelease: UInt64 = 0x01D
private let fingerprintToday: UInt64 = 0x2E3

private protocol Greeter {
    func greet() -> String
}

private struct Hello: Greeter {
    func greet() -> String { "hello" }
}

/// One spec per stand-in plugin: all share the interface and today's
/// fingerprint, and differ only in the entry symbol the loader looks up.
private protocol GreeterSpec: DyLibPluginSpec where Interface == any Greeter {}

extension GreeterSpec {
    static var interfaceFingerprint: UInt64 { fingerprintToday }
}

private enum CurrentPlugin: GreeterSpec {
    static let symbolName = "dynasty_boundary_test_current"
}

private enum WrongSpecPlugin: GreeterSpec {
    static let symbolName = CurrentPlugin.symbolName
    static let interfaceFingerprint = fingerprintLastRelease
}

private enum StalePlugin: GreeterSpec {
    static let symbolName = "dynasty_boundary_test_stale"
}

private enum NewerABIPlugin: GreeterSpec {
    static let symbolName = "dynasty_boundary_test_newer_abi"
}

private enum PreFingerprintPlugin: GreeterSpec {
    static let symbolName = "dynasty_boundary_test_pre_fingerprint"
}

private enum ReleasedABI1Plugin: GreeterSpec {
    static let symbolName = "dynasty_boundary_test_released_abi1"
}

private enum LeakedABI99Plugin: GreeterSpec {
    static let symbolName = "dynasty_boundary_test_leaked_abi99"
}

private enum OldLayoutPlugin: GreeterSpec {
    static let symbolName = "dynasty_boundary_test_old_layout"
}

@_cdecl("dynasty_boundary_test_current")
public func boundaryTestCurrentEntry() -> UnsafeMutableRawPointer {
    dyLibMakeEntry(
        spec: CurrentPlugin.self,
        abiVersion: DyLibABI.current,
        interfaceFingerprint: fingerprintToday,
        factory: { Hello() }
    )
}

@_cdecl("dynasty_boundary_test_stale")
public func boundaryTestStaleEntry() -> UnsafeMutableRawPointer {
    dyLibMakeEntry(
        spec: StalePlugin.self,
        abiVersion: DyLibABI.current,
        interfaceFingerprint: fingerprintLastRelease,
        factory: {
            staleFactoryCalls.increment()
            return Hello()
        }
    )
}

@_cdecl("dynasty_boundary_test_newer_abi")
public func boundaryTestNewerABIEntry() -> UnsafeMutableRawPointer {
    dyLibMakeEntry(
        spec: NewerABIPlugin.self,
        abiVersion: 99,
        interfaceFingerprint: fingerprintToday,
        factory: { Hello() }
    )
}

@available(*, deprecated, message: "Stands in for a plugin compiled before ABI 2")
@_cdecl("dynasty_boundary_test_pre_fingerprint")
public func boundaryTestPreFingerprintEntry() -> UnsafeMutableRawPointer {
    dyLibMakeEntry(spec: PreFingerprintPlugin.self, factory: { Hello() })
}

@available(*, deprecated, message: "Stands in for a plugin compiled before ABI 2")
@_cdecl("dynasty_boundary_test_released_abi1")
public func boundaryTestReleasedABI1Entry() -> UnsafeMutableRawPointer {
    let marker = abi1Marker.make()
    return dyLibMakeEntry(spec: ReleasedABI1Plugin.self, factory: { _ = marker; return Hello() })
}

@_cdecl("dynasty_boundary_test_leaked_abi99")
public func boundaryTestLeakedABI99Entry() -> UnsafeMutableRawPointer {
    let marker = abi99Marker.make()
    return dyLibMakeEntry(
        spec: LeakedABI99Plugin.self,
        abiVersion: 99,
        interfaceFingerprint: fingerprintToday,
        factory: { _ = marker; return Hello() }
    )
}

@_cdecl("dynasty_boundary_test_old_layout")
public func boundaryTestOldLayoutEntry() -> UnsafeMutableRawPointer {
    // magic, abiVersion, box: sixteen bytes, as ABI 1 laid them out. The box
    // is real because the loader releases it; nothing follows the header.
    let box = Unmanaged.passRetained(
        DyLibPluginEntry(specType: OldLayoutPlugin.self, makeInstance: { Hello() })
    ).toOpaque()
    let header = UnsafeMutableRawPointer.allocate(byteCount: 16, alignment: 8)
    header.storeBytes(of: DyLibEntryHeader.expectedMagic, toByteOffset: 0, as: UInt32.self)
    header.storeBytes(of: 1, toByteOffset: 4, as: Int32.self)
    header.storeBytes(of: box, toByteOffset: 8, as: UnsafeMutableRawPointer.self)
    return header
}

@DyLibInterface
public protocol Badge {
    func label() -> String
}

@DyLibExport(Badge.self)
public struct ExportedBadge: Badge {
    public init() {}
    public func label() -> String { "exported" }
}

private let staleFactoryCalls = CallCounter()
private let abi1Marker = MarkerProbe()
private let abi99Marker = MarkerProbe()

private final class Marker {}

/// Hands an entry a marker object and watches it weakly, so a test can tell
/// whether whatever the entry's factory captured was released.
private final class MarkerProbe: @unchecked Sendable {
    private let lock = NSLock()
    private weak var marker: Marker?
    private var created = false

    var wasCreated: Bool { lock.withLock { created } }
    var isAlive: Bool { lock.withLock { marker != nil } }

    func make() -> Marker {
        let made = Marker()
        lock.withLock {
            marker = made
            created = true
        }
        return made
    }

    func reset() {
        lock.withLock {
            marker = nil
            created = false
        }
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
    func reset() { lock.withLock { value = 0 } }
}

/// The path of the test binary, which exports the entry points above.
private let thisBinary: String = {
    var info = Dl_info()
    let entry: @convention(c) () -> UnsafeMutableRawPointer = boundaryTestCurrentEntry
    guard dladdr(unsafeBitCast(entry, to: UnsafeRawPointer.self), &info) != 0 else {
        preconditionFailure("The test binary's path could not be found")
    }
    return String(cString: info.dli_fname)
}()
