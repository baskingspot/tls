//! TLS 1.3 named group identifiers and fixed wire sizes.
//!
//! RFC 8446 §4.2.7, §4.2.8, RFC 10024 §4, §7, and
//! draft-ietf-tls-mlkem §4.

const std = @import("std");
const testing = std.testing;

const ParameterSet = @import("crypto").ParameterSet;

const ec_kex = @import("ec_kex.zig");
const x25519 = @import("x25519.zig");

/// The two NIST curves, instantiated once from the shared factory in
/// `ec_kex.zig`. The registry below reads their wire sizes from here.
pub const p256 = ec_kex.p256;
pub const p384 = ec_kex.p384;

pub const ComponentOrder = enum {
    mlkem_first,
    classical_first,
};

pub const HybridSpec = struct {
    classical_group: NamedGroup,
    parameter_set: ParameterSet,
    client_share_len: u16,
    server_share_len: u16,
    shared_secret_len: u8,
    component_order: ComponentOrder,
};

/// Adding a member is source-breaking for a consumer whose switch ends in
/// `_ => unreachable`: Zig treats that prong as an exhaustiveness assertion,
/// so a new tag fails the consumer's build with "switch must handle all
/// possibilities". A `_ =>` prong that returns a real value does not break.
///
/// Non-exhaustive so unknown peer groups parse without UB and are rejected by
/// negotiation rather than crashing.
pub const NamedGroup = enum(u16) {
    x25519 = 0x001d,
    secp256r1 = 0x0017,
    secp384r1 = 0x0018,
    mlkem768 = 0x0201,
    mlkem1024 = 0x0202,
    secp256r1_mlkem768 = 0x11eb,
    x25519_mlkem768 = 0x11ec,
    secp384r1_mlkem1024 = 0x11ed,
    _,

    /// Client KeyShareEntry key_exchange length for an implemented group.
    pub fn publicKeyLen(self: NamedGroup) ?u16 {
        return switch (self) {
            .x25519 => x25519.public_length,
            .secp256r1 => p256.public_length,
            .secp384r1 => p384.public_length,
            .mlkem768 => ParameterSet.mlkem768.publicKeyLen(),
            .mlkem1024 => ParameterSet.mlkem1024.publicKeyLen(),
            .secp256r1_mlkem768,
            .x25519_mlkem768,
            .secp384r1_mlkem1024,
            => self.hybridSpec().?.client_share_len,
            else => null,
        };
    }

    /// Server KeyShareEntry key_exchange length for an implemented group.
    pub fn serverKeyShareLen(self: NamedGroup) ?u16 {
        return switch (self) {
            .x25519 => x25519.public_length,
            .secp256r1 => p256.public_length,
            .secp384r1 => p384.public_length,
            .mlkem768 => ParameterSet.mlkem768.ciphertextLen(),
            .mlkem1024 => ParameterSet.mlkem1024.ciphertextLen(),
            .secp256r1_mlkem768,
            .x25519_mlkem768,
            .secp384r1_mlkem1024,
            => self.hybridSpec().?.server_share_len,
            else => null,
        };
    }

    pub fn sharedSecretLen(self: NamedGroup) ?u8 {
        return switch (self) {
            .x25519, .secp256r1 => 32,
            .secp384r1 => 48,
            .mlkem768, .mlkem1024 => 32,
            .secp256r1_mlkem768,
            .x25519_mlkem768,
            .secp384r1_mlkem1024,
            => self.hybridSpec().?.shared_secret_len,
            else => null,
        };
    }

    /// The standalone ML-KEM parameter set, or null for classical and hybrid
    /// groups. draft-ietf-tls-mlkem §4 assigns no 0x0200 variant here because
    /// the crypto package exposes only ML-KEM-768 and ML-KEM-1024.
    pub fn kemParameterSet(self: NamedGroup) ?ParameterSet {
        return switch (self) {
            .mlkem768 => .mlkem768,
            .mlkem1024 => .mlkem1024,
            else => null,
        };
    }

    pub fn hybridSpec(self: NamedGroup) ?HybridSpec {
        return switch (self) {
            // RFC 10024 §4.1-§4.3 — historical X25519 ordering is ML-KEM
            // first in both shares and in the combined shared secret.
            .x25519_mlkem768 => .{
                .classical_group = .x25519,
                .parameter_set = .mlkem768,
                .client_share_len = 1184 + 32,
                .server_share_len = 1088 + 32,
                .shared_secret_len = 32 + 32,
                .component_order = .mlkem_first,
            },
            // RFC 10024 §4.1-§4.3 — NIST-curve groups put the classical
            // component first in both shares and in the combined secret.
            .secp256r1_mlkem768 => .{
                .classical_group = .secp256r1,
                .parameter_set = .mlkem768,
                .client_share_len = 65 + 1184,
                .server_share_len = 65 + 1088,
                .shared_secret_len = 32 + 32,
                .component_order = .classical_first,
            },
            .secp384r1_mlkem1024 => .{
                .classical_group = .secp384r1,
                .parameter_set = .mlkem1024,
                .client_share_len = 97 + 1568,
                .server_share_len = 97 + 1568,
                .shared_secret_len = 48 + 32,
                .component_order = .classical_first,
            },
            else => null,
        };
    }
};

// RFC 8446 §4.2.7, RFC 10024 §7, and draft-ietf-tls-mlkem §4.1 — group
// identifiers match their assigned TLS Supported Groups registry values.
test "NamedGroup wire identifiers" {
    try testing.expectEqual(@as(u16, 0x001d), @backingInt(NamedGroup.x25519));
    try testing.expectEqual(@as(u16, 0x0017), @backingInt(NamedGroup.secp256r1));
    try testing.expectEqual(@as(u16, 0x0018), @backingInt(NamedGroup.secp384r1));
    try testing.expectEqual(@as(u16, 0x0201), @backingInt(NamedGroup.mlkem768));
    try testing.expectEqual(@as(u16, 0x0202), @backingInt(NamedGroup.mlkem1024));
    try testing.expectEqual(@as(u16, 0x11ec), @backingInt(NamedGroup.x25519_mlkem768));
    try testing.expectEqual(@as(u16, 0x11eb), @backingInt(NamedGroup.secp256r1_mlkem768));
    try testing.expectEqual(@as(u16, 0x11ed), @backingInt(NamedGroup.secp384r1_mlkem1024));
}

// RFC 10024 §4.1-§4.3 — each hybrid has distinct role-specific key_share
// lengths and a fixed combined shared-secret length.
test "RFC 10024 hybrid group sizes" {
    const cases = [_]struct {
        group: NamedGroup,
        client: u16,
        server: u16,
        secret: u8,
    }{
        .{ .group = .x25519_mlkem768, .client = 1216, .server = 1120, .secret = 64 },
        .{ .group = .secp256r1_mlkem768, .client = 1249, .server = 1153, .secret = 64 },
        .{ .group = .secp384r1_mlkem1024, .client = 1665, .server = 1665, .secret = 80 },
    };
    for (cases) |case| {
        try testing.expectEqual(@as(?u16, case.client), case.group.publicKeyLen());
        try testing.expectEqual(@as(?u16, case.server), case.group.serverKeyShareLen());
        try testing.expectEqual(@as(?u8, case.secret), case.group.sharedSecretLen());
    }
}

// draft-ietf-tls-mlkem §4.1-§4.2 — a standalone client share is the
// encapsulation key, the server share is the ciphertext, and both roles use
// the raw 32-byte ML-KEM secret without a hybrid combiner.
test "standalone ML-KEM group sizes" {
    const cases = [_]struct {
        group: NamedGroup,
        parameter_set: ParameterSet,
        client: u16,
        server: u16,
    }{
        .{ .group = .mlkem768, .parameter_set = .mlkem768, .client = 1184, .server = 1088 },
        .{ .group = .mlkem1024, .parameter_set = .mlkem1024, .client = 1568, .server = 1568 },
    };
    for (cases) |case| {
        try testing.expectEqual(case.parameter_set, case.group.kemParameterSet().?);
        try testing.expectEqual(@as(?u16, case.client), case.group.publicKeyLen());
        try testing.expectEqual(@as(?u16, case.server), case.group.serverKeyShareLen());
        try testing.expectEqual(@as(?u8, 32), case.group.sharedSecretLen());
        try testing.expectEqual(@as(?HybridSpec, null), case.group.hybridSpec());
    }
    try testing.expectEqual(@as(?ParameterSet, null), NamedGroup.x25519.kemParameterSet());
    try testing.expectEqual(
        @as(?ParameterSet, null),
        NamedGroup.x25519_mlkem768.kemParameterSet(),
    );
}
