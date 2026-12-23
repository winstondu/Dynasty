#!/usr/bin/env bash
# Compile-fail harness for interfaces without a lazy proxy. `swift test` cannot
# hold code that must not compile, so this builds a few small targets and
# checks what the compiler says about each.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG="$HERE/MissingProxy"
OUT="$HERE/.out"
# One scratch directory for every package the example and harness scripts build,
# so a checkout compiles swift-syntax and Dynasty once instead of once per package.
SCRATCH="$HERE/../../.build/packages"
mkdir -p "$OUT"
fail=0
pass() { echo "PASS $*"; }
bad() { echo "FAIL $*"; fail=1; }

# expect_error <target> <text the error must contain>...
expect_error() {
    local target="$1"; shift
    local before=$fail
    if swift build --package-path "$PKG" --scratch-path "$SCRATCH" --target "$target" >"$OUT/$target.log" 2>&1; then
        bad "$target: compiled, but its interface has no proxy"
        return
    fi
    grep -E "error:" "$OUT/$target.log" | grep -v "SwiftCompile\|Build failed" | sort -u | head -3 | sed 's/^/  | /'
    if grep -q "cannot find" "$OUT/$target.log"; then
        bad "$target: the error is still 'cannot find ...LazyProxy'"
    fi
    if grep -qE "Assertion failed|Please submit a bug report" "$OUT/$target.log"; then
        bad "$target: rejected by a compiler crash, not a diagnostic"
    fi
    for text in "$@"; do
        grep -qF "$text" "$OUT/$target.log" || bad "$target: error does not say: $text"
    done
    [ $fail -eq $before ] && pass "$target: rejected with the reason"
}

echo "== @DyLibConnect to an interface declared proxy: false"
expect_error ProxyFalse \
    "'CounterLazyProxy' is unavailable" \
    "Counter has no lazy proxy because it is declared @DyLibInterface(proxy: false)" \
    "CounterPluginSpec.load(from:)" \
    "DyLibLazyPlugin<CounterPluginSpec>"

echo "== @DyLibConnect with a fallback to an interface declared proxy: false"
expect_error ProxyFalseWithFallback \
    "'CounterLazyProxy' is unavailable" \
    "Counter has no lazy proxy because it is declared @DyLibInterface(proxy: false)" \
    "CounterPluginSpec.load(from:)" \
    "DyLibLazyPlugin<CounterPluginSpec>"

# The interface's own diagnostic stops the build before the connection is
# checked, so that diagnostic is the whole story here.
echo "== @DyLibConnect to an interface whose proxy was rejected"
expect_error RejectedRequirement \
    "cannot generate a lazy proxy for inherited constraint 'AnyObject'" \
    "Mark the interface @DyLibInterface(proxy: false)"

[ $fail -eq 0 ] && echo "HARNESS: ALL PASSED" || echo "HARNESS: FAILURES"
exit $fail
