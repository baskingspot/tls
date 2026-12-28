//! Native tests. The client engine and both handshake scenario suites are
//! included so their tests run on the default backend too (#249); loader and
//! interop tests that assert libcrypto-only behaviour skip themselves with a
//! stated reason.
test {
    _ = @import("aead.zig");
    _ = @import("certificate.zig");
    _ = @import("test/certificate_identity.zig");
    _ = @import("ClientHandshake.zig");
    _ = @import("capabilities.zig");
    _ = @import("ec_kex.zig");
    _ = @import("hkdf.zig");
    _ = @import("hybrid_kex.zig");
    _ = @import("kem_kex.zig");
    _ = @import("mlkem.zig");
    _ = @import("RecordBuffer.zig");
    _ = @import("test/handshake_client_scenarios.zig");
    _ = @import("test/handshake_server_scenarios.zig");
    _ = @import("test/handshake_stateful_fuzz.zig");
    _ = @import("test/certificate_name_constraints_differential_test.zig");
    _ = @import("test/rsa_wycheproof.zig");
    _ = @import("test/mldsa_wycheproof.zig");
    _ = @import("fuzz_compat.zig");
    _ = @import("x25519.zig");
}
