//! Native tests. The client engine is included so its handshake tests run on
//! the default backend too (#249); loader tests that assert libcrypto-only
//! behaviour skip themselves with a stated reason.
test {
    _ = @import("aead.zig");
    _ = @import("certificate.zig");
    _ = @import("ClientHandshake.zig");
    _ = @import("capabilities.zig");
    _ = @import("ec_kex.zig");
    _ = @import("hkdf.zig");
    _ = @import("hmac.zig");
    _ = @import("hybrid_kex.zig");
    _ = @import("mlkem.zig");
    _ = @import("RecordBuffer.zig");
    _ = @import("test/rsa_wycheproof.zig");
    _ = @import("x25519.zig");
}
