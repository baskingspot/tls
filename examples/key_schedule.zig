/// Demonstrates the TLS 1.3 key schedule and record layer composition.
///
/// Uses known values from RFC 8448 §3 (simple 1-RTT, X25519,
/// TLS_AES_128_GCM_SHA256) to show the full pipeline:
///
///   DHE shared secret
///     → HKDF key schedule (early → handshake → master secrets)
///     → traffic secrets
///     → RecordLayer keys and IVs
///     → encrypt/decrypt application data
const std = @import("std");
const Io = std.Io;

const tls = @import("tls");
const hkdf = tls.hkdf.HkdfSha256;
const RecordLayer = tls.RecordLayer;

pub fn main(init: std.process.Init) !void {
    var stdout_buf: [4096]u8 = undefined;
    var stdout_file = Io.File.stdout().writer(init.io, &stdout_buf);
    const stdout = &stdout_file.interface;
    defer stdout.flush() catch {};
    // X25519 shared secret from RFC 8448 §3.
    const dhe_secret: [32]u8 = .{
        0x8b, 0xd4, 0x05, 0x4f, 0xb5, 0x5b, 0x9d, 0x63,
        0xfd, 0xfb, 0xac, 0xf9, 0xf0, 0x4b, 0x9f, 0x0d,
        0x35, 0xe6, 0xd6, 0x3f, 0x53, 0x75, 0x63, 0xef,
        0xd4, 0x62, 0x72, 0x90, 0x0f, 0x89, 0x49, 0x2d,
    };

    // Transcript hash: SHA-256(ClientHello || ServerHello) from RFC 8448 §3.
    const transcript_hs: hkdf.TranscriptHash = .init(.{
        0x86, 0x0c, 0x06, 0xed, 0xc0, 0x78, 0x58, 0xee,
        0x8e, 0x78, 0xf0, 0xe7, 0x42, 0x8c, 0x58, 0xed,
        0xd6, 0xb4, 0x3f, 0x2c, 0xa3, 0xe6, 0xe9, 0x5f,
        0x02, 0xed, 0x06, 0x3c, 0xf0, 0xe1, 0xca, 0xd8,
    });

    // Key schedule.
    const handshake = hkdf.handshakeSecret(hkdf.early_secret, &dhe_secret);
    const master = hkdf.masterSecret(handshake);

    // Handshake traffic secrets.
    const client_hs_secret = hkdf.clientHandshakeTrafficSecret(handshake, &transcript_hs);
    const server_hs_secret = hkdf.serverHandshakeTrafficSecret(handshake, &transcript_hs);

    try stdout.print("=== key schedule (RFC 8448 §3) ===\n", .{});
    try stdout.print("early_secret:         {x}\n", .{hkdf.early_secret.data});
    try stdout.print("handshake_secret:     {x}\n", .{handshake.data});
    try stdout.print("master_secret:        {x}\n", .{master.data});
    try stdout.print("client_hs_secret:     {x}\n", .{client_hs_secret.data});
    try stdout.print("server_hs_secret:     {x}\n", .{server_hs_secret.data});

    // Derive RecordLayer keys and IVs from the server handshake traffic secret.
    const server_write_key = hkdf.trafficKey(.aes_128_gcm_sha256, server_hs_secret);
    const server_write_iv = hkdf.trafficIv(server_hs_secret);

    const client_write_key = hkdf.trafficKey(.aes_128_gcm_sha256, client_hs_secret);
    const client_write_iv = hkdf.trafficIv(client_hs_secret);

    try stdout.print("\n=== handshake traffic keys ===\n", .{});
    try stdout.print("server_write_key: {x}\n", .{server_write_key.data});
    try stdout.print("server_write_iv:  {x}\n", .{server_write_iv.data});
    try stdout.print("client_write_key: {x}\n", .{client_write_key.data});
    try stdout.print("client_write_iv:  {x}\n", .{client_write_iv.data});

    // Wire up RecordLayers with derived keys.
    const server_aead: tls.aead.Aead = .{ .aes_128_gcm_sha256 = server_write_key };
    var server_tx: RecordLayer = try .init(&server_aead, server_write_iv);
    defer server_tx.deinit();
    var client_rx: RecordLayer = try .init(&server_aead, server_write_iv);
    defer client_rx.deinit();

    // Server encrypts a handshake record, client decrypts it.
    const plaintext = "EncryptedExtensions";
    var out: [plaintext.len + RecordLayer.overhead]u8 = undefined;
    const wire = try server_tx.encrypt(.handshake, plaintext, &out);
    const received = try client_rx.decrypt(wire);

    try stdout.print("\n=== record layer ===\n", .{});
    try stdout.print("encrypted {} bytes -> {} wire bytes\n", .{ plaintext.len, wire.len });
    try stdout.print("content_type: {s}\n", .{@tagName(received.content_type)});
    try stdout.print("content:      {s}\n", .{received.content});
}
