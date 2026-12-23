//! Replay of the committed OpenSSL capture in `tests/fixtures/openssl_replay.txtar`.
//!
//! The capture is a byte-exact server transcript recorded against this engine's
//! classical ClientHello with fixed client secrets. Re-keying either side
//! invalidates it, so both this replay and `generate_replay_fixtures.zig` pin
//! `hybrid = .empty`: a post-quantum first flight draws its ML-KEM key from the
//! backend RNG and changes the transcript.
//!
//! Two consumers must agree on those pins:
//! - `src/bench/record_protection.zig` replays the capture for the handshake
//!   benchmark.
//! - `src/test/openssl_replay_gate.zig` replays it on every `zig build test`,
//!   so a regenerated fixture that the replay cannot consume fails a gate
//!   instead of a benchmark.

const std = @import("std");

const fixtures = @import("fixtures");

const tls = @import("../root.zig");
const RecordBuffer = tls.RecordBuffer;
const rfc8448 = @import("rfc8448.zig");

/// Feed one captured server transcript to a fresh client and require the
/// handshake to complete. `records` is the decoded archive section; `out` must
/// hold one ClientHello record. The error set is inferred: this is a test and
/// benchmark helper, not public API.
pub fn replayHandshake(records: []const u8, out: []u8) !void {
    var leaf_key_storage: [tls.ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var hs: tls.ClientHandshake = .init(.{
        .keypairs = .initWithP256(
            rfc8448.client_keypair,
            try rfc8448.clientP256Keypair(),
        ),
        .host_name = rfc8448.replay_host_name,
        .now_sec = 0,
        .random = rfc8448.client_random,
        // The capture's transcript starts from a classical ClientHello.
        .hybrid = .empty,
        // The capture replays bytes; its self-signed server certificate has no
        // anchor in any store. The generator uses the same setting.
        .insecure_no_chain_anchor = true,
        .leaf_key_storage = &leaf_key_storage,
    });
    defer hs.deinit();
    _ = try hs.start(out);
    hs.completeWrite();

    var record_buf: [RecordBuffer.min_storage]u8 = undefined;
    if (records.len > record_buf.len) return error.BufferTooShort;
    @memcpy(record_buf[0..records.len], records);
    var rb: RecordBuffer = .init(&record_buf);
    rb.advance(records.len);

    while (try rb.next()) |record| {
        switch (try hs.handleRecord(record, out)) {
            .write => hs.completeWrite(),
            .none => {},
            .application_data,
            .closed,
            .key_update,
            .new_session_ticket,
            => return error.UnexpectedDuringHandshake,
        }
    }
    if (!hs.isConnected()) return error.HandshakeIncomplete;
}

/// Decode one named base64 section of the OpenSSL replay archive into `out`.
/// The archive is compiled in, so an unknown name is a compile error. The
/// length is checked here as well: a bigger capture must fail readably, not
/// panic in debug or run off the end under the bench's fast mode.
pub fn section(comptime name: []const u8, out: []u8) ![]u8 {
    const bytes = fixtures.openssl_replay.b64(name);
    if (bytes.len > out.len) return error.BufferTooShort;
    @memcpy(out[0..bytes.len], bytes);
    return out[0..bytes.len];
}

/// The CertificateVerify schemes the recording client advertised. The
/// `signature_algorithms` extension comes from the backend capability table, so
/// the transcript hash only matches a backend that advertises this list. The
/// three libcrypto rows share one; native adds `rsa_pss_rsae_sha512`. #245
/// appended the three ML-DSA sets, and #237 inserted P-521/SHA-512; the
/// archive was re-recorded with both.
const capture_verify_schemes = [_]tls.SignatureScheme{
    .ecdsa_secp256r1_sha256,
    .ecdsa_secp384r1_sha384,
    .ecdsa_secp521r1_sha512,
    .rsa_pss_rsae_sha256,
    .rsa_pss_rsae_sha384,
    .ed25519,
    .mldsa44,
    .mldsa65,
    .mldsa87,
};

/// Whether the active backend can replay the committed archive. Callers skip
/// rather than fail: a mismatch says the fixture does not belong to this
/// backend, not that the engine is broken.
pub fn captureMatchesBackend() bool {
    return std.mem.eql(
        tls.SignatureScheme,
        &capture_verify_schemes,
        tls.capabilities.current.certificate_verify_schemes,
    );
}

/// The archive section names, in `openssl_replay.txtar` order.
pub const suites = [_][]const u8{
    "aes128.records.b64",
    "aes256.records.b64",
    "chacha20.records.b64",
};
