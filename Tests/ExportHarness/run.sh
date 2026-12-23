#!/usr/bin/env bash
# Compile harness for @DyLibExport on a plugin for a @MainActor interface.
# The loader creates a plugin on whichever thread loads it, so the plugin's
# init() must be nonisolated. The macro cannot see the interface's isolation,
# so the compiler reports the call; this checks that what it prints says why
# and what to write, and that writing it builds.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG="$HERE/IsolatedExport"
OUT="$HERE/.out"
# One scratch directory for every package the example and harness scripts build,
# so a checkout compiles swift-syntax and Dynasty once instead of once per package.
SCRATCH="$HERE/../../.build/packages"
mkdir -p "$OUT"
fail=0
pass() { echo "PASS $*"; }
bad() { echo "FAIL $*"; fail=1; }

echo "== a plain public init() on a plugin for a @MainActor interface"
if swift build --package-path "$PKG" --scratch-path "$SCRATCH" --target PlainInitPlugin >"$OUT/PlainInitPlugin.log" 2>&1; then
    bad "PlainInitPlugin compiled, but its init() is main-actor isolated"
else
    LOG="$OUT/PlainInitPlugin.log"
    grep -E "error:" "$LOG" | grep -v "SwiftCompile\|Build failed" | sort -u | head -2 | sed 's/^/  | /'
    if grep -qE "Assertion failed|Please submit a bug report" "$LOG"; then
        bad "PlainInitPlugin: rejected by a compiler crash, not a diagnostic"
    fi
    for text in \
        "call to main actor-isolated initializer 'init()' in a synchronous nonisolated context" \
        "@DyLibExport creates Home on the thread that loads it, outside any actor." \
        "If this init() is actor-isolated, declare it \`nonisolated public init()\`."
    do
        grep -qF "$text" "$LOG" || bad "PlainInitPlugin: the compiler output does not say: $text"
    done
    [ $fail -eq 0 ] && pass "PlainInitPlugin: rejected, and the printed expansion names the fix"
fi

echo "== the fix the message names: nonisolated public init()"
if swift build --package-path "$PKG" --scratch-path "$SCRATCH" --target NonisolatedInitPlugin >"$OUT/NonisolatedInitPlugin.log" 2>&1; then
    pass "NonisolatedInitPlugin: builds"
else
    grep -E "error:" "$OUT/NonisolatedInitPlugin.log" | sort -u | head -3 | sed 's/^/  | /'
    bad "NonisolatedInitPlugin: does not build"
fi

[ $fail -eq 0 ] && echo "HARNESS: ALL PASSED" || echo "HARNESS: FAILURES"
exit $fail
