#!/usr/bin/env bash
# Configure a libcrypto consumer that has no libssl pkg-config module (#253).
#
# `translate_c.addModules` used to run for every package, so a consumer with
# libcrypto installed and no libssl failed at configure on
# `pkg-config --variable=includedir ssl` even though nothing in the tls
# modules links libssl. This gate points a consumer at a stub `libcrypto.pc`
# and no `libssl.pc`, then resolves the tls dependency with a cross target so
# `translate_c` would take the configure-time `b.run` path if it were wired
# again. Nothing compiles, so the stub's bogus prefix costs nothing.
#
# The shim rejects an ssl query other than `--exists`, the family probe
# `crypto_libs.zig` performs deliberately. A rejected query fails the build.
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(git -C "$script_dir" rev-parse --show-toplevel)
real_pkg_config=$(command -v pkg-config)

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
consumer="$tmp/consumer"
mkdir -p "$consumer" "$tmp/pkgconfig" "$tmp/shim"

cat > "$tmp/pkgconfig/libcrypto.pc" <<'EOF'
prefix=/nonexistent/tls-crypto-configure-consumer
exec_prefix=${prefix}
libdir=${exec_prefix}/lib
includedir=${prefix}/include

Name: libcrypto
Description: stub for the crypto consumer configure gate
Version: 3.0.0
Libs: -L${libdir} -lcrypto
Cflags: -I${includedir}
EOF

cat > "$tmp/shim/pkg-config" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$PKG_CONFIG_GATE_LOG"
module=
for arg in "$@"; do
    case "$arg" in
        ssl | libssl | libssl-awslc)
            module=$arg
            break
            ;;
    esac
done
if [ -n "$module" ] && [ "${1:-}" != "--exists" ]; then
    printf 'pkg-config gate: configure consulted %s beyond --exists: %s\n' \
        "$module" "$*" >&2
    exit 1
fi
exec "$PKG_CONFIG_REAL" "$@"
EOF
chmod +x "$tmp/shim/pkg-config"

# Configure-only: resolving the dependency runs tls's build.zig, and no
# artifact is created that could need the stub's headers or libraries.
cat > "$consumer/build.zig" <<'EOF'
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const tls_dep = b.dependency("tls", .{
        .target = target,
        .optimize = optimize,
        .crypto = .openssl,
    });
    _ = tls_dep.module("tls");
    _ = tls_dep.module("tls_std");
}
EOF

relative_repo=$(realpath --relative-to="$consumer" "$repo_root")
cat > "$consumer/build.zig.zon" <<EOF
.{
    .name = .tls_crypto_configure_consumer,
    .version = "0.0.0",
    .fingerprint = 0x7d71c83c6e8117af,
    .minimum_zig_version = "0.17.0",
    .dependencies = .{
        .tls = .{ .path = "$relative_repo" },
    },
    .paths = .{ "build.zig", "build.zig.zon" },
}
EOF

# A cross target makes the dependency's target non-native, which is the path
# that used to shell out to pkg-config during configure. No code is compiled,
# so the host architecture only needs to name a valid Linux musl triple.
case "$(uname -m)" in
    x86_64 | amd64) target=x86_64-linux-musl ;;
    arm64 | aarch64) target=aarch64-linux-musl ;;
    *)
        echo "unsupported host architecture: $(uname -m)" >&2
        exit 1
        ;;
esac

(
    cd "$consumer"
    env \
        PATH="$tmp/shim:$PATH" \
        PKG_CONFIG_REAL="$real_pkg_config" \
        PKG_CONFIG_GATE_LOG="$tmp/pkg-config.log" \
        PKG_CONFIG_PATH="$tmp/pkgconfig" \
        PKG_CONFIG_LIBDIR="$tmp/pkgconfig" \
        zig build -Dtarget="$target" --cache-dir "$tmp/cache" --summary all
)

if ! grep -Fxq -- '--exists libcrypto' "$tmp/pkg-config.log" 2>/dev/null; then
    echo "the consumer never probed libcrypto; the tls dependency did not configure" >&2
    exit 1
fi

echo "libcrypto consumer configured with no libssl pkg-config module"
