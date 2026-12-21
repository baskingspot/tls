//! Standalone ML-KEM key exchange from draft-ietf-tls-mlkem §4.
//!
//! The backend supplies the ML-KEM primitive. This module owns only the TLS
//! role-specific shares: the client sends `pk`, the server sends `ct`, and the
//! raw KEM secret enters the TLS key schedule without an ECDHE combiner.

const std = @import("std");
const testing = std.testing;

const backend = @import("crypto");

const alert = @import("alert.zig");
const kex = @import("kex.zig");
const NamedGroup = kex.NamedGroup;
const mlkem = @import("mlkem.zig");
const ParameterSet = mlkem.ParameterSet;

pub const max_server_share_len = mlkem.max_ciphertext_len;
pub const max_client_share_len = mlkem.max_public_key_len;
pub const max_shared_secret_len = mlkem.max_shared_secret_len;

pub const Error = error{
    BufferTooShort,
    IdentityElement,
    LibcryptoFailed,
    MalformedKeyShare,
    UnsupportedGroup,
    UnsupportedPrimitive,
};

pub const ClientKeyPair = struct {
    group: NamedGroup,
    mlkem_key: mlkem.KeyHandle,

    pub fn generate(group: NamedGroup) Error!ClientKeyPair {
        return .{
            .group = group,
            .mlkem_key = try mlkem.generate(try parameterSet(group)),
        };
    }

    pub fn deinit(self: *ClientKeyPair) void {
        self.mlkem_key.deinit();
        self.* = undefined;
    }

    /// Encode the draft-ietf-tls-mlkem §4.1 ClientHello key_exchange value.
    pub fn publicKey(self: *const ClientKeyPair, out: []u8) Error![]u8 {
        return mlkem.publicKey(&self.mlkem_key, try parameterSet(self.group), out);
    }
};

pub const Encapsulation = struct {
    server_share: []const u8,
    shared_secret: []const u8,
};

/// Server operation from draft-ietf-tls-mlkem §4.2: validate and import the
/// client's encapsulation key, then return its ciphertext and raw KEM secret.
pub fn encapsulate(
    group: NamedGroup,
    client_share: []const u8,
    server_share_out: []u8,
    shared_secret_out: []u8,
) Error!Encapsulation {
    const parameter_set = try parameterSet(group);
    var peer: mlkem.PeerHandle = undefined;
    try mlkem.loadPeerPublic(parameter_set, client_share, &peer);
    defer peer.deinit();

    const result = try mlkem.encapsulate(&peer, server_share_out, shared_secret_out);
    return .{
        .server_share = result.ciphertext,
        .shared_secret = result.secret,
    };
}

/// Client operation from draft-ietf-tls-mlkem §4.2. The exact ciphertext
/// length check happens before provider decapsulation and maps to
/// illegal_parameter; implicit rejection handles wrong ciphertext contents.
pub fn decapsulate(
    client_key: *const ClientKeyPair,
    server_share: []const u8,
    shared_secret_out: []u8,
) Error![]u8 {
    const parameter_set = try parameterSet(client_key.group);
    if (server_share.len != parameter_set.ciphertextLen())
        return error.MalformedKeyShare;
    return mlkem.decapsulate(
        &client_key.mlkem_key,
        parameter_set,
        server_share,
        shared_secret_out,
    );
}

fn parameterSet(group: NamedGroup) Error!ParameterSet {
    return group.kemParameterSet() orelse error.UnsupportedGroup;
}

// #269 — `group` alone determines the parameter set, so the client keypair
// must not carry a second copy. On libcrypto the raw key is an 8-byte pointer
// and the pair fits in 16 bytes (was 24).
test "standalone ClientKeyPair does not duplicate the parameter set" {
    try testing.expectEqual(@sizeOf(mlkem.RawKey), @sizeOf(mlkem.KeyHandle));
    if (comptime @sizeOf(mlkem.RawKey) == @sizeOf(usize))
        try testing.expectEqual(@as(usize, 16), @sizeOf(ClientKeyPair));
}

// draft-ietf-tls-mlkem §4.1-§4.2 — both parameter sets exchange exact-size
// public keys and ciphertexts and derive the same raw 32-byte shared secret.
test "standalone ML-KEM groups round-trip with exact shares" {
    for ([_]NamedGroup{ .mlkem768, .mlkem1024 }) |group| {
        const parameter_set = group.kemParameterSet().?;
        if (!backend.supportsParameterSet(parameter_set)) continue;

        var client_key: ClientKeyPair = try .generate(group);
        defer client_key.deinit();
        var client_share_buf: [max_client_share_len]u8 = undefined;
        const client_share = try client_key.publicKey(&client_share_buf);
        try testing.expectEqual(@as(usize, parameter_set.publicKeyLen()), client_share.len);

        var server_share_buf: [max_server_share_len]u8 = undefined;
        var server_secret_buf: [max_shared_secret_len]u8 = undefined;
        defer std.crypto.secureZero(u8, &server_secret_buf);
        const server = try encapsulate(
            group,
            client_share,
            &server_share_buf,
            &server_secret_buf,
        );
        try testing.expectEqual(@as(usize, parameter_set.ciphertextLen()), server.server_share.len);
        try testing.expectEqual(@as(usize, 32), server.shared_secret.len);

        var client_secret_buf: [max_shared_secret_len]u8 = undefined;
        defer std.crypto.secureZero(u8, &client_secret_buf);
        const client_secret = try decapsulate(
            &client_key,
            server.server_share,
            &client_secret_buf,
        );
        try testing.expectEqualSlices(u8, server.shared_secret, client_secret);
    }
}

// draft-ietf-tls-mlkem §4.2 — a client MUST abort with illegal_parameter when
// the server ciphertext length does not match the selected parameter set.
test "standalone ML-KEM rejects a wrong-length server ciphertext" {
    for ([_]NamedGroup{ .mlkem768, .mlkem1024 }) |group| {
        const parameter_set = group.kemParameterSet().?;
        if (!backend.supportsParameterSet(parameter_set)) continue;
        var client_key: ClientKeyPair = try .generate(group);
        defer client_key.deinit();
        var secret: [max_shared_secret_len]u8 = undefined;
        var ciphertext: [max_server_share_len - 1]u8 = @splat(0);
        try testing.expectError(error.MalformedKeyShare, decapsulate(
            &client_key,
            ciphertext[0 .. parameter_set.ciphertextLen() - 1],
            &secret,
        ));
        try testing.expectEqual(
            .illegal_parameter,
            alert.alertForError(error.MalformedKeyShare).?,
        );
    }
}
