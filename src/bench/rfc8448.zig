const Random = @import("../root.zig").Random;
const x25519 = @import("../x25519.zig");
const p256 = @import("../ec_kex.zig").p256;

const inputs = @import("replay_inputs.zig");

pub const replay_host_name = inputs.host_name;

pub const client_random: Random = .{ .data = inputs.client_random };

/// RFC 8448 §3 server random, used by the deterministic in-memory benches.
pub const server_random: Random = .{ .data = .{
    0xa6, 0xaf, 0x06, 0xa4, 0x12, 0x18, 0x60, 0xdc,
    0x5e, 0x6e, 0x60, 0x24, 0x9c, 0xd3, 0x4c, 0x95,
    0x93, 0x0c, 0x8a, 0xc5, 0xcb, 0x14, 0x34, 0xda,
    0xc1, 0x55, 0x77, 0x2e, 0xd3, 0xe2, 0x69, 0x28,
} };

/// RFC 8448 §3 client ephemeral X25519 keypair. Reusing it makes the generated
/// ClientHello deterministic, so captured OpenSSL records can be replayed.
pub const client_keypair: x25519.KeyPair = .{
    .secret_key = .init(inputs.client_secret),
    .public_key = .init(inputs.client_public),
};

/// Fixed client P-256 keypair. `KeyPairs.init` draws the P-256 half from the
/// RNG, and that share is in the ClientHello, so a capture is only replayable
/// when both sides derive this key from one seed.
pub fn clientP256Keypair() !p256.KeyPair {
    return .generateDeterministic(.init(inputs.client_p256_seed));
}
