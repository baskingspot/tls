#!/usr/bin/env bash
set -euo pipefail

: "${RUNS:?Set RUNS to the per-target fuzz iteration limit.}"
crypto=${CRYPTO:-openssl}
optimize=${OPTIMIZE:-safe}
target=${FUZZ_TARGET:-test}
output_dir=${FUZZ_OUTPUT_DIR:-zig-out/fuzz}
cache_dir="$output_dir/cache"
log="$output_dir/fuzz.log"
mkdir -p "$cache_dir/f"
# A previous crash must not fail an otherwise clean run. The current run's
# reproducer remains available for CI upload when the gate fails.
rm -f -- "$cache_dir/f/crash" "$log"

if [[ "$target" == "test-native-oracle" ]]; then
    build_args=(test-native-oracle -Dnative-oracle -Dcrypto=native)
else
    build_args=(test -Dcrypto="$crypto")
fi

set +e
zig build "${build_args[@]}" \
    -Dfuzz=true \
    -Doptimize="$optimize" \
    --fuzz="$RUNS" \
    --summary all \
    --cache-dir "$cache_dir" 2>&1 | tee "$log"
status=${PIPESTATUS[0]}
set -e
if ((status != 0)); then
    exit "$status"
fi

# Zig 0.17's Maker/Fuzz.zig reports a mutation crash but returns success. Treat
# its diagnostics and crash artifact as failures even when the child exited 0.
if grep -E 'error: test|input saved to|TESTS FAILED|exited with code [1-9]' "$log" >/dev/null; then
    echo "fuzz gate found a test failure despite zig's zero exit status" >&2
    exit 1
fi
if [[ -f "$cache_dir/f/crash" ]]; then
    echo "fuzz gate found a crash reproducer: $cache_dir/f/crash" >&2
    exit 1
fi
