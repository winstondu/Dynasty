#!/usr/bin/env bash
# End-to-end proof, with separately compiled dylibs, that the host refuses a
# plugin it cannot safely call:
#
#   FreshGreeterPlugin    built against the interface as it is now
#   StaleGreeterPlugin    built against last release's body of the same
#                         protocol, same `version:`, then left alone
#   ConstrainedGreeterPlugin  built when the protocol had the same members
#                         and a `where Self:` constraint it has since lost
#   PreABI2GreeterPlugin  uses the entry builder from before entry ABI 2
#
# The host, the interface module, and Dynasty are all current, and there is
# one copy of each, so nothing the stale plugin resolves at load time can
# tell the host it is stale. Only what was compiled into it can.
#
# Usage: run.sh [debug|release]   (default: debug)
set -uo pipefail

CONFIG="${1:-debug}"
case "$CONFIG" in
    debug|release) ;;
    *) echo "usage: $0 [debug|release]"; exit 2 ;;
esac

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIST="$HERE/.dist-$CONFIG"
# One scratch directory for every package the example and harness scripts build,
# so a checkout compiles swift-syntax and Dynasty once instead of once per package.
# The two outdated builds below use other compiler flags, so each keeps its own.
BUILD="$HERE/../../.build"
SCRATCH="$BUILD/packages"
fail=0
pass() { echo "PASS $*"; }
bad() { echo "FAIL $*"; fail=1; }

build() {
    swift build -c "$CONFIG" "$@" >/dev/null 2>"$DIST.err" || { cat "$DIST.err"; echo "build failed: $*"; exit 2; }
}
bin() { swift build -c "$CONFIG" --show-bin-path "$@"; }

CURRENT=(--package-path "$HERE/GreeterPlugin" --scratch-path "$SCRATCH")
LAST_RELEASE=(
    --package-path "$HERE/GreeterPlugin"
    --scratch-path "$BUILD/packages-stale"
    -Xswiftc -DINTERFACE_AS_OF_LAST_RELEASE
)
CONSTRAINED=(
    --package-path "$HERE/GreeterPlugin"
    --scratch-path "$BUILD/packages-constrained"
    -Xswiftc -DINTERFACE_BEFORE_CONSTRAINT_WAS_DROPPED
)
HOST=(--package-path "$HERE/BoundaryHost" --scratch-path "$SCRATCH")

build "${CURRENT[@]}"
build "${LAST_RELEASE[@]}"
build "${CONSTRAINED[@]}" --product GreeterPlugin
build "${HOST[@]}"

rm -rf "$DIST"; mkdir -p "$DIST"
cp "$(bin "${HOST[@]}")/BoundaryHost" "$DIST/"
cp "$(bin "${HOST[@]}")/libDynasty.dylib" "$DIST/"
cp "$(bin "${HOST[@]}")/libGreeterInterface.dylib" "$DIST/"
cp "$(bin "${CURRENT[@]}")/libGreeterPlugin.dylib" "$DIST/libFreshGreeterPlugin.dylib"
cp "$(bin "${CURRENT[@]}")/libPreABI2GreeterPlugin.dylib" "$DIST/"
cp "$(bin "${LAST_RELEASE[@]}")/libGreeterPlugin.dylib" "$DIST/libStaleGreeterPlugin.dylib"
cp "$(bin "${CONSTRAINED[@]}")/libGreeterPlugin.dylib" "$DIST/libConstrainedGreeterPlugin.dylib"

"$DIST/BoundaryHost" "$DIST" FreshGreeterPlugin StaleGreeterPlugin ConstrainedGreeterPlugin PreABI2GreeterPlugin \
    >"$DIST/host.out" 2>"$DIST/host.err"; rc=$?
sed 's/^/  | /' "$DIST/host.out" "$DIST/host.err"
[ $rc -eq 0 ] && pass "host exited normally" || bad "host exit=$rc (a crash means a stale plugin was called)"

grep -Fxq "FreshGreeterPlugin: loaded: Hello, Goodbye" "$DIST/host.out" \
    && pass "a plugin built against the current interface loads" \
    || bad "the fresh plugin did not load"

grep -q "^StaleGreeterPlugin: refused: interfaceMismatch(Greeter): .*libStaleGreeterPlugin.dylib was compiled against a different definition of Greeter .*Rebuild the plugin" "$DIST/host.out" \
    && pass "a plugin built against an older body of the interface is refused with interfaceMismatch" \
    || bad "the stale plugin was not refused with interfaceMismatch"

grep -q "^ConstrainedGreeterPlugin: refused: interfaceMismatch(Greeter): " "$DIST/host.out" \
    && pass "a plugin built when the interface had a different where clause is refused with interfaceMismatch" \
    || bad "the plugin built against another where clause was not refused with interfaceMismatch"

grep -Fxq "PreABI2GreeterPlugin: refused: abiMismatch(expected: 2, found: 1)" "$DIST/host.out" \
    && pass "a plugin with the pre-ABI-2 entry is refused with abiMismatch" \
    || bad "the pre-ABI-2 plugin was not refused with abiMismatch"

# The stale plugin must carry its own copy of the old fingerprint instead of
# importing the getter from the interface module it meets at load time. A
# debug build keeps the emitted-into-client getter as a symbol of its own; a
# release build may inline it into the entry point and drop the symbol, which
# is just as good as long as nothing imports it.
GETTER="PluginSpecO20interfaceFingerprint" # from the mangled GreeterPluginSpec.interfaceFingerprint
if nm -u "$DIST/libStaleGreeterPlugin.dylib" | grep -q "$GETTER"; then
    bad "the plugin imports GreeterPluginSpec.interfaceFingerprint"
elif nm -U "$DIST/libStaleGreeterPlugin.dylib" | grep -q "$GETTER"; then
    pass "the plugin defines its own copy of GreeterPluginSpec.interfaceFingerprint"
elif [ "$CONFIG" = release ]; then
    pass "the plugin does not import GreeterPluginSpec.interfaceFingerprint (inlined in release)"
else
    bad "GreeterPluginSpec.interfaceFingerprint is neither imported nor defined in a debug build (update this check)"
fi

[ $fail -eq 0 ] && echo "HARNESS ($CONFIG): ALL PASSED" || echo "HARNESS ($CONFIG): FAILURES"
exit $fail
