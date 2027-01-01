const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const builtin = @import("builtin");

const tls = @import("root.zig");

pub fn hex(comptime len: usize, comptime encoded: []const u8) [len]u8 {
    // Catch length mismatches at compile time: hexToBytes would otherwise
    // silently zero-fill `out` when `encoded` is shorter than `2*len`,
    // corrupting vectors with trailing zeros (this bit a Wycheproof P-384
    // ECDSA signature during #60-A). Require an exact match.
    comptime assert(encoded.len == 2 * len);
    var out: [len]u8 = @splat(0);
    _ = std.fmt.hexToBytes(&out, encoded) catch unreachable;
    return out;
}

/// Force analysis of every declaration so an unused one still has to
/// compile. Zig 0.17 hides private declarations from reflection, so on 0.17
/// this reaches the public ones only.
fn refAllDeclsRecursive(comptime T: type) void {
    if (!builtin.is_test) return;
    const decl_count = comptime std.meta.declarations(T).len;
    inline for (0..decl_count) |i| {
        const name = comptime std.meta.declarations(T)[i];
        if (@TypeOf(@field(T, name)) == type) {
            switch (@typeInfo(@field(T, name))) {
                .@"struct",
                .@"enum",
                .@"union",
                .@"opaque",
                => refAllDeclsRecursive(@field(T, name)),
                else => {},
            }
        }
        _ = &@field(T, name);
    }
}

test {
    refAllDeclsRecursive(tls);
    _ = @import("RecordBuffer.zig");
    _ = @import("test/backend_native_hybrid_tests.zig");
    _ = @import("test/certificate_differential_tests.zig");
    _ = @import("test/certificate_identity.zig");
    _ = @import("test/x509_chain_differential_fuzz.zig");
    _ = @import("test/hkdf_differential_tests.zig");
    _ = @import("test/wycheproof.zig");
    _ = @import("test/rsa_wycheproof.zig");
    _ = @import("test/mldsa_wycheproof.zig");
    _ = @import("test/interop.zig");
    _ = @import("test/handshake_wire_goldens.zig");
    _ = @import("test/handshake_client_scenarios.zig");
    _ = @import("test/openssl_replay_gate.zig");
    _ = @import("test/handshake_server_scenarios.zig");
    _ = @import("test/handshake_core_phases.zig");
    _ = @import("test/handshake_stateful_fuzz.zig");
    _ = @import("fuzz_compat.zig");
    _ = @import("test/certificate_name_constraints_differential_test.zig");
    _ = @import("capi.zig");
}

test "warmCrypto accepts repeated calls before the first handshake" {
    try tls.warmCrypto();
    try tls.warmCrypto();
}
