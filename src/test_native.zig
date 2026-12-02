//! Native primitive tests. Examples and conformance own the handshake evidence.
test {
    _ = @import("aead.zig");
    _ = @import("certificate.zig");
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
